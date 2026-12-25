import CoreLocation
import Foundation
import UIKit
import HealthKit
import BackgroundTasks
import Network

/// Controls which log messages the SDK emits.
///
/// - `none`:   No logs at all (neither console nor `onLog` callback).
/// - `always`: Logs are always emitted (console + callback).
/// - `debug`:  Logs are emitted only in debug builds (the default).
@objc public enum OWLogLevel: Int {
    case none = 0
    case always = 1
    case debug = 2
}

/// Distinguishes a genuine authentication failure from a transient network error
/// during token refresh so callers can decide whether to sign the user out.
internal enum TokenRefreshResult {
    /// Token was refreshed successfully.
    case success
    /// Refresh token is invalid — the server explicitly rejected it (HTTP 401/403).
    case authFailure
    /// Could not reach the server (timeout, DNS, connectivity, 5xx, etc.).
    case networkError
}

/// Main entry point for the Open Wearables Health SDK.
/// Use `OpenWearablesHealthSDK.shared` to access the singleton instance.
///
/// This SDK handles:
/// - HealthKit authorization and data collection
/// - Background sync with streaming uploads
/// - Resumable sync sessions
/// - Dual authentication (token-based with auto-refresh, or API key)
/// - Persistent outbox for failed uploads
/// - Network and device lock monitoring
public final class OpenWearablesHealthSDK: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {

    /// Shared singleton instance.
    public static let shared = OpenWearablesHealthSDK()
    
    /// Sent as the payload's `sdkVersion`. Open Wearables reads percentages as a 0-1 fraction
    /// from any iOS SDK older than 0.17.0 and multiplies them by 100, so this stays at 0.17.0 or
    /// higher while the SDK sends them on a 0-100 scale.
    internal static let sdkVersion = "0.17.0"
    
    // MARK: - Public Callbacks
    
    /// Called whenever the SDK logs a message. Set this to receive log output.
    public var onLog: ((String) -> Void)?
    
    /// Current log level. Default is `.debug` (logs only in debug builds).
    public var logLevel: OWLogLevel = .debug
    
    /// Called when an authentication error occurs (e.g., 401 Unauthorized).
    /// Parameters: (statusCode: Int, message: String)
    public var onAuthError: ((Int, String) -> Void)?

    // MARK: - Configuration State
    internal var host: String?
    
    // MARK: - User State (loaded from Keychain)
    internal var userId: String? { OpenWearablesHealthSdkKeychain.getUserId() }
    internal var accessToken: String? { OpenWearablesHealthSdkKeychain.getAccessToken() }
    internal var refreshToken: String? { OpenWearablesHealthSdkKeychain.getRefreshToken() }
    internal var apiKey: String? { OpenWearablesHealthSdkKeychain.getApiKey() }
    
    // Token refresh state
    private var isRefreshingToken = false
    private let tokenRefreshLock = NSLock()
    private var tokenRefreshCallbacks: [(TokenRefreshResult) -> Void] = []
    /// The assertion that keeps the process running until the refresh response is stored,
    /// and the request it waits for. Guarded by `tokenRefreshLock`.
    private var tokenRefreshBgTask: UIBackgroundTaskIdentifier = .invalid
    private var tokenRefreshTask: URLSessionDataTask?

    /// Begins and ends UIKit background tasks. Replaced in tests.
    internal var backgroundTaskHost: BackgroundTaskHost = ApplicationBackgroundTaskHost()
    
    // MARK: - Auth Helpers
    
    internal var isApiKeyAuth: Bool {
        return apiKey != nil && accessToken == nil
    }
    
    internal var authCredential: String? {
        return accessToken ?? apiKey
    }
    
    internal var hasAuth: Bool {
        return authCredential != nil
    }
    
    private func bearerValue(_ token: String) -> String {
        return token.hasPrefix("Bearer ") ? token : "Bearer \(token)"
    }
    
    internal func applyAuth(to request: inout URLRequest) {
        if let token = accessToken {
            request.setValue(bearerValue(token), forHTTPHeaderField: "Authorization")
        } else if let key = apiKey {
            request.setValue(key, forHTTPHeaderField: "X-Open-Wearables-API-Key")
        }
    }
    
    internal func applyAuth(to request: inout URLRequest, credential: String) {
        if isApiKeyAuth {
            request.setValue(credential, forHTTPHeaderField: "X-Open-Wearables-API-Key")
        } else {
            request.setValue(bearerValue(credential), forHTTPHeaderField: "Authorization")
        }
    }
    
    // MARK: - Request Building
    
    /// Identifies the SDK build, OS and device class to server-side access logs.
    /// `UIDevice` is main-thread bound, so the OS version comes from `ProcessInfo`
    /// and the model from `uname`, both of which are safe to read from any thread.
    internal static let userAgent: String = {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var systemInfo = utsname()
        uname(&systemInfo)
        let model = withUnsafeBytes(of: &systemInfo.machine) { raw -> String in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return "OpenWearablesHealthSDK/\(sdkVersion) (iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion); \(model))"
    }()
    
    /// Builds a JSON POST carrying the headers every SDK request must have.
    ///
    /// The SDK version lives in the body as well, but a server cannot read it from a
    /// truncated request - which is exactly the case that needs attribution.
    /// `requestId` is reused across a 401 retry so both attempts can be correlated.
    internal func buildRequest(
        url: URL,
        method: String = "POST",
        credential: String?,
        requestId: String,
        outboxItemId: String? = nil,
        syncContext: SyncRequestContext? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(OpenWearablesHealthSDK.sdkVersion, forHTTPHeaderField: "X-Open-Wearables-SDK-Version")
        request.setValue("ios", forHTTPHeaderField: "X-Open-Wearables-SDK-Platform")
        request.setValue(OpenWearablesHealthSDK.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")
        if let outboxItemId = outboxItemId {
            request.setValue(outboxItemId, forHTTPHeaderField: "X-Open-Wearables-Outbox-Item")
        }
        if let syncContext = syncContext {
            request.setValue(syncContext.appState, forHTTPHeaderField: "X-Open-Wearables-App-State")
            request.setValue(syncContext.trigger.rawValue, forHTTPHeaderField: "X-Open-Wearables-Sync-Trigger")
        }
        if let credential = credential {
            applyAuth(to: &request, credential: credential)
        }
        return request
    }
    
    // MARK: - HealthKit State
    internal let healthStore = HKHealthStore()
    internal var session: URLSession!
    internal var foregroundSession: URLSession!
    internal var trackedTypes: [HKSampleType] = []
    internal var backgroundChunkSize: Int = 100
    internal var recordsPerChunk: Int = 2000
    internal var deletionStoreCache: DeletionIndexStore?
    internal let deletionStoreLock = NSLock()
    internal var deletionQuerySucceededTypes: Set<String> = []
    
    // Debouncing. The work item and the pending types are only touched on `syncDebounceQueue`.
    private var pendingSyncWorkItem: DispatchWorkItem?
    private let syncDebounceQueue = DispatchQueue(label: "health_sync_debounce")
    /// Types whose observers fired since the last observer sync started.
    private var pendingChangedTypes: Set<String> = []
    /// A trigger that named no type asked for every type.
    private var pendingSyncOfAllTypes = false
    internal static let observerSyncDebounce: TimeInterval = 2.0
    /// How long an observer sync that found the slot taken waits before it looks again,
    /// and how many times it looks: about as long as the observer's background time.
    internal static let observerSyncRetryDelay: TimeInterval = 5.0
    internal static let observerSyncMaxRetries = 6
    /// Keeps an observer-driven sync running in the background. Ended by the run that
    /// owns the sync slot when it unwinds, never by a trigger that found the slot taken.
    private var observerBgTask: UIBackgroundTaskIdentifier = .invalid
    /// An observer sync is scheduled but has not started yet, so the assertion must outlive
    /// whatever run is in the slot now. Guarded by `observerBgTaskLock`.
    private var observerSyncPending = false
    private let observerBgTaskLock = NSLock()
    
    // Sync flags
    internal var isInitialSyncInProgress = false
    private var isSyncing: Bool = false
    private let syncLock = NSLock()
    internal var fullSyncStartTime: Date?
    
    /// Identifies a single sync run. A cancelled run is never "un-cancelled": the next
    /// run gets a new generation, so a late callback from the previous one is discarded
    /// by its own checkpoint instead of racing a shared boolean.
    private var syncGeneration: Int = 0
    /// Every generation up to and including this one has been cancelled.
    private var cancelledGeneration: Int = 0
    private var cancelRequestedAt: Date?
    
    /// How long a cancelled run may keep the sync slot before the next run takes it
    /// over. Only reached when a run is wedged (e.g. a HealthKit callback that never
    /// arrives); without it a single stuck run would block syncing until app restart.
    private static let cancelledSyncTakeoverDelay: TimeInterval = 60
    
    /// Whether a sync run currently owns the slot. Stays true after `cancelSync()`
    /// until that run unwinds, so a second loop cannot start on the same SyncState.
    internal var isSyncInProgress: Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return isSyncing
    }
    
    /// What apps should show as "syncing". False as soon as cancel is requested,
    /// even if the outgoing run has not reached a checkpoint yet.
    internal var isSyncingVisible: Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return isSyncing && cancelRequestedAt == nil
    }
    
    // Uploads owned by the sync path, keyed by request id. Tracked so cancellation can
    // target them instead of every task on the shared foreground session (which also
    // carries token refreshes and telemetry).
    private var syncUploadTasks: [String: URLSessionTask] = [:]
    private let syncUploadTasksLock = NSLock()
    
    /// Why the last upload cancellation was issued, so an `NSURLErrorCancelled` in the
    /// logs can be attributed instead of guessed.
    private var lastCancellation: (reason: String, at: Date)?
    
    /// Bumped on sign-in / sign-out so a late outbox callback cannot apply anchors
    /// or `fullDone` for a user who has already left.
    private var sessionEpoch: Int = 0
    
    internal func bumpSessionEpoch() {
        syncLock.lock()
        sessionEpoch += 1
        syncLock.unlock()
    }
    
    internal func currentSessionEpoch() -> Int {
        syncLock.lock()
        defer { syncLock.unlock() }
        return sessionEpoch
    }
    
    /// How the latest runs went; part of `getSyncStatus()` (Rhise fork, RHISE-9635).
    internal private(set) lazy var syncRunLog = SyncRunLog { [unowned self] in self.syncRunLogFilePath() }

    // Outbox retry state
    internal var isRetryingOutbox = false
    internal let outboxRetryLock = NSLock()
    
