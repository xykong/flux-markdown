import AppKit
import SwiftUI
import UserNotifications

/// Main-actor owner for optional public GitHub Issue reply reminders.
@MainActor
final class FeedbackFollowUpController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = FeedbackFollowUpController()

    @Published private(set) var state = FeedbackFollowUpState()
    @Published private(set) var status = ""
    @Published private(set) var notificationsDenied = false

    private let now: () -> Date
    private let file: URL
    private let defaults: UserDefaults
    private let attachmentJobsProvider: () -> [FeedbackAttachmentJob]
    private var timer: Timer?
    private var syncing = false
    private var refreshTask: Task<Void, Never>?
    private var manualLinkTokenByIncident: [UUID: UUID] = [:]
    private var historyUnavailable = false
    private var nextCheck = Date.distantPast
    private var rateLimitUntil = Date.distantPast
    private var window: NSWindow?
    private var cache: [String: (String?, Data)] = [:]
    private let openURL: (URL) -> Bool
    private let session: URLSession
    private let systemNotificationsAvailable: Bool
    private let ioQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUpIO", qos: .utility)

    var notificationAdder: ((UNNotificationRequest, @escaping @Sendable (Error?) -> Void) -> Void)?
    var notificationAuthorizer: ((@escaping @Sendable (Bool, Error?) -> Void) -> Void)?

    private let enabledLock = NSLock()
    private nonisolated(unsafe) var _cachedFollowRepliesEnabled: Bool = true
    nonisolated var cachedFollowRepliesEnabledSnapshot: Bool {
        enabledLock.lock()
        defer { enabledLock.unlock() }
        return _cachedFollowRepliesEnabled
    }
    private func updateCachedFollowRepliesEnabled(_ value: Bool) {
        enabledLock.lock()
        _cachedFollowRepliesEnabled = value
        enabledLock.unlock()
    }

    internal var isRefreshingForTesting: Bool { syncing }
    var unreadCount: Int { state.unread.count }

    private var enabled: Bool { cachedFollowRepliesEnabledSnapshot }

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

    init(
        file: URL = SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("feedback-follow-up.json"),
        session: URLSession = URLSession(configuration: .ephemeral),
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        attachmentJobsProvider: @escaping () -> [FeedbackAttachmentJob] = { FeedbackAttachmentJob.all() }
    ) {
        self.file = file
        self.session = session
        self.openURL = openURL
        self.now = now
        self.defaults = defaults
        self.attachmentJobsProvider = attachmentJobsProvider
        self.systemNotificationsAvailable = Bundle.main.bundleIdentifier == "com.xykong.Markdown" && !FeedbackPanelStyle.isRunningUnderXCTest
        super.init()
        defaults.register(defaults: ["feedback.followReplies": true])
        updateCachedFollowRepliesEnabled(defaults.bool(forKey: "feedback.followReplies"))
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                state = try FeedbackFollowUpState.load(from: file)
            } catch {
                historyUnavailable = true
                status = ErrorFeedback.text("Feedback history could not be loaded. Your reports have not been overwritten.")
            }
        }
    }

    func installNotificationDelegateIfNeeded() {
        if systemNotificationsAvailable {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func isAttachmentKeyStillValid(incidentID: UUID, key: String) -> Bool {
        guard let job = try? FeedbackAttachmentJob.load(incidentID) else { return false }
        return job.key == key
    }

    func start() {
        installNotificationDelegateIfNeeded()
        updateDockBadge()
        FeedbackAttachmentJob.pruneExpired(now: now())
        timer = Timer.scheduledTimer(withTimeInterval: 300 + Double.random(in: 0...30), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    func register(_ incident: ErrorIncident) {
        guard enabled else { return }
        state.register(incident: incident.id, date: incident.date)
        persistAsync()
        refresh(force: true)
    }

    func untrack(_ incident: UUID) {
        state.remove(incident: incident)
        persistAsync()
    }

    func enable(_ value: Bool) {
        updateCachedFollowRepliesEnabled(value)
        defaults.set(value, forKey: "feedback.followReplies")
        if value {
            refresh(force: true)
        } else {
            refreshTask?.cancel()
        }
    }

    func askNotifications() {
        if let authorizer = notificationAuthorizer {
            authorizer { [weak self] granted, _ in
                Task { @MainActor [weak self] in
                    self?.notificationsDenied = !granted
                }
            }
            return
        }
        guard systemNotificationsAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                self?.notificationsDenied = !granted
            }
        }
    }

    private func updateDockBadge() {
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            NSApp?.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
        }
    }

    @discardableResult
    private func persistAsync() -> Bool {
        if historyUnavailable { return false }
        let snapshot = state
        let destination = file
        updateDockBadge()
        ioQueue.async { [weak self] in
            do {
                try snapshot.save(to: destination)
            } catch {
                Task { @MainActor [weak self] in
                    self?.status = ErrorFeedback.text("Could not save feedback reminders. Keep this window open and try again.")
                }
            }
        }
        return true
    }

    func waitForPersistenceForTesting() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { continuation.resume() }
        }
    }

    func open(_ item: FeedbackUnreadReply) {
        if state.activate(item, open: openURL) {
            persistAsync()
            if systemNotificationsAvailable {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["issue-\(item.issue.number)"])
                notifyNewReplies()
            }
        } else {
            status = ErrorFeedback.text("Could not open the reply. Try again or copy its link.")
        }
    }

    func link(_ input: String, incident: UUID) {
        let token = UUID()
        manualLinkTokenByIncident[incident] = token
        guard let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let number = FeedbackIssue.number(from: url) else {
            status = ErrorFeedback.text("Paste a FluxMarkdown GitHub Issue link.")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let data = try await self.fetch("issues/\(number)")
                guard self.manualLinkTokenByIncident[incident] == token else { return }
                guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      raw["pull_request"] == nil,
                      let issue = Self.issue(raw),
                      issue.number == number else {
                    throw FeedbackStateError.association
                }
                try self.state.associate(incident: incident, candidates: [issue], manual: true)
                self.persistAsync()
                self.refresh(force: true)
            } catch {
                guard self.manualLinkTokenByIncident[incident] == token else { return }
                self.status = ErrorFeedback.text("Could not verify this Issue. Check the link and try again.")
            }
        }
    }

    func refresh(force: Bool = false) {
        guard enabled, !syncing, now() >= rateLimitUntil, force || now() >= nextCheck else { return }
        guard !state.reports.isEmpty else { return }
        syncing = true
        nextCheck = now().addingTimeInterval(60)
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.syncing = false
                self.refreshTask = nil
            }
            var hadError = false
            // 1. Isolate discovery errors so already-linked issues still fetch replies.
            if let oldest = self.state.reports.filter({ $0.issue == nil }).map(\.date).min() {
                do {
                    let since = ISO8601DateFormatter().string(from: oldest.addingTimeInterval(-300))
                    let raw = try await self.pages("issues?state=all&sort=updated&direction=desc&since=\(since)")
                    guard self.enabled, !Task.isCancelled else { return }
                    let issues = raw.filter { $0["pull_request"] == nil }.compactMap(Self.issue)
                    var linkedAny = false
                    for report in self.state.reports where report.issue == nil {
                        if (try? self.state.associate(incident: report.incident, candidates: issues)) != nil {
                            linkedAny = true
                        }
                    }
                    if linkedAny {
                        self.persistAsync()
                    }
                } catch {
                    hadError = true
                }
            }
            // 2. Isolate per-issue comment fetches so one failing issue never blocks healthy ones.
            let knownJobs = Set(self.attachmentJobsProvider().map(\.incident.id))
            for report in self.state.reports {
                guard self.enabled, !Task.isCancelled else { return }
                guard let issue = report.issue else { continue }
                if knownJobs.contains(report.incident) {
                    FeedbackAttachmentJob.associate(incident: report.incident, issue: issue.number)
                }
                do {
                    let sinceDate = report.replies.last?.createdAt ?? issue.createdAt
                    let since = ISO8601DateFormatter().string(from: sinceDate.addingTimeInterval(-1))
                    let raw = try await self.pages("issues/\(issue.number)/comments?since=\(since)")
                    guard self.enabled, !Task.isCancelled else { return }
                    self.state.merge(number: issue.number, replies: raw.compactMap(Self.reply))
                } catch {
                    hadError = true
                }
            }
            guard self.enabled, !Task.isCancelled else { return }
            let saved = self.persistAsync()
            self.notifyNewReplies()
            if hadError {
                self.status = ErrorFeedback.text("Could not check replies. Existing reminders are preserved; checking will resume later.")
                self.nextCheck = max(self.nextCheck, self.now().addingTimeInterval(300))
            } else if saved {
                self.status = ErrorFeedback.text("Replies checked. Unread reminders stay until you click them.")
                self.nextCheck = self.now().addingTimeInterval(300)
            }
        }
    }

    private func pages(_ path: String) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...20 {
            guard enabled, !Task.isCancelled else { throw CancellationError() }
            let separator = path.contains("?") ? "&" : "?"
            let data = try await fetch(path + separator + "per_page=100&page=\(page)")
            guard enabled, !Task.isCancelled else { throw CancellationError() }
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FeedbackStateError.invalidData
            }
            all.append(contentsOf: rows)
            if rows.count < 100 { return all }
        }
        throw FeedbackStateError.invalidData
    }

    private func fetch(_ path: String) async throws -> Data {
        guard let url = URL(string: "https://api.github.com/repos/xykong/flux-markdown/" + path) else {
            throw FeedbackStateError.invalidData
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FluxMarkdown-Feedback", forHTTPHeaderField: "User-Agent")
        if let etag = cache[path]?.0 {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, let response { continuation.resume(returning: (data, response)) }
                else { continuation.resume(throwing: FeedbackStateError.invalidData) }
            }.resume()
        }
        guard let http = response as? HTTPURLResponse else { throw FeedbackStateError.invalidData }
        if http.statusCode == 304, let previous = cache[path] { return previous.1 }
        if http.statusCode == 403 || http.statusCode == 429 {
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init).map { now().addingTimeInterval($0) }
            rateLimitUntil = max(rateLimitUntil, retry ?? reset ?? now().addingTimeInterval(900))
            nextCheck = max(nextCheck, rateLimitUntil)
        }
        guard http.statusCode == 200, data.count <= 4 * 1024 * 1024 else { throw FeedbackStateError.invalidData }
        if cache.count >= 100 { cache.removeAll() }
        cache[path] = (http.value(forHTTPHeaderField: "ETag"), data)
        return data
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    private static func issue(_ raw: [String: Any]) -> FeedbackIssue? {
        guard let number = raw["number"] as? Int, number > 0,
              let title = raw["title"] as? String,
              let created = date(raw["created_at"]) else { return nil }
        let author = (raw["user"] as? [String: Any])?["login"] as? String ?? ""
        return FeedbackIssue(number: number, title: String(title.prefix(500)), body: raw["body"] as? String ?? "", author: author, createdAt: created)
    }

    private static func reply(_ raw: [String: Any]) -> FeedbackReply? {
        guard let id = raw["id"] as? Int64, id > 0,
              let author = (raw["user"] as? [String: Any])?["login"] as? String,
              let created = date(raw["created_at"]) else { return nil }
        return FeedbackReply(id: id, author: author, body: String((raw["body"] as? String ?? "").prefix(4000)), createdAt: created)
    }

    func notifyNewReplies() {
        let adder: ((UNNotificationRequest, @escaping @Sendable (Error?) -> Void) -> Void)?
        if let injected = notificationAdder {
            adder = injected
        } else if systemNotificationsAvailable {
            adder = { req, done in UNUserNotificationCenter.current().add(req, withCompletionHandler: done) }
        } else {
            adder = nil
        }
        guard let adder, enabled else { return }
        let grouped = Dictionary(grouping: state.unread, by: { $0.issue.number })
        let sentSet = Set(notifiedLog)
        for items in grouped.values {
            guard let item = items.first, let latest = items.last, !sentSet.contains(latest.id) else { continue }
            let content = UNMutableNotificationContent()
            content.title = "FluxMarkdown · #\(item.issue.number)"
            content.body = ErrorFeedback.text("Your Issue has a new reply. Click to open it.")
            content.userInfo = ["reply": item.id]
            content.threadIdentifier = "issue-\(item.issue.number)"
            let request = UNNotificationRequest(identifier: "issue-\(item.issue.number)", content: content, trigger: nil)
            let latestID = latest.id
            adder(request) { [weak self] error in
                guard error == nil else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.notifiedLog = Self.appendNotifiedID(latestID, to: self.notifiedLog, limit: 1000)
                }
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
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
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 650, height: 540),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = ErrorFeedback.text("My Feedback")
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FeedbackFollowUpView(controller: self))
            window.center()
            self.window = window
        }
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
        refresh(force: true)
    }
}

