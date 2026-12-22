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

    /// Bounded pagination returning all fetched rows plus an accurate `hasMore` flag derived from
    /// HTTP `Link` headers or a single bounded lookahead probe on an exact page-limit multiple,
    /// so exact 2,000-row intervals succeed cleanly and larger intervals advance resumable cursors (H8-18).
    func pages(
        _ path: String,
        maxPages: Int = 20,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> (items: [[String: Any]], hasMore: Bool) {
        var all: [[String: Any]] = []
        var lastHasNextLink: Bool? = nil
        let separator = path.contains("?") ? "&" : "?"
        for page in 1...max(1, maxPages) {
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
            if rows.count < 100 { return (all, false) }
        }
        if let lastHasNextLink {
            return (all, lastHasNextLink)
        }
        // No Link header present on exact multiple of (maxPages * 100): perform one bounded lookahead page.
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        let (probeData, _) = try await fetchWithMeta(path + separator + "per_page=100&page=\(maxPages + 1)")
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        guard let probeRows = try JSONSerialization.jsonObject(with: probeData) as? [[String: Any]] else {
            throw FeedbackGitHubError.invalidData
        }
        return (all, !probeRows.isEmpty)
    }
}

enum FollowUpOperationKey: Hashable {
    case historyLoad
    case historySave
    case replySync
    case attachmentDelete(UUID)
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
    private var pendingUntrackedIncidents = Set<UUID>()
    private var pendingConflictResolutions: [UUID: FeedbackConflictResolution] = [:]
    private var pendingClearedUnlinkedConflicts: [UUID: Int] = [:]
    /// Dedicated serial persistence worker so cross-process `flock` waits and large reads never freeze the main actor (H7-12, H8-20).
    private let persistenceQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.Persistence", qos: .utility)
    private var persistRevision: UInt64 = 0
    private var inFlightPersistCount = 0
    private var persistDrainContinuations: [CheckedContinuation<Void, Never>] = []
    private var attachmentJobsScanRevision: UInt64 = 0
    private var reviewHydrationRevision: UInt64 = 0
    private var deletedAttachmentKeys: [UUID: String] = [:]
    private var window: NSWindow?
    private var jobsObserver: NSObjectProtocol?
    private var inFlightNotificationIDs = Set<String>()
    @Published var failedCopyLinks: [String: URL] = [:]

