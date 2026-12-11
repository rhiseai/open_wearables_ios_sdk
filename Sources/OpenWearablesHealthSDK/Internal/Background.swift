import Foundation
import UIKit
import HealthKit
import BackgroundTasks

extension OpenWearablesHealthSDK {

    // MARK: - Background delivery
    internal func startBackgroundDelivery() {
        for q in activeObserverQueries { healthStore.stop(q) }
        activeObserverQueries.removeAll()

        let observableTypes = self.observableTypes()

        for type in observableTypes {
            let observer = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, completionHandler, error in
                guard let self = self else {
                    completionHandler()
                    return
                }

                if let error = error {
                    print("Observer error for \(type.identifier): \(error.localizedDescription)")
                    completionHandler()
                    return
                }

                self.triggerCombinedSync(changedType: OpenWearablesHealthSDK.changedTypeToSync(forWakeOf: type))
                completionHandler()
            }
            healthStore.execute(observer)
            activeObserverQueries.append(observer)
            healthStore.enableBackgroundDelivery(
                for: type,
                frequency: OpenWearablesHealthSDK.backgroundDeliveryFrequency(for: type)
            ) { _, _ in }
        }
        logMessage("Background observers registered for \(observableTypes.count) types")
    }

    /// How often HealthKit may wake the app for new samples of `type`.
    ///
    /// Workouts and sleep arrive a few times a day and are what a user expects to see
    /// right after they end, so they wake the app at once, and such a wake syncs every
    /// type, so the samples recorded during them arrive with them. Every other type (heart rate,
    /// energy, distance, HRV and the rest a watch writes all day) waits up to an hour:
    /// with `.immediate` they woke the app hundreds of times a day. iOS already caps some
    /// types, such as step count, at hourly whatever is asked for. A foreground open and
    /// `BGAppRefreshTask` still sync every type.
    internal static func backgroundDeliveryFrequency(for type: HKSampleType) -> HKUpdateFrequency {
        if type is HKWorkoutType { return .immediate }
        if type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue { return .immediate }
        return .hourly
    }

    /// The type an observer wake for `type` syncs, or `nil` for every type.
    ///
    /// A night or a workout that just ended comes with the heart rate, HRV and other samples
    /// recorded during it, which wait for their own hourly wake. The backend reads them as
    /// soon as it sees the sleep or the workout (morning scores, stress), so a wake for an
    /// `.immediate` type syncs every type. An hourly wake syncs only its own type.
    internal static func changedTypeToSync(forWakeOf type: HKSampleType) -> HKSampleType? {
        backgroundDeliveryFrequency(for: type) == .immediate ? nil : type
    }

    /// Queryable types eligible for `HKObserverQuery` and `enableBackgroundDelivery`.
    ///
    /// HealthKit rejects `HKCorrelationType` (such as `food`) in background delivery;
    /// meals are observed via their constituent dietary quantity types instead, and
    /// `typesForRun` pulls `food` into any incremental dietary wake.
    internal func observableTypes() -> [HKSampleType] {
        getQueryableTypes().filter { !($0 is HKCorrelationType) }
    }

    internal func stopBackgroundDelivery() {
        for q in activeObserverQueries { healthStore.stop(q) }
        activeObserverQueries.removeAll()
        
        let observableTypes = self.observableTypes()
        
        for t in observableTypes {
            healthStore.disableBackgroundDelivery(for: t) { _, _ in }
        }
        logMessage("Background observers stopped")
    }

    // MARK: - BGTaskScheduler
    internal func scheduleAppRefresh() {
        guard #available(iOS 13.0, *) else { return }
        let req = BGAppRefreshTaskRequest(identifier: refreshTaskId)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(req)
            logMessage("Scheduled app refresh task")
        }
        catch {
            logMessage("scheduleAppRefresh error: \(error.localizedDescription)")
        }
    }

    internal func scheduleProcessing() {
        guard #available(iOS 13.0, *) else { return }
        let req = BGProcessingTaskRequest(identifier: processTaskId)
        req.requiresNetworkConnectivity = true
        req.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(req)
            logMessage("Scheduled processing task")
        }
        catch {
            logMessage("scheduleProcessing error: \(error.localizedDescription)")
        }
    }

    internal func cancelAllBGTasks() {
        if #available(iOS 13.0, *) {
            BGTaskScheduler.shared.cancelAllTaskRequests()
            logMessage("Cancelled all background tasks")
        }
    }

    @available(iOS 13.0, *)
    internal func handleAppRefresh(task: BGAppRefreshTask) {
        scheduleAppRefresh()
        runBackgroundSync(
            label: "BGAppRefresh",
            trigger: .appRefresh,
            retryOutbox: false,
            setExpirationHandler: { task.expirationHandler = $0 },
            complete: { task.setTaskCompleted(success: $0) }
        )
    }

    @available(iOS 13.0, *)
    internal func handleProcessing(task: BGProcessingTask) {
        scheduleProcessing()
        runBackgroundSync(
            label: "BGProcessing",
            trigger: .processing,
            retryOutbox: true,
            setExpirationHandler: { task.expirationHandler = $0 },
            complete: { task.setTaskCompleted(success: $0) }
        )
    }

    /// Runs one background sync and completes its task when the run unwinds, not after a fixed
    /// 20s / 25s wait. A task completed while the run was still going let iOS suspend the app
    /// mid-run, in the middle of a token refresh too, whose response was then never stored, and
    /// a processing task, which may run for minutes, used a fraction of its time.
    ///
    /// The run stops on its own before the background time runs out ("Background time low").
    /// If iOS ends the task first, the expiration handler cancels the run's uploads, which
    /// leaves cursors in place because `SyncState` only advances on a 2xx. The task completes
    /// exactly once, from the run or from the expiration handler.
    internal func runBackgroundSync(
        label: String,
        trigger: SyncTrigger,
        retryOutbox: Bool,
        setExpirationHandler: (@escaping () -> Void) -> Void,
        complete: @escaping (Bool) -> Void
    ) {
        let completion = BackgroundTaskCompletion(complete)
        setExpirationHandler { [weak self] in
            self?.logMessage("\(label) task expired - cancelling in-flight uploads")
            self?.cancelInFlightSyncUploads(reason: "backgroundExpiration")
            completion.finish(success: false)
        }

        if retryOutbox { retryOutboxIfPossible() }
        collectAllData(fullExport: false, isBackground: true, trigger: trigger) {
            completion.finish(success: true)
        }
    }
}

/// Completes a background task once, whichever of the run and the expiration handler gets
/// there first.
internal final class BackgroundTaskCompletion {
    private let lock = NSLock()
    private var done = false
    private let complete: (Bool) -> Void

    init(_ complete: @escaping (Bool) -> Void) {
        self.complete = complete
    }

    func finish(success: Bool) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { complete(success) }
    }
}