private struct FeedbackFollowUpView: View {
    @ObservedObject var controller: FeedbackFollowUpController
    @State private var following = FeedbackFollowUpController.shared.cachedFollowRepliesEnabledSnapshot
    @State private var links: [UUID: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ErrorFeedback.text("My Feedback")).font(.title2)
            Toggle(ErrorFeedback.text("Check my submitted Issues for replies"), isOn: $following)
                .onChange(of: following) { controller.enable($0) }
            Text(ErrorFeedback.text("Checks public GitHub Issues while FluxMarkdown is running. Replies missed while offline are checked next time. Unread markers clear only when you click a reply."))
                .font(.caption)
            HStack {
                Button(ErrorFeedback.text("Check Now")) { controller.refresh(force: true) }
                Button(ErrorFeedback.text("Enable System Notifications…")) { controller.askNotifications() }
            }
            Text(controller.status).font(.caption)
            List {
                ForEach(controller.state.unread) { item in
                    VStack(alignment: .leading) {
                        Button("● #\(item.issue.number) · @\(item.reply.author)") { controller.open(item) }
                        Text(item.reply.body).lineLimit(3)
                        Button(ErrorFeedback.text("Copy Link")) {
                            _ = SafePasteboard.write(item.url.absoluteString)
                        }
                    }
                }
                ForEach(controller.state.reports) { report in
                    VStack(alignment: .leading) {
                        if let issue = report.issue {
                            Link("#\(issue.number) · \(issue.title)", destination: issue.url)
                        } else {
                            HStack {
                                Text(ErrorFeedback.text("Waiting to find the submitted Issue"))
                                Spacer()
                                Button(ErrorFeedback.text("Stop Tracking")) { controller.untrack(report.incident) }
                            }
                            Text(report.incident.uuidString).font(.caption)
                            HStack {
                                TextField(ErrorFeedback.text("Paste Issue link"), text: Binding(
                                    get: { links[report.incident] ?? "" },
                                    set: { links[report.incident] = $0 }
                                ))
                                Button(ErrorFeedback.text("Link Issue")) {
                                    controller.link(links[report.incident] ?? "", incident: report.incident)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 580, minHeight: 440)
        .interfaceLayoutDirection(for: ErrorFeedback.preferenceProvider().cachedUILanguage)
    }
}