    /// Test hooks for deterministic notification delivery, persistence ordering, and off-main hydration testing.
    var notificationAdder: ((UNNotificationRequest, @escaping (Error?) -> Void) -> Void)?
    var notificationAuthorizer: ((@escaping (Bool, Error?) -> Void) -> Void)?
    var attachmentClientProvider: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }
    var beforePersistWriteHook: (() -> Void)?
    var attachmentDraftHydrator: (FeedbackAttachmentJob) -> IncidentDraft = { $0.draft() }
    var showReviewedDraftHandler: (IncidentDraft) -> Void = { ErrorFeedback.showDraft($0) }
    var reportFailureHandler: ((IncidentDraft, Bool) -> Void)?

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
        deferInitialLoad: Bool = false
    ) {
        self.file = file
        self.defaults = defaults
        self.attachmentJobsProvider = attachmentJobsProvider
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
        let keys: [FollowUpOperationKey] = [.historyLoad, .historySave, .replySync]
        var list = keys.compactMap { scopedFailures[$0] }
        let activeJobIDs = Set(attachmentJobs.map(\.incident.id))
        for (key, failure) in scopedFailures {
            if case .attachmentDelete(let incidentID) = key, !activeJobIDs.contains(incidentID) {
                list.append(failure)
            }
        }
        return list
    }

    /// Loads initial persisted follow-up history and attachment metadata off `@MainActor` (H8-20).
    private func loadInitialStateAsync() {
        initialLoadInFlight = true
        let targetFile = file
        let provider = attachmentJobsProvider
        attachmentJobsScanRevision &+= 1
        let capturedJobsRev = attachmentJobsScanRevision
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            let loadResult = Result { try FeedbackFollowUpState.loadIfPresent(from: targetFile) }
            let jobs = provider()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishPersistWaiterTick() }
                self.initialLoadInFlight = false
                if self.attachmentJobsScanRevision == capturedJobsRev {
                    self.attachmentJobs = jobs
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
                            clearedUnlinkedConflicts: self.pendingClearedUnlinkedConflicts
                        )
                        self.loadedFromDiskIncidents = Set(loaded.reports.map(\.incident))
                    }
                    self.clearFailure(for: .historyLoad)
                }
                NSApp?.dockTile.badgeLabel = self.unreadCount > 0 ? String(self.unreadCount) : nil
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
    /// change notifications never stalls `@MainActor` (H8-20).
    func reloadAttachmentJobs(completion: (() -> Void)? = nil) {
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
                defer {
                    self.finishPersistWaiterTick()
                    completion?()
                }
                guard self.attachmentJobsScanRevision == capturedRev else { return }
                self.attachmentJobs = jobs
            }
        }
    }

    func start() {
        if systemNotificationsAvailable { UNUserNotificationCenter.current().delegate = self }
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
            status = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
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
        let handleResult: @Sendable (Bool, Error?) -> Void = { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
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
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            _ = openURL(url)
        }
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

    private func finishPersistWaiterTick() {
        inFlightPersistCount = max(0, inFlightPersistCount - 1)
        if inFlightPersistCount == 0 && !persistDrainContinuations.isEmpty {
            let waiters = persistDrainContinuations
            persistDrainContinuations.removeAll()
            for w in waiters { w.resume() }
        }
    }

    /// Persists an immutable state snapshot on the serial background persistence worker so cross-process
    /// `flock` waits never block the UI thread; preserves newer in-memory mutations by revision (H7-12).
    private func persistAsync(onSuccessStatus: String? = nil, completion: ((Bool) -> Void)? = nil) {
        if historyUnavailable {
            hasUnsavedSessionChanges = true
            status = ErrorFeedback.text("Unsaved changes in this session could not be written until feedback history is reloaded.")
            completion?(false)
            return
        }
        state.compactForStorage()
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let untrackedIDs = pendingUntrackedIncidents
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        let capturedRevision = persistRevision
        let targetFile = file
        let preWriteHook = beforePersistWriteHook
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            preWriteHook?()
            let writeResult = Result {
                try FeedbackFollowUpState.updateAtomically(at: targetFile) { disk in
                    try disk.mergeAtomicDelta(
                        from: localSnapshot,
                        loadedFromDisk: loadedIDs,
                        untracked: untrackedIDs,
                        conflictResolutions: resolutions,
                        clearedUnlinkedConflicts: clearedConflicts
                    )
                }
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(false)
                    return
                }
                defer { self.finishPersistWaiterTick() }
                switch writeResult {
                case .failure(let error):
                    self.hasUnsavedSessionChanges = true
                    if case FeedbackStateError.conflictChanged = error {
                        // Another session modified the conflicting Issue pair before our save acquired the lock (Q8-10, H8-16).
                        self.pendingConflictResolutions.removeAll()
                        if let fresh = try? FeedbackFollowUpState.load(from: targetFile) {
                            self.state = fresh
                            self.loadedFromDiskIncidents = Set(fresh.reports.map(\.incident))
                        }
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
                        self.hasUnsavedSessionChanges = false
                        if let onSuccessStatus { self.status = onSuccessStatus }
                    } else {
                        // Newer session edits arrived while disk I/O was in flight: preserve them and follow up.
                        self.state.mergeRecoveredDiskHistory(
                            merged,
                            untrackedIncidents: self.pendingUntrackedIncidents,
                            clearedUnlinkedConflicts: self.pendingClearedUnlinkedConflicts
                        )
                        self.loadedFromDiskIncidents = Set(merged.reports.map(\.incident))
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
        state.compactForStorage()
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let untrackedIDs = pendingUntrackedIncidents
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        do {
            let merged = try persistenceQueue.sync {
                try FeedbackFollowUpState.updateAtomically(at: file) { disk in
                    try disk.mergeAtomicDelta(
                        from: localSnapshot,
                        loadedFromDisk: loadedIDs,
                        untracked: untrackedIDs,
                        conflictResolutions: resolutions,
                        clearedUnlinkedConflicts: clearedConflicts
                    )
                }
            }
            state = merged
            loadedFromDiskIncidents = Set(merged.reports.map(\.incident))
            pendingUntrackedIncidents.removeAll()
            pendingConflictResolutions.removeAll()
            pendingClearedUnlinkedConflicts.removeAll()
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
        if state.activate(item, open: openURL) {
            // Clear any stale failed-copy fallback associated with the newly opened reply row (H5-25).
            dismissFailedCopyLink(forItemID: item.id)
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
            status = ErrorFeedback.text("Could not open the reply. Try again or copy its link.")
        }
    }

    func link(_ input: String, incident: UUID) {
        guard let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let number = FeedbackIssue.number(from: url) else {
            status = ErrorFeedback.text("Paste a FluxMarkdown GitHub Issue link.")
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
                try self.state.associate(incident: incident, candidates: [issue], manual: true)
                if let priorUnlinkedConflict {
                    self.pendingClearedUnlinkedConflicts[incident] = priorUnlinkedConflict
                }
                self.persistRevision &+= 1
                self.persistAsync()
                self.refresh(force: true)
            } catch FeedbackGitHubError.rateLimited {
                self.status = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
            } catch {
                self.status = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
            }
        }
    }

    /// Hydrates a large sidecar document draft off `@MainActor` with revision & deletion checks
    /// so reviewing an attachment never freezes UI interaction or shows a deleted/replaced draft (H8-20).
    func reviewAttachmentJob(_ job: FeedbackAttachmentJob, completion: ((Bool) -> Void)? = nil) {
        reviewHydrationRevision &+= 1
        let capturedRev = reviewHydrationRevision
        let expectedKey = job.key
        let incidentID = job.incident.id
        let hydrator = attachmentDraftHydrator
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            let draft = hydrator(job)
            let stillMatchesOnDisk: Bool
            do {
                if let liveMeta = try FeedbackAttachmentJob.loadMetadataIfPresent(incidentID) {
                    stillMatchesOnDisk = (liveMeta.key == expectedKey)
                } else {
                    stillMatchesOnDisk = false
                }
            } catch {
                stillMatchesOnDisk = false
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(false)
                    return
                }
                defer { self.finishPersistWaiterTick() }
                guard self.reviewHydrationRevision == capturedRev,
                      stillMatchesOnDisk,
                      self.deletedAttachmentKeys[incidentID] != expectedKey else {
                    completion?(false)
                    return
                }
                if let listed = self.attachmentJobs.first(where: { $0.incident.id == incidentID }),
                   listed.key != expectedKey {
                    completion?(false)
                    return
                }
                self.showReviewedDraftHandler(draft)
                completion?(true)
            }
        }
    }

    func deleteAttachmentJob(_ job: FeedbackAttachmentJob) {
        let client = attachmentClientProvider()
        let expectedKey = job.key
        let incidentID = job.incident.id
        reviewHydrationRevision &+= 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Pass the exact displayed job key so a stale My Feedback row never deletes a replacement job (H05).
                let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                    incident: incidentID,
                    expectedKey: expectedKey,
                    client: client
                )
                self.clearFailure(for: .attachmentDelete(incidentID))
                switch outcome {
                case .localDiscarded:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("Local attachment draft discarded.")
                case .notFound:
                    // Distinguish a genuine already-gone draft from a replacement job with a different key (H6-24).
                    if let current = try? FeedbackAttachmentJob.loadMetadataIfPresent(incidentID),
                       current.key != expectedKey {
                        self.status = ErrorFeedback.text("Attachment changed since review. Review the updated attachment before deleting.")
                    } else {
                        self.deletedAttachmentKeys[incidentID] = expectedKey
                        self.status = ErrorFeedback.text("Local attachment draft discarded.")
                    }
                case .serverRevoked:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("Uploaded attachment deleted.")
                case .absentOnServerDiscarded:
                    self.deletedAttachmentKeys[incidentID] = expectedKey
                    self.status = ErrorFeedback.text("No server upload was found; local draft removed.")
                case .pendingConfirmation:
                    let msg = ErrorFeedback.text("Deletion pending confirmation. Keep this entry and retry Delete shortly.")
                    self.status = msg
                    self.recordFailure(key: .attachmentDelete(incidentID), stage: "attachment-delete", error: nil, message: msg, recoveryTitle: "Delete")
                }
                self.reloadAttachmentJobs()
            } catch {
                let msg = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
                self.status = msg
                self.recordFailure(key: .attachmentDelete(incidentID), stage: "attachment-delete", error: error, message: msg, recoveryTitle: "Delete")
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

            // Phase 1: auto-discover unlinked drafts (isolated from already-linked Issue comment checks).
            let unlinkedDates = self.state.reports.filter { $0.issue == nil }.map(\.date)
            if let oldest = unlinkedDates.min() {
                do {
                    let since = ISO8601DateFormatter().string(from: oldest.addingTimeInterval(-300))
                    let pageResult = try await self.github.pages("issues?state=all&sort=updated&direction=desc&since=\(since)", shouldContinue: canContinue)
                    guard await canContinue() else { return }
                    if pageResult.hasMore {
                        // Preserve exact-one uniqueness across pages: do not auto-associate from a truncated discovery list (H8-18).
                        anyError = true
                    } else {
                        let issues = pageResult.items.filter { $0["pull_request"] == nil }.compactMap(Self.issue)
                        var mutated = false
                        for report in self.state.reports where report.issue == nil {
                            let beforeIssue = report.issue?.number
                            let beforeConflict = report.conflictingIssue?.number
                            try? self.state.associate(incident: report.incident, candidates: issues)
                            let after = self.state.reports.first(where: { $0.incident == report.incident })
                            if after?.issue?.number != beforeIssue || after?.conflictingIssue?.number != beforeConflict {
                                mutated = true
                            }
                        }
                        if mutated {
                            // Bump persistRevision immediately so an in-flight older save cannot overwrite associations (H8-15).
                            self.persistRevision &+= 1
                        }
                        anySuccess = true
                    }
                } catch FeedbackGitHubError.cancelled, is CancellationError {
                    return
                } catch FeedbackGitHubError.rateLimited {
                    rateLimited = true
                    anyError = true
                } catch {
                    // Preserve already-linked Issue checks even when unlinked auto-discovery hits an error/page bound.
                    anyError = true
                    lastSyncError = error
                }
            }

            // Phase 2: fetch comments per linked Issue independently; re-read live Issue & cursor before
            // each fetch and re-verify ownership after await so topology changes are never dropped (H8-17).
            if !rateLimited {
                let incidentIDs = self.state.reports.compactMap { $0.issue != nil ? $0.incident : nil }
                let attachmentClient = self.attachmentClientProvider()
                for incidentID in incidentIDs {
                    guard await canContinue() else { return }
                    guard let liveReport = self.state.reports.first(where: { $0.incident == incidentID }),
                          let liveIssue = liveReport.issue else { continue }
                    let liveCursor = liveReport.effectiveLastReplyDate ?? liveIssue.createdAt
                    let targetIssueNumber = liveIssue.number
                    Task {
                        await FeedbackAttachmentCoordinator.shared.associate(incident: incidentID, issue: targetIssueNumber, client: attachmentClient)
                    }
                    do {
                        let since = ISO8601DateFormatter().string(from: liveCursor.addingTimeInterval(-1))
                        let pageResult = try await self.github.pages("issues/\(targetIssueNumber)/comments?since=\(since)", shouldContinue: canContinue)
                        guard await canContinue() else { return }
                        // Verify this report STILL owns `targetIssueNumber` after suspension (H8-17).
                        guard self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber else {
                            continue
                        }
                        // Decode every comment row strictly: use localized unknown-author fallback for deleted/missing
                        // user objects, and fail the page atomically if any row lacks a valid ID or timestamp so
                        // `lastReplyDate` never silently advances past an undecodable comment (H7-13).
                        var parsedReplies: [FeedbackReply] = []
                        var hasMalformedRow = false
                        for row in pageResult.items {
                            if let decoded = Self.reply(row) {
                                parsedReplies.append(decoded)
                            } else {
                                hasMalformedRow = true
                                break
                            }
                        }
                        if hasMalformedRow {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                            continue
                        }
                        self.state.merge(number: targetIssueNumber, replies: parsedReplies)
                        // Immediately bump persistRevision on every merge so an earlier held save cannot overwrite
                        // newly fetched replies before this loop completes (H8-15).
                        self.persistRevision &+= 1
                        anySuccess = true
                        if pageResult.hasMore {
                            anyHasMorePages = true
                        }
                    } catch FeedbackGitHubError.cancelled, is CancellationError {
                        return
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

            guard await canContinue() else { return }
            self.persistRevision &+= 1
            let hadError = anyError
            let hadSuccess = anySuccess
            let hasMore = anyHasMorePages
            let capturedSyncError = lastSyncError
            let saved: Bool = await withCheckedContinuation { continuation in
                self.persistAsync { ok in
                    continuation.resume(returning: ok)
                }
            }
            guard await canContinue() else { return }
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

    private static func date(_ value: Any?) -> Date? { (value as? String).flatMap { ISO8601DateFormatter().date(from: $0) } }
    private static func issue(_ raw: [String: Any]) -> FeedbackIssue? {
        guard let number = raw["number"] as? Int, number > 0, let title = raw["title"] as? String,
              let author = (raw["user"] as? [String: Any])?["login"] as? String, let created = date(raw["created_at"]) else { return nil }
        return FeedbackIssue(number: number, title: String(title.prefix(500)), body: raw["body"] as? String ?? "", author: author, createdAt: created)
    }
    private static func reply(_ raw: [String: Any]) -> FeedbackReply? {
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

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let id = response.notification.request.content.userInfo["reply"] as? String {
            Task { @MainActor [weak self] in
                defer { completionHandler() }
                guard let self, let item = self.state.unread.first(where: { $0.id == id }) else { return }
                self.open(item)
            }
        } else {
            completionHandler()
        }
    }

    func show() {
        reloadAttachmentJobs()
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = ErrorFeedback.text("My Feedback"); window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FeedbackFollowUpView(controller: self)); window.center(); self.window = window
        }
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil); refresh(force: true)
    }
}

