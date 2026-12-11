import XCTest
import HealthKit
@testable import OpenWearablesHealthSDK

/// An observer wake syncs only the types that changed, and only frequent types wait up to
/// an hour for HealthKit to wake the app (RHISE-9016).
final class ObserverSyncScopeTests: XCTestCase {

    private let steps = HKQuantityType.quantityType(forIdentifier: .stepCount)!
    private let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    private let energy = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)!
    private let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
    private let workout = HKObjectType.workoutType()

    // MARK: - Background delivery frequency

    func testWorkoutsAndSleepWakeTheAppAtOnce() {
        XCTAssertEqual(OpenWearablesHealthSDK.backgroundDeliveryFrequency(for: workout), .immediate)
        XCTAssertEqual(OpenWearablesHealthSDK.backgroundDeliveryFrequency(for: sleep), .immediate)
    }

    func testFrequentTypesWaitUpToAnHour() {
        for type in [steps, heartRate, energy] as [HKSampleType] {
            XCTAssertEqual(OpenWearablesHealthSDK.backgroundDeliveryFrequency(for: type), .hourly, type.identifier)
        }
    }

    func testAWakeForSleepOrAWorkoutSyncsEveryType() {
        XCTAssertNil(OpenWearablesHealthSDK.changedTypeToSync(forWakeOf: sleep))
        XCTAssertNil(OpenWearablesHealthSDK.changedTypeToSync(forWakeOf: workout))
    }

    func testAnHourlyWakeSyncsOnlyItsOwnType() {
        XCTAssertEqual(OpenWearablesHealthSDK.changedTypeToSync(forWakeOf: heartRate)?.identifier, heartRate.identifier)
    }

    // MARK: - Types one run reads

    private var all: [HKSampleType] { [steps, heartRate, energy, sleep, workout] }

    func testAnIncrementalObserverRunReadsOnlyTheChangedTypes() {
        withIsolatedSDK { sdk, _ in
            let types = sdk.typesForRun(
                all,
                onlyTypes: [heartRate.identifier, workout.identifier],
                requestedFullExport: false,
                existingState: nil,
                initialExportDone: true
            )
            XCTAssertEqual(types.map(\.identifier), [heartRate.identifier, workout.identifier])
        }
    }

    func testARunThatNamesNoTypesReadsEveryType() {
        withIsolatedSDK { sdk, _ in
            let types = sdk.typesForRun(
                all, onlyTypes: nil, requestedFullExport: false, existingState: nil, initialExportDone: true
            )
            XCTAssertEqual(types.count, all.count)
        }
    }

    func testAnUnfinishedInitialExportReadsEveryType() {
        withIsolatedSDK { sdk, _ in
            let types = sdk.typesForRun(
                all, onlyTypes: [heartRate.identifier], requestedFullExport: false, existingState: nil, initialExportDone: false
            )
            XCTAssertEqual(types.count, all.count, "the run escalates to a full export, which needs every type")
        }
    }

    func testASessionLeftToResumeReadsEveryType() {
        withIsolatedSDK { sdk, _ in
            let state = sdk.startNewSyncState(fullExport: false, types: all)
            let types = sdk.typesForRun(
                all, onlyTypes: [heartRate.identifier], requestedFullExport: false, existingState: state, initialExportDone: true
            )
            XCTAssertEqual(types.count, all.count, "finishing the session must not drop the cursors of a type left out")
        }
    }

    func testAChangedTypeThatIsNotTrackedReadsNothing() {
        withIsolatedSDK { sdk, _ in
            let types = sdk.typesForRun(
                [steps], onlyTypes: [heartRate.identifier], requestedFullExport: false, existingState: nil, initialExportDone: true
            )
            XCTAssertTrue(types.isEmpty)
        }
    }

    func testObservableTypesOmitCorrelationsButKeepDietaryQuantities() {
        withIsolatedSDK { sdk, _ in
            let previous = sdk.trackedTypes
            defer { sdk.trackedTypes = previous }

            sdk.trackedTypes = sdk.mapTypes([.dietaryProtein, .bloodPressure, .steps])
            let observable = sdk.observableTypes().map(\.identifier)

            XCTAssertFalse(observable.contains(HKCorrelationTypeIdentifier.food.rawValue))
            XCTAssertFalse(observable.contains(HKCorrelationTypeIdentifier.bloodPressure.rawValue))
            XCTAssertTrue(observable.contains(HKQuantityTypeIdentifier.dietaryProtein.rawValue))
            XCTAssertTrue(observable.contains(HKQuantityTypeIdentifier.stepCount.rawValue))
        }
    }

    func testADietaryWakeIncludesTheFoodCorrelationWhileAHeartRateWakeDoesNot() {
        withIsolatedSDK { sdk, _ in
            let protein = HKQuantityType.quantityType(forIdentifier: .dietaryProtein)!
            let food = HKObjectType.correlationType(forIdentifier: .food)!
            let tracked: [HKSampleType] = [steps, heartRate, protein, food]

            let dietaryRun = sdk.typesForRun(
                tracked,
                onlyTypes: [protein.identifier],
                requestedFullExport: false,
                existingState: nil,
                initialExportDone: true
            )
            XCTAssertEqual(dietaryRun.map(\.identifier), [protein.identifier, food.identifier])

            let heartRateRun = sdk.typesForRun(
                tracked,
                onlyTypes: [heartRate.identifier],
                requestedFullExport: false,
                existingState: nil,
                initialExportDone: true
            )
            XCTAssertEqual(heartRateRun.map(\.identifier), [heartRate.identifier])
        }
    }
}
