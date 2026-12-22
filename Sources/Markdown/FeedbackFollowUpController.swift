import AppKit
import SwiftUI
import UserNotifications

enum FeedbackGitHubError: Error {
    case rateLimited(until: Date)
    case http(Int)
    case invalidData
    case cancelled
}

private final class CancelableGitHubTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func bind(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        lock.unlock()
        active?.cancel()
    }
}

/// Actor-isolated HTTP cache and shared rate limiter for both automatic refresh and manual Issue linking.
actor FeedbackGitHubClient {
    private let session: URLSession
    private let now: () -> Date
    private var cache: [String: (etag: String?, data: Data, hasNextLink: Bool?)] = [:]
    private var rateLimitUntil = Date.distantPast
    private var nextCheck = Date.distantPast

    init(session: URLSession, now: @escaping () -> Date) {
        self.session = session
        self.now = now
    }

    func canStartRefresh(force: Bool) -> Bool {
        let current = now()
        guard current >= rateLimitUntil else { return false }
        return force || current >= nextCheck
    }

    func reserveRefreshAttempt() {
        nextCheck = max(nextCheck, now().addingTimeInterval(60))
    }

    func markRefreshSucceeded() {
        nextCheck = max(nextCheck, now().addingTimeInterval(300))
    }

    func markRefreshBackoff() {
        nextCheck = max(nextCheck, now().addingTimeInterval(300))
    }

    private static func parseHasNextLink(_ linkHeader: String?) -> Bool? {
        guard let linkHeader, !linkHeader.isEmpty else { return nil }
        for part in linkHeader.split(separator: ",") {
            let lower = part.lowercased()
            if lower.contains("rel=\"next\"") || lower.contains("rel=next") {
                return true
            }
        }
        return false
    }

    func fetch(_ path: String) async throws -> Data {
        try await fetchWithMeta(path).data
    }

    func fetchWithMeta(_ path: String) async throws -> (data: Data, hasNextLink: Bool?) {
        try Task.checkCancellation()
        let current = now()
        if current < rateLimitUntil {
            throw FeedbackGitHubError.rateLimited(until: rateLimitUntil)
        }
        guard let url = URL(string: "https://api.github.com/repos/xykong/flux-markdown/" + path) else {
            throw FeedbackGitHubError.invalidData
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FluxMarkdown-Feedback", forHTTPHeaderField: "User-Agent")
        if let etag = cache[path]?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let box = CancelableGitHubTaskBox()
        let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: FeedbackGitHubError.invalidData)
                    }
                }
                box.bind(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw FeedbackGitHubError.invalidData
        }
        if http.statusCode == 304, let previous = cache[path] {
            return (previous.data, previous.hasNextLink)
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init).map { now().addingTimeInterval($0) }
            let until = max(rateLimitUntil, retry ?? reset ?? now().addingTimeInterval(900))
            rateLimitUntil = until
            nextCheck = max(nextCheck, until)
            throw FeedbackGitHubError.rateLimited(until: until)
        }
        guard http.statusCode == 200, data.count <= 4 * 1024 * 1024 else {
            throw FeedbackGitHubError.http(http.statusCode)
        }
        let hasNextLink = Self.parseHasNextLink(http.value(forHTTPHeaderField: "Link"))
        if cache.count >= 100 { cache.removeAll() }
        cache[path] = (etag: http.value(forHTTPHeaderField: "ETag"), data: data, hasNextLink: hasNextLink)
        return (data, hasNextLink)
    }

    /// Bounded pagination returning all fetched rows plus an accurate `hasMore` flag and `nextPage`.
    /// Trusts explicit HTTP `Link` pagination metadata even on short/empty pages (`H9-26`), falling back
    /// to row-count heuristics + bounded lookahead only when no `Link` header is supplied.
    func pages(
        _ path: String,
        startPage: Int = 1,
        maxPages: Int = 20,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> (items: [[String: Any]], hasMore: Bool, nextPage: Int) {
        let firstPage = max(1, startPage)
        let pageCount = max(1, maxPages)
        let lastPage = firstPage + pageCount - 1
        var all: [[String: Any]] = []
        var lastHasNextLink: Bool? = nil
        var lastRowCount = 0
        let separator = path.contains("?") ? "&" : "?"
        for page in firstPage...lastPage {
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            let (data, hasNextLink) = try await fetchWithMeta(path + separator + "per_page=100&page=\(page)")
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FeedbackGitHubError.invalidData
            }
            all.append(contentsOf: rows)
            lastHasNextLink = hasNextLink
            lastRowCount = rows.count
            if let hasNextLink {
                if !hasNextLink { return (all, false, page + 1) }
            } else if rows.count < 100 {
                return (all, false, page + 1)
            }
        }
        if let lastHasNextLink {
            return (all, lastHasNextLink, lastPage + 1)
        }
        if lastRowCount < 100 {
            return (all, false, lastPage + 1)
        }
        // No Link header present on exact multiple of (maxPages * 100): perform one bounded lookahead page.
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        let (probeData, _) = try await fetchWithMeta(path + separator + "per_page=100&page=\(lastPage + 1)")
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        guard let probeRows = try JSONSerialization.jsonObject(with: probeData) as? [[String: Any]] else {
            throw FeedbackGitHubError.invalidData
        }
        return (all, !probeRows.isEmpty, lastPage + 1)
    }
}

enum FollowUpOperationKey: Hashable {
    case historyLoad
    case historySave
    case replySync
    case notificationAuthorization
    case notificationSettings
    case replyOpen(String)
    case manualLink(UUID)
    case attachmentDelete(UUID, String)
    case attachmentReview(UUID, String)
}

enum AttachmentReviewOutcome: Equatable {
    case opened
    case superseded
    case changedOrRemoved
    case readFailed
}

struct FollowUpFailure: Identifiable {
    let key: FollowUpOperationKey
    let incident: ErrorIncident
    let message: String
    let recoveryTitle: String
    var id: UUID { incident.id }
}

