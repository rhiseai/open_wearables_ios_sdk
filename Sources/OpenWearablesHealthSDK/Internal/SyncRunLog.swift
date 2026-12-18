import Foundation

/// How a sync run ended, or why it stopped early (Rhise fork, RHISE-9635).
internal enum SyncRunOutcome: String, Codable {
    /// Every type was read and everything found was accepted by the server. With
    /// `samplesRead == 0` it means HealthKit returned nothing new.
    case completed
    case healthKitUnavailable = "healthkit_unavailable"
    case notSignedIn = "not_signed_in"
    case noTypes = "no_types"
    /// Uploads are paused after a permanent HTTP rejection.
    case paused
    case deviceLocked = "device_locked"
    case readFailed = "read_failed"
    case uploadFailed = "upload_failed"
    case backgroundTimeLow = "background_time_low"
    case cancelled
    /// The run ended without any of the reasons above.
    case incomplete
}

/// Why a requested sync never became a run.
internal enum SyncSkipReason: String, Codable {
    case notSignedIn = "not_signed_in"
    case healthKitUnavailable = "healthkit_unavailable"
    case noTypes = "no_types"
    case paused
    /// Another run holds the sync slot.
    case busy
}

/// What one sync run did. Counts and codes only: no sample value ever goes in here.
internal struct SyncRunRecord: Codable, Equatable {
    var trigger: String?
    var startedAt: Date
    var endedAt: Date?
    var outcome: SyncRunOutcome?
    /// The type whose HealthKit read is in flight. Left set on a run that never ended,
    /// so it names the read HealthKit did not answer.
    var readingType: String?
    /// An upload (with its token refresh and retry) is in flight.
    var uploading = false
    var typesTotal = 0
    var readsDone = 0
    var readErrors = 0
    /// `domain#code` of the last HealthKit read error, and the type it was for.
    var lastReadError: String?
    var lastReadErrorType: String?
    var samplesRead = 0
    var samplesSent = 0
    var lastHTTPStatus: Int?
    /// `domain#code` of the last upload that got no HTTP response.
    var lastUploadError: String?

    var dictionary: [String: Any] {
        let formatter = ISO8601DateFormatter()
        func value(_ some: Any?) -> Any { some ?? NSNull() }
        return [
            "trigger": value(trigger),
            "startedAt": formatter.string(from: startedAt),
            "endedAt": value(endedAt.map { formatter.string(from: $0) }),
            "outcome": value(outcome?.rawValue),
            "readingType": value(readingType),
            "uploading": uploading,
            "typesTotal": typesTotal,
            "readsDone": readsDone,
            "readErrors": readErrors,
            "lastReadError": value(lastReadError),
            "lastReadErrorType": value(lastReadErrorType),
            "samplesRead": samplesRead,
            "samplesSent": samplesSent,
            "lastHttpStatus": value(lastHTTPStatus),
            "lastUploadError": value(lastUploadError),
        ]
    }
}

internal struct SyncSkipRecord: Codable, Equatable {
    var trigger: String?
    var reason: SyncSkipReason
    var at: Date

    var dictionary: [String: Any] {
        [
            "trigger": trigger ?? NSNull(),
            "reason": reason.rawValue,
            "at": ISO8601DateFormatter().string(from: at),
        ]
    }
}

/// Remembers how the latest sync runs went, across launches, so an app can tell a sync
/// that found nothing from one that never got to send anything (RHISE-9635).
///
/// A run that HealthKit never answers sends no request and ends with the process, so it
/// can only be seen from the next launch. That is why the live run is on disk too: an
/// unended record left by another process becomes `unfinishedRun`.
internal final class SyncRunLog {

    private struct Stored: Codable {
        var current: SyncRunRecord?
        var last: SyncRunRecord?
        var unfinished: SyncRunRecord?
        var skip: SyncSkipRecord?
    }

    /// When a run that is still going is written again, to keep the step it is at.
    static let stillRunningDelay: TimeInterval = 15

    private let lock = NSLock()
    private let fileURL: () -> URL
    private var live: (generation: Int, record: SyncRunRecord)?

    init(fileURL: @escaping () -> URL) {
        self.fileURL = fileURL
    }