    // Network monitoring
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "health_sync_network_monitor")
    private var wasDisconnected = false
    
    // Protected data monitoring
    private var protectedDataObserver: NSObjectProtocol?
    internal var pendingSyncAfterUnlock = false
    
    // Foreground monitoring (resume sync when app returns to foreground)
    private var foregroundObserver: NSObjectProtocol?

    // Per-user state (anchors)
    internal let defaults = OpenWearablesHealthSDK.stateDefaults
    private static let stateDefaults = UserDefaults(suiteName: "com.openwearables.healthsdk.state") ?? .standard

    /// The zones this phone has been in; gives a sample without a stored zone its offset.
    /// Kept across sign-out: it describes the device, not the user.
    internal var zoneLog = ZoneLog(defaults: OpenWearablesHealthSDK.stateDefaults)
    private var timeZoneObserver: NSObjectProtocol?

    /// Overrides the root the SDK keeps its on-disk state under. Production leaves this
    /// nil and resolves to Application Support; tests point it at a temporary directory
    /// so a test run cannot read or delete the state of the app hosting it.
    internal var stateDirectoryOverride: URL?

    /// Root for `outboxDir()` and `syncStateDir()`.
    internal func stateBaseDirectory() -> URL {
        if let stateDirectoryOverride = stateDirectoryOverride {
            return stateDirectoryOverride
        }
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return base ?? FileManager.default.temporaryDirectory
    }

    // Observer queries
    internal var activeObserverQueries: [HKObserverQuery] = []

    // Background session
    internal let bgSessionId = "com.openwearables.healthsdk.upload.session"

    // BGTask identifiers
    internal let refreshTaskId  = "com.openwearables.healthsdk.task.refresh"
    internal let processTaskId  = "com.openwearables.healthsdk.task.process"

    internal static var bgCompletionHandler: (() -> Void)?

    // Background response data buffer. The background session is created with
    // `delegateQueue: nil`, so URLSession serializes the delegate callbacks that
    // mutate this and no external locking is needed.
    internal var backgroundDataBuffer: [Int: Data] = [:]

    // MARK: - API Endpoints
    
    internal var apiBaseUrl: String? {
        guard let host = host ?? OpenWearablesHealthSdkKeychain.getHost() else { return nil }
        let h = host.hasSuffix("/") ? String(host.dropLast()) : host
        return "\(h)/api/v1"
    }
    
    internal var syncEndpoint: URL? {
        guard let userId = userId else { return nil }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/sdk/users/\(userId)/sync")
    }

    /// Connection resource deleted on sign out. Unlike `syncEndpoint` and
    /// `logsEndpoint` this one is not under `/sdk`.
    internal var disconnectEndpoint: URL? {
        guard let userId = userId else { return nil }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/users/\(userId)/connections/apple")
    }

    /// Token-refresh URL. An absolute `tokenRefreshURL` from `configure` wins;
    /// otherwise `{host}/api/v1/token/refresh`. A stored override that is not a
    /// valid `http(s)` URL is treated as missing rather than falling back to the
    /// sync host (that would silently refresh against the wrong server).
    internal var tokenRefreshEndpoint: URL? {
        if let custom = OpenWearablesHealthSdkKeychain.getCustomRefreshUrl(), !custom.isEmpty {
            return Self.absoluteHTTPURL(from: custom)
        }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/token/refresh")
    }

    internal static func absoluteHTTPURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }
    
    // MARK: - Init
    
    private override init() {
        super.init()
        // `lazy` is not thread-safe: create it before any run can touch it.
        _ = syncRunLog
        // Fresh BGTask processes never see `configure` before the first refresh.
        self.host = OpenWearablesHealthSdkKeychain.getHost()
        
        let bgCfg = URLSessionConfiguration.background(withIdentifier: bgSessionId)
        bgCfg.isDiscretionary = false
        bgCfg.waitsForConnectivity = true
        // Carries the drain of pre-0.14 outbox leftovers and nothing else. Serialize
        // them (one connection at a time instead of a parallel burst) and cap how long
        // a stale batch may linger in the system (default resource timeout is 7 days).
        bgCfg.httpMaximumConnectionsPerHost = 1
        bgCfg.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: bgCfg, delegate: self, delegateQueue: nil)
        
        let fgCfg = URLSessionConfiguration.default
        fgCfg.timeoutIntervalForRequest = 120
        fgCfg.timeoutIntervalForResource = 600
        fgCfg.waitsForConnectivity = false
        self.foregroundSession = URLSession(configuration: fgCfg, delegate: nil, delegateQueue: OperationQueue.main)

        // Note the phone's zone now and whenever it changes while the app is alive, so a
        // sample recorded before a trip is not sent with the zone of the arrival.
        zoneLog.record(.autoupdatingCurrent, at: Date())
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            self?.zoneLog.record(.autoupdatingCurrent, at: Date())
        }

        if #available(iOS 13.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskId, using: nil) { [weak self] task in
                self?.handleAppRefresh(task: task as! BGAppRefreshTask)
            }
            BGTaskScheduler.shared.register(forTaskWithIdentifier: processTaskId, using: nil) { [weak self] task in
                self?.handleProcessing(task: task as! BGProcessingTask)
            }
        }
    }
    
    // MARK: - Public API: Background Completion Handler
    
    /// Set the background URL session completion handler (call from AppDelegate).
    ///
    /// Only reached while draining outbox items written by an SDK version before 0.14.
    /// Sync uploads run on the foreground session and an interrupted round is rebuilt
    /// from HealthKit, so on an install that never wrote an outbox item the background
    /// session stays idle and this handler is never invoked.
    public static func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        bgCompletionHandler = handler
    }
    
    // MARK: - Public API: Configure
    
    /// Initialize the SDK with the backend host URL.
    /// This also restores previously tracked types and auto-resumes sync if it was active.
    ///
    /// - Parameters:
    ///   - host: Base host for the data-sync API (`{host}/api/v1/...`).
    ///   - tokenRefreshURL: Optional absolute URL used to refresh the access
    ///     token (`POST {"refresh_token"}` → `{"access_token","refresh_token"}`).
    ///     When omitted or empty, the SDK uses `{host}/api/v1/token/refresh`
    ///     and clears any previously stored override. Pass this on every
    ///     `configure` call when the auth/mint server is not the sync host —
    ///     the value is persisted so a background `BGTask` in a fresh process
    ///     can refresh before `configure` runs again.
    public func configure(host: String, tokenRefreshURL: String? = nil) {
        OpenWearablesHealthSdkKeychain.clearKeychainIfReinstalled()
        
        self.host = host
        OpenWearablesHealthSdkKeychain.saveHost(host)
        OpenWearablesHealthSdkKeychain.saveCustomRefreshUrl(tokenRefreshURL)
        
        if let storedTypes = OpenWearablesHealthSdkKeychain.getTrackedTypes() {
            self.trackedTypes = mapTypesFromStrings(storedTypes)
            logMessage("Restored \(trackedTypes.count) tracked types")
        }
        
        if let tokenRefreshURL = OpenWearablesHealthSdkKeychain.getCustomRefreshUrl() {
            logMessage("Configured: host=\(host), tokenRefreshURL=\(tokenRefreshURL)")
        } else {
            logMessage("Configured: host=\(host)")
        }
        
        if OpenWearablesHealthSdkKeychain.isSyncActive() && OpenWearablesHealthSdkKeychain.hasSession() && !trackedTypes.isEmpty {
            logMessage("Auto-restoring background sync...")
            DispatchQueue.main.async { [weak self] in
                self?.autoRestoreSync()
            }
        }
    }
    
    // MARK: - Public API: Authentication
    
    /// Sign in with user credentials. Provide either (accessToken + refreshToken) or apiKey.
    public func signIn(userId: String, accessToken: String?, refreshToken: String?, apiKey: String?) {
        let hasTokens = accessToken != nil && refreshToken != nil
        let hasApiKey = apiKey != nil
        
        guard hasTokens || hasApiKey else {
            logMessage("signIn error: Provide (accessToken + refreshToken) or (apiKey)")
            return
        }
        
        bumpSessionEpoch()
        clearSyncSession()
        syncRunLog.clear()
        resetAllAnchors()
        clearOutbox()
        
        OpenWearablesHealthSdkKeychain.saveCredentials(userId: userId, accessToken: accessToken, refreshToken: refreshToken)
        
        if let apiKey = apiKey {
            OpenWearablesHealthSdkKeychain.saveApiKey(apiKey)
            logMessage("API key saved")
        }
        
        let authMode = hasTokens ? "token" : "apiKey"
        logMessage("Signed in: userId=\(userId), mode=\(authMode)")
    }
    
    /// How long the sign-out disconnect may stay in flight. Shorter than the session
    /// default, because the user has just signed out and the app may be dismissed
    /// moments later - a request that has not landed by then never will.
    private static let disconnectTimeout: TimeInterval = 10
    
    /// Tells the backend the user deliberately disconnected, so the connection is not
    /// left looking healthy with a `last_synced_at` that never moves again.
    ///
    /// Best effort by design. The request is built while the credential is still in the
    /// Keychain and handed to the session before `signOut` clears it, so the in-flight
    /// request keeps working from the header it already carries. Nothing about signing
    /// out locally depends on the outcome, and the task is deliberately not registered
    /// as a sync upload so the `cancelSync()` in `signOut` does not cancel it.
    ///
    /// Revoked HealthKit permission and app deletion cannot be reported this way; only
    /// a deliberate sign out reaches here.
    internal func notifyBackendOfDisconnect() {
        guard let endpoint = disconnectEndpoint, let credential = authCredential else {
            logMessage("Disconnect not sent - no session")
            return
        }
        
        var request = buildRequest(
            url: endpoint,
            method: "DELETE",
            credential: credential,
            requestId: UUID().uuidString
        )
        request.timeoutInterval = Self.disconnectTimeout
        
        foregroundSession.dataTask(with: request) { [weak self] _, response, error in
            guard let self = self else { return }
            if let error = error {
                self.logDiagnostic("Disconnect failed: \(error.localizedDescription)")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(status) {
                self.logMessage("Disconnect reported to backend")
            } else {
                self.logDiagnostic("Disconnect rejected: HTTP \(status)")
            }
        }.resume()
    }
    
    /// Sign out - reports the disconnect, cancels sync, clears all state.
    public func signOut() {
        logMessage("Signing out")
        
        // Before anything clears the credential that authenticates it.
        notifyBackendOfDisconnect()
        
        bumpSessionEpoch()
        cancelSync()
        stopBackgroundDelivery()
        stopNetworkMonitoring()
        stopProtectedDataMonitoring()
        stopForegroundMonitoring()
        cancelAllBGTasks()
        resetAllAnchors()
        clearSyncSession()
        syncRunLog.clear()
        clearOutbox()
        clearDeletionIndex()
        OpenWearablesHealthSdkKeychain.clearAll()
        
        logMessage("Sign out complete - all sync state reset")
    }
    
    /// Update tokens (e.g., after external token refresh).
    public func updateTokens(accessToken: String, refreshToken: String?) {
        OpenWearablesHealthSdkKeychain.updateTokens(accessToken: accessToken, refreshToken: refreshToken)
        logMessage("Tokens updated")
        retryOutboxIfPossible()
    }
    
    /// Restore a previously saved session. Returns userId if restored, nil otherwise.
    public func restoreSession() -> String? {
        if OpenWearablesHealthSdkKeychain.hasSession(),
           let userId = OpenWearablesHealthSdkKeychain.getUserId() {
            logMessage("Session restored: userId=\(userId)")
            return userId
        }
        return nil
    }
    
    /// Whether a valid session exists in the Keychain.
    public var isSessionValid: Bool {
        return OpenWearablesHealthSdkKeychain.hasSession()
    }
    
    // MARK: - Public API: HealthKit Authorization
    
    /// Request HealthKit read authorization for the given health data types.
    ///
    /// ```swift
    /// sdk.requestAuthorization(types: [.steps, .heartRate, .sleep]) { granted in
    ///     print("Authorization granted: \(granted)")
    /// }
    /// ```
    public func requestAuthorization(types: [HealthDataType], completion: @escaping (Bool) -> Void) {
        self.trackedTypes = mapTypes(types)
        OpenWearablesHealthSdkKeychain.saveTrackedTypes(types.map { $0.rawValue })
        
        logMessage("Requesting auth for \(trackedTypes.count) types")
        
        requestAuthorizationInternal { ok in
            completion(ok)
        }
    }
    
    /// Request HealthKit read authorization using raw string identifiers.
    @available(*, deprecated, message: "Use requestAuthorization(types: [HealthDataType], completion:) instead")
    public func requestAuthorization(types: [String], completion: @escaping (Bool) -> Void) {
        let healthTypes = types.compactMap { HealthDataType(rawValue: $0) }
        requestAuthorization(types: healthTypes, completion: completion)
    }
    
    // MARK: - Public API: Sync
    
    /// Computes the earliest date to sync from, based on persisted `syncDaysBack`.
    /// Returns the start of the day (midnight local time) that many days ago,
    /// or `nil` if full sync (no limit) is configured.
    internal func syncStartDate() -> Date? {
        let daysBack = OpenWearablesHealthSdkKeychain.getSyncDaysBack()
        guard daysBack > 0 else { return nil }
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .day, value: -daysBack, to: startOfToday) ?? startOfToday
    }
    
    /// Start background sync (registers HealthKit observers, schedules BG tasks, triggers initial sync).
    ///
    /// - Parameters:
    ///   - syncDaysBack: How many days back to sync. Syncs from the start of the day
    ///     that many days ago (inclusive). When `nil` (the default), syncs all available history.
    ///   - completion: Called with `true` if sync started successfully.
    public func startBackgroundSync(syncDaysBack: Int? = nil, completion: @escaping (Bool) -> Void) {
        if let days = syncDaysBack {
            OpenWearablesHealthSdkKeychain.saveSyncDaysBack(days)
            logMessage("Sync days back set to \(days)")
        }
        guard userId != nil, hasAuth else {
            logMessage("Cannot start sync: not signed in")
            completion(false)
            return
        }
        
        startBackgroundDelivery()
        startNetworkMonitoring()
        startProtectedDataMonitoring()
        startForegroundMonitoring()
        
        initialSyncKickoff { started in
            if started {
                self.logMessage("Sync started")
            } else {
                self.logMessage("Sync failed to start")
                self.isInitialSyncInProgress = false
            }
        }
        
        scheduleAppRefresh()
        scheduleProcessing()
        
        let canStart = HKHealthStore.isHealthDataAvailable() &&
                      self.syncEndpoint != nil &&
                      self.hasAuth &&
                      !self.trackedTypes.isEmpty
        
        if canStart {
            OpenWearablesHealthSdkKeychain.setSyncActive(true)
        }
        
        completion(canStart)
    }
    
    /// Stop background sync.
    public func stopBackgroundSync() {
        cancelSync()
        stopBackgroundDelivery()
        stopNetworkMonitoring()
        stopProtectedDataMonitoring()
        stopForegroundMonitoring()
        cancelAllBGTasks()
        OpenWearablesHealthSdkKeychain.setSyncActive(false)
    }
    /// Trigger an immediate anchor-based sync.
    ///
    /// This starts a fresh incremental round after the initial export has
    /// completed. If the initial export is still pending, the sync state machine
    /// keeps that export in full-export mode and resumes it instead. Concurrent
    /// calls are coalesced by the existing single-flight sync guard.
    public func syncNow(completion: @escaping () -> Void) {
        syncAll(fullExport: false, trigger: .syncNow, completion: completion)
    }

    /// Whether sync is currently active.
    public var isSyncActive: Bool {
        return OpenWearablesHealthSdkKeychain.isSyncActive()
    }
    
    /// Get the current sync status.
    public func getSyncStatus() -> [String: Any] {
        return getSyncStatusDict()
    }
    
    /// Resume an interrupted sync session.
    public func resumeSync(completion: @escaping (Bool) -> Void) {
        guard hasResumableSyncSession() else {
            completion(false)
            return
        }
        
        syncAll(fullExport: false, trigger: .resume) {
            completion(true)
        }
    }
    
    /// Reset all sync anchors - forces full re-export on next sync.
    public func resetAnchors() {
        resetAllAnchors()
        clearSyncSession()
        clearOutbox()
        logMessage("Anchors reset - will perform full sync on next sync")
        
        if OpenWearablesHealthSdkKeychain.isSyncActive() && self.hasAuth {
            logMessage("Triggering full export after reset...")
            self.syncAll(fullExport: true, trigger: .reset) {
                self.logMessage("Full export after reset completed")
            }
        }
    }
    
    /// Re-read a recent window of HealthKit data with a non-anchored query and
    /// upload it independently of the anchor-based incremental sync.
    ///
    /// Incremental sync (``syncNow``) only returns samples inserted after the saved
    /// anchor, so samples written to HealthKit late for recent days are never re-read
    /// once the anchor has advanced past them. Call this periodically (alongside
    /// background sync) with the timestamp of the previous catch-up minus a small
    /// overlap, to re-upload everything since then; the server upserts, so duplicates
    /// are harmless and partial days fill in. Saved HealthKit anchors are left untouched.
    ///
    /// - Parameters:
    ///   - sinceMillis: Unix epoch in milliseconds; samples with a start date at or
    ///     after this are re-read up to now. The caller passes (lastSyncedAt - overlap).
    ///   - types: Optional subset of ``HealthDataType`` to re-read. Intersected with
    ///     currently tracked queryable types. `nil` (the default) re-reads every
    ///     tracked type — the historical behaviour. An empty array matches nothing.
    ///   - completion: Called with `true` when every window chunk was uploaded (or there was nothing to send).
    public func syncRecentWindow(sinceMillis: Double, types: [HealthDataType]? = nil, completion: @escaping (Bool) -> Void) {
        guard userId != nil, hasAuth, let endpoint = syncEndpoint, let credential = authCredential else {
            logMessage("syncRecentWindow: not signed in")
            syncRunLog.skip(.notSignedIn, trigger: .recentWindow)
            completion(false)
            return
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            logMessage("syncRecentWindow: HealthKit not available")
            syncRunLog.skip(.healthKitUnavailable, trigger: .recentWindow)
            completion(false)
            return
        }
        let queryable = getQueryableTypes()
        let sampleTypes: [HKSampleType]
        if let requested = types {
            let requestedIds = Set(mapTypes(requested).map(\.identifier))
            sampleTypes = queryable.filter { requestedIds.contains($0.identifier) }
        } else {
            sampleTypes = queryable
        }
        guard !sampleTypes.isEmpty else {
            logMessage("syncRecentWindow: no queryable types")
            syncRunLog.skip(.noTypes, trigger: .recentWindow)
            completion(false)
            return
        }
        if let statusCode = loadSyncState()?.permanentFailureStatusCode {
            logMessage("syncRecentWindow: paused after permanent HTTP \(statusCode)")
            syncRunLog.skip(.paused, trigger: .recentWindow)
            completion(false)
            return
        }
        guard let generation = beginSyncRun(trigger: .recentWindow) else {
            logMessage("syncRecentWindow: another sync is in progress")
            completion(false)
            return
        }

        let start = Date(timeIntervalSince1970: max(sinceMillis, 0) / 1000.0)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        logMessage("syncRecentWindow: re-reading \(sampleTypes.count) types since \(start)")

        let collectLock = NSLock()
        var collected: [HKSample] = []
        var queryFailed = false
        let group = DispatchGroup()
        syncRunLog.update(generation: generation) { $0.typesTotal = sampleTypes.count }

        for type in sampleTypes {
            group.enter()
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { [weak self] _, samples, error in
                self?.noteReadEnded(type.identifier, generation: generation, samples: samples?.count ?? 0, error: error)
                if let error = error {
                    self?.logMessage("syncRecentWindow: \(self?.shortTypeName(type.identifier) ?? type.identifier) error: \(error.localizedDescription)")
                    // A type HealthKit cannot read contributes nothing, as it does to the
                    // export, instead of failing the replay of every other type on every
                    // app open. Any other failure fails the replay, so the host keeps its
                    // window and replays it.
                    if self?.readFailure(of: error) != .unreadable {
                        collectLock.lock()
                        queryFailed = true
                        collectLock.unlock()
                    }
                }
                if let samples = samples, !samples.isEmpty {
                    collectLock.lock()
                    collected.append(contentsOf: samples)
                    collectLock.unlock()
                }
                group.leave()
            }
            healthStore.execute(query)
        }

        group.notify(queue: DispatchQueue.global()) { [weak self] in
            guard let self = self else { completion(false); return }
            collectLock.lock()
            let failed = queryFailed
            collectLock.unlock()
            guard !failed else {
                self.noteOutcome(.readFailed, generation: generation)
                self.finishSync(generation: generation)
                completion(false)
                return
            }
            guard !collected.isEmpty else {
                self.logMessage("syncRecentWindow: nothing to re-upload")
                self.noteOutcome(.completed, generation: generation)
                self.finishSync(generation: generation)
                completion(true)
                return
            }
            self.uploadRecentWindow(
                collected,
                endpoint: endpoint,
                credential: credential,
                generation: generation
            ) { ok in
                if ok { self.noteOutcome(.completed, generation: generation) }
                self.finishSync(generation: generation)
                self.logMessage("syncRecentWindow: processed \(collected.count) samples (ok=\(ok))")
                completion(ok)
            }
        }
    }

    /// Uploads the samples `syncRecentWindow` re-read, with the foods HealthKit holds around
    /// their loose dietary samples.
    internal func uploadRecentWindow(
        _ samples: [HKSample],
        endpoint: URL,
        credential: String,
        generation: Int,
        completion: @escaping (Bool) -> Void
    ) {
        fetchFoodParents(forLooseDietaryIn: samples) { [weak self] foodsAround in
            guard let self = self else { completion(false); return }
            self.uploadRecentWindow(
                samples,
                foodsAround: foodsAround,
                endpoint: endpoint,
                credential: credential,
                generation: generation,
                completion: completion
            )
        }
    }

    /// Uploads `samples`, `recordsPerChunk` at a time, so that every nutrient goes out once,
    /// under its food when it has one, as in a sync round.
    ///
    /// A food can start before the window while a nutrient of it is inside. No later round
    /// re-sends a window, so that food goes out with the window instead of the nutrient being
    /// left to it. Chunks are cut by count, so a food and its nutrients can land in different
    /// chunks: every chunk is built knowing the children of every food in the upload.
    internal func uploadRecentWindow(
        _ samples: [HKSample],
        foodsAround: [HKCorrelation],
        endpoint: URL,
        credential: String,
        generation: Int,
        completion: @escaping (Bool) -> Void
    ) {
        let inWindow = Set(samples.map { $0.uuid })
        let foodsStartingOutside = foodsAround.filter { food in
            !inWindow.contains(food.uuid) && food.objects.contains { inWindow.contains($0.uuid) }
        }
        let upload = samples + foodsStartingOutside
        let knownFoodChildIds = _foodChildIds(in: upload)
        let chunks = stride(from: 0, to: upload.count, by: recordsPerChunk).map {
            Array(upload[$0..<min($0 + recordsPerChunk, upload.count)])
        }
        uploadRecentWindowChunks(
            chunks,
            index: 0,
            knownFoodChildIds: knownFoodChildIds,
            endpoint: endpoint,
            credential: credential,
            generation: generation,
            completion: completion
        )
    }

    private func uploadRecentWindowChunks(
        _ chunks: [[HKSample]],
        index: Int,
        knownFoodChildIds: Set<UUID>,
        endpoint: URL,
        credential: String,
        generation: Int,
        completion: @escaping (Bool) -> Void
    ) {
        guard !isSyncCancelled(generation: generation) else {
            completion(false)
            return
        }
        guard index < chunks.count else {
            completion(true)
            return
        }
        let syncContext = SyncRequestContext(
            inBackground: backgroundTimeRemainingIfInBackground() != nil,
            trigger: .recentWindow
        )
        noteUploadStarted(generation: generation)
        uploadCombinedPayload(
            payload: buildCombinedPayload(samples: chunks[index], knownFoodChildIds: knownFoodChildIds),
            endpoint: endpoint,
            credential: credential,
            generation: generation,
            syncContext: syncContext
        ) { [weak self] success in
            self?.noteUploadEnded(generation: generation, samples: chunks[index].count, sent: success)
            guard let self = self, success else {
                completion(false)
                return
            }
            self.uploadRecentWindowChunks(
                chunks,
                index: index + 1,
                knownFoodChildIds: knownFoodChildIds,
                endpoint: endpoint,
                credential: credential,
                generation: generation,
                completion: completion
            )
        }
    }

    /// Get stored credentials.
    public func getStoredCredentials() -> [String: Any?] {
        return [
            "userId": OpenWearablesHealthSdkKeychain.getUserId(),
            "accessToken": OpenWearablesHealthSdkKeychain.getAccessToken(),
            "refreshToken": OpenWearablesHealthSdkKeychain.getRefreshToken(),
            "apiKey": OpenWearablesHealthSdkKeychain.getApiKey(),
            "host": OpenWearablesHealthSdkKeychain.getHost(),
            "tokenRefreshURL": OpenWearablesHealthSdkKeychain.getCustomRefreshUrl(),
            "isSyncActive": OpenWearablesHealthSdkKeychain.isSyncActive()
        ]
    }
    
    // MARK: - Internal: Auto Restore
    
    private func autoRestoreSync() {
        guard userId != nil, hasAuth else {
            logMessage("Cannot auto-restore: no session")
            return
        }
        
        startBackgroundDelivery()
        startNetworkMonitoring()
        startProtectedDataMonitoring()
        startForegroundMonitoring()
        scheduleAppRefresh()
        scheduleProcessing()
        
        // Resume when there is a session with progress, but also when the initial
        // full export never completed (e.g. it was interrupted before its first
        // successful upload - such a session has no progress to detect).
        let fullDone = defaults.bool(forKey: fullDoneKey())
        if hasResumableSyncSession() || !fullDone {
            logMessage("Found interrupted sync, will resume...")
            syncAll(fullExport: false, trigger: .restore) {
                self.logMessage("Resumed sync completed")
            }
        }
        
        logMessage("Background sync auto-restored")
    }

    // MARK: - Internal: Authorization
    
    internal func requestAuthorizationInternal(completion: @escaping (Bool) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        
        let readTypes = Set(typesForAuthorization())
        logMessage("Requesting read-only auth for \(readTypes.count) types")
        
        healthStore.requestAuthorization(toShare: nil, read: readTypes) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }
    
    internal func getAuthCredential() -> String? {
        return authCredential
    }
    
    internal func getQueryableTypes() -> [HKSampleType] {
        queryableTypes(of: trackedTypes)
    }

    /// `getQueryableTypes()` for any set of tracked types (Rhise fork, for
    /// `typesForAuthorization(of:)`).
    internal func queryableTypes(of tracked: [HKSampleType]) -> [HKSampleType] {
        // Blood pressure is synced from the systolic and diastolic samples.
        // Food stays here: the correlation is queried for the parent meal, but
        // HealthKit refuses it in requestAuthorization (see typesForAuthorization).
        // Workout routes ride on the workout (`fetchWorkoutRoutes`), never as records.
        let disallowedIdentifiers: Set<String> = [
            HKCorrelationTypeIdentifier.bloodPressure.rawValue,
            HKSeriesType.workoutRoute().identifier
        ]
        
        return tracked.filter { type in
            !disallowedIdentifiers.contains(type.identifier)
        }
    }

    /// Types safe to pass to `HKHealthStore.requestAuthorization`.
    ///
    /// `HKCorrelationTypeIdentifierFood` (and blood pressure, already dropped by
    /// `getQueryableTypes`) cannot be authorized directly. HealthKit throws
    /// `NSInvalidArgumentException` if they are in the read set. Read access to a
    /// food correlation comes from the dietary quantity types it contains.
    /// The workout route type is not queried on its own but still needs read access.
    internal func typesForAuthorization() -> [HKSampleType] {
        typesForAuthorization(of: trackedTypes)
    }

    /// `typesForAuthorization()` for any set of tracked types, without tracking them (Rhise
    /// fork). The React Native bridge's authorization probe asks HealthKit about this set, so
    /// it asks about exactly what `requestAuthorization(types:)` requests for the same types.
    internal func typesForAuthorization(of tracked: [HKSampleType]) -> [HKSampleType] {
        queryableTypes(of: tracked).filter { type in
            type.identifier != HKCorrelationTypeIdentifier.food.rawValue
        } + tracked.filter { $0.identifier == HKSeriesType.workoutRoute().identifier }
    }

    // MARK: - Internal: Sync
    
    /// `onlyTypes` limits an incremental run to those type identifiers. It is ignored, and
    /// every type is synced, while a full export is unfinished or a session is left to resume.
    internal func syncAll(
        fullExport: Bool,
        trigger: SyncTrigger,
        onlyTypes: Set<String>? = nil,
        completion: @escaping () -> Void
    ) {
        guard !trackedTypes.isEmpty else {
            syncRunLog.skip(.noTypes, trigger: trigger)
            completion()
            return
        }

        guard self.hasAuth else {
            syncRunLog.skip(.notSignedIn, trigger: trigger)
            self.logMessage("No auth credential for sync")
            completion()
            return
        }
        self.collectAllData(
            fullExport: fullExport,
            isBackground: false,
            trigger: trigger,
            onlyTypes: onlyTypes,
            completion: completion
        )
    }
    
    /// Schedules an observer sync of the types whose observers fired. Triggers within
    /// `observerSyncDebounce` of each other share one run; `changedType == nil` asks for
    /// every type.
    internal func triggerCombinedSync(changedType: HKSampleType? = nil) {
        if isInitialSyncInProgress {
            logMessage("Skipping - initial sync in progress")
            return
        }
        
        beginObserverBgTaskIfNeeded()
        setObserverSyncPending(true)
        
        syncDebounceQueue.async { [weak self] in
            guard let self = self else { return }
            if let changedType = changedType {
                self.pendingChangedTypes.insert(changedType.identifier)
            } else {
                self.pendingSyncOfAllTypes = true
            }
            self.scheduleObserverSync(after: OpenWearablesHealthSDK.observerSyncDebounce, retriesLeft: OpenWearablesHealthSDK.observerSyncMaxRetries)
        }
    }

    /// Runs on `syncDebounceQueue`. A run already in the slot may have read the changed
    /// types before their new samples arrived, so instead of being dropped the observer
    /// sync looks again a few times; after that the changed types wait for the next
    /// trigger, foreground sync or background task, which sync every type.
    private func scheduleObserverSync(after delay: TimeInterval, retriesLeft: Int) {
        pendingSyncWorkItem?.cancel()
        
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.isSyncInProgress && retriesLeft > 0 {
                self.scheduleObserverSync(after: OpenWearablesHealthSDK.observerSyncRetryDelay, retriesLeft: retriesLeft - 1)
                return
            }
            let onlyTypes: Set<String>? = self.pendingSyncOfAllTypes ? nil : self.pendingChangedTypes
            self.pendingChangedTypes.removeAll()
            self.pendingSyncOfAllTypes = false
            self.setObserverSyncPending(false)
            self.syncAll(fullExport: false, trigger: .healthKitObserver, onlyTypes: onlyTypes) {
                // A trigger that found another run in the slot leaves the assertion to
                // that run, which ends it from `finishSync` when it unwinds.
                self.endObserverBgTaskIfIdle()
            }
        }
        
        pendingSyncWorkItem = workItem
        syncDebounceQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
    
    private func beginObserverBgTaskIfNeeded() {
        observerBgTaskLock.lock()
        defer { observerBgTaskLock.unlock() }
        guard observerBgTask == .invalid else { return }
        observerBgTask = backgroundTaskHost.beginBackgroundTask(withName: "health_combined_sync") { [weak self] in
            guard let self = self else { return }
            self.logMessage("Background task expired - cancelling in-flight uploads")
            self.cancelInFlightSyncUploads(reason: "backgroundExpiration")
            self.endObserverBgTask()
        }
    }

    private func setObserverSyncPending(_ pending: Bool) {
        observerBgTaskLock.lock()
        observerSyncPending = pending
        observerBgTaskLock.unlock()
    }

    private func endObserverBgTask() {
        observerBgTaskLock.lock()
        let identifier = observerBgTask
        observerBgTask = .invalid
        observerSyncPending = false
        observerBgTaskLock.unlock()
        if identifier != .invalid {
            backgroundTaskHost.endBackgroundTask(identifier)
        }
    }

    /// Ends the observer assertion unless a run still owns the sync slot or an observer sync
    /// is waiting to start. Must not be called while holding `syncLock`.
    internal func endObserverBgTaskIfIdle() {
        guard !isSyncInProgress else { return }
        observerBgTaskLock.lock()
        let pending = observerSyncPending
        observerBgTaskLock.unlock()
        guard !pending else { return }
        endObserverBgTask()
    }

    internal var hasObserverBgTask: Bool {
        observerBgTaskLock.lock()
        defer { observerBgTaskLock.unlock() }
        return observerBgTask != .invalid
    }
    internal func collectAllData(
        fullExport: Bool,
        isBackground: Bool,
        trigger: SyncTrigger,
        onlyTypes: Set<String>? = nil,
        completion: @escaping () -> Void
    ) {
        guard let generation = beginSyncRun(trigger: trigger) else {
            logMessage("Sync in progress, skipping")
            completion()
            return
        }
        
        guard HKHealthStore.isHealthDataAvailable() else {
            logMessage("HealthKit not available")
            noteOutcome(.healthKitUnavailable, generation: generation)
            finishSync(generation: generation)
            completion()
            return
        }
        
        guard self.authCredential != nil, let endpoint = self.syncEndpoint else {
            logMessage("No auth credential or endpoint")
            noteOutcome(.notSignedIn, generation: generation)
            finishSync(generation: generation)
            completion()
            return
        }
        
        let allQueryableTypes = getQueryableTypes()
        guard !allQueryableTypes.isEmpty else {
            logMessage("No queryable types")
            noteOutcome(.noTypes, generation: generation)
            finishSync(generation: generation)
            completion()
            return
        }
        
        let existingState = loadSyncState()
        let fullDone = defaults.bool(forKey: fullDoneKey())
        
        let queryableTypes = typesForRun(
            allQueryableTypes,
            onlyTypes: onlyTypes,
            requestedFullExport: fullExport,
            existingState: existingState,
            initialExportDone: fullDone
        )
        guard !queryableTypes.isEmpty else {
            logMessage("No changed type is tracked - nothing to sync")
            noteOutcome(.noTypes, generation: generation)
            finishSync(generation: generation)
            completion()
            return
        }
        
        let typeNames = queryableTypes.map { shortTypeName($0.identifier) }.joined(separator: ", ")
        logMessage("Types to sync (\(queryableTypes.count)): \(typeNames)")
        syncRunLog.update(generation: generation) { $0.typesTotal = queryableTypes.count }

        if let statusCode = existingState?.permanentFailureStatusCode {
            logMessage("Sync remains paused after permanent HTTP \(statusCode); clear or reset the sync session to retry")
            noteOutcome(.paused, generation: generation)
            finishSync(generation: generation)
            completion()
            return
        }

        let effectiveFullExport: Bool
        if let state = existingState, state.fullExport {
            effectiveFullExport = true
        } else if !fullDone {
            effectiveFullExport = true
        } else {
            effectiveFullExport = fullExport
        }
        if effectiveFullExport && !fullExport {
            logMessage("Escalating to full export (initial export not completed yet)")
        }
        
        var startsNewFullExport = false
        if let state = existingState, state.fullExport == effectiveFullExport {
            if state.hasProgress {
                logMessage("Resuming sync (fullExport: \(effectiveFullExport), \(state.totalSentCount) already sent, \(state.completedTypes.count) types done)")
            } else {
                logMessage("Continuing sync session (fullExport: \(effectiveFullExport), no progress yet)")
            }
        } else {
            if let state = existingState {
                logMessage("Replacing session (fullExport: \(state.fullExport)) - starting streaming sync (fullExport: \(effectiveFullExport))")
            } else {
                logMessage("Starting streaming sync (fullExport: \(effectiveFullExport), \(queryableTypes.count) types)")
            }
            _ = startNewSyncState(fullExport: effectiveFullExport, types: queryableTypes)
            // A new full export sends the history: learn first which zones it was recorded in.
            startsNewFullExport = effectiveFullExport
        }
        
        let syncStartTime = Date()
        
        let startRoundRobin: () -> Void = { [weak self] in
            guard let self = self else { return }
            if effectiveFullExport {
                self.fullSyncStartTime = syncStartTime
            }
            self.processTypesRoundRobin(
                types: queryableTypes,
                fullExport: effectiveFullExport,
                endpoint: endpoint,
                isBackground: isBackground,
                trigger: trigger,
                generation: generation
            ) { [weak self] allTypesCompleted in
                guard let self = self else { return }
                
                if effectiveFullExport && !allTypesCompleted {
                    let durationMs = Int(Date().timeIntervalSince(syncStartTime) * 1000)
                    let state = self.loadSyncState()
                    for type in queryableTypes {
                        let typeId = type.identifier
                        if !(state?.completedTypes.contains(typeId) ?? false) {
                            let recordCount = state?.typeProgress[typeId]?.sentCount ?? 0
                            if recordCount > 0 {
                                self.sendTypeEndLog(type: typeId, success: false, recordCount: recordCount, durationMs: durationMs)
                            }
                        }
                    }
                }
                
                let finish = {
                    self.fullSyncStartTime = nil
                    self.finishSync(generation: generation)
                    completion()
                }
                guard allTypesCompleted else {
                    self.logMessage("Sync incomplete - will resume remaining types later")
                    self.deletionStore().flush()
                    finish()
                    return
                }
                // Finalized after maintenance, so its day resends join this sync session.
                self.runDeletionMaintenance(
                    types: queryableTypes, endpoint: endpoint, generation: generation, trigger: trigger
                ) {
                    guard !self.isSyncCancelled(generation: generation) else {
                        self.finishSync(generation: generation)
                        completion()
                        return
                    }
                    self.noteOutcome(.completed, generation: generation)
                    self.finalizeSyncState()
                    finish()
                }
            }
        }
        
        if startsNewFullExport {
            seedZoneHistory(types: queryableTypes) { [weak self] in
                self?.startFullExportOrRoundRobin(
                    fullExport: effectiveFullExport, types: queryableTypes, existingState: existingState, start: startRoundRobin
                )
            }
        } else {
            startFullExportOrRoundRobin(
                fullExport: effectiveFullExport, types: queryableTypes, existingState: existingState, start: startRoundRobin
            )
        }
    }

    private func startFullExportOrRoundRobin(
        fullExport effectiveFullExport: Bool,
        types queryableTypes: [HKSampleType],
        existingState: SyncState?,
        start startRoundRobin: @escaping () -> Void
    ) {
        if effectiveFullExport {
            let startDate = syncStartDate()
            let endDate = Date()
            // Counts come from SyncState (already sent), not a HealthKit scan — that
            // scan was the CPU/thermal spike on sync start. Fresh sessions report 0.
            var typeCounts: [String: Int] = [:]
            if let state = existingState {
                for type in queryableTypes {
                    typeCounts[type.identifier] = state.typeProgress[type.identifier]?.sentCount ?? 0
                }
            }
            sendSyncStartLog(types: queryableTypes, typeCounts: typeCounts, startDate: startDate, endDate: endDate) {
                startRoundRobin()
            }
        } else {
            startRoundRobin()
        }
    }
    /// The types one run reads. A run limited to the types whose observers fired reads only
    /// those, and only when it would start a fresh incremental session: an unfinished full
    /// export or a session left to resume keeps every type, so finishing it never drops the
    /// cursors of a type left out. Anchors are kept per type, so a type that is not read
    /// keeps its place for the next run.
    internal func typesForRun(
        _ types: [HKSampleType],
        onlyTypes: Set<String>?,
        requestedFullExport: Bool,
        existingState: SyncState?,
        initialExportDone: Bool
    ) -> [HKSampleType] {
        guard let onlyTypes = onlyTypes else { return types }
        guard existingState == nil else { return types }
        guard !resolveFullExport(
            requestedFullExport: requestedFullExport,
            existingState: existingState,
            initialExportDone: initialExportDone
        ) else { return types }
        var wanted = onlyTypes
        // Food correlations are not observed directly by HealthKit, and `fetchFoodChildIds`
        // leaves dietary children of a food correlation to the food query. Pull `food` into
        // any dietary observer wake so the parent meal and its children upload together.
        if wanted.contains(where: { $0.hasPrefix("HKQuantityTypeIdentifierDietary") }) {
            wanted.insert(HKCorrelationTypeIdentifier.food.rawValue)
        }
        return types.filter { wanted.contains($0.identifier) }
    }

    /// Resolve the requested mode without ever replacing an unfinished full
    /// export with an incremental session. Kept separate so the regression can
    /// be verified without requiring a live HealthKit store.
    internal func resolveFullExport(
        requestedFullExport: Bool,
        existingState: SyncState?,
        initialExportDone: Bool
    ) -> Bool {
        if existingState?.fullExport == true {
            return true
        }
        if !initialExportDone {
            return true
        }
        return requestedFullExport
    }

    // MARK: - Round-Robin Sync Orchestration
    
    private class RoundRobinState {
        var olderThanCursors: [String: Date] = [:]
        var anchorCursors: [String: HKQueryAnchor] = [:]
        var completedTypes: Set<String> = []
        /// Sync run this state belongs to, so late callbacks can tell whether they are stale.
        let generation: Int
        /// Whether the caller already knows it runs in the background (BG tasks do).
        let declaredBackground: Bool
        /// What started this run; sent with every upload.
        let trigger: SyncTrigger

        init(generation: Int, declaredBackground: Bool, trigger: SyncTrigger) {
            self.generation = generation
            self.declaredBackground = declaredBackground
            self.trigger = trigger
        }
    }
    
    /// Chunk size for the next round.
    ///
    /// Call sites are an unreliable source: observer-driven syncs, unlock resumes and
    /// network resumes all run with `isBackground: false` while the app is suspended
    /// or about to be, and a 2000-record round is ~1.3 MB - too much for a ~30s task
    /// assertion. Re-checked every round because the app can change state mid-sync.
    private func currentChunkLimit(declaredBackground: Bool) -> Int {
        let inBackground = declaredBackground || backgroundTimeRemainingIfInBackground() != nil
        return inBackground ? backgroundChunkSize : recordsPerChunk
    }
    
    private func processTypesRoundRobin(
        types: [HKSampleType],
        fullExport: Bool,
        endpoint: URL,
        isBackground: Bool,
        trigger: SyncTrigger,
        generation: Int,
        completion: @escaping (Bool) -> Void
    ) {
        let rrState = RoundRobinState(generation: generation, declaredBackground: isBackground, trigger: trigger)
        
        let resumeInfo = getResumeCursors()
        rrState.completedTypes = resumeInfo.completedTypes
        rrState.olderThanCursors = resumeInfo.olderThanCursors
        for (id, data) in resumeInfo.anchorDataCursors {
            if let anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data) {
                rrState.anchorCursors[id] = anchor
            }
        }
        
        if !fullExport {
            let fullDone = defaults.bool(forKey: fullDoneKey())
            for type in types where !rrState.completedTypes.contains(type.identifier) && rrState.anchorCursors[type.identifier] == nil {
                if let anchor = loadAnchor(for: type) {
                    rrState.anchorCursors[type.identifier] = anchor
                } else if !fullDone {
                    logMessage("\(shortTypeName(type.identifier)): no anchor and full export not completed - skipping incremental for this type")
                    rrState.completedTypes.insert(type.identifier)
                }
            }
        }
        
        processNextRound(
            types: types, fullExport: fullExport, endpoint: endpoint,
            rrState: rrState, completion: completion
        )
    }
    
    // MARK: - Round result for accumulating fetched data
    
    private struct TypeRoundResult {
        let type: HKSampleType
        let samples: [HKSample]
        let count: Int
        let nextOlderThan: Date?
        let newAnchor: HKQueryAnchor?
        let anchorData: Data?
        let isDone: Bool
    }
    
    // MARK: - Round-Robin with combined payloads
    
    private func processNextRound(
        types: [HKSampleType], fullExport: Bool, endpoint: URL,
        rrState: RoundRobinState,
        completion: @escaping (Bool) -> Void
    ) {
        if isSyncCancelled(generation: rrState.generation) {
            logMessage("Sync cancelled - stopping round-robin")
            completion(false)
            return
        }
        
        let incompleteTypes = types.filter { !rrState.completedTypes.contains($0.identifier) }
        if incompleteTypes.isEmpty {
            completion(true)
            return
        }
        
        let chunkLimit = currentChunkLimit(declaredBackground: rrState.declaredBackground)
        let perTypeLimit = max(1, chunkLimit / incompleteTypes.count)
        
        // Phase 1: Fetch one chunk from each type (no network yet)
        fetchTypesInRound(
            types: incompleteTypes, index: 0, fullExport: fullExport,
            chunkLimit: perTypeLimit, rrState: rrState, accumulated: []
        ) { [weak self] success, results in
            guard let self = self else { completion(false); return }
            if !success { completion(false); return }
            if self.isSyncCancelled(generation: rrState.generation) {
                completion(false)
                return
            }
            
            // Update cursors for types that aren't done
            for result in results where !result.isDone {
                if fullExport {
                    rrState.olderThanCursors[result.type.identifier] = result.nextOlderThan
                } else if let anchor = result.newAnchor {
                    rrState.anchorCursors[result.type.identifier] = anchor
                }
            }
            
            // Mark empty/done types (no data to send) as complete immediately
            let emptyDone = results.filter { $0.samples.isEmpty && $0.isDone }
            for result in emptyDone {
                if !fullExport {
                    self.updateTypeProgress(typeIdentifier: result.type.identifier, sentInChunk: 0, isComplete: true, anchorData: result.anchorData)
                }
                rrState.completedTypes.insert(result.type.identifier)
                if fullExport { self.fireTypeCompletedLog(result.type.identifier) }
            }
            
            // Phase 2: Build combined payload from all types that returned data
            let withData = results.filter { !$0.samples.isEmpty }
            let allSamples = withData.flatMap { $0.samples }
            
            let doneTypesForAnchorCapture = results.filter { $0.isDone }.map { $0.type }
            
            if allSamples.isEmpty {
                if fullExport && !doneTypesForAnchorCapture.isEmpty {
                    self.captureAnchorsForDoneTypes(types: doneTypesForAnchorCapture, index: 0, rrState: rrState) { captureOk in
                        guard captureOk else { completion(false); return }
                        self.processNextRound(
                            types: types, fullExport: fullExport, endpoint: endpoint,
                            rrState: rrState, completion: completion
                        )
                    }
                } else {
                    self.processNextRound(
                        types: types, fullExport: fullExport, endpoint: endpoint,
                        rrState: rrState, completion: completion
                    )
                }
                return
            }
            
            guard let freshCredential = self.authCredential else {
                self.logMessage("No auth credential available for upload")
                self.noteOutcome(.notSignedIn, generation: rrState.generation)
                completion(false)
                return
            }
            
            // When the app runs in the background it lives on a ~30s task assertion.
            // Don't start an upload that almost certainly cannot finish before
            // expiration. The margin is deliberately small (a chunk upload takes
            // ~1-3s) to use as much of the background window as possible: cursors
            // and anchors only advance on a server 2xx, so even if the very last
            // upload gets cut by expiration the batch is simply re-sent (and
            // deduplicated server-side) when the sync resumes.
            if let remaining = self.backgroundTimeRemainingIfInBackground(), remaining < 5 {
                self.logMessage("Background time low (\(Int(remaining))s left) - pausing sync before next upload")
                self.noteOutcome(.backgroundTimeLow, generation: rrState.generation)
                completion(false)
                return
            }
            
            self.fetchFoodChildIds(forLooseDietaryIn: allSamples) { [weak self] knownFoodChildIds in
                guard let self = self else { completion(false); return }
                if self.isSyncCancelled(generation: rrState.generation) {
                    completion(false)
                    return
                }

                self.fetchWorkoutRoutes(for: allSamples) { [weak self] workoutRoutes in
                    guard let self = self else { completion(false); return }
                    if self.isSyncCancelled(generation: rrState.generation) {
                        completion(false)
                        return
                    }

                    let payload = self.buildCombinedPayload(
                        samples: allSamples, knownFoodChildIds: knownFoodChildIds, workoutRoutes: workoutRoutes
                    )
                    // The actual app state, not `declaredBackground`: observer and resume
                    // syncs are declared foreground but usually run while suspended.
                    let syncContext = SyncRequestContext(
                        inBackground: self.backgroundTimeRemainingIfInBackground() != nil,
                        trigger: rrState.trigger
                    )

                    self.noteUploadStarted(generation: rrState.generation)
                    self.uploadCombinedPayload(
                        payload: payload, endpoint: endpoint, credential: freshCredential,
                        generation: rrState.generation, syncContext: syncContext
                    ) { [weak self] sendSuccess in
                        guard let self = self else { completion(false); return }
                        self.noteUploadEnded(generation: rrState.generation, samples: allSamples.count, sent: sendSuccess)
                        if !sendSuccess { completion(false); return }
                        if self.isSyncCancelled(generation: rrState.generation) {
                            completion(false)
                            return
                        }

                        // Phase 3: Update progress for all types that had data
                        for result in withData {
                            self.recordSyncedSamples(type: result.type, samples: result.samples)
                            if fullExport {
                                self.updateTypeProgress(
                                    typeIdentifier: result.type.identifier, sentInChunk: result.count,
                                    isComplete: false, anchorData: nil, olderThan: result.nextOlderThan
                                )
                            } else {
                                self.updateTypeProgress(
                                    typeIdentifier: result.type.identifier, sentInChunk: result.count,
                                    isComplete: result.isDone, anchorData: result.anchorData
                                )
                                if result.isDone {
                                    rrState.completedTypes.insert(result.type.identifier)
                                }
                            }
                        }

                        // Phase 4: For full export, capture anchors for done types
                        let fullExportDone = withData.filter { $0.isDone }.map { $0.type } + doneTypesForAnchorCapture.filter { t in !withData.contains(where: { $0.type == t }) }
                        if fullExport && !fullExportDone.isEmpty {
                            self.captureAnchorsForDoneTypes(types: fullExportDone, index: 0, rrState: rrState) { captureOk in
                                guard captureOk else { completion(false); return }
                                self.processNextRound(
                                    types: types, fullExport: fullExport, endpoint: endpoint,
                                    rrState: rrState, completion: completion
                                )
                            }
                        } else {
                            self.processNextRound(
                                types: types, fullExport: fullExport, endpoint: endpoint,
                                rrState: rrState, completion: completion
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Food parents of loose dietary samples

    /// Each type has its own cursor, so a dietary sample can come in a round where its
    /// food correlation does not (the food query returned it in another round). Look up
    /// the food correlations around such samples so the payload leaves them to the food
    /// query instead of also sending them as loose samples with no `parentId`.
    /// Returns an empty set when there is nothing to check or the lookup fails - the
    /// samples then go out loose, as before.
    private func fetchFoodChildIds(
        forLooseDietaryIn samples: [HKSample],
        completion: @escaping (Set<UUID>) -> Void
    ) {
        fetchFoodParents(forLooseDietaryIn: samples) { parents in
            completion(Set(parents.flatMap { $0.objects.map { $0.uuid } }))
        }
    }

    /// The food correlations HealthKit holds around the loose dietary samples in `samples`:
    /// the lookup behind `fetchFoodChildIds`, which `uploadRecentWindow` (Rhise fork) needs
    /// whole, to send a food that starts outside its window. Empty when there is nothing to
    /// check or the lookup fails.
    private func fetchFoodParents(
        forLooseDietaryIn samples: [HKSample],
        completion: @escaping ([HKCorrelation]) -> Void
    ) {
        // Without the food type tracked, nothing else would ever send these samples.
        guard let foodType = HKObjectType.correlationType(forIdentifier: .food),
              trackedTypes.contains(where: { $0.identifier == foodType.identifier }) else {
            completion([])
            return
        }

        let childIdsInRound = Set(samples
            .compactMap { $0 as? HKCorrelation }
            .filter { $0.correlationType.identifier == foodType.identifier }
            .flatMap { $0.objects.map { $0.uuid } })
        let looseDietary = samples
            .compactMap { $0 as? HKQuantitySample }
            .filter { $0.quantityType.identifier.hasPrefix("HKQuantityTypeIdentifierDietary") && !childIdsInRound.contains($0.uuid) }
        guard let start = looseDietary.map({ $0.startDate }).min(),
              let end = looseDietary.map({ $0.endDate }).max() else {
            completion([])
            return
        }

        // Children normally share the food's dates; the margin catches ones that don't.
        let margin: TimeInterval = 24 * 60 * 60
        let predicate = HKQuery.predicateForSamples(
            withStart: start.addingTimeInterval(-margin), end: end.addingTimeInterval(margin), options: []
        )
        let query = HKCorrelationQuery(type: foodType, predicate: predicate, samplePredicates: nil) {
            [weak self] _, correlations, error in
            if let error = error {
                self?.logMessage("food: parent lookup for \(looseDietary.count) dietary samples failed - \(error.localizedDescription)")
                completion([])
                return
            }
            completion(correlations ?? [])
        }
        healthStore.execute(query)
    }

    // MARK: - Workout routes

    /// Upper bound for reading the routes of one round. A 1 h route is ~3600 locations
    /// and normally reads well under a second; the cap keeps a slow HealthKit from
    /// holding the round (and, in the background, the task assertion).
    internal static let workoutRouteFetchBudget: TimeInterval = 10

    /// Workouts per round while routes are read. The record chunk counts a workout as
    /// one item, but with its route it is ~0.25 MB per hour of GPS, so a 2000-record
    /// round of a full export carried 150+ routes (~65 MB) in one upload. Five keeps a
    /// round at a few MB even for long hikes.
    internal static let workoutsPerRoundWithRoutes = 5

    internal var tracksWorkoutRoutes: Bool {
        let routeIdentifier = HKSeriesType.workoutRoute().identifier
        return trackedTypes.contains { $0.identifier == routeIdentifier }
    }

    /// Chunk limit for one type in a round: the shared per-type limit, lowered for
    /// workouts while their routes are sent along.
    internal func roundChunkLimit(for type: HKSampleType, perTypeLimit: Int) -> Int {
        guard type.identifier == HKObjectType.workoutType().identifier, tracksWorkoutRoutes else {
            return perTypeLimit
        }
        return min(perTypeLimit, Self.workoutsPerRoundWithRoutes)
    }

    /// Reads the `HKWorkoutRoute` locations of every workout in the round, keyed by
    /// workout UUID. Only runs when `.workoutRoute` is tracked. A workout without a
    /// route, a failed query or one still running when the budget runs out is left out
    /// of the result, so that workout is sent with `route: null` and the round goes on.
    /// The workout cursor advances either way, so such a route is not re-sent later.
    private func fetchWorkoutRoutes(
        for samples: [HKSample],
        completion: @escaping ([UUID: [CLLocation]]) -> Void
    ) {
        let routeType = HKSeriesType.workoutRoute()
        let workouts = samples.compactMap { $0 as? HKWorkout }
        guard !workouts.isEmpty, tracksWorkoutRoutes else {
            completion([:])
            return
        }

        // In the background leave room for the upload (it needs >= 5 s, see processNextRound).
        var budget = Self.workoutRouteFetchBudget
        if let remaining = backgroundTimeRemainingIfInBackground() {
            budget = max(1, min(budget, remaining - 8))
        }

        let lock = NSLock()
        var routes: [UUID: [CLLocation]] = [:]
        var queries: [HKQuery] = []
        var pending = workouts.count
        var finished = false

        let finish: () -> Void = { [weak self] in
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let result = routes
            let stillRunning = queries
            let missing = pending
            lock.unlock()
            if missing > 0 {
                for query in stillRunning { self?.healthStore.stop(query) }
                self?.logMessage("route: \(missing) of \(workouts.count) workouts not read within \(Int(budget))s, sent without route")
            }
            completion(result)
        }
        let register: (HKQuery) -> Bool = { query in
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return false }
            queries.append(query)
            return true
        }
        let workoutDone: (UUID, [CLLocation]) -> Void = { id, locations in
            lock.lock()
            if !finished && !locations.isEmpty { routes[id] = locations }
            pending -= 1
            let allDone = pending == 0
            lock.unlock()
            if allDone { finish() }
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + budget, execute: finish)

        for workout in workouts {
            let routeQuery = HKSampleQuery(
                sampleType: routeType,
                predicate: HKQuery.predicateForObjects(from: workout),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { [weak self] _, results, error in
                let workoutRoutes = (results as? [HKWorkoutRoute]) ?? []
                guard let self = self, error == nil, !workoutRoutes.isEmpty else {
                    workoutDone(workout.uuid, [])
                    return
                }
                self.readLocations(of: workoutRoutes, register: register) { locations in
                    workoutDone(workout.uuid, locations)
                }
            }
            if register(routeQuery) { healthStore.execute(routeQuery) }
        }
    }

    /// Streams the locations of each route (HealthKit delivers them in batches) and
    /// concatenates them. A failed route contributes nothing.
    private func readLocations(
        of routes: [HKWorkoutRoute],
        register: @escaping (HKQuery) -> Bool,
        completion: @escaping ([CLLocation]) -> Void
    ) {
        let lock = NSLock()
        var locations: [CLLocation] = []
        var remaining = routes.count

        for route in routes {
            var routeLocations: [CLLocation] = []
            let query = HKWorkoutRouteQuery(route: route) { _, batch, done, error in
                if error == nil, let batch = batch { routeLocations.append(contentsOf: batch) }
                guard done || error != nil else { return }
                lock.lock()
                if error == nil { locations.append(contentsOf: routeLocations) }
                remaining -= 1
                let allDone = remaining == 0
                let result = locations
                lock.unlock()
                if allDone { completion(result) }
            }
            if register(query) { healthStore.execute(query) }
        }
    }

    // MARK: - Fetch all types in a round (no network, accumulates results)
    
    private func fetchTypesInRound(
        types: [HKSampleType], index: Int, fullExport: Bool,
        chunkLimit: Int, rrState: RoundRobinState,
        accumulated: [TypeRoundResult],
        completion: @escaping (Bool, [TypeRoundResult]) -> Void
    ) {
        guard index < types.count else {
            completion(true, accumulated)
            return
        }
        
        let type = types[index]
        let typeLimit = roundChunkLimit(for: type, perTypeLimit: chunkLimit)
        
        if fullExport {
            let cursor = rrState.olderThanCursors[type.identifier]
            fetchOneChunkNewestFirst(type: type, olderThan: cursor, chunkLimit: typeLimit, generation: rrState.generation) {
                [weak self] success, samples, nextOlderThan, isDone in
                guard let self = self else { completion(false, accumulated); return }
                if !success { completion(false, accumulated); return }
                
                let result = TypeRoundResult(
                    type: type, samples: samples, count: samples.count,
                    nextOlderThan: nextOlderThan, newAnchor: nil, anchorData: nil, isDone: isDone
                )
                self.fetchTypesInRound(
                    types: types, index: index + 1, fullExport: fullExport,
                    chunkLimit: chunkLimit, rrState: rrState,
                    accumulated: accumulated + [result], completion: completion
                )
            }
        } else {
            let anchor = rrState.anchorCursors[type.identifier]
            fetchOneChunkIncremental(type: type, anchor: anchor, chunkLimit: typeLimit, generation: rrState.generation) {
                [weak self] success, samples, newAnchor, anchorData, isDone in
                guard let self = self else { completion(false, accumulated); return }
                if !success { completion(false, accumulated); return }
                
                let result = TypeRoundResult(
                    type: type, samples: samples, count: samples.count,
                    nextOlderThan: nil, newAnchor: newAnchor, anchorData: anchorData, isDone: isDone
                )
                self.fetchTypesInRound(
                    types: types, index: index + 1, fullExport: fullExport,
                    chunkLimit: chunkLimit, rrState: rrState,
                    accumulated: accumulated + [result], completion: completion
                )
            }
        }
    }
    
    // MARK: - Capture anchors for completed full-export types
    
    private func captureAnchorsForDoneTypes(
        types: [HKSampleType], index: Int, rrState: RoundRobinState,
        completion: @escaping (Bool) -> Void
    ) {
        guard index < types.count else {
            completion(true)
            return
        }
        
        let type = types[index]
        // Also a HealthKit read, with the same way to hang. Not counted in `readsDone`.
        noteReadStarted(type.identifier, generation: rrState.generation)
        captureCurrentAnchor(for: type) { [weak self] outcome in
            guard let self = self else { completion(false); return }
            self.syncRunLog.update(generation: rrState.generation) { $0.readingType = nil }
            if self.isSyncCancelled(generation: rrState.generation) {
                completion(false)
                return
            }
            guard self.recordAnchorCapture(outcome, for: type.identifier) else {
                self.noteOutcome(
                    self.pendingSyncAfterUnlock ? .deviceLocked : .readFailed, generation: rrState.generation
                )
                completion(false)
                return
            }
            rrState.completedTypes.insert(type.identifier)
            self.captureAnchorsForDoneTypes(types: types, index: index + 1, rrState: rrState, completion: completion)
        }
    }

    /// Records how a done type's anchor capture came out, and says whether the export
    /// goes on to the next type.
    ///
    /// - A captured anchor completes the type with it; incremental sync continues from it.
    /// - An unreadable type completes without one. Nothing was read from it, so once
    ///   HealthKit allows it, incremental sync reads it from the start, which is the
    ///   export it never had. Leaving it incomplete paused every run at this type for
    ///   good: the initial export never finished and no new data was sent (RHISE-8003).
    /// - Anything else leaves the type incomplete and pauses the run. A readable type
    ///   completed without an anchor would make the next incremental sync re-crawl its
    ///   whole history oldest-first; on resume the type re-sends its last chunk
    ///   (deduplicated server-side) and retries the capture.
    internal func recordAnchorCapture(_ outcome: AnchorCaptureOutcome, for typeIdentifier: String) -> Bool {
        let name = shortTypeName(typeIdentifier)
        switch outcome {
        case .captured(let anchor):
            guard let anchorData = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else {
                logMessage("  \(name): anchor capture failed - leaving type incomplete, pausing sync")
                return false
            }
            updateTypeProgress(typeIdentifier: typeIdentifier, sentInChunk: 0, isComplete: true, anchorData: anchorData)
            fireTypeCompletedLog(typeIdentifier)
            logMessage("  \(name): complete (anchor captured)")
            return true
        case .unreadable:
            updateTypeProgress(typeIdentifier: typeIdentifier, sentInChunk: 0, isComplete: true, anchorData: nil)
            fireTypeCompletedLog(typeIdentifier)
            logMessage("  \(name): complete without an anchor (HealthKit cannot read it yet)")
            return true
        case .retryLater:
            logMessage("  \(name): anchor capture failed - leaving type incomplete, pausing sync")
            return false
        }
    }
    
    // MARK: - Fetch-Only Chunk Processors (no network)
    
    private func fetchOneChunkNewestFirst(
        type: HKSampleType, olderThan: Date?, chunkLimit: Int, generation: Int,
        completion: @escaping (_ success: Bool, _ samples: [HKSample], _ nextOlderThan: Date?, _ isDone: Bool) -> Void
    ) {
        if isSyncCancelled(generation: generation) { completion(false, [], nil, false); return }
        
        let startDate = syncStartDate()
        var predicate: NSPredicate? = nil
        if let olderThan = olderThan {
            predicate = HKQuery.predicateForSamples(withStart: startDate, end: olderThan, options: .strictEndDate)
        } else if startDate != nil {
            predicate = HKQuery.predicateForSamples(withStart: startDate, end: nil, options: [])
        }
        
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        
        let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: chunkLimit, sortDescriptors: [sortDescriptor]) {
            [weak self] _, samplesOrNil, error in
            autoreleasepool {
                guard let self = self else { completion(false, [], nil, false); return }
                self.noteReadEnded(type.identifier, generation: generation, samples: samplesOrNil?.count ?? 0, error: error)
                
                if self.isSyncCancelled(generation: generation) { completion(false, [], nil, false); return }
                
                if let error = error {
                    switch self.readFailure(of: error) {
                    case .retryAfterUnlock:
                        self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible - pausing sync")
                        self.pendingSyncAfterUnlock = true
                        self.noteOutcome(.deviceLocked, generation: generation)
                        completion(false, [], nil, false)
                    case .unreadable:
                        self.logMessage("\(self.shortTypeName(type.identifier)): \(error.localizedDescription) - skipping")
                        completion(true, [], nil, true)
                    case .retryLater:
                        // Not "done": the export would mark the type complete with the rest
                        // of its history unread. The cursor stays, the next run retries.
                        self.logMessage("\(self.shortTypeName(type.identifier)): \(error.localizedDescription) - pausing sync")
                        self.noteOutcome(.readFailed, generation: generation)
                        completion(false, [], nil, false)
                    }
                    return
                }
                
                let samples = samplesOrNil ?? []
                if samples.isEmpty {
                    self.logMessage("  \(self.shortTypeName(type.identifier)): all data sent (newest first)")
                    completion(true, [], nil, true)
                    return
                }
                
                let isLastChunk = samples.count < chunkLimit
                let nextOlderThan = isLastChunk ? nil : samples.last!.endDate
                self.logMessage("  \(self.shortTypeName(type.identifier)): \(samples.count) samples (newest first)")
                completion(true, samples, nextOlderThan, isLastChunk)
            }
        }
        
        noteReadStarted(type.identifier, generation: generation)
        healthStore.execute(query)
    }
    
    private func fetchOneChunkIncremental(
        type: HKSampleType, anchor: HKQueryAnchor?, chunkLimit: Int, generation: Int,
        completion: @escaping (_ success: Bool, _ samples: [HKSample], _ newAnchor: HKQueryAnchor?, _ anchorData: Data?, _ isDone: Bool) -> Void
    ) {
        if isSyncCancelled(generation: generation) { completion(false, [], nil, nil, false); return }
        
        let syncPredicate: NSPredicate? = {
            guard let start = syncStartDate() else { return nil }
            return HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        }()
        
        let query = HKAnchoredObjectQuery(type: type, predicate: syncPredicate, anchor: anchor, limit: chunkLimit) {
            [weak self] _, samplesOrNil, deletedObjects, newAnchor, error in
            autoreleasepool {
                guard let self = self else { completion(false, [], nil, nil, false); return }
                self.noteReadEnded(type.identifier, generation: generation, samples: samplesOrNil?.count ?? 0, error: error)
                
                if self.isSyncCancelled(generation: generation) { completion(false, [], nil, nil, false); return }
                
                if let error = error {
                    switch self.readFailure(of: error) {
                    case .retryAfterUnlock:
                        self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible - pausing sync")
                        self.pendingSyncAfterUnlock = true
                        self.noteOutcome(.deviceLocked, generation: generation)
                        completion(false, [], nil, nil, false)
                    case .unreadable, .retryLater:
                        // Skipping returns no anchor, so the saved one stays and the next run
                        // reads this type again; pausing would hold back every other type.
                        self.logMessage("\(self.shortTypeName(type.identifier)): \(error.localizedDescription) - skipping")
                        self.setDeletionQuerySucceeded(type, false)
                        completion(true, [], nil, nil, true)
                    }
                    return
                }
                self.setDeletionQuerySucceeded(type, true)
                
                let samples = samplesOrNil ?? []
                let deletedCount = deletedObjects?.count ?? 0
                
                var anchorData: Data? = nil
                if let newAnchor = newAnchor {
                    anchorData = try? NSKeyedArchiver.archivedData(withRootObject: newAnchor, requiringSecureCoding: true)
                }
                
                if samples.isEmpty && deletedCount == 0 {
                    self.logMessage("  \(self.shortTypeName(type.identifier)): complete")
                    completion(true, [], newAnchor, anchorData, true)
                    return
                }
                
                // Deleted objects count against the query limit. Ignoring them made a
                // chunk with samples + deletions look like the last one, so the anchor
                // for the remaining (unfetched) data was never advanced.
                let isLastChunk = (samples.count + deletedCount) < chunkLimit
                self.enqueueDeletions(type: type, objects: deletedObjects)
                self.logMessage("  \(self.shortTypeName(type.identifier)): \(samples.count) samples" + (deletedCount > 0 ? ", \(deletedCount) deleted" : ""))
                completion(true, samples, newAnchor, anchorData, isLastChunk)
            }
        }
        
        noteReadStarted(type.identifier, generation: generation)
        healthStore.execute(query)
    }
    
    // MARK: - Anchor Capture (for incremental sync after full export)
    
    private func captureCurrentAnchor(for type: HKSampleType, completion: @escaping (AnchorCaptureOutcome) -> Void) {
        logMessage("  \(shortTypeName(type.identifier)): saving anchor...")
        captureAnchorStep(type: type, anchor: nil, limit: 10000, store: deletionStore(), completion: completion)
    }
    
    private func captureAnchorStep(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, store: DeletionIndexStore, completion: @escaping (AnchorCaptureOutcome) -> Void) {
        let syncPredicate: NSPredicate? = {
            guard let start = syncStartDate() else { return nil }
            return HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        }()
        let query = HKAnchoredObjectQuery(type: type, predicate: syncPredicate, anchor: anchor, limit: limit) {
            [weak self] _, samples, deletedObjects, newAnchor, error in
            guard let self = self else { completion(.retryLater); return }
            
            if let error = error {
                // A failed step never returns a partial anchor: the caller would keep it
                // and the next incremental sync would miss what lies past it.
                switch self.readFailure(of: error) {
                case .retryAfterUnlock:
                    self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible during anchor capture - will retry after unlock")
                    self.pendingSyncAfterUnlock = true
                    completion(.retryLater)
                case .unreadable:
                    self.logMessage("\(self.shortTypeName(type.identifier)): anchor capture failed - \(error.localizedDescription)")
                    completion(.unreadable)
                case .retryLater:
                    self.logMessage("\(self.shortTypeName(type.identifier)): anchor capture failed - \(error.localizedDescription)")
                    completion(.retryLater)
                }
                return
            }
            self.enqueueDeletions(type: type, objects: deletedObjects, store: store)
            
            // Deleted objects count against the query limit too. Ignoring them made
            // the recursion stop early with an anchor that wasn't fully advanced.
            let count = (samples?.count ?? 0) + (deletedObjects?.count ?? 0)
            if count >= limit {
                self.captureAnchorStep(type: type, anchor: newAnchor, limit: limit, store: store, completion: completion)
            } else if let newAnchor = newAnchor {
                completion(.captured(newAnchor))
            } else {
                completion(.retryLater)
            }
        }
        healthStore.execute(query)
    }
    
    
    // MARK: - Sync run lifecycle
    
    /// Claims the sync slot for a new run and returns its generation, or nil when
    /// another run still owns it.
    internal func beginSyncRun(trigger: SyncTrigger? = nil) -> Int? {
        syncLock.lock()
        
        var takeOverStaleRun = false
        if isSyncing {
            // Only after cancelSync(): a HealthKit callback that never arrives
            // without a cancel still holds the slot until process death. That is
            // preferable to silently starting a second writer on SyncState.
            guard let requestedAt = cancelRequestedAt,
                  Date().timeIntervalSince(requestedAt) > OpenWearablesHealthSDK.cancelledSyncTakeoverDelay else {
                syncLock.unlock()
                syncRunLog.skip(.busy, trigger: trigger)
                return nil
            }
            takeOverStaleRun = true
            NSLog("[OpenWearablesHealthSDK] Cancelled sync did not unwind - taking over the sync slot")
        }
        
        syncGeneration += 1
        isSyncing = true
        cancelRequestedAt = nil
        let generation = syncGeneration
        syncLock.unlock()
        syncRunLog.begin(generation: generation, trigger: trigger)
        
        if takeOverStaleRun {
            cancelInFlightSyncUploads(reason: "syncTakeover")
        }
        return generation
    }
    
    /// True once this run has been cancelled, or once a newer run has taken the slot.
    internal func isSyncCancelled(generation: Int) -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return generation <= cancelledGeneration || generation != syncGeneration
    }
    
    /// Releases the sync slot. A run that has already lost the slot to a newer one
    /// must not clear it, otherwise it would let a third run start on top of a live one.
    internal func finishSync(generation: Int) {
        syncLock.lock()
        guard generation == syncGeneration else {
            syncLock.unlock()
            return
        }
        // Before the slot is free, so the next run never finds this one still open.
        syncRunLog.end(generation: generation, cancelled: generation <= cancelledGeneration)
        isSyncing = false
        isInitialSyncInProgress = false
        cancelRequestedAt = nil
        syncLock.unlock()

        // The run that owned the slot is done; the observer assertion it kept alive is not
        // needed any more, whichever trigger began it.
        endObserverBgTaskIfIdle()
    }
    
    /// Returns the remaining background execution time when the app is in the
    /// background, or `nil` when it is active (foreground has no time limit).
    /// UIApplication state must be read on the main thread; sync uploads complete
    /// on the main queue, so guard against deadlocking with `Thread.isMainThread`.
    internal func backgroundTimeRemainingIfInBackground() -> TimeInterval? {
        let read: () -> TimeInterval? = {
            guard UIApplication.shared.applicationState == .background else { return nil }
            return UIApplication.shared.backgroundTimeRemaining
        }
        if Thread.isMainThread {
            return read()
        }
        return DispatchQueue.main.sync(execute: read)
    }
    
    // MARK: - Sync-owned upload tracking
    
    internal func trackSyncUpload(_ task: URLSessionTask, requestId: String) {
        syncUploadTasksLock.lock()
        syncUploadTasks[requestId] = task
        syncUploadTasksLock.unlock()
    }
    
    @discardableResult
    internal func untrackSyncUpload(requestId: String) -> URLSessionTask? {
        syncUploadTasksLock.lock()
        defer { syncUploadTasksLock.unlock() }
        return syncUploadTasks.removeValue(forKey: requestId)
    }
    
    /// Cancels the uploads the sync path owns. Called from BG task expiration handlers
    /// so requests are terminated cleanly instead of being frozen mid-transfer when the
    /// app gets suspended (which leaves the server with a dangling connection).
    ///
    /// Only sync uploads are cancelled: token refreshes and telemetry share the
    /// foreground session, and cancelling a refresh surfaces as a `.networkError`.
    internal func cancelInFlightSyncUploads(reason: String) {
        syncUploadTasksLock.lock()
        let tasks = Array(syncUploadTasks.values)
        syncUploadTasksLock.unlock()
        
        guard !tasks.isEmpty else { return }
        
        syncLock.lock()
        lastCancellation = (reason: reason, at: Date())
        syncLock.unlock()
        
        for task in tasks { task.cancel() }
    }
    
    /// Best-effort attribution for an `NSURLErrorCancelled`: a cancellation the SDK
    /// issued moments ago, or one URLSession delivered on its own (app suspension,
    /// connection reset).
    internal func cancellationAttribution() -> String {
        syncLock.lock()
        defer { syncLock.unlock() }
        guard let last = lastCancellation, Date().timeIntervalSince(last.at) < 10 else { return "system" }
        return last.reason
    }
    
    internal func cancelSync() {
        logMessage("Cancelling sync...")
        
        syncLock.lock()
        cancelledGeneration = syncGeneration
        cancelRequestedAt = Date()
        isInitialSyncInProgress = false
        syncLock.unlock()
        
        pendingSyncWorkItem?.cancel()
        pendingSyncWorkItem = nil
        
        // `isSyncing` stays set until the running loop reaches a checkpoint and unwinds
        // through `finishSync(generation:)`. Clearing it here would let a second sync
        // start on top of a live one, both writing the same SyncState file.
        cancelInFlightSyncUploads(reason: "cancelSync")
        
        // The background session carries outbox uploads only, so cancelling all of its
        // tasks is targeted. `signOut()` relies on this to stop uploads for a user who
        // is on their way out.
        session.getAllTasks { tasks in
            for task in tasks { task.cancel() }
        }
        
        endObserverBgTask()
        
        logMessage("Sync cancelled")
    }
    
    // MARK: - Logging
    
    /// Sets the log level. Convenience wrapper for Objective-C / Flutter bridge.
    public func setLogLevel(_ level: OWLogLevel) {
        self.logLevel = level
    }
    
    /// Whether `logMessage` would emit anything. Callers that have to do real work to
    /// build a message (payload summaries) must check this first.
    internal var isLoggingEnabled: Bool {
        switch logLevel {
        case .none:
            return false
        case .always:
            return true
        case .debug:
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
    }
    
    internal func logMessage(_ message: String) {
        guard isLoggingEnabled else { return }
        NSLog("[OpenWearablesHealthSDK] %@", message)
        onLog?(message)
    }
    
    /// Emits a diagnostic that must survive release builds, where the default
    /// `.debug` level silences `logMessage`. Used for upload outcomes: they are the
    /// records needed to explain a failed sync after the fact.
    internal func logDiagnostic(_ message: String) {
        guard logLevel != .none else { return }
        NSLog("[OpenWearablesHealthSDK] %@", message)
        onLog?(message)
    }
    
    /// Records how one upload attempt ended.
    ///
    /// `countOfBytesSent` against `countOfBytesExpectedToSend` is the field that
    /// separates "never started" from "cut off partway", which is the distinction the
    /// server-side `ClientDisconnect` reports cannot make. `NSURLErrorCancelled` is
    /// logged like any other failure - it is the code the SDK sees when the app is
    /// suspended mid-upload, so suppressing it hides the failures worth investigating.
    internal func logUploadOutcome(
        stage: String,
        requestId: String,
        declaredBytes: Int,
        task: URLSessionTask?,
        statusCode: Int?,
        error: Error?
    ) {
        var fields = ["upload=\(stage)", "req=\(requestId)", "bytes=\(declaredBytes)"]
        
        if let task = task {
            fields.append("sent=\(task.countOfBytesSent)/\(task.countOfBytesExpectedToSend)")
        }
        if let statusCode = statusCode {
            fields.append("status=\(statusCode)")
        }
        
        var isFailure = statusCode.map { !(200...299).contains($0) } ?? true
        
        if let error = error as NSError? {
            isFailure = true
            fields.append("error=\(error.domain)(\(error.code))")
            if error.code == NSURLErrorCancelled {
                fields.append("cancelledBy=\(cancellationAttribution())")
            }
        }
        
        let message = fields.joined(separator: " ")
        if isFailure {
            logDiagnostic(message)
        } else {
            logMessage(message)
        }
    }
    
    // MARK: - Token Refresh
    
    internal func attemptTokenRefresh(completion: @escaping (TokenRefreshResult) -> Void) {
        tokenRefreshLock.lock()
        
        if isRefreshingToken {
            tokenRefreshCallbacks.append(completion)
            tokenRefreshLock.unlock()
            return
        }
        
        guard let refreshToken = self.refreshToken, let url = self.tokenRefreshEndpoint else {
            tokenRefreshLock.unlock()
            logMessage("Token refresh failed: no credentials or refresh URL")
            completion(.authFailure)
            return
        }
        
        isRefreshingToken = true
        tokenRefreshCallbacks.append(completion)
        tokenRefreshLock.unlock()
        
        var req = buildRequest(url: url, credential: nil, requestId: UUID().uuidString)
        
        let body: [String: String] = ["refresh_token": refreshToken]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            logMessage("Token refresh failed: serialization error")
            finishTokenRefresh(result: .networkError)
            return
        }
        req.httpBody = bodyData
        
        let task = foregroundSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            
            if let error = error {
                self.logMessage("Token refresh failed: \(error.localizedDescription)")
                self.finishTokenRefresh(result: .networkError)
                return
            }
            
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            
            if (401...403).contains(statusCode) {
                self.logMessage("Token refresh rejected: HTTP \(statusCode)")
                self.finishTokenRefresh(result: .authFailure)
                return
            }
            
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode),
                  let data = data else {
                self.logMessage("Token refresh failed: HTTP \(statusCode)")
                self.finishTokenRefresh(result: .networkError)
                return
            }
            
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let newAccessToken = json["access_token"] as? String else {
                self.logMessage("Token refresh failed: invalid response body")
                self.finishTokenRefresh(result: .networkError)
                return
            }
            
            let newRefreshToken = json["refresh_token"] as? String
            OpenWearablesHealthSdkKeychain.updateTokens(accessToken: newAccessToken, refreshToken: newRefreshToken)
            self.logMessage("Token refresh: HTTP \(statusCode)")
            self.finishTokenRefresh(result: .success)
        }
        
        holdTokenRefresh(task)
        task.resume()
    }

    /// Keeps the process running until the refresh response is read and stored. The server
    /// rotates the refresh token as soon as the request reaches it, so a response lost to
    /// suspension leaves the Keychain holding a token the server has already replaced.
    private func holdTokenRefresh(_ task: URLSessionDataTask) {
        let identifier = backgroundTaskHost.beginBackgroundTask(withName: "ow_token_refresh") { [weak self] in
            self?.expireTokenRefreshHold()
        }
        tokenRefreshLock.lock()
        tokenRefreshBgTask = identifier
        tokenRefreshTask = task
        tokenRefreshLock.unlock()
    }

    /// iOS is about to suspend the app: cancel the refresh so its callback runs now, as a
    /// network error, instead of after the next wake, and give the assertion back.
    private func expireTokenRefreshHold() {
        tokenRefreshLock.lock()
        let identifier = tokenRefreshBgTask
        let task = tokenRefreshTask
        tokenRefreshBgTask = .invalid
        tokenRefreshTask = nil
        tokenRefreshLock.unlock()

        logMessage("Token refresh background time expired - cancelling the refresh")
        task?.cancel()
        if identifier != .invalid {
            backgroundTaskHost.endBackgroundTask(identifier)
        }
    }
    
    private func finishTokenRefresh(result: TokenRefreshResult) {
        tokenRefreshLock.lock()
        let callbacks = tokenRefreshCallbacks
        tokenRefreshCallbacks = []
        isRefreshingToken = false
        let identifier = tokenRefreshBgTask
        tokenRefreshBgTask = .invalid
        tokenRefreshTask = nil
        tokenRefreshLock.unlock()
        
        for callback in callbacks {
            callback(result)
        }
        // Ended after the callbacks so the retry they start begins while the app still runs.
        if identifier != .invalid {
            backgroundTaskHost.endBackgroundTask(identifier)
        }
    }
    
    // MARK: - Auth Error Emission
    
    internal func emitAuthError(statusCode: Int) {
        logMessage("Auth error: HTTP \(statusCode) - token invalid")
        onAuthError?(statusCode, "Unauthorized - please re-authenticate")
    }
    
    // MARK: - Payload Logging
    
    internal func logPayloadSummary(_ data: Data, label: String) {
        // Building the summary re-parses the whole payload (~1.3 MB per round), so it
        // must not run when the log line would be dropped anyway.
        guard isLoggingEnabled else { return }
        
        let sizeKB = Double(data.count) / 1024
        
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let dataDict = jsonObject["data"] as? [String: Any] else {
            logMessage("\(label): \(String(format: "%.0f", sizeKB)) KB")
            return
        }
        
        var typeCounts: [String: Int] = [:]
        
        if let records = dataDict["records"] as? [[String: Any]] {
            for record in records {
                guard let type = record["type"] as? String else { continue }
                let shortType = type
                    .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                    .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")
                typeCounts[shortType, default: 0] += 1
            }
        }
        if let sleep = dataDict["sleep"] as? [[String: Any]], !sleep.isEmpty {
            typeCounts["sleep"] = sleep.count
        }
        if let workouts = dataDict["workouts"] as? [[String: Any]], !workouts.isEmpty {
            typeCounts["workouts"] = workouts.count
        }
        
        let totalCount = typeCounts.values.reduce(0, +)
        let breakdown = typeCounts
            .sorted { $0.value > $1.value }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: ", ")
        
        logMessage("\(label) \(String(format: "%.0f", sizeKB)) KB, \(totalCount) items (\(breakdown))")
    }
    
    // MARK: - Network Monitoring
    
    internal func startNetworkMonitoring() {
        guard networkMonitor == nil else { return }
        
        networkMonitor = NWPathMonitor()
        networkMonitor?.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            
            let isConnected = path.status == .satisfied
            
            if isConnected {
                if self.wasDisconnected {
                    self.wasDisconnected = false
                    self.logMessage("Network restored")
                    self.tryResumeAfterNetworkRestored()
                }
            } else {
                if !self.wasDisconnected {
                    self.wasDisconnected = true
                    self.logMessage("Network lost")
                }
            }
        }
        
        networkMonitor?.start(queue: networkMonitorQueue)
        logMessage("Network monitoring started")
    }
    
    internal func stopNetworkMonitoring() {
        networkMonitor?.cancel()
        networkMonitor = nil
        wasDisconnected = false
    }
    
    // MARK: - Protected Data Monitoring
    
    internal func startProtectedDataMonitoring() {
        guard protectedDataObserver == nil else { return }
        
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.logMessage("Device unlocked - protected data available")
            
            if self.pendingSyncAfterUnlock {
                self.pendingSyncAfterUnlock = false
                self.logMessage("Triggering deferred sync after unlock...")
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self else { return }
                    
                    self.syncLock.lock()
                    let alreadySyncing = self.isSyncing
                    self.syncLock.unlock()
                    
                    guard !alreadySyncing else {
                        self.logMessage("Sync already in progress after unlock")
                        return
                    }
                    
                    self.syncAll(fullExport: false, trigger: .unlock) {
                        self.logMessage("Deferred sync after unlock completed")
                    }
                }
            }
        }
        
        logMessage("Protected data monitoring started")
    }
    
    internal func stopProtectedDataMonitoring() {
        if let observer = protectedDataObserver {
            NotificationCenter.default.removeObserver(observer)
            protectedDataObserver = nil
        }
        pendingSyncAfterUnlock = false
    }
    
    // MARK: - Foreground Monitoring
    
    /// Resumes an interrupted sync when the app returns to the foreground.
    /// A sync paused in the background (e.g. "Background time low") had no
    /// trigger to continue once the user reopened the app - observers only fire
    /// on new HealthKit data and BG tasks run opportunistically much later.
    internal func startForegroundMonitoring() {
        guard foregroundObserver == nil else { return }
        
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.tryResumeAfterForeground()
        }
        
        logMessage("Foreground monitoring started")
    }
    
    internal func stopForegroundMonitoring() {
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
            foregroundObserver = nil
        }
    }
    
    private func tryResumeAfterForeground() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            
            guard OpenWearablesHealthSdkKeychain.isSyncActive(), self.hasAuth else { return }
            
            let fullDone = self.defaults.bool(forKey: self.fullDoneKey())
            guard self.hasResumableSyncSession() || !fullDone else { return }
            
            guard !self.isSyncInProgress else {
                self.logMessage("Sync already in progress after foreground")
                return
            }
            
            self.logMessage("App returned to foreground - resuming sync...")
            self.syncAll(fullExport: false, trigger: .foreground) {
                self.logMessage("Foreground resume sync completed")
            }
        }
    }
    
    internal func markNetworkError() {
        wasDisconnected = true
    }
    
    private func tryResumeAfterNetworkRestored() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            
            let fullDone = self.defaults.bool(forKey: self.fullDoneKey())
            guard self.hasResumableSyncSession() || !fullDone else {
                self.logMessage("No sync to resume")
                return
            }
            
            self.syncLock.lock()
            let alreadySyncing = self.isSyncing
            self.syncLock.unlock()
            
            if alreadySyncing {
                self.logMessage("Sync already in progress")
                return
            }
            
            self.logMessage("Resuming sync after network restored...")
            self.syncAll(fullExport: false, trigger: .network) {
                self.logMessage("Network resume sync completed")
            }
        }
    }
    
    // MARK: - HealthKit Read Failures
    
    internal func isProtectedDataError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "com.apple.healthkit" && nsError.code == 6 {
            return true
        }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("protected health data") || msg.contains("inaccessible")
    }

    /// What a failed HealthKit read means for a sync. Every read decides through this
    /// one function: the full-export crawl, the incremental crawl, the anchor capture
    /// after an export and the recent-window replay.
    internal func readFailure(of error: Error) -> HealthKitReadFailure {
        if isProtectedDataError(error) {
            return .retryAfterUnlock
        }
        let nsError = error as NSError
        if nsError.domain == HKErrorDomain && Self.unreadableTypeErrorCodes.contains(nsError.code) {
            return .unreadable
        }
        return .retryLater
    }

    /// HealthKit errors that no retry fixes: authorization the user has not given (or
    /// was never asked for), HealthKit unavailable or restricted on this device, a guest
    /// user, or a query HealthKit rejects as invalid.
    private static let unreadableTypeErrorCodes: Set<Int> = {
        var codes: Set<Int> = [
            HKError.Code.errorHealthDataUnavailable.rawValue,
            HKError.Code.errorHealthDataRestricted.rawValue,
            HKError.Code.errorInvalidArgument.rawValue,
            HKError.Code.errorAuthorizationDenied.rawValue,
            HKError.Code.errorAuthorizationNotDetermined.rawValue,
            HKError.Code.errorRequiredAuthorizationDenied.rawValue,
        ]
        if #available(iOS 18.0, *) {
            codes.insert(HKError.Code.errorNotPermissibleForGuestUserMode.rawValue)
        }
        return codes
    }()
    
    // MARK: - Helpers
    
    internal func shortTypeName(_ identifier: String) -> String {
        return identifier
            .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
            .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")
            .replacingOccurrences(of: "HKWorkoutType", with: "Workout")
    }
}

// MARK: - Array extension
extension Array {
    func chunked(into size: Int) -> [[Element]] {
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