/// Main-actor owner. No credentials, GitHub mail dependency, or background daemon.
@MainActor
final class FeedbackFollowUpController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = FeedbackFollowUpController(deferInitialLoad: true)
    @Published private(set) var state = FeedbackFollowUpState()
    @Published private(set) var status = ""
    @Published private(set) var followRepliesEnabled: Bool = true
    @Published private(set) var notificationsDenied = false
    @Published private(set) var attachmentJobs: [FeedbackAttachmentJob] = []
    @Published private(set) var scopedFailures: [FollowUpOperationKey: FollowUpFailure] = [:]

    private let now: () -> Date
    private let file: URL
    private let defaults: UserDefaults
    private let attachmentJobsProvider: () -> [FeedbackAttachmentJob]
    private let github: FeedbackGitHubClient
    private let openURL: (URL) -> Bool
    private let systemNotificationsAvailable: Bool
    private var timer: Timer?
    private var syncing = false
    private var pendingForcedRefresh = false
    private var syncGeneration = 0
    private var activeRefreshTask: Task<Void, Never>?
    private var linkingIncidents = Set<UUID>()
    @Published private(set) var historyUnavailable = false
    @Published private(set) var hasUnsavedSessionChanges = false
    private var initialLoadInFlight = false
    private var pendingRefreshAfterInitialLoad = false
    private var pendingForcedRefreshAfterInitialLoad = false
    private var loadedFromDiskIncidents = Set<UUID>()
    private var locallyRegisteredRevision: [UUID: UInt64] = [:]
    private var pendingUntrackedIncidents = Set<UUID>()
    private var pendingConflictResolutions: [UUID: FeedbackConflictResolution] = [:]
    private var pendingClearedUnlinkedConflicts: [UUID: Int] = [:]
    private var pendingClearedCommentCursors: [UUID: String] = [:]
    private var pendingClearedDiscoveryProgress: [UUID: String] = [:]
    private var pendingNotificationClickIDs: [String] = []
    /// Dedicated serial persistence worker so cross-process `flock` waits and large reads never freeze the main actor (H7-12, H8-20).
    private let persistenceQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.Persistence", qos: .utility)
    /// Dedicated off-main decoding queue so pure-CPU JSON parsing never head-of-line blocks behind disk `flock` persistence writes.
    private let decodingQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.Decoding", qos: .utility, attributes: .concurrent)
    private var persistRevision: UInt64 = 0
    private var inFlightPersistCount = 0
    private var inFlightWriteCount = 0
    private var persistDrainContinuations: [CheckedContinuation<Void, Never>] = []
    private var terminationFlushWaiters: [(id: UUID, timer: DispatchWorkItem, completion: (Bool) -> Void)] = []
    private var attachmentJobsScanRevision: UInt64 = 0
    private var attachmentJobsReloadCompletions: [() -> Void] = []
    private var reviewHydrationRevision: UInt64 = 0
    private var deletedAttachmentKeys: [UUID: String] = [:]
    private var window: NSWindow?
    private var jobsObserver: NSObjectProtocol?
    private var inFlightNotificationIDs = Set<String>()
    @Published var failedCopyLinks: [String: URL] = [:]

    /// Test hooks for deterministic notification delivery, persistence ordering, pagination bounds, and off-main hydration testing.
    var notificationAdder: ((UNNotificationRequest, @escaping (Error?) -> Void) -> Void)?
    var notificationAuthorizer: ((@escaping (Bool, Error?) -> Void) -> Void)?
    var attachmentClientProvider: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }
    var beforePersistWriteHook: (() -> Void)?
    var beforeInitialLoadHook: (() -> Void)?
    var attachmentDraftHydrator: (FeedbackAttachmentJob) -> IncidentDraft = { $0.draft() }
    var showReviewedDraftHandler: (IncidentDraft) -> Void = { ErrorFeedback.showDraft($0) }
    var reportFailureHandler: ((IncidentDraft, Bool) -> Void)?
    var showMyFeedbackHookForTesting: (() -> Void)?
    var discoveryMaxPagesPerBatchForTesting: Int?
    var maxTotalDiscoveryPagesForTesting: Int?
    var commentMaxPagesPerBatchForTesting: Int?

    /// True when actual history writes are in flight or local session changes await persistence (H9-30).
    var hasPendingTerminationPersistence: Bool {
        inFlightWriteCount > 0 || (hasUnsavedSessionChanges && !historyUnavailable)
    }
    var isRefreshingForTesting: Bool { activeRefreshTask != nil }

    /// Computes initial and minimum window sizes that always fit compact displays (e.g. 640pt height) (H9-39).
    static func fittedWindowGeometry(forVisibleFrame visibleFrame: NSRect) -> (initialSize: NSSize, minSize: NSSize) {
        let maxW = max(460, floor(visibleFrame.width - 40))
        let maxH = max(340, floor(visibleFrame.height - 60))
        let minW = min(520, maxW)
        let minH = min(360, maxH)
        let initW = min(650, maxW)
        let initH = min(560, maxH)
        return (
            initialSize: NSSize(width: max(initW, minW), height: max(initH, minH)),
            minSize: NSSize(width: minW, height: minH)
        )
    }

    nonisolated static func appendNotifiedID(_ id: String, to existing: [String], limit: Int = 1000) -> [String] {
        guard !existing.contains(id) else { return existing }
        var updated = existing
        updated.append(id)
        if updated.count > limit {
            updated.removeFirst(updated.count - limit)
        }
        return updated
    }

    private var notifiedLog: [String] {
        get { defaults.stringArray(forKey: "feedback.notifiedReplies") ?? [] }
        set { defaults.set(Array(newValue.suffix(1000)), forKey: "feedback.notifiedReplies") }
    }

    private var effectiveEnabled: Bool {
        let current = defaults.bool(forKey: "feedback.followReplies")
        if current != followRepliesEnabled { followRepliesEnabled = current }
        return current
    }

    var unreadCount: Int { state.unread.count }

    init(
        file: URL = SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("feedback-follow-up.json"),
        session: URLSession = URLSession(configuration: .ephemeral),
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        attachmentJobsProvider: @escaping () -> [FeedbackAttachmentJob] = { FeedbackAttachmentJob.allMetadata() },
        deferInitialLoad: Bool = false,
        beforeInitialLoadHook: (() -> Void)? = nil
    ) {
        self.file = file
        self.defaults = defaults
        self.attachmentJobsProvider = attachmentJobsProvider
        self.beforeInitialLoadHook = beforeInitialLoadHook
        self.github = FeedbackGitHubClient(session: session, now: now)
        self.openURL = openURL
        self.now = now
        self.systemNotificationsAvailable = Bundle.main.bundleIdentifier == "com.xykong.Markdown"
        super.init()
        defaults.register(defaults: ["feedback.followReplies": true])
        followRepliesEnabled = defaults.bool(forKey: "feedback.followReplies")
        if deferInitialLoad {
            loadInitialStateAsync()
        } else {
            do {
                if let loaded = try FeedbackFollowUpState.loadIfPresent(from: file) {
                    state = loaded
                    loadedFromDiskIncidents = Set(loaded.reports.map(\.incident))
                }
            } catch {
                historyUnavailable = true
                let msg = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
                status = msg
                recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, message: msg, recoveryTitle: "Reload Feedback History")
            }
            attachmentJobs = attachmentJobsProvider()
        }
        jobsObserver = NotificationCenter.default.addObserver(
            forName: FeedbackAttachmentJob.jobsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadAttachmentJobs()
            }
        }
    }

    deinit {
        if let jobsObserver { NotificationCenter.default.removeObserver(jobsObserver) }
        timer?.invalidate()
        activeRefreshTask?.cancel()
    }

    private func recordFailure(
        key: FollowUpOperationKey,
        stage: String,
        error: Error?,
        message: String,
        recoveryTitle: String
    ) {
        let incident = ErrorFeedback.capture(.general, error: error, reason: .operationFailed, stage: stage)
        scopedFailures[key] = FollowUpFailure(
            key: key,
            incident: incident,
            message: message,
            recoveryTitle: recoveryTitle
        )
    }

    func clearFailure(for key: FollowUpOperationKey) {
        scopedFailures.removeValue(forKey: key)
    }

    func dismissFailure(for key: FollowUpOperationKey) {
        scopedFailures.removeValue(forKey: key)
    }

    func reportFailure(_ failure: FollowUpFailure) {
        let draft = IncidentDraft(failure.incident)
        if let handler = reportFailureHandler {
            handler(draft, false)
            return
        }
        ErrorFeedback.report(draft, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func reviewFailure(_ failure: FollowUpFailure) {
        let draft = IncidentDraft(failure.incident)
        if let handler = reportFailureHandler {
            handler(draft, true)
            return
        }
        ErrorFeedback.report(draft, review: true, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    var orderedBannerFailures: [FollowUpFailure] {
        let keys: [FollowUpOperationKey] = [
            .historyLoad,
            .historySave,
            .replySync,
            .notificationAuthorization,
            .notificationSettings,
        ]
        var list = keys.compactMap { scopedFailures[$0] }
        let activeJobByIncident = Dictionary(uniqueKeysWithValues: attachmentJobs.map { ($0.incident.id, $0.key) })
        for (key, failure) in scopedFailures {
            switch key {
            case .attachmentDelete(let incidentID, _), .attachmentReview(let incidentID, _):
                // Only promote to top-level banner if NO row exists for this incident at all;
                // label action accurately as a rescan rather than Delete (H9-31).
                if activeJobByIncident[incidentID] == nil {
                    list.append(FollowUpFailure(
                        key: failure.key,
                        incident: failure.incident,
                        message: failure.message,
                        recoveryTitle: "Refresh Attachments"
                    ))
                }
            default:
                break
            }
        }
        return list
    }

    /// Retires obsolete attachment-scoped failures when a replacement job with a different key takes over (H9-31).
    private func pruneObsoleteAttachmentFailures(for jobs: [FeedbackAttachmentJob]) {
        let liveKeyByIncident = Dictionary(uniqueKeysWithValues: jobs.map { ($0.incident.id, $0.key) })
        let obsoleteKeys = scopedFailures.keys.filter { key in
            switch key {
            case .attachmentDelete(let incidentID, let jobKey),
                 .attachmentReview(let incidentID, let jobKey):
                if let liveKey = liveKeyByIncident[incidentID], liveKey != jobKey {
                    return true
                }
                return false
            default:
                return false
            }
        }
        for key in obsoleteKeys {
            scopedFailures.removeValue(forKey: key)
        }
    }

    /// Loads initial persisted follow-up history and attachment metadata off `@MainActor` (H8-20),
    /// replaying any queued startup notification clicks once the history decision completes (H9-29).
    private func loadInitialStateAsync() {
        initialLoadInFlight = true
        let targetFile = file
        let provider = attachmentJobsProvider
        let preLoadHook = beforeInitialLoadHook
        attachmentJobsScanRevision &+= 1
        let capturedJobsRev = attachmentJobsScanRevision
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            preLoadHook?()
            let loadResult = Result { try FeedbackFollowUpState.loadIfPresent(from: targetFile) }
            let jobs = provider()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishPersistWaiterTick() }
                self.initialLoadInFlight = false
                if self.attachmentJobsScanRevision == capturedJobsRev {
                    self.attachmentJobs = jobs
                    self.pruneObsoleteAttachmentFailures(for: jobs)
                }
                switch loadResult {
                case .failure(let error):
                    self.historyUnavailable = true
                    let msg = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
                    self.status = msg
                    self.recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, message: msg, recoveryTitle: "Reload Feedback History")
                case .success(let loaded):
                    if let loaded {
                        self.state.mergeRecoveredDiskHistory(
                            loaded,
                            untrackedIncidents: self.pendingUntrackedIncidents,
                            clearedUnlinkedConflicts: self.pendingClearedUnlinkedConflicts,
                            compact: false
                        )
                        self.loadedFromDiskIncidents = Set(loaded.reports.map(\.incident))
                    }
                    self.clearFailure(for: .historyLoad)
                }
                NSApp?.dockTile.badgeLabel = self.unreadCount > 0 ? String(self.unreadCount) : nil
                // Replay any notification clicks queued during startup initial load (H9-29).
                let queuedClicks = self.pendingNotificationClickIDs
                self.pendingNotificationClickIDs.removeAll()
                if !queuedClicks.isEmpty {
                    if self.historyUnavailable {
                        self.show()
                    } else {
                        for replyID in queuedClicks {
                            if let item = self.state.unread.first(where: { $0.id == replyID }) {
                                self.open(item)
                            }
                        }
                    }
                }
                if self.pendingRefreshAfterInitialLoad {
                    let forced = self.pendingForcedRefreshAfterInitialLoad
                    self.pendingRefreshAfterInitialLoad = false
                    self.pendingForcedRefreshAfterInitialLoad = false
                    self.refresh(force: forced)
                }
            }
        }
    }

    /// Coalesced off-main scan of attachment job metadata so opening My Feedback or receiving
    /// change notifications never stalls `@MainActor` (H8-20). Any completion registered before a
    /// superseding scan fires only once the latest scan has published `attachmentJobs` and pruned
    /// obsolete failures.
    func reloadAttachmentJobs(completion: (() -> Void)? = nil) {
        if let completion {
            attachmentJobsReloadCompletions.append(completion)
        }
        attachmentJobsScanRevision &+= 1
        let capturedRev = attachmentJobsScanRevision
        let provider = attachmentJobsProvider
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            let jobs = provider()
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                defer { self.finishPersistWaiterTick() }
                guard self.attachmentJobsScanRevision == capturedRev else { return }
                self.attachmentJobs = jobs
                self.pruneObsoleteAttachmentFailures(for: jobs)
                let callbacks = self.attachmentJobsReloadCompletions
                self.attachmentJobsReloadCompletions.removeAll()
                for cb in callbacks { cb() }
            }
        }
    }

    /// Installs the UNUserNotificationCenter delegate synchronously during `applicationWillFinishLaunching`
    /// so reply notifications clicked at launch are queued instead of dropped (H9-29).
    func installNotificationDelegateIfNeeded() {
        if systemNotificationsAvailable {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func start() {
        installNotificationDelegateIfNeeded()
        NSApp?.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
        timer = Timer.scheduledTimer(withTimeInterval: 300 + Double.random(in: 0...30), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        reloadAttachmentJobs()
        refresh()
    }

    func register(_ incident: ErrorIncident) {
        guard effectiveEnabled else { return }
        pendingUntrackedIncidents.remove(incident.id)
        loadedFromDiskIncidents.remove(incident.id)
        state.register(incident: incident.id, date: incident.date)
        persistRevision &+= 1
        locallyRegisteredRevision[incident.id] = persistRevision
        persistAsync()
        refresh(force: true)
    }

    func untrack(_ incident: UUID) {
        pendingUntrackedIncidents.insert(incident)
        state.untrack(incident: incident)
        persistRevision &+= 1
        persistAsync()
    }

    func resolveIssueConflict(incident: UUID, adoptConflicting: Bool) {
        do {
            guard let resolution = try state.resolveIssueConflict(incident: incident, adoptConflicting: adoptConflicting) else { return }
            pendingConflictResolutions[incident] = resolution
            persistRevision &+= 1
            persistAsync { [weak self] saved in
                guard let self, saved, let chosenNumber = resolution.chosenIssueNumber else { return }
                // Re-associate any uploaded attachment with the post-merge linked Issue number (H7-14, Q7-25, Q8-10).
                if let newIssue = self.state.reports.first(where: { $0.incident == incident })?.issue?.number,
                   newIssue == chosenNumber {
                    let client = self.attachmentClientProvider()
                    Task {
                        await FeedbackAttachmentCoordinator.shared.associate(incident: incident, issue: newIssue, client: client)
                    }
                }
                if adoptConflicting {
                    self.refresh(force: true)
                }
            }
        } catch {
            let msg = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
            status = msg
            recordFailure(key: .manualLink(incident), stage: "follow-up-conflict-resolve", error: error, message: msg, recoveryTitle: "Link Issue")
        }
    }

    func enable(_ value: Bool) {
        let currentStored = defaults.bool(forKey: "feedback.followReplies")
        if value == followRepliesEnabled && value == currentStored {
            return
        }
        defaults.set(value, forKey: "feedback.followReplies")
        followRepliesEnabled = value
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        syncing = false
        pendingForcedRefresh = false
        syncGeneration += 1
        if value {
            refresh(force: true)
        }
    }

    func askNotifications() {
        let handleResult: @Sendable (Bool, Error?) -> Void = { [weak self] granted, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Handle authorization errors BEFORE denial so a failed API call is never misreported as
                // a user-disabled System Settings state (H9-51).
                if let error {
                    let msg = ErrorFeedback.text("Could not request notification permission. Try again.")
                    self.status = msg
                    self.recordFailure(
                        key: .notificationAuthorization,
                        stage: "follow-up-notifications-auth",
                        error: error,
                        message: msg,
                        recoveryTitle: "Enable System Notifications…"
                    )
                    return
                }
                self.clearFailure(for: .notificationAuthorization)
                if granted {
                    self.notificationsDenied = false
                    self.notifyNewReplies()
                } else {
                    self.notificationsDenied = true
                    self.status = ErrorFeedback.text("System notifications are disabled. Enable them in System Settings to receive reply alerts.")
                }
            }
        }
        if let authorizer = notificationAuthorizer {
            authorizer(handleResult)
            return
        }
        guard systemNotificationsAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound], completionHandler: handleResult)
    }

    func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications"),
              openURL(url) else {
            let msg = ErrorFeedback.text("Could not open Notification Settings. Open System Settings > Notifications manually.")
            status = msg
            recordFailure(
                key: .notificationSettings,
                stage: "follow-up-notifications-settings",
                error: nil,
                message: msg,
                recoveryTitle: "Open Notification Settings…"
            )
            return
        }
        clearFailure(for: .notificationSettings)
    }

    /// Retries loading on-disk history after an initial read failure off the main actor, merging
    /// in-memory reports and associations gathered during the outage before atomically saving (H5-18, H6-08, H7-12).
    func retryLoadHistoryAndMergeAsync(completion: ((Bool) -> Void)? = nil) {
        guard historyUnavailable else {
            completion?(true)
            return
        }
        let targetFile = file
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            let loadResult = Result { try FeedbackFollowUpState.loadIfPresent(from: targetFile) }
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(false)
                    return
                }
                self.finishPersistWaiterTick()
                switch loadResult {
                case .failure(let error):
                    self.historyUnavailable = true
                    let msg = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
                    self.status = msg
                    self.recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, message: msg, recoveryTitle: "Reload Feedback History")
                    completion?(false)
                case .success(let recovered):
                    if let recovered {
                        self.state.mergeRecoveredDiskHistory(recovered)
                        self.loadedFromDiskIncidents = Set(recovered.reports.map(\.incident))
                    } else {
                        self.loadedFromDiskIncidents = []
                    }
                    self.historyUnavailable = false
                    self.clearFailure(for: .historyLoad)
                    self.persistRevision &+= 1
                    self.persistAsync(onSuccessStatus: ErrorFeedback.text("Feedback history restored and merged with this session.")) { saved in
                        completion?(saved)
                    }
                }
            }
        }
    }

    /// Synchronous convenience wrapper retained for tests; production UI buttons call `retryLoadHistoryAndMergeAsync`.
    @discardableResult
    func retryLoadHistoryAndMerge() -> Bool {
        guard historyUnavailable else { return true }
        do {
            if let recovered = try FeedbackFollowUpState.loadIfPresent(from: file) {
                state.mergeRecoveredDiskHistory(recovered)
                loadedFromDiskIncidents = Set(recovered.reports.map(\.incident))
            } else {
                loadedFromDiskIncidents = []
            }
            historyUnavailable = false
            if persistSynchronously() {
                hasUnsavedSessionChanges = false
                status = ErrorFeedback.text("Feedback history restored and merged with this session.")
                return true
            }
            return false
        } catch {
            historyUnavailable = true
            status = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
            return false
        }
    }

    /// Async retry save used by UI buttons so saving never blocks the main actor on `flock` (H6-19, H7-12).
    func retrySaveAsync(completion: ((Bool) -> Void)? = nil) {
        if historyUnavailable {
            retryLoadHistoryAndMergeAsync(completion: completion)
            return
        }
        persistAsync(onSuccessStatus: ErrorFeedback.text("Feedback reminders saved."), completion: completion)
    }

    /// Retries persisting pending local changes synchronously (retained for unit tests).
    @discardableResult
    func retrySave() -> Bool {
        if historyUnavailable {
            return retryLoadHistoryAndMerge()
        }
        if persistSynchronously() {
            status = ErrorFeedback.text("Feedback reminders saved.")
            return true
        }
        return false
    }

    /// Awaits all in-flight asynchronous persistence operations on `persistenceQueue` (for deterministic tests).
    func waitForPersistenceForTesting() async {
        guard inFlightPersistCount > 0 else { return }
        await withCheckedContinuation { continuation in
            persistDrainContinuations.append(continuation)
        }
    }

    /// Bounded, non-blocking termination flush so quitting while an async save is in flight waits
    /// for accepted follow-up tracking writes without blocking the main thread (H9-30).
    func flushPendingPersistenceForTermination(
        timeout: TimeInterval = 2.5,
        completion: @escaping (Bool) -> Void
    ) {
        guard !historyUnavailable else {
            completion(true)
            return
        }
        guard hasPendingTerminationPersistence else {
            completion(true)
            return
        }
        if hasUnsavedSessionChanges && inFlightWriteCount == 0 {
            persistAsync()
        }
        let waiterID = UUID()
        let timer = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let idx = self.terminationFlushWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
                let entry = self.terminationFlushWaiters.remove(at: idx)
                entry.completion(false)
            }
        }
        terminationFlushWaiters.append((id: waiterID, timer: timer, completion: completion))
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: timer)
    }

    private func finishPersistWriteTick() {
        inFlightWriteCount = max(0, inFlightWriteCount - 1)
        if inFlightWriteCount == 0 && !terminationFlushWaiters.isEmpty {
            let waiters = terminationFlushWaiters
            terminationFlushWaiters.removeAll()
            let succeeded = !hasUnsavedSessionChanges
            for w in waiters {
                w.timer.cancel()
                w.completion(succeeded)
            }
        }
    }

    private func finishPersistWaiterTick() {
        inFlightPersistCount = max(0, inFlightPersistCount - 1)
        if inFlightPersistCount == 0 && !persistDrainContinuations.isEmpty {
            let waiters = persistDrainContinuations
            persistDrainContinuations.removeAll()
            for w in waiters { w.resume() }
        }
    }

    /// Rebases local session mutations onto an authoritative disk snapshot while:
    /// 1) Preserving unrelated unsaved reports and resolutions when a single conflict changed (`H9-03`).
    /// 2) Dropping unchanged reports deleted externally on disk so stale callbacks never resurrect them (`H9-27`).
    private func rebaseLocalStateOntoDisk(
        _ disk: FeedbackFollowUpState,
        capturedLoadedFromDisk: Set<UUID>,
        capturedRevision: UInt64,
        succeededResolutions: [UUID: FeedbackConflictResolution] = [:],
        resettingIncidentToDisk resetID: UUID? = nil
    ) {
        let onDiskIDs = Set(disk.reports.map(\.incident))
        let externallyRemoved = capturedLoadedFromDisk.subtracting(onDiskIDs)
        var filteredLocal = state
        if let resetID {
            filteredLocal.removeReportForRebase(incident: resetID)
        }
        for report in filteredLocal.reports {
            if externallyRemoved.contains(report.incident),
               report.issue == nil,
               (locallyRegisteredRevision[report.incident] ?? 0) <= capturedRevision {
                filteredLocal.removeReportForRebase(incident: report.incident)
            }
        }
        for (id, applied) in succeededResolutions {
            if pendingConflictResolutions[id] == applied {
                pendingConflictResolutions.removeValue(forKey: id)
            }
        }
        filteredLocal.mergeRecoveredDiskHistory(
            disk,
            untrackedIncidents: pendingUntrackedIncidents,
            clearedUnlinkedConflicts: pendingClearedUnlinkedConflicts,
            clearedCommentCursors: pendingClearedCommentCursors,
            clearedDiscoveryProgress: pendingClearedDiscoveryProgress,
            compact: false
        )
        state = filteredLocal
        loadedFromDiskIncidents = onDiskIDs
    }

    /// Persists an immutable state snapshot on the serial background persistence worker so cross-process
    /// `flock` waits and whole-history encoding never block the UI thread; preserves newer in-memory
    /// mutations and unrelated unsaved reports across conflicts and stale completions (H7-12, H9-03, H9-27, H9-54).
    private func persistAsync(onSuccessStatus: String? = nil, completion: ((Bool) -> Void)? = nil) {
        if historyUnavailable {
            hasUnsavedSessionChanges = true
            status = ErrorFeedback.text("Unsaved changes in this session could not be written until feedback history is reloaded.")
            completion?(false)
            return
        }
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let untrackedIDs = pendingUntrackedIncidents
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        let clearedComments = pendingClearedCommentCursors
        let clearedDiscovery = pendingClearedDiscoveryProgress
        let capturedRevision = persistRevision
        let targetFile = file
        let preWriteHook = beforePersistWriteHook
        inFlightPersistCount += 1
        inFlightWriteCount += 1
        persistenceQueue.async { [weak self] in
            preWriteHook?()
            let writeResult = Result {
                try FeedbackFollowUpState.updateAtomically(at: targetFile) { disk in
                    try disk.mergeAtomicDelta(
                        from: localSnapshot,
                        loadedFromDisk: loadedIDs,
                        untracked: untrackedIDs,
                        conflictResolutions: resolutions,
                        clearedUnlinkedConflicts: clearedConflicts,
                        clearedCommentCursors: clearedComments,
                        clearedDiscoveryProgress: clearedDiscovery,
                        compact: false
                    )
                }
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(false)
                    return
                }
                defer {
                    self.finishPersistWriteTick()
                    self.finishPersistWaiterTick()
                }
                switch writeResult {
                case .failure(let error):
                    self.hasUnsavedSessionChanges = true
                    if case FeedbackStateError.conflictChanged(let conflictID, let latestDisk) = error {
                        // Another session modified this single conflicting Issue pair before our save acquired
                        // the lock: drop ONLY `conflictID`'s choice, rebase all unrelated unsaved reports and
                        // resolutions onto `latestDisk` off-disk-I/O, and let the user review `conflictID` (H9-03).
                        self.pendingConflictResolutions.removeValue(forKey: conflictID)
                        self.rebaseLocalStateOntoDisk(
                            latestDisk,
                            capturedLoadedFromDisk: loadedIDs,
                            capturedRevision: capturedRevision,
                            resettingIncidentToDisk: conflictID
                        )
                        self.status = ErrorFeedback.text("Another window updated this Issue conflict. Review the latest link and choose again.")
                    } else {
                        let msg = ErrorFeedback.text("Could not save feedback reminders. Keep this window open and try again.")
                        self.status = msg
                        self.recordFailure(key: .historySave, stage: "follow-up-save", error: error, message: msg, recoveryTitle: "Retry Save")
                    }
                    completion?(false)
                case .success(let merged):
                    self.clearFailure(for: .historySave)
                    if self.persistRevision == capturedRevision {
                        self.state = merged
                        self.loadedFromDiskIncidents = Set(merged.reports.map(\.incident))
                        self.pendingUntrackedIncidents.removeAll()
                        self.pendingConflictResolutions.removeAll()
                        self.pendingClearedUnlinkedConflicts.removeAll()
                        self.pendingClearedCommentCursors.removeAll()
                        self.pendingClearedDiscoveryProgress.removeAll()
                        self.hasUnsavedSessionChanges = false
                        if let onSuccessStatus { self.status = onSuccessStatus }
                    } else {
                        // Newer session edits arrived while disk I/O was in flight: apply external removals
                        // against capture-time baseline BEFORE merging newer deltas so untracked reports
                        // from another instance are never resurrected (H9-27).
                        self.rebaseLocalStateOntoDisk(
                            merged,
                            capturedLoadedFromDisk: loadedIDs,
                            capturedRevision: capturedRevision,
                            succeededResolutions: resolutions
                        )
                        self.hasUnsavedSessionChanges = true
                        self.persistAsync(onSuccessStatus: onSuccessStatus)
                    }
                    NSApp?.dockTile.badgeLabel = self.unreadCount > 0 ? String(self.unreadCount) : nil
                    completion?(true)
                }
            }
        }
    }

    @discardableResult private func persistSynchronously() -> Bool {
        // Never replace an unreadable history with an empty state (H5-18).
        if historyUnavailable {
            hasUnsavedSessionChanges = true
            status = ErrorFeedback.text("Unsaved changes in this session could not be written until feedback history is reloaded.")
            return false
        }
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let untrackedIDs = pendingUntrackedIncidents
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        let capturedRevision = persistRevision
        do {
            let merged = try persistenceQueue.sync {
                try FeedbackFollowUpState.updateAtomically(at: file) { disk in
                    try disk.mergeAtomicDelta(
                        from: localSnapshot,
                        loadedFromDisk: loadedIDs,
                        untracked: untrackedIDs,
                        conflictResolutions: resolutions,
                        clearedUnlinkedConflicts: clearedConflicts,
                        compact: false
                    )
                }
            }
            state = merged
            loadedFromDiskIncidents = Set(merged.reports.map(\.incident))
            pendingUntrackedIncidents.removeAll()
            pendingConflictResolutions.removeAll()
            pendingClearedUnlinkedConflicts.removeAll()
        } catch FeedbackStateError.conflictChanged(let conflictID, let latestDisk) {
            hasUnsavedSessionChanges = true
            pendingConflictResolutions.removeValue(forKey: conflictID)
            rebaseLocalStateOntoDisk(
                latestDisk,
                capturedLoadedFromDisk: loadedIDs,
                capturedRevision: capturedRevision,
                resettingIncidentToDisk: conflictID
            )
            status = ErrorFeedback.text("Another window updated this Issue conflict. Review the latest link and choose again.")
            return false
        } catch {
            hasUnsavedSessionChanges = true
            let msg = ErrorFeedback.text("Could not save feedback reminders. Keep this window open and try again.")
            status = msg
            recordFailure(key: .historySave, stage: "follow-up-save", error: error, message: msg, recoveryTitle: "Retry Save")
            return false
        }
        clearFailure(for: .historySave)
        hasUnsavedSessionChanges = false
        NSApp?.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
        return true
    }

    func open(_ item: FeedbackUnreadReply) {
        if state.activate(item, open: openURL, compact: false) {
            // Clear any stale failed-copy fallback and row-scoped open failure on success (H5-25, H9-50).
            dismissFailedCopyLink(forItemID: item.id)
            clearFailure(for: .replyOpen(item.id))
            persistRevision &+= 1
            persistAsync()
            // Only this activated comment is acknowledged. Dismissing a banner never calls this path.
            // Keep the delivered notification when newer unread replies remain for this Issue (H6-20).
            if systemNotificationsAvailable,
               !state.unread.contains(where: { $0.issue.number == item.issue.number }) {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["issue-\(item.issue.number)"])
            }
            notifyNewReplies()
        } else {
            let msg = ErrorFeedback.text("Could not open the reply. Try again or copy its link.")
            status = msg
            recordFailure(
                key: .replyOpen(item.id),
                stage: "follow-up-open-reply",
                error: nil,
                message: msg,
                recoveryTitle: "Try Again"
            )
        }
    }

    func link(_ input: String, incident: UUID) {
        guard let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let number = FeedbackIssue.number(from: url) else {
            let msg = ErrorFeedback.text("Paste a FluxMarkdown GitHub Issue link.")
            status = msg
            recordFailure(
                key: .manualLink(incident),
                stage: "follow-up-manual-link-url",
                error: nil,
                message: msg,
                recoveryTitle: "Link Issue"
            )
            return
        }
        // Coalesce concurrent link requests per incident.
        guard linkingIncidents.insert(incident).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.linkingIncidents.remove(incident) }
            do {
                let data = try await self.github.fetch("issues/\(number)")
                guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      raw["pull_request"] == nil,
                      let issue = Self.issue(raw) else { throw FeedbackStateError.association }
                let priorUnlinkedConflict = self.state.reports.first(where: { $0.incident == incident && $0.issue == nil })?.conflictingIssue?.number
                try self.state.associate(incident: incident, candidates: [issue], manual: true, compact: false)
                if let priorUnlinkedConflict {
                    self.pendingClearedUnlinkedConflicts[incident] = priorUnlinkedConflict
                }
                self.clearFailure(for: .manualLink(incident))
                self.persistRevision &+= 1
                self.persistAsync { [weak self] saved in
                    guard let self, saved else { return }
                    if self.state.reports.first(where: { $0.incident == incident })?.issue?.number == issue.number {
                        let client = self.attachmentClientProvider()
                        Task {
                            await FeedbackAttachmentCoordinator.shared.associate(incident: incident, issue: issue.number, client: client)
                        }
                    }
                }
                self.refresh(force: true)
            } catch let error as FeedbackGitHubError {
                let msg: String
                switch error {
                case .rateLimited:
                    msg = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
                default:
                    msg = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
                }
                self.status = msg
                self.recordFailure(
                    key: .manualLink(incident),
                    stage: "follow-up-manual-link",
                    error: error,
                    message: msg,
                    recoveryTitle: "Link Issue"
                )
            } catch {
                let msg = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
                self.status = msg
                self.recordFailure(
                    key: .manualLink(incident),
                    stage: "follow-up-manual-link",
                    error: error,
                    message: msg,
                    recoveryTitle: "Link Issue"
                )
            }
        }
    }

    /// Hydrates a large sidecar document draft off `@MainActor` with typed outcome reporting so
    /// replaced/unreadable jobs never fail silently (H8-20, H9-34).
    func reviewAttachmentJobWithOutcome(
        _ job: FeedbackAttachmentJob,
        completion: ((AttachmentReviewOutcome) -> Void)? = nil
    ) {
        reviewHydrationRevision &+= 1
        let capturedRev = reviewHydrationRevision
        let expectedKey = job.key
        let incidentID = job.incident.id
        let hydrator = attachmentDraftHydrator
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            let metaResult = Result { try FeedbackAttachmentJob.loadMetadataIfPresent(incidentID) }
            let hydratedDraft: IncidentDraft?
            if case .success(let liveMeta?) = metaResult, liveMeta.key == expectedKey {
                hydratedDraft = hydrator(job)
            } else {
                hydratedDraft = nil
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(.superseded)
                    return
                }
                defer { self.finishPersistWaiterTick() }
                guard self.reviewHydrationRevision == capturedRev else {
                    completion?(.superseded)
                    return
                }
                switch metaResult {
                case .failure(let error):
                    let msg = ErrorFeedback.text("Could not read this attachment for review. Retry or refresh the attachment list.")
                    self.status = msg
                    self.recordFailure(
                        key: .attachmentReview(incidentID, expectedKey),
                        stage: "attachment-review",
                        error: error,
                        message: msg,
                        recoveryTitle: "Retry Review"
                    )
                    completion?(.readFailed)
                case .success(let liveMeta):
                    guard let liveMeta,
                          liveMeta.key == expectedKey,
                          self.deletedAttachmentKeys[incidentID] != expectedKey else {
                        self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                        self.status = ErrorFeedback.text("Attachment changed since review. Refreshing attachment list.")
                        self.reloadAttachmentJobs()
                        completion?(.changedOrRemoved)
                        return
                    }
                    if let listed = self.attachmentJobs.first(where: { $0.incident.id == incidentID }),
                       listed.key != expectedKey {
                        self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                        self.status = ErrorFeedback.text("Attachment changed since review. Refreshing attachment list.")
                        self.reloadAttachmentJobs()
                        completion?(.changedOrRemoved)
                        return
                    }
                    guard let draft = hydratedDraft else {
                        completion?(.changedOrRemoved)
                        return
                    }
                    self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                    self.showReviewedDraftHandler(draft)
                    completion?(.opened)
                }
            }
        }
    }

    /// Backwards-compatible Boolean completion wrapper retained for callers and unit tests.
    func reviewAttachmentJob(_ job: FeedbackAttachmentJob, completion: ((Bool) -> Void)? = nil) {
        reviewAttachmentJobWithOutcome(job) { outcome in
            completion?(outcome == .opened)
        }
    }

    func deleteAttachmentJob(_ job: FeedbackAttachmentJob) {
        let client = attachmentClientProvider()
        let expectedKey = job.key
        let incidentID = job.incident.id
        let opKey = FollowUpOperationKey.attachmentDelete(incidentID, expectedKey)
        reviewHydrationRevision &+= 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Pass the exact displayed job key so a stale My Feedback row never deletes a replacement job (H05, H9-31, H9-32).
                let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                    incident: incidentID,
                    expectedKey: expectedKey,
                    client: client
                )
                self.clearFailure(for: opKey)
                switch outcome {
                case .localDiscarded, .notFound:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("Local attachment draft discarded.")
                case .keyMismatch:
                    // Distinct from absent/read-error without blocking `@MainActor` on extra disk I/O (H9-32).
                    self.status = ErrorFeedback.text("Attachment changed since review. Review the updated attachment before deleting.")
                case .serverRevoked:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("Uploaded attachment deleted.")
                case .absentOnServerDiscarded:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("No server upload was found; local draft removed.")
                case .pendingConfirmation:
                    let msg = ErrorFeedback.text("Deletion pending confirmation. Keep this entry and retry Delete shortly.")
                    self.status = msg
                    self.recordFailure(key: opKey, stage: "attachment-delete", error: nil, message: msg, recoveryTitle: "Delete")
                }
                self.reloadAttachmentJobs()
            } catch {
                let msg = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
                self.status = msg
                self.recordFailure(key: opKey, stage: "attachment-delete", error: error, message: msg, recoveryTitle: "Delete")
            }
        }
    }

    private static let copyLinkFailedMessageKey = "Could not copy the link. Select it below to copy manually."

    func copyReplyLink(_ url: URL, forItemID itemID: String? = nil, writer: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) -> Bool {
        let key = itemID ?? url.absoluteString
        if writer(url.absoluteString) {
            failedCopyLinks.removeValue(forKey: key)
            if failedCopyLinks.isEmpty && status == ErrorFeedback.text(Self.copyLinkFailedMessageKey) {
                status = ""
            }
            return true
        }
        failedCopyLinks[key] = url
        status = ErrorFeedback.text(Self.copyLinkFailedMessageKey)
        return false
    }

    func dismissFailedCopyLink(forItemID key: String) {
        failedCopyLinks.removeValue(forKey: key)
        if failedCopyLinks.isEmpty && status == ErrorFeedback.text(Self.copyLinkFailedMessageKey) {
            status = ""
        }
    }

    func refresh(force: Bool = false) {
        guard effectiveEnabled else { return }
        if initialLoadInFlight {
            pendingRefreshAfterInitialLoad = true
            if force { pendingForcedRefreshAfterInitialLoad = true }
            return
        }
        guard !state.reports.isEmpty else { return }
        if syncing {
            // Coalesce forced refreshes (e.g. after switching conflicting Issue or manual linking)
            // so the updated Issue is checked immediately after the current pass finishes (H8-17).
            if force { pendingForcedRefresh = true }
            return
        }
        syncing = true
        let generation = syncGeneration
        activeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.syncGeneration == generation {
                    self.syncing = false
                    self.activeRefreshTask = nil
                    if self.pendingForcedRefresh && self.effectiveEnabled && !self.state.reports.isEmpty {
                        self.pendingForcedRefresh = false
                        self.refresh(force: true)
                    }
                }
            }
            guard await self.github.canStartRefresh(force: force) else { return }
            guard self.effectiveEnabled, self.syncGeneration == generation, !Task.isCancelled else { return }
            await self.github.reserveRefreshAttempt()

            let canContinue: @Sendable () async -> Bool = { [weak self] in
                guard let self else { return false }
                return await MainActor.run {
                    self.effectiveEnabled && self.syncGeneration == generation && !Task.isCancelled
                }
            }

            var rateLimited = false
            var anyError = false
            var lastSyncError: Error? = nil
            var anySuccess = false
            var anyHasMorePages = false
            var acceptedLocalMutations = false
            var newlyDiscoveredLinks: [(incident: UUID, issueNumber: Int)] = []
            let attachmentClient = self.attachmentClientProvider()
            let discoveryMaxPages = self.discoveryMaxPagesPerBatchForTesting ?? 20
            let maxTotalDiscoveryPages = self.maxTotalDiscoveryPagesForTesting ?? 100
            let commentMaxPages = self.commentMaxPagesPerBatchForTesting ?? 20

            let persistAcceptedPhaseNow: () async -> Bool = { [weak self] in
                guard let self else { return false }
                self.persistRevision &+= 1
                return await withCheckedContinuation { continuation in
                    self.persistAsync { ok in
                        continuation.resume(returning: ok)
                    }
                }
            }

            // Phase 1: auto-discover unlinked drafts with bounded per-bucket / per-incident resumable
            // pagination (H9-23), strict marker ambiguity counting on malformed rows (H9-25), off-main
            // batch matching (H9-54), and immediate durable commit before attachment association (H9-28).
            let pendingUnlinked = self.state.reports.filter { $0.issue == nil }
            let resumingReports = pendingUnlinked.filter {
                if let p = $0.discoveryProgress { return !p.overLimit }
                return false
            }
            let freshReports = pendingUnlinked
                .filter { $0.discoveryProgress == nil }
                .sorted { $0.date > $1.date }

            // Group fresh reports newest-first into 1-hour windows so 100 concurrent reports still share
            // one request (H9-54) while an older stale report is isolated from newer reports (H9-23).
            var freshBuckets: [[FeedbackTrackedReport]] = []
            for report in freshReports {
                if let lastBucket = freshBuckets.last,
                   let newestInBucket = lastBucket.first,
                   newestInBucket.date.timeIntervalSince(report.date) <= 3600 {
                    freshBuckets[freshBuckets.count - 1].append(report)
                } else {
                    freshBuckets.append([report])
                }
            }

            @MainActor
            func applyMatchedBatch(
                rows: [[String: Any]],
                targetIncidents: Set<UUID>,
                allowAssociateOnComplete: Bool
            ) async -> (matchesByIncident: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool, newlyLinked: [(UUID, Int)]) {
                let classified: (matches: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool) = await withCheckedContinuation { cont in
                    self.decodingQueue.async {
                        let result = Self.classifyDiscoveryRows(rows, pendingIncidents: targetIncidents)
                        cont.resume(returning: result)
                    }
                }
                var newlyLinked: [(UUID, Int)] = []
                if allowAssociateOnComplete {
                    for incident in targetIncidents where !classified.ambiguous.contains(incident) {
                        guard let matches = classified.matches[incident], matches.count == 1 else { continue }
                        let before = self.state.reports.first(where: { $0.incident == incident })?.issue?.number
                        try? self.state.associate(incident: incident, candidates: matches, manual: true, compact: false)
                        let after = self.state.reports.first(where: { $0.incident == incident })?.issue?.number
                        if let after, after != before {
                            newlyLinked.append((incident, after))
                        }
                    }
                }
                return (classified.matches, classified.ambiguous, classified.hasMalformed, newlyLinked)
            }

            // 1A: Process fresh buckets (newest first).
            for bucket in freshBuckets {
                guard !rateLimited else { break }
                guard await canContinue() else { break }
                guard let bucketOldest = bucket.map(\.date).min() else { continue }
                let since = ISO8601DateFormatter().string(from: bucketOldest.addingTimeInterval(-300))
                do {
                    let pageResult = try await self.github.pages(
                        "issues?state=all&sort=updated&direction=desc&since=\(since)",
                        startPage: 1,
                        maxPages: discoveryMaxPages,
                        shouldContinue: canContinue
                    )
                    guard await canContinue() else { break }
                    let bucketIDs = Set(bucket.map(\.incident))
                    if !pageResult.hasMore {
                        let applied = await applyMatchedBatch(
                            rows: pageResult.items,
                            targetIncidents: bucketIDs,
                            allowAssociateOnComplete: true
                        )
                        if applied.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                        } else {
                            anySuccess = true
                        }
                        if !applied.newlyLinked.isEmpty {
                            acceptedLocalMutations = true
                            newlyDiscoveredLinks.append(contentsOf: applied.newlyLinked)
                        }
                    } else {
                        // Bucket hit the page bound! Split off any strictly newer reports in the bucket so
                        // one older stale report never blocks newer reports (H9-23).
                        let newerInBucket = bucket.filter { $0.date > bucketOldest }.sorted { $0.date > $1.date }
                        let oldestInBucket = bucket.filter { $0.date == bucketOldest }
                        let oldestIDs = Set(oldestInBucket.map(\.incident))
                        let oldestApplied = await applyMatchedBatch(
                            rows: pageResult.items,
                            targetIncidents: oldestIDs,
                            allowAssociateOnComplete: false
                        )
                        if oldestApplied.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                        }
                        for r in oldestInBucket {
                            let matches = oldestApplied.matchesByIncident[r.incident] ?? []
                            let isAmb = oldestApplied.ambiguous.contains(r.incident) || matches.count > 1
                            let progress = FeedbackDiscoveryProgress(
                                sinceISO: since,
                                nextPage: pageResult.nextPage,
                                matchedIssues: Array(matches.prefix(2)),
                                ambiguous: isAmb,
                                overLimit: pageResult.nextPage > maxTotalDiscoveryPages
                            )
                            self.state.updateDiscoveryProgress(incident: r.incident, progress: progress)
                            acceptedLocalMutations = true
                        }
                        anyHasMorePages = true
                        // Now individually scan strictly newer reports from that split bucket with their narrower `since`.
                        for newer in newerInBucket {
                            guard !rateLimited else { break }
                            guard await canContinue() else { break }
                            let narrowSince = ISO8601DateFormatter().string(from: newer.date.addingTimeInterval(-300))
                            do {
                                let narrowPage = try await self.github.pages(
                                    "issues?state=all&sort=updated&direction=desc&since=\(narrowSince)",
                                    startPage: 1,
                                    maxPages: discoveryMaxPages,
                                    shouldContinue: canContinue
                                )
                                guard await canContinue() else { break }
                                let narrowApplied = await applyMatchedBatch(
                                    rows: narrowPage.items,
                                    targetIncidents: [newer.incident],
                                    allowAssociateOnComplete: !narrowPage.hasMore
                                )
                                if narrowApplied.hasMalformed {
                                    anyError = true
                                    lastSyncError = FeedbackGitHubError.invalidData
                                } else if !narrowPage.hasMore {
                                    anySuccess = true
                                }
                                if !narrowPage.hasMore {
                                    if !narrowApplied.newlyLinked.isEmpty {
                                        acceptedLocalMutations = true
                                        newlyDiscoveredLinks.append(contentsOf: narrowApplied.newlyLinked)
                                    }
                                } else {
                                    let matches = narrowApplied.matchesByIncident[newer.incident] ?? []
                                    let isAmb = narrowApplied.ambiguous.contains(newer.incident) || matches.count > 1
                                    self.state.updateDiscoveryProgress(
                                        incident: newer.incident,
                                        progress: FeedbackDiscoveryProgress(
                                            sinceISO: narrowSince,
                                            nextPage: narrowPage.nextPage,
                                            matchedIssues: Array(matches.prefix(2)),
                                            ambiguous: isAmb,
                                            overLimit: narrowPage.nextPage > maxTotalDiscoveryPages
                                        )
                                    )
                                    acceptedLocalMutations = true
                                    anyHasMorePages = true
                                }
                            } catch FeedbackGitHubError.cancelled, is CancellationError {
                                break
                            } catch FeedbackGitHubError.rateLimited {
                                rateLimited = true
                                anyError = true
                                break
                            } catch {
                                anyError = true
                                lastSyncError = error
                            }
                        }
                    }
                } catch FeedbackGitHubError.cancelled, is CancellationError {
                    break
                } catch FeedbackGitHubError.rateLimited {
                    rateLimited = true
                    anyError = true
                    break
                } catch {
                    anyError = true
                    lastSyncError = error
                }
            }

            // 1B: Resume any reports with saved bounded discovery cursors across batches (H9-23).
            for report in resumingReports {
                guard !rateLimited else { break }
                guard await canContinue() else { break }
                guard let liveReport = self.state.reports.first(where: { $0.incident == report.incident && $0.issue == nil }),
                      let progress = liveReport.discoveryProgress,
                      !progress.overLimit else { continue }
                do {
                    let pageResult = try await self.github.pages(
                        "issues?state=all&sort=updated&direction=desc&since=\(progress.sinceISO)",
                        startPage: progress.nextPage,
                        maxPages: discoveryMaxPages,
                        shouldContinue: canContinue
                    )
                    guard await canContinue() else { break }
                    let applied = await applyMatchedBatch(
                        rows: pageResult.items,
                        targetIncidents: [report.incident],
                        allowAssociateOnComplete: false
                    )
                    if applied.hasMalformed {
                        anyError = true
                        lastSyncError = FeedbackGitHubError.invalidData
                    }
                    var combinedByNumber: [Int: FeedbackIssue] = Dictionary(
                        uniqueKeysWithValues: progress.matchedIssues.map { ($0.number, $0) }
                    )
                    for m in applied.matchesByIncident[report.incident] ?? [] {
                        combinedByNumber[m.number] = m
                    }
                    let combinedMatches = Array(combinedByNumber.values).sorted { $0.number < $1.number }
                    let combinedAmbiguous = progress.ambiguous || applied.ambiguous.contains(report.incident) || combinedMatches.count > 1
                    if pageResult.hasMore {
                        self.state.updateDiscoveryProgress(
                            incident: report.incident,
                            progress: FeedbackDiscoveryProgress(
                                sinceISO: progress.sinceISO,
                                nextPage: pageResult.nextPage,
                                matchedIssues: Array(combinedMatches.prefix(2)),
                                ambiguous: combinedAmbiguous,
                                overLimit: pageResult.nextPage > maxTotalDiscoveryPages
                            )
                        )
                        acceptedLocalMutations = true
                        anyHasMorePages = true
                    } else {
                        self.pendingClearedDiscoveryProgress[report.incident] = progress.sinceISO
                        self.state.updateDiscoveryProgress(incident: report.incident, progress: nil)
                        acceptedLocalMutations = true
                        if !combinedAmbiguous && combinedMatches.count == 1 {
                            let before = self.state.reports.first(where: { $0.incident == report.incident })?.issue?.number
                            try? self.state.associate(incident: report.incident, candidates: combinedMatches, manual: true, compact: false)
                            let after = self.state.reports.first(where: { $0.incident == report.incident })?.issue?.number
                            if let after, after != before {
                                newlyDiscoveredLinks.append((report.incident, after))
                            }
                        }
                        if !applied.hasMalformed {
                            anySuccess = true
                        }
                    }
                } catch FeedbackGitHubError.cancelled, is CancellationError {
                    break
                } catch FeedbackGitHubError.rateLimited {
                    rateLimited = true
                    anyError = true
                    break
                } catch {
                    anyError = true
                    lastSyncError = error
                }
            }

            // Commit Phase 1 accepted links/progress immediately BEFORE starting Phase 2 or associating
            // attachments, so disabling follow-up during Phase 2 never loses discovered links (H9-28).
            if acceptedLocalMutations {
                let phase1Saved = await persistAcceptedPhaseNow()
                acceptedLocalMutations = false
                if phase1Saved && !newlyDiscoveredLinks.isEmpty {
                    for (incID, issueNum) in newlyDiscoveredLinks {
                        if self.state.reports.first(where: { $0.incident == incID })?.issue?.number == issueNum {
                            Task {
                                await FeedbackAttachmentCoordinator.shared.associate(incident: incID, issue: issueNum, client: attachmentClient)
                            }
                        }
                    }
                }
                newlyDiscoveredLinks.removeAll()
            }

            // Phase 2: fetch comments per linked Issue independently with resumable page cursor (H9-24).
            let canRunPhase2: Bool
            if rateLimited {
                canRunPhase2 = false
            } else {
                canRunPhase2 = await canContinue()
            }
            if canRunPhase2 {
                let incidentIDs = self.state.reports.compactMap { $0.issue != nil ? $0.incident : nil }
                for incidentID in incidentIDs {
                    guard await canContinue() else { break }
                    guard let liveReport = self.state.reports.first(where: { $0.incident == incidentID }),
                          let liveIssue = liveReport.issue else { continue }
                    let targetIssueNumber = liveIssue.number
                    // Associate attachments only for links already confirmed persisted on disk (H9-28).
                    if self.loadedFromDiskIncidents.contains(incidentID) {
                        Task {
                            await FeedbackAttachmentCoordinator.shared.associate(incident: incidentID, issue: targetIssueNumber, client: attachmentClient)
                        }
                    }
                    let cursor = liveReport.commentCursor
                    let sinceISO: String
                    let startPage: Int
                    if let cursor {
                        sinceISO = cursor.sinceISO
                        startPage = max(1, cursor.nextPage)
                    } else {
                        let liveCursor = liveReport.effectiveLastReplyDate ?? liveIssue.createdAt
                        sinceISO = ISO8601DateFormatter().string(from: liveCursor.addingTimeInterval(-1))
                        startPage = 1
                    }
                    do {
                        let pageResult = try await self.github.pages(
                            "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                            startPage: startPage,
                            maxPages: commentMaxPages,
                            shouldContinue: canContinue
                        )
                        guard await canContinue() else { break }
                        // Verify this report STILL owns `targetIssueNumber` after suspension (H8-17).
                        guard self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber else {
                            continue
                        }
                        // Decode comment rows off `@MainActor` (H9-54) without head-of-line blocking behind `persistenceQueue`, while keeping strict atomic validation (H7-13).
                        let decodedBatch: (replies: [FeedbackReply], hasMalformed: Bool) = await withCheckedContinuation { cont in
                            self.decodingQueue.async {
                                var parsed: [FeedbackReply] = []
                                parsed.reserveCapacity(pageResult.items.count)
                                for row in pageResult.items {
                                    if let r = Self.reply(row) {
                                        parsed.append(r)
                                    } else {
                                        cont.resume(returning: ([], true))
                                        return
                                    }
                                }
                                cont.resume(returning: (parsed, false))
                            }
                        }
                        guard await canContinue() else { break }
                        guard self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber else {
                            continue
                        }
                        if decodedBatch.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                            continue
                        }
                        self.state.merge(number: targetIssueNumber, replies: decodedBatch.replies, compact: false)
                        if pageResult.hasMore {
                            self.pendingClearedCommentCursors.removeValue(forKey: incidentID)
                            self.state.updateCommentCursor(
                                incident: incidentID,
                                issueNumber: targetIssueNumber,
                                cursor: FeedbackCommentCursor(sinceISO: sinceISO, nextPage: pageResult.nextPage)
                            )
                            anyHasMorePages = true
                        } else {
                            if let priorCursor = cursor {
                                self.pendingClearedCommentCursors[incidentID] = priorCursor.sinceISO
                            }
                            self.state.updateCommentCursor(incident: incidentID, issueNumber: targetIssueNumber, cursor: nil)
                        }
                        acceptedLocalMutations = true
                        self.persistRevision &+= 1
                        anySuccess = true
                    } catch FeedbackGitHubError.cancelled, is CancellationError {
                        break
                    } catch FeedbackGitHubError.rateLimited {
                        rateLimited = true
                        anyError = true
                        break
                    } catch {
                        anyError = true
                        lastSyncError = error
                    }
                }
            }

            // If network fetching was disabled/cancelled mid-refresh AFTER accepting local Phase 2 merges,
            // persist those accepted local changes before exiting so nothing is lost (H9-28).
            if !(await canContinue()) {
                if acceptedLocalMutations {
                    self.persistRevision &+= 1
                    self.persistAsync()
                }
                return
            }

            let saved: Bool
            if acceptedLocalMutations || self.hasUnsavedSessionChanges {
                saved = await persistAcceptedPhaseNow()
            } else {
                saved = true
            }
            guard await canContinue() else { return }
            let hadError = anyError
            let hadSuccess = anySuccess
            let hasMore = anyHasMorePages
            let capturedSyncError = lastSyncError
            self.notifyNewReplies()
            if hadError {
                await self.github.markRefreshBackoff()
                let msg = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
                if saved || !hadSuccess {
                    self.status = msg
                }
                self.recordFailure(key: .replySync, stage: "follow-up-sync", error: capturedSyncError, message: msg, recoveryTitle: "Check Now")
            } else {
                self.clearFailure(for: .replySync)
                await self.github.markRefreshSucceeded()
                // Avoid reporting "Replies checked." prematurely when a follow-up forced check for a newly switched Issue is queued (H8-17).
                if saved && !self.pendingForcedRefresh {
                    self.status = ErrorFeedback.text(
                        hasMore
                            ? "More replies remain; checking will continue shortly."
                            : "Replies checked. Unread reminders stay until you click them."
                    )
                }
            }
        }
    }

    private nonisolated static func date(_ value: Any?) -> Date? { (value as? String).flatMap { ISO8601DateFormatter().date(from: $0) } }

    private nonisolated static func extractIncidentMarkers(from body: String) -> Set<UUID> {
        var found = Set<UUID>()
        for line in body.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("Incident: ") {
                let idText = String(trimmed.dropFirst("Incident: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let uuid = UUID(uuidString: idText) {
                    found.insert(uuid)
                }
            }
        }
        return found
    }

    /// Classifies raw discovery rows independent of optional author details (`H9-25`):
    /// - Missing/null `user` uses `"Unknown author"` instead of silently dropping the row.
    /// - Undecodable non-PR rows still contribute incident markers to `ambiguousIncidents` (or mark
    ///   all pending incidents ambiguous if the row body itself is missing/invalid) so uniqueness is
    ///   never falsely claimed on a partial decode.
    private nonisolated static func classifyDiscoveryRows(
        _ rows: [[String: Any]],
        pendingIncidents: Set<UUID>
    ) -> (matches: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool) {
        var matches: [UUID: [FeedbackIssue]] = [:]
        var ambiguous = Set<UUID>()
        var hasMalformed = false
        for raw in rows where raw["pull_request"] == nil {
            if let decoded = Self.issue(raw) {
                let markers = extractIncidentMarkers(from: decoded.body)
                for id in markers where pendingIncidents.contains(id) {
                    var stripped = decoded
                    stripped.body = ""
                    var list = matches[id] ?? []
                    if !list.contains(where: { $0.number == stripped.number }) {
                        list.append(stripped)
                        matches[id] = list
                    }
                    if list.count > 1 {
                        ambiguous.insert(id)
                    }
                }
            } else {
                hasMalformed = true
                if let body = raw["body"] as? String {
                    let markers = extractIncidentMarkers(from: body)
                    for id in markers where pendingIncidents.contains(id) {
                        ambiguous.insert(id)
                    }
                } else {
                    ambiguous.formUnion(pendingIncidents)
                }
            }
        }
        return (matches, ambiguous, hasMalformed)
    }

    private nonisolated static func issue(_ raw: [String: Any]) -> FeedbackIssue? {
        guard let number = raw["number"] as? Int, number > 0,
              let title = raw["title"] as? String,
              let created = date(raw["created_at"]) else { return nil }
        let rawLogin = ((raw["user"] as? [String: Any])?["login"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (rawLogin?.isEmpty == false) ? rawLogin! : ErrorFeedback.text("Unknown author")
        return FeedbackIssue(number: number, title: String(title.prefix(500)), body: raw["body"] as? String ?? "", author: author, createdAt: created)
    }
    private nonisolated static func reply(_ raw: [String: Any]) -> FeedbackReply? {
        guard let id = raw["id"] as? Int64, id > 0,
              let created = date(raw["created_at"]) else { return nil }
        let rawLogin = ((raw["user"] as? [String: Any])?["login"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (rawLogin?.isEmpty == false) ? rawLogin! : ErrorFeedback.text("Unknown author")
        return FeedbackReply(
            id: id,
            author: author,
            body: String((raw["body"] as? String ?? "").prefix(4000)),
            createdAt: created,
            updatedAt: date(raw["updated_at"])
        )
    }

    func notifyNewReplies() {
        guard (systemNotificationsAvailable || notificationAdder != nil), effectiveEnabled else { return }
        let grouped = Dictionary(grouping: state.unread, by: { $0.issue.number })
        let sentSet = Set(notifiedLog)
        for items in grouped.values {
            // Use the SAME newest unread reply for notification click target, in-flight guard, and dedup log (H6-20).
            guard let target = items.last,
                  !sentSet.contains(target.id),
                  !inFlightNotificationIDs.contains(target.id) else { continue }
            inFlightNotificationIDs.insert(target.id)
            let content = UNMutableNotificationContent()
            content.title = "FluxMarkdown · #\(target.issue.number)"
            content.body = ErrorFeedback.text("Your Issue has a new reply. Click to open it.")
            content.userInfo = ["reply": target.id]
            content.threadIdentifier = "issue-\(target.issue.number)"
            let request = UNNotificationRequest(identifier: "issue-\(target.issue.number)", content: content, trigger: nil)
            let targetID = target.id
            let completion: @Sendable (Error?) -> Void = { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.inFlightNotificationIDs.remove(targetID)
                    // Record dedup ID only after the notification system confirms acceptance.
                    if error == nil {
                        self.notifiedLog = Self.appendNotifiedID(targetID, to: self.notifiedLog, limit: 1000)
                    }
                }
            }
            if let adder = notificationAdder {
                adder(request, completion)
            } else {
                UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Handles a reply notification click, queuing it while initial history load is in flight and
    /// opening My Feedback if history failed to load (H9-29).
    func handleNotificationClick(replyID: String) {
        if initialLoadInFlight {
            if !pendingNotificationClickIDs.contains(replyID) {
                pendingNotificationClickIDs.append(replyID)
            }
            return
        }
        if historyUnavailable {
            show()
            return
        }
        if let item = state.unread.first(where: { $0.id == replyID }) {
            open(item)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let id = response.notification.request.content.userInfo["reply"] as? String {
            Task { @MainActor [weak self] in
                defer { completionHandler() }
                self?.handleNotificationClick(replyID: id)
            }
        } else {
            completionHandler()
        }
    }

    func show() {
        if let hook = showMyFeedbackHookForTesting {
            hook()
            return
        }
        reloadAttachmentJobs()
        if window == nil {
            let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let geometry = Self.fittedWindowGeometry(forVisibleFrame: visibleFrame)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: geometry.initialSize), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.minSize = geometry.minSize
            window.title = ErrorFeedback.text("My Feedback"); window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FeedbackFollowUpView(controller: self)); window.center(); self.window = window
        }
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil); refresh(force: true)
    }
}

/// Shared contextual failure banner reused across top-level notices AND inline attachment/reply/link rows
/// so every failure includes the reporting disclosure, diagnostic review option, and dismiss action (H9-50, H9-52).
private struct FollowUpFailureBannerView: View {
    let failure: FollowUpFailure
    let primaryAction: () -> Void
    let reportAction: () -> Void
    let reviewAction: () -> Void
    let dismissAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(failure.message).font(.caption).foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(ErrorFeedback.disclosure).font(.caption2).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button(ErrorFeedback.text(failure.recoveryTitle), action: primaryAction)
                    Button(ErrorFeedback.text("Report This Problem"), action: reportAction)
                }
                HStack(spacing: 8) {
                    Button(ErrorFeedback.text("Review Feedback…"), action: reviewAction)
                    Button(ErrorFeedback.text("Dismiss"), action: dismissAction)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
    }
}

private struct FeedbackFollowUpView: View {
    @ObservedObject var controller: FeedbackFollowUpController
    @State private var links: [UUID: String] = [:]
    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                Text(ErrorFeedback.text("My Feedback")).font(.title2)
                Toggle(
                    ErrorFeedback.text("Check my submitted Issues for replies"),
                    isOn: Binding(get: { controller.followRepliesEnabled }, set: { controller.enable($0) })
                )
                Text(ErrorFeedback.text("Checks public GitHub Issues while FluxMarkdown is running. Replies missed while offline are checked next time. Unread markers clear only when you click a reply."))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button(ErrorFeedback.text("Check Now")) { controller.refresh(force: true) }
                        if controller.historyUnavailable {
                            Button(ErrorFeedback.text("Reload Feedback History")) {
                                controller.retryLoadHistoryAndMergeAsync()
                            }
                        } else if controller.hasUnsavedSessionChanges {
                            Button(ErrorFeedback.text("Retry Save")) {
                                controller.retrySaveAsync()
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        Button(ErrorFeedback.text("Enable System Notifications…")) { controller.askNotifications() }
                        if controller.notificationsDenied {
                            Button(ErrorFeedback.text("Open Notification Settings…")) { controller.openNotificationSettings() }
                        }
                    }
                }
                if !controller.status.isEmpty {
                    Text(controller.status).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                // Scoped contextual failure banners inside outer ScrollView so multiple failures never
                // push replies or attachments off-screen on compact displays (H8-24, H9-39, H9-51).
                ForEach(controller.orderedBannerFailures) { failure in
                    FollowUpFailureBannerView(
                        failure: failure,
                        primaryAction: {
                            switch failure.key {
                            case .historyLoad:
                                controller.retryLoadHistoryAndMergeAsync()
                            case .historySave:
                                controller.retrySaveAsync()
                            case .replySync:
                                controller.refresh(force: true)
                            case .notificationAuthorization:
                                controller.askNotifications()
                            case .notificationSettings:
                                controller.openNotificationSettings()
                            case .attachmentDelete, .attachmentReview:
                                controller.reloadAttachmentJobs()
                            case .replyOpen, .manualLink:
                                break
                            }
                        },
                        reportAction: { controller.reportFailure(failure) },
                        reviewAction: { controller.reviewFailure(failure) },
                        dismissAction: { controller.dismissFailure(for: failure.key) }
                    )
                }

                if !controller.state.unread.isEmpty {
                    Divider()
                    ForEach(controller.state.unread) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Button("● #\(item.issue.number) · @\(item.reply.author)") { controller.open(item) }
                            Text(item.reply.body).lineLimit(3)
                            Button(ErrorFeedback.text("Copy Link")) {
                                _ = controller.copyReplyLink(item.url, forItemID: item.id)
                            }
                            if let failedURL = controller.failedCopyLinks[item.id] {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    HStack {
                                        SelectableFollowUpLinkField(text: failedURL.absoluteString)
                                            .frame(height: 20)
                                        Button(ErrorFeedback.text("Dismiss")) {
                                            controller.dismissFailedCopyLink(forItemID: item.id)
                                        }
                                    }
                                }
                            }
                            if let openFailure = controller.scopedFailures[.replyOpen(item.id)] {
                                FollowUpFailureBannerView(
                                    failure: openFailure,
                                    primaryAction: { controller.open(item) },
                                    reportAction: { controller.reportFailure(openFailure) },
                                    reviewAction: { controller.reviewFailure(openFailure) },
                                    dismissAction: { controller.dismissFailure(for: openFailure.key) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !controller.state.reports.isEmpty {
                    Divider()
                    ForEach(controller.state.reports) { report in
                        VStack(alignment: .leading, spacing: 4) {
                            if let issue = report.issue {
                                // General Issue links never acknowledge reply reminders.
                                Link("#\(issue.number) · \(issue.title)", destination: issue.url)
                            } else {
                                Text(ErrorFeedback.text("Waiting to find the submitted Issue"))
                                Text(report.incident.uuidString).font(.caption)
                                if report.discoveryProgress?.overLimit == true {
                                    Text(ErrorFeedback.text("Too many recent Issues to auto-match; paste the Issue link below."))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack {
                                    TextField(ErrorFeedback.text("Paste Issue link"), text: Binding(get: { links[report.incident] ?? "" }, set: { links[report.incident] = $0 }))
                                    Button(ErrorFeedback.text("Link Issue")) { controller.link(links[report.incident] ?? "", incident: report.incident) }
                                    Button(ErrorFeedback.text("Stop Tracking")) { controller.untrack(report.incident) }
                                }
                            }
                            if let linkFailure = controller.scopedFailures[.manualLink(report.incident)] {
                                FollowUpFailureBannerView(
                                    failure: linkFailure,
                                    primaryAction: { controller.link(links[report.incident] ?? "", incident: report.incident) },
                                    reportAction: { controller.reportFailure(linkFailure) },
                                    reviewAction: { controller.reviewFailure(linkFailure) },
                                    dismissAction: { controller.dismissFailure(for: linkFailure.key) }
                                )
                            }
                            // Render Issue conflicts independently of whether a primary link is present (H7-24).
                            if let conflicting = report.conflictingIssue {
                                VStack(alignment: .leading, spacing: 4) {
                                    if let issue = report.issue {
                                        Text(String(format: ErrorFeedback.text("Conflict: saved history points to #%d, while this session linked #%d."), issue.number, conflicting.number))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        HStack {
                                            Button(String(format: ErrorFeedback.text("Keep #%d"), issue.number)) {
                                                controller.resolveIssueConflict(incident: report.incident, adoptConflicting: false)
                                            }
                                            Button(String(format: ErrorFeedback.text("Switch to #%d"), conflicting.number)) {
                                                controller.resolveIssueConflict(incident: report.incident, adoptConflicting: true)
                                            }
                                        }
                                    } else {
                                        Text(String(format: ErrorFeedback.text("Issue #%d is already linked to another report. Dismiss this conflict or link a different Issue."), conflicting.number))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Button(ErrorFeedback.text("Dismiss Conflict")) {
                                            controller.resolveIssueConflict(incident: report.incident, adoptConflicting: false)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !controller.attachmentJobs.isEmpty {
                    Divider()
                    Text(ErrorFeedback.text("Feedback Attachments")).font(.headline)
                    ForEach(controller.attachmentJobs) { job in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(job.displayName).font(.callout)
                                    Text(ErrorFeedback.text(job.statusLabelKey)).font(.caption).foregroundColor(.secondary)
                                    Text(job.incident.id.uuidString).font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button(ErrorFeedback.text("Review…")) { controller.reviewAttachmentJobWithOutcome(job) }
                                Button(ErrorFeedback.text("Delete")) { controller.deleteAttachmentJob(job) }
                            }
                            if let deleteFailure = controller.scopedFailures[.attachmentDelete(job.incident.id, job.key)] {
                                FollowUpFailureBannerView(
                                    failure: deleteFailure,
                                    primaryAction: { controller.deleteAttachmentJob(job) },
                                    reportAction: { controller.reportFailure(deleteFailure) },
                                    reviewAction: { controller.reviewFailure(deleteFailure) },
                                    dismissAction: { controller.dismissFailure(for: deleteFailure.key) }
                                )
                            }
                            if let reviewFailure = controller.scopedFailures[.attachmentReview(job.incident.id, job.key)] {
                                FollowUpFailureBannerView(
                                    failure: reviewFailure,
                                    primaryAction: { controller.reviewAttachmentJobWithOutcome(job) },
                                    reportAction: { controller.reportFailure(reviewFailure) },
                                    reviewAction: { controller.reviewFailure(reviewFailure) },
                                    dismissAction: { controller.dismissFailure(for: reviewFailure.key) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .padding(20)
        }
        .frame(minWidth: 460, minHeight: 320)
        .interfaceLayoutDirection(for: AppearancePreference.shared.uiLanguage)
    }
}

/// AppKit-backed selectable read-only text field (works on macOS 11+ as well as macOS 12+)
/// so failed reply-link copies stay keyboard-selectable next to their reply across refreshes.
private struct SelectableFollowUpLinkField: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.isSelectable = true
        field.isEditable = false
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }
}