    func begin(generation: Int, trigger: SyncTrigger?) {
        lock.lock()
        var stored = load()
        if let abandoned = live?.record ?? stored.current { stored.unfinished = abandoned }
        let record = SyncRunRecord(trigger: trigger?.rawValue, startedAt: Date())
        live = (generation, record)
        stored.current = record
        save(stored)
        lock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.stillRunningDelay) { [weak self] in
            self?.persist(generation: generation)
        }
    }

    /// Changes the live run. Ignored for a run that has lost the slot.
    func update(generation: Int, _ change: (inout SyncRunRecord) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard live?.generation == generation else { return }
        change(&live!.record)
    }

    /// Writes the live run as it is now.
    func persist(generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let live = live, live.generation == generation else { return }
        var stored = load()
        stored.current = live.record
        save(stored)
    }

    func end(generation: Int, cancelled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard var record = live?.record, live?.generation == generation else { return }
        record.endedAt = Date()
        if cancelled { record.outcome = .cancelled }
        record.outcome = record.outcome ?? .incomplete
        record.readingType = nil
        record.uploading = false
        live = nil
        var stored = load()
        stored.current = nil
        stored.last = record
        save(stored)
    }

    func skip(_ reason: SyncSkipReason, trigger: SyncTrigger?) {
        lock.lock()
        defer { lock.unlock() }
        var stored = load()
        stored.skip = SyncSkipRecord(trigger: trigger?.rawValue, reason: reason, at: Date())
        save(stored)
    }

    /// Forgets the previous user's runs, including one still unwinding.
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        live = nil
        try? FileManager.default.removeItem(at: fileURL())
    }

    var dictionary: [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let stored = load()
        // With no live run, a stored one belongs to a process that is gone.
        let unfinished = live == nil ? (stored.current ?? stored.unfinished) : stored.unfinished
        return [
            "currentRun": live?.record.dictionary ?? NSNull(),
            "lastRun": stored.last?.dictionary ?? NSNull(),
            "unfinishedRun": unfinished?.dictionary ?? NSNull(),
            "lastSkip": stored.skip?.dictionary ?? NSNull(),
        ]
    }

    // MARK: - File (call with the lock held)

    private func load() -> Stored {
        guard let data = try? Data(contentsOf: fileURL()),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored() }
        return stored
    }

    private func save(_ stored: Stored) {
        let url = fileURL()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

extension OpenWearablesHealthSDK {

    internal func syncRunLogFilePath() -> URL {
        syncStateDir().appendingPathComponent("runs.json")
    }

    /// `domain#code`, never the message: a message can carry a URL or a localized text.
    internal static func errorCode(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code)"
    }

    internal func noteReadStarted(_ typeIdentifier: String, generation: Int) {
        syncRunLog.update(generation: generation) { $0.readingType = self.shortTypeName(typeIdentifier) }
    }

    internal func noteReadEnded(_ typeIdentifier: String, generation: Int, samples: Int, error: Error?) {
        syncRunLog.update(generation: generation) {
            $0.readingType = nil
            $0.readsDone += 1
            $0.samplesRead += samples
            if let error = error {
                $0.readErrors += 1
                $0.lastReadError = Self.errorCode(error)
                $0.lastReadErrorType = self.shortTypeName(typeIdentifier)
            }
        }
    }

    internal func noteOutcome(_ outcome: SyncRunOutcome, generation: Int) {
        syncRunLog.update(generation: generation) { $0.outcome = outcome }
    }

    internal func noteUploadStarted(generation: Int) {
        syncRunLog.update(generation: generation) { $0.uploading = true }
        syncRunLog.persist(generation: generation)
    }

    internal func noteUploadResponse(generation: Int, status: Int?, error: Error?) {
        syncRunLog.update(generation: generation) {
            if let status = status { $0.lastHTTPStatus = status }
            if let error = error { $0.lastUploadError = Self.errorCode(error) }
        }
    }

    internal func noteUploadEnded(generation: Int, samples: Int, sent: Bool) {
        syncRunLog.update(generation: generation) {
            $0.uploading = false
            if sent { $0.samplesSent += samples } else { $0.outcome = .uploadFailed }
        }
    }
}