private struct FeedbackFollowUpView: View {
    @ObservedObject var controller: FeedbackFollowUpController
    @State private var links: [UUID: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ErrorFeedback.text("My Feedback")).font(.title2)
            Toggle(
                ErrorFeedback.text("Check my submitted Issues for replies"),
                isOn: Binding(get: { controller.followRepliesEnabled }, set: { controller.enable($0) })
            )
            Text(ErrorFeedback.text("Checks public GitHub Issues while FluxMarkdown is running. Replies missed while offline are checked next time. Unread markers clear only when you click a reply.")).font(.caption)
            HStack {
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
                Button(ErrorFeedback.text("Enable System Notifications…")) { controller.askNotifications() }
                if controller.notificationsDenied {
                    Button(ErrorFeedback.text("Open Notification Settings…")) { controller.openNotificationSettings() }
                }
            }
            Text(controller.status).font(.caption)
            // Scoped contextual failure banners preserved independently across unrelated successes (H8-24).
            ForEach(controller.orderedBannerFailures) { failure in
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure.message).font(.caption).foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(ErrorFeedback.disclosure).font(.caption2).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(ErrorFeedback.text(failure.recoveryTitle)) {
                            switch failure.key {
                            case .historyLoad:
                                controller.retryLoadHistoryAndMergeAsync()
                            case .historySave:
                                controller.retrySaveAsync()
                            case .replySync:
                                controller.refresh(force: true)
                            case .attachmentDelete:
                                controller.reloadAttachmentJobs()
                            }
                        }
                        Button(ErrorFeedback.text("Report This Problem")) { controller.reportFailure(failure) }
                        Button(ErrorFeedback.text("Review Feedback…")) { controller.reviewFailure(failure) }
                        Button(ErrorFeedback.text("Dismiss")) { controller.dismissFailure(for: failure.key) }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
            }
            List {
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
                    }
                }
                ForEach(controller.state.reports) { report in
                    VStack(alignment: .leading) {
                        if let issue = report.issue {
                            // General Issue links never acknowledge reply reminders.
                            Link("#\(issue.number) · \(issue.title)", destination: issue.url)
                        } else {
                            Text(ErrorFeedback.text("Waiting to find the submitted Issue"))
                            Text(report.incident.uuidString).font(.caption)
                            HStack {
                                TextField(ErrorFeedback.text("Paste Issue link"), text: Binding(get: { links[report.incident] ?? "" }, set: { links[report.incident] = $0 }))
                                Button(ErrorFeedback.text("Link Issue")) { controller.link(links[report.incident] ?? "", incident: report.incident) }
                                Button(ErrorFeedback.text("Stop Tracking")) { controller.untrack(report.incident) }
                            }
                        }
                        // Render Issue conflicts independently of whether a primary link is present (H7-24).
                        if let conflicting = report.conflictingIssue {
                            VStack(alignment: .leading, spacing: 4) {
                                if let issue = report.issue {
                                    Text(String(format: ErrorFeedback.text("Conflict: saved history points to #%d, while this session linked #%d."), issue.number, conflicting.number))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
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
                                    Button(ErrorFeedback.text("Dismiss Conflict")) {
                                        controller.resolveIssueConflict(incident: report.incident, adoptConflicting: false)
                                    }
                                }
                            }
                        }
                    }
                }
                if !controller.attachmentJobs.isEmpty {
                    Section(header: Text(ErrorFeedback.text("Feedback Attachments"))) {
                        ForEach(controller.attachmentJobs) { job in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(job.displayName).font(.callout)
                                        Text(ErrorFeedback.text(job.statusLabelKey)).font(.caption).foregroundColor(.secondary)
                                        Text(job.incident.id.uuidString).font(.caption2).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Button(ErrorFeedback.text("Review…")) { controller.reviewAttachmentJob(job) }
                                    Button(ErrorFeedback.text("Delete")) { controller.deleteAttachmentJob(job) }
                                }
                                if let deleteFailure = controller.scopedFailures[.attachmentDelete(job.incident.id)] {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(deleteFailure.message).font(.caption).foregroundColor(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        HStack(spacing: 8) {
                                            Button(ErrorFeedback.text("Delete")) { controller.deleteAttachmentJob(job) }
                                            Button(ErrorFeedback.text("Report This Problem")) { controller.reportFailure(deleteFailure) }
                                            Button(ErrorFeedback.text("Review Feedback…")) { controller.reviewFailure(deleteFailure) }
                                            Button(ErrorFeedback.text("Dismiss")) { controller.dismissFailure(for: deleteFailure.key) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }.padding(20).frame(minWidth: 580, minHeight: 440)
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
