import AppKit
import Combine
import SwiftUI
import UserNotifications

enum FeedbackGitHubError: Error {
    case rateLimited(until: Date)
    case http(Int)
    case responseTooLarge
    case pageBoundaryDrifted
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

/// Streaming `URLSessionDataDelegate` enforcing a hard 4 MiB response cap BEFORE buffering the full
/// response body in memory so oversized GitHub pages are aborted immediately on arrival (H10-38).
private final class BoundedGitHubStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Entry {
        var response: URLResponse?
        var data = Data()
        var overflow = false
        let completion: (Result<(Data, URLResponse), Error>) -> Void
    }

    let maxBytes: Int
    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]

    init(maxBytes: Int = 4 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    func register(task: URLSessionDataTask, completion: @escaping (Result<(Data, URLResponse), Error>) -> Void) {
        lock.lock()
        entries[task.taskIdentifier] = Entry(response: nil, data: Data(), overflow: false, completion: completion)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(maxBytes) {
            lock.lock()
            entries[dataTask.taskIdentifier]?.response = response
            entries[dataTask.taskIdentifier]?.overflow = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.lock()
        entries[dataTask.taskIdentifier]?.response = response
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var shouldCancel = false
        lock.lock()
        if var entry = entries[dataTask.taskIdentifier] {
            if entry.data.count + data.count > maxBytes {
                entry.overflow = true
                entry.data.removeAll(keepingCapacity: false)
                shouldCancel = true
            } else {
                entry.data.append(data)
            }
            entries[dataTask.taskIdentifier] = entry
        }
        lock.unlock()
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = entries.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry else { return }
        if entry.overflow {
            entry.completion(.failure(FeedbackGitHubError.responseTooLarge))
            return
        }
        if let error {
            entry.completion(.failure(error))
            return
        }
        if let response = entry.response {
            entry.completion(.success((entry.data, response)))
        } else {
            entry.completion(.failure(FeedbackGitHubError.invalidData))
        }
    }
}

/// Actor-isolated HTTP cache (bounded by BOTH entry count and total bytes) and shared rate limiter
/// for both automatic refresh and manual Issue linking (H10-38).
actor FeedbackGitHubClient {
    static let maxResponseBytes = 4 * 1024 * 1024
    static let maxCacheEntries = 100
    static let maxCacheTotalBytes = 16 * 1024 * 1024

    private let streamDelegate: BoundedGitHubStreamDelegate
    private let session: URLSession
    private let now: () -> Date
    private var cache: [String: (etag: String?, data: Data, hasNextLink: Bool?)] = [:]
    private var cacheOrder: [String] = []
    private var cacheTotalBytes = 0
    private var rateLimitUntil = Date.distantPast
    private var nextCheck = Date.distantPast

    init(session: URLSession, now: @escaping () -> Date) {
        let delegate = BoundedGitHubStreamDelegate(maxBytes: Self.maxResponseBytes)
        self.streamDelegate = delegate
        let config = (session.configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.now = now
    }

    deinit {
        session.invalidateAndCancel()
    }

    func canStartRefresh(force: Bool) -> Bool {
        let current = now()
        guard current >= rateLimitUntil else { return false }
        return force || current >= nextCheck
    }

    func activeRateLimitUntil() -> Date? {
        let current = now()
        return current < rateLimitUntil ? rateLimitUntil : nil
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
        // H29-22: Capture the validated cache entry alongside its ETag BEFORE suspending on
        // network I/O so FIFO eviction by concurrent requests cannot lose the body for a 304 reply!
        let cachedEntryBeforeRequest = cache[path]
        if let etag = cachedEntryBeforeRequest?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let box = CancelableGitHubTaskBox()
        let delegate = streamDelegate
        let streamingSession = session
        let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = streamingSession.dataTask(with: request)
                delegate.register(task: task) { result in
                    switch result {
                    case .success(let pair):
                        continuation.resume(returning: pair)
                    case .failure(let error):
                        continuation.resume(throwing: error)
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
        if http.statusCode == 304, let previous = cache[path] ?? cachedEntryBeforeRequest {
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
        guard http.statusCode == 200 else {
            throw FeedbackGitHubError.http(http.statusCode)
        }
        // Bind final response URL strictly to the requested GitHub repository & endpoint path so
        // cross-repo or cross-issue redirects (e.g. transferred Issue #41 -> #73) cannot silently
        // target a different Issue without confirmation (H20-08).
        if let finalURL = http.url {
            let expectedPath = "/repos/xykong/flux-markdown/" + (path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path)
            guard finalURL.scheme?.lowercased() == "https",
                  finalURL.host?.lowercased() == "api.github.com",
                  finalURL.user == nil,
                  finalURL.password == nil,
                  finalURL.port == nil,
                  finalURL.path.lowercased() == expectedPath.lowercased() else {
                throw FeedbackGitHubError.invalidData
            }
        }
        guard data.count <= Self.maxResponseBytes else {
            throw FeedbackGitHubError.responseTooLarge
        }
        let hasNextLink = Self.parseHasNextLink(http.value(forHTTPHeaderField: "Link"))
        // Enforce BOTH entry count and 16 MiB total cache byte budget via FIFO eviction (H10-38).
        if let existing = cache.removeValue(forKey: path) {
            cacheTotalBytes = max(0, cacheTotalBytes - existing.data.count)
            cacheOrder.removeAll { $0 == path }
        }
        if data.count <= Self.maxCacheTotalBytes {
            while !cacheOrder.isEmpty && (cache.count >= Self.maxCacheEntries || cacheTotalBytes + data.count > Self.maxCacheTotalBytes) {
                let oldest = cacheOrder.removeFirst()
                if let removed = cache.removeValue(forKey: oldest) {
                    cacheTotalBytes = max(0, cacheTotalBytes - removed.data.count)
                }
            }
            cache[path] = (etag: http.value(forHTTPHeaderField: "ETag"), data: data, hasNextLink: hasNextLink)
            cacheOrder.append(path)
            cacheTotalBytes += data.count
        }
        return (data, hasNextLink)
    }

    /// Projects raw GitHub Issue/Comment dictionaries down to the minimal fields needed for matching
    /// and display so large unused payload metadata is discarded before retaining the next page (H10-38).
    private static func projectMinimalRow(_ raw: [String: Any]) -> [String: Any] {
        var compact: [String: Any] = [:]
        if let id = raw["id"] { compact["id"] = id }
        if let number = raw["number"] { compact["number"] = number }
        if let title = raw["title"] { compact["title"] = title }
        if let body = raw["body"] { compact["body"] = body }
        if let createdAt = raw["created_at"] { compact["created_at"] = createdAt }
        if let updatedAt = raw["updated_at"] { compact["updated_at"] = updatedAt }
        if let pr = raw["pull_request"] { compact["pull_request"] = pr }
        if let user = raw["user"] as? [String: Any], let login = user["login"] {
            compact["user"] = ["login": login]
        }
        return compact
    }

    /// Thrown by `pages(...)` when rate-limiting interrupts a multi-page batch AFTER at least one
    /// verified page has already been collected, enabling callers to checkpoint verified progress
    /// and rotate fairly to another pending report (H22-56).
    struct RateLimitedWithVerifiedPrefix: Error {
        let items: [[String: Any]]
        let nextPage: Int
        let lastPageLastRow: [String: Any]?
    }

    /// Bounded pagination returning projected rows plus accurate `hasMore` flag, `nextPage`,
    /// and the last page's final row. Supports custom `perPage` (1...100) for oversized-page step-down
    /// (H12-20), validates every crossed intra-batch page boundary via `boundaryKey` and optional
    /// full-page `pageFingerprint` (H12-02, H12-03, R62 H-F01), and optionally emits verified
    /// collected prefix pages when interrupted by rate limiting (H22-56).
    func pages(
        _ path: String,
        startPage: Int = 1,
        maxPages: Int = 20,
        perPage: Int = 100,
        boundaryKey: (@Sendable ([String: Any]) -> String?)? = nil,
        pageFingerprint: (@Sendable ([[String: Any]]) -> String)? = nil,
        emitPartialOnRateLimit: Bool = false,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?) {
        let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
        guard startPage >= 1, startPage <= maxAllowedPage else {
            throw FeedbackGitHubError.invalidData
        }
        let effectivePerPage = max(1, min(100, perPage))
        let firstPage = startPage
        let pageCount = max(1, min(maxPages, maxAllowedPage - firstPage + 1))
        let lastPage = firstPage + pageCount - 1
        var all: [[String: Any]] = []
        var verifiedPageCount = 0
        var lastHasNextLink: Bool? = nil
        var lastRowCount = 0
        var prevPageLastKey: String? = nil
        var prevPageFingerprint: String? = nil
        var lastPageLastRow: [String: Any]? = nil
        let separator = path.contains("?") ? "&" : "?"
        for page in firstPage...lastPage {
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            let data: Data
            let hasNextLink: Bool?
            do {
                (data, hasNextLink) = try await fetchWithMeta(path + separator + "per_page=\(effectivePerPage)&page=\(page)")
            } catch FeedbackGitHubError.rateLimited(let until) {
                if emitPartialOnRateLimit && verifiedPageCount > 0 {
                    let nextVerified = min(maxAllowedPage + 1, firstPage + verifiedPageCount)
                    throw RateLimitedWithVerifiedPrefix(items: all, nextPage: nextVerified, lastPageLastRow: lastPageLastRow)
                }
                throw FeedbackGitHubError.rateLimited(until: until)
            }
            try Task.checkCancellation()
            guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FeedbackGitHubError.invalidData
            }
            let projected = rows.map(Self.projectMinimalRow)
            // Validate every crossed intra-batch page boundary (page - 1 -> page) by re-probing
            // page - 1 (ETag-cached on GitHub) right after fetching `page`. When `pageFingerprint`
            // is supplied, verify the ENTIRE previous page (ordered issue numbers, update times,
            // PR status, validity, and incident markers) so intra-page edits or reorders that leave
            // row 100 unchanged still restart cleanly and invalidate stale cached matches (H12-02, H12-03, R62 H-F01).
            if page > firstPage, (pageFingerprint != nil && prevPageFingerprint != nil) || (boundaryKey != nil && prevPageLastKey != nil) {
                let recheckData: Data
                do {
                    (recheckData, _) = try await fetchWithMeta(path + separator + "per_page=\(effectivePerPage)&page=\(page - 1)")
                } catch FeedbackGitHubError.rateLimited(let until) {
                    if emitPartialOnRateLimit && verifiedPageCount > 0 {
                        let nextVerified = min(maxAllowedPage + 1, firstPage + verifiedPageCount)
                        throw RateLimitedWithVerifiedPrefix(items: all, nextPage: nextVerified, lastPageLastRow: lastPageLastRow)
                    }
                    throw FeedbackGitHubError.rateLimited(until: until)
                }
                try Task.checkCancellation()
                guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
                guard let recheckRows = try JSONSerialization.jsonObject(with: recheckData) as? [[String: Any]] else {
                    throw FeedbackGitHubError.invalidData
                }
                let recheckProjected = recheckRows.map(Self.projectMinimalRow)
                if let pageFingerprint, let expectedPrevFingerprint = prevPageFingerprint {
                    guard pageFingerprint(recheckProjected) == expectedPrevFingerprint else {
                        throw FeedbackGitHubError.pageBoundaryDrifted
                    }
                }
                if let boundaryKey, let expectedPrevKey = prevPageLastKey {
                    let actualPrevKey = recheckProjected.last.flatMap(boundaryKey)
                    guard actualPrevKey == expectedPrevKey else {
                        throw FeedbackGitHubError.pageBoundaryDrifted
                    }
                }
            }
            all.append(contentsOf: projected)
            verifiedPageCount += 1
            lastHasNextLink = hasNextLink
            lastRowCount = projected.count
            prevPageFingerprint = pageFingerprint?(projected)
            if let last = projected.last {
                lastPageLastRow = last
                prevPageLastKey = boundaryKey?(last)
            } else {
                prevPageLastKey = nil
            }
            let nextCandidate = min(maxAllowedPage + 1, page + 1)
            if let hasNextLink {
                if !hasNextLink { return (all, false, nextCandidate, lastPageLastRow) }
            } else if projected.count < effectivePerPage {
                return (all, false, nextCandidate, lastPageLastRow)
            }
        }
        let nextAfterBatch = min(maxAllowedPage + 1, lastPage + 1)
        if let lastHasNextLink {
            return (all, lastHasNextLink, nextAfterBatch, lastPageLastRow)
        }
        if lastRowCount < effectivePerPage {
            return (all, false, nextAfterBatch, lastPageLastRow)
        }
        guard lastPage < maxAllowedPage else {
            return (all, true, nextAfterBatch, lastPageLastRow)
        }
        // No Link header present on exact multiple of (maxPages * effectivePerPage): perform one bounded lookahead page.
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        let probeData: Data
        do {
            (probeData, _) = try await fetchWithMeta(path + separator + "per_page=\(effectivePerPage)&page=\(lastPage + 1)")
        } catch FeedbackGitHubError.rateLimited(let until) {
            if emitPartialOnRateLimit && verifiedPageCount > 0 {
                let nextVerified = min(maxAllowedPage + 1, firstPage + verifiedPageCount)
                throw RateLimitedWithVerifiedPrefix(items: all, nextPage: nextVerified, lastPageLastRow: lastPageLastRow)
            }
            throw FeedbackGitHubError.rateLimited(until: until)
        }
        try Task.checkCancellation()
        guard await shouldContinue() else { throw FeedbackGitHubError.cancelled }
        guard let probeRows = try JSONSerialization.jsonObject(with: probeData) as? [[String: Any]] else {
            throw FeedbackGitHubError.invalidData
        }
        return (all, !probeRows.isEmpty, nextAfterBatch, lastPageLastRow)
    }

    /// Exposed for unit testing cache byte budget enforcement (H10-38).
    var cachedByteCountForTesting: Int { cacheTotalBytes }
}

enum FollowUpOperationKey: Hashable {
    case historyLoad
    case historySave
    case replySync
    case notificationAuthorization
    case notificationSettings
    case notificationDelivery
    case attachmentScan
    case attachmentUnreadable(UUID)
    case attachmentDamaged(UUID)
    case attachmentDiscard(UUID)
    case commentSyncLimit(UUID)
    case issueOpen(UUID)
    case githubIssuesListOpen
    case replyOpen(String)
    case manualLink(UUID)
    case conflictResolve(UUID)
    case attachmentDelete(UUID, String)
    case attachmentReview(UUID, String)
    case copyLink(String)
    case copyReplyLink
}

enum AttachmentReviewOutcome: Equatable {
    case opened
    case superseded
    case changedOrRemoved
    case readFailed
}

struct FollowUpFailure: Identifiable {
    enum PrimaryAction: Equatable {
        case defaultForKey
        case openLinkedIssue(incident: UUID, url: URL)
        case openGitHubIssuesPage
        case refreshAttachments
        case retryDeleteAttachment
    }

    let key: FollowUpOperationKey
    let incident: ErrorIncident
    let messageKey: String
    let messageArgs: [String]
    let recoveryTitle: String
    let primaryAction: PrimaryAction
    /// Optional Issue number this failure was captured for (e.g. `.commentSyncLimit`), preventing
    /// a former Issue's error from displaying on a replacement Issue (H22-50).
    let issueNumber: Int?
    var id: UUID { incident.id }

    /// Resolves localized message dynamically at display time so live UI language changes
    /// never leave mixed-language failure notices (H12-25).
    var message: String {
        let template = ErrorFeedback.text(messageKey)
        if messageArgs.isEmpty { return template }
        return String(format: template, arguments: messageArgs.map { $0 as CVarArg })
    }

    var localizedRecoveryTitle: String {
        ErrorFeedback.text(recoveryTitle)
    }

    init(
        key: FollowUpOperationKey,
        incident: ErrorIncident,
        messageKey: String,
        messageArgs: [String] = [],
        recoveryTitle: String,
        primaryAction: PrimaryAction = .defaultForKey,
        issueNumber: Int? = nil
    ) {
        self.key = key
        self.incident = incident
        self.messageKey = messageKey
        self.messageArgs = messageArgs
        self.recoveryTitle = recoveryTitle
        self.primaryAction = primaryAction
        self.issueNumber = issueNumber
    }
}

/// Main-actor owner. No credentials, GitHub mail dependency, or background daemon.
@MainActor
final class FeedbackFollowUpController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = FeedbackFollowUpController(deferInitialLoad: true)
    @Published private(set) var state = FeedbackFollowUpState()
    @Published private(set) var status = "" {
        didSet {
            if !isUpdatingManagedStatus {
                statusMessageKey = nil
                statusOperationKey = nil
            }
        }
    }
    @Published private(set) var followRepliesEnabled: Bool = true
    @Published private(set) var notificationsDenied = false
    @Published private(set) var attachmentJobs: [FeedbackAttachmentJob] = []
    @Published private(set) var unavailableAttachmentIncidentIDs: [UUID] = []
    @Published private(set) var corruptAttachmentIncidentIDs: [UUID] = []
    @Published private(set) var attachmentRootUnavailable = false
    /// H-12: Monotonic generation advanced whenever a non-error attachment scan completes on MainActor
    /// so an in-flight Review detects intervening external removals or same-key revisions.
    private var completedSuccessfulAttachmentScanGeneration: UInt64 = 0
    @Published private(set) var scopedFailures: [FollowUpOperationKey: FollowUpFailure] = [:]
    /// Next eligible refresh time when GitHub returned HTTP 403/429 rate limiting (H16-21).
    @Published private(set) var rateLimitedUntil: Date? = nil

    private let now: () -> Date
    private let file: URL
    private let defaults: UserDefaults
    private let deferDefaultsIO: Bool
    private let followRepliesPrefReadQueue = DispatchQueue(label: "com.xykong.Markdown.FollowRepliesPrefRead", qos: .utility)
    private let followRepliesPrefWriteQueue = DispatchQueue(label: "com.xykong.Markdown.FollowRepliesPrefWrite", qos: .utility)
    private nonisolated let followRepliesPrefLock = NSLock()
    private nonisolated(unsafe) var cachedFollowRepliesEnabledStorage: Bool = true
    private var hasExplicitLocalFollowRepliesWrite = false
    /// R59 H-F03 & H-F05: Track authoritative readiness independently for `feedback.followReplies`,
    /// `feedback.notifiedReplies`, and persisted notification owners so cold deferred startup never
    /// polls GitHub, persists registrations, or fires duplicate notifications while defaults are unread.
    private var isFollowRepliesPrefResolved: Bool = true
    private var isNotifiedLogResolved: Bool = true
    private var isNotificationOwnersResolved: Bool = true
    private var pendingRefreshAfterPrefResolution = false
    private var pendingForcedRefreshAfterPrefResolution = false
    private var pendingDirectDrainAfterPrefResolution = false
    private var pendingRegistrationsAfterPrefResolution: [ErrorIncident] = []
    private var pendingNotifyNewRepliesAfterLogResolution = false
    private var locallyAcceptedNotifiedIDsBeforeHydration: [String] = []
    /// R61 H-F07: Track physical serial-queue read ownership independently of caller timeout
    /// watchdogs so a slow `UserDefaults` / `cfprefsd` read never builds an unbounded retry backlog
    /// or bursts duplicate `restorePersistedNotificationOwners()` calls on recovery.
    private var physicalFollowRepliesReadInFlight = false
    private var physicalFollowRepliesReadIncludedCaches = false
    private var pendingFollowUpPhysicalRead = false
    private var pendingFollowUpPhysicalReadIncludesCaches = false
    private var activeFollowRepliesCallerWaiters: [(id: UUID, completion: () -> Void)] = []
    private nonisolated(unsafe) var pendingFollowRepliesPrefWriteSeq: UInt64 = 0
    private nonisolated(unsafe) var completedFollowRepliesPrefWriteSeq: UInt64 = 0
    private nonisolated(unsafe) var followRepliesPrefFlushWaiters: [(id: UUID, targetSeq: UInt64, completion: (Bool) -> Void)] = []
    private var cachedPersistedNotificationOwners: [String: String] = [:]
    private var cachedNotifiedLog: [String] = []
    private var hasLocalNotificationOwnerMutation = false
    private var hasLocalNotifiedLogMutation = false
    /// Test seams for verifying off-main follow-replies preference hydration/persistence (R58 H-01, R59 H-F03/05/06/16).
    internal var followRepliesReaderForTesting: (() -> Bool?)?
    internal var followRepliesWriterForTesting: ((Bool) -> Void)?
    internal var followRepliesHydrationTimeoutForTesting: TimeInterval?
    internal var notifiedLogReaderForTesting: (() -> [String]?)?
    internal var followRepliesPrefWriteHookForTesting: ((String) -> Void)?
    internal var isFollowRepliesPrefResolvedForTesting: Bool { isFollowRepliesPrefResolved }
    internal var isNotifiedLogResolvedForTesting: Bool { isNotifiedLogResolved }
    internal var followRepliesPrefFlushWaiterCountForTesting: Int {
        followRepliesPrefLock.lock()
        defer { followRepliesPrefLock.unlock() }
        return followRepliesPrefFlushWaiters.count
    }

    /// Thread-safe, purely in-memory snapshot of the reply-tracking preference so `ErrorFeedback`
    /// and incident UI construction never perform synchronous `UserDefaults` I/O on the main actor (R58 H-01).
    nonisolated var cachedFollowRepliesEnabledSnapshot: Bool {
        followRepliesPrefLock.lock()
        defer { followRepliesPrefLock.unlock() }
        return cachedFollowRepliesEnabledStorage
    }

    nonisolated var hasPendingFollowRepliesPrefWrite: Bool {
        followRepliesPrefLock.lock()
        defer { followRepliesPrefLock.unlock() }
        return pendingFollowRepliesPrefWriteSeq > completedFollowRepliesPrefWriteSeq
    }

    private func updateCachedFollowRepliesEnabled(_ value: Bool) {
        followRepliesPrefLock.lock()
        cachedFollowRepliesEnabledStorage = value
        followRepliesPrefLock.unlock()
    }

    /// R59 H-F06: Unified sequence-tracked off-main enqueue helper for EVERY mutation on
    /// `followRepliesPrefWriteQueue` (including `enable`, `notifiedLog`, and `persistedNotificationOwners`)
    /// so quit checks and termination flushes wait for accepted reply logs and owner maps too.
    private func enqueueFollowRepliesDefaultsMutation(label: String, _ work: @escaping @Sendable () -> Void) {
        followRepliesPrefLock.lock()
        pendingFollowRepliesPrefWriteSeq &+= 1
        let seq = pendingFollowRepliesPrefWriteSeq
        followRepliesPrefLock.unlock()
        let hook = followRepliesPrefWriteHookForTesting
        followRepliesPrefWriteQueue.async { [weak self] in
            hook?(label)
            work()
            guard let self else { return }
            var toNotify: [(Bool) -> Void] = []
            self.followRepliesPrefLock.lock()
            if seq > self.completedFollowRepliesPrefWriteSeq {
                self.completedFollowRepliesPrefWriteSeq = seq
            }
            var remaining: [(id: UUID, targetSeq: UInt64, completion: (Bool) -> Void)] = []
            for w in self.followRepliesPrefFlushWaiters {
                if self.completedFollowRepliesPrefWriteSeq >= w.targetSeq {
                    toNotify.append(w.completion)
                } else {
                    remaining.append(w)
                }
            }
            self.followRepliesPrefFlushWaiters = remaining
            self.followRepliesPrefLock.unlock()
            for cb in toNotify { cb(true) }
        }
    }

    private func waitForPendingFollowRepliesPrefWriteAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        followRepliesPrefLock.lock()
        let targetSeq = pendingFollowRepliesPrefWriteSeq
        if completedFollowRepliesPrefWriteSeq >= targetSeq {
            followRepliesPrefLock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let waiterID = UUID()
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        let finish: (Bool) -> Void = { [weak self] ok in
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer
            timer = nil
            settleLock.unlock()
            t?.cancel()
            if let self {
                self.followRepliesPrefLock.lock()
                self.followRepliesPrefFlushWaiters.removeAll { $0.id == waiterID }
                self.followRepliesPrefLock.unlock()
            }
            DispatchQueue.main.async { completion(ok) }
        }
        followRepliesPrefFlushWaiters.append((id: waiterID, targetSeq: targetSeq, completion: finish))
        followRepliesPrefLock.unlock()

        let work = DispatchWorkItem { finish(false) }
        settleLock.lock()
        if !settled {
            timer = work
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: work)
        } else {
            settleLock.unlock()
        }
    }

    /// Bounded off-main refresh of `feedback.followReplies` and notification-owner / notified-log
    /// caches. Tracks physical serial-queue read ownership independently of caller deadlines so a
    /// slow read never queues unbounded retries or bursts duplicate owner reconciliations, coalesces
    /// at most one follow-up refresh if needed, and preserves local opt-outs and dedup history
    /// (R58 H-01, R59 H-F03/H-F05, R61 H-F07).
    func refreshFollowRepliesPreferenceAsync(includeCaches: Bool = false, completion: (() -> Void)? = nil) {
        let shouldReadCaches = includeCaches || !isNotifiedLogResolved || !isNotificationOwnersResolved
        let timeout = max(0.02, followRepliesHydrationTimeoutForTesting ?? 0.5)

        func registerCallerCompletionIfNeeded() {
            guard let completion else { return }
            let waiterID = UUID()
            let settleLock = NSLock()
            var callerSettled = false
            var watchdog: DispatchWorkItem?
            func settleCaller() {
                settleLock.lock()
                guard !callerSettled else {
                    settleLock.unlock()
                    return
                }
                callerSettled = true
                let t = watchdog
                watchdog = nil
                settleLock.unlock()
                t?.cancel()
                completion()
            }
            activeFollowRepliesCallerWaiters.append((id: waiterID, completion: {
                settleCaller()
            }))
            let timer = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.activeFollowRepliesCallerWaiters.removeAll { $0.id == waiterID }
                    settleCaller()
                }
            }
            settleLock.lock()
            watchdog = timer
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        }

        if physicalFollowRepliesReadInFlight {
            // Coalesce at most ONE follow-up physical read only when this caller actually requires
            // fresh data not covered by the in-flight read (e.g. caches when the in-flight read
            // omitted caches, or an explicit post-resolution refresh).
            let inFlightAlreadyCoversStartupResolution =
                (!isFollowRepliesPrefResolved || !isNotifiedLogResolved || !isNotificationOwnersResolved)
                && (!shouldReadCaches || physicalFollowRepliesReadIncludedCaches)
            if !inFlightAlreadyCoversStartupResolution {
                pendingFollowUpPhysicalRead = true
                if shouldReadCaches {
                    pendingFollowUpPhysicalReadIncludesCaches = true
                }
            }
            registerCallerCompletionIfNeeded()
            return
        }

        physicalFollowRepliesReadInFlight = true
        physicalFollowRepliesReadIncludedCaches = shouldReadCaches
        registerCallerCompletionIfNeeded()

        let targetDefaults = defaults
        let reader = followRepliesReaderForTesting
        let logReader = notifiedLogReaderForTesting

        followRepliesPrefReadQueue.async { [weak self] in
            if reader == nil {
                targetDefaults.register(defaults: ["feedback.followReplies": true])
            }
            let readEnabled: Bool
            if let reader {
                readEnabled = reader() ?? true
            } else {
                readEnabled = (targetDefaults.object(forKey: "feedback.followReplies") as? Bool) ?? true
            }
            let owners: [String: String]? = shouldReadCaches
                ? ((targetDefaults.dictionary(forKey: Self.activeNotificationOwnersDefaultsKey) as? [String: String]) ?? [:])
                : nil
            let logEntries: [String]? = shouldReadCaches
                ? (logReader?() ?? targetDefaults.stringArray(forKey: "feedback.notifiedReplies") ?? [])
                : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.physicalFollowRepliesReadInFlight = false
                self.physicalFollowRepliesReadIncludedCaches = false

                let wasPrefResolved = self.isFollowRepliesPrefResolved
                if !self.hasExplicitLocalFollowRepliesWrite {
                    self.isFollowRepliesPrefResolved = true
                    self.updateCachedFollowRepliesEnabled(readEnabled)
                    let turnedOff = self.followRepliesEnabled && !readEnabled
                    if self.followRepliesEnabled != readEnabled {
                        self.followRepliesEnabled = readEnabled
                    }
                    if !readEnabled && (turnedOff || !wasPrefResolved) {
                        self.applyDisabledFollowRepliesCleanup()
                    }
                }
                if let owners {
                    self.isNotificationOwnersResolved = true
                    if !self.hasLocalNotificationOwnerMutation {
                        self.cachedPersistedNotificationOwners = owners
                        self.restorePersistedNotificationOwners()
                    }
                }
                if let logEntries {
                    self.isNotifiedLogResolved = true
                    if self.locallyAcceptedNotifiedIDsBeforeHydration.isEmpty && !self.hasLocalNotifiedLogMutation {
                        self.cachedNotifiedLog = Array(logEntries.suffix(1000))
                    } else {
                        var merged = logEntries
                        for acceptedID in self.locallyAcceptedNotifiedIDsBeforeHydration {
                            merged = Self.appendNotifiedID(acceptedID, to: merged, limit: 1000)
                        }
                        if self.hasLocalNotifiedLogMutation {
                            for liveID in self.cachedNotifiedLog {
                                merged = Self.appendNotifiedID(liveID, to: merged, limit: 1000)
                            }
                        }
                        self.locallyAcceptedNotifiedIDsBeforeHydration.removeAll()
                        let trimmed = Array(merged.suffix(1000))
                        self.cachedNotifiedLog = trimmed
                        if self.deferDefaultsIO {
                            let td = self.defaults
                            self.enqueueFollowRepliesDefaultsMutation(label: "notifiedLog-merge") {
                                td.set(trimmed, forKey: "feedback.notifiedReplies")
                            }
                        } else {
                            self.defaults.set(trimmed, forKey: "feedback.notifiedReplies")
                        }
                    }
                    if self.pendingNotifyNewRepliesAfterLogResolution {
                        self.pendingNotifyNewRepliesAfterLogResolution = false
                        self.notifyNewReplies()
                    }
                }

                if !wasPrefResolved && self.isFollowRepliesPrefResolved {
                    self.drainDeferredActionsAfterPrefResolution()
                }
                if self.isFollowRepliesPrefResolved && !self.followRepliesPrefResolutionWaiters.isEmpty {
                    let prefWaiters = self.followRepliesPrefResolutionWaiters
                    self.followRepliesPrefResolutionWaiters.removeAll()
                    for cb in prefWaiters { cb() }
                }
                if !self.activeFollowRepliesCallerWaiters.isEmpty {
                    let waiters = self.activeFollowRepliesCallerWaiters
                    self.activeFollowRepliesCallerWaiters.removeAll()
                    for waiter in waiters { waiter.completion() }
                }
                if self.pendingFollowUpPhysicalRead && !self.freezingMergesForTermination {
                    let followUpCaches = self.pendingFollowUpPhysicalReadIncludesCaches
                    self.pendingFollowUpPhysicalRead = false
                    self.pendingFollowUpPhysicalReadIncludesCaches = false
                    self.refreshFollowRepliesPreferenceAsync(includeCaches: followUpCaches)
                }
            }
        }
    }

    private var followRepliesPrefResolutionWaiters: [() -> Void] = []

    private func drainDeferredActionsAfterPrefResolution() {
        let queuedRegistrations = pendingRegistrationsAfterPrefResolution
        let needsDirectDrain = pendingDirectDrainAfterPrefResolution
        let needsRefresh = pendingRefreshAfterPrefResolution
        let forcedRefresh = pendingForcedRefreshAfterPrefResolution
        pendingRegistrationsAfterPrefResolution.removeAll()
        pendingDirectDrainAfterPrefResolution = false
        pendingRefreshAfterPrefResolution = false
        pendingForcedRefreshAfterPrefResolution = false

        guard effectiveEnabled else {
            if needsDirectDrain {
                consumePendingDirectRegistrations()
            }
            return
        }
        // R60 H-F06: Never replay a queued registration that was explicitly discarded/untracked
        // while the preference read was still pending.
        for inc in queuedRegistrations {
            guard !pendingUntrackedIncidents.contains(inc.id),
                  !suppressedDirectRegistrations.contains(inc.id) else { continue }
            register(inc)
        }
        if needsDirectDrain {
            consumePendingDirectRegistrations()
        }
        if needsRefresh {
            refresh(force: forcedRefresh)
        }
    }

    private let directRegistrationDirectory: URL
    private let sharedPreference: AppearancePreference?
    private let attachmentScanProvider: () -> FeedbackAttachmentMetadataScanResult
    private let github: FeedbackGitHubClient
    private let openURL: (URL) -> Bool
    private let systemNotificationsAvailable: Bool
    private var timer: Timer?
    private var syncing = false
    private var pendingForcedRefresh = false
    private var freezingMergesForTermination = false
    private var syncGeneration = 0
    private var activeRefreshTask: Task<Void, Never>?
    private var statusMessageKey: String? = nil
    private var statusMessageArgs: [String] = []
    private var statusOperationKey: FollowUpOperationKey? = nil
    private var isUpdatingManagedStatus = false
    /// Durable suppression set retaining explicitly untracked incident IDs until their matching
    /// pending Quick Look direct-registration marker on disk has been durably acknowledged, so a
    /// subsequent scan or restart cannot undo Stop Tracking (H29-14).
    private static let suppressedDirectRegistrationsDefaultsKey = "feedback.suppressedDirectRegistrations"
    private var suppressedDirectRegistrations: Set<UUID> {
        get {
            let raw = (defaults.array(forKey: Self.suppressedDirectRegistrationsDefaultsKey) as? [String]) ?? []
            return Set(raw.compactMap(UUID.init(uuidString:)))
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.suppressedDirectRegistrationsDefaultsKey)
            } else {
                defaults.set(newValue.map(\.uuidString).sorted(), forKey: Self.suppressedDirectRegistrationsDefaultsKey)
            }
        }
    }

    private func recordSuppressedDirectRegistration(_ incidentID: UUID) {
        var current = suppressedDirectRegistrations
        current.insert(incidentID)
        suppressedDirectRegistrations = current
    }

    private func clearSuppressedDirectRegistration(_ incidentID: UUID) {
        var current = suppressedDirectRegistrations
        if current.remove(incidentID) != nil {
            suppressedDirectRegistrations = current
        }
    }

    /// Serializes direct-registration acknowledgement on `directRegistrationQueue` and clears the
    /// durable suppression record ONLY after verifying the marker file is absent on disk (H29-14).
    private func acknowledgeSuppressedDirectRegistrationsAsync(_ incidentIDs: Set<UUID>) {
        guard !incidentIDs.isEmpty else { return }
        let directory = directRegistrationDirectory
        directRegistrationQueue.async { [weak self] in
            PendingDirectFeedbackRegistration.acknowledge(incidentIDs, in: directory)
            var confirmedRemoved = Set<UUID>()
            for id in incidentIDs {
                let markerURL = directory.appendingPathComponent(PendingDirectFeedbackRegistration.prefix + id.uuidString + ".json")
                var st = stat()
                let gone = markerURL.withUnsafeFileSystemRepresentation { p -> Bool in
                    guard let p else { return false }
                    return Darwin.lstat(p, &st) != 0 && errno == ENOENT
                }
                if gone {
                    confirmedRemoved.insert(id)
                }
            }
            Task { @MainActor [weak self] in
                guard let self, !confirmedRemoved.isEmpty else { return }
                var current = self.suppressedDirectRegistrations
                var changed = false
                for id in confirmedRemoved where !self.pendingUntrackedIncidents.contains(id) {
                    if current.remove(id) != nil {
                        changed = true
                    }
                }
                if changed {
                    self.suppressedDirectRegistrations = current
                }
            }
        }
    }
    /// Per-Issue notification failure & acceptance tracking ordered by monotonic attempt sequence
    /// so an older reply's late success can never clear a newer attempt's delivery failure, and an
    /// earlier higher reply ID never suppresses a newer failed delivery attempt for an older unread reply (H12-11, H13-17, H14-21).
    private var notificationAttemptSequence: UInt64 = 0
    private struct FailedNotificationAttempt {
        let targetID: String
        let attemptSeq: UInt64
        let failure: FollowUpFailure
    }
    private var failedNotificationAttemptByIssue: [Int: FailedNotificationAttempt] = [:]
    private var latestNotificationAttemptSeqByIssue: [Int: UInt64] = [:]
    private var latestAcceptedAttemptSeqByIssue: [Int: UInt64] = [:]
    /// Fair round-robin cursors retained across rate-limited refresh runs so neither discovery nor
    /// later linked Issues can be starved by repeated 429 responses (H14-22).
    private var nextDiscoveryIncidentCursorID: UUID? = nil
    private var nextLinkedReportCursorID: UUID? = nil
    private var prioritizeCommentPollingNext = false
    @Published private(set) var focusedReplyID: String? = nil
    private var activeLinkAttemptByIncident: [UUID: (generation: UInt64, number: Int, task: Task<Void, Never>)] = [:]
    private var linkAttemptSequence: UInt64 = 0
    /// Per-incident latest manual-link intent sequence assigned BEFORE handling frozen termination
    /// state so an obsolete in-flight lookup completing while frozen can never replace a newer
    /// correction queued during quit (H22-52).
    private var latestLinkIntentGenByIncident: [UUID: UInt64] = [:]
    @Published private(set) var verifyingLinkIncidents = Set<UUID>()
    private var deferredManualLinksDuringFreeze: [(incident: UUID, input: String)] = []
    /// Per-incident local mutation revision so a stale `conflictChanged` write failure never resets
    /// a newer unlink / manual link / conflict choice made while the earlier write waited (H22-48).
    private var incidentMutationRevision: [UUID: UInt64] = [:]
    /// Per-incident adaptive comment batch cap lowered after throttling so small request budgets
    /// still complete verified pages cleanly (H22-56).
    private var adaptiveCommentBatchCapByIncident: [UUID: Int] = [:]
    @Published private(set) var historyUnavailable = false
    @Published private(set) var hasUnsavedSessionChanges = false
    /// Published initial load state so My Feedback distinguishes loading from an empty history (H13-30).
    @Published private(set) var isLoadingInitialHistory = false
    /// Published initial attachment-scan state so My Feedback never announces an empty list before
    /// the first attachment metadata scan finishes or times out (H35-11).
    @Published private(set) var isLoadingInitialAttachments = false
    private var activeAttachmentScanToken: UInt64 = 0
    private var attachmentScanWatchdog: DispatchWorkItem?
    private var attachmentScanQueueRotationCount = 0
    private static let maxAttachmentScanQueueRotations = 4
    private final class AttachmentScanCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }
    private var activeAttachmentScanCancelFlag: AttachmentScanCancelFlag?
    /// Tracks physical attachment-scan workers currently executing (reclaimed when each exits) so
    /// recovered timeouts never exhaust capacity and saturated retries coalesce cleanly (H-14).
    nonisolated(unsafe) private var activePhysicalAttachmentScanWorkers = 0
    private static let maxPhysicalAttachmentScanWorkers = 4
    internal var activePhysicalAttachmentScanWorkerCountForTesting: Int {
        attachmentScanStateLock.lock()
        defer { attachmentScanStateLock.unlock() }
        return activePhysicalAttachmentScanWorkers
    }
    internal static var defaultAttachmentScanTimeoutForTesting: TimeInterval? = nil
    internal var attachmentScanTimeoutForTesting: TimeInterval? = nil
    internal var shouldShowEmptyState: Bool {
        !isLoadingInitialHistory
            && !isLoadingInitialAttachments
            && !historyUnavailable
            && state.unread.isEmpty
            && state.reports.isEmpty
            && attachmentJobs.isEmpty
            && unavailableAttachmentIncidentIDs.isEmpty
            && corruptAttachmentIncidentIDs.isEmpty
            && !attachmentRootUnavailable
            && scopedFailures[.attachmentScan] == nil
    }
    private var pendingRefreshAfterInitialLoad = false
    private var pendingForcedRefreshAfterInitialLoad = false
    private var loadedFromDiskIncidents = Set<UUID>()
    /// Conflicting Issue numbers loaded from disk so stale sessions never resurrect conflicts
    /// resolved externally by another window or process (Q11-13).
    private var loadedConflictsFromDisk: [UUID: Int] = [:]
    /// Per-report comment & discovery pagination cursors loaded from disk so unrelated edits in
    /// another session never resurrect cursors cleared when a scan finished on disk (Q26-18).
    private var loadedCommentCursorsFromDisk: [UUID: FeedbackCommentCursor] = [:]
    private var loadedDiscoveryProgressFromDisk: [UUID: FeedbackDiscoveryProgress] = [:]
    /// Authoritative durable `(incident -> issueNumber)` mapping confirmed from disk loads/commits (H10-30).
    private var persistedLinkedIssueByIncident: [UUID: Int] = [:]
    /// Authoritative durable `(issueNumber -> Set<replyID>)` mapping confirmed from disk loads/commits (H10-37).
    private var persistedReplyIDsByIssue: [Int: Set<Int64>] = [:]
    private var locallyRegisteredRevision: [UUID: UInt64] = [:]
    private var pendingUntrackedIncidents = Set<UUID>()
    private var pendingUnlinkedIssues: [UUID: Int] = [:]
    /// Tracks explicit user manual relinks per `(incident -> (issueNumber, mutationRevision))`
    /// so relinking an Issue while its unlink write is still in flight overrides the disk exclusion
    /// and loaded-primary guard across rebases, retries, and atomic writes (H26-15).
    private struct PendingRelinkIntent: Equatable {
        let issueNumber: Int
        let revision: UInt64
    }
    private var pendingRelinkedIssues: [UUID: PendingRelinkIntent] = [:]
    private var pendingConflictResolutions: [UUID: FeedbackConflictResolution] = [:]
    private var pendingClearedUnlinkedConflicts: [UUID: Int] = [:]
    private var pendingClearedCommentCursors: [UUID: FeedbackClearedCursorMarker] = [:]
    private var pendingClearedDiscoveryProgress: [UUID: FeedbackClearedCursorMarker] = [:]
    private var pendingNotificationClickIDs: [String] = []
    /// Dedicated serial persistence worker owning ONLY follow-up history reads and writes so
    /// slow attachment scans or hydrations can never delay history saves or quit (H7-12, H8-20, H22-58).
    private let persistenceQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.Persistence", qos: .utility)
    /// Dedicated background I/O worker for attachment directory scanning, isolated from both
    /// follow-up history persistence and attachment review reads so blocked reviews or scans
    /// never stall each other or history writes/quit (H22-58, H34-12, H35-11).
    private var attachmentIOQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.AttachmentIO", qos: .utility)
    /// Dedicated bounded concurrent queue for attachment review reads & ZIP verification, isolated
    /// from `attachmentIOQueue` so a stalled review never blocks attachment list refreshes (H34-12).
    private let attachmentReviewQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.AttachmentReview", qos: .utility, attributes: .concurrent)
    /// Dedicated off-main decoding queue so pure-CPU JSON parsing never head-of-line blocks behind disk `flock` persistence writes.
    private let decodingQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackFollowUp.Decoding", qos: .utility, attributes: .concurrent)
    private struct AttachmentJobTarget: Hashable {
        let incidentID: UUID
        let key: String
    }
    private var persistRevision: UInt64 = 0
    private var lastPersistedRevision: UInt64 = 0
    private var inFlightPersistCount = 0
    private var inFlightWriteCount = 0
    private var persistDrainContinuations: [CheckedContinuation<Void, Never>] = []
    private var terminationFlushWaiters: [(id: UUID, timer: DispatchWorkItem, completion: (Bool) -> Void)] = []
    private let attachmentScanStateLock = NSLock()
    nonisolated(unsafe) private var attachmentJobsScanRevision: UInt64 = 0
    nonisolated(unsafe) private var isAttachmentScanRunning = false
    nonisolated(unsafe) private var hasPendingCoalescedAttachmentScan = false
    private var attachmentJobsReloadCompletions: [() -> Void] = []
    /// Target-scoped review & delete arbitration so deleting unrelated job B never cancels review
    /// of job A, repeated Review/Delete clicks coalesce per key, and confirmed deletions stay terminal (H22-53, H22-54, H22-55, H34-12).
    private final class AttachmentReviewSharedState: @unchecked Sendable {
        private let lock = NSLock()
        private var activeTokenByTarget: [AttachmentJobTarget: UInt64] = [:]
        private var invalidationVersionByTarget: [AttachmentJobTarget: UInt64] = [:]
        private var activePhysicalReadCount = 0

        var activePhysicalReads: Int {
            lock.lock(); defer { lock.unlock() }
            return activePhysicalReadCount
        }

        func tryAcquirePhysicalSlot(maxConcurrent: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard activePhysicalReadCount < maxConcurrent else { return false }
            activePhysicalReadCount += 1
            return true
        }

        func releasePhysicalSlot() {
            lock.lock()
            activePhysicalReadCount = max(0, activePhysicalReadCount - 1)
            lock.unlock()
        }

        func setActiveToken(_ token: UInt64?, invalidationVersion: UInt64? = nil, for target: AttachmentJobTarget) {
            lock.lock()
            if let token {
                activeTokenByTarget[target] = token
            } else {
                activeTokenByTarget.removeValue(forKey: target)
            }
            if let invalidationVersion {
                invalidationVersionByTarget[target] = invalidationVersion
            }
            lock.unlock()
        }

        func clearActiveTokenIfMatching(_ expectedToken: UInt64, for target: AttachmentJobTarget) {
            lock.lock()
            if activeTokenByTarget[target] == expectedToken {
                activeTokenByTarget.removeValue(forKey: target)
            }
            lock.unlock()
        }

        func setInvalidationVersion(_ version: UInt64, for target: AttachmentJobTarget) {
            lock.lock()
            invalidationVersionByTarget[target] = version
            lock.unlock()
        }

        func isCurrent(target: AttachmentJobTarget, token: UInt64, invalidationVersion: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return activeTokenByTarget[target] == token
                && (invalidationVersionByTarget[target] ?? 0) == invalidationVersion
        }
    }

    private var reviewSequence: UInt64 = 0
    private var activeReviewTokenByTarget: [AttachmentJobTarget: UInt64] = [:]
    private var invalidatedReviewVersionByTarget: [AttachmentJobTarget: UInt64] = [:]
    private var activeReviewWatchdogByTarget: [AttachmentJobTarget: DispatchWorkItem] = [:]
    private var pendingReviewCompletionsByTarget: [AttachmentJobTarget: [(AttachmentReviewOutcome) -> Void]] = [:]
    private let reviewSharedState = AttachmentReviewSharedState()
    private let defaultMaxConcurrentAttachmentReviewReads = 2
    private let defaultAttachmentReviewTimeout: TimeInterval = 10.0
    internal var attachmentReviewTimeoutForTesting: TimeInterval?
    internal var maxConcurrentAttachmentReviewReadsForTesting: Int?
    internal var activePhysicalReviewReadCountForTesting: Int {
        reviewSharedState.activePhysicalReads
    }
    private var deletedAttachmentKeys: [UUID: Set<String>] = [:]
    private var confirmedDeletedTargets: Set<AttachmentJobTarget> = []
    private var deleteSequenceByTarget: [AttachmentJobTarget: UInt64] = [:]
    @Published private(set) var deletingAttachmentKeys: Set<String> = []
    @Published private(set) var reviewingAttachmentKeys: Set<String> = []
    private var window: NSWindow?
    private var languageCancellable: AnyCancellable?
    private var jobsObserver: NSObjectProtocol?
    private var inFlightNotificationIDs = Set<String>()
    @Published var failedCopyLinks: [String: URL] = [:]
    /// Captures the exact Issue URL and number that failed to open so Issue switches never display
    /// one URL while copying another (H20-10).
    @Published private(set) var failedIssueOpenURLByIncident: [UUID: URL] = [:]

    /// Test hooks for deterministic notification delivery, removal, persistence ordering, pagination bounds, revoke, and off-main hydration testing.
    var notificationAdder: ((UNNotificationRequest, @escaping (Error?) -> Void) -> Void)?
    var notificationRemover: (([String]) -> Void)?
    var notificationAuthorizer: ((@escaping (Bool, Error?) -> Void) -> Void)?
    var attachmentClientProvider: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }
    var revokeAttachmentProviderForTesting: ((UUID, String, FeedbackAttachmentClient) async throws -> FeedbackAttachmentRevokeOutcome)?
    /// Test hook for overriding post-hydration attachment metadata reads without touching permissions (H20-11).
    var attachmentMetadataLoaderForTesting: ((UUID) throws -> FeedbackAttachmentJob?)?
    /// Test hook for confirming explicit Unlink Issue prompts without presenting modal UI (H20-09).
    var confirmUnlinkIssueForTesting: ((UUID, Int) -> Bool)?

    static func issueCopyKey(incident: UUID, issueNumber: Int) -> String {
        "issue-\(incident.uuidString)-\(issueNumber)"
    }

    private func retireIssueOpenRecovery(for incident: UUID, keepingIssueNumber keepNumber: Int? = nil) {
        if let failedURL = failedIssueOpenURLByIncident[incident] {
            let failedNum = FeedbackIssue.number(from: failedURL)
            if keepNumber == nil || failedNum != keepNumber {
                failedIssueOpenURLByIncident.removeValue(forKey: incident)
                clearFailure(for: .issueOpen(incident))
                clearStatus(for: .issueOpen(incident))
            }
        } else if keepNumber == nil {
            clearFailure(for: .issueOpen(incident))
            clearStatus(for: .issueOpen(incident))
        }
        let prefix = "issue-\(incident.uuidString)-"
        let legacyKey = "issue-\(incident.uuidString)"
        let keepKey = keepNumber.map { Self.issueCopyKey(incident: incident, issueNumber: $0) }
        let staleKeys = failedCopyLinks.keys.filter { key in
            (key == legacyKey || key.hasPrefix(prefix)) && key != keepKey
        }
        for key in staleKeys {
            dismissFailedCopyLink(forItemID: key)
        }
    }

    /// Retires reply-specific copy/open failures and managed status whose reply IDs are no longer
    /// present in `state.unread` (e.g. after unlinking or untracking the last unread reply's report)
    /// while preserving entries still shared by another tracked report (H29-24).
    private func pruneObsoleteReplyRecovery(priorUnread: [FeedbackUnreadReply]) {
        let remainingReplyIDs = Set(state.unread.map(\.id))
        let retiredIDs = Set(priorUnread.map(\.id)).subtracting(remainingReplyIDs)
        for replyID in retiredIDs {
            dismissFailedCopyLink(forItemID: replyID)
            clearFailure(for: .replyOpen(replyID))
            clearStatus(for: .replyOpen(replyID))
            if focusedReplyID == replyID {
                focusedReplyID = nil
            }
        }
    }

    private func invalidatePendingManualLink(for incident: UUID) {
        if let existing = activeLinkAttemptByIncident.removeValue(forKey: incident) {
            existing.task.cancel()
        }
        verifyingLinkIncidents.remove(incident)
        deferredManualLinksDuringFreeze.removeAll { $0.incident == incident }
        linkAttemptSequence &+= 1
        latestLinkIntentGenByIncident[incident] = linkAttemptSequence
    }

    private func bumpIncidentMutationRevision(_ incident: UUID) {
        incidentMutationRevision[incident, default: 0] &+= 1
    }

    private static func attachmentDeletingKey(incidentID: UUID, key: String) -> String {
        "\(incidentID.uuidString)|\(key)"
    }

    func isDeletingAttachment(_ job: FeedbackAttachmentJob) -> Bool {
        deletingAttachmentKeys.contains(Self.attachmentDeletingKey(incidentID: job.incident.id, key: job.key))
    }

    func isReviewingAttachment(_ job: FeedbackAttachmentJob) -> Bool {
        reviewingAttachmentKeys.contains(Self.attachmentDeletingKey(incidentID: job.incident.id, key: job.key))
    }

    private func settleActiveReview(
        for target: AttachmentJobTarget,
        expectedToken: UInt64,
        outcome: AttachmentReviewOutcome
    ) {
        guard activeReviewTokenByTarget[target] == expectedToken else { return }
        activeReviewWatchdogByTarget.removeValue(forKey: target)?.cancel()
        activeReviewTokenByTarget.removeValue(forKey: target)
        reviewSharedState.clearActiveTokenIfMatching(expectedToken, for: target)
        let keyString = Self.attachmentDeletingKey(incidentID: target.incidentID, key: target.key)
        reviewingAttachmentKeys.remove(keyString)
        let callbacks = pendingReviewCompletionsByTarget.removeValue(forKey: target) ?? []
        for cb in callbacks { cb(outcome) }
    }

    /// Tracks which reply/attempt currently owns the shared `issue-<number>` notification
    /// identifier so a late obsolete callback or foreground suppression never removes a newer
    /// accepted alert for the same Issue (H23-22) and persists across relaunch (H27-17).
    private var activeNotificationOwnerByIssue: [Int: (replyID: String, attemptSeq: UInt64)] = [:]
    private static let activeNotificationOwnersDefaultsKey = "feedback.activeNotificationOwners"
    /// Optional test seam supplying delivered/pending notification owners `(issueNumber -> replyID)`
    /// for reconciliation across relaunch without touching `UNUserNotificationCenter` (H27-17).
    var deliveredNotificationOwnersProviderForTesting: (() -> [Int: String])? = nil

    private var persistedNotificationOwners: [String: String] {
        get {
            if deferDefaultsIO {
                return cachedPersistedNotificationOwners
            }
            return (defaults.dictionary(forKey: Self.activeNotificationOwnersDefaultsKey) as? [String: String]) ?? [:]
        }
        set {
            cachedPersistedNotificationOwners = newValue
            hasLocalNotificationOwnerMutation = true
            if deferDefaultsIO {
                let targetDefaults = defaults
                let storageKey = Self.activeNotificationOwnersDefaultsKey
                enqueueFollowRepliesDefaultsMutation(label: "notificationOwners") {
                    if newValue.isEmpty {
                        targetDefaults.removeObject(forKey: storageKey)
                    } else {
                        targetDefaults.set(newValue, forKey: storageKey)
                    }
                }
            } else {
                if newValue.isEmpty {
                    defaults.removeObject(forKey: Self.activeNotificationOwnersDefaultsKey)
                } else {
                    defaults.set(newValue, forKey: Self.activeNotificationOwnersDefaultsKey)
                }
            }
        }
    }

    private func recordActiveNotificationOwner(replyID: String, attemptSeq: UInt64, forIssue issueNumber: Int) {
        activeNotificationOwnerByIssue[issueNumber] = (replyID: replyID, attemptSeq: attemptSeq)
        var persisted = persistedNotificationOwners
        persisted[String(issueNumber)] = replyID
        persistedNotificationOwners = persisted
    }

    private func clearActiveNotificationOwner(forIssue issueNumber: Int) {
        activeNotificationOwnerByIssue.removeValue(forKey: issueNumber)
        var persisted = persistedNotificationOwners
        if persisted.removeValue(forKey: String(issueNumber)) != nil {
            persistedNotificationOwners = persisted
        }
    }

    private func restorePersistedNotificationOwners() {
        for (key, replyID) in persistedNotificationOwners {
            if let issueNumber = Int(key), !replyID.isEmpty, activeNotificationOwnerByIssue[issueNumber] == nil {
                activeNotificationOwnerByIssue[issueNumber] = (replyID: replyID, attemptSeq: 0)
            }
        }
        reconcileSystemNotificationOwners()
    }

    /// Reconciles live delivered/pending notification owners into `activeNotificationOwnerByIssue`
    /// without overriding a newer in-session accepted attempt (`attemptSeq > 0`) (H27-17).
    /// When reply checks are disabled, retires any returned system notifications instead of
    /// repopulating active owners (H29-15).
    func reconcileSystemNotificationOwners() {
        if let provider = deliveredNotificationOwnersProviderForTesting {
            let liveOwners = provider()
            if !effectiveEnabled {
                for issueNumber in liveOwners.keys.sorted() {
                    retireIssueNotification(issueNumber: issueNumber)
                }
                return
            }
            for (issueNumber, replyID) in liveOwners where !replyID.isEmpty {
                if let existing = activeNotificationOwnerByIssue[issueNumber], existing.attemptSeq > 0 {
                    continue
                }
                activeNotificationOwnerByIssue[issueNumber] = (replyID: replyID, attemptSeq: 0)
            }
            return
        }
        guard systemNotificationsAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { [weak self] delivered in
            var parsed: [Int: String] = [:]
            for notif in delivered {
                let id = notif.request.identifier
                guard id.hasPrefix("issue-"),
                      let num = Int(id.dropFirst("issue-".count)),
                      let replyID = notif.request.content.userInfo["reply"] as? String,
                      !replyID.isEmpty else { continue }
                parsed[num] = replyID
            }
            center.getPendingNotificationRequests { [weak self] pending in
                for req in pending {
                    let id = req.identifier
                    guard id.hasPrefix("issue-"),
                          let num = Int(id.dropFirst("issue-".count)),
                          let replyID = req.content.userInfo["reply"] as? String,
                          !replyID.isEmpty else { continue }
                    parsed[num] = replyID
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // H29-15: Recheck `effectiveEnabled` on callback; retire notifications if disabled!
                    if !self.effectiveEnabled {
                        for issueNumber in parsed.keys.sorted() {
                            self.retireIssueNotification(issueNumber: issueNumber)
                        }
                        return
                    }
                    for (issueNumber, replyID) in parsed {
                        if let existing = self.activeNotificationOwnerByIssue[issueNumber], existing.attemptSeq > 0 {
                            continue
                        }
                        self.recordActiveNotificationOwner(replyID: replyID, attemptSeq: 0, forIssue: issueNumber)
                    }
                }
            }
        }
    }

    /// Retires both pending and delivered macOS notifications for `issueNumber` whenever ownership
    /// changes (unlink, untrack, conflict switch, reply checks disabled, or last unread reply opened) (H22-57).
    private func retireIssueNotification(issueNumber: Int) {
        clearActiveNotificationOwner(forIssue: issueNumber)
        let identifier = "issue-\(issueNumber)"
        if let remover = notificationRemover {
            remover([identifier])
        } else if systemNotificationsAvailable {
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        }
    }

    private func retireIssueNotificationIfNoUnread(issueNumber: Int) {
        if !effectiveEnabled || !state.unread.contains(where: { $0.issue.number == issueNumber }) {
            retireIssueNotification(issueNumber: issueNumber)
        }
    }
    var beforePersistWriteHook: (() -> Void)?
    var onPersistWriteCompletedForTesting: ((Bool) -> Void)?
    var onDockBadgeUpdatedForTesting: ((String?) -> Void)?
    var beforeInitialLoadHook: (() -> Void)?
    var attachmentDraftHydrator: (FeedbackAttachmentJob) -> IncidentDraft = { $0.draft() }
    var showReviewedDraftHandler: (IncidentDraft) -> Void = { ErrorFeedback.showDraft($0) }
    var reportFailureHandler: ((IncidentDraft, Bool) -> Void)?
    var showMyFeedbackHookForTesting: (() -> Void)?
    var confirmCorruptDiscardForTesting: (() -> Bool)?
    var discoveryMaxPagesPerBatchForTesting: Int?
    var maxTotalDiscoveryPagesForTesting: Int?
    var commentMaxPagesPerBatchForTesting: Int?
    var windowForTesting: NSWindow? { window }

    /// True when actual history writes are in flight, accepted session mutations have not yet been
    /// durably persisted on disk, OR queued registrations are waiting on deferred preference resolution (H9-30, H10-20, H12-12, R58 H-01, R60 H-F07).
    var hasPendingTerminationPersistence: Bool {
        inFlightWriteCount > 0
            || hasUnsavedSessionChanges
            || persistRevision != lastPersistedRevision
            || hasPendingFollowRepliesPrefWrite
            || !pendingRegistrationsAfterPrefResolution.isEmpty
    }
    var isRefreshingForTesting: Bool { activeRefreshTask != nil }
    var isFrozenForTerminationForTesting: Bool { freezingMergesForTermination }

    /// Freezes new follow-up refresh work and cancels any in-flight refresh BEFORE sampling pending
    /// termination writes so accepted replies cannot arrive mid-quit after another subsystem started flushing (H12-12).
    func freezeForTermination() {
        freezingMergesForTermination = true
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        syncing = false
        pendingForcedRefresh = false
        syncGeneration += 1
    }

    /// Re-enables follow-up refreshes and resumes any manual links deferred during a cancelled
    /// termination or relaunch (H12-12, H13-03).
    func thawAfterCancelledTermination() {
        freezingMergesForTermination = false
        let deferred = deferredManualLinksDuringFreeze
        deferredManualLinksDuringFreeze.removeAll()
        for item in deferred {
            link(item.input, incident: item.incident)
        }
    }

    private func recordDurableSnapshotBaseline(_ persisted: FeedbackFollowUpState) {
        loadedFromDiskIncidents = Set(persisted.reports.map(\.incident))
        var conflicts: [UUID: Int] = [:]
        var linked: [UUID: Int] = [:]
        var replies: [Int: Set<Int64>] = [:]
        var commentCursors: [UUID: FeedbackCommentCursor] = [:]
        var discoveryProgress: [UUID: FeedbackDiscoveryProgress] = [:]
        for report in persisted.reports {
            if let conflict = report.conflictingIssue {
                conflicts[report.incident] = conflict.number
            }
            if let issue = report.issue {
                linked[report.incident] = issue.number
                replies[issue.number, default: []].formUnion(report.replies.map(\.id))
            }
            if let cursor = report.commentCursor {
                commentCursors[report.incident] = cursor
            }
            if let discovery = report.discoveryProgress {
                discoveryProgress[report.incident] = discovery
            }
        }
        loadedConflictsFromDisk = conflicts
        persistedLinkedIssueByIncident = linked
        persistedReplyIDsByIssue = replies
        loadedCommentCursorsFromDisk = commentCursors
        loadedDiscoveryProgressFromDisk = discoveryProgress
    }

    private func setStatusKey(_ key: String, args: [String] = [], for operation: FollowUpOperationKey? = nil) {
        statusMessageKey = key
        statusMessageArgs = args
        statusOperationKey = operation
        isUpdatingManagedStatus = true
        let template = ErrorFeedback.text(key)
        if args.isEmpty {
            status = template
        } else if args.count == 1 {
            status = String(format: template, args[0])
        } else {
            status = String(format: template, arguments: args.map { $0 as CVarArg })
        }
        isUpdatingManagedStatus = false
    }

    private func clearStatus(for operation: FollowUpOperationKey) {
        if statusOperationKey == operation {
            statusMessageKey = nil
            statusMessageArgs = []
            statusOperationKey = nil
            isUpdatingManagedStatus = true
            status = ""
            isUpdatingManagedStatus = false
        }
    }

    /// Applies an attachment directory scan result while preserving last known rows and exposing
    /// stale-state warning + retry + contextual reporting on directory listing errors (Q11-14, H11-18).
    private func applyAttachmentScanResult(_ scan: FeedbackAttachmentMetadataScanResult, fromExplicitRefresh: Bool = false) {
        if let rootError = scan.rootError {
            attachmentRootUnavailable = true
            let key = "Could not list attachment folder. Showing last known attachments; check permissions and retry."
            setStatusKey(key, for: .attachmentScan)
            recordFailure(
                key: .attachmentScan,
                stage: "attachment-scan",
                error: rootError,
                messageKey: key,
                recoveryTitle: "Retry Reading Attachments"
            )
            return
        }
        attachmentRootUnavailable = false
        completedSuccessfulAttachmentScanGeneration &+= 1
        clearFailure(for: .attachmentScan)
        clearStatus(for: .attachmentScan)
        attachmentJobs = scan.jobs
        unavailableAttachmentIncidentIDs = scan.unreadableIncidentIDs
        corruptAttachmentIncidentIDs = scan.corruptIncidentIDs
        // Expose contextual reporting on every unreadable attachment folder and prune resolved ones (H11-18).
        let unreadableSet = Set(scan.unreadableIncidentIDs)
        let corruptSet = Set(scan.corruptIncidentIDs)
        for unreadableID in scan.unreadableIncidentIDs {
            let opKey = FollowUpOperationKey.attachmentUnreadable(unreadableID)
            if scopedFailures[opKey] == nil {
                recordFailure(
                    key: opKey,
                    stage: "attachment-scan",
                    error: nil,
                    messageKey: "Could not read attachment metadata. Local deletion record was preserved; check permissions and retry.",
                    recoveryTitle: "Retry Reading Attachment"
                )
            }
        }
        // Capture a distinct, deduplicated scan-time incident for damaged attachment records so
        // users can report or recheck the damage immediately without discarding first (H16-19).
        for corruptID in scan.corruptIncidentIDs {
            let opKey = FollowUpOperationKey.attachmentDamaged(corruptID)
            if scopedFailures[opKey] == nil {
                recordFailure(
                    key: opKey,
                    stage: "attachment-scan",
                    error: FeedbackAttachmentError.unreadableJournal,
                    messageKey: "Local attachment record is damaged and cannot delete remote uploads. Recheck the record or discard it locally.",
                    recoveryTitle: "Retry Reading Attachment"
                )
            }
        }
        let staleRowFailureKeys = scopedFailures.keys.filter { key in
            switch key {
            case .attachmentUnreadable(let id):
                return !unreadableSet.contains(id)
            case .attachmentDamaged(let id):
                return !corruptSet.contains(id)
            case .attachmentDiscard(let id):
                return !corruptSet.contains(id)
            default:
                return false
            }
        }
        for key in staleRowFailureKeys {
            scopedFailures.removeValue(forKey: key)
            clearStatus(for: key)
        }
        pruneObsoleteAttachmentFailures(for: scan, fromExplicitRefresh: fromExplicitRefresh)
    }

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
        get {
            if deferDefaultsIO {
                return cachedNotifiedLog
            }
            return defaults.stringArray(forKey: "feedback.notifiedReplies") ?? []
        }
        set {
            let trimmed = Array(newValue.suffix(1000))
            cachedNotifiedLog = trimmed
            hasLocalNotifiedLogMutation = true
            if deferDefaultsIO {
                let targetDefaults = defaults
                enqueueFollowRepliesDefaultsMutation(label: "notifiedLog") {
                    targetDefaults.set(trimmed, forKey: "feedback.notifiedReplies")
                }
            } else {
                defaults.set(trimmed, forKey: "feedback.notifiedReplies")
            }
        }
    }

    private var effectiveEnabled: Bool {
        followRepliesEnabled
    }

    var unreadCount: Int { state.unread.count }

    private nonisolated static func defaultFollowUpFileURL() -> URL {
        if FeedbackPanelStyle.isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("flux-followup-xctest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("feedback-follow-up.json")
        }
        return SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("feedback-follow-up.json")
    }

    init(
        file: URL = FeedbackFollowUpController.defaultFollowUpFileURL(),
        session: URLSession = URLSession(configuration: .ephemeral),
        openURL: @escaping (URL) -> Bool = { url in
            if let hook = ErrorFeedback.defaultOpenURLForTesting {
                return hook(url)
            }
            if FeedbackPanelStyle.isRunningUnderXCTest {
                return false
            }
            return NSWorkspace.shared.open(url)
        },
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        attachmentJobsProvider: (() -> [FeedbackAttachmentJob])? = nil,
        attachmentScanProvider: (() -> FeedbackAttachmentMetadataScanResult)? = nil,
        deferInitialLoad: Bool = false,
        beforeInitialLoadHook: (() -> Void)? = nil,
        directRegistrationDirectory: URL? = nil,
        sharedPreference: AppearancePreference? = nil,
        followRepliesReaderForTesting: (() -> Bool?)? = nil,
        notifiedLogReaderForTesting: (() -> [String]?)? = nil,
        followRepliesHydrationTimeoutForTesting: TimeInterval? = nil
    ) {
        self.file = file
        self.defaults = defaults
        self.deferDefaultsIO = deferInitialLoad
        self.followRepliesReaderForTesting = followRepliesReaderForTesting
        self.notifiedLogReaderForTesting = notifiedLogReaderForTesting
        self.followRepliesHydrationTimeoutForTesting = followRepliesHydrationTimeoutForTesting
        if let directRegistrationDirectory {
            self.directRegistrationDirectory = directRegistrationDirectory
        } else if FeedbackPanelStyle.isRunningUnderXCTest {
            self.directRegistrationDirectory = file.deletingLastPathComponent().appendingPathComponent("DirectRegistrations", isDirectory: true)
        } else {
            self.directRegistrationDirectory = IncidentDocumentTransfer.directory
        }
        if let sharedPreference {
            self.sharedPreference = sharedPreference
        } else if !FeedbackPanelStyle.isRunningUnderXCTest && defaults === UserDefaults.standard {
            self.sharedPreference = AppearancePreference.shared
        } else {
            self.sharedPreference = nil
        }
        if let attachmentScanProvider {
            self.attachmentScanProvider = attachmentScanProvider
        } else if let attachmentJobsProvider {
            self.attachmentScanProvider = {
                FeedbackAttachmentMetadataScanResult(jobs: attachmentJobsProvider(), unreadableIncidentIDs: [], corruptIncidentIDs: [])
            }
        } else {
            self.attachmentScanProvider = { FeedbackAttachmentJob.scanAllMetadata() }
        }
        self.beforeInitialLoadHook = beforeInitialLoadHook
        self.github = FeedbackGitHubClient(session: session, now: now)
        self.openURL = openURL
        self.now = now
        self.systemNotificationsAvailable = Bundle.main.bundleIdentifier == "com.xykong.Markdown"
        super.init()
        if deferInitialLoad {
            // R58 H-01, R59 H-F03 & H-F05: Keep main-actor startup free of synchronous UserDefaults
            // I/O AND mark preferences + notification history unresolved until authoritative reads
            // (or explicit local choice) settle so polling/registration/notifications never run early.
            isFollowRepliesPrefResolved = false
            isNotifiedLogResolved = false
            isNotificationOwnersResolved = false
            followRepliesEnabled = true
            updateCachedFollowRepliesEnabled(true)
            refreshFollowRepliesPreferenceAsync(includeCaches: true)
            loadInitialStateAsync()
        } else {
            isFollowRepliesPrefResolved = true
            isNotifiedLogResolved = true
            isNotificationOwnersResolved = true
            defaults.register(defaults: ["feedback.followReplies": true])
            let initialEnabled = defaults.bool(forKey: "feedback.followReplies")
            followRepliesEnabled = initialEnabled
            updateCachedFollowRepliesEnabled(initialEnabled)
            restorePersistedNotificationOwners()
            do {
                if let loaded = try FeedbackFollowUpState.loadIfPresent(from: file) {
                    state = loaded
                    recordDurableSnapshotBaseline(loaded)
                }
            } catch {
                historyUnavailable = true
                let key = "Feedback history could not be loaded. Your reports have not been overwritten."
                setStatusKey(key, for: .historyLoad)
                recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, messageKey: key, recoveryTitle: "Reload Feedback History")
            }
            let scan = self.attachmentScanProvider()
            applyAttachmentScanResult(scan)
        }
        languageCancellable = AppearancePreference.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyLocalizationToWindow()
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
        kind: FailureKind = .general,
        stage: String,
        error: Error?,
        messageKey: String,
        messageArgs: [String] = [],
        recoveryTitle: String,
        primaryAction: FollowUpFailure.PrimaryAction = .defaultForKey,
        issueNumber: Int? = nil
    ) {
        // R42 Host F-10: Capture follow-up failures from cached preferences so stalled storage
        // never blocks error presentation on the main actor.
        let incident = ErrorFeedback.capture(kind, error: error, reason: .operationFailed, stage: stage, useCachedPreferences: true)
        scopedFailures[key] = FollowUpFailure(
            key: key,
            incident: incident,
            messageKey: messageKey,
            messageArgs: messageArgs,
            recoveryTitle: recoveryTitle,
            primaryAction: primaryAction,
            issueNumber: issueNumber
        )
    }

    func clearFailure(for key: FollowUpOperationKey) {
        scopedFailures.removeValue(forKey: key)
    }

    func setScopedFailureForTesting(_ failure: FollowUpFailure) {
        scopedFailures[failure.key] = failure
    }

    func dismissFailure(for key: FollowUpOperationKey) {
        scopedFailures.removeValue(forKey: key)
        clearStatus(for: key)
        if key == .notificationDelivery {
            failedNotificationAttemptByIssue.removeAll()
        } else if key == .githubIssuesListOpen {
            failedCopyLinks.removeValue(forKey: Self.githubIssuesListLinkKey)
            scopedFailures.removeValue(forKey: .copyLink(Self.githubIssuesListLinkKey))
            clearStatus(for: .copyLink(Self.githubIssuesListLinkKey))
        }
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
            .githubIssuesListOpen,
            .notificationAuthorization,
            .notificationSettings,
            .notificationDelivery,
            .attachmentScan,
        ]
        var list = keys.compactMap { scopedFailures[$0] }
        let activeJobByIncident = Dictionary(attachmentJobs.map { ($0.incident.id, $0.key) }, uniquingKeysWith: { first, _ in first })
        let unreadableOrCorruptSet = Set(unavailableAttachmentIncidentIDs).union(corruptAttachmentIncidentIDs)
        for (key, failure) in scopedFailures {
            switch key {
            case .attachmentDelete(let incidentID, _), .attachmentReview(let incidentID, _):
                // Only promote to top-level banner if NO row (readable, unreadable, or corrupt)
                // exists for this incident; preserve suspended delete retries while an attachment
                // folder is temporarily unreadable instead of showing a contradictory missing banner (H9-31, H22-59, H25-17).
                if activeJobByIncident[incidentID] == nil && !unreadableOrCorruptSet.contains(incidentID) {
                    let bannerTitle: String
                    let bannerAction: FollowUpFailure.PrimaryAction
                    if failure.primaryAction == .openGitHubIssuesPage || failure.primaryAction == .refreshAttachments {
                        bannerTitle = failure.recoveryTitle
                        bannerAction = failure.primaryAction
                    } else {
                        bannerTitle = "Refresh Attachments"
                        bannerAction = .refreshAttachments
                    }
                    list.append(FollowUpFailure(
                        key: failure.key,
                        incident: failure.incident,
                        messageKey: failure.messageKey,
                        messageArgs: failure.messageArgs,
                        recoveryTitle: bannerTitle,
                        primaryAction: bannerAction
                    ))
                }
            default:
                break
            }
        }
        return list
    }

    /// Retires obsolete attachment-scoped failures AND their matching managed window status when a
    /// replacement job takes over OR when a previously missing record becomes readable again on a
    /// successful rescan, while converting confirmed-absent delete `.notFound` warnings away from a
    /// dead refresh-only loop without ever claiming remote deletion succeeded (H9-31, H17-21, H18-11, H22-59).
    private func pruneObsoleteAttachmentFailures(for scan: FeedbackAttachmentMetadataScanResult, fromExplicitRefresh: Bool = false) {
        let liveKeyByIncident = Dictionary(scan.jobs.map { ($0.incident.id, $0.key) }, uniquingKeysWith: { first, _ in first })
        let unreadableSet = Set(scan.unreadableIncidentIDs)
        let corruptSet = Set(scan.corruptIncidentIDs)
        var keysToRemove: [FollowUpOperationKey] = []
        var keysToUpdateToUnresolvedRemote: [(key: FollowUpOperationKey, failure: FollowUpFailure)] = []
        for (key, failure) in scopedFailures {
            switch key {
            case .attachmentDelete(let incidentID, let jobKey):
                if let liveKey = liveKeyByIncident[incidentID] {
                    if liveKey != jobKey {
                        keysToRemove.append(key)
                    } else if failure.primaryAction == .refreshAttachments || failure.primaryAction == .openGitHubIssuesPage {
                        // H22-59: The exact missing record is readable again on disk — retire the
                        // obsolete missing-record warning & refresh-only recovery action!
                        keysToRemove.append(key)
                    }
                } else if unreadableSet.contains(incidentID) || corruptSet.contains(incidentID) {
                    // H25-17: Metadata is temporarily unreadable or corrupt — NOT confirmed absent!
                    // Suspend deletion recovery intact so retrying delete returns as soon as readability recovers.
                    continue
                } else if fromExplicitRefresh && (failure.primaryAction == .refreshAttachments || failure.primaryAction == .retryDeleteAttachment) {
                    // H22-59, H24-23: A rescan confirmed local absence (including after an earlier
                    // pendingConfirmation/retryDeleteAttachment failure). Never infer remote deletion
                    // from local absence; keep an honest unresolved-remote warning while transitioning
                    // away from a dead Refresh/Delete loop to Open GitHub Issues!
                    keysToUpdateToUnresolvedRemote.append((key, failure))
                }
            case .attachmentReview(let incidentID, let jobKey):
                if let liveKey = liveKeyByIncident[incidentID] {
                    if liveKey != jobKey || failure.primaryAction == .refreshAttachments {
                        keysToRemove.append(key)
                    }
                } else if unreadableSet.contains(incidentID) || corruptSet.contains(incidentID) {
                    continue
                } else if fromExplicitRefresh {
                    keysToRemove.append(key)
                }
            default:
                break
            }
        }
        for key in keysToRemove {
            scopedFailures.removeValue(forKey: key)
            clearStatus(for: key)
        }
        for (key, existing) in keysToUpdateToUnresolvedRemote {
            let unresolvedMessageKey = existing.primaryAction == .retryDeleteAttachment
                ? "Local attachment record was already missing. Remote upload status could not be confirmed."
                : existing.messageKey
            scopedFailures[key] = FollowUpFailure(
                key: existing.key,
                incident: existing.incident,
                messageKey: unresolvedMessageKey,
                messageArgs: existing.primaryAction == .retryDeleteAttachment ? [] : existing.messageArgs,
                recoveryTitle: "Open GitHub Issues",
                primaryAction: .openGitHubIssuesPage
            )
        }
        // Also clear a standalone managed window status keyed to a replaced or recovered job even
        // if its failure banner was already dismissed (H17-21, H22-59).
        if let activeStatusKey = statusOperationKey {
            switch activeStatusKey {
            case .attachmentDelete(let incidentID, let jobKey),
                 .attachmentReview(let incidentID, let jobKey):
                if let liveKey = liveKeyByIncident[incidentID] {
                    if liveKey != jobKey || scopedFailures[activeStatusKey] == nil {
                        clearStatus(for: activeStatusKey)
                    }
                }
            default:
                break
            }
        }
    }

    /// Loads initial persisted follow-up history off `@MainActor` WITHOUT blocking behind
    /// attachment directory scanning (`H8-20`, `H22-58`), applying ALL pending removal markers
    /// (`H22-49`), replaying queued startup notification clicks (`H9-29`), and triggering a
    /// separate coalesced attachment scan on `attachmentIOQueue`.
    private func loadInitialStateAsync() {
        isLoadingInitialHistory = true
        isLoadingInitialAttachments = true
        let targetFile = file
        let preLoadHook = beforeInitialLoadHook
        inFlightPersistCount += 1
        persistenceQueue.async { [weak self] in
            preLoadHook?()
            let loadResult = Result { try FeedbackFollowUpState.loadIfPresent(from: targetFile) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishPersistWaiterTick() }
                self.isLoadingInitialHistory = false
                switch loadResult {
                case .failure(let error):
                    self.historyUnavailable = true
                    let key = "Feedback history could not be loaded. Your reports have not been overwritten."
                    self.setStatusKey(key, for: .historyLoad)
                    self.recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, messageKey: key, recoveryTitle: "Reload Feedback History")
                case .success(let loaded):
                    if let loaded {
                        // H22-49: Apply ALL pending removal/clear markers on initial recovery!
                        self.state.mergeRecoveredDiskHistory(
                            loaded,
                            untrackedIncidents: self.pendingUntrackedIncidents,
                            unlinkedIssues: self.pendingUnlinkedIssues,
                            relinkedIssues: self.pendingRelinkedIssues.mapValues(\.issueNumber),
                            loadedPrimariesFromDisk: self.persistedLinkedIssueByIncident,
                            loadedConflictsFromDisk: self.loadedConflictsFromDisk,
                            loadedCommentCursorsFromDisk: self.loadedCommentCursorsFromDisk,
                            loadedDiscoveryProgressFromDisk: self.loadedDiscoveryProgressFromDisk,
                            clearedUnlinkedConflicts: self.pendingClearedUnlinkedConflicts,
                            clearedCommentCursors: self.pendingClearedCommentCursors,
                            clearedDiscoveryProgress: self.pendingClearedDiscoveryProgress,
                            compact: false
                        )
                        self.recordDurableSnapshotBaseline(loaded)
                    }
                    self.clearFailure(for: .historyLoad)
                }
                // H24-25: If the user disabled reply checks while initial history was still loading
                // off-main, reconcile and retire any existing notifications for newly loaded issues.
                if !self.effectiveEnabled {
                    let loadedIssueNumbers = Set(
                        self.state.reports.compactMap(\.issue?.number)
                        + self.state.unread.map(\.issue.number)
                        + Array(self.activeNotificationOwnerByIssue.keys)
                    )
                    for issueNum in loadedIssueNumbers.sorted() {
                        self.retireIssueNotification(issueNumber: issueNum)
                    }
                }
                NSApp?.dockTile.badgeLabel = self.unreadCount > 0 ? String(self.unreadCount) : nil
                // Replay any notification clicks queued during startup initial load, surfacing
                // My Feedback focused on the first failed row if opening failed (H9-29, H10-37, H14-20).
                let queuedClicks = self.pendingNotificationClickIDs
                self.pendingNotificationClickIDs.removeAll()
                if !queuedClicks.isEmpty {
                    if self.historyUnavailable {
                        self.show()
                    } else {
                        var needsWindow = false
                        var firstFailedReplyID: String? = nil
                        for replyID in queuedClicks {
                            if let item = self.state.unread.first(where: { $0.id == replyID }) {
                                if !self.open(item) {
                                    needsWindow = true
                                    if firstFailedReplyID == nil {
                                        firstFailedReplyID = item.id
                                    }
                                }
                            } else {
                                needsWindow = true
                            }
                        }
                        if needsWindow {
                            if let firstFailedReplyID {
                                self.focusedReplyID = firstFailedReplyID
                            }
                            self.show()
                        }
                    }
                }
                if self.pendingNotificationReconciliationAfterHistoryLoad && !self.historyUnavailable {
                    self.pendingNotificationReconciliationAfterHistoryLoad = false
                    self.notifyNewReplies()
                }
                if self.pendingRefreshAfterInitialLoad {
                    let forced = self.pendingForcedRefreshAfterInitialLoad
                    self.pendingRefreshAfterInitialLoad = false
                    self.pendingForcedRefreshAfterInitialLoad = false
                    self.refresh(force: forced)
                }
            }
        }
        // Launch attachment scan independently on `attachmentIOQueue` so a slow attachment volume
        // never delays history load, history writes, notification clicks, or quit (H22-58).
        reloadAttachmentJobs(explicitRefresh: false)
    }

    private func currentAttachmentScanRevisionThreadSafe() -> UInt64 {
        attachmentScanStateLock.lock(); defer { attachmentScanStateLock.unlock() }
        return attachmentJobsScanRevision
    }

    /// Coalesced off-main scan of attachment job metadata on `attachmentIOQueue` (completely
    /// isolated from `persistenceQueue` so blocked attachment I/O never delays history writes or
    /// app termination), discarding superseded scans BEFORE starting expensive directory I/O (H8-20, H10-41, H22-58, H22-59).
    func reloadAttachmentJobs(explicitRefresh: Bool = true, completion: (() -> Void)? = nil) {
        if let completion {
            attachmentJobsReloadCompletions.append(completion)
        }
        attachmentScanStateLock.lock()
        attachmentJobsScanRevision &+= 1
        let capturedRev = attachmentJobsScanRevision
        let alreadyRunning = isAttachmentScanRunning
        let saturated = activePhysicalAttachmentScanWorkers >= Self.maxPhysicalAttachmentScanWorkers
        if alreadyRunning || saturated {
            hasPendingCoalescedAttachmentScan = true
            attachmentScanStateLock.unlock()
            if saturated && !alreadyRunning {
                // H-14: All physical attachment-scan slots are occupied by stalled workers; fail
                // fast with a bounded timeout instead of queueing unbounded redundant scans, and
                // run ONE coalesced scan automatically as soon as any worker exits!
                self.isLoadingInitialAttachments = false
                let busyErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                self.applyAttachmentScanResult(
                    FeedbackAttachmentMetadataScanResult(
                        jobs: [],
                        unreadableIncidentIDs: [],
                        corruptIncidentIDs: [],
                        rootError: busyErr
                    ),
                    fromExplicitRefresh: explicitRefresh
                )
                let callbacks = self.attachmentJobsReloadCompletions
                self.attachmentJobsReloadCompletions.removeAll()
                for cb in callbacks { cb() }
            }
            return
        }
        isAttachmentScanRunning = true
        hasPendingCoalescedAttachmentScan = false
        attachmentScanStateLock.unlock()
        dispatchAttachmentScanOnWorker(startingRevision: capturedRev, explicitRefresh: explicitRefresh)
    }

    private func dispatchAttachmentScanOnWorker(startingRevision: UInt64, explicitRefresh: Bool) {
        let scanner = attachmentScanProvider
        activeAttachmentScanToken &+= 1
        let scanToken = activeAttachmentScanToken
        let cancelFlag = AttachmentScanCancelFlag()
        activeAttachmentScanCancelFlag?.cancel()
        activeAttachmentScanCancelFlag = cancelFlag
        let scanQueue = attachmentIOQueue
        let timeoutBudget = max(0.02, attachmentScanTimeoutForTesting ?? Self.defaultAttachmentScanTimeoutForTesting ?? 10.0)
        attachmentScanWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.activeAttachmentScanToken == scanToken else { return }
            self.attachmentScanWatchdog = nil
            // H-14: Cancel the timed-out worker flag BEFORE rotating or returning so queued
            // stale blocks never invoke `scanner()` when the queue unblocks!
            cancelFlag.cancel()
            if self.activeAttachmentScanCancelFlag === cancelFlag {
                self.activeAttachmentScanCancelFlag = nil
            }
            self.activeAttachmentScanToken &+= 1
            self.attachmentScanStateLock.lock()
            self.isAttachmentScanRunning = false
            let activeWorkers = self.activePhysicalAttachmentScanWorkers
            self.attachmentScanStateLock.unlock()
            if activeWorkers < Self.maxPhysicalAttachmentScanWorkers {
                self.attachmentScanQueueRotationCount += 1
                self.attachmentIOQueue = DispatchQueue(
                    label: "com.xykong.Markdown.FeedbackFollowUp.AttachmentIO.\(self.attachmentScanQueueRotationCount)",
                    qos: .utility
                )
            }
            self.isLoadingInitialAttachments = false
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.applyAttachmentScanResult(
                FeedbackAttachmentMetadataScanResult(
                    jobs: [],
                    unreadableIncidentIDs: [],
                    corruptIncidentIDs: [],
                    rootError: timeoutErr
                ),
                fromExplicitRefresh: explicitRefresh
            )
            let callbacks = self.attachmentJobsReloadCompletions
            self.attachmentJobsReloadCompletions.removeAll()
            for cb in callbacks { cb() }
        }
        attachmentScanWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutBudget, execute: watchdog)

        attachmentScanStateLock.lock()
        activePhysicalAttachmentScanWorkers += 1
        attachmentScanStateLock.unlock()

        scanQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.attachmentScanStateLock.lock()
                self.activePhysicalAttachmentScanWorkers = max(0, self.activePhysicalAttachmentScanWorkers - 1)
                let shouldDrainCoalesced = !self.isAttachmentScanRunning
                    && self.hasPendingCoalescedAttachmentScan
                    && self.activePhysicalAttachmentScanWorkers < Self.maxPhysicalAttachmentScanWorkers
                var nextRev: UInt64 = 0
                if shouldDrainCoalesced {
                    self.isAttachmentScanRunning = true
                    self.hasPendingCoalescedAttachmentScan = false
                    nextRev = self.attachmentJobsScanRevision
                }
                self.attachmentScanStateLock.unlock()
                if shouldDrainCoalesced {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.attachmentScanQueueRotationCount += 1
                        self.attachmentIOQueue = DispatchQueue(
                            label: "com.xykong.Markdown.FeedbackFollowUp.AttachmentIO.\(self.attachmentScanQueueRotationCount)",
                            qos: .utility
                        )
                        self.dispatchAttachmentScanOnWorker(startingRevision: nextRev, explicitRefresh: true)
                    }
                }
            }
            // H-14: Check synchronized cancellation BEFORE invoking scanner I/O so an already
            // timed-out or superseded request never performs redundant directory scans!
            guard !cancelFlag.isCancelled else { return }
            let liveRevBeforeScan = self.currentAttachmentScanRevisionThreadSafe()
            let scanRev = liveRevBeforeScan
            let scan = scanner()
            guard !cancelFlag.isCancelled else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Ignore late results from timed-out or superseded attachment scans (H35-11).
                guard self.activeAttachmentScanToken == scanToken else { return }
                self.attachmentScanWatchdog?.cancel()
                self.attachmentScanWatchdog = nil
                if self.activeAttachmentScanCancelFlag === cancelFlag {
                    self.activeAttachmentScanCancelFlag = nil
                }
                self.attachmentScanStateLock.lock()
                let latestRev = self.attachmentJobsScanRevision
                let needsAnotherPass = self.hasPendingCoalescedAttachmentScan || latestRev != scanRev
                if needsAnotherPass {
                    self.hasPendingCoalescedAttachmentScan = false
                    let nextRev = self.attachmentJobsScanRevision
                    self.attachmentScanStateLock.unlock()
                    // A newer scan was requested while this scan ran: drop stale results and run
                    // ONE coalesced follow-up pass so the newest scan wins (H22-58).
                    self.dispatchAttachmentScanOnWorker(startingRevision: nextRev, explicitRefresh: true)
                    return
                }
                self.isAttachmentScanRunning = false
                self.attachmentScanStateLock.unlock()
                self.isLoadingInitialAttachments = false
                self.applyAttachmentScanResult(scan, fromExplicitRefresh: explicitRefresh)
                let callbacks = self.attachmentJobsReloadCompletions
                self.attachmentJobsReloadCompletions.removeAll()
                for cb in callbacks { cb() }
            }
        }
    }

    /// Explicit local discard for confirmed-corrupt attachment folders surfaced in My Feedback (H10-01, H10-41, H20-16).
    func discardCorruptAttachmentFolder(_ incidentID: UUID) {
        guard !attachmentRootUnavailable else {
            reloadAttachmentJobs()
            return
        }
        let confirmed: Bool
        if let hook = confirmCorruptDiscardForTesting {
            confirmed = hook()
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Discard Damaged Local Attachment Record?")
            alert.informativeText = ErrorFeedback.text("This local upload record is damaged and cannot be used to delete any file already uploaded to the server. Any previously uploaded file may remain available remotely. Discard the damaged local record anyway?")
            alert.addButton(withTitle: ErrorFeedback.text("Discard Local Record"))
            alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
            confirmed = (alert.runModal() == .alertFirstButtonReturn)
        }
        guard confirmed else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let opKey = FollowUpOperationKey.attachmentDiscard(incidentID)
            do {
                let outcome = try await FeedbackAttachmentCoordinator.shared.discardCorruptLocalJob(incident: incidentID)
                self.clearFailure(for: opKey)
                self.clearStatus(for: opKey)
                switch outcome {
                case .localDiscarded:
                    self.clearFailure(for: .attachmentDamaged(incidentID))
                    self.setStatusKey("Local attachment draft discarded.", for: opKey)
                case .recoveredValid:
                    // Valid readable record recovered before confirmation completed: preserve it
                    // and inform the user honestly instead of claiming discard succeeded (H16-20).
                    self.clearFailure(for: .attachmentDamaged(incidentID))
                    self.setStatusKey("Attachment record is readable again. Review and click Delete Uploaded Attachment to remove it.", for: opKey)
                case .notFound:
                    // Missing local folder proves only local absence; never claim remote absence without server verification (H17-20).
                    self.clearFailure(for: .attachmentDamaged(incidentID))
                    self.setStatusKey("Local attachment record was already missing. Remote upload status could not be confirmed.", for: opKey)
                case .serverRevoked:
                    self.clearFailure(for: .attachmentDamaged(incidentID))
                    self.setStatusKey("Uploaded attachment deleted.", for: opKey)
                case .absentOnServerDiscarded:
                    self.clearFailure(for: .attachmentDamaged(incidentID))
                    self.setStatusKey("No server upload was found; local draft removed.", for: opKey)
                case .pendingConfirmation:
                    self.setStatusKey("Deletion pending confirmation. Keep this entry and retry Delete shortly.", for: opKey)
                case .keyMismatch:
                    self.setStatusKey("Attachment changed since review. Review the updated attachment before deleting.")
                }
                self.reloadAttachmentJobs()
            } catch FeedbackAttachmentError.transientReadError {
                let key = "Could not read attachment metadata. Local deletion record was preserved; check permissions and retry."
                self.setStatusKey(key, for: opKey)
                self.recordFailure(
                    key: opKey,
                    stage: "attachment-delete",
                    error: FeedbackAttachmentError.transientReadError,
                    messageKey: key,
                    recoveryTitle: "Discard Damaged Local Record…"
                )
                self.reloadAttachmentJobs()
            } catch {
                let key = "Could not delete attachment. Keep this window and retry."
                self.setStatusKey(key, for: opKey)
                self.recordFailure(
                    key: opKey,
                    stage: "attachment-delete",
                    error: error,
                    messageKey: key,
                    recoveryTitle: "Discard Damaged Local Record…"
                )
                self.reloadAttachmentJobs()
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
        consumePendingDirectRegistrations()
        reloadAttachmentJobs()
        refresh()
    }

    private let directRegistrationQueue = DispatchQueue(label: "com.xykong.Markdown.DirectRegistrationDrain", qos: .utility)
    private var isDrainingDirectRegistrations = false
    private var pendingDirectRegistrationDrain = false
    private var pendingDirectRegistrationNow: Date?
    private var directRegistrationDrainWaiters: [() -> Void] = []
    private var pendingRefreshAfterDirectDrain = false
    private var pendingForcedRefreshAfterDirectDrain = false
    private var directDrainAddedReportsInCycle = false
    private var pendingFollowUpRefreshAfterCurrentSync = false
    private(set) var directRegistrationDrainExecutionsForTesting: Int = 0

    func waitForDirectRegistrationDrainForTesting() async {
        if !isDrainingDirectRegistrations && !pendingDirectRegistrationDrain {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !isDrainingDirectRegistrations && !pendingDirectRegistrationDrain {
                continuation.resume()
            } else {
                directRegistrationDrainWaiters.append { continuation.resume() }
            }
        }
    }

    private func finishDirectRegistrationDrainCycle() {
        isDrainingDirectRegistrations = false
        if pendingDirectRegistrationDrain && !freezingMergesForTermination {
            let nextNow = pendingDirectRegistrationNow
            pendingDirectRegistrationDrain = false
            pendingDirectRegistrationNow = nil
            consumePendingDirectRegistrations(now: nextNow)
            return
        }
        pendingDirectRegistrationDrain = false
        pendingDirectRegistrationNow = nil
        let addedAny = directDrainAddedReportsInCycle
        let wantsRefresh = pendingRefreshAfterDirectDrain
        let wantsForce = pendingForcedRefreshAfterDirectDrain
        directDrainAddedReportsInCycle = false
        pendingRefreshAfterDirectDrain = false
        pendingForcedRefreshAfterDirectDrain = false
        let waiters = directRegistrationDrainWaiters
        directRegistrationDrainWaiters.removeAll()
        for waiter in waiters { waiter() }
        // H25-25: Chain a requested refresh (or a single follow-up pass if new registrations
        // arrived while syncing) once the async Quick Look registration drain completes.
        if addedAny && (wantsRefresh || syncing) && effectiveEnabled && !freezingMergesForTermination && !state.reports.isEmpty {
            if syncing {
                if wantsForce { pendingForcedRefresh = true }
                pendingFollowUpRefreshAfterCurrentSync = true
            } else {
                refresh(force: wantsForce)
            }
        }
    }

    /// Coalesces ID-only pending Quick Look direct-form registration drains onto a dedicated serial
    /// background I/O queue so shared transfer-directory lock contention never stalls `@MainActor`,
    /// acknowledging markers ONLY after durable history persistence or explicit tracking opt-out (Q16-11, Q18-07, H18-09, H18-10).
    func consumePendingDirectRegistrations(now: Date? = nil) {
        guard !freezingMergesForTermination else { return }
        if deferDefaultsIO && !isFollowRepliesPrefResolved {
            pendingDirectDrainAfterPrefResolution = true
            if let now { pendingDirectRegistrationNow = now }
            refreshFollowRepliesPreferenceAsync(includeCaches: true)
            return
        }
        if isDrainingDirectRegistrations {
            pendingDirectRegistrationDrain = true
            if let now { pendingDirectRegistrationNow = now }
            return
        }
        isDrainingDirectRegistrations = true
        let directory = directRegistrationDirectory
        let effectiveNow = now ?? self.now()
        directRegistrationQueue.async { [weak self] in
            let batch = PendingDirectFeedbackRegistration.peekAll(in: directory, now: effectiveNow)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.directRegistrationDrainExecutionsForTesting += 1
                guard !self.freezingMergesForTermination else {
                    self.finishDirectRegistrationDrainCycle()
                    return
                }
                guard !batch.records.isEmpty else {
                    self.finishDirectRegistrationDrainCycle()
                    return
                }
                if !self.effectiveEnabled {
                    let ids = Set(batch.records.map(\.incidentID))
                    self.directRegistrationQueue.async { [weak self] in
                        PendingDirectFeedbackRegistration.acknowledge(ids, in: directory)
                        Task { @MainActor [weak self] in
                            self?.finishDirectRegistrationDrainCycle()
                        }
                    }
                    return
                }
                var newlyAddedIDs = Set<UUID>()
                var alreadyDurableIDs = Set<UUID>()
                let suppressedIDs = self.suppressedDirectRegistrations
                for record in batch.records {
                    if self.pendingUntrackedIncidents.contains(record.incidentID) || suppressedIDs.contains(record.incidentID) {
                        if !self.hasUnsavedSessionChanges && !self.pendingUntrackedIncidents.contains(record.incidentID) {
                            alreadyDurableIDs.insert(record.incidentID)
                        }
                        continue
                    }
                    if self.state.reports.contains(where: { $0.incident == record.incidentID }) {
                        if self.loadedFromDiskIncidents.contains(record.incidentID) {
                            alreadyDurableIDs.insert(record.incidentID)
                        }
                        continue
                    }
                    self.loadedFromDiskIncidents.remove(record.incidentID)
                    self.persistedLinkedIssueByIncident.removeValue(forKey: record.incidentID)
                    self.state.register(incident: record.incidentID, date: record.date)
                    self.persistRevision &+= 1
                    self.locallyRegisteredRevision[record.incidentID] = self.persistRevision
                    newlyAddedIDs.insert(record.incidentID)
                }
                if !newlyAddedIDs.isEmpty {
                    self.directDrainAddedReportsInCycle = true
                    let toAck = newlyAddedIDs.union(alreadyDurableIDs)
                    self.persistAsync { [weak self] saved in
                        guard let self else { return }
                        if saved {
                            self.directRegistrationQueue.async { [weak self] in
                                // H30-07: Only clear Stop Tracking suppression for markers confirmed
                                // absent on disk so Finder-locked/unremovable markers never revive
                                // an explicitly untracked report on the next refresh!
                                let confirmedAbsent = PendingDirectFeedbackRegistration.acknowledge(toAck, in: directory)
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    for id in alreadyDurableIDs where confirmedAbsent.contains(id) {
                                        self.clearSuppressedDirectRegistration(id)
                                    }
                                    self.finishDirectRegistrationDrainCycle()
                                }
                            }
                        } else {
                            // Keep markers on disk until history persistence succeeds (H18-10).
                            self.finishDirectRegistrationDrainCycle()
                        }
                    }
                } else if !alreadyDurableIDs.isEmpty {
                    let toAck = alreadyDurableIDs
                    self.directRegistrationQueue.async { [weak self] in
                        let confirmedAbsent = PendingDirectFeedbackRegistration.acknowledge(toAck, in: directory)
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            for id in toAck where confirmedAbsent.contains(id) {
                                self.clearSuppressedDirectRegistration(id)
                            }
                            self.finishDirectRegistrationDrainCycle()
                        }
                    }
                } else {
                    self.finishDirectRegistrationDrainCycle()
                }
            }
        }
    }

    func register(_ incident: ErrorIncident) {
        if deferDefaultsIO && !isFollowRepliesPrefResolved {
            if !pendingRegistrationsAfterPrefResolution.contains(where: { $0.id == incident.id }) {
                pendingRegistrationsAfterPrefResolution.append(incident)
            }
            refreshFollowRepliesPreferenceAsync(includeCaches: true)
            return
        }
        guard effectiveEnabled else { return }
        // H-21: Idempotent registration when the incident is already tracked and not untracked/suppressed,
        // so reopening the same report on GitHub does not bump mutation revision or cancel an in-flight manual link.
        let alreadyTracked = state.reports.contains(where: { $0.incident == incident.id })
            && !pendingUntrackedIncidents.contains(incident.id)
            && !suppressedDirectRegistrations.contains(incident.id)
        if alreadyTracked {
            return
        }
        pendingUntrackedIncidents.remove(incident.id)
        clearSuppressedDirectRegistration(incident.id)
        loadedFromDiskIncidents.remove(incident.id)
        persistedLinkedIssueByIncident.removeValue(forKey: incident.id)
        state.register(incident: incident.id, date: incident.date)
        bumpIncidentMutationRevision(incident.id)
        persistRevision &+= 1
        locallyRegisteredRevision[incident.id] = persistRevision
        persistAsync()
        refresh(force: true)
    }

    func untrack(_ incident: UUID) {
        let priorIssueNumber = state.reports.first(where: { $0.incident == incident })?.issue?.number
        let priorUnread = state.unread
        invalidatePendingManualLink(for: incident)
        retireIssueOpenRecovery(for: incident, keepingIssueNumber: nil)
        clearFailure(for: .manualLink(incident))
        clearStatus(for: .manualLink(incident))
        pendingUntrackedIncidents.insert(incident)
        // R60 H-F06: Drop any matching queued registration waiting on preference hydration so
        // discarding a draft can never be undone when the preference read later resolves true.
        pendingRegistrationsAfterPrefResolution.removeAll { $0.id == incident }
        // H29-14: Persist untrack suppression until the matching direct-registration marker on disk
        // is durably acknowledged after history persistence succeeds!
        recordSuppressedDirectRegistration(incident)
        pendingRelinkedIssues.removeValue(forKey: incident)
        state.untrack(incident: incident)
        updateDockBadge()
        pruneObsoleteReplyRecovery(priorUnread: priorUnread)
        if let priorIssueNumber {
            retireIssueNotificationIfNoUnread(issueNumber: priorIssueNumber)
        }
        if state.reports.isEmpty {
            // H34-15: When Stop Tracking removes the last report, retire stale reply-sync failures
            // and status (whose "Check Now" button cannot recover on an empty history) and cancel
            // any obsolete in-flight sync so late offline results cannot reappear.
            syncGeneration &+= 1
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
            syncing = false
            pendingForcedRefresh = false
            pendingFollowUpRefreshAfterCurrentSync = false
            clearFailure(for: .replySync)
            clearStatus(for: .replySync)
        } else {
            reconcileRateLimitBannerTarget()
        }
        pruneFailedNotificationAttempts()
        bumpIncidentMutationRevision(incident)
        persistRevision &+= 1
        persistAsync()
    }

    /// Explicitly unlinks a confirmed primary Issue from a tracked report (with confirmation),
    /// retires pending/delivered reply notifications for that Issue when no unread remain, and
    /// persists durably before completing (H20-09, H22-57).
    func unlinkIssue(
        for incident: UUID,
        expectedIssueNumber: Int,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard state.reports.contains(where: { $0.incident == incident && $0.issue?.number == expectedIssueNumber }) else {
            completion?(false)
            return
        }
        let confirmed: Bool
        if let hook = confirmUnlinkIssueForTesting {
            confirmed = hook(incident, expectedIssueNumber)
        } else if FeedbackPanelStyle.isRunningUnderXCTest {
            confirmed = false
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(format: ErrorFeedback.text("Unlink Issue #%d?"), expectedIssueNumber)
            alert.informativeText = String(format: ErrorFeedback.text("This stops tracking replies for #%1$d on this report. You can link another Issue later or assign #%1$d to another report."), expectedIssueNumber)
            alert.addButton(withTitle: ErrorFeedback.text("Unlink Issue"))
            alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
            confirmed = (alert.runModal() == .alertFirstButtonReturn)
        }
        guard confirmed else {
            completion?(false)
            return
        }
        let priorUnread = state.unread
        guard state.unlinkIssue(incident: incident, expectedIssueNumber: expectedIssueNumber) else {
            completion?(false)
            return
        }
        // H34-13: Recompute the Dock badge immediately when committing the in-memory unlink so
        // an unwritable history file never leaves a stale unread count in the Dock.
        updateDockBadge()
        // H28-09: Invalidate any in-flight or deferred manual link verification for this incident
        // so a late response from an earlier manual link cannot override this explicit unlink!
        invalidatePendingManualLink(for: incident)
        pendingUnlinkedIssues[incident] = expectedIssueNumber
        pendingRelinkedIssues.removeValue(forKey: incident)
        pendingConflictResolutions.removeValue(forKey: incident)
        retireIssueOpenRecovery(for: incident, keepingIssueNumber: nil)
        pruneObsoleteReplyRecovery(priorUnread: priorUnread)
        clearFailure(for: .commentSyncLimit(incident))
        clearStatus(for: .commentSyncLimit(incident))
        clearFailure(for: .conflictResolve(incident))
        clearStatus(for: .conflictResolve(incident))
        // Clear conflict-resolution failures on sibling reports whose conflicting candidate was this freed Issue.
        for report in state.reports where report.incident != incident && report.conflictingIssue?.number == expectedIssueNumber {
            clearFailure(for: .conflictResolve(report.incident))
            clearStatus(for: .conflictResolve(report.incident))
        }
        retireIssueNotificationIfNoUnread(issueNumber: expectedIssueNumber)
        reconcileRateLimitBannerTarget()
        pruneFailedNotificationAttempts()
        bumpIncidentMutationRevision(incident)
        persistRevision &+= 1
        persistAsync { saved in
            completion?(saved)
        }
    }

    func resolveIssueConflict(incident: UUID, adoptConflicting: Bool) {
        do {
            let priorIssueNumber = state.reports.first(where: { $0.incident == incident })?.issue?.number
            let priorUnread = state.unread
            guard let resolution = try state.resolveIssueConflict(incident: incident, adoptConflicting: adoptConflicting) else { return }
            updateDockBadge()
            let afterIssueNumber = state.reports.first(where: { $0.incident == incident })?.issue?.number
            if afterIssueNumber != priorIssueNumber {
                retireIssueOpenRecovery(for: incident, keepingIssueNumber: afterIssueNumber)
                pruneObsoleteReplyRecovery(priorUnread: priorUnread)
                clearFailure(for: .commentSyncLimit(incident))
                clearStatus(for: .commentSyncLimit(incident))
                if let priorIssueNumber {
                    retireIssueNotificationIfNoUnread(issueNumber: priorIssueNumber)
                }
            }
            if afterIssueNumber != nil {
                pendingUnlinkedIssues.removeValue(forKey: incident)
                pendingRelinkedIssues.removeValue(forKey: incident)
            }
            clearFailure(for: .conflictResolve(incident))
            clearStatus(for: .conflictResolve(incident))
            reconcileRateLimitBannerTarget()
            pruneFailedNotificationAttempts()
            pendingConflictResolutions[incident] = resolution
            bumpIncidentMutationRevision(incident)
            persistRevision &+= 1
            persistAsync { [weak self] saved in
                guard let self, saved, let chosenNumber = resolution.chosenIssueNumber else { return }
                // Re-associate any uploaded attachment ONLY when the persisted `(incident, issueNumber)`
                // pair on disk matches the chosen Issue number (H7-14, Q7-25, Q8-10, H10-30).
                if self.persistedLinkedIssueByIncident[incident] == chosenNumber,
                   let newIssue = self.state.reports.first(where: { $0.incident == incident })?.issue?.number,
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
            // Give conflict-resolution failures their own scoped key & recovery action (Keep Current Issue)
            // instead of routing to `.manualLink`, which has no paste field on linked rows (H13-18).
            let key = "This Issue is already linked to another report. Keep the current Issue or unlink the other report first."
            setStatusKey(key, for: .conflictResolve(incident))
            recordFailure(
                key: .conflictResolve(incident),
                stage: "follow-up-conflict-resolve",
                error: error,
                messageKey: key,
                recoveryTitle: "Keep Current Issue"
            )
        }
    }

    private func applyDisabledFollowRepliesCleanup() {
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        syncing = false
        pendingForcedRefresh = false
        pendingRefreshAfterPrefResolution = false
        pendingForcedRefreshAfterPrefResolution = false
        pendingRegistrationsAfterPrefResolution.removeAll()
        syncGeneration += 1
        // Drain and discard any queued Quick Look direct markers while opted out (Q16-11).
        consumePendingDirectRegistrations()
        // Retire all pending & delivered notifications for tracked Issues AND any owners known
        // only to the notification center / persisted owner map when reply checks turn off (H22-57, H29-15).
        let trackedIssues = Set(state.reports.compactMap { $0.issue?.number })
            .union(state.unread.map(\.issue.number))
            .union(activeNotificationOwnerByIssue.keys)
            .union(persistedNotificationOwners.keys.compactMap(Int.init))
        for num in trackedIssues.sorted() {
            retireIssueNotification(issueNumber: num)
        }
        reconcileSystemNotificationOwners()
        failedNotificationAttemptByIssue.removeAll()
        clearFailure(for: .notificationDelivery)
        clearStatus(for: .notificationDelivery)
        // Retire stale automatic reply-sync failures when reply tracking is turned off so a
        // dead "Check Now" banner button never stays clickable while disabled (H18-18).
        clearFailure(for: .replySync)
        clearStatus(for: .replySync)
    }

    func enable(_ value: Bool) {
        if value == followRepliesEnabled && hasExplicitLocalFollowRepliesWrite {
            return
        }
        hasExplicitLocalFollowRepliesWrite = true
        isFollowRepliesPrefResolved = true
        updateCachedFollowRepliesEnabled(value)
        if deferDefaultsIO {
            let targetDefaults = defaults
            let writer = followRepliesWriterForTesting
            enqueueFollowRepliesDefaultsMutation(label: "followReplies") {
                if let writer {
                    writer(value)
                } else {
                    targetDefaults.set(value, forKey: "feedback.followReplies")
                }
            }
        } else {
            if let writer = followRepliesWriterForTesting {
                writer(value)
            } else {
                defaults.set(value, forKey: "feedback.followReplies")
            }
        }
        sharedPreference?.feedbackFollowRepliesEnabled = value
        followRepliesEnabled = value
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        syncing = false
        pendingForcedRefresh = false
        syncGeneration += 1
        if value {
            let queued = pendingRegistrationsAfterPrefResolution
            pendingRegistrationsAfterPrefResolution.removeAll()
            pendingDirectDrainAfterPrefResolution = false
            pendingRefreshAfterPrefResolution = false
            pendingForcedRefreshAfterPrefResolution = false
            for inc in queued {
                guard !pendingUntrackedIncidents.contains(inc.id),
                      !suppressedDirectRegistrations.contains(inc.id) else { continue }
                register(inc)
            }
            consumePendingDirectRegistrations()
            refresh(force: true)
        } else {
            applyDisabledFollowRepliesCleanup()
        }
        if isFollowRepliesPrefResolved && !followRepliesPrefResolutionWaiters.isEmpty {
            let prefWaiters = followRepliesPrefResolutionWaiters
            followRepliesPrefResolutionWaiters.removeAll()
            for cb in prefWaiters { cb() }
        }
    }

    /// True when manual "Check Now" is available (disabled when automatic reply tracking is off, H18-18).
    var isCheckNowActionEnabled: Bool {
        followRepliesEnabled
    }

    private static let notificationsDeniedMessageKey = "System notifications are disabled. Enable them in System Settings to receive reply alerts."

    func askNotifications() {
        let handleResult: @Sendable (Bool, Error?) -> Void = { [weak self] granted, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Handle authorization errors BEFORE denial so a failed API call is never misreported as
                // a user-disabled System Settings state (H9-51). Track by operation key so retries clear
                // prior errors or localized denial text regardless of language switches (H11-38).
                if let error {
                    let key = "Could not request notification permission. Try again."
                    self.setStatusKey(key, for: .notificationAuthorization)
                    self.recordFailure(
                        key: .notificationAuthorization,
                        stage: "follow-up-notifications-auth",
                        error: error,
                        messageKey: key,
                        recoveryTitle: "Enable System Notifications…"
                    )
                    return
                }
                self.clearFailure(for: .notificationAuthorization)
                if granted {
                    self.notificationsDenied = false
                    self.clearStatus(for: .notificationAuthorization)
                    // R46 Host F-12: Confirmed notification authorization resolves any prior
                    // failed System Settings launch warning without disturbing delivery failures.
                    self.clearFailure(for: .notificationSettings)
                    self.clearStatus(for: .notificationSettings)
                    self.notifyNewReplies()
                } else {
                    self.notificationsDenied = true
                    self.setStatusKey(Self.notificationsDeniedMessageKey, for: .notificationAuthorization)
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
            let key = "Could not open Notification Settings. Open System Settings > Notifications manually."
            setStatusKey(key, for: .notificationSettings)
            recordFailure(
                key: .notificationSettings,
                stage: "follow-up-notifications-settings",
                error: nil,
                messageKey: key,
                recoveryTitle: "Open Notification Settings…"
            )
            return
        }
        clearFailure(for: .notificationSettings)
        clearStatus(for: .notificationSettings)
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
                    let key = "Feedback history could not be loaded. Your reports have not been overwritten."
                    self.setStatusKey(key, for: .historyLoad)
                    self.recordFailure(key: .historyLoad, stage: "follow-up-load", error: error, messageKey: key, recoveryTitle: "Reload Feedback History")
                    completion?(false)
                case .success(let recovered):
                    if let recovered {
                        // H22-49: Apply ALL pending session removal/clear markers on history recovery!
                        self.state.mergeRecoveredDiskHistory(
                            recovered,
                            untrackedIncidents: self.pendingUntrackedIncidents,
                            unlinkedIssues: self.pendingUnlinkedIssues,
                            relinkedIssues: self.pendingRelinkedIssues.mapValues(\.issueNumber),
                            loadedPrimariesFromDisk: self.persistedLinkedIssueByIncident,
                            loadedConflictsFromDisk: self.loadedConflictsFromDisk,
                            loadedCommentCursorsFromDisk: self.loadedCommentCursorsFromDisk,
                            loadedDiscoveryProgressFromDisk: self.loadedDiscoveryProgressFromDisk,
                            clearedUnlinkedConflicts: self.pendingClearedUnlinkedConflicts,
                            clearedCommentCursors: self.pendingClearedCommentCursors,
                            clearedDiscoveryProgress: self.pendingClearedDiscoveryProgress,
                            compact: false
                        )
                        self.recordDurableSnapshotBaseline(recovered)
                    } else {
                        self.loadedFromDiskIncidents = []
                        self.loadedConflictsFromDisk = [:]
                        self.persistedLinkedIssueByIncident = [:]
                        self.persistedReplyIDsByIssue = [:]
                        self.loadedCommentCursorsFromDisk = [:]
                        self.loadedDiscoveryProgressFromDisk = [:]
                    }
                    self.historyUnavailable = false
                    self.clearFailure(for: .historyLoad)
                    NSApp?.dockTile.badgeLabel = self.unreadCount > 0 ? String(self.unreadCount) : nil
                    if self.pendingNotificationReconciliationAfterHistoryLoad {
                        self.pendingNotificationReconciliationAfterHistoryLoad = false
                        self.notifyNewReplies()
                    }
                    self.persistRevision &+= 1
                    self.persistAsync(onSuccessStatusKey: "Feedback history restored and merged with this session.") { saved in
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
                // H22-49: Apply ALL pending session removal/clear markers on sync history recovery too!
                state.mergeRecoveredDiskHistory(
                    recovered,
                    untrackedIncidents: pendingUntrackedIncidents,
                    unlinkedIssues: pendingUnlinkedIssues,
                    relinkedIssues: pendingRelinkedIssues.mapValues(\.issueNumber),
                    loadedPrimariesFromDisk: persistedLinkedIssueByIncident,
                    loadedConflictsFromDisk: loadedConflictsFromDisk,
                    loadedCommentCursorsFromDisk: loadedCommentCursorsFromDisk,
                    loadedDiscoveryProgressFromDisk: loadedDiscoveryProgressFromDisk,
                    clearedUnlinkedConflicts: pendingClearedUnlinkedConflicts,
                    clearedCommentCursors: pendingClearedCommentCursors,
                    clearedDiscoveryProgress: pendingClearedDiscoveryProgress,
                    compact: false
                )
                recordDurableSnapshotBaseline(recovered)
            } else {
                loadedFromDiskIncidents = []
                loadedConflictsFromDisk = [:]
                persistedLinkedIssueByIncident = [:]
                persistedReplyIDsByIssue = [:]
                loadedCommentCursorsFromDisk = [:]
                loadedDiscoveryProgressFromDisk = [:]
            }
            historyUnavailable = false
            NSApp?.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
            if persistSynchronously() {
                hasUnsavedSessionChanges = false
                setStatusKey("Feedback history restored and merged with this session.", for: .historyLoad)
                return true
            }
            return false
        } catch {
            historyUnavailable = true
            setStatusKey("Feedback history could not be loaded. Your reports have not been overwritten.", for: .historyLoad)
            return false
        }
    }

    /// Async retry save used by UI buttons so saving never blocks the main actor on `flock` (H6-19, H7-12).
    func retrySaveAsync(completion: ((Bool) -> Void)? = nil) {
        if historyUnavailable {
            retryLoadHistoryAndMergeAsync(completion: completion)
            return
        }
        persistAsync(onSuccessStatusKey: "Feedback reminders saved.", completion: completion)
    }

    /// Retries persisting pending local changes synchronously (retained for unit tests).
    @discardableResult
    func retrySave() -> Bool {
        if historyUnavailable {
            return retryLoadHistoryAndMerge()
        }
        if persistSynchronously() {
            setStatusKey("Feedback reminders saved.", for: .historySave)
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

    /// Bounded, non-blocking termination flush so quitting while an async save is in flight OR while
    /// unsaved edits accumulated during an unreadable-history outage or mid-refresh waits cleanly or
    /// reports failure without waiting on stalled network requests or clobbering unreadable files (H9-30, H10-20, H11-07, H12-12).
    func flushPendingPersistenceForTermination(
        timeout: TimeInterval = 2.5,
        thawOnFinish: Bool = true,
        completion: @escaping (Bool) -> Void
    ) {
        // Freeze new refresh merges and cancel any suspended network task BEFORE checking pending
        // persistence so accepted replies/cursors persist immediately under the termination deadline (H11-07, H12-12).
        freezeForTermination()
        let finish: (Bool) -> Void = { [weak self] ok in
            if thawOnFinish {
                self?.thawAfterCancelledTermination()
            }
            completion(ok)
        }
        guard hasPendingTerminationPersistence else {
            finish(true)
            return
        }
        // R60 H-F07: If one or more newly opened reports are queued awaiting deferred follow-replies
        // preference resolution, wait boundedly for that read to resolve (draining & persisting
        // accepted IDs when enabled, or dropping them on opt-out) before completing quit!
        if !pendingRegistrationsAfterPrefResolution.isEmpty && deferDefaultsIO && !isFollowRepliesPrefResolved {
            let deadlineAt = Date().addingTimeInterval(max(0.05, timeout))
            var prefSettled = false
            let prefTimer = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard !prefSettled else { return }
                    prefSettled = true
                    _ = self
                    finish(false)
                }
            }
            followRepliesPrefResolutionWaiters.append { [weak self] in
                guard !prefSettled else { return }
                prefSettled = true
                prefTimer.cancel()
                guard let self else {
                    finish(false)
                    return
                }
                let remaining = max(0.05, deadlineAt.timeIntervalSinceNow)
                self.flushPendingPersistenceForTermination(
                    timeout: remaining,
                    thawOnFinish: thawOnFinish,
                    completion: completion
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: prefTimer)
            if !physicalFollowRepliesReadInFlight {
                refreshFollowRepliesPreferenceAsync(includeCaches: false)
            }
            return
        }
        let needsHistoryFlush = inFlightWriteCount > 0 || hasUnsavedSessionChanges || persistRevision != lastPersistedRevision
        let needsPrefWriteFlush = hasPendingFollowRepliesPrefWrite
        if !needsHistoryFlush && needsPrefWriteFlush {
            waitForPendingFollowRepliesPrefWriteAsync(timeout: timeout) { ok in
                finish(ok)
            }
            return
        }
        let combinedFinish: (Bool) -> Void = { [weak self] historyOK in
            guard let self else {
                finish(historyOK)
                return
            }
            guard needsPrefWriteFlush || self.hasPendingFollowRepliesPrefWrite else {
                finish(historyOK)
                return
            }
            self.waitForPendingFollowRepliesPrefWriteAsync(timeout: max(0.05, timeout * 0.5)) { prefOK in
                finish(historyOK && prefOK)
            }
        }
        if historyUnavailable {
            var settled = false
            let timer = DispatchWorkItem {
                guard !settled else { return }
                settled = true
                combinedFinish(false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: timer)
            retryLoadHistoryAndMergeAsync { ok in
                guard !settled else { return }
                settled = true
                timer.cancel()
                combinedFinish(ok)
            }
            return
        }
        if (hasUnsavedSessionChanges || persistRevision != lastPersistedRevision) && inFlightWriteCount == 0 {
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
        terminationFlushWaiters.append((id: waiterID, timer: timer, completion: combinedFinish))
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: timer)
    }

    private func finishPersistWriteTick() {
        inFlightWriteCount = max(0, inFlightWriteCount - 1)
        if inFlightWriteCount == 0 && !terminationFlushWaiters.isEmpty {
            let waiters = terminationFlushWaiters
            terminationFlushWaiters.removeAll()
            let succeeded = !hasUnsavedSessionChanges && persistRevision == lastPersistedRevision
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
        succeededRelinks: [UUID: PendingRelinkIntent] = [:],
        succeededUnlinks: [UUID: Int] = [:],
        resettingIncidentToDisk resetID: UUID? = nil
    ) {
        let onDiskIDs = Set(disk.reports.map(\.incident))
        let externallyRemoved = capturedLoadedFromDisk.subtracting(onDiskIDs)
        var filteredLocal = state
        if let resetID {
            filteredLocal.removeReportForRebase(incident: resetID)
        }
        for report in filteredLocal.reports {
            // Honor captured disk removals regardless of local link state unless the incident was
            // explicitly re-registered after `capturedRevision` (H9-27, H10-33).
            if externallyRemoved.contains(report.incident),
               (locallyRegisteredRevision[report.incident] ?? 0) <= capturedRevision {
                filteredLocal.removeReportForRebase(incident: report.incident)
            }
        }
        for (id, applied) in succeededResolutions {
            if pendingConflictResolutions[id] == applied {
                pendingConflictResolutions.removeValue(forKey: id)
            }
        }
        for (id, unlinkedNum) in succeededUnlinks {
            // R41 F-07: Retire a pending conditional unlink ONLY once a persisted transaction
            // including it has succeeded (and only if it was not superseded by a newer unlink).
            if pendingUnlinkedIssues[id] == unlinkedNum,
               disk.reports.first(where: { $0.incident == id })?.issue?.number != unlinkedNum {
                pendingUnlinkedIssues.removeValue(forKey: id)
            }
        }
        for (id, relink) in succeededRelinks {
            if pendingRelinkedIssues[id] == relink,
               disk.reports.first(where: { $0.incident == id })?.issue?.number == relink.issueNumber,
               !(disk.reports.first(where: { $0.incident == id })?.effectiveExcludedIssueNumbers.contains(relink.issueNumber) ?? false) {
                pendingRelinkedIssues.removeValue(forKey: id)
            }
        }
        filteredLocal.mergeRecoveredDiskHistory(
            disk,
            untrackedIncidents: pendingUntrackedIncidents,
            unlinkedIssues: pendingUnlinkedIssues,
            relinkedIssues: pendingRelinkedIssues.mapValues(\.issueNumber),
            loadedPrimariesFromDisk: persistedLinkedIssueByIncident,
            loadedConflictsFromDisk: loadedConflictsFromDisk,
            loadedCommentCursorsFromDisk: loadedCommentCursorsFromDisk,
            loadedDiscoveryProgressFromDisk: loadedDiscoveryProgressFromDisk,
            clearedUnlinkedConflicts: pendingClearedUnlinkedConflicts,
            clearedCommentCursors: pendingClearedCommentCursors,
            clearedDiscoveryProgress: pendingClearedDiscoveryProgress,
            compact: false
        )
        state = filteredLocal
        recordDurableSnapshotBaseline(disk)
        updateDockBadge()
    }

    private func updateDockBadge() {
        let label = unreadCount > 0 ? String(unreadCount) : nil
        NSApp?.dockTile.badgeLabel = label
        onDockBadgeUpdatedForTesting?(label)
    }

    /// Persists an immutable state snapshot on the serial background persistence worker so cross-process
    /// `flock` waits and whole-history encoding never block the UI thread; preserves newer in-memory
    /// mutations and unrelated unsaved reports across conflicts and stale completions (H7-12, H9-03, H9-27, H9-54).
    private func persistAsync(onSuccessStatusKey: String? = nil, completion: ((Bool) -> Void)? = nil) {
        if historyUnavailable {
            hasUnsavedSessionChanges = true
            setStatusKey("Unsaved changes in this session could not be written until feedback history is reloaded.", for: .historySave)
            completion?(false)
            return
        }
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let loadedPrimaries = persistedLinkedIssueByIncident
        let loadedConflicts = loadedConflictsFromDisk
        let loadedCommentCursors = loadedCommentCursorsFromDisk
        let loadedDiscoveryProgress = loadedDiscoveryProgressFromDisk
        let untrackedIDs = pendingUntrackedIncidents
        let unlinkedMap = pendingUnlinkedIssues
        let relinkedMap = pendingRelinkedIssues
        let relinkedIssueNumbers = relinkedMap.mapValues(\.issueNumber)
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        let clearedComments = pendingClearedCommentCursors
        let clearedDiscovery = pendingClearedDiscoveryProgress
        let capturedRevision = persistRevision
        let capturedIncidentRevs = incidentMutationRevision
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
                        unlinkedIssues: unlinkedMap,
                        relinkedIssues: relinkedIssueNumbers,
                        loadedPrimariesFromDisk: loadedPrimaries,
                        loadedConflictsFromDisk: loadedConflicts,
                        loadedCommentCursorsFromDisk: loadedCommentCursors,
                        loadedDiscoveryProgressFromDisk: loadedDiscoveryProgress,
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
                        // H22-48: Compare the failed write's resolution token AND per-incident
                        // mutation revision with live state before resetting `conflictID`; if the
                        // user already unlinked, replaced, or re-resolved `conflictID` while this
                        // write waited, preserve that newer local choice while rebasing onto disk!
                        let capturedRes = resolutions[conflictID]
                        let currentRes = self.pendingConflictResolutions[conflictID]
                        let incidentChangedLocally = (self.incidentMutationRevision[conflictID] ?? 0) > (capturedIncidentRevs[conflictID] ?? 0)
                        let hasNewerChoice = incidentChangedLocally || (currentRes != capturedRes)
                        if !hasNewerChoice {
                            self.pendingConflictResolutions.removeValue(forKey: conflictID)
                            self.rebaseLocalStateOntoDisk(
                                latestDisk,
                                capturedLoadedFromDisk: loadedIDs,
                                capturedRevision: capturedRevision,
                                resettingIncidentToDisk: conflictID
                            )
                            self.setStatusKey("Another window updated this Issue conflict. Review the latest link and choose again.", for: .historySave)
                        } else {
                            if let capturedRes, self.pendingConflictResolutions[conflictID] == capturedRes {
                                self.pendingConflictResolutions.removeValue(forKey: conflictID)
                            }
                            self.rebaseLocalStateOntoDisk(
                                latestDisk,
                                capturedLoadedFromDisk: loadedIDs,
                                capturedRevision: capturedRevision,
                                resettingIncidentToDisk: nil
                            )
                        }
                    } else {
                        let key = "Could not save feedback reminders. Keep this window open and try again."
                        self.setStatusKey(key, for: .historySave)
                        self.recordFailure(key: .historySave, stage: "follow-up-save", error: error, messageKey: key, recoveryTitle: "Retry Save")
                    }
                    completion?(false)
                    self.onPersistWriteCompletedForTesting?(false)
                case .success(let merged):
                    self.clearFailure(for: .historySave)
                    // Clear any stale save failure text even when an ordinary save succeeds without
                    // an explicit success message (H16-22).
                    self.clearStatus(for: .historySave)
                    if self.persistRevision == capturedRevision {
                        let durablyUntrackedIDs = self.pendingUntrackedIncidents
                        self.state = merged
                        self.recordDurableSnapshotBaseline(merged)
                        self.pendingUntrackedIncidents.removeAll()
                        // H29-14: Serialize acknowledgement of durably untracked direct registrations
                        // on `directRegistrationQueue`, keeping `suppressedDirectRegistrations` active
                        // until each marker file is confirmed removed!
                        let toAckSuppressed = durablyUntrackedIDs.union(self.suppressedDirectRegistrations)
                        if !toAckSuppressed.isEmpty {
                            self.acknowledgeSuppressedDirectRegistrationsAsync(toAckSuppressed)
                        }
                        self.pendingUnlinkedIssues.removeAll()
                        for (id, relink) in relinkedMap {
                            if self.pendingRelinkedIssues[id] == relink,
                               merged.reports.first(where: { $0.incident == id })?.issue?.number == relink.issueNumber,
                               !(merged.reports.first(where: { $0.incident == id })?.effectiveExcludedIssueNumbers.contains(relink.issueNumber) ?? false) {
                                self.pendingRelinkedIssues.removeValue(forKey: id)
                            }
                        }
                        self.pendingConflictResolutions.removeAll()
                        self.pendingClearedUnlinkedConflicts.removeAll()
                        self.pendingClearedCommentCursors.removeAll()
                        self.pendingClearedDiscoveryProgress.removeAll()
                        self.hasUnsavedSessionChanges = false
                        self.lastPersistedRevision = capturedRevision
                        if let onSuccessStatusKey { self.setStatusKey(onSuccessStatusKey, for: .historySave) }
                    } else {
                        // Newer session edits arrived while disk I/O was in flight: apply external removals
                        // against capture-time baseline BEFORE merging newer deltas so untracked reports
                        // from another instance are never resurrected (H9-27, H10-33, H26-15).
                        self.rebaseLocalStateOntoDisk(
                            merged,
                            capturedLoadedFromDisk: loadedIDs,
                            capturedRevision: capturedRevision,
                            succeededResolutions: resolutions,
                            succeededRelinks: relinkedMap,
                            succeededUnlinks: unlinkedMap
                        )
                        self.hasUnsavedSessionChanges = true
                        self.persistAsync(onSuccessStatusKey: onSuccessStatusKey)
                    }
                    self.updateDockBadge()
                    completion?(true)
                    self.onPersistWriteCompletedForTesting?(true)
                }
            }
        }
    }

    @discardableResult private func persistSynchronously() -> Bool {
        // Never replace an unreadable history with an empty state (H5-18).
        if historyUnavailable {
            hasUnsavedSessionChanges = true
            setStatusKey("Unsaved changes in this session could not be written until feedback history is reloaded.", for: .historySave)
            return false
        }
        let localSnapshot = state
        let loadedIDs = loadedFromDiskIncidents
        let loadedPrimaries = persistedLinkedIssueByIncident
        let loadedConflicts = loadedConflictsFromDisk
        let loadedCommentCursors = loadedCommentCursorsFromDisk
        let loadedDiscoveryProgress = loadedDiscoveryProgressFromDisk
        let untrackedIDs = pendingUntrackedIncidents
        let unlinkedMap = pendingUnlinkedIssues
        let relinkedMap = pendingRelinkedIssues
        let relinkedIssueNumbers = relinkedMap.mapValues(\.issueNumber)
        let resolutions = pendingConflictResolutions
        let clearedConflicts = pendingClearedUnlinkedConflicts
        let clearedComments = pendingClearedCommentCursors
        let clearedDiscovery = pendingClearedDiscoveryProgress
        let capturedRevision = persistRevision
        do {
            let merged = try persistenceQueue.sync {
                try FeedbackFollowUpState.updateAtomically(at: file) { disk in
                    try disk.mergeAtomicDelta(
                        from: localSnapshot,
                        loadedFromDisk: loadedIDs,
                        untracked: untrackedIDs,
                        unlinkedIssues: unlinkedMap,
                        relinkedIssues: relinkedIssueNumbers,
                        loadedPrimariesFromDisk: loadedPrimaries,
                        loadedConflictsFromDisk: loadedConflicts,
                        loadedCommentCursorsFromDisk: loadedCommentCursors,
                        loadedDiscoveryProgressFromDisk: loadedDiscoveryProgress,
                        conflictResolutions: resolutions,
                        clearedUnlinkedConflicts: clearedConflicts,
                        clearedCommentCursors: clearedComments,
                        clearedDiscoveryProgress: clearedDiscovery,
                        compact: false
                    )
                }
            }
            state = merged
            recordDurableSnapshotBaseline(merged)
            pendingUntrackedIncidents.removeAll()
            pendingUnlinkedIssues.removeAll()
            for (id, relink) in relinkedMap {
                if pendingRelinkedIssues[id] == relink,
                   merged.reports.first(where: { $0.incident == id })?.issue?.number == relink.issueNumber,
                   !(merged.reports.first(where: { $0.incident == id })?.effectiveExcludedIssueNumbers.contains(relink.issueNumber) ?? false) {
                    pendingRelinkedIssues.removeValue(forKey: id)
                }
            }
            pendingConflictResolutions.removeAll()
            pendingClearedUnlinkedConflicts.removeAll()
            pendingClearedCommentCursors.removeAll()
            pendingClearedDiscoveryProgress.removeAll()
        } catch FeedbackStateError.conflictChanged(let conflictID, let latestDisk) {
            hasUnsavedSessionChanges = true
            pendingConflictResolutions.removeValue(forKey: conflictID)
            rebaseLocalStateOntoDisk(
                latestDisk,
                capturedLoadedFromDisk: loadedIDs,
                capturedRevision: capturedRevision,
                resettingIncidentToDisk: conflictID
            )
            setStatusKey("Another window updated this Issue conflict. Review the latest link and choose again.", for: .historySave)
            return false
        } catch {
            hasUnsavedSessionChanges = true
            let key = "Could not save feedback reminders. Keep this window open and try again."
            setStatusKey(key, for: .historySave)
            recordFailure(key: .historySave, stage: "follow-up-save", error: error, messageKey: key, recoveryTitle: "Retry Save")
            return false
        }
        clearFailure(for: .historySave)
        hasUnsavedSessionChanges = false
        lastPersistedRevision = capturedRevision
        updateDockBadge()
        return true
    }

    /// Returns `false` if this exact `(incidentID, key)` was already deleted in My Feedback so
    /// startup restoration never reopens ANY previously deleted attachment draft even after a
    /// subsequent replacement upload was also deleted (H14-18, H22-53).
    func isAttachmentKeyStillValid(incidentID: UUID, key: String) -> Bool {
        !(deletedAttachmentKeys[incidentID]?.contains(key) ?? false)
    }

    @discardableResult
    func open(_ item: FeedbackUnreadReply) -> Bool {
        if state.activate(item, open: openURL, compact: false) {
            // Clear any stale failed-copy fallback and row-scoped open failure on success (H5-25, H9-50).
            dismissFailedCopyLink(forItemID: item.id)
            clearFailure(for: .replyOpen(item.id))
            clearStatus(for: .replyOpen(item.id))
            if focusedReplyID == item.id {
                focusedReplyID = nil
            }
            if failedNotificationAttemptByIssue[item.issue.number]?.targetID == item.id {
                failedNotificationAttemptByIssue.removeValue(forKey: item.issue.number)
                if failedNotificationAttemptByIssue.isEmpty {
                    clearFailure(for: .notificationDelivery)
                    clearStatus(for: .notificationDelivery)
                }
            }
            persistRevision &+= 1
            // H33-22: Keep the Dock badge aligned with the live in-memory unread count immediately
            // after activation even if background history persistence subsequently fails.
            updateDockBadge()
            persistAsync()
            // Only this activated comment is acknowledged. Dismissing a banner never calls this path.
            // Retire the notification when its recorded or live delivered owner is acknowledged
            // (preserving a newer owner across relaunches) or when no unread replies remain for
            // this Issue (H6-20, H22-57, H24-40, H27-17).
            let currentOwnerReplyID = activeNotificationOwnerByIssue[item.issue.number]?.replyID
                ?? deliveredNotificationOwnersProviderForTesting?()[item.issue.number]
            if currentOwnerReplyID == item.id {
                retireIssueNotification(issueNumber: item.issue.number)
            } else {
                retireIssueNotificationIfNoUnread(issueNumber: item.issue.number)
            }
            notifyNewReplies()
            return true
        } else {
            let key = "Could not open the reply. Try again or copy its link."
            setStatusKey(key, for: .replyOpen(item.id))
            recordFailure(
                key: .replyOpen(item.id),
                kind: .browser,
                stage: "follow-up-open-reply",
                error: nil,
                messageKey: key,
                recoveryTitle: "Try Again"
            )
            return false
        }
    }

    /// Opens an Issue URL (including over-limit Issues whose only sync route is GitHub) and surfaces
    /// a contextual `.browser` failure with Copy Link fallback bound to the exact `(incident, issueNumber)`
    /// while preserving the over-limit record (H12-21, H20-10).
    @discardableResult
    func openIssueURL(_ url: URL, forIncident incident: UUID? = nil) -> Bool {
        let issueNumber = FeedbackIssue.number(from: url)
        let itemKey: String
        if let incident, let issueNumber {
            itemKey = Self.issueCopyKey(incident: incident, issueNumber: issueNumber)
        } else if let incident {
            itemKey = "issue-\(incident.uuidString)"
        } else {
            itemKey = url.absoluteString
        }
        if openURL(url) {
            dismissFailedCopyLink(forItemID: itemKey)
            if let incident {
                retireIssueOpenRecovery(for: incident, keepingIssueNumber: nil)
            }
            return true
        }
        let key = "Could not open the Issue on GitHub. Copy the link to open it manually."
        if let incident {
            retireIssueOpenRecovery(for: incident, keepingIssueNumber: issueNumber)
            failedIssueOpenURLByIncident[incident] = url
            setStatusKey(key, for: .issueOpen(incident))
            recordFailure(
                key: .issueOpen(incident),
                kind: .browser,
                stage: "follow-up-open-issue",
                error: nil,
                messageKey: key,
                recoveryTitle: "Copy Link"
            )
        } else {
            setStatusKey(key, for: .copyReplyLink)
        }
        return false
    }

    /// H31-05: True while an explicit user manual-link request is in flight or deferred for
    /// `incident` so automatic discovery never silently supersedes the user's chosen Issue.
    private func hasPendingManualLinkIntent(for incident: UUID) -> Bool {
        activeLinkAttemptByIncident[incident] != nil
            || verifyingLinkIncidents.contains(incident)
            || deferredManualLinksDuringFreeze.contains(where: { $0.incident == incident })
    }

    /// Unified association helper for manual linking, fresh discovery, and resumed discovery so
    /// every path records the exact superseded unlinked conflict into `pendingClearedUnlinkedConflicts`
    /// and never resurrects an obsolete conflict when merging into disk (H12-10).
    /// Separates `bodyAlreadyVerified` (classified automatic matches) from `allowExcluded` / `manual`
    /// (explicit user relinking) so stale automatic discovery never undoes an explicit unlink or
    /// bypasses `excludedIssueOverflow` (Q27-07, H31-08).
    @discardableResult
    private func associateIssueForIncident(
        _ incident: UUID,
        candidates: [FeedbackIssue],
        bodyAlreadyVerified: Bool = false,
        allowExcluded: Bool = false
    ) throws -> Int? {
        let priorIssueNumber = state.reports.first(where: { $0.incident == incident })?.issue?.number
        let priorUnlinkedConflict = state.reports.first(where: { $0.incident == incident && $0.issue == nil })?.conflictingIssue?.number
        try state.associate(
            incident: incident,
            candidates: candidates,
            manual: allowExcluded,
            bodyAlreadyVerified: bodyAlreadyVerified,
            allowExcluded: allowExcluded,
            compact: false
        )
        let afterIssueNumber = state.reports.first(where: { $0.incident == incident })?.issue?.number
        if let afterIssueNumber, afterIssueNumber != priorIssueNumber {
            if let priorUnlinkedConflict {
                pendingClearedUnlinkedConflicts[incident] = priorUnlinkedConflict
            }
            // R41 F-07: Only cancel a pending conditional unlink when re-linking the SAME Issue;
            // keep an unsaved unlink of A alive until a persisted transaction applies it before joining B!
            if pendingUnlinkedIssues[incident] == afterIssueNumber {
                pendingUnlinkedIssues.removeValue(forKey: incident)
            }
            retireIssueOpenRecovery(for: incident, keepingIssueNumber: afterIssueNumber)
            // Retire stale manual-link & former-Issue comment-limit failures whenever this report
            // gains a new primary Issue (H15-18, H22-50).
            clearFailure(for: .manualLink(incident))
            clearStatus(for: .manualLink(incident))
            clearFailure(for: .commentSyncLimit(incident))
            clearStatus(for: .commentSyncLimit(incident))
            bumpIncidentMutationRevision(incident)
            persistRevision &+= 1
            if allowExcluded {
                let rev = incidentMutationRevision[incident] ?? persistRevision
                pendingRelinkedIssues[incident] = PendingRelinkIntent(issueNumber: afterIssueNumber, revision: rev)
            }
            return afterIssueNumber
        }
        return nil
    }

    func link(_ input: String, incident: UUID) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let number = FeedbackIssue.number(from: url) else {
            // Cancel/invalidate any in-flight or deferred manual lookup for this incident on invalid
            // input so an older lookup can never associate or overwrite this validation error (H20-07).
            invalidatePendingManualLink(for: incident)
            let key = "Paste a FluxMarkdown GitHub Issue link."
            setStatusKey(key, for: .manualLink(incident))
            recordFailure(
                key: .manualLink(incident),
                stage: "follow-up-manual-link-url",
                error: nil,
                messageKey: key,
                recoveryTitle: "Link Issue"
            )
            return
        }
        // H22-52: Supersede any prior in-flight verification and assign a fresh per-incident intent
        // generation BEFORE handling the frozen termination state so an older in-flight verification
        // finishing while frozen can NEVER replace a newer correction queued during quit!
        if !freezingMergesForTermination,
           let existing = activeLinkAttemptByIncident[incident],
           existing.number == number {
            return
        }
        if let existing = activeLinkAttemptByIncident.removeValue(forKey: incident) {
            existing.task.cancel()
        }
        verifyingLinkIncidents.remove(incident)
        deferredManualLinksDuringFreeze.removeAll { $0.incident == incident }
        linkAttemptSequence &+= 1
        let attemptGen = linkAttemptSequence
        let capturedMutationRev = incidentMutationRevision[incident] ?? 0
        latestLinkIntentGenByIncident[incident] = attemptGen
        if freezingMergesForTermination {
            deferredManualLinksDuringFreeze.append((incident: incident, input: input))
            return
        }
        verifyingLinkIncidents.insert(incident)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeLinkAttemptByIncident[incident]?.generation == attemptGen {
                    self.activeLinkAttemptByIncident.removeValue(forKey: incident)
                    self.verifyingLinkIncidents.remove(incident)
                }
            }
            let reportStillUnlinked: () -> Bool = {
                !self.pendingUntrackedIncidents.contains(incident)
                    && self.state.reports.contains(where: { $0.incident == incident && $0.issue == nil })
            }
            let isLatestAttempt: () -> Bool = {
                !Task.isCancelled
                    && self.activeLinkAttemptByIncident[incident]?.generation == attemptGen
                    && self.latestLinkIntentGenByIncident[incident] == attemptGen
                    && (self.incidentMutationRevision[incident] ?? 0) == capturedMutationRev
            }
            do {
                let data = try await self.github.fetch("issues/\(number)")
                guard isLatestAttempt(), reportStillUnlinked() else {
                    return
                }
                if self.freezingMergesForTermination {
                    self.deferredManualLinksDuringFreeze.removeAll { $0.incident == incident }
                    self.deferredManualLinksDuringFreeze.append((incident: incident, input: input))
                    return
                }
                guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      raw["pull_request"] == nil,
                      let issue = Self.issue(raw),
                      issue.number == number else {
                    throw FeedbackStateError.association
                }
                if let htmlURLString = raw["html_url"] as? String {
                    guard let htmlURL = URL(string: htmlURLString),
                          FeedbackIssue.number(from: htmlURL) == number else {
                        throw FeedbackStateError.association
                    }
                }
                guard isLatestAttempt(), reportStillUnlinked() else {
                    return
                }
                _ = try self.associateIssueForIncident(incident, candidates: [issue], bodyAlreadyVerified: true, allowExcluded: true)
                self.clearFailure(for: .manualLink(incident))
                self.persistAsync { [weak self] saved in
                    guard let self, saved else { return }
                    if self.persistedLinkedIssueByIncident[incident] == issue.number,
                       self.state.reports.first(where: { $0.incident == incident })?.issue?.number == issue.number {
                        let client = self.attachmentClientProvider()
                        Task {
                            await FeedbackAttachmentCoordinator.shared.associate(incident: incident, issue: issue.number, client: client)
                        }
                    }
                }
                self.refresh(force: true)
            } catch is CancellationError {
                return
            } catch let error as FeedbackGitHubError {
                guard !Task.isCancelled,
                      self.activeLinkAttemptByIncident[incident]?.generation == attemptGen,
                      reportStillUnlinked() else {
                    if !reportStillUnlinked() {
                        self.clearFailure(for: .manualLink(incident))
                        self.clearStatus(for: .manualLink(incident))
                    }
                    return
                }
                let key: String
                let args: [String]
                switch error {
                case .rateLimited(let until):
                    // H29-17: Never promise automatic reply-sync resumption for a manual link that
                    // will not be queued; surface the available retry time and required Link Issue action!
                    key = Self.manualLinkRateLimitMessageKey
                    args = [Self.formattedRateLimitTime(until)]
                default:
                    key = "Could not verify this Issue. Check the link and try again."
                    args = []
                }
                self.setStatusKey(key, args: args, for: .manualLink(incident))
                self.recordFailure(
                    key: .manualLink(incident),
                    stage: "follow-up-manual-link",
                    error: error,
                    messageKey: key,
                    messageArgs: args,
                    recoveryTitle: "Link Issue"
                )
            } catch {
                guard !Task.isCancelled,
                      self.activeLinkAttemptByIncident[incident]?.generation == attemptGen,
                      reportStillUnlinked() else {
                    if !reportStillUnlinked() {
                        self.clearFailure(for: .manualLink(incident))
                        self.clearStatus(for: .manualLink(incident))
                    }
                    return
                }
                let key = "Could not verify this Issue. Check the link and try again."
                self.setStatusKey(key, for: .manualLink(incident))
                self.recordFailure(
                    key: .manualLink(incident),
                    stage: "follow-up-manual-link",
                    error: error,
                    messageKey: key,
                    recoveryTitle: "Link Issue"
                )
            }
        }
        activeLinkAttemptByIncident[incident] = (generation: attemptGen, number: number, task: task)
    }

    /// Hydrates a large sidecar document draft off `@MainActor` on `attachmentIOQueue` (isolated
    /// from history writes, H22-58), scoped to `(incidentID, expectedKey)` so deleting an unrelated
    /// job B never silently cancels A's review (H8-20, H9-34, H10-42, H20-11, H20-16, H22-54).
    func reviewAttachmentJobWithOutcome(
        _ job: FeedbackAttachmentJob,
        completion: ((AttachmentReviewOutcome) -> Void)? = nil
    ) {
        guard !attachmentRootUnavailable else {
            reloadAttachmentJobs()
            completion?(.readFailed)
            return
        }
        let expectedKey = job.key
        let incidentID = job.incident.id
        let target = AttachmentJobTarget(incidentID: incidentID, key: expectedKey)
        let deletingKey = Self.attachmentDeletingKey(incidentID: incidentID, key: expectedKey)
        // H24-24: Block starting a review while this exact `(incidentID, expectedKey)` is actively
        // being deleted or has already been confirmed deleted.
        guard !deletingAttachmentKeys.contains(deletingKey),
              !confirmedDeletedTargets.contains(target) else {
            completion?(.superseded)
            return
        }
        // H34-12: Coalesce duplicate Review clicks on the same `(incidentID, expectedKey)` while
        // an attempt is already in flight instead of queuing redundant file reads.
        if activeReviewTokenByTarget[target] != nil {
            if let completion {
                pendingReviewCompletionsByTarget[target, default: []].append(completion)
            }
            return
        }
        let maxPhysicalReads = max(1, maxConcurrentAttachmentReviewReadsForTesting ?? defaultMaxConcurrentAttachmentReviewReads)
        guard reviewSharedState.tryAcquirePhysicalSlot(maxConcurrent: maxPhysicalReads) else {
            let busyError = NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))
            let key = "Could not read this attachment for review. Retry or refresh the attachment list."
            setStatusKey(key, for: .attachmentReview(incidentID, expectedKey))
            recordFailure(
                key: .attachmentReview(incidentID, expectedKey),
                stage: "attachment-review",
                error: busyError,
                messageKey: key,
                recoveryTitle: "Retry Review"
            )
            completion?(.readFailed)
            return
        }
        reviewSequence &+= 1
        let capturedReviewSeq = reviewSequence
        let capturedTargetInvalidation = invalidatedReviewVersionByTarget[target] ?? 0
        let reviewStartSuccessfulScanGen = completedSuccessfulAttachmentScanGeneration
        let wasListedAtReviewStart = self.attachmentJobs.contains(where: { $0.incident.id == incidentID })
        activeReviewTokenByTarget[target] = capturedReviewSeq
        reviewingAttachmentKeys.insert(deletingKey)
        if let completion {
            pendingReviewCompletionsByTarget[target, default: []].append(completion)
        }
        let sharedState = reviewSharedState
        sharedState.setActiveToken(capturedReviewSeq, invalidationVersion: capturedTargetInvalidation, for: target)

        let timeoutSeconds = max(0.05, attachmentReviewTimeoutForTesting ?? defaultAttachmentReviewTimeout)
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.activeReviewTokenByTarget[target] == capturedReviewSeq,
                      (self.invalidatedReviewVersionByTarget[target] ?? 0) == capturedTargetInvalidation else {
                    return
                }
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                let key = "Could not read this attachment for review. Retry or refresh the attachment list."
                self.setStatusKey(key, for: .attachmentReview(incidentID, expectedKey))
                self.recordFailure(
                    key: .attachmentReview(incidentID, expectedKey),
                    stage: "attachment-review",
                    error: timeoutErr,
                    messageKey: key,
                    recoveryTitle: "Retry Review"
                )
                self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .readFailed)
            }
        }
        activeReviewWatchdogByTarget[target] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)

        let hydrator = attachmentDraftHydrator
        let loader = attachmentMetadataLoaderForTesting ?? { try FeedbackAttachmentJob.loadMetadataIfPresent($0) }
        attachmentReviewQueue.async { [weak self] in
            defer { sharedState.releasePhysicalSlot() }
            guard sharedState.isCurrent(target: target, token: capturedReviewSeq, invalidationVersion: capturedTargetInvalidation) else {
                return
            }
            let metaResult = Result { try loader(incidentID) }
            guard sharedState.isCurrent(target: target, token: capturedReviewSeq, invalidationVersion: capturedTargetInvalidation) else {
                return
            }
            let hydratedDraft: IncidentDraft?
            var postMetaReadError: Error? = nil
            var changedDuringHydration = false
            if case .success(let liveMeta?) = metaResult, liveMeta.key == expectedKey {
                // Hydrate the freshly loaded `liveMeta` (not the possibly stale list row `job`) (H10-42).
                let candidateDraft = hydrator(liveMeta)
                guard sharedState.isCurrent(target: target, token: capturedReviewSeq, invalidationVersion: capturedTargetInvalidation) else {
                    return
                }
                let postMetaResult = Result { try loader(incidentID) }
                switch postMetaResult {
                case .failure(let err):
                    hydratedDraft = nil
                    postMetaReadError = err
                case .success(let postMeta):
                    if let postMeta,
                       postMeta.key == liveMeta.key,
                       postMeta.effectiveRevision == liveMeta.effectiveRevision,
                       postMeta.fingerprint == liveMeta.fingerprint,
                       postMeta.zipSHA256 == liveMeta.zipSHA256,
                       postMeta.notes == liveMeta.notes,
                       postMeta.includeDiagnostics == liveMeta.includeDiagnostics,
                       postMeta.sharePublic == liveMeta.sharePublic {
                        hydratedDraft = candidateDraft
                    } else {
                        hydratedDraft = nil
                        changedDuringHydration = true
                    }
                }
            } else {
                hydratedDraft = nil
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.activeReviewTokenByTarget[target] == capturedReviewSeq,
                      (self.invalidatedReviewVersionByTarget[target] ?? 0) == capturedTargetInvalidation else {
                    return
                }
                if let readError = postMetaReadError {
                    let key = "Could not read this attachment for review. Retry or refresh the attachment list."
                    self.setStatusKey(key, for: .attachmentReview(incidentID, expectedKey))
                    self.recordFailure(
                        key: .attachmentReview(incidentID, expectedKey),
                        stage: "attachment-review",
                        error: readError,
                        messageKey: key,
                        recoveryTitle: "Retry Review"
                    )
                    self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .readFailed)
                    return
                }
                switch metaResult {
                case .failure(let error):
                    let key = "Could not read this attachment for review. Retry or refresh the attachment list."
                    self.setStatusKey(key, for: .attachmentReview(incidentID, expectedKey))
                    self.recordFailure(
                        key: .attachmentReview(incidentID, expectedKey),
                        stage: "attachment-review",
                        error: error,
                        messageKey: key,
                        recoveryTitle: "Retry Review"
                    )
                    self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .readFailed)
                case .success(let liveMeta):
                    guard !changedDuringHydration,
                          let liveMeta,
                          liveMeta.key == expectedKey,
                          !(self.deletedAttachmentKeys[incidentID]?.contains(expectedKey) ?? false) else {
                        self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                        self.setStatusKey("Attachment changed since review. Refreshing attachment list.")
                        self.reloadAttachmentJobs()
                        self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .changedOrRemoved)
                        return
                    }
                    if let listed = self.attachmentJobs.first(where: { $0.incident.id == incidentID }) {
                        let sameKeyAndIdentity = listed.key == expectedKey
                            && listed.effectiveRevision == liveMeta.effectiveRevision
                            && listed.fingerprint == liveMeta.fingerprint
                            && listed.zipSHA256 == liveMeta.zipSHA256
                            && listed.notes == liveMeta.notes
                            && listed.includeDiagnostics == liveMeta.includeDiagnostics
                            && listed.sharePublic == liveMeta.sharePublic
                        if listed.key != expectedKey || (self.completedSuccessfulAttachmentScanGeneration > reviewStartSuccessfulScanGen && !sameKeyAndIdentity) {
                            self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                            self.setStatusKey("Attachment changed since review. Refreshing attachment list.")
                            self.reloadAttachmentJobs()
                            self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .changedOrRemoved)
                            return
                        }
                    } else if wasListedAtReviewStart && self.completedSuccessfulAttachmentScanGeneration > reviewStartSuccessfulScanGen {
                        // H-12: A newer successful attachment scan completed while Review was in
                        // flight and confirmed this previously listed attachment is no longer present!
                        self.clearFailure(for: .attachmentReview(incidentID, expectedKey))
                        self.setStatusKey("Attachment changed since review. Refreshing attachment list.")
                        self.reloadAttachmentJobs()
                        self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .changedOrRemoved)
                        return
                    }
                    guard let draft = hydratedDraft else {
                        self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .changedOrRemoved)
                        return
                    }
                    // H24-24: Recheck active/completed deletion immediately before presentation.
                    guard !self.deletingAttachmentKeys.contains(deletingKey),
                          !self.confirmedDeletedTargets.contains(target) else {
                        self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .superseded)
                        return
                    }
                    let reviewOpKey = FollowUpOperationKey.attachmentReview(incidentID, expectedKey)
                    self.clearFailure(for: reviewOpKey)
                    self.clearStatus(for: reviewOpKey)
                    self.showReviewedDraftHandler(draft)
                    self.settleActiveReview(for: target, expectedToken: capturedReviewSeq, outcome: .opened)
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
        guard !attachmentRootUnavailable else {
            reloadAttachmentJobs()
            return
        }
        let client = attachmentClientProvider()
        let expectedKey = job.key
        let incidentID = job.incident.id
        let target = AttachmentJobTarget(incidentID: incidentID, key: expectedKey)
        let deletingKey = Self.attachmentDeletingKey(incidentID: incidentID, key: expectedKey)
        // H22-55: Coalesce duplicate clicks per `(incident, expectedKey)` while pending, and keep
        // confirmed terminal deletions immutable so a repeated Delete can never replace a
        // confirmed result with an inconclusive `.notFound` failure!
        guard !deletingAttachmentKeys.contains(deletingKey),
              !confirmedDeletedTargets.contains(target) else {
            return
        }
        deletingAttachmentKeys.insert(deletingKey)
        deleteSequenceByTarget[target, default: 0] &+= 1
        let capturedDeleteSeq = deleteSequenceByTarget[target]!
        let opKey = FollowUpOperationKey.attachmentDelete(incidentID, expectedKey)
        // H22-54, H34-12: Invalidate ONLY reviews targeting this exact `(incidentID, expectedKey)`,
        // never an unrelated job A's review, syncing the thread-safe invalidation version and
        // settling any active review for this target as `.superseded` immediately.
        invalidatedReviewVersionByTarget[target, default: 0] &+= 1
        let updatedInv = invalidatedReviewVersionByTarget[target]!
        reviewSharedState.setInvalidationVersion(updatedInv, for: target)
        if let activeToken = activeReviewTokenByTarget[target] {
            settleActiveReview(for: target, expectedToken: activeToken, outcome: .superseded)
        }
        let revoker = revokeAttachmentProviderForTesting
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.deletingAttachmentKeys.remove(deletingKey) }
            do {
                // Pass the exact displayed job key so a stale My Feedback row never deletes a replacement job (H05, H9-31, H9-32).
                let outcome: FeedbackAttachmentRevokeOutcome
                if let revoker {
                    outcome = try await revoker(incidentID, expectedKey, client)
                } else {
                    outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                        incident: incidentID,
                        expectedKey: expectedKey,
                        client: client
                    )
                }
                guard self.deleteSequenceByTarget[target] == capturedDeleteSeq,
                      !self.confirmedDeletedTargets.contains(target) else {
                    return
                }
                self.clearFailure(for: opKey)
                switch outcome {
                case .localDiscarded:
                    self.deletedAttachmentKeys[incidentID, default: []].insert(expectedKey)
                    self.confirmedDeletedTargets.insert(target)
                    ErrorFeedback.invalidateAttachmentReceipt(for: incidentID, deletedKey: expectedKey)
                    self.setStatusKey("Local attachment draft discarded.", for: opKey)
                case .notFound:
                    // Missing local record proves only local absence; never claim local draft
                    // discarded or erase the warning across rescans (H18-11). Bind the recovery
                    // action explicitly to `.refreshAttachments` so Refresh NEVER invokes revoke (H19-01).
                    let key = "Local attachment record was already missing. Remote upload status could not be confirmed."
                    self.setStatusKey(key, for: opKey)
                    self.recordFailure(
                        key: opKey,
                        stage: "attachment-delete",
                        error: nil,
                        messageKey: key,
                        recoveryTitle: "Refresh Attachments",
                        primaryAction: .refreshAttachments
                    )
                case .keyMismatch:
                    // Distinct from absent/read-error without blocking `@MainActor` on extra disk I/O (H9-32).
                    self.setStatusKey("Attachment changed since review. Review the updated attachment before deleting.")
                case .serverRevoked:
                    self.deletedAttachmentKeys[incidentID, default: []].insert(expectedKey)
                    self.confirmedDeletedTargets.insert(target)
                    ErrorFeedback.invalidateAttachmentReceipt(for: incidentID, deletedKey: expectedKey)
                    self.setStatusKey("Uploaded attachment deleted.", for: opKey)
                case .absentOnServerDiscarded:
                    self.deletedAttachmentKeys[incidentID, default: []].insert(expectedKey)
                    self.confirmedDeletedTargets.insert(target)
                    ErrorFeedback.invalidateAttachmentReceipt(for: incidentID, deletedKey: expectedKey)
                    self.setStatusKey("No server upload was found; local draft removed.", for: opKey)
                case .recoveredValid:
                    self.setStatusKey("Attachment record is readable again. Review and click Delete Uploaded Attachment to remove it.", for: opKey)
                case .pendingConfirmation:
                    let key = "Deletion pending confirmation. Keep this entry and retry Delete shortly."
                    self.setStatusKey(key, for: opKey)
                    self.recordFailure(key: opKey, stage: "attachment-delete", error: nil, messageKey: key, recoveryTitle: "Delete", primaryAction: .retryDeleteAttachment)
                }
                self.reloadAttachmentJobs(explicitRefresh: false)
            } catch {
                guard self.deleteSequenceByTarget[target] == capturedDeleteSeq,
                      !self.confirmedDeletedTargets.contains(target) else {
                    return
                }
                let key = "Could not delete attachment. Keep this window and retry."
                self.setStatusKey(key, for: opKey)
                self.recordFailure(key: opKey, stage: "attachment-delete", error: error, messageKey: key, recoveryTitle: "Delete", primaryAction: .retryDeleteAttachment)
            }
        }
    }

    /// Unified typed dispatcher for row-level attachment delete failures so "Refresh Attachments"
    /// rescans without ever calling `revoke` and `attachmentRootUnavailable` stays authoritative (H19-01, H20-16).
    func performAttachmentDeleteFailureAction(_ failure: FollowUpFailure, job: FeedbackAttachmentJob) {
        guard !attachmentRootUnavailable else {
            reloadAttachmentJobs()
            return
        }
        switch failure.primaryAction {
        case .refreshAttachments:
            reloadAttachmentJobs()
        case .retryDeleteAttachment, .defaultForKey:
            deleteAttachmentJob(job)
        case .openLinkedIssue, .openGitHubIssuesPage:
            performBannerPrimaryAction(for: failure)
        }
    }

    private static let copyLinkFailedMessageKey = "Could not copy the link. Select it below to copy manually."

    func copyReplyLink(_ url: URL, forItemID itemID: String? = nil, writer: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) -> Bool {
        let key = itemID ?? url.absoluteString
        let opKey = FollowUpOperationKey.copyLink(key)
        if writer(url.absoluteString) {
            failedCopyLinks.removeValue(forKey: key)
            clearFailure(for: opKey)
            clearStatus(for: opKey)
            if key == Self.githubIssuesListLinkKey {
                // Retire the Issues-list browser guidance banner once the user copied the link so
                // instructions never point at a removed selectable link field (H19-18).
                clearFailure(for: .githubIssuesListOpen)
                clearStatus(for: .githubIssuesListOpen)
            }
            if failedCopyLinks.isEmpty {
                clearStatus(for: .copyReplyLink)
            }
            return true
        }
        failedCopyLinks[key] = url
        setStatusKey(Self.copyLinkFailedMessageKey, for: opKey)
        // Capture a row-keyed `.copy` incident (with zero URL/path in diagnostics) so the user
        // has Retry, Report, Review, and Dismiss right beside the selectable fallback text (H15-17).
        recordFailure(
            key: opKey,
            kind: .copy,
            stage: "follow-up-copy-link",
            error: nil,
            messageKey: Self.copyLinkFailedMessageKey,
            recoveryTitle: "Copy Link"
        )
        return false
    }

    func dismissFailedCopyLink(forItemID key: String) {
        let opKey = FollowUpOperationKey.copyLink(key)
        failedCopyLinks.removeValue(forKey: key)
        clearFailure(for: opKey)
        clearStatus(for: opKey)
        if key == Self.githubIssuesListLinkKey {
            clearFailure(for: .githubIssuesListOpen)
            clearStatus(for: .githubIssuesListOpen)
        }
        if failedCopyLinks.isEmpty {
            clearStatus(for: .copyReplyLink)
        }
    }

    private nonisolated static let smallerPerPageLadder: [Int] = [100, 25, 10, 5, 2, 1]

    private nonisolated static func nextSmallerPerPage(after current: Int) -> Int? {
        smallerPerPageLadder.first(where: { $0 < current })
    }

    func refresh(force: Bool = false) {
        guard !freezingMergesForTermination else { return }
        if deferDefaultsIO {
            if !isFollowRepliesPrefResolved {
                // R59 H-F03: Keep polling paused until the authoritative preference read (or
                // explicit local choice) settles so a saved opt-out never polls GitHub on cold launch.
                pendingRefreshAfterPrefResolution = true
                if force { pendingForcedRefreshAfterPrefResolution = true }
                refreshFollowRepliesPreferenceAsync(includeCaches: true)
                return
            }
            refreshFollowRepliesPreferenceAsync()
        }
        if !effectiveEnabled {
            consumePendingDirectRegistrations()
            return
        }
        if isLoadingInitialHistory {
            pendingRefreshAfterInitialLoad = true
            if force { pendingForcedRefreshAfterInitialLoad = true }
            return
        }
        pendingRefreshAfterDirectDrain = true
        if force { pendingForcedRefreshAfterDirectDrain = true }
        consumePendingDirectRegistrations()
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
                    let needsPostSync = self.pendingForcedRefresh || self.pendingFollowUpRefreshAfterCurrentSync
                    let forcePostSync = self.pendingForcedRefresh
                    self.pendingForcedRefresh = false
                    self.pendingFollowUpRefreshAfterCurrentSync = false
                    if needsPostSync && self.effectiveEnabled && !self.freezingMergesForTermination && !self.state.reports.isEmpty {
                        self.refresh(force: forcePostSync)
                    }
                }
            }
            guard await self.github.canStartRefresh(force: force) else {
                guard self.effectiveEnabled, self.syncGeneration == generation, !self.freezingMergesForTermination, !Task.isCancelled else { return }
                if let until = await self.github.activeRateLimitUntil(), until > self.now() {
                    guard self.effectiveEnabled, self.syncGeneration == generation, !self.freezingMergesForTermination, !Task.isCancelled else { return }
                    self.rateLimitedUntil = until
                    self.presentRateLimitedSyncStatus(until: until)
                }
                return
            }
            self.rateLimitedUntil = nil
            // Retire any expired rate-limit status and banner once sync is allowed to resume so
            // mid-sync language switches never format a stale `%@` placeholder (H21-18).
            if self.statusMessageKey == Self.rateLimitStatusMessageKey {
                self.clearStatus(for: .replySync)
            }
            if self.scopedFailures[.replySync]?.messageKey == Self.rateLimitStatusMessageKey {
                self.clearFailure(for: .replySync)
            }
            guard self.effectiveEnabled, self.syncGeneration == generation, !self.freezingMergesForTermination, !Task.isCancelled else { return }
            await self.github.reserveRefreshAttempt()

            let canContinue: @Sendable () async -> Bool = { [weak self] in
                guard let self else { return false }
                return await MainActor.run {
                    self.effectiveEnabled && self.syncGeneration == generation && !self.freezingMergesForTermination && !Task.isCancelled
                }
            }

            let issueBoundaryKey: @Sendable ([String: Any]) -> String? = { row in
                guard let num = Self.decodeExactPositiveInt(row["number"]) else { return nil }
                return "\(num)|\(row["updated_at"] as? String ?? "")"
            }
            let issuePageFingerprint: @Sendable ([[String: Any]]) -> String = { rows in
                rows.map { row in
                    let num = Self.decodeExactPositiveInt(row["number"]).map(String.init) ?? "invalid-num"
                    let updated = (row["updated_at"] as? String) ?? "invalid-updated"
                    let isPR = (row["pull_request"] != nil) ? "1" : "0"
                    let valid = (Self.issue(row) != nil) ? "v" : "x"
                    let markers: String
                    if let body = row["body"] as? String {
                        markers = Self.extractIncidentMarkers(from: body).map(\.uuidString).sorted().joined(separator: ",")
                    } else if row["body"] == nil || row["body"] is NSNull {
                        markers = "nil-body"
                    } else {
                        markers = "invalid-body"
                    }
                    return "\(num)|\(updated)|\(isPR)|\(valid)|\(markers)"
                }.joined(separator: "\n")
            }
            let commentBoundaryKey: @Sendable ([String: Any]) -> String? = { row in
                guard let id = Self.decodeExactPositiveInt64(row["id"]) else { return nil }
                return String(id)
            }

            var rateLimited = false
            var anyError = false
            var lastSyncError: Error? = nil
            var anySuccess = false
            var anyHasMorePages = false
            var skippedOverLimitCount = 0
            var skippedOverLimitDiscoveryCount = 0
            var skippedOverflowDiscoveryCount = 0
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
            // batch matching (H9-54), immediate durable commit before attachment association (H9-28),
            // and fair round-robin cursor retention across repeated rate limits (H14-22).
            @MainActor
            func runDiscoveryPhase() async -> [UUID] {
                var discoveredIncidents: [UUID] = []
                // H31-08 & H33-23: Exclude reports whose >64 unlink exclusions disabled automatic
                // discovery and count them separately as manual-link-required so Check Now never
                // claims "Replies checked" when no report was eligible for automatic polling.
                skippedOverflowDiscoveryCount += self.state.reports.filter {
                    $0.issue == nil && $0.isAutomaticDiscoveryDisabledByExclusionOverflow
                }.count
                let pendingUnlinked = self.state.reports.filter {
                    $0.issue == nil && !$0.isAutomaticDiscoveryDisabledByExclusionOverflow
                }
                skippedOverLimitDiscoveryCount += pendingUnlinked.filter { $0.discoveryProgress?.overLimit == true }.count
                var resumingReports = pendingUnlinked.filter {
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

                let startWithResuming: Bool
                if let cursorID = self.nextDiscoveryIncidentCursorID,
                   let resumeIdx = resumingReports.firstIndex(where: { $0.incident == cursorID }) {
                    resumingReports = Array(resumingReports[resumeIdx...]) + Array(resumingReports[..<resumeIdx])
                    startWithResuming = true
                } else {
                    startWithResuming = false
                    if let cursorID = self.nextDiscoveryIncidentCursorID,
                       let bucketIdx = freshBuckets.firstIndex(where: { $0.contains(where: { $0.incident == cursorID }) }) {
                        freshBuckets = Array(freshBuckets[bucketIdx...]) + Array(freshBuckets[..<bucketIdx])
                    }
                }

                @MainActor
                func applyMatchedBatch(
                    rows: [[String: Any]],
                    targetIncidents: Set<UUID>,
                    allowAssociateOnComplete: Bool
                ) async -> (matchesByIncident: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool, newlyLinked: [(UUID, Int)]) {
                    let excludedByIncident: [UUID: Set<Int>] = Dictionary(
                        uniqueKeysWithValues: self.state.reports.compactMap { report -> (UUID, Set<Int>)? in
                            let ex = report.effectiveExcludedIssueNumbers
                            guard targetIncidents.contains(report.incident), !ex.isEmpty else { return nil }
                            return (report.incident, ex)
                        }
                    )
                    let classified: (matches: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool) = await withCheckedContinuation { cont in
                        self.decodingQueue.async {
                            let result = Self.classifyDiscoveryRows(
                                rows,
                                pendingIncidents: targetIncidents,
                                excludedIssuesByIncident: excludedByIncident
                            )
                            cont.resume(returning: result)
                        }
                    }
                    // Recheck cancellation, generation, and enablement IMMEDIATELY after background classification
                    // so disabling reply checks mid-classification never mutates live state or starts links (H10-32).
                    guard await canContinue() else {
                        return ([:], [], false, [])
                    }
                    var newlyLinked: [(UUID, Int)] = []
                    if allowAssociateOnComplete {
                        for incident in targetIncidents where !classified.ambiguous.contains(incident) {
                            // H31-05: Defer automatic association whenever the user has an in-flight
                            // or deferred manual Link Issue verification for this incident.
                            guard !self.hasPendingManualLinkIntent(for: incident) else { continue }
                            guard let matches = classified.matches[incident], matches.count == 1 else { continue }
                            if let linkedNum = try? self.associateIssueForIncident(incident, candidates: matches, bodyAlreadyVerified: true, allowExcluded: false) {
                                newlyLinked.append((incident, linkedNum))
                            }
                        }
                    }
                    return (classified.matches, classified.ambiguous, classified.hasMalformed, newlyLinked)
                }

                func fetchDiscoveryPagesWithDriftAndSizeRetry(
                    sinceISO: String,
                    initialStartPage: Int,
                    initialPerPage: Int,
                    maxPages: Int,
                    totalPageCap: Int? = nil,
                    emitPartialOnRateLimit: Bool = false
                ) async throws -> (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?, effectivePerPage: Int, restarted: Bool, hitRateLimitPartial: Bool) {
                    var currentStart = initialStartPage
                    var currentPerPage = initialPerPage
                    var restarted = false
                    var driftRetries = 0
                    let maxDriftRetries = 2
                    while true {
                        // H29-16: Clamp each page request strictly to the remaining total discovery
                        // page budget so a resumed scan starting near `maxTotalDiscoveryPages` never
                        // fetches or auto-links pages past the configured limit!
                        let effectiveMaxPages: Int
                        let cap = totalPageCap ?? maxTotalDiscoveryPages
                        let remaining = cap - currentStart + 1
                        guard remaining >= 1 else {
                            return ([], true, currentStart, nil, currentPerPage, restarted, false)
                        }
                        effectiveMaxPages = min(maxPages, remaining)
                        do {
                            let res = try await self.github.pages(
                                "issues?state=all&sort=updated&direction=desc&since=\(sinceISO)",
                                startPage: currentStart,
                                maxPages: effectiveMaxPages,
                                perPage: currentPerPage,
                                boundaryKey: issueBoundaryKey,
                                pageFingerprint: issuePageFingerprint,
                                emitPartialOnRateLimit: emitPartialOnRateLimit,
                                shouldContinue: canContinue
                            )
                            return (res.items, res.hasMore, res.nextPage, res.lastPageLastRow, currentPerPage, restarted, false)
                        } catch let partial as FeedbackGitHubClient.RateLimitedWithVerifiedPrefix {
                            // H22-56: Surface verified prefix pages collected before throttling so
                            // callers persist progress and rotate fairly to sibling reports!
                            return (partial.items, true, partial.nextPage, partial.lastPageLastRow, currentPerPage, restarted, true)
                        } catch FeedbackGitHubError.pageBoundaryDrifted {
                            driftRetries += 1
                            guard driftRetries <= maxDriftRetries else {
                                throw FeedbackGitHubError.pageBoundaryDrifted
                            }
                            currentStart = 1
                            restarted = true
                        } catch FeedbackGitHubError.responseTooLarge {
                            guard let smaller = Self.nextSmallerPerPage(after: currentPerPage) else {
                                throw FeedbackGitHubError.responseTooLarge
                            }
                            currentPerPage = smaller
                            currentStart = 1
                            restarted = true
                        }
                    }
                }

                // 1A: Process fresh buckets (rotated from fair discovery cursor).
                @MainActor
                func runFreshBuckets() async {
                    for (bucketIdx, bucket) in freshBuckets.enumerated() {
                        guard !rateLimited else { break }
                        guard await canContinue() else { break }
                        guard let bucketOldest = bucket.map(\.date).min() else { continue }
                        let nextCursorID: UUID? = (bucketIdx + 1 < freshBuckets.count)
                            ? freshBuckets[bucketIdx + 1].first?.incident
                            : (resumingReports.first?.incident ?? freshBuckets.first?.first?.incident)
                        let since = ISO8601DateFormatter().string(from: bucketOldest.addingTimeInterval(-300))
                        do {
                    let pageResult = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                        sinceISO: since,
                        initialStartPage: 1,
                        initialPerPage: 100,
                        maxPages: discoveryMaxPages,
                        emitPartialOnRateLimit: true
                    )
                    guard await canContinue() else { break }
                    let bucketIDs = Set(bucket.map(\.incident))
                    if pageResult.hitRateLimitPartial {
                        // H22-56: Checkpoint verified discovery prefix pages and rotate cursor to
                        // the next pending bucket/report so sibling reports are never starved!
                        let partialApplied = await applyMatchedBatch(
                            rows: pageResult.items,
                            targetIncidents: bucketIDs,
                            allowAssociateOnComplete: false
                        )
                        guard await canContinue() else { break }
                        let leadingNumber = pageResult.items.first?["number"] as? Int
                        let leadingUpdated = pageResult.items.first?["updated_at"] as? String
                        let trailingNumber = pageResult.lastPageLastRow?["number"] as? Int
                        let trailingUpdated = pageResult.lastPageLastRow?["updated_at"] as? String
                        let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                        let hitBucketLimit = pageResult.nextPage > maxTotalDiscoveryPages || pageResult.nextPage > maxAllowedPage
                        for r in bucket {
                            let matches = partialApplied.matchesByIncident[r.incident] ?? []
                            let isAmb = partialApplied.ambiguous.contains(r.incident) || matches.count > 1
                            self.state.updateDiscoveryProgress(
                                incident: r.incident,
                                progress: FeedbackDiscoveryProgress(
                                    sinceISO: since,
                                    nextPage: min(pageResult.nextPage, maxAllowedPage),
                                    matchedIssues: Array(matches.prefix(2)),
                                    ambiguous: isAmb,
                                    overLimit: hitBucketLimit,
                                    firstIssueNumber: leadingNumber,
                                    firstIssueUpdatedAt: leadingUpdated,
                                    lastPageLastIssueNumber: trailingNumber,
                                    lastPageLastIssueUpdatedAt: trailingUpdated,
                                    scanGeneration: 1,
                                    perPage: pageResult.effectivePerPage
                                )
                            )
                            self.persistRevision &+= 1
                            acceptedLocalMutations = true
                            self.hasUnsavedSessionChanges = true
                        }
                        self.nextDiscoveryIncidentCursorID = nextCursorID
                        rateLimited = true
                        anyError = true
                        break
                    }
                    if !pageResult.hasMore {
                        let applied = await applyMatchedBatch(
                            rows: pageResult.items,
                            targetIncidents: bucketIDs,
                            allowAssociateOnComplete: true
                        )
                        guard await canContinue() else { break }
                        if applied.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                        } else {
                            anySuccess = true
                        }
                        if !applied.newlyLinked.isEmpty {
                            acceptedLocalMutations = true
                            self.hasUnsavedSessionChanges = true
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
                        guard await canContinue() else { break }
                        if oldestApplied.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                        }
                        let leadingNumber = pageResult.items.first?["number"] as? Int
                        let leadingUpdated = pageResult.items.first?["updated_at"] as? String
                        let trailingNumber = pageResult.lastPageLastRow?["number"] as? Int
                        let trailingUpdated = pageResult.lastPageLastRow?["updated_at"] as? String
                        let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                        let hitBucketLimit = pageResult.nextPage > maxTotalDiscoveryPages || pageResult.nextPage > maxAllowedPage
                        for r in oldestInBucket {
                            let matches = oldestApplied.matchesByIncident[r.incident] ?? []
                            let isAmb = oldestApplied.ambiguous.contains(r.incident) || matches.count > 1
                            let progress = FeedbackDiscoveryProgress(
                                sinceISO: since,
                                nextPage: min(pageResult.nextPage, maxAllowedPage),
                                matchedIssues: Array(matches.prefix(2)),
                                ambiguous: isAmb,
                                overLimit: hitBucketLimit,
                                firstIssueNumber: leadingNumber,
                                firstIssueUpdatedAt: leadingUpdated,
                                lastPageLastIssueNumber: trailingNumber,
                                lastPageLastIssueUpdatedAt: trailingUpdated,
                                scanGeneration: 1,
                                perPage: pageResult.effectivePerPage
                            )
                            self.state.updateDiscoveryProgress(incident: r.incident, progress: progress)
                            self.persistRevision &+= 1
                            acceptedLocalMutations = true
                            self.hasUnsavedSessionChanges = true
                        }
                        if hitBucketLimit {
                            skippedOverLimitDiscoveryCount += oldestInBucket.count
                        } else {
                            anyHasMorePages = true
                        }
                        // Now individually scan strictly newer reports from that split bucket with their narrower `since`.
                        for newer in newerInBucket {
                            guard !rateLimited else { break }
                            guard await canContinue() else { break }
                            let narrowSince = ISO8601DateFormatter().string(from: newer.date.addingTimeInterval(-300))
                            do {
                                let narrowPage = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                                    sinceISO: narrowSince,
                                    initialStartPage: 1,
                                    initialPerPage: 100,
                                    maxPages: discoveryMaxPages
                                )
                                guard await canContinue() else { break }
                                let narrowApplied = await applyMatchedBatch(
                                    rows: narrowPage.items,
                                    targetIncidents: [newer.incident],
                                    allowAssociateOnComplete: !narrowPage.hasMore
                                )
                                guard await canContinue() else { break }
                                if narrowApplied.hasMalformed {
                                    anyError = true
                                    lastSyncError = FeedbackGitHubError.invalidData
                                } else if !narrowPage.hasMore {
                                    anySuccess = true
                                }
                                if !narrowPage.hasMore {
                                    if !narrowApplied.newlyLinked.isEmpty {
                                        acceptedLocalMutations = true
                                        self.hasUnsavedSessionChanges = true
                                        newlyDiscoveredLinks.append(contentsOf: narrowApplied.newlyLinked)
                                    }
                                } else {
                                    let matches = narrowApplied.matchesByIncident[newer.incident] ?? []
                                    let isAmb = narrowApplied.ambiguous.contains(newer.incident) || matches.count > 1
                                    let hitNarrowLimit = narrowPage.nextPage > maxTotalDiscoveryPages || narrowPage.nextPage > maxAllowedPage
                                    self.state.updateDiscoveryProgress(
                                        incident: newer.incident,
                                        progress: FeedbackDiscoveryProgress(
                                            sinceISO: narrowSince,
                                            nextPage: min(narrowPage.nextPage, maxAllowedPage),
                                            matchedIssues: Array(matches.prefix(2)),
                                            ambiguous: isAmb,
                                            overLimit: hitNarrowLimit,
                                            firstIssueNumber: narrowPage.items.first?["number"] as? Int,
                                            firstIssueUpdatedAt: narrowPage.items.first?["updated_at"] as? String,
                                            lastPageLastIssueNumber: narrowPage.lastPageLastRow?["number"] as? Int,
                                            lastPageLastIssueUpdatedAt: narrowPage.lastPageLastRow?["updated_at"] as? String,
                                            scanGeneration: 1,
                                            perPage: narrowPage.effectivePerPage
                                        )
                                    )
                                    self.persistRevision &+= 1
                                    acceptedLocalMutations = true
                                    self.hasUnsavedSessionChanges = true
                                    if hitNarrowLimit {
                                        skippedOverLimitDiscoveryCount += 1
                                    } else {
                                        anyHasMorePages = true
                                    }
                                }
                            } catch FeedbackGitHubError.cancelled, is CancellationError {
                                break
                            } catch FeedbackGitHubError.rateLimited {
                                self.nextDiscoveryIncidentCursorID = newer.incident
                                rateLimited = true
                                anyError = true
                                break
                            } catch {
                                anyError = true
                                lastSyncError = error
                            }
                        }
                    }
                    if !rateLimited {
                        self.nextDiscoveryIncidentCursorID = nextCursorID
                    }
                } catch FeedbackGitHubError.cancelled, is CancellationError {
                    break
                } catch FeedbackGitHubError.rateLimited {
                    self.nextDiscoveryIncidentCursorID = bucket.first?.incident
                    rateLimited = true
                    anyError = true
                    break
                } catch {
                    anyError = true
                    lastSyncError = error
                    self.nextDiscoveryIncidentCursorID = nextCursorID
                }
                }
                }

                // 1B: Resume any reports with saved bounded discovery cursors across batches (H9-23),
                // verifying BOTH the page-1 head AND the last scanned page boundary before trusting
                // uniqueness across pages so deletions/reorders shifting duplicates onto an already-scanned
                // page NEVER auto-link an ambiguous Issue (H10-36, H12-03).
                @MainActor
                func runResumingReports() async {
                for (resumeIdx, report) in resumingReports.enumerated() {
                    guard !rateLimited else { break }
                    guard await canContinue() else { break }
                    let nextCursorID: UUID? = (resumeIdx + 1 < resumingReports.count)
                        ? resumingReports[resumeIdx + 1].incident
                        : (freshBuckets.first?.first?.incident ?? resumingReports.first?.incident)
                    guard let liveReport = self.state.reports.first(where: { $0.incident == report.incident && $0.issue == nil }),
                          let progress = liveReport.discoveryProgress,
                          !progress.overLimit else {
                        self.nextDiscoveryIncidentCursorID = nextCursorID
                        continue
                    }
                    var didRateLimitResume = false
                    var rateLimitedResumeWithProgress = false
                    var didCancelResume = false
                    defer {
                        if didRateLimitResume {
                            self.nextDiscoveryIncidentCursorID = rateLimitedResumeWithProgress ? nextCursorID : report.incident
                        } else if !didCancelResume {
                            self.nextDiscoveryIncidentCursorID = nextCursorID
                        }
                    }
                    do {
                        var effectiveProgress = progress
                    var effectivePerPage = progress.effectivePerPage
                    var restartedFromPage1 = false
                    var pageResult: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)
                    if progress.nextPage > 1 {
                        // Apply page-size step-down across ALL three probes (head, tail, post-fetch)
                        // so an oversized probe restarts cleanly from page 1 with a smaller per_page
                        // instead of retrying the same failing size indefinitely (H13-15).
                        func probeSingleDiscoveryPage(page: Int, perPage: Int) async throws -> (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)? {
                            do {
                                return try await self.github.pages(
                                    "issues?state=all&sort=updated&direction=desc&since=\(progress.sinceISO)",
                                    startPage: page,
                                    maxPages: 1,
                                    perPage: perPage,
                                    shouldContinue: canContinue
                                )
                            } catch FeedbackGitHubError.responseTooLarge {
                                return nil
                            }
                        }

                        func restartDiscoveryFromPage1WithSizeFallback(startingPerPage: Int) async throws -> (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?) {
                            restartedFromPage1 = true
                            let fresh = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                                sinceISO: progress.sinceISO,
                                initialStartPage: 1,
                                initialPerPage: startingPerPage,
                                maxPages: discoveryMaxPages,
                                totalPageCap: maxTotalDiscoveryPages,
                                emitPartialOnRateLimit: true
                            )
                            if fresh.hitRateLimitPartial {
                                guard !fresh.items.isEmpty else {
                                    throw FeedbackGitHubError.rateLimited(until: self.now())
                                }
                                didRateLimitResume = true
                                rateLimited = true
                                anyError = true
                            }
                            effectivePerPage = fresh.effectivePerPage
                            effectiveProgress = FeedbackDiscoveryProgress(
                                sinceISO: progress.sinceISO,
                                nextPage: 1,
                                matchedIssues: [],
                                ambiguous: false,
                                overLimit: false,
                                firstIssueNumber: fresh.items.first?["number"] as? Int,
                                firstIssueUpdatedAt: fresh.items.first?["updated_at"] as? String,
                                lastPageLastIssueNumber: fresh.lastPageLastRow?["number"] as? Int,
                                lastPageLastIssueUpdatedAt: fresh.lastPageLastRow?["updated_at"] as? String,
                                scanGeneration: FeedbackDiscoveryProgress.checkedNextScanGeneration(after: progress.effectiveScanGeneration),
                                perPage: effectivePerPage
                            )
                            return (fresh.items, fresh.hasMore || fresh.hitRateLimitPartial, fresh.nextPage, fresh.lastPageLastRow)
                        }

                        // Probe page 1 (reusing ETag cache when unchanged) to verify leading head identity.
                        guard let headCheck = try await probeSingleDiscoveryPage(page: 1, perPage: effectivePerPage) else {
                            guard let smaller = Self.nextSmallerPerPage(after: effectivePerPage) else {
                                throw FeedbackGitHubError.responseTooLarge
                            }
                            pageResult = try await restartDiscoveryFromPage1WithSizeFallback(startingPerPage: smaller)
                            guard await canContinue() else { break }
                            let applied = await applyMatchedBatch(rows: pageResult.items, targetIncidents: [report.incident], allowAssociateOnComplete: false)
                            guard await canContinue() else { break }
                            if applied.hasMalformed { anyError = true; lastSyncError = FeedbackGitHubError.invalidData }
                            let matches = (applied.matchesByIncident[report.incident] ?? []).sorted { $0.number < $1.number }
                            let isAmb = applied.ambiguous.contains(report.incident) || matches.count > 1
                            let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                            if pageResult.hasMore {
                                let hitLimit = pageResult.nextPage > maxTotalDiscoveryPages || pageResult.nextPage > maxAllowedPage
                                self.state.updateDiscoveryProgress(
                                    incident: report.incident,
                                    progress: FeedbackDiscoveryProgress(
                                        sinceISO: effectiveProgress.sinceISO,
                                        nextPage: min(pageResult.nextPage, maxAllowedPage),
                                        matchedIssues: Array(matches.prefix(2)),
                                        ambiguous: isAmb,
                                        overLimit: hitLimit,
                                        firstIssueNumber: effectiveProgress.firstIssueNumber,
                                        firstIssueUpdatedAt: effectiveProgress.firstIssueUpdatedAt,
                                        lastPageLastIssueNumber: pageResult.lastPageLastRow?["number"] as? Int ?? effectiveProgress.lastPageLastIssueNumber,
                                        lastPageLastIssueUpdatedAt: pageResult.lastPageLastRow?["updated_at"] as? String ?? effectiveProgress.lastPageLastIssueUpdatedAt,
                                        scanGeneration: effectiveProgress.effectiveScanGeneration,
                                        perPage: effectivePerPage
                                    )
                                )
                                self.persistRevision &+= 1; acceptedLocalMutations = true; self.hasUnsavedSessionChanges = true
                                if didRateLimitResume {
                                    rateLimitedResumeWithProgress = true
                                }
                                if hitLimit {
                                    skippedOverLimitDiscoveryCount += 1
                                } else {
                                    anyHasMorePages = true
                                }
                                if rateLimited { break }
                            } else if !self.hasPendingManualLinkIntent(for: report.incident) {
                                self.pendingClearedDiscoveryProgress[report.incident] = FeedbackClearedCursorMarker(
                                    sinceISO: effectiveProgress.sinceISO,
                                    observedScanGeneration: effectiveProgress.effectiveScanGeneration
                                )
                                self.state.updateDiscoveryProgress(incident: report.incident, progress: nil)
                                self.persistRevision &+= 1; acceptedLocalMutations = true; self.hasUnsavedSessionChanges = true
                                if !isAmb && matches.count == 1,
                                   let linkedNum = try? self.associateIssueForIncident(report.incident, candidates: matches, bodyAlreadyVerified: true, allowExcluded: false) {
                                    newlyDiscoveredLinks.append((report.incident, linkedNum))
                                }
                                if !applied.hasMalformed { anySuccess = true }
                            }
                            continue
                        }
                        guard await canContinue() else { break }
                        let currentFirstNum = headCheck.items.first?["number"] as? Int
                        let currentFirstUpd = headCheck.items.first?["updated_at"] as? String
                        let headMatches = (progress.firstIssueNumber != nil)
                            && (currentFirstNum == progress.firstIssueNumber)
                            && (currentFirstUpd == progress.firstIssueUpdatedAt)

                        var tailMatches = false
                        var tailProbeOversized = false
                        var tailCheckItems: [[String: Any]]? = nil
                        if headMatches {
                            let lastScannedPage = progress.nextPage - 1
                            let tailCheck: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)?
                            if lastScannedPage == 1 {
                                tailCheck = headCheck
                            } else {
                                tailCheck = try await probeSingleDiscoveryPage(page: lastScannedPage, perPage: effectivePerPage)
                                guard await canContinue() else { break }
                            }
                            if let tailCheck {
                                tailCheckItems = tailCheck.items
                                if let expectedLastNum = progress.lastPageLastIssueNumber {
                                    let currentLastNum = tailCheck.lastPageLastRow?["number"] as? Int
                                    let currentLastUpd = tailCheck.lastPageLastRow?["updated_at"] as? String
                                    tailMatches = (currentLastNum == expectedLastNum && currentLastUpd == progress.lastPageLastIssueUpdatedAt)
                                } else {
                                    // Legacy cursor without saved tail boundary: accept only if page 1 had a single row
                                    // (where head == tail); otherwise restart cleanly from page 1 to verify uniqueness (H12-03).
                                    tailMatches = (lastScannedPage == 1 && tailCheck.items.count == 1 && (tailCheck.items.first?["number"] as? Int) == progress.firstIssueNumber)
                                }
                            } else {
                                tailProbeOversized = true
                            }
                            // H23-21: Also verify any deferred pre-throttle boundary check carried
                            // across cooldown BEFORE fetching additional resumed pages!
                            if tailMatches, let pendingBoundaryPage = progress.pendingBoundaryPage {
                                let boundaryCheck: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)?
                                if pendingBoundaryPage == 1 {
                                    boundaryCheck = headCheck
                                } else if pendingBoundaryPage == lastScannedPage {
                                    boundaryCheck = tailCheck
                                } else {
                                    boundaryCheck = try await probeSingleDiscoveryPage(page: pendingBoundaryPage, perPage: effectivePerPage)
                                    guard await canContinue() else { break }
                                }
                                if let boundaryCheck {
                                    let bNum = boundaryCheck.lastPageLastRow?["number"] as? Int
                                    let bUpd = boundaryCheck.lastPageLastRow?["updated_at"] as? String
                                    if bNum != progress.pendingBoundaryLastIssueNumber || bUpd != progress.pendingBoundaryLastIssueUpdatedAt {
                                        tailMatches = false
                                    } else {
                                        effectiveProgress.pendingBoundaryPage = nil
                                        effectiveProgress.pendingBoundaryLastIssueNumber = nil
                                        effectiveProgress.pendingBoundaryLastIssueUpdatedAt = nil
                                    }
                                } else {
                                    tailProbeOversized = true
                                }
                            }
                        }

                        if tailProbeOversized {
                            guard let smaller = Self.nextSmallerPerPage(after: effectivePerPage) else {
                                throw FeedbackGitHubError.responseTooLarge
                            }
                            pageResult = try await restartDiscoveryFromPage1WithSizeFallback(startingPerPage: smaller)
                        } else if headMatches && tailMatches {
                            let resumed = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                                sinceISO: progress.sinceISO,
                                initialStartPage: progress.nextPage,
                                initialPerPage: effectivePerPage,
                                maxPages: discoveryMaxPages,
                                totalPageCap: maxTotalDiscoveryPages,
                                emitPartialOnRateLimit: true
                            )
                            effectivePerPage = resumed.effectivePerPage
                            if resumed.hitRateLimitPartial {
                                didRateLimitResume = true
                                rateLimited = true
                                anyError = true
                            }
                            if resumed.restarted {
                                // Intra-batch drift or oversized page forced a restart from page 1: invalidate
                                // previously accumulated matches and bump scanGeneration (H12-03, H12-20).
                                restartedFromPage1 = true
                                effectiveProgress = FeedbackDiscoveryProgress(
                                    sinceISO: progress.sinceISO,
                                    nextPage: 1,
                                    matchedIssues: [],
                                    ambiguous: false,
                                    overLimit: false,
                                    firstIssueNumber: resumed.items.first?["number"] as? Int,
                                    firstIssueUpdatedAt: resumed.items.first?["updated_at"] as? String,
                                    lastPageLastIssueNumber: resumed.lastPageLastRow?["number"] as? Int,
                                    lastPageLastIssueUpdatedAt: resumed.lastPageLastRow?["updated_at"] as? String,
                                    scanGeneration: FeedbackDiscoveryProgress.checkedNextScanGeneration(after: progress.effectiveScanGeneration),
                                    perPage: effectivePerPage
                                )
                                pageResult = (resumed.items, resumed.hasMore, resumed.nextPage, resumed.lastPageLastRow)
                            } else if resumed.hitRateLimitPartial {
                                // H23-21: Client is already rate-limited right now, so calling
                                // `probeSingleDiscoveryPage` immediately would throw and discard
                                // `resumed.items`. Persist the deferred boundary check across cooldown
                                // so fetched progress is saved and verified on the next window!
                                let lastScannedPage = progress.nextPage - 1
                                effectiveProgress.pendingBoundaryPage = lastScannedPage
                                effectiveProgress.pendingBoundaryLastIssueNumber = progress.lastPageLastIssueNumber ?? progress.firstIssueNumber
                                effectiveProgress.pendingBoundaryLastIssueUpdatedAt = progress.lastPageLastIssueUpdatedAt ?? progress.firstIssueUpdatedAt
                                pageResult = (resumed.items, true, resumed.nextPage, resumed.lastPageLastRow)
                            } else {
                                // Also re-verify the boundary page (`progress.nextPage - 1`) AFTER fetching
                                // the resumed page(s) in case a row shifted between the pre-check and fetch (H12-03, H13-15).
                                // H24-26: If rate-limited on this post-check, persist the tentative resumed batch
                                // with its pending boundary check instead of throwing away the whole batch!
                                let lastScannedPage = progress.nextPage - 1
                                let postCheckOutcome: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)?
                                var postCheckRateLimited = false
                                do {
                                    postCheckOutcome = try await probeSingleDiscoveryPage(page: lastScannedPage, perPage: effectivePerPage)
                                } catch FeedbackGitHubError.rateLimited {
                                    postCheckOutcome = nil
                                    postCheckRateLimited = true
                                }
                                if postCheckRateLimited {
                                    didRateLimitResume = true
                                    rateLimited = true
                                    anyError = true
                                    effectiveProgress.pendingBoundaryPage = lastScannedPage
                                    effectiveProgress.pendingBoundaryLastIssueNumber = progress.lastPageLastIssueNumber ?? progress.firstIssueNumber
                                    effectiveProgress.pendingBoundaryLastIssueUpdatedAt = progress.lastPageLastIssueUpdatedAt ?? progress.firstIssueUpdatedAt
                                    let persistedNextPage = resumed.items.isEmpty ? progress.nextPage : resumed.nextPage
                                    pageResult = (resumed.items, true, persistedNextPage, resumed.lastPageLastRow)
                                } else if let postCheck = postCheckOutcome {
                                    guard await canContinue() else { break }
                                    let postLastNum = postCheck.lastPageLastRow?["number"] as? Int
                                    let postLastUpd = postCheck.lastPageLastRow?["updated_at"] as? String
                                    let postStillMatches: Bool
                                    let boundaryRowMatches: Bool
                                    if let expectedLastNum = progress.lastPageLastIssueNumber {
                                        boundaryRowMatches = (postLastNum == expectedLastNum && postLastUpd == progress.lastPageLastIssueUpdatedAt)
                                    } else {
                                        boundaryRowMatches = (lastScannedPage == 1 && postCheck.items.count == 1 && postLastNum == progress.firstIssueNumber)
                                    }
                                    if boundaryRowMatches, let tailItems = tailCheckItems {
                                        postStillMatches = (issuePageFingerprint(postCheck.items) == issuePageFingerprint(tailItems))
                                    } else {
                                        postStillMatches = boundaryRowMatches
                                    }
                                    if !postStillMatches {
                                        pageResult = try await restartDiscoveryFromPage1WithSizeFallback(startingPerPage: effectivePerPage)
                                    } else {
                                        pageResult = (resumed.items, resumed.hasMore, resumed.nextPage, resumed.lastPageLastRow)
                                    }
                                } else {
                                    guard let smaller = Self.nextSmallerPerPage(after: effectivePerPage) else {
                                        throw FeedbackGitHubError.responseTooLarge
                                    }
                                    pageResult = try await restartDiscoveryFromPage1WithSizeFallback(startingPerPage: smaller)
                                    guard await canContinue() else { break }
                                    let applied = await applyMatchedBatch(rows: pageResult.items, targetIncidents: [report.incident], allowAssociateOnComplete: false)
                                    guard await canContinue() else { break }
                                    if applied.hasMalformed { anyError = true; lastSyncError = FeedbackGitHubError.invalidData }
                                    let matches = (applied.matchesByIncident[report.incident] ?? []).sorted { $0.number < $1.number }
                                    let isAmb = applied.ambiguous.contains(report.incident) || matches.count > 1
                                    let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                                    if pageResult.hasMore {
                                        self.state.updateDiscoveryProgress(
                                            incident: report.incident,
                                            progress: FeedbackDiscoveryProgress(
                                                sinceISO: effectiveProgress.sinceISO,
                                                nextPage: min(pageResult.nextPage, maxAllowedPage),
                                                matchedIssues: Array(matches.prefix(2)),
                                                ambiguous: isAmb,
                                                overLimit: pageResult.nextPage > maxTotalDiscoveryPages || pageResult.nextPage > maxAllowedPage,
                                                firstIssueNumber: effectiveProgress.firstIssueNumber,
                                                firstIssueUpdatedAt: effectiveProgress.firstIssueUpdatedAt,
                                                lastPageLastIssueNumber: pageResult.lastPageLastRow?["number"] as? Int ?? effectiveProgress.lastPageLastIssueNumber,
                                                lastPageLastIssueUpdatedAt: pageResult.lastPageLastRow?["updated_at"] as? String ?? effectiveProgress.lastPageLastIssueUpdatedAt,
                                                scanGeneration: effectiveProgress.effectiveScanGeneration,
                                                perPage: effectivePerPage
                                            )
                                        )
                                        self.persistRevision &+= 1; acceptedLocalMutations = true; self.hasUnsavedSessionChanges = true; anyHasMorePages = true
                                        if didRateLimitResume {
                                            rateLimitedResumeWithProgress = true
                                        }
                                        if rateLimited { break }
                                    } else if !self.hasPendingManualLinkIntent(for: report.incident) {
                                        self.pendingClearedDiscoveryProgress[report.incident] = FeedbackClearedCursorMarker(
                                            sinceISO: effectiveProgress.sinceISO,
                                            observedScanGeneration: effectiveProgress.effectiveScanGeneration
                                        )
                                        self.state.updateDiscoveryProgress(incident: report.incident, progress: nil)
                                        self.persistRevision &+= 1; acceptedLocalMutations = true; self.hasUnsavedSessionChanges = true
                                        if !isAmb && matches.count == 1,
                                           let linkedNum = try? self.associateIssueForIncident(report.incident, candidates: matches, bodyAlreadyVerified: true, allowExcluded: false) {
                                            newlyDiscoveredLinks.append((report.incident, linkedNum))
                                        }
                                        if !applied.hasMalformed { anySuccess = true }
                                    }
                                    continue
                                }
                            }
                        } else {
                            // Leading head OR last scanned page boundary drifted: invalidate accumulated matches
                            // and restart cleanly from page 1 with a bumped scanGeneration (H10-36, H11-22, H12-03).
                            // When fetching page 2+, revalidate page 1's trailing boundary right after `rest`
                            // so a deletion between `headCheck` and page 2 cannot hide a duplicate match (H13-14).
                            restartedFromPage1 = true
                            let headLastNum = headCheck.lastPageLastRow?["number"] as? Int
                            let headLastUpd = headCheck.lastPageLastRow?["updated_at"] as? String
                            effectiveProgress = FeedbackDiscoveryProgress(
                                sinceISO: progress.sinceISO,
                                nextPage: 1,
                                matchedIssues: [],
                                ambiguous: false,
                                overLimit: false,
                                firstIssueNumber: currentFirstNum,
                                firstIssueUpdatedAt: currentFirstUpd,
                                lastPageLastIssueNumber: headLastNum,
                                lastPageLastIssueUpdatedAt: headLastUpd,
                                scanGeneration: FeedbackDiscoveryProgress.checkedNextScanGeneration(after: progress.effectiveScanGeneration),
                                perPage: effectivePerPage
                            )
                            if discoveryMaxPages <= 1 || !headCheck.hasMore {
                                pageResult = headCheck
                            } else {
                                // R61 H-F08: Enable partial-progress checkpointing on head/tail
                                // drift restarts so an HTTP 429 on later pages or boundary checks
                                // persists the new scan generation and verified prefix (with a
                                // deferred page-1 boundary check) and rotates fairly to the next
                                // pending report instead of discarding progress and looping.
                                let rest = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                                    sinceISO: progress.sinceISO,
                                    initialStartPage: 2,
                                    initialPerPage: effectivePerPage,
                                    maxPages: discoveryMaxPages - 1,
                                    totalPageCap: maxTotalDiscoveryPages,
                                    emitPartialOnRateLimit: true
                                )
                                effectivePerPage = rest.effectivePerPage
                                if rest.restarted {
                                    if rest.hitRateLimitPartial {
                                        guard !rest.items.isEmpty else {
                                            throw FeedbackGitHubError.rateLimited(until: self.now())
                                        }
                                        didRateLimitResume = true
                                        rateLimited = true
                                        anyError = true
                                    }
                                    pageResult = (rest.items, rest.hasMore || rest.hitRateLimitPartial, rest.nextPage, rest.lastPageLastRow)
                                    effectiveProgress.firstIssueNumber = rest.items.first?["number"] as? Int
                                    effectiveProgress.firstIssueUpdatedAt = rest.items.first?["updated_at"] as? String
                                } else if rest.hitRateLimitPartial {
                                    didRateLimitResume = true
                                    rateLimited = true
                                    anyError = true
                                    if rest.items.isEmpty {
                                        // Rate-limited before page 2 completed: page 1 (`headCheck`)
                                        // is already verified, so advance the cursor to the new head
                                        // and scanGeneration at page 2.
                                        pageResult = (headCheck.items, true, 2, headCheck.lastPageLastRow)
                                    } else {
                                        // Pages 2..<nextPage were verified internally, but the
                                        // client is rate-limited now; persist a deferred page-1
                                        // boundary verification to run on the next cooldown window
                                        // (reusing the next window's page-1 head probe) without
                                        // auto-linking before uniqueness is verified.
                                        effectiveProgress.pendingBoundaryPage = 1
                                        effectiveProgress.pendingBoundaryLastIssueNumber = headLastNum
                                        effectiveProgress.pendingBoundaryLastIssueUpdatedAt = headLastUpd
                                        pageResult = (headCheck.items + rest.items, true, rest.nextPage, rest.lastPageLastRow)
                                    }
                                } else {
                                    // Revalidate page 1 boundary AFTER fetching pages 2..N (H13-14);
                                    // if rate-limited during this post-check, persist the verified
                                    // prefix with a deferred page-1 boundary check (R61 H-F08).
                                    var recheckP1: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)? = nil
                                    var recheckRateLimited = false
                                    do {
                                        recheckP1 = try await probeSingleDiscoveryPage(page: 1, perPage: effectivePerPage)
                                    } catch FeedbackGitHubError.rateLimited {
                                        recheckRateLimited = true
                                    }
                                    if recheckRateLimited {
                                        didRateLimitResume = true
                                        rateLimited = true
                                        anyError = true
                                        effectiveProgress.pendingBoundaryPage = 1
                                        effectiveProgress.pendingBoundaryLastIssueNumber = headLastNum
                                        effectiveProgress.pendingBoundaryLastIssueUpdatedAt = headLastUpd
                                        pageResult = (headCheck.items + rest.items, true, rest.nextPage, rest.lastPageLastRow)
                                    } else {
                                        guard await canContinue() else { break }
                                        if let recheckP1,
                                           (recheckP1.lastPageLastRow?["number"] as? Int) == headLastNum,
                                           (recheckP1.lastPageLastRow?["updated_at"] as? String) == headLastUpd {
                                            pageResult = (headCheck.items + rest.items, rest.hasMore, rest.nextPage, rest.lastPageLastRow)
                                        } else {
                                            let nextSize: Int
                                            if recheckP1 == nil {
                                                guard let smaller = Self.nextSmallerPerPage(after: effectivePerPage) else {
                                                    throw FeedbackGitHubError.responseTooLarge
                                                }
                                                nextSize = smaller
                                            } else {
                                                nextSize = effectivePerPage
                                            }
                                            pageResult = try await restartDiscoveryFromPage1WithSizeFallback(startingPerPage: nextSize)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        let fetched = try await fetchDiscoveryPagesWithDriftAndSizeRetry(
                            sinceISO: progress.sinceISO,
                            initialStartPage: progress.nextPage,
                            initialPerPage: effectivePerPage,
                            maxPages: discoveryMaxPages,
                            totalPageCap: maxTotalDiscoveryPages,
                            emitPartialOnRateLimit: true
                        )
                        if fetched.hitRateLimitPartial {
                            guard !fetched.items.isEmpty else {
                                throw FeedbackGitHubError.rateLimited(until: self.now())
                            }
                            didRateLimitResume = true
                            rateLimited = true
                            anyError = true
                        }
                        effectivePerPage = fetched.effectivePerPage
                        pageResult = (fetched.items, fetched.hasMore || fetched.hitRateLimitPartial, fetched.nextPage, fetched.lastPageLastRow)
                    }
                    guard await canContinue() else { break }
                    let applied = await applyMatchedBatch(
                        rows: pageResult.items,
                        targetIncidents: [report.incident],
                        allowAssociateOnComplete: false
                    )
                    guard await canContinue() else { break }
                    if applied.hasMalformed {
                        anyError = true
                        lastSyncError = FeedbackGitHubError.invalidData
                    }
                    // Safe uniquing so even duplicate numbers in memory can never trap (H10-35).
                    var combinedByNumber: [Int: FeedbackIssue] = Dictionary(
                        effectiveProgress.matchedIssues.map { ($0.number, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    for m in applied.matchesByIncident[report.incident] ?? [] {
                        combinedByNumber[m.number] = m
                    }
                    let combinedMatches = Array(combinedByNumber.values).sorted { $0.number < $1.number }
                    let combinedAmbiguous = effectiveProgress.ambiguous || applied.ambiguous.contains(report.incident) || combinedMatches.count > 1
                    let resolvedFirstNum = restartedFromPage1 ? effectiveProgress.firstIssueNumber : (effectiveProgress.firstIssueNumber ?? pageResult.items.first?["number"] as? Int)
                    let resolvedFirstUpd = restartedFromPage1 ? effectiveProgress.firstIssueUpdatedAt : (effectiveProgress.firstIssueUpdatedAt ?? pageResult.items.first?["updated_at"] as? String)
                    let resolvedLastNum = pageResult.lastPageLastRow?["number"] as? Int ?? effectiveProgress.lastPageLastIssueNumber
                    let resolvedLastUpd = pageResult.lastPageLastRow?["updated_at"] as? String ?? effectiveProgress.lastPageLastIssueUpdatedAt
                    let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                    if pageResult.hasMore {
                        let hitLimit = pageResult.nextPage > maxTotalDiscoveryPages || pageResult.nextPage > maxAllowedPage
                        self.state.updateDiscoveryProgress(
                            incident: report.incident,
                            progress: FeedbackDiscoveryProgress(
                                sinceISO: effectiveProgress.sinceISO,
                                nextPage: min(pageResult.nextPage, maxAllowedPage),
                                matchedIssues: Array(combinedMatches.prefix(2)),
                                ambiguous: combinedAmbiguous,
                                overLimit: hitLimit,
                                firstIssueNumber: resolvedFirstNum,
                                firstIssueUpdatedAt: resolvedFirstUpd,
                                lastPageLastIssueNumber: resolvedLastNum,
                                lastPageLastIssueUpdatedAt: resolvedLastUpd,
                                scanGeneration: effectiveProgress.effectiveScanGeneration,
                                perPage: effectivePerPage,
                                pendingBoundaryPage: effectiveProgress.pendingBoundaryPage,
                                pendingBoundaryLastIssueNumber: effectiveProgress.pendingBoundaryLastIssueNumber,
                                pendingBoundaryLastIssueUpdatedAt: effectiveProgress.pendingBoundaryLastIssueUpdatedAt
                            )
                        )
                        self.persistRevision &+= 1
                        acceptedLocalMutations = true
                        self.hasUnsavedSessionChanges = true
                        // H23-21: Mark resume progress ONLY after durable checkpoint commit!
                        if didRateLimitResume {
                            rateLimitedResumeWithProgress = true
                        }
                        if hitLimit {
                            skippedOverLimitDiscoveryCount += 1
                        } else {
                            anyHasMorePages = true
                        }
                        if rateLimited { break }
                    } else if !self.hasPendingManualLinkIntent(for: report.incident) {
                        self.pendingClearedDiscoveryProgress[report.incident] = FeedbackClearedCursorMarker(
                            sinceISO: effectiveProgress.sinceISO,
                            observedScanGeneration: effectiveProgress.effectiveScanGeneration
                        )
                        self.state.updateDiscoveryProgress(incident: report.incident, progress: nil)
                        self.persistRevision &+= 1
                        acceptedLocalMutations = true
                        self.hasUnsavedSessionChanges = true
                        if !combinedAmbiguous && combinedMatches.count == 1 {
                            if let linkedNum = try? self.associateIssueForIncident(report.incident, candidates: combinedMatches, bodyAlreadyVerified: true, allowExcluded: false) {
                                newlyDiscoveredLinks.append((report.incident, linkedNum))
                            }
                        }
                        if !applied.hasMalformed {
                            anySuccess = true
                        }
                    }
                    } catch FeedbackGitHubError.cancelled, is CancellationError {
                        didCancelResume = true
                        break
                    } catch FeedbackGitHubError.rateLimited {
                        didRateLimitResume = true
                        rateLimited = true
                        anyError = true
                        break
                    } catch {
                        anyError = true
                        lastSyncError = error
                    }
                }
                }

                if startWithResuming {
                    await runResumingReports()
                    if !rateLimited, await canContinue() {
                        await runFreshBuckets()
                    }
                } else {
                    await runFreshBuckets()
                    if !rateLimited, await canContinue() {
                        await runResumingReports()
                    }
                }

                // Commit Phase 1 accepted links/progress immediately BEFORE starting Phase 2 or associating
                // attachments, so disabling follow-up during Phase 2 never loses discovered links (H9-28).
                if acceptedLocalMutations {
                    let phase1Saved = await persistAcceptedPhaseNow()
                    acceptedLocalMutations = false
                    // Recheck enablement & durable `(incident, issueNumber)` commit BEFORE launching any
                    // attachment association network work (H10-30, H10-32).
                    let stillEnabled = await canContinue()
                    if phase1Saved && !newlyDiscoveredLinks.isEmpty && stillEnabled {
                        for (incID, issueNum) in newlyDiscoveredLinks {
                            if self.persistedLinkedIssueByIncident[incID] == issueNum,
                               self.state.reports.first(where: { $0.incident == incID })?.issue?.number == issueNum {
                                discoveredIncidents.append(incID)
                                Task {
                                    await FeedbackAttachmentCoordinator.shared.associate(incident: incID, issue: issueNum, client: attachmentClient)
                                }
                            }
                        }
                    }
                    newlyDiscoveredLinks.removeAll()
                }
                return discoveredIncidents
            }

            // Phase 2: fetch comments per linked Issue independently with resumable page cursor (H9-24),
            // intra-batch boundary validation (H12-02), stepped-down per_page recovery for oversized pages (H12-20),
            // and fair round-robin cursor retention across repeated rate limits (H14-22).
            @MainActor
            func runLinkedCommentsPhase(onlyIncidents: Set<UUID>? = nil) async {
                guard !rateLimited, await canContinue() else { return }
                var incidentIDs = self.state.reports.compactMap { $0.issue != nil ? $0.incident : nil }
                if let onlyIncidents {
                    incidentIDs = incidentIDs.filter { onlyIncidents.contains($0) }
                } else if let cursorID = self.nextLinkedReportCursorID,
                          let idx = incidentIDs.firstIndex(of: cursorID) {
                    incidentIDs = Array(incidentIDs[idx...]) + Array(incidentIDs[..<idx])
                }
                for (idx, incidentID) in incidentIDs.enumerated() {
                    guard await canContinue() else { break }
                    let nextIncidentID: UUID? = incidentIDs.count > 1
                        ? incidentIDs[(idx + 1) % incidentIDs.count]
                        : incidentID
                    var didRateLimitComment = false
                    var rateLimitedAfterPartialProgress = false
                    var didCancelComment = false
                    defer {
                        if onlyIncidents == nil {
                            if didRateLimitComment {
                                // H14-22, H22-56: If this report hit 429 BEFORE completing any page
                                // (e.g. earlier reports consumed the budget), resume at this report next;
                                // if it already made verified partial progress (saved prefix cursor) and
                                // then hit 429, rotate to the NEXT report so sibling reports are never
                                // starved while this report's verified cursor advances on its next turn!
                                self.nextLinkedReportCursorID = rateLimitedAfterPartialProgress ? nextIncidentID : incidentID
                            } else if !didCancelComment {
                                self.nextLinkedReportCursorID = nextIncidentID
                            }
                        }
                    }
                    guard let liveReport = self.state.reports.first(where: { $0.incident == incidentID }),
                          let liveIssue = liveReport.issue else { continue }
                    let targetIssueNumber = liveIssue.number
                    let effectiveCommentMaxPages = min(commentMaxPages, self.adaptiveCommentBatchCapByIncident[incidentID] ?? commentMaxPages)
                    // Associate attachments ONLY when this EXACT `(incidentID, targetIssueNumber)` link
                    // was confirmed persisted on disk (H9-28, H10-30).
                    if self.persistedLinkedIssueByIncident[incidentID] == targetIssueNumber {
                        Task {
                            await FeedbackAttachmentCoordinator.shared.associate(incident: incidentID, issue: targetIssueNumber, client: attachmentClient)
                        }
                    }
                    let cursor = liveReport.commentCursor
                    if let cursor, cursor.isOverLimit {
                        skippedOverLimitCount += 1
                        let key = "This Issue has too many comments to sync automatically. Open it on GitHub to check for newer replies."
                        self.recordFailure(
                            key: .commentSyncLimit(incidentID),
                            stage: "follow-up-sync",
                            error: nil,
                            messageKey: key,
                            recoveryTitle: "Open on GitHub",
                            issueNumber: targetIssueNumber
                        )
                        continue
                    }
                    let sinceISO: String
                    var startPage: Int
                    var currentScanGen: Int
                    var currentPerPage: Int
                    var baseMaxDate: Date?
                    var baseMaxID: Int64?
                    var expectedPrevLastID: Int64?
                    var pendingBoundaryCheckPage: Int?
                    var pendingBoundaryCheckExpectedID: Int64?
                    if let cursor {
                        sinceISO = cursor.sinceISO
                        let hasInvalidDeferredBoundary: Bool = {
                            guard cursor.pendingBoundaryCheckPage != nil || cursor.pendingBoundaryCheckExpectedID != nil else {
                                return false
                            }
                            guard let page = cursor.pendingBoundaryCheckPage,
                                  let expectedID = cursor.pendingBoundaryCheckExpectedID,
                                  (1...FeedbackFollowUpState.maxPersistedPaginationPage).contains(page),
                                  expectedID > 0 else {
                                return true
                            }
                            return false
                        }()
                        if (cursor.nextPage > 1 && cursor.lastPageLastCommentID == nil) || hasInvalidDeferredBoundary {
                            // Normalize resumable comment cursors lacking a verifiable page-boundary ID
                            // or carrying a malformed deferred boundary-check pair back to page 1 of
                            // the original `sinceISO` with a bumped scanGeneration (H13-16, R41 F-10).
                            startPage = 1
                            currentScanGen = FeedbackCommentCursor.checkedNextScanGeneration(after: cursor.effectiveScanGeneration)
                            currentPerPage = cursor.effectivePerPage
                            baseMaxDate = nil
                            baseMaxID = nil
                            expectedPrevLastID = nil
                            pendingBoundaryCheckPage = nil
                            pendingBoundaryCheckExpectedID = nil
                        } else {
                            startPage = max(1, cursor.nextPage)
                            currentScanGen = cursor.effectiveScanGeneration
                            currentPerPage = cursor.effectivePerPage
                            baseMaxDate = cursor.maxScannedDate
                            baseMaxID = cursor.maxScannedID
                            expectedPrevLastID = cursor.lastPageLastCommentID
                            pendingBoundaryCheckPage = cursor.pendingBoundaryCheckPage
                            pendingBoundaryCheckExpectedID = cursor.pendingBoundaryCheckExpectedID
                        }
                    } else {
                        let liveCursor = liveReport.effectiveLastReplyDate ?? liveIssue.createdAt
                        sinceISO = ISO8601DateFormatter().string(from: liveCursor.addingTimeInterval(-1))
                        startPage = 1
                        currentScanGen = 1
                        currentPerPage = 100
                        baseMaxDate = nil
                        baseMaxID = nil
                        expectedPrevLastID = nil
                        pendingBoundaryCheckPage = nil
                        pendingBoundaryCheckExpectedID = nil
                    }
                    let decodeRepliesOffMain: ([[String: Any]]) async -> (replies: [FeedbackReply], hasMalformed: Bool) = { items in
                        await withCheckedContinuation { cont in
                            self.decodingQueue.async {
                                var parsed: [FeedbackReply] = []
                                parsed.reserveCapacity(items.count)
                                for row in items {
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
                    }
                    var pendingPrefixItemsBeforeRest: [[String: Any]] = []
                    var unverifiedBoundaryForRateLimit: (page: Int, expectedID: Int64)? = nil
                    do {
                        var driftRetries = 0
                        let maxDriftRetries = 2
                        var pageResult: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)? = nil
                        var hitMalformedDuringProbe = false
                        var exhaustedOversizedPage = false

                        commentFetchLoop: while true {
                            pendingPrefixItemsBeforeRest = []
                            unverifiedBoundaryForRateLimit = nil
                            do {
                                // H23-20: Verify any deferred pre-throttle boundary check carried
                                // across cooldown BEFORE trusting resumed progress or advancing watermarks!
                                if let checkPage = pendingBoundaryCheckPage,
                                   let checkExpectedID = pendingBoundaryCheckExpectedID {
                                    let deferredCheck = try await self.github.pages(
                                        "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                        startPage: checkPage,
                                        maxPages: 1,
                                        perPage: currentPerPage,
                                        shouldContinue: canContinue
                                    )
                                    guard await canContinue() else { break commentFetchLoop }
                                    let deferredDecoded = await decodeRepliesOffMain(deferredCheck.items)
                                    guard await canContinue() else { break commentFetchLoop }
                                    if deferredDecoded.hasMalformed {
                                        hitMalformedDuringProbe = true
                                        break commentFetchLoop
                                    }
                                    guard deferredDecoded.replies.last?.id == checkExpectedID else {
                                        throw FeedbackGitHubError.pageBoundaryDrifted
                                    }
                                    pendingBoundaryCheckPage = nil
                                    pendingBoundaryCheckExpectedID = nil
                                }

                                if startPage > 1, let expectedLastID = expectedPrevLastID {
                                    // Verify the preceding page's boundary comment ID BEFORE applying a resumed page
                                    // so earlier comment deletions shifting unread replies leftward trigger a clean
                                    // rescan from page 1 instead of skipping replies (H11-23).
                                    let prevPage = try await self.github.pages(
                                        "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                        startPage: startPage - 1,
                                        maxPages: 1,
                                        perPage: currentPerPage,
                                        shouldContinue: canContinue
                                    )
                                    guard await canContinue() else { break commentFetchLoop }
                                    let prevDecoded = await decodeRepliesOffMain(prevPage.items)
                                    guard await canContinue() else { break commentFetchLoop }
                                    if prevDecoded.hasMalformed {
                                        hitMalformedDuringProbe = true
                                        break commentFetchLoop
                                    }
                                    if prevDecoded.replies.last?.id == expectedLastID {
                                        unverifiedBoundaryForRateLimit = (page: startPage - 1, expectedID: expectedLastID)
                                        let fetched = try await self.github.pages(
                                            "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                            startPage: startPage,
                                            maxPages: effectiveCommentMaxPages,
                                            perPage: currentPerPage,
                                            boundaryKey: commentBoundaryKey,
                                            emitPartialOnRateLimit: true,
                                            shouldContinue: canContinue
                                        )
                                        // Re-verify `startPage - 1` right after fetching `startPage` in case
                                        // a deletion occurred between the pre-check and the resumed page fetch (H12-02).
                                        let postPrev: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)
                                        do {
                                            postPrev = try await self.github.pages(
                                                "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                                startPage: startPage - 1,
                                                maxPages: 1,
                                                perPage: currentPerPage,
                                                shouldContinue: canContinue
                                            )
                                        } catch FeedbackGitHubError.rateLimited {
                                            // H23-20: Rate limit hit right on post-check: treat the
                                            // fetched pages as tentative with pending boundary check!
                                            throw FeedbackGitHubClient.RateLimitedWithVerifiedPrefix(
                                                items: fetched.items,
                                                nextPage: fetched.nextPage,
                                                lastPageLastRow: fetched.lastPageLastRow
                                            )
                                        }
                                        if let rawPostID = postPrev.lastPageLastRow?["id"] {
                                            guard let postPrevLastID = Self.decodeExactPositiveInt64(rawPostID) else {
                                                hitMalformedDuringProbe = true
                                                break commentFetchLoop
                                            }
                                            guard postPrevLastID == expectedLastID else {
                                                throw FeedbackGitHubError.pageBoundaryDrifted
                                            }
                                        } else {
                                            throw FeedbackGitHubError.pageBoundaryDrifted
                                        }
                                        unverifiedBoundaryForRateLimit = nil
                                        pageResult = fetched
                                    } else {
                                        // Shift detected at resumed boundary: bump scanGeneration, reset tentative watermark, and rescan from page 1.
                                        currentScanGen = FeedbackCommentCursor.checkedNextScanGeneration(after: currentScanGen)
                                        baseMaxDate = nil
                                        baseMaxID = nil
                                        expectedPrevLastID = nil
                                        if startPage == 2 {
                                            if effectiveCommentMaxPages <= 1 || !prevPage.hasMore {
                                                pageResult = prevPage
                                            } else {
                                                // H23-20: Retain reloaded page 1 items and boundary check
                                                // so a rate limit during `rest` never drops page 1!
                                                pendingPrefixItemsBeforeRest = prevPage.items
                                                if let p1Last = prevDecoded.replies.last?.id {
                                                    unverifiedBoundaryForRateLimit = (page: 1, expectedID: p1Last)
                                                }
                                                let rest = try await self.github.pages(
                                                    "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                                    startPage: 2,
                                                    maxPages: effectiveCommentMaxPages - 1,
                                                    perPage: currentPerPage,
                                                    boundaryKey: commentBoundaryKey,
                                                    emitPartialOnRateLimit: true,
                                                    shouldContinue: canContinue
                                                )
                                                // Verify page 1 boundary after fetching page 2+!
                                                let recheckP1: (items: [[String: Any]], hasMore: Bool, nextPage: Int, lastPageLastRow: [String: Any]?)
                                                do {
                                                    recheckP1 = try await self.github.pages(
                                                        "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                                        startPage: 1,
                                                        maxPages: 1,
                                                        perPage: currentPerPage,
                                                        shouldContinue: canContinue
                                                    )
                                                } catch FeedbackGitHubError.rateLimited {
                                                    throw FeedbackGitHubClient.RateLimitedWithVerifiedPrefix(
                                                        items: rest.items,
                                                        nextPage: rest.nextPage,
                                                        lastPageLastRow: rest.lastPageLastRow
                                                    )
                                                }
                                                if let rawRecheckID = recheckP1.lastPageLastRow?["id"] {
                                                    guard let recheckP1Last = Self.decodeExactPositiveInt64(rawRecheckID) else {
                                                        hitMalformedDuringProbe = true
                                                        break commentFetchLoop
                                                    }
                                                    guard recheckP1Last == prevDecoded.replies.last?.id else {
                                                        throw FeedbackGitHubError.pageBoundaryDrifted
                                                    }
                                                } else {
                                                    throw FeedbackGitHubError.pageBoundaryDrifted
                                                }
                                                pendingPrefixItemsBeforeRest = []
                                                unverifiedBoundaryForRateLimit = nil
                                                pageResult = (prevPage.items + rest.items, rest.hasMore, rest.nextPage, rest.lastPageLastRow)
                                            }
                                        } else {
                                            startPage = 1
                                            pageResult = try await self.github.pages(
                                                "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                                startPage: 1,
                                                maxPages: effectiveCommentMaxPages,
                                                perPage: currentPerPage,
                                                boundaryKey: commentBoundaryKey,
                                                emitPartialOnRateLimit: true,
                                                shouldContinue: canContinue
                                            )
                                        }
                                    }
                                } else {
                                    pageResult = try await self.github.pages(
                                        "issues/\(targetIssueNumber)/comments?since=\(sinceISO)",
                                        startPage: startPage,
                                        maxPages: effectiveCommentMaxPages,
                                        perPage: currentPerPage,
                                        boundaryKey: commentBoundaryKey,
                                        emitPartialOnRateLimit: true,
                                        shouldContinue: canContinue
                                    )
                                }
                                break commentFetchLoop
                            } catch FeedbackGitHubError.pageBoundaryDrifted {
                                // Intra-batch or cross-batch deletion drifted a page boundary: discard unverified batch
                                // and restart cleanly from page 1 of the ORIGINAL `sinceISO` with bounded retries (H12-02, H23-20).
                                driftRetries += 1
                                guard driftRetries <= maxDriftRetries else {
                                    throw FeedbackGitHubError.pageBoundaryDrifted
                                }
                                currentScanGen = FeedbackCommentCursor.checkedNextScanGeneration(after: currentScanGen)
                                startPage = 1
                                baseMaxDate = nil
                                baseMaxID = nil
                                expectedPrevLastID = nil
                                pendingBoundaryCheckPage = nil
                                pendingBoundaryCheckExpectedID = nil
                            } catch FeedbackGitHubError.responseTooLarge {
                                // Oversized >4 MiB comment page: step down `per_page` and ALWAYS restart from
                                // page 1 of the SAME `sinceISO` (never reusing a page number across page sizes, H12-20).
                                if let smaller = Self.nextSmallerPerPage(after: currentPerPage) {
                                    currentPerPage = smaller
                                    currentScanGen = FeedbackCommentCursor.checkedNextScanGeneration(after: currentScanGen)
                                    startPage = 1
                                    baseMaxDate = nil
                                    baseMaxID = nil
                                    expectedPrevLastID = nil
                                    pendingBoundaryCheckPage = nil
                                    pendingBoundaryCheckExpectedID = nil
                                } else {
                                    exhaustedOversizedPage = true
                                    break commentFetchLoop
                                }
                            }
                        }
                        guard await canContinue() else { break }
                        // H22-50: Recheck incident & Issue ownership IMMEDIATELY after suspension
                        // and BEFORE any branch that mutates cursors, counters, or row failures!
                        guard self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber else {
                            continue
                        }
                        if hitMalformedDuringProbe {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                            continue
                        }
                        if exhaustedOversizedPage {
                            // Even per_page=1 exceeded the 4 MiB response cap: persist overLimit with explicit
                            // Issue link recovery stamped with `targetIssueNumber` instead of stalling (H12-20, H22-50).
                            self.pendingClearedCommentCursors.removeValue(forKey: incidentID)
                            self.state.updateCommentCursor(
                                incident: incidentID,
                                issueNumber: targetIssueNumber,
                                cursor: FeedbackCommentCursor(
                                    sinceISO: sinceISO,
                                    nextPage: 1,
                                    maxScannedDate: baseMaxDate,
                                    maxScannedID: baseMaxID,
                                    lastPageLastCommentID: nil,
                                    scanGeneration: FeedbackCommentCursor.checkedNextScanGeneration(after: currentScanGen),
                                    overLimit: true,
                                    perPage: 1
                                )
                            )
                            acceptedLocalMutations = true
                            self.hasUnsavedSessionChanges = true
                            self.persistRevision &+= 1
                            skippedOverLimitCount += 1
                            let key = "This Issue has comments too large to sync automatically. Open it on GitHub to check for newer replies."
                            self.recordFailure(
                                key: .commentSyncLimit(incidentID),
                                stage: "follow-up-sync",
                                error: FeedbackGitHubError.responseTooLarge,
                                messageKey: key,
                                recoveryTitle: "Open on GitHub",
                                issueNumber: targetIssueNumber
                            )
                            continue
                        }
                        guard let pageResult else { continue }
                        // Decode comment rows off `@MainActor` (H9-54) without head-of-line blocking behind `persistenceQueue`, while keeping strict atomic validation (H7-13).
                        let decodedBatch = await decodeRepliesOffMain(pageResult.items)
                        guard await canContinue() else { break }
                        guard self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber else {
                            continue
                        }
                        if decodedBatch.hasMalformed {
                            anyError = true
                            lastSyncError = FeedbackGitHubError.invalidData
                            continue
                        }
                        // Compute watermark across ALL validated comments (including author-only rows)
                        // so completed author-only scans advance incrementally instead of looping (H10-34).
                        var batchMaxDate: Date? = baseMaxDate
                        var batchMaxID: Int64? = baseMaxID
                        for r in decodedBatch.replies {
                            if let existingDate = batchMaxDate {
                                if r.createdAt > existingDate {
                                    batchMaxDate = r.createdAt
                                    batchMaxID = r.id
                                } else if r.createdAt == existingDate {
                                    batchMaxID = max(batchMaxID ?? r.id, r.id)
                                }
                            } else {
                                batchMaxDate = r.createdAt
                                batchMaxID = r.id
                            }
                        }
                        self.state.merge(number: targetIssueNumber, replies: decodedBatch.replies, compact: false)
                        let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                        if pageResult.hasMore {
                            self.pendingClearedCommentCursors.removeValue(forKey: incidentID)
                            let hitLimit = pageResult.nextPage > maxAllowedPage
                            self.state.updateCommentCursor(
                                incident: incidentID,
                                issueNumber: targetIssueNumber,
                                cursor: FeedbackCommentCursor(
                                    sinceISO: sinceISO,
                                    nextPage: min(pageResult.nextPage, maxAllowedPage),
                                    maxScannedDate: batchMaxDate,
                                    maxScannedID: batchMaxID,
                                    lastPageLastCommentID: decodedBatch.replies.last?.id ?? cursor?.lastPageLastCommentID,
                                    scanGeneration: currentScanGen,
                                    overLimit: hitLimit,
                                    perPage: currentPerPage
                                )
                            )
                            if hitLimit {
                                // Never write page 10,001 or corrupt disk state; expose explicit recovery instead (H11-30).
                                let key = "This Issue has too many comments to sync automatically. Open it on GitHub to check for newer replies."
                                self.recordFailure(
                                    key: .commentSyncLimit(incidentID),
                                    stage: "follow-up-sync",
                                    error: nil,
                                    messageKey: key,
                                    recoveryTitle: "Open on GitHub",
                                    issueNumber: targetIssueNumber
                                )
                            } else {
                                self.clearFailure(for: .commentSyncLimit(incidentID))
                                anyHasMorePages = true
                            }
                        } else {
                            self.adaptiveCommentBatchCapByIncident.removeValue(forKey: incidentID)
                            self.clearFailure(for: .commentSyncLimit(incidentID))
                            if let priorCursor = cursor {
                                self.pendingClearedCommentCursors[incidentID] = FeedbackClearedCursorMarker(
                                    sinceISO: priorCursor.sinceISO,
                                    observedScanGeneration: max(priorCursor.effectiveScanGeneration, currentScanGen)
                                )
                            }
                            self.state.updateCommentCursor(incident: incidentID, issueNumber: targetIssueNumber, cursor: nil)
                            if let finalDate = batchMaxDate, let finalID = batchMaxID {
                                self.state.advanceCommentScanWatermark(number: targetIssueNumber, maxDate: finalDate, maxID: finalID)
                            }
                        }
                        acceptedLocalMutations = true
                        self.hasUnsavedSessionChanges = true
                        self.persistRevision &+= 1
                        anySuccess = true
                    } catch let partial as FeedbackGitHubClient.RateLimitedWithVerifiedPrefix {
                        // H22-56 / H23-20: Include any reloaded page-1 restart prefix, persist any
                        // unverified pre-throttle boundary check across cooldown so a shifted reply
                        // is never skipped permanently, lower the next batch cap, and rotate fairly!
                        if await canContinue(),
                           self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber {
                            let combinedPartialItems = pendingPrefixItemsBeforeRest + partial.items
                            let decodedPartial = await decodeRepliesOffMain(combinedPartialItems)
                            if await canContinue(),
                               !decodedPartial.hasMalformed,
                               self.state.reports.first(where: { $0.incident == incidentID })?.issue?.number == targetIssueNumber {
                                var partialMaxDate = baseMaxDate
                                var partialMaxID = baseMaxID
                                for r in decodedPartial.replies {
                                    if let existingDate = partialMaxDate {
                                        if r.createdAt > existingDate {
                                            partialMaxDate = r.createdAt
                                            partialMaxID = r.id
                                        } else if r.createdAt == existingDate {
                                            partialMaxID = max(partialMaxID ?? r.id, r.id)
                                        }
                                    } else {
                                        partialMaxDate = r.createdAt
                                        partialMaxID = r.id
                                    }
                                }
                                self.state.merge(number: targetIssueNumber, replies: decodedPartial.replies, compact: false)
                                let maxAllowedPage = FeedbackFollowUpState.maxPersistedPaginationPage
                                let hitLimit = partial.nextPage > maxAllowedPage
                                self.pendingClearedCommentCursors.removeValue(forKey: incidentID)
                                self.state.updateCommentCursor(
                                    incident: incidentID,
                                    issueNumber: targetIssueNumber,
                                    cursor: FeedbackCommentCursor(
                                        sinceISO: sinceISO,
                                        nextPage: min(partial.nextPage, maxAllowedPage),
                                        maxScannedDate: partialMaxDate,
                                        maxScannedID: partialMaxID,
                                        lastPageLastCommentID: decodedPartial.replies.last?.id ?? cursor?.lastPageLastCommentID,
                                        scanGeneration: currentScanGen,
                                        overLimit: hitLimit,
                                        perPage: currentPerPage,
                                        pendingBoundaryCheckPage: unverifiedBoundaryForRateLimit?.page ?? pendingBoundaryCheckPage,
                                        pendingBoundaryCheckExpectedID: unverifiedBoundaryForRateLimit?.expectedID ?? pendingBoundaryCheckExpectedID
                                    )
                                )
                                let pagesCollected = max(1, partial.nextPage - startPage)
                                self.adaptiveCommentBatchCapByIncident[incidentID] = pagesCollected
                                acceptedLocalMutations = true
                                self.hasUnsavedSessionChanges = true
                                self.persistRevision &+= 1
                                rateLimitedAfterPartialProgress = true
                            }
                        }
                        didRateLimitComment = true
                        rateLimited = true
                        anyError = true
                        break
                    } catch FeedbackGitHubError.cancelled, is CancellationError {
                        didCancelComment = true
                        break
                    } catch FeedbackGitHubError.rateLimited {
                        didRateLimitComment = true
                        rateLimited = true
                        anyError = true
                        break
                    } catch {
                        anyError = true
                        lastSyncError = error
                    }
                }
            }

            // Alternate starting phase across rate-limited runs so neither unlinked discovery nor
            // linked comment polling can starve the other (H14-22).
            let hasDiscoveryWork = self.state.reports.contains { report in
                guard report.issue == nil, !report.isAutomaticDiscoveryDisabledByExclusionOverflow else { return false }
                if let p = report.discoveryProgress { return !p.overLimit }
                return true
            }
            let hasCommentWork = self.state.reports.contains { $0.issue != nil }
            let startWithComments = self.prioritizeCommentPollingNext && hasCommentWork
            if startWithComments {
                await runLinkedCommentsPhase()
                if acceptedLocalMutations {
                    _ = await persistAcceptedPhaseNow()
                    acceptedLocalMutations = false
                }
                if rateLimited {
                    if hasDiscoveryWork {
                        self.prioritizeCommentPollingNext = false
                    }
                } else if await canContinue() {
                    self.prioritizeCommentPollingNext = false
                    let discovered = await runDiscoveryPhase()
                    if rateLimited && hasCommentWork {
                        self.prioritizeCommentPollingNext = true
                    } else if !discovered.isEmpty, await canContinue() {
                        await runLinkedCommentsPhase(onlyIncidents: Set(discovered))
                    }
                }
            } else {
                _ = await runDiscoveryPhase()
                if rateLimited {
                    if hasCommentWork {
                        self.prioritizeCommentPollingNext = true
                    }
                } else if await canContinue() {
                    await runLinkedCommentsPhase()
                    if rateLimited && hasDiscoveryWork {
                        self.prioritizeCommentPollingNext = false
                    }
                }
            }

            // If network fetching was disabled/cancelled mid-refresh AFTER accepting local Phase 2 merges,
            // persist those accepted local changes before exiting so nothing is lost (H9-28, H11-07).
            if !(await canContinue()) {
                if acceptedLocalMutations && !self.freezingMergesForTermination {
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
            // Submit reply notifications ONLY when history persistence succeeded so failed disk saves
            // never emit dead notifications recorded in UserDefaults dedup log (H10-37).
            // R45 Host F-12: Even if disk save fails, still reconcile already-delivered notifications
            // against the accepted in-memory unread set so purged self-replies never stay stale.
            if saved {
                self.notifyNewReplies()
            } else {
                self.reconcileDeliveredNotificationsWithUnread()
            }
            if hadError {
                await self.github.markRefreshBackoff()
                guard await canContinue() else { return }
                if rateLimited, let until = await self.github.activeRateLimitUntil(), until > self.now() {
                    guard await canContinue() else { return }
                    self.rateLimitedUntil = until
                    self.presentRateLimitedSyncStatus(until: until, error: capturedSyncError)
                } else {
                    guard await canContinue() else { return }
                    self.rateLimitedUntil = nil
                    let key = "Could not check replies. Existing reminders are preserved; checking will resume later."
                    if saved || !hadSuccess {
                        self.setStatusKey(key, for: .replySync)
                    }
                    self.recordFailure(key: .replySync, stage: "follow-up-sync", error: capturedSyncError, messageKey: key, recoveryTitle: "Check Now")
                }
            } else if (skippedOverLimitCount > 0 || skippedOverLimitDiscoveryCount > 0 || skippedOverflowDiscoveryCount > 0) && !hadSuccess && !hasMore {
                self.rateLimitedUntil = nil
                // All tracked Issues/reports were skipped due to automatic sync/discovery limits
                // or exclusion overflow: NEVER promise continued checking or say "Replies checked." (H12-28, H15-19, H33-23).
                self.clearFailure(for: .replySync)
                if saved && !self.pendingForcedRefresh {
                    let overLimitKey: String
                    if skippedOverLimitCount > 0 {
                        overLimitKey = "Skipped Issues that exceed the automatic comment limit. Open them on GitHub to check for newer replies."
                    } else if skippedOverLimitDiscoveryCount > 0 {
                        overLimitKey = "Too many recent Issues to auto-match; paste the Issue link below."
                    } else {
                        overLimitKey = "Automatic matching is disabled for reports with many unlinked Issues; paste the Issue link below."
                    }
                    self.setStatusKey(overLimitKey, for: .replySync)
                }
            } else {
                self.rateLimitedUntil = nil
                self.clearFailure(for: .replySync)
                await self.github.markRefreshSucceeded()
                guard await canContinue() else { return }
                // Avoid reporting "Replies checked." prematurely when a follow-up forced check for a newly switched Issue is queued (H8-17).
                if saved && !self.pendingForcedRefresh {
                    let statusKey: String
                    if skippedOverLimitCount > 0 {
                        statusKey = "Checked remaining Issues; some Issues exceed the automatic comment limit and were skipped."
                    } else if hasMore {
                        statusKey = "More replies remain; checking will continue shortly."
                    } else if skippedOverLimitDiscoveryCount > 0 {
                        statusKey = "Checked linked Issues; paste the Issue link below for reports that exceeded automatic matching."
                    } else if skippedOverflowDiscoveryCount > 0 {
                        statusKey = "Checked linked Issues; paste the Issue link below for reports that require manual linking."
                    } else {
                        statusKey = "Replies checked. Unread reminders stay until you click them."
                    }
                    self.setStatusKey(statusKey, for: .replySync)
                }
            }
        }
    }

    private nonisolated static let threadLocalISO8601FormatterKey = "com.xykong.Markdown.FeedbackFollowUpController.iso8601Formatter"

    private nonisolated static func date(_ value: Any?) -> Date? {
        guard let str = value as? String, !str.isEmpty else { return nil }
        let dict = Thread.current.threadDictionary
        let formatter: ISO8601DateFormatter
        if let existing = dict[threadLocalISO8601FormatterKey] as? ISO8601DateFormatter {
            formatter = existing
        } else {
            let created = ISO8601DateFormatter()
            dict[threadLocalISO8601FormatterKey] = created
            formatter = created
        }
        return formatter.date(from: str)
    }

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
        pendingIncidents: Set<UUID>,
        excludedIssuesByIncident: [UUID: Set<Int>] = [:]
    ) -> (matches: [UUID: [FeedbackIssue]], ambiguous: Set<UUID>, hasMalformed: Bool) {
        var matches: [UUID: [FeedbackIssue]] = [:]
        var ambiguous = Set<UUID>()
        var hasMalformed = false
        for raw in rows where raw["pull_request"] == nil {
            if let decoded = Self.issue(raw) {
                let markers = extractIncidentMarkers(from: decoded.body)
                if markers.count > 1 {
                    // A single Issue containing multiple distinct Incident markers does not uniquely identify
                    // any one report; mark all matching pending incidents ambiguous for manual linking (H11-24).
                    ambiguous.formUnion(markers.intersection(pendingIncidents))
                } else {
                    for id in markers where pendingIncidents.contains(id) {
                        // H25-18: Never auto-match an Issue explicitly unlinked from this report.
                        if excludedIssuesByIncident[id]?.contains(decoded.number) == true {
                            continue
                        }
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

    /// Single exact positive 64-bit integer decoder shared across issue rows, comment rows,
    /// intra-batch boundary keys, and post-fetch page rechecks, rejecting CFBoolean, floating-point
    /// values (e.g. `42.5`), non-positive values, and unsigned overflow above `Int64.max` (R41 F-17).
    nonisolated static func decodeExactPositiveInt64(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let objCType = String(cString: num.objCType)
            switch objCType {
            case "d", "f":
                return nil
            case "Q":
                let u = num.uint64Value
                guard u > 0, u <= UInt64(Int64.max) else { return nil }
                return Int64(u)
            default:
                let v = num.int64Value
                return v > 0 ? v : nil
            }
        }
        if let v = raw as? Int64 { return v > 0 ? v : nil }
        if let v = raw as? Int { return v > 0 ? Int64(v) : nil }
        return nil
    }

    nonisolated static func decodeExactPositiveInt(_ raw: Any?) -> Int? {
        guard let v = decodeExactPositiveInt64(raw), let narrowed = Int(exactly: v) else { return nil }
        return narrowed
    }

    private nonisolated static func issue(_ raw: [String: Any]) -> FeedbackIssue? {
        guard let number = Self.decodeExactPositiveInt(raw["number"]),
              let title = raw["title"] as? String,
              let created = date(raw["created_at"]) else { return nil }
        // H22-51: Distinguish explicitly supported empty-body representations ("" or JSON null)
        // from missing or wrong-typed bodies (e.g. object/array/number) so discovery never infers
        // uniqueness from uninspectable malformed non-PR Issue rows!
        let parsedBody: String
        guard let rawBody = raw["body"] else { return nil }
        if let strBody = rawBody as? String {
            parsedBody = strBody
        } else if rawBody is NSNull {
            parsedBody = ""
        } else {
            return nil
        }
        let rawLogin = ((raw["user"] as? [String: Any])?["login"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Store canonical empty string for missing/ghost logins instead of localized UI text so author identity
        // never depends on UI language and unknown-author replies are not suppressed as self-authored (H11-25).
        let author = (rawLogin?.isEmpty == false) ? rawLogin! : ""
        return FeedbackIssue(number: number, title: String(title.prefix(500)), body: parsedBody, author: author, createdAt: created)
    }
    private nonisolated static func reply(_ raw: [String: Any]) -> FeedbackReply? {
        guard let id = Self.decodeExactPositiveInt64(raw["id"]),
              let created = date(raw["created_at"]) else { return nil }
        // F-13: Match `issue(_:)` body validation so unexpected non-string/non-null `body`
        // values (or missing `body`) fail as a malformed page instead of silently synthesizing
        // a blank reply and advancing the comment scan watermark past the corrupted comment!
        let parsedBody: String
        guard let rawBody = raw["body"] else { return nil }
        if let strBody = rawBody as? String {
            parsedBody = String(strBody.prefix(4000))
        } else if rawBody is NSNull {
            parsedBody = ""
        } else {
            return nil
        }
        let rawLogin = ((raw["user"] as? [String: Any])?["login"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (rawLogin?.isEmpty == false) ? rawLogin! : ""
        return FeedbackReply(
            id: id,
            author: author,
            body: parsedBody,
            createdAt: created,
            updatedAt: date(raw["updated_at"])
        )
    }

    /// Prunes recorded failed notification attempts against currently tracked unread replies so
    /// unlinking, untracking, or disabling reply checks never leaves an unresolvable Try Again banner
    /// or retains a resolved issue's stale incident on the aggregate banner (H21-15, R44 Host F-15).
    private func pruneFailedNotificationAttempts() {
        guard !failedNotificationAttemptByIssue.isEmpty else { return }
        if !effectiveEnabled {
            failedNotificationAttemptByIssue.removeAll()
        } else {
            let liveUnreadByIssue = Dictionary(grouping: state.unread, by: { $0.issue.number })
            failedNotificationAttemptByIssue = failedNotificationAttemptByIssue.filter { issueNumber, entry in
                liveUnreadByIssue[issueNumber]?.contains(where: { $0.id == entry.targetID }) == true
            }
        }
        if failedNotificationAttemptByIssue.isEmpty {
            clearFailure(for: .notificationDelivery)
            clearStatus(for: .notificationDelivery)
        } else if let currentBanner = scopedFailures[.notificationDelivery] {
            let currentStillLive = failedNotificationAttemptByIssue.values.contains {
                $0.failure.incident.id == currentBanner.incident.id
            }
            if !currentStillLive,
               let surviving = failedNotificationAttemptByIssue.values.max(by: { $0.attemptSeq < $1.attemptSeq }) {
                scopedFailures[.notificationDelivery] = surviving.failure
                setStatusKey(surviving.failure.messageKey, for: .notificationDelivery)
            }
        } else if let surviving = failedNotificationAttemptByIssue.values.max(by: { $0.attemptSeq < $1.attemptSeq }) {
            scopedFailures[.notificationDelivery] = surviving.failure
            setStatusKey(surviving.failure.messageKey, for: .notificationDelivery)
        }
    }

    /// Reconciles the `.replySync` rate-limit banner's recovery action whenever Issue associations
    /// change so unlinking or untracking an Issue never leaves a stale Issue URL target (H21-13).
    private func reconcileRateLimitBannerTarget() {
        guard let existing = scopedFailures[.replySync],
              case .openLinkedIssue(let incident, let url) = existing.primaryAction else { return }
        let stillLinked = state.reports.contains { $0.incident == incident && $0.issue?.url == url }
        guard !stillLinked else { return }
        let recoveryTitle: String
        let action: FollowUpFailure.PrimaryAction
        if let linked = primaryLinkedIssueForRateLimitFallback {
            recoveryTitle = "Open on GitHub"
            action = .openLinkedIssue(incident: linked.incident, url: linked.url)
        } else {
            recoveryTitle = "Open GitHub Issues"
            action = .openGitHubIssuesPage
        }
        scopedFailures[.replySync] = FollowUpFailure(
            key: existing.key,
            incident: existing.incident,
            messageKey: existing.messageKey,
            messageArgs: existing.messageArgs,
            recoveryTitle: recoveryTitle,
            primaryAction: action
        )
    }

    /// R62 H-F05: Defers unread-based notification reconciliation and delivery while initial
    /// history is loading or unavailable, replaying once history loads or recovers cleanly.
    private var pendingNotificationReconciliationAfterHistoryLoad = false

    /// R45 Host F-12 & R62 H-F05: Reconciles delivered Notification Center owners against the
    /// current unread set so any issue whose previously notified reply was purged has its stale
    /// notification retired immediately while retaining alerts still owned by an active unread
    /// reply. Explicit disable (`!effectiveEnabled`) always retires immediately; unread-based
    /// pruning waits until persisted history has loaded cleanly.
    private func reconcileDeliveredNotificationsWithUnread() {
        guard !activeNotificationOwnerByIssue.isEmpty else { return }
        if !effectiveEnabled {
            for issueNumber in activeNotificationOwnerByIssue.keys.sorted() {
                retireIssueNotification(issueNumber: issueNumber)
            }
            return
        }
        if isLoadingInitialHistory || historyUnavailable {
            pendingNotificationReconciliationAfterHistoryLoad = true
            return
        }
        let liveUnreadByIssue = Dictionary(grouping: state.unread, by: { $0.issue.number })
        let orphanedIssues: [Int] = activeNotificationOwnerByIssue.compactMap { issueNumber, owner in
            guard let items = liveUnreadByIssue[issueNumber],
                  items.contains(where: { $0.id == owner.replyID }) else {
                return issueNumber
            }
            return nil
        }
        for issueNumber in orphanedIssues {
            retireIssueNotification(issueNumber: issueNumber)
        }
    }

    func notifyNewReplies() {
        pruneFailedNotificationAttempts()
        reconcileDeliveredNotificationsWithUnread()
        guard (systemNotificationsAvailable || notificationAdder != nil), effectiveEnabled else { return }
        if isLoadingInitialHistory || historyUnavailable {
            pendingNotificationReconciliationAfterHistoryLoad = true
            return
        }
        if deferDefaultsIO && !isNotifiedLogResolved {
            // R59 H-F05: Hold notification scheduling until `feedback.notifiedReplies` is
            // authoritatively loaded so a slow startup read never fires duplicate notifications
            // or overwrites prior deduplication history.
            pendingNotifyNewRepliesAfterLogResolution = true
            refreshFollowRepliesPreferenceAsync(includeCaches: true)
            return
        }
        let grouped = Dictionary(grouping: state.unread, by: { $0.issue.number })
        let sentSet = Set(notifiedLog)
        for (issueNumber, items) in grouped {
            // Use the SAME newest unread reply for notification click target, in-flight guard, and dedup log (H6-20).
            // Only notify replies confirmed persisted on disk so failed history saves never emit dead alerts (H10-37).
            guard let target = items.last,
                  persistedReplyIDsByIssue[issueNumber]?.contains(target.reply.id) == true,
                  !sentSet.contains(target.id),
                  !inFlightNotificationIDs.contains(target.id) else { continue }
            inFlightNotificationIDs.insert(target.id)
            notificationAttemptSequence &+= 1
            let attemptSeq = notificationAttemptSequence
            latestNotificationAttemptSeqByIssue[issueNumber] = attemptSeq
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
                    // Record dedup ID only after the notification system confirms acceptance; compare
                    // acceptance and failure strictly by monotonic attempt sequence and exact target ID
                    // so a previously accepted higher reply ID never suppresses a newer failed delivery
                    // attempt for a remaining unread reply, while late failures from older attempts stay suppressed (H11-26, H12-11, H13-17, H14-21).
                    if let error {
                        let alreadyDeliveredThisTarget = self.notifiedLog.contains(targetID)
                        let supersededByAcceptedAttempt = (self.latestAcceptedAttemptSeqByIssue[issueNumber] ?? 0) > attemptSeq
                        let supersededByNewerAttempt = (self.latestNotificationAttemptSeqByIssue[issueNumber] ?? 0) > attemptSeq
                        if !alreadyDeliveredThisTarget && !supersededByAcceptedAttempt && !supersededByNewerAttempt,
                           self.effectiveEnabled,
                           self.state.unread.contains(where: { $0.id == targetID }) {
                            let key = "Could not deliver reply notification. Check notification settings or try again."
                            self.setStatusKey(key, for: .notificationDelivery)
                            self.recordFailure(
                                key: .notificationDelivery,
                                stage: "follow-up-notifications-delivery",
                                error: error,
                                messageKey: key,
                                recoveryTitle: "Try Again",
                                issueNumber: issueNumber
                            )
                            if let capturedFailure = self.scopedFailures[.notificationDelivery] {
                                self.failedNotificationAttemptByIssue[issueNumber] = FailedNotificationAttempt(
                                    targetID: targetID,
                                    attemptSeq: attemptSeq,
                                    failure: capturedFailure
                                )
                            }
                        }
                    } else {
                        // H22-57 / H23-22: Recheck eligibility before recording in `notifiedLog`;
                        // track current notification owner per Issue so a late obsolete callback
                        // NEVER retires a newer accepted alert for the same Issue!
                        let stillEligible = self.effectiveEnabled
                            && self.state.unread.contains(where: { $0.id == targetID && $0.issue.number == issueNumber })
                        if stillEligible {
                            if self.deferDefaultsIO && !self.isNotifiedLogResolved {
                                self.locallyAcceptedNotifiedIDsBeforeHydration.append(targetID)
                            }
                            self.notifiedLog = Self.appendNotifiedID(targetID, to: self.notifiedLog, limit: 1000)
                            if (self.latestAcceptedAttemptSeqByIssue[issueNumber] ?? 0) <= attemptSeq {
                                self.recordActiveNotificationOwner(replyID: targetID, attemptSeq: attemptSeq, forIssue: issueNumber)
                            }
                            self.latestAcceptedAttemptSeqByIssue[issueNumber] = max(
                                self.latestAcceptedAttemptSeqByIssue[issueNumber] ?? 0,
                                attemptSeq
                            )
                        } else {
                            let issueHasEligibleUnread = self.effectiveEnabled
                                && self.state.unread.contains(where: { $0.issue.number == issueNumber })
                            let ownedByNewerAttempt = (self.latestNotificationAttemptSeqByIssue[issueNumber] ?? 0) > attemptSeq
                                || (self.activeNotificationOwnerByIssue[issueNumber].map { $0.attemptSeq > attemptSeq } ?? false)
                            if !ownedByNewerAttempt || !issueHasEligibleUnread {
                                self.retireIssueNotification(issueNumber: issueNumber)
                            }
                        }
                        if let existingFailure = self.failedNotificationAttemptByIssue[issueNumber],
                           existingFailure.attemptSeq <= attemptSeq {
                            self.failedNotificationAttemptByIssue.removeValue(forKey: issueNumber)
                        }
                        self.pruneFailedNotificationAttempts()
                        if self.failedNotificationAttemptByIssue.isEmpty {
                            self.clearFailure(for: .notificationDelivery)
                            self.clearStatus(for: .notificationDelivery)
                        }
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

    /// Evaluates foreground notification presentation eligibility on `@MainActor` so unlinked,
    /// untracked, or disabled replies are suppressed without retiring a newer accepted alert for
    /// another eligible unread reply on the same Issue (H22-57, H23-22).
    func presentationOptionsForNotificationForTesting(replyID: String, issueNumber: Int? = nil) -> UNNotificationPresentationOptions {
        guard effectiveEnabled,
              state.unread.contains(where: { $0.id == replyID }) else {
            if let issueNumber {
                let issueHasEligibleUnread = effectiveEnabled
                    && state.unread.contains(where: { $0.issue.number == issueNumber })
                let ownedByAnotherReply = activeNotificationOwnerByIssue[issueNumber].map { $0.replyID != replyID } ?? false
                if !ownedByAnotherReply || !issueHasEligibleUnread {
                    retireIssueNotification(issueNumber: issueNumber)
                }
            }
            return []
        }
        return [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let replyID = notification.request.content.userInfo["reply"] as? String
        let identifier = notification.request.identifier
        let issueNumber: Int? = identifier.hasPrefix("issue-") ? Int(identifier.dropFirst("issue-".count)) : nil
        Task { @MainActor [weak self] in
            guard let self else {
                completionHandler([])
                return
            }
            if let replyID {
                completionHandler(self.presentationOptionsForNotificationForTesting(replyID: replyID, issueNumber: issueNumber))
            } else {
                completionHandler(self.effectiveEnabled ? [.banner, .sound] : [])
            }
        }
    }

    /// Handles a reply notification click, queuing it while initial history load is in flight and
    /// opening My Feedback + refreshing if history failed to load or the clicked reply isn't local yet (H9-29, H10-37).
    func handleNotificationClick(replyID: String) {
        if isLoadingInitialHistory {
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
            if !open(item) {
                focusedReplyID = item.id
                show()
            }
        } else {
            show()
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

    /// Updates localized status text, failure banners, retained window title, and layout direction when UI language changes (H10-54, H11-38, H12-25, H17-22).
    func applyLocalizationToWindow() {
        if let key = statusMessageKey {
            isUpdatingManagedStatus = true
            if key == Self.rateLimitStatusMessageKey {
                if let until = rateLimitedUntil {
                    let retryTime = Self.formattedRateLimitTime(until)
                    status = String(format: ErrorFeedback.text(key), retryTime)
                } else {
                    statusMessageKey = nil
                    statusOperationKey = nil
                    status = ""
                }
            } else if !statusMessageArgs.isEmpty {
                let template = ErrorFeedback.text(key)
                if statusMessageArgs.count == 1 {
                    status = String(format: template, statusMessageArgs[0])
                } else {
                    status = String(format: template, arguments: statusMessageArgs.map { $0 as CVarArg })
                }
            } else {
                status = ErrorFeedback.text(key)
            }
            isUpdatingManagedStatus = false
        }
        objectWillChange.send()
        guard let window else { return }
        window.title = ErrorFeedback.text("My Feedback")
        // R43 Host F-10: Use in-memory cached UI language on MainActor window layout so slow
        // preference storage never blocks opening or relocalizing My Feedback.
        let lang = ErrorFeedback.preferenceProvider().cachedUILanguage
        window.contentView?.userInterfaceLayoutDirection = InterfaceLayoutDirection.appKit(for: lang)
    }

    private static let rateLimitStatusMessageKey = "GitHub rate limit reached. Checking will resume after %@."
    private static let manualLinkRateLimitMessageKey = "GitHub rate limit reached. Wait until %@ and select Link Issue again."
    static let githubIssuesListURL = URL(string: "https://github.com/xykong/flux-markdown/issues")!
    static let githubIssuesListLinkKey = "github-issues-list"

    private static func formattedRateLimitTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Formats the active GitHub rate-limit retry time and binds a single coherent recovery model
    /// (title + action) for both linked and unlinked reports so clicking the banner always matches
    /// its visible label and live language switches re-localize the status (H16-21, H17-22).
    private func presentRateLimitedSyncStatus(until: Date, error: Error? = nil) {
        let retryTime = Self.formattedRateLimitTime(until)
        let msgKey = Self.rateLimitStatusMessageKey
        let formatted = String(format: ErrorFeedback.text(msgKey), retryTime)
        isUpdatingManagedStatus = true
        statusMessageKey = msgKey
        statusOperationKey = .replySync
        status = formatted
        isUpdatingManagedStatus = false
        let recoveryTitle: String
        let action: FollowUpFailure.PrimaryAction
        if let linked = primaryLinkedIssueForRateLimitFallback {
            recoveryTitle = "Open on GitHub"
            action = .openLinkedIssue(incident: linked.incident, url: linked.url)
        } else {
            recoveryTitle = "Open GitHub Issues"
            action = .openGitHubIssuesPage
        }
        recordFailure(
            key: .replySync,
            stage: "follow-up-sync",
            error: error,
            messageKey: msgKey,
            messageArgs: [retryTime],
            recoveryTitle: recoveryTitle,
            primaryAction: action
        )
    }

    /// Executes the exact primary recovery action bound to `failure` so the visible button label
    /// and runtime behavior never diverge across clock boundaries (H17-22).
    func performBannerPrimaryAction(for failure: FollowUpFailure) {
        switch failure.primaryAction {
        case .openLinkedIssue(let incident, let url):
            if state.reports.contains(where: { $0.incident == incident && $0.issue?.url == url }) {
                _ = openIssueURL(url, forIncident: incident)
                return
            }
            // The Issue was unlinked or untracked after this banner was captured: reconcile and
            // fall back to a currently linked Issue or the GitHub Issues list so the user always
            // gets an accurate destination and visible selectable fallback (H21-13).
            reconcileRateLimitBannerTarget()
            if let linked = primaryLinkedIssueForRateLimitFallback {
                _ = openIssueURL(linked.url, forIncident: linked.incident)
                return
            }
            performBannerPrimaryAction(for: FollowUpFailure(
                key: .githubIssuesListOpen,
                incident: failure.incident,
                messageKey: failure.messageKey,
                recoveryTitle: "Open GitHub Issues",
                primaryAction: .openGitHubIssuesPage
            ))
            return
        case .openGitHubIssuesPage:
            let issuesURL = Self.githubIssuesListURL
            let copyKey = Self.githubIssuesListLinkKey
            if openURL(issuesURL) {
                failedCopyLinks.removeValue(forKey: copyKey)
                clearFailure(for: .copyLink(copyKey))
                clearFailure(for: .githubIssuesListOpen)
                clearStatus(for: .githubIssuesListOpen)
                clearStatus(for: .copyLink(copyKey))
            } else {
                let msgKey = "Could not open GitHub in your browser. Copy the link below to open it manually."
                failedCopyLinks[copyKey] = issuesURL
                setStatusKey(msgKey, for: .githubIssuesListOpen)
                recordFailure(
                    key: .githubIssuesListOpen,
                    kind: .browser,
                    stage: "follow-up-open-issue",
                    error: nil,
                    messageKey: msgKey,
                    recoveryTitle: "Open GitHub Issues",
                    primaryAction: .openGitHubIssuesPage
                )
            }
            return
        case .refreshAttachments:
            reloadAttachmentJobs()
            return
        case .retryDeleteAttachment, .defaultForKey:
            break
        }
        switch failure.key {
        case .historyLoad:
            retryLoadHistoryAndMergeAsync()
        case .historySave:
            retrySaveAsync()
        case .replySync:
            if effectiveEnabled {
                refresh(force: true)
            } else {
                clearFailure(for: .replySync)
                setStatusKey("Automatic reply checks are off. Turn on \"Check my submitted Issues for replies\" above to check now.")
            }
        case .githubIssuesListOpen:
            performBannerPrimaryAction(for: FollowUpFailure(
                key: .githubIssuesListOpen,
                incident: failure.incident,
                messageKey: failure.messageKey,
                recoveryTitle: failure.recoveryTitle,
                primaryAction: .openGitHubIssuesPage
            ))
        case .notificationAuthorization:
            askNotifications()
        case .notificationSettings:
            openNotificationSettings()
        case .notificationDelivery:
            notifyNewReplies()
        case .attachmentScan, .attachmentDelete, .attachmentReview:
            reloadAttachmentJobs()
        case .attachmentUnreadable, .attachmentDamaged, .attachmentDiscard, .commentSyncLimit, .issueOpen, .replyOpen, .manualLink, .conflictResolve, .copyLink, .copyReplyLink:
            break
        }
    }

    var primaryLinkedIssueForRateLimitFallback: (incident: UUID, url: URL)? {
        guard let report = state.reports.first(where: { $0.issue != nil }),
              let issue = report.issue else { return nil }
        return (report.incident, issue.url)
    }

    var isRateLimitActiveNow: Bool {
        if let until = rateLimitedUntil, until > now() { return true }
        return false
    }

    internal var isSyncingForTesting: Bool { syncing }

    internal func makeFollowUpHostingViewForTesting() -> NSView {
        NSHostingView(rootView: FeedbackFollowUpView(controller: self))
    }

    func show() {
        consumePendingDirectRegistrations()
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
        applyLocalizationToWindow()
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
        refresh(force: true)
    }
}

/// Shared contextual failure banner reused across top-level notices AND inline attachment/reply/link rows
/// so every failure includes the reporting disclosure, diagnostic review option, and dismiss action (H9-50, H9-52).
private struct FollowUpFailureBannerView: View {
    let failure: FollowUpFailure
    var primaryTitleOverride: String? = nil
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
                    Button(ErrorFeedback.text(primaryTitleOverride ?? failure.recoveryTitle), action: primaryAction)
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
    @ObservedObject private var preference = AppearancePreference.shared
    @State private var links: [UUID: String] = [:]
    var body: some View {
        ScrollViewReader { proxy in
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
                            .disabled(!controller.isCheckNowActionEnabled)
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
                    if !controller.isCheckNowActionEnabled {
                        Text(ErrorFeedback.text("Automatic reply checks are off. Turn on \"Check my submitted Issues for replies\" above to check now."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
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
                            controller.performBannerPrimaryAction(for: failure)
                        },
                        reportAction: { controller.reportFailure(failure) },
                        reviewAction: { controller.reviewFailure(failure) },
                        dismissAction: { controller.dismissFailure(for: failure.key) }
                    )
                }
                if let failedIssuesListURL = controller.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey] {
                    VStack(alignment: .leading, spacing: 4) {
                        SelectableFollowUpLinkField(text: failedIssuesListURL.absoluteString)
                            .frame(height: 20)
                        HStack(spacing: 8) {
                            Button(ErrorFeedback.text("Copy Link")) {
                                _ = controller.copyReplyLink(
                                    failedIssuesListURL,
                                    forItemID: FeedbackFollowUpController.githubIssuesListLinkKey
                                )
                            }
                            Button(ErrorFeedback.text("Dismiss")) {
                                controller.dismissFailedCopyLink(forItemID: FeedbackFollowUpController.githubIssuesListLinkKey)
                            }
                        }
                        if let copyFailure = controller.scopedFailures[.copyLink(FeedbackFollowUpController.githubIssuesListLinkKey)] {
                            FollowUpFailureBannerView(
                                failure: copyFailure,
                                primaryAction: {
                                    _ = controller.copyReplyLink(
                                        failedIssuesListURL,
                                        forItemID: FeedbackFollowUpController.githubIssuesListLinkKey
                                    )
                                },
                                reportAction: { controller.reportFailure(copyFailure) },
                                reviewAction: { controller.reviewFailure(copyFailure) },
                                dismissAction: { controller.dismissFailedCopyLink(forItemID: FeedbackFollowUpController.githubIssuesListLinkKey) }
                            )
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                }

                if controller.isLoadingInitialHistory || controller.isLoadingInitialAttachments {
                    Divider()
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(ErrorFeedback.text("Loading feedback history…"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else if controller.shouldShowEmptyState {
                    Divider()
                    Text(ErrorFeedback.text("No feedback reports or attachments yet."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if !controller.state.unread.isEmpty {
                    Divider()
                    ForEach(controller.state.unread) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Button("● #\(item.issue.number) · \(item.reply.hasKnownAuthor ? "@\(item.reply.displayAuthor)" : item.reply.displayAuthor)") { controller.open(item) }
                            Text(item.reply.body).lineLimit(3)
                            Button(ErrorFeedback.text("Copy Link")) {
                                _ = controller.copyReplyLink(item.url, forItemID: item.id)
                            }
                            if let failedURL = controller.failedCopyLinks[item.id] {
                                VStack(alignment: .leading, spacing: 4) {
                                    SelectableFollowUpLinkField(text: failedURL.absoluteString)
                                        .frame(height: 20)
                                    if let copyFailure = controller.scopedFailures[.copyLink(item.id)] {
                                        FollowUpFailureBannerView(
                                            failure: copyFailure,
                                            primaryAction: { _ = controller.copyReplyLink(item.url, forItemID: item.id) },
                                            reportAction: { controller.reportFailure(copyFailure) },
                                            reviewAction: { controller.reviewFailure(copyFailure) },
                                            dismissAction: { controller.dismissFailedCopyLink(forItemID: item.id) }
                                        )
                                    } else {
                                        HStack {
                                            Text(ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            Button(ErrorFeedback.text("Dismiss")) {
                                                controller.dismissFailedCopyLink(forItemID: item.id)
                                            }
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
                        .padding(.horizontal, controller.focusedReplyID == item.id ? 6 : 0)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(controller.focusedReplyID == item.id ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        )
                        .id(item.id)
                    }
                }

                if !controller.state.reports.isEmpty {
                    Divider()
                    ForEach(controller.state.reports) { report in
                        VStack(alignment: .leading, spacing: 4) {
                            if let issue = report.issue {
                                // General Issue links never acknowledge reply reminders; route through
                                // `openIssueURL` so browser failures surface `.issueOpen` Copy Link & report recovery (H13-29).
                                // Expose an explicit confirmed Unlink action on linked rows so conflict recovery is executable (H20-09).
                                HStack(spacing: 8) {
                                    Button(action: {
                                        _ = controller.openIssueURL(issue.url, forIncident: report.incident)
                                    }) {
                                        Text("#\(issue.number) · \(issue.title)")
                                            .underline()
                                            .foregroundColor(.accentColor)
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                    .help(issue.url.absoluteString)
                                    .accessibilityAddTraits(.isLink)
                                    Spacer()
                                    Button(ErrorFeedback.text("Unlink Issue…")) {
                                        controller.unlinkIssue(for: report.incident, expectedIssueNumber: issue.number)
                                    }
                                    .controlSize(.small)
                                }
                                if let limitFailure = controller.scopedFailures[.commentSyncLimit(report.incident)],
                                   (limitFailure.issueNumber == nil || limitFailure.issueNumber == issue.number) {
                                    FollowUpFailureBannerView(
                                        failure: limitFailure,
                                        primaryAction: { _ = controller.openIssueURL(issue.url, forIncident: report.incident) },
                                        reportAction: { controller.reportFailure(limitFailure) },
                                        reviewAction: { controller.reviewFailure(limitFailure) },
                                        dismissAction: { controller.dismissFailure(for: limitFailure.key) }
                                    )
                                } else if report.commentCursor?.isOverLimit == true {
                                    HStack(spacing: 8) {
                                        Text(ErrorFeedback.text("This Issue has too many comments to sync automatically. Open it on GitHub to check for newer replies."))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Button(ErrorFeedback.text("Open on GitHub")) {
                                            _ = controller.openIssueURL(issue.url, forIncident: report.incident)
                                        }
                                    }
                                }
                                let issueCopyKey = FeedbackFollowUpController.issueCopyKey(incident: report.incident, issueNumber: issue.number)
                                if let openIssueFailure = controller.scopedFailures[.issueOpen(report.incident)],
                                   let capturedOpenURL = controller.failedIssueOpenURLByIncident[report.incident],
                                   FeedbackIssue.number(from: capturedOpenURL) == issue.number {
                                    FollowUpFailureBannerView(
                                        failure: openIssueFailure,
                                        primaryAction: { _ = controller.copyReplyLink(capturedOpenURL, forItemID: issueCopyKey) },
                                        reportAction: { controller.reportFailure(openIssueFailure) },
                                        reviewAction: { controller.reviewFailure(openIssueFailure) },
                                        dismissAction: { controller.dismissFailure(for: openIssueFailure.key) }
                                    )
                                }
                                // Render keyed copy-link failure controls independently of the outer
                                // browser-open banner so dismissing `.issueOpen` never hides an
                                // active copy failure and selectable URL (H21-14).
                                if let failedIssueURL = controller.failedCopyLinks[issueCopyKey] {
                                    VStack(alignment: .leading, spacing: 4) {
                                        SelectableFollowUpLinkField(text: failedIssueURL.absoluteString)
                                            .frame(height: 20)
                                        if let copyFailure = controller.scopedFailures[.copyLink(issueCopyKey)] {
                                            FollowUpFailureBannerView(
                                                failure: copyFailure,
                                                primaryAction: { _ = controller.copyReplyLink(failedIssueURL, forItemID: issueCopyKey) },
                                                reportAction: { controller.reportFailure(copyFailure) },
                                                reviewAction: { controller.reviewFailure(copyFailure) },
                                                dismissAction: { controller.dismissFailedCopyLink(forItemID: issueCopyKey) }
                                            )
                                        } else {
                                            HStack {
                                                Text(ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                                Button(ErrorFeedback.text("Dismiss")) {
                                                    controller.dismissFailedCopyLink(forItemID: issueCopyKey)
                                                }
                                            }
                                        }
                                    }
                                }
                            } else {
                                if report.isAutomaticDiscoveryDisabledByExclusionOverflow {
                                    Text(ErrorFeedback.text("Manual Issue link required"))
                                    Text(report.incident.uuidString).font(.caption)
                                    Text(ErrorFeedback.text("Automatic matching is disabled for this report after unlinking many Issues; paste the Issue link below."))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text(ErrorFeedback.text("Waiting to find the submitted Issue"))
                                    Text(report.incident.uuidString).font(.caption)
                                    if report.discoveryProgress?.overLimit == true {
                                        Text(ErrorFeedback.text("Too many recent Issues to auto-match; paste the Issue link below."))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                HStack {
                                    TextField(ErrorFeedback.text("Paste Issue link"), text: Binding(get: { links[report.incident] ?? "" }, set: { links[report.incident] = $0 }))
                                    Button(ErrorFeedback.text("Link Issue")) { controller.link(links[report.incident] ?? "", incident: report.incident) }
                                    Button(ErrorFeedback.text("Stop Tracking")) { controller.untrack(report.incident) }
                                }
                                // Only display manual-link failure controls while this report is still unlinked (H15-18).
                                if let linkFailure = controller.scopedFailures[.manualLink(report.incident)] {
                                    FollowUpFailureBannerView(
                                        failure: linkFailure,
                                        primaryAction: { controller.link(links[report.incident] ?? "", incident: report.incident) },
                                        reportAction: { controller.reportFailure(linkFailure) },
                                        reviewAction: { controller.reviewFailure(linkFailure) },
                                        dismissAction: { controller.dismissFailure(for: linkFailure.key) }
                                    )
                                }
                            }
                            if let conflictFailure = controller.scopedFailures[.conflictResolve(report.incident)] {
                                FollowUpFailureBannerView(
                                    failure: conflictFailure,
                                    primaryAction: { controller.resolveIssueConflict(incident: report.incident, adoptConflicting: false) },
                                    reportAction: { controller.reportFailure(conflictFailure) },
                                    reviewAction: { controller.reviewFailure(conflictFailure) },
                                    dismissAction: { controller.dismissFailure(for: conflictFailure.key) }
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

                if !controller.attachmentJobs.isEmpty || !controller.unavailableAttachmentIncidentIDs.isEmpty || !controller.corruptAttachmentIncidentIDs.isEmpty || controller.attachmentRootUnavailable {
                    Divider()
                    Text(ErrorFeedback.text("Feedback Attachments")).font(.headline)
                    if controller.attachmentRootUnavailable {
                        HStack {
                            Text(ErrorFeedback.text("Could not list attachment folder. Showing last known attachments; check permissions and retry."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(ErrorFeedback.text("Retry Reading Attachments")) {
                                controller.reloadAttachmentJobs()
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    ForEach(controller.unavailableAttachmentIncidentIDs, id: \.self) { unreadableID in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(ErrorFeedback.text("Could not read attachment metadata. Local deletion record was preserved; check permissions and retry."))
                                        .font(.caption)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(unreadableID.uuidString).font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button(ErrorFeedback.text("Retry Reading Attachment")) {
                                    controller.reloadAttachmentJobs()
                                }
                            }
                            if let unreadableFailure = controller.scopedFailures[.attachmentUnreadable(unreadableID)] {
                                FollowUpFailureBannerView(
                                    failure: unreadableFailure,
                                    primaryAction: { controller.reloadAttachmentJobs() },
                                    reportAction: { controller.reportFailure(unreadableFailure) },
                                    reviewAction: { controller.reviewFailure(unreadableFailure) },
                                    dismissAction: { controller.dismissFailure(for: unreadableFailure.key) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    ForEach(controller.corruptAttachmentIncidentIDs, id: \.self) { corruptID in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(ErrorFeedback.text("Local attachment record is damaged and cannot delete remote uploads. Click again to discard locally."))
                                        .font(.caption)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(corruptID.uuidString).font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button(ErrorFeedback.text("Discard Damaged Local Record…")) {
                                    controller.discardCorruptAttachmentFolder(corruptID)
                                }
                                .disabled(controller.attachmentRootUnavailable)
                            }
                            if let damagedFailure = controller.scopedFailures[.attachmentDamaged(corruptID)] {
                                FollowUpFailureBannerView(
                                    failure: damagedFailure,
                                    primaryAction: { controller.reloadAttachmentJobs() },
                                    reportAction: { controller.reportFailure(damagedFailure) },
                                    reviewAction: { controller.reviewFailure(damagedFailure) },
                                    dismissAction: { controller.dismissFailure(for: damagedFailure.key) }
                                )
                            }
                            if let discardFailure = controller.scopedFailures[.attachmentDiscard(corruptID)] {
                                FollowUpFailureBannerView(
                                    failure: discardFailure,
                                    primaryTitleOverride: controller.attachmentRootUnavailable ? "Refresh Attachments" : nil,
                                    primaryAction: {
                                        if controller.attachmentRootUnavailable {
                                            controller.reloadAttachmentJobs()
                                        } else {
                                            controller.discardCorruptAttachmentFolder(corruptID)
                                        }
                                    },
                                    reportAction: { controller.reportFailure(discardFailure) },
                                    reviewAction: { controller.reviewFailure(discardFailure) },
                                    dismissAction: { controller.dismissFailure(for: discardFailure.key) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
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
                                    .disabled(controller.attachmentRootUnavailable || controller.isDeletingAttachment(job) || controller.isReviewingAttachment(job))
                                Button(ErrorFeedback.text("Delete")) { controller.deleteAttachmentJob(job) }
                                    .disabled(controller.attachmentRootUnavailable || controller.isDeletingAttachment(job))
                            }
                            if let deleteFailure = controller.scopedFailures[.attachmentDelete(job.incident.id, job.key)] {
                                FollowUpFailureBannerView(
                                    failure: deleteFailure,
                                    primaryTitleOverride: controller.attachmentRootUnavailable ? "Refresh Attachments" : nil,
                                    primaryAction: { controller.performAttachmentDeleteFailureAction(deleteFailure, job: job) },
                                    reportAction: { controller.reportFailure(deleteFailure) },
                                    reviewAction: { controller.reviewFailure(deleteFailure) },
                                    dismissAction: { controller.dismissFailure(for: deleteFailure.key) }
                                )
                            }
                            if let reviewFailure = controller.scopedFailures[.attachmentReview(job.incident.id, job.key)] {
                                FollowUpFailureBannerView(
                                    failure: reviewFailure,
                                    primaryTitleOverride: controller.attachmentRootUnavailable ? "Refresh Attachments" : nil,
                                    primaryAction: {
                                        if controller.attachmentRootUnavailable {
                                            controller.reloadAttachmentJobs()
                                        } else if !controller.isDeletingAttachment(job) {
                                            controller.reviewAttachmentJobWithOutcome(job)
                                        }
                                    },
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
        .onAppear {
            if let targetID = controller.focusedReplyID {
                proxy.scrollTo(targetID, anchor: .center)
            }
        }
        .onChange(of: controller.focusedReplyID) { targetID in
            if let targetID {
                proxy.scrollTo(targetID, anchor: .center)
            }
        }
        }
        .frame(minWidth: 460, minHeight: 320)
        .interfaceLayoutDirection(for: preference.cachedUILanguage)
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
