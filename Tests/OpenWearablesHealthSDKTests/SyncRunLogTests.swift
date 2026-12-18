import XCTest
@testable import OpenWearablesHealthSDK

/// The run summary in `getSyncStatus()` has to tell apart the syncs that send nothing:
/// nothing to send, a read HealthKit never answered, a failed upload and a skipped call
/// all look the same from the server (RHISE-9635).
final class SyncRunLogTests: XCTestCase {

    private func run(_ key: String, _ sdk: OpenWearablesHealthSDK) -> [String: Any]? {
        sdk.getSyncStatus()[key] as? [String: Any]
    }

    func testARunThatReadNothingIsCompletedWithZeroSamples() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun(trigger: .syncNow) else { return XCTFail("no slot") }
            sdk.noteReadStarted("HKQuantityTypeIdentifierStepCount", generation: generation)
            sdk.noteReadEnded("HKQuantityTypeIdentifierStepCount", generation: generation, samples: 0, error: nil)
            sdk.noteOutcome(.completed, generation: generation)
            sdk.finishSync(generation: generation)

            let last = run("lastRun", sdk)
            XCTAssertEqual(last?["trigger"] as? String, "sync_now")
            XCTAssertEqual(last?["outcome"] as? String, "completed")
            XCTAssertEqual(last?["readsDone"] as? Int, 1)
            XCTAssertEqual(last?["samplesRead"] as? Int, 0)
            XCTAssertTrue(last?["readingType"] is NSNull)
            XCTAssertNil(run("currentRun", sdk))
            XCTAssertNil(run("unfinishedRun", sdk))
        }
    }

    /// The live run names the read in flight, and the next process finds it on disk.
    func testARunCutOffWithItsProcessIsUnfinishedOnTheNextLaunch() {
        withIsolatedSDK { sdk, _ in
            let url = sdk.syncRunLogFilePath()
            let before = SyncRunLog { url }
            before.begin(generation: 1, trigger: .syncNow)
            before.update(generation: 1) { $0.readingType = "StepCount" }
            before.persist(generation: 1)

            let after = SyncRunLog { url }
            let found = after.dictionary["unfinishedRun"] as? [String: Any]
            XCTAssertEqual(found?["readingType"] as? String, "StepCount")
            XCTAssertTrue(found?["endedAt"] is NSNull)

            after.begin(generation: 1, trigger: .restore)
            after.end(generation: 1, cancelled: false)
            let kept = after.dictionary["unfinishedRun"] as? [String: Any]
            XCTAssertEqual(kept?["readingType"] as? String, "StepCount", "a later run must not erase the evidence")
        }
    }

    func testASyncThatFindsTheSlotTakenIsRecordedAsSkipped() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun(trigger: .healthKitObserver) else { return XCTFail("no slot") }
            defer { sdk.finishSync(generation: generation) }

            XCTAssertNil(sdk.beginSyncRun(trigger: .syncNow))

            XCTAssertEqual(run("lastSkip", sdk)?["reason"] as? String, "busy")
            XCTAssertEqual(run("lastSkip", sdk)?["trigger"] as? String, "sync_now")
            XCTAssertEqual(run("currentRun", sdk)?["trigger"] as? String, "healthkit_observer")
        }
    }

    func testASyncWithNoTrackedTypesIsRecordedAsSkipped() {
        withIsolatedSDK { sdk, _ in
            let tracked = sdk.trackedTypes
            sdk.trackedTypes = []
            defer { sdk.trackedTypes = tracked }

            var done = false
            sdk.syncNow { done = true }

            XCTAssertTrue(done)
            XCTAssertEqual(run("lastSkip", sdk)?["reason"] as? String, "no_types")
        }
    }

    func testAnUploadWithNoResponseKeepsItsNetworkError() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .failure(URLError(.notConnectedToInternet)) }
            guard let endpoint = sdk.syncEndpoint, let generation = sdk.beginSyncRun(trigger: .syncNow) else {
                return XCTFail("no slot")
            }
            var result: Bool?
            sdk.noteUploadStarted(generation: generation)
            sdk.uploadCombinedPayload(
                payload: ["data": [:]], endpoint: endpoint, credential: "access-1", generation: generation
            ) { sent in
                sdk.noteUploadEnded(generation: generation, samples: 3, sent: sent)
                result = sent
            }
            XCTAssertTrue(waitUntil { result != nil })
            sdk.finishSync(generation: generation)

            let last = run("lastRun", sdk)
            XCTAssertEqual(last?["outcome"] as? String, "upload_failed")
            XCTAssertEqual(last?["lastUploadError"] as? String, "NSURLErrorDomain#-1009")
            XCTAssertEqual(last?["samplesSent"] as? Int, 0)
        }
    }

    func testAReadErrorKeepsItsCodeAndType() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun() else { return XCTFail("no slot") }
            sdk.noteReadEnded(
                "HKQuantityTypeIdentifierHeartRate", generation: generation, samples: 0,
                error: NSError(domain: "com.apple.healthkit", code: 6)
            )
            sdk.noteOutcome(.deviceLocked, generation: generation)
            sdk.finishSync(generation: generation)

            let last = run("lastRun", sdk)
            XCTAssertEqual(last?["outcome"] as? String, "device_locked")
            XCTAssertEqual(last?["lastReadError"] as? String, "com.apple.healthkit#6")
            XCTAssertEqual(last?["lastReadErrorType"] as? String, "HeartRate")
            XCTAssertEqual(last?["readErrors"] as? Int, 1)
        }
    }

    func testACancelledRunSaysSoWhateverStoppedIt() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun() else { return XCTFail("no slot") }
            sdk.cancelSync()
            sdk.finishSync(generation: generation)
            XCTAssertEqual(run("lastRun", sdk)?["outcome"] as? String, "cancelled")
        }
    }

    func testSigningInForgetsThePreviousUsersRuns() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun() else { return XCTFail("no slot") }
            sdk.signIn(userId: "other", accessToken: "a", refreshToken: "r", apiKey: nil)
            sdk.finishSync(generation: generation)

            XCTAssertNil(run("currentRun", sdk))
            XCTAssertNil(run("lastRun", sdk))
            XCTAssertNil(run("unfinishedRun", sdk))
        }
    }

    /// The status crosses the React Native bridge, so it must stay plain JSON.
    func testTheStatusIsValidJSON() {
        withIsolatedSDK { sdk, _ in
            guard let generation = sdk.beginSyncRun(trigger: .syncNow) else { return XCTFail("no slot") }
            defer { sdk.finishSync(generation: generation) }
            XCTAssertTrue(JSONSerialization.isValidJSONObject(sdk.getSyncStatus()))
        }
    }
}
