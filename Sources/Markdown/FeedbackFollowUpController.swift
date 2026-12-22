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
    private var cache: [String: (String?, Data)] = [:]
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

    func fetch(_ path: String) async throws -> Data {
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
        if let etag = cache[path]?.0 {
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
            return previous.1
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
        if cache.count >= 100 { cache.removeAll() }
        cache[path] = (http.value(forHTTPHeaderField: "ETag"), data)
        return data
    }

    func pages(_ path: String, shouldContinue: @Sendable () async -> Bool) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...20 {
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            let separator = path.contains("?") ? "&" : "?"
            let data = try await fetch(path + separator + "per_page=100&page=\(page)")
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FeedbackGitHubError.invalidData
            }
            all.append(contentsOf: rows)
            if rows.count < 100 { return all }
        }
        throw FeedbackGitHubError.invalidData // bounded scan, never silently skip a remaining page
    }
}

/// Main-actor owner. No credentials, GitHub mail dependency, or background daemon.
@MainActor
final class FeedbackFollowUpController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = FeedbackFollowUpController()
    @Published private(set) var state = FeedbackFollowUpState()
    @Published private(set) var status = ""
    @Published private(set) var followRepliesEnabled: Bool = true
    @Published private(set) var notificationsDenied = false
    @Published private(set) var attachmentJobs: [FeedbackAttachmentJob] = []

    private let now: () -> Date
    private let file: URL
    private let defaults: UserDefaults
    private let attachmentJobsProvider: () -> [FeedbackAttachmentJob]
    private let github: FeedbackGitHubClient
    private let openURL: (URL) -> Bool
    private let systemNotificationsAvailable: Bool
    private var timer: Timer?
    private var syncing = false
    private var syncGeneration = 0
    private var activeRefreshTask: Task<Void, Never>?
    private var linkingIncidents = Set<UUID>()
    @Published private(set) var historyUnavailable = false
    @Published private(set) var hasUnsavedSessionChanges = false
    private var loadedFromDiskIncidents = Set<UUID>()
    private var pendingUntrackedIncidents = Set<UUID>()
    private var pendingConflictResolutions: [UUID: Bool] = [:]
    private var window: NSWindow?
    private var jobsObserver: NSObjectProtocol?
    private var inFlightNotificationIDs = Set<String>()
    @Published var failedCopyLinks: [String: URL] = [:]

    /// Test hooks for deterministic notification delivery/authorization testing.
    var notificationAdder: ((UNNotificationRequest, @escaping (Error?) -> Void) -> Void)?
    var notificationAuthorizer: ((@escaping (Bool, Error?) -> Void) -> Void)?
    var attachmentClientProvider: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }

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
        attachmentJobsProvider: @escaping () -> [FeedbackAttachmentJob] = { FeedbackAttachmentJob.allMetadata() }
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
        do {
            if let loaded = try FeedbackFollowUpState.loadIfPresent(from: file) {
                state = loaded
                loadedFromDiskIncidents = Set(loaded.reports.map(\.incident))
            }
        } catch {
            historyUnavailable = true
            status = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
        }
        reloadAttachmentJobs()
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

    func reloadAttachmentJobs() {
        attachmentJobs = attachmentJobsProvider()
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
        persist()
        refresh(force: true)
    }

    func untrack(_ incident: UUID) {
        pendingUntrackedIncidents.insert(incident)
        state.untrack(incident: incident)
        persist()
    }

    func resolveIssueConflict(incident: UUID, adoptConflicting: Bool) {
        do {
            try state.resolveIssueConflict(incident: incident, adoptConflicting: adoptConflicting)
            pendingConflictResolutions[incident] = adoptConflicting
            if persist() && adoptConflicting {
                refresh(force: true)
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

    /// Retries loading on-disk history after an initial read failure, merging any in-memory reports
    /// and associations gathered during the outage before atomically saving (H5-18, H6-08).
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
            if persist() {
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

    /// Retries persisting pending local changes (including untracking the final report or while
    /// automatic reply checking is turned off) without requiring a network refresh (H6-19).
    @discardableResult
    func retrySave() -> Bool {
        if historyUnavailable {
            return retryLoadHistoryAndMerge()
        }
        if persist() {
            status = ErrorFeedback.text("Feedback reminders saved.")
            return true
        }
        return false
    }

    @discardableResult private func persist() -> Bool {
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
        do {
            let merged = try FeedbackFollowUpState.updateAtomically(at: file) { disk in
                disk.mergeAtomicDelta(
                    from: localSnapshot,
                    loadedFromDisk: loadedIDs,
                    untracked: untrackedIDs,
                    conflictResolutions: resolutions
                )
            }
            state = merged
            loadedFromDiskIncidents = Set(merged.reports.map(\.incident))
            pendingUntrackedIncidents.removeAll()
            pendingConflictResolutions.removeAll()
        } catch {
            hasUnsavedSessionChanges = true
            status = ErrorFeedback.text("Could not save feedback reminders. Keep this window open and try again.")
            return false
        }
        hasUnsavedSessionChanges = false
        NSApp?.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
        return true
    }

    func open(_ item: FeedbackUnreadReply) {
        if state.activate(item, open: openURL) {
            // Clear any stale failed-copy fallback associated with the newly opened reply row (H5-25).
            dismissFailedCopyLink(forItemID: item.id)
            persist()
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
                try self.state.associate(incident: incident, candidates: [issue], manual: true)
                self.persist()
                self.refresh(force: true)
            } catch FeedbackGitHubError.rateLimited {
                self.status = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
            } catch {
                self.status = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
            }
        }
    }

    func reviewAttachmentJob(_ job: FeedbackAttachmentJob) {
        ErrorFeedback.showDraft(job.draft())
    }

    func deleteAttachmentJob(_ job: FeedbackAttachmentJob) {
        let client = attachmentClientProvider()
        let expectedKey = job.key
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Pass the exact displayed job key so a stale My Feedback row never deletes a replacement job (H05).
                let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                    incident: job.incident.id,
                    expectedKey: expectedKey,
                    client: client
                )
                self.reloadAttachmentJobs()
                switch outcome {
                case .localDiscarded:
                    self.status = ErrorFeedback.text("Local attachment draft discarded.")
                case .notFound:
                    // Distinguish a genuine already-gone draft from a replacement job with a different key (H6-24).
                    if let current = try? FeedbackAttachmentJob.loadMetadataIfPresent(job.incident.id),
                       current.key != expectedKey {
                        self.status = ErrorFeedback.text("Attachment changed since review. Review the updated attachment before deleting.")
                    } else {
                        self.status = ErrorFeedback.text("Local attachment draft discarded.")
                    }
                case .serverRevoked:
                    self.status = ErrorFeedback.text("Uploaded attachment deleted.")
                case .absentOnServerDiscarded:
                    self.status = ErrorFeedback.text("No server upload was found; local draft removed.")
                case .pendingConfirmation:
                    self.status = ErrorFeedback.text("Deletion pending confirmation. Keep this entry and retry Delete shortly.")
                }
            } catch {
                self.status = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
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
        guard effectiveEnabled, !syncing, !state.reports.isEmpty else { return }
        syncing = true
        let generation = syncGeneration
        activeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.syncGeneration == generation {
                    self.syncing = false
                    self.activeRefreshTask = nil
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
            var anySuccess = false

            // Phase 1: auto-discover unlinked drafts (isolated from already-linked Issue comment checks).
            let unlinkedDates = self.state.reports.filter { $0.issue == nil }.map(\.date)
            if let oldest = unlinkedDates.min() {
                do {
                    let since = ISO8601DateFormatter().string(from: oldest.addingTimeInterval(-300))
                    let raw = try await self.github.pages("issues?state=all&sort=updated&direction=desc&since=\(since)", shouldContinue: canContinue)
                    guard await canContinue() else { return }
                    let issues = raw.filter { $0["pull_request"] == nil }.compactMap(Self.issue)
                    for report in self.state.reports where report.issue == nil {
                        try? self.state.associate(incident: report.incident, candidates: issues)
                    }
                    anySuccess = true
                } catch FeedbackGitHubError.cancelled, is CancellationError {
                    return
                } catch FeedbackGitHubError.rateLimited {
                    rateLimited = true
                    anyError = true
                } catch {
                    // Preserve already-linked Issue checks even when unlinked auto-discovery hits an error/page bound.
                    anyError = true
                }
            }

            // Phase 2: fetch comments per linked Issue independently; only global rate-limit or disable stops remaining Issues.
            if !rateLimited {
                let linkedSnapshot = self.state.reports.compactMap { report -> (UUID, FeedbackIssue, Date)? in
                    guard let issue = report.issue else { return nil }
                    let cursor = report.effectiveLastReplyDate ?? issue.createdAt
                    return (report.incident, issue, cursor)
                }
                for (incidentID, issue, cursorDate) in linkedSnapshot {
                    guard await canContinue() else { return }
                    FeedbackAttachmentJob.associate(incident: incidentID, issue: issue.number)
                    do {
                        let since = ISO8601DateFormatter().string(from: cursorDate.addingTimeInterval(-1))
                        let raw = try await self.github.pages("issues/\(issue.number)/comments?since=\(since)", shouldContinue: canContinue)
                        guard await canContinue() else { return }
                        self.state.merge(number: issue.number, replies: raw.compactMap(Self.reply))
                        anySuccess = true
                    } catch FeedbackGitHubError.cancelled, is CancellationError {
                        return
                    } catch FeedbackGitHubError.rateLimited {
                        rateLimited = true
                        anyError = true
                        break
                    } catch {
                        anyError = true
                    }
                }
            }

            guard await canContinue() else { return }
            let saved = self.persist()
            self.notifyNewReplies()
            if anyError {
                await self.github.markRefreshBackoff()
                if saved || !anySuccess {
                    self.status = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
                }
            } else {
                await self.github.markRefreshSucceeded()
                if saved {
                    self.status = ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.")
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
        guard let id = raw["id"] as? Int64, id > 0, let author = (raw["user"] as? [String: Any])?["login"] as? String,
              let created = date(raw["created_at"]) else { return nil }
        return FeedbackReply(id: id, author: author, body: String((raw["body"] as? String ?? "").prefix(4000)), createdAt: created)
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
                        _ = controller.retryLoadHistoryAndMerge()
                    }
                } else if controller.hasUnsavedSessionChanges {
                    Button(ErrorFeedback.text("Retry Save")) {
                        _ = controller.retrySave()
                    }
                }
                Button(ErrorFeedback.text("Enable System Notifications…")) { controller.askNotifications() }
                if controller.notificationsDenied {
                    Button(ErrorFeedback.text("Open Notification Settings…")) { controller.openNotificationSettings() }
                }
            }
            Text(controller.status).font(.caption)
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
                            if let conflicting = report.conflictingIssue {
                                VStack(alignment: .leading, spacing: 4) {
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
                                }
                            }
                        } else {
                            Text(ErrorFeedback.text("Waiting to find the submitted Issue"))
                            Text(report.incident.uuidString).font(.caption)
                            HStack {
                                TextField(ErrorFeedback.text("Paste Issue link"), text: Binding(get: { links[report.incident] ?? "" }, set: { links[report.incident] = $0 }))
                                Button(ErrorFeedback.text("Link Issue")) { controller.link(links[report.incident] ?? "", incident: report.incident) }
                                Button(ErrorFeedback.text("Stop Tracking")) { controller.untrack(report.incident) }
                            }
                        }
                    }
                }
                if !controller.attachmentJobs.isEmpty {
                    Section(header: Text(ErrorFeedback.text("Feedback Attachments"))) {
                        ForEach(controller.attachmentJobs) { job in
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
