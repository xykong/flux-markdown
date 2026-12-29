import WebKit
import os.log

/// Global bounded physical read pool shared across ALL `LocalSchemeHandler` instances
/// (including WebView teardown/rebuilds) so stalled volumes cannot accumulate unbounded blocked
/// workers across handler instances while preserving a serialized healthy reserve lane for
/// unrelated paths (R53 Q-05).
final class LocalSchemePhysicalReadPool {
    struct HandlerGenerationKey: Hashable {
        let handlerID: UUID
        let generation: Int
    }

    private enum SlotState { case active, retiredStalled, finished }

    private final class SlotToken {
        let handlerGenKey: HandlerGenerationKey
        let canonicalPath: String
        let isReserve: Bool
        var state: SlotState = .active
        init(handlerGenKey: HandlerGenerationKey, canonicalPath: String, isReserve: Bool) {
            self.handlerGenKey = handlerGenKey
            self.canonicalPath = canonicalPath
            self.isReserve = isReserve
        }
    }

    struct PendingRead {
        let handlerID: UUID
        let generation: Int
        let canonicalPath: String
        let groupID: UUID
        let queue: DispatchQueue
        weak var handler: LocalSchemeHandler?
        let isLive: () -> Bool
        let execute: () -> Void
        let onExhausted: (() -> Void)?

        init(
            handlerID: UUID,
            generation: Int,
            canonicalPath: String,
            groupID: UUID,
            queue: DispatchQueue,
            handler: LocalSchemeHandler?,
            isLive: @escaping () -> Bool,
            execute: @escaping () -> Void,
            onExhausted: (() -> Void)? = nil
        ) {
            self.handlerID = handlerID
            self.generation = generation
            self.canonicalPath = canonicalPath
            self.groupID = groupID
            self.queue = queue
            self.handler = handler
            self.isLive = isLive
            self.execute = execute
            self.onExhausted = onExhausted
        }
    }

    static let shared = LocalSchemePhysicalReadPool(maxConcurrent: 4, maxStalledTotal: 16)

    private let lock = NSLock()
    private let maxConcurrent: Int
    private let maxStalledTotal: Int
    private let maxReserveStalled = 1
    private var activeCount = 0
    private var reserveActiveCount = 0
    private var reserveStalledCount = 0
    private var stalledCount = 0
    private var activeByHandlerGen: [HandlerGenerationKey: Int] = [:]
    private var stalledByHandlerGen: [HandlerGenerationKey: Int] = [:]
    private var stalledByPath: [String: Int] = [:]
    private var tokensByGroup: [UUID: SlotToken] = [:]
    private var pending: [PendingRead] = []

    init(maxConcurrent: Int = 4, maxStalledTotal: Int = 16) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.maxStalledTotal = max(self.maxConcurrent, maxStalledTotal)
    }

    private func tryAcquireLocked(handlerGenKey: HandlerGenerationKey, canonicalPath: String, groupID: UUID) -> Bool {
        if stalledCount < maxStalledTotal && activeCount < maxConcurrent {
            activeCount += 1
            activeByHandlerGen[handlerGenKey, default: 0] += 1
            tokensByGroup[groupID] = SlotToken(handlerGenKey: handlerGenKey, canonicalPath: canonicalPath, isReserve: false)
            return true
        }
        // Keep one reserve lane (active ceiling = maxConcurrent + 1 = 5) for a handler/generation
        // with no currently active read, while enforcing a hard reserve-stalled ceiling
        // (`maxReserveStalled = 1`) and rejecting already-stalled paths/generations once the
        // stalled quarantine is saturated so repeated reserve timeouts never grow physical workers
        // without bound while healthy unrelated documents load immediately (R45 F-05, R52 Q-02, R53 Q-05, R54 Q-01).
        let absoluteCeiling = maxConcurrent + 1
        if (activeByHandlerGen[handlerGenKey] ?? 0) == 0
            && activeCount < absoluteCeiling
            && reserveActiveCount == 0
            && reserveStalledCount < maxReserveStalled {
            if stalledCount >= maxStalledTotal {
                if (stalledByPath[canonicalPath] ?? 0) > 0 || (stalledByHandlerGen[handlerGenKey] ?? 0) > 0 {
                    return false
                }
            }
            activeCount += 1
            reserveActiveCount += 1
            activeByHandlerGen[handlerGenKey, default: 0] += 1
            tokensByGroup[groupID] = SlotToken(handlerGenKey: handlerGenKey, canonicalPath: canonicalPath, isReserve: true)
            return true
        }
        return false
    }

    private var isHardExhaustedLocked: Bool {
        stalledCount >= maxStalledTotal
            && reserveStalledCount >= maxReserveStalled
            && activeCount == 0
            && reserveActiveCount == 0
    }

    var isAdmissionExhausted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHardExhaustedLocked
    }

    func acquireOrEnqueue(_ item: PendingRead) -> Bool {
        let key = HandlerGenerationKey(handlerID: item.handlerID, generation: item.generation)
        var exhaustedCallback: (() -> Void)?
        lock.lock()
        let acquired = tryAcquireLocked(handlerGenKey: key, canonicalPath: item.canonicalPath, groupID: item.groupID)
        if !acquired {
            if isHardExhaustedLocked {
                exhaustedCallback = item.onExhausted
            } else {
                pending.append(item)
            }
        }
        lock.unlock()
        if let exhaustedCallback {
            exhaustedCallback()
        }
        return acquired
    }

    func retireActiveToStalled(groupID: UUID) {
        let ready: [PendingRead]
        var exhausted: [PendingRead] = []
        lock.lock()
        retireActiveToStalledLocked(groupID: groupID)
        ready = drainEligiblePendingLocked()
        if isHardExhaustedLocked && !pending.isEmpty {
            exhausted = pending
            pending.removeAll()
        }
        lock.unlock()
        for item in ready {
            item.queue.async(execute: item.execute)
        }
        for item in exhausted {
            item.onExhausted?()
        }
    }

    func cancelPendingForHandler(handlerID: UUID, matchingGeneration targetGeneration: Int?) {
        lock.lock()
        pending.removeAll { item in
            item.handler == nil || (item.handlerID == handlerID && (targetGeneration == nil || item.generation == targetGeneration))
        }
        lock.unlock()
    }

    func removePending(handlerID: UUID, generation: Int, canonicalPath: String, groupID: UUID) {
        lock.lock()
        pending.removeAll { item in
            item.handler == nil || (
                item.handlerID == handlerID
                && item.generation == generation
                && item.canonicalPath == canonicalPath
                && item.groupID == groupID
            )
        }
        lock.unlock()
    }

    func finishPhysicalRead(groupID: UUID) {
        let ready: [PendingRead]
        lock.lock()
        if let token = tokensByGroup.removeValue(forKey: groupID) {
            switch token.state {
            case .active:
                token.state = .finished
                activeCount = max(0, activeCount - 1)
                if token.isReserve {
                    reserveActiveCount = max(0, reserveActiveCount - 1)
                }
                let rem = (activeByHandlerGen[token.handlerGenKey] ?? 1) - 1
                if rem <= 0 {
                    activeByHandlerGen.removeValue(forKey: token.handlerGenKey)
                } else {
                    activeByHandlerGen[token.handlerGenKey] = rem
                }
            case .retiredStalled:
                token.state = .finished
                stalledCount = max(0, stalledCount - 1)
                if token.isReserve {
                    reserveStalledCount = max(0, reserveStalledCount - 1)
                }
                let remGen = (stalledByHandlerGen[token.handlerGenKey] ?? 1) - 1
                if remGen <= 0 {
                    stalledByHandlerGen.removeValue(forKey: token.handlerGenKey)
                } else {
                    stalledByHandlerGen[token.handlerGenKey] = remGen
                }
                let rem = (stalledByPath[token.canonicalPath] ?? 1) - 1
                if rem <= 0 {
                    stalledByPath.removeValue(forKey: token.canonicalPath)
                } else {
                    stalledByPath[token.canonicalPath] = rem
                }
            case .finished:
                break
            }
        }
        ready = drainEligiblePendingLocked()
        lock.unlock()
        for item in ready {
            item.queue.async(execute: item.execute)
        }
    }

    func pendingCount(for handlerID: UUID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.reduce(0) { $0 + ($1.handlerID == handlerID ? 1 : 0) }
    }

    var counts: (active: Int, stalled: Int, pending: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (activeCount, stalledCount, pending.count)
    }

    private func retireActiveToStalledLocked(groupID: UUID) {
        guard let token = tokensByGroup[groupID], token.state == .active else { return }
        token.state = .retiredStalled
        activeCount = max(0, activeCount - 1)
        if token.isReserve {
            reserveActiveCount = max(0, reserveActiveCount - 1)
            reserveStalledCount += 1
        }
        let rem = (activeByHandlerGen[token.handlerGenKey] ?? 1) - 1
        if rem <= 0 {
            activeByHandlerGen.removeValue(forKey: token.handlerGenKey)
        } else {
            activeByHandlerGen[token.handlerGenKey] = rem
        }
        stalledCount += 1
        stalledByHandlerGen[token.handlerGenKey, default: 0] += 1
        stalledByPath[token.canonicalPath, default: 0] += 1
    }

    private func drainEligiblePendingLocked() -> [PendingRead] {
        var ready: [PendingRead] = []
        var idx = 0
        while idx < pending.count {
            let candidate = pending[idx]
            guard candidate.handler != nil, candidate.isLive() else {
                pending.remove(at: idx)
                continue
            }
            let key = HandlerGenerationKey(handlerID: candidate.handlerID, generation: candidate.generation)
            if tryAcquireLocked(handlerGenKey: key, canonicalPath: candidate.canonicalPath, groupID: candidate.groupID) {
                ready.append(pending.remove(at: idx))
            } else {
                idx += 1
            }
        }
        return ready
    }
}

class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "LocalSchemeHandler")
    private let handlerID = UUID()
    private let stateLock = NSLock()
    private var authorizedResourcesByPath: [String: AuthorizedLocalResource] = [:]
    private var prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = []
    private var activeLimits: MarkdownImageDataCollector.Limits = .default
    /// Per-generation concurrent worker queue backed by a global bounded physical read pool so
    /// stalled images never head-of-line block healthy images AND WebView rebuilds never accumulate
    /// unbounded blocked workers across handler instances (Q13-10, Q17-08, R53 Q-05).
    private var currentGenerationQueue = DispatchQueue(label: "com.xykong.Markdown.images.gen.0", qos: .userInitiated, attributes: .concurrent)
    /// Injectable global physical pool for isolated multi-handler rebuild tests (defaults to `.shared`).
    internal var physicalPoolForTesting: LocalSchemePhysicalReadPool = .shared
    internal static var globalPhysicalPoolCountsForTesting: (active: Int, stalled: Int, pending: Int) {
        LocalSchemePhysicalReadPool.shared.counts
    }
    var readTimeoutForTesting: TimeInterval?
    private let defaultReadTimeoutSeconds: TimeInterval = 15.0
    private struct InFlightWaiter {
        let task: WKURLSchemeTask
        let key: ObjectIdentifier
        let token: UUID
        let url: URL
    }

    /// Cancellable container for an in-flight read result so stopping the last waiter or retiring a
    /// generation synchronously drops the retained `Data` buffer BEFORE releasing the byte budget (S2-10).
    private final class DeliveryPayloadHolder {
        var result: Result<Data, Error>?
        func clear() {
            result = nil
        }
    }

    private struct InFlightGroup {
        let id: UUID
        var waiters: [InFlightWaiter]
        let payloadHolder: DeliveryPayloadHolder
        var timeoutWorkItem: DispatchWorkItem?
    }

    private struct GenerationPathKey: Hashable {
        let generation: Int
        let canonicalPath: String
    }

    private var activeTasks: [ObjectIdentifier: (token: UUID, generation: Int, canonicalPath: String, groupID: UUID)] = [:]
    private var committedBytesByKey: [GenerationPathKey: Int] = [:]
    private var reservedBytesByKey: [GenerationPathKey: Int] = [:]
    private var inFlightTasksByKey: [GenerationPathKey: InFlightGroup] = [:]
    /// Waiters popped from `inFlightTasksByKey` and currently being delivered on the main thread
    /// so re-entrant `invalidateResources()` / generation rotation cancels every unstopped waiter cleanly (S5-16, Q23-11).
    private var deliveringWaiters: [ObjectIdentifier: (waiter: InFlightWaiter, generation: Int)] = [:]
    private var pendingGenerationCancelledTasks: [ObjectIdentifier: (task: WKURLSchemeTask, token: UUID)] = [:]
    private var resourceGeneration = 0
    private var committedRenderVersion: Int?
    private var _baseDirectory: URL?

    private func isGenerationLiveLocked(_ generation: Int) -> Bool {
        generation == resourceGeneration || stagedResources?.generation == generation
    }

    var activeTaskCountForTesting: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeTasks.count
    }

    var pendingPhysicalReadCountForTesting: Int {
        physicalPoolForTesting.pendingCount(for: handlerID)
    }

    private func retireInFlightGroupsLocked(matchingGeneration targetGeneration: Int? = nil) -> [(key: ObjectIdentifier, token: UUID, task: WKURLSchemeTask)] {
        var retired: [(key: ObjectIdentifier, token: UUID, task: WKURLSchemeTask)] = []
        let keysToRetire = inFlightTasksByKey.keys.filter { key in
            targetGeneration == nil || key.generation == targetGeneration
        }
        for key in keysToRetire {
            guard let group = inFlightTasksByKey.removeValue(forKey: key) else { continue }
            group.timeoutWorkItem?.cancel()
            group.payloadHolder.clear()
            for waiter in group.waiters {
                if let active = activeTasks[waiter.key], active.token == waiter.token {
                    activeTasks.removeValue(forKey: waiter.key)
                    pendingGenerationCancelledTasks[waiter.key] = (task: waiter.task, token: waiter.token)
                    retired.append((waiter.key, waiter.token, waiter.task))
                }
            }
        }
        let deliveringToRetire = deliveringWaiters.filter { _, entry in
            targetGeneration == nil || entry.generation == targetGeneration
        }
        for (waiterKey, entry) in deliveringToRetire {
            deliveringWaiters.removeValue(forKey: waiterKey)
            let waiter = entry.waiter
            if let active = activeTasks[waiter.key], active.token == waiter.token {
                activeTasks.removeValue(forKey: waiter.key)
                pendingGenerationCancelledTasks[waiter.key] = (task: waiter.task, token: waiter.token)
                retired.append((waiter.key, waiter.token, waiter.task))
            }
        }
        if let targetGeneration {
            committedBytesByKey = committedBytesByKey.filter { $0.key.generation != targetGeneration }
            reservedBytesByKey = reservedBytesByKey.filter { $0.key.generation != targetGeneration }
        } else {
            committedBytesByKey.removeAll()
            reservedBytesByKey.removeAll()
        }
        return retired
    }

    private func settleGenerationCancelledTasks(_ retired: [(key: ObjectIdentifier, token: UUID, task: WKURLSchemeTask)]) {
        guard !retired.isEmpty else { return }
        let deliver = { [weak self] in
            guard let self else { return }
            // Keep each waiter cancellable up to its own terminal callback so reentrant stop()
            // triggered by an earlier waiter prevents failing a stopped sibling (S2-25).
            for entry in retired {
                self.stateLock.lock()
                let taskToFail: WKURLSchemeTask?
                if let pending = self.pendingGenerationCancelledTasks[entry.key], pending.token == entry.token {
                    self.pendingGenerationCancelledTasks.removeValue(forKey: entry.key)
                    taskToFail = pending.task
                } else {
                    taskToFail = nil
                }
                self.stateLock.unlock()
                taskToFail?.didFailWithError(CocoaError(.userCancelled))
            }
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    var onReadFailure: (() -> Void)?
    /// Generation-scoped read failure callback so callers can ignore stale image failures
    /// from superseded documents or renders and deduplicate/respect dismissal per generation.
    var onReadFailureWithGeneration: ((Int) -> Void)?

    /// Test hook for deterministic async cancellation and I/O boundary testing.
    var readResourceOverride: ((AuthorizedLocalResource, Int, @escaping () -> Bool) throws -> Data)?

    /// Test hook: drains the current generation's (and any staged candidate's) background resource queue deterministically.
    func waitForResourceQueueForTesting() {
        stateLock.lock()
        let queues = [currentGenerationQueue] + (stagedResources.map { [$0.queue] } ?? [])
        stateLock.unlock()
        for queue in queues {
            queue.sync(flags: .barrier) {}
        }
    }

    private func rotateGenerationQueueLocked() {
        currentGenerationQueue = DispatchQueue(
            label: "com.xykong.Markdown.images.gen.\(resourceGeneration)",
            qos: .userInitiated,
            attributes: .concurrent
        )
    }

    private func isGroupLive(generation: Int, canonicalPath: String, groupID: UUID) -> Bool {
        let key = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isGenerationLiveLocked(generation),
              let group = inFlightTasksByKey[key],
              group.id == groupID,
              !group.waiters.isEmpty else {
            return false
        }
        return true
    }

    var baseDirectory: URL? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _baseDirectory
        }
        set {
            stateLock.lock()
            _baseDirectory = newValue
            stateLock.unlock()
        }
    }

    var limits: MarkdownImageDataCollector.Limits {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return activeLimits
        }
        set {
            stateLock.lock()
            activeLimits = newValue
            stateLock.unlock()
        }
    }

    /// Immediately revokes all current image authorizations and advances the resource generation
    /// so any queued or in-flight scheme reads for the previous document abort without firing callbacks.
    func invalidateResources() {
        let pool = physicalPoolForTesting
        stateLock.lock()
        resourceGeneration = max(resourceGeneration, nextStagedGeneration) + 1
        nextStagedGeneration = resourceGeneration
        committedRenderVersion = nil
        stagedResources = nil
        rotateGenerationQueueLocked()
        let retired = retireInFlightGroupsLocked(matchingGeneration: nil)
        authorizedResourcesByPath.removeAll()
        prefixAliases.removeAll()
        _baseDirectory = nil
        stateLock.unlock()
        pool.cancelPendingForHandler(handlerID: handlerID, matchingGeneration: nil)
        settleGenerationCancelledTasks(retired)
    }

    private struct StagedResourceSet {
        let generation: Int
        let renderVersion: Int?
        let baseDirectory: URL?
        let resourcesByPath: [String: AuthorizedLocalResource]
        let prefixAliases: [(rawPrefix: String, canonicalPrefix: String)]
        let queue: DispatchQueue
    }
    private var nextStagedGeneration: Int = 0
    private var stagedResources: StagedResourceSet?

    /// Stages a candidate render's authorized resources WITHOUT retiring the currently visible
    /// DOM's authorized resources or in-flight image tasks until DOM commit (Q22-24, Q23-11).
    /// Call `commitStagedResources(generation:)` on DOM commit, or `discardStagedResources(generation:)`
    /// if the candidate render fails or is superseded.
    @discardableResult
    func stageAuthorizedResources(
        _ resources: [AuthorizedLocalResource],
        baseDirectory: URL?,
        prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = [],
        renderVersion: Int? = nil
    ) -> Int {
        var map: [String: AuthorizedLocalResource] = [:]
        map.reserveCapacity(resources.count)
        for resource in resources {
            map[resource.canonicalPath] = resource
        }
        stateLock.lock()
        let supersededStagedGen = stagedResources?.generation
        nextStagedGeneration = max(resourceGeneration, nextStagedGeneration) + 1
        let assigned = nextStagedGeneration
        let stagedQueue = DispatchQueue(
            label: "com.xykong.Markdown.images.gen.\(assigned)",
            qos: .userInitiated,
            attributes: .concurrent
        )
        stagedResources = StagedResourceSet(
            generation: assigned,
            renderVersion: renderVersion,
            baseDirectory: baseDirectory,
            resourcesByPath: map,
            prefixAliases: prefixAliases,
            queue: stagedQueue
        )
        let retired = supersededStagedGen.map { retireInFlightGroupsLocked(matchingGeneration: $0) } ?? []
        stateLock.unlock()
        if let supersededStagedGen {
            physicalPoolForTesting.cancelPendingForHandler(handlerID: handlerID, matchingGeneration: supersededStagedGen)
        }
        settleGenerationCancelledTasks(retired)
        return assigned
    }

    /// Atomically promotes staged resources to the sole committed generation, keeping the staged
    /// candidate's in-flight image tasks, reservations, and queued reads intact while retiring ONLY
    /// tasks from the replaced previous DOM (Q22-24, Q23-11).
    @discardableResult
    func commitStagedResources(generation: Int) -> Bool {
        stateLock.lock()
        guard let staged = stagedResources, staged.generation == generation else {
            stateLock.unlock()
            return false
        }
        let replacedGeneration = resourceGeneration
        stagedResources = nil
        resourceGeneration = staged.generation
        committedRenderVersion = staged.renderVersion
        currentGenerationQueue = staged.queue
        let retired = retireInFlightGroupsLocked(matchingGeneration: replacedGeneration)
        _baseDirectory = staged.baseDirectory
        authorizedResourcesByPath = staged.resourcesByPath
        self.prefixAliases = staged.prefixAliases
        stateLock.unlock()
        physicalPoolForTesting.cancelPendingForHandler(handlerID: handlerID, matchingGeneration: replacedGeneration)
        settleGenerationCancelledTasks(retired)
        return true
    }

    /// Discards uncommitted staged resources for a failed or superseded render, retiring ONLY
    /// that candidate's in-flight tasks while leaving the currently visible committed preview's
    /// image authorizations and tasks completely intact (Q22-24, Q23-11).
    func discardStagedResources(generation: Int? = nil) {
        stateLock.lock()
        let discardedGeneration: Int?
        if let generation {
            if stagedResources?.generation == generation {
                discardedGeneration = generation
                stagedResources = nil
            } else {
                discardedGeneration = nil
            }
        } else {
            discardedGeneration = stagedResources?.generation
            stagedResources = nil
        }
        let retired = discardedGeneration.map { retireInFlightGroupsLocked(matchingGeneration: $0) } ?? []
        stateLock.unlock()
        if let discardedGeneration {
            physicalPoolForTesting.cancelPendingForHandler(handlerID: handlerID, matchingGeneration: discardedGeneration)
        }
        settleGenerationCancelledTasks(retired)
    }

    /// Atomically installs a pre-validated, descriptor-bound resource snapshot computed off the main thread.
    /// Performs zero filesystem I/O on the calling thread. Returns the new resource generation.
    @discardableResult
    func setAuthorizedResources(
        _ resources: [AuthorizedLocalResource],
        baseDirectory: URL?,
        prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = [],
        renderVersion: Int? = nil
    ) -> Int {
        var map: [String: AuthorizedLocalResource] = [:]
        map.reserveCapacity(resources.count)
        for resource in resources {
            map[resource.canonicalPath] = resource
        }
        stateLock.lock()
        resourceGeneration = max(resourceGeneration, nextStagedGeneration) + 1
        nextStagedGeneration = resourceGeneration
        committedRenderVersion = renderVersion
        stagedResources = nil
        rotateGenerationQueueLocked()
        let assigned = resourceGeneration
        let retired = retireInFlightGroupsLocked(matchingGeneration: nil)
        _baseDirectory = baseDirectory
        authorizedResourcesByPath = map
        self.prefixAliases = prefixAliases
        stateLock.unlock()
        physicalPoolForTesting.cancelPendingForHandler(handlerID: handlerID, matchingGeneration: nil)
        settleGenerationCancelledTasks(retired)
        return assigned
    }

    fileprivate static func lookupNormalizedResource(
        standardizedPath: String,
        resources: [String: AuthorizedLocalResource],
        prefixAliases: [(rawPrefix: String, canonicalPrefix: String)]
    ) -> AuthorizedLocalResource? {
        guard MarkdownImageDataCollector.mimeType(for: URL(fileURLWithPath: standardizedPath)) != nil else {
            return nil
        }
        if let direct = resources[standardizedPath] {
            return direct
        }
        for alias in prefixAliases {
            if standardizedPath == alias.rawPrefix, let hit = resources[alias.canonicalPrefix] {
                return hit
            }
            let rawWithSlash = alias.rawPrefix.hasSuffix("/") ? alias.rawPrefix : alias.rawPrefix + "/"
            if standardizedPath.hasPrefix(rawWithSlash) {
                let suffix = String(standardizedPath.dropFirst(rawWithSlash.count))
                let remapped = (alias.canonicalPrefix.hasSuffix("/") ? alias.canonicalPrefix : alias.canonicalPrefix + "/") + suffix
                if let hit = resources[remapped] {
                    return hit
                }
            }
        }
        for osPrefix in ["/tmp/", "/var/", "/etc/"] {
            if standardizedPath.hasPrefix(osPrefix) {
                let mapped = "/private" + standardizedPath
                if let hit = resources[mapped] {
                    return hit
                }
            }
        }
        return nil
    }

    struct AuthorizedResourcesSnapshot: Sendable {
        let generation: Int
        let resources: [String: AuthorizedLocalResource]
        let prefixAliases: [(rawPrefix: String, canonicalPrefix: String)]
        let limits: MarkdownImageDataCollector.Limits

        /// Resolves a DOM-level slot URL (already HTML-decoded once by the browser) with single URL path decoding (S2-12, Q23-18).
        func resolve(rawTarget: String) -> AuthorizedLocalResource? {
            let stripped: String
            let lowercased = rawTarget.lowercased()
            if lowercased.hasPrefix("local-md://") {
                stripped = String(rawTarget.dropFirst("local-md://".count))
            } else if lowercased.hasPrefix("file://") {
                // Match MarkdownImageDataCollector.extractAbsoluteLocalPath: strip optional
                // `localhost` authority and reject non-localhost remote file URL authorities (Q23-18).
                var remainder = String(rawTarget.dropFirst("file://".count))
                if remainder.lowercased().hasPrefix("localhost/") {
                    remainder = String(remainder.dropFirst("localhost".count))
                }
                guard remainder.hasPrefix("/") else { return nil }
                stripped = remainder
            } else {
                stripped = rawTarget
            }
            // Strip query and fragment without losing literal commas/spaces/quotes in filenames.
            let withoutFragment = stripped.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? stripped
            let rawPath = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment
            let decodedPath = MarkdownImageDataCollector.decodePercentEscapesLenient(rawPath)
            let normalized = decodedPath.hasPrefix("/") ? decodedPath : "/" + decodedPath
            let standardized = URL(fileURLWithPath: normalized).standardizedFileURL.path
            return LocalSchemeHandler.lookupNormalizedResource(
                standardizedPath: standardized,
                resources: resources,
                prefixAliases: prefixAliases
            )
        }
    }

    /// Snapshot of currently authorized resources for revision-consistent exports.
    func currentAuthorizedResourcesSnapshot() -> AuthorizedResourcesSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return AuthorizedResourcesSnapshot(
            generation: resourceGeneration,
            resources: authorizedResourcesByPath,
            prefixAliases: prefixAliases,
            limits: activeLimits
        )
    }

    /// Legacy/test convenience property. Prefer `setAuthorizedResources(_:baseDirectory:prefixAliases:)`
    /// in production paths to avoid resolving symlinks on the main thread.
    var allowedFileURLs: Set<URL> {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return Set(authorizedResourcesByPath.values.map(\.canonicalURL))
        }
        set {
            var map: [String: AuthorizedLocalResource] = [:]
            var aliases: [(rawPrefix: String, canonicalPrefix: String)] = []
            for rawURL in newValue {
                let standardizedRaw = rawURL.standardizedFileURL
                let canonical = standardizedRaw.resolvingSymlinksInPath().standardizedFileURL
                guard let mime = MarkdownImageDataCollector.mimeType(for: canonical) else { continue }
                let parent = canonical.deletingLastPathComponent().standardizedFileURL
                let leaf = canonical.lastPathComponent
                guard !leaf.isEmpty else { continue }
                guard let statInfo = try? BoundedFileReader.statSecureNoFollow(
                    relativeTo: parent,
                    relativeComponents: [leaf]
                ) else { continue }
                let resource = AuthorizedLocalResource(
                    canonicalURL: canonical,
                    trustedRootURL: parent,
                    relativeComponents: [leaf],
                    identity: statInfo.identity,
                    rootIdentity: statInfo.rootIdentity,
                    size: statInfo.size,
                    mimeType: mime,
                    modifiedSec: statInfo.stat.st_mtimespec.tv_sec,
                    modifiedNsec: statInfo.stat.st_mtimespec.tv_nsec,
                    changedSec: statInfo.stat.st_ctimespec.tv_sec,
                    changedNsec: statInfo.stat.st_ctimespec.tv_nsec
                )
                map[canonical.path] = resource
                let rawParent = standardizedRaw.deletingLastPathComponent().path
                if rawParent != parent.path {
                    aliases.append((rawParent, parent.path))
                }
            }
            stateLock.lock()
            resourceGeneration = max(resourceGeneration, nextStagedGeneration) + 1
            nextStagedGeneration = resourceGeneration
            stagedResources = nil
            rotateGenerationQueueLocked()
            let retired = retireInFlightGroupsLocked(matchingGeneration: nil)
            authorizedResourcesByPath = map
            prefixAliases = aliases
            stateLock.unlock()
            settleGenerationCancelledTasks(retired)
        }
    }

    /// Computes aggregate distinct count and reserved+committed bytes for one generation under `stateLock` (Q23-11).
    private func aggregateUsageLocked(for generation: Int, excluding path: String? = nil) -> (distinctCount: Int, totalBytes: Int) {
        var combined: [String: Int] = [:]
        for (key, cBytes) in committedBytesByKey where key.generation == generation {
            combined[key.canonicalPath] = cBytes
        }
        for (key, rBytes) in reservedBytesByKey where key.generation == generation {
            combined[key.canonicalPath] = max(combined[key.canonicalPath] ?? 0, rBytes)
        }
        if let path {
            combined.removeValue(forKey: path)
        }
        return (combined.count, combined.values.reduce(0, +))
    }

    /// Registers an immediate failure task with cancellable ownership BEFORE notifying observers,
    /// then claims terminal delivery under `stateLock` so a synchronous `stop` from an observer
    /// prevents invoking `didFailWithError` on a stopped task (Q9-18).
    private func failImmediateTask(
        _ urlSchemeTask: WKURLSchemeTask,
        generation: Int,
        error: Error,
        notifyObservers: Bool
    ) {
        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        let sentinelGroup = UUID()
        stateLock.lock()
        activeTasks[key] = (token: token, generation: generation, canonicalPath: "", groupID: sentinelGroup)
        stateLock.unlock()

        if notifyObservers {
            onReadFailure?()
            onReadFailureWithGeneration?(generation)
        }

        stateLock.lock()
        let taskToFail: WKURLSchemeTask?
        if let active = activeTasks[key], active.token == token, active.groupID == sentinelGroup {
            activeTasks.removeValue(forKey: key)
            taskToFail = urlSchemeTask
        } else {
            taskToFail = nil
        }
        stateLock.unlock()
        taskToFail?.didFailWithError(error)
    }

    private static func requestedRenderVersion(from url: URL) -> Int? {
        guard let query = url.query, !query.isEmpty else { return nil }
        for part in query.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2, kv[0] == "v", let ver = Int(kv[1]) {
                return ver
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }

        stateLock.lock()
        let hasBase = (_baseDirectory != nil) || (stagedResources?.baseDirectory != nil)
        var generation = resourceGeneration
        var workerQueue = currentGenerationQueue
        let readLimits = activeLimits
        let reqRenderVersion = Self.requestedRenderVersion(from: url)
        var staleRenderVersionRequested = false
        let resource: AuthorizedLocalResource?
        if hasBase {
            // Q30-07: When a request carries `?v=<renderVersion>` matching the staged candidate,
            // bind it strictly to the staged generation (even when the committed generation also
            // authorizes the same path!) so committing the staged candidate never cancels its own
            // in-flight waiter alongside retired old-page waiters. When render versions are tracked
            // and a request carries an unrecognized/retired `?v=`, cancel it cleanly without firing
            // a false failure on the active generation.
            let lookupStaged: () -> AuthorizedLocalResource? = {
                guard let staged = self.stagedResources, staged.baseDirectory != nil else { return nil }
                let rawPath = self.resolveFilePath(from: url)
                let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                return Self.lookupNormalizedResource(
                    standardizedPath: standardized,
                    resources: staged.resourcesByPath,
                    prefixAliases: staged.prefixAliases
                )
            }
            let tracksRenderVersions = (committedRenderVersion != nil || stagedResources?.renderVersion != nil)
            if let reqVer = reqRenderVersion, tracksRenderVersions {
                if let staged = stagedResources,
                   staged.renderVersion == reqVer,
                   staged.baseDirectory != nil {
                    generation = staged.generation
                    workerQueue = staged.queue
                    resource = lookupStaged()
                } else if committedRenderVersion == reqVer {
                    resource = (_baseDirectory != nil) ? lookupAuthorizedResourceLocked(for: url) : nil
                } else {
                    staleRenderVersionRequested = true
                    resource = nil
                }
            } else {
                let committedHit = (_baseDirectory != nil) ? lookupAuthorizedResourceLocked(for: url) : nil
                if let committedHit {
                    resource = committedHit
                } else if let staged = stagedResources, staged.baseDirectory != nil, let stagedHit = lookupStaged() {
                    resource = stagedHit
                    generation = staged.generation
                    workerQueue = staged.queue
                } else {
                    resource = nil
                }
            }
        } else {
            resource = nil
        }
        stateLock.unlock()

        if staleRenderVersionRequested {
            urlSchemeTask.didFailWithError(CocoaError(.userCancelled))
            return
        }

        guard hasBase else {
            os_log("🔴 Base directory not set", log: logger, type: .error)
            urlSchemeTask.didFailWithError(NSError(domain: "LocalSchemeHandler", code: -1, userInfo: [NSLocalizedDescriptionKey: "Base directory not set"]))
            return
        }

        let filePath = resolveFilePath(from: url)
        os_log("🔵 Start loading resource: %{private}@", log: logger, type: .debug, filePath)

        guard let resource else {
            os_log("Local image unavailable or not in the document allowlist", log: logger, type: .error)
            failImmediateTask(
                urlSchemeTask,
                generation: generation,
                error: NSError(domain: "LocalSchemeHandler", code: -3, userInfo: [NSLocalizedDescriptionKey: "Resource unavailable or not allowed"]),
                notifyObservers: true
            )
            return
        }

        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        let canonicalPath = resource.canonicalPath
        let groupKey = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        let perImageLimit = Int(min(readLimits.maxImageBytes, UInt64(Int.max)))
        let totalLimit = Int(min(readLimits.maxTotalBytes, UInt64(Int.max)))

        stateLock.lock()
        guard isGenerationLiveLocked(generation) else {
            stateLock.unlock()
            urlSchemeTask.didFailWithError(CocoaError(.userCancelled))
            return
        }

        // Deduplicate concurrent reads of the exact same authorized file within the same generation
        // so repeated requests share one reserved buffer rather than amplifying retained memory.
        if var existingGroup = inFlightTasksByKey[groupKey] {
            activeTasks[key] = (token: token, generation: generation, canonicalPath: canonicalPath, groupID: existingGroup.id)
            existingGroup.waiters.append(InFlightWaiter(task: urlSchemeTask, key: key, token: token, url: url))
            inFlightTasksByKey[groupKey] = existingGroup
            stateLock.unlock()
            return
        }

        // Reserve count and bytes BEFORE dispatching to resourceQueue so queued/in-flight reads
        // cannot outrun main-queue delivery and exceed the aggregate memory budget.
        let usageWithoutPath = aggregateUsageLocked(for: generation, excluding: canonicalPath)
        if usageWithoutPath.distinctCount >= readLimits.maxImageCount {
            stateLock.unlock()
            LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "scheme-budget-count")
            failImmediateTask(urlSchemeTask, generation: generation, error: CocoaError(.fileReadTooLarge), notifyObservers: true)
            return
        }
        let estimatedBytes = Int(min(resource.size, UInt64(Int.max)))
        if estimatedBytes > perImageLimit || usageWithoutPath.totalBytes > totalLimit || estimatedBytes > (totalLimit - usageWithoutPath.totalBytes) {
            stateLock.unlock()
            LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "scheme-budget-bytes")
            failImmediateTask(urlSchemeTask, generation: generation, error: CocoaError(.fileReadTooLarge), notifyObservers: true)
            return
        }

        let groupID = UUID()
        let payloadHolder = DeliveryPayloadHolder()
        let reserved = max(estimatedBytes, committedBytesByKey[groupKey] ?? 0)
        // R48 F-03: Cap each worker's read allocation to its own locked byte reservation so
        // concurrent files that grow in place after authorization can never multiply memory usage
        // above `totalLimit` before post-read revision rejection fires.
        let maxReadBytes = min(reserved, min(perImageLimit, totalLimit - usageWithoutPath.totalBytes))
        let timeoutSeconds = readTimeoutForTesting ?? defaultReadTimeoutSeconds
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.timeoutInFlightGroup(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
        }
        reservedBytesByKey[groupKey] = reserved
        activeTasks[key] = (token: token, generation: generation, canonicalPath: canonicalPath, groupID: groupID)
        inFlightTasksByKey[groupKey] = InFlightGroup(
            id: groupID,
            waiters: [InFlightWaiter(task: urlSchemeTask, key: key, token: token, url: url)],
            payloadHolder: payloadHolder,
            timeoutWorkItem: timeoutWorkItem
        )
        stateLock.unlock()
        let effectiveTimeout = max(0.05, timeoutSeconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutWorkItem)

        let readOverride = self.readResourceOverride
        let pool = self.physicalPoolForTesting
        let capturedHandlerID = self.handlerID

        let runPhysicalRead: () -> Void = { [weak self, pool] in
            // Arm a pool-level stall watchdog bound strictly to `effectiveTimeout` so a physical
            // read that stays hung in kernel I/O even after handler invalidation or `stop()` still
            // transitions into bounded stalled quarantine without breaking the 5-worker active
            // ceiling during normal rapid generation rotations (Q18-08, R53 Q-05).
            let physicalStallWatchdog = DispatchWorkItem { [weak pool] in
                pool?.retireActiveToStalled(groupID: groupID)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + effectiveTimeout,
                execute: physicalStallWatchdog
            )
            // Release physical pool ownership strictly when the filesystem read returns, even if
            // the owning `LocalSchemeHandler` was already torn down and deallocated (R53 Q-05).
            defer {
                physicalStallWatchdog.cancel()
                pool.finishPhysicalRead(groupID: groupID)
            }

            let isCancelled: () -> Bool = { [weak self] in
                guard let self else { return true }
                return !self.isGroupLive(generation: generation, canonicalPath: canonicalPath, groupID: groupID)
            }

            if isCancelled() {
                DispatchQueue.main.async { [weak self] in
                    self?.releaseInFlightIfCancelled(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
                }
                return
            }

            // Compute read budget without keeping a strong reference to `self` across the
            // potentially blocking filesystem read so WebView rebuilds release old handlers immediately.
            let effectiveMaxBytes: Int
            do {
                guard let handler = self else { return }
                handler.stateLock.lock()
                let stillCurrent = handler.isGenerationLiveLocked(generation) && handler.inFlightTasksByKey[groupKey]?.id == groupID
                let currentUsage = handler.aggregateUsageLocked(for: generation, excluding: canonicalPath)
                let currentLimits = handler.activeLimits
                let currentReserved = handler.reservedBytesByKey[groupKey] ?? reserved
                handler.stateLock.unlock()
                guard stillCurrent else {
                    DispatchQueue.main.async { [weak self] in
                        self?.releaseInFlightIfCancelled(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
                    }
                    return
                }
                let curTotalLimit = Int(min(currentLimits.maxTotalBytes, UInt64(Int.max)))
                let curPerImageLimit = Int(min(currentLimits.maxImageBytes, UInt64(Int.max)))
                if currentUsage.distinctCount >= currentLimits.maxImageCount || currentUsage.totalBytes > curTotalLimit {
                    effectiveMaxBytes = -1
                } else {
                    let remainingBudget = max(0, curTotalLimit - currentUsage.totalBytes)
                    effectiveMaxBytes = min(currentReserved, min(maxReadBytes, min(curPerImageLimit, remainingBudget)))
                }
            }

            let result: Result<Data, Error>
            if effectiveMaxBytes < 0 {
                result = .failure(CocoaError(.fileReadTooLarge))
            } else {
                result = Result<Data, Error> {
                    if let readOverride {
                        return try readOverride(resource, effectiveMaxBytes, isCancelled)
                    }
                    return try resource.readBounded(maxBytes: effectiveMaxBytes, verifyRevision: true, shouldCancel: isCancelled)
                }
            }

            // Immediately drop data buffer if all waiters were cancelled before hopping to main queue.
            if isCancelled() {
                DispatchQueue.main.async { [weak self] in
                    self?.releaseInFlightIfCancelled(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
                }
                return
            }

            guard let handler = self else { return }
            // Store payload inside the group's cancellable holder under `stateLock` so a stop() or
            // generation change immediately releases `Data` BEFORE freeing the budget (S2-10).
            handler.stateLock.lock()
            guard handler.isGenerationLiveLocked(generation),
                  let liveGroup = handler.inFlightTasksByKey[groupKey],
                  liveGroup.id == groupID,
                  !liveGroup.waiters.isEmpty else {
                handler.stateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    self?.releaseInFlightIfCancelled(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
                }
                return
            }
            if case .success(let data) = result {
                handler.reservedBytesByKey[groupKey] = max(handler.reservedBytesByKey[groupKey] ?? 0, data.count)
            }
            payloadHolder.result = result
            handler.stateLock.unlock()

            DispatchQueue.main.async { [weak self] in
                self?.completeInFlight(
                    canonicalPath: canonicalPath,
                    generation: generation,
                    groupID: groupID,
                    resource: resource,
                    payloadHolder: payloadHolder
                )
            }
        }

        // Schedule immediately if a global worker slot is available; otherwise queue in bounded FIFO order
        // so the 5th+ healthy image waits for a slot instead of immediately failing ETIMEDOUT (Q17-08, R53 Q-05).
        // Recheck group liveness before acquiring/enqueueing (Q20-09).
        guard isGroupLive(generation: generation, canonicalPath: canonicalPath, groupID: groupID) else {
            return
        }
        let pendingItem = LocalSchemePhysicalReadPool.PendingRead(
            handlerID: capturedHandlerID,
            generation: generation,
            canonicalPath: canonicalPath,
            groupID: groupID,
            queue: workerQueue,
            handler: self,
            isLive: { [weak self] in
                self?.isGroupLive(generation: generation, canonicalPath: canonicalPath, groupID: groupID) ?? false
            },
            execute: runPhysicalRead,
            onExhausted: { [weak self] in
                self?.failInFlightGroupAdmissionExhausted(canonicalPath: canonicalPath, generation: generation, groupID: groupID)
            }
        )
        let startImmediately = pool.acquireOrEnqueue(pendingItem)
        if startImmediately {
            workerQueue.async(execute: runPhysicalRead)
        }
    }

    /// R58 Q-03: Fails queued or incoming image reads immediately when the global admission pool
    /// (including its reserve lane) is hard-exhausted by stalled physical workers.
    private func failInFlightGroupAdmissionExhausted(canonicalPath: String, generation: Int, groupID: UUID) {
        let groupKey = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        stateLock.lock()
        guard isGenerationLiveLocked(generation),
              let group = inFlightTasksByKey[groupKey],
              group.id == groupID else {
            stateLock.unlock()
            return
        }
        group.timeoutWorkItem?.cancel()
        group.payloadHolder.clear()
        inFlightTasksByKey.removeValue(forKey: groupKey)
        reservedBytesByKey.removeValue(forKey: groupKey)
        let waiters = group.waiters
        stateLock.unlock()

        let exhaustedError = NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
        if !waiters.isEmpty {
            LocalResourceDiagnostics.log(exhaustedError, operation: "scheme-read-admission-exhausted")
            let deliver: () -> Void = { [weak self] in
                guard let self else { return }
                self.onReadFailure?()
                self.onReadFailureWithGeneration?(generation)
                for entry in waiters {
                    self.stateLock.lock()
                    let taskToFail: WKURLSchemeTask?
                    if let active = self.activeTasks[entry.key], active.token == entry.token, active.groupID == groupID {
                        self.activeTasks.removeValue(forKey: entry.key)
                        taskToFail = entry.task
                    } else {
                        taskToFail = nil
                    }
                    self.stateLock.unlock()
                    taskToFail?.didFailWithError(exhaustedError)
                }
            }
            if Thread.isMainThread {
                deliver()
            } else {
                DispatchQueue.main.async(execute: deliver)
            }
        }
    }

    private func timeoutInFlightGroup(canonicalPath: String, generation: Int, groupID: UUID) {
        let groupKey = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        let pool = physicalPoolForTesting
        stateLock.lock()
        guard isGenerationLiveLocked(generation),
              let group = inFlightTasksByKey[groupKey],
              group.id == groupID else {
            stateLock.unlock()
            return
        }
        group.timeoutWorkItem?.cancel()
        group.payloadHolder.clear()
        inFlightTasksByKey.removeValue(forKey: groupKey)
        reservedBytesByKey.removeValue(forKey: groupKey)
        let waiters = group.waiters
        stateLock.unlock()

        pool.removePending(handlerID: handlerID, generation: generation, canonicalPath: canonicalPath, groupID: groupID)
        // R51 Q-01 & R53 Q-05: Retire a stalled in-flight physical read to the global bounded
        // stalled quarantine so queued and subsequent healthy image reads are never starved!
        pool.retireActiveToStalled(groupID: groupID)

        let timeoutError = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        if !waiters.isEmpty {
            LocalResourceDiagnostics.log(timeoutError, operation: "scheme-read-timeout")
            onReadFailure?()
            onReadFailureWithGeneration?(generation)
        }
        for entry in waiters {
            stateLock.lock()
            let taskToFail: WKURLSchemeTask?
            if let active = activeTasks[entry.key], active.token == entry.token, active.groupID == groupID {
                activeTasks.removeValue(forKey: entry.key)
                taskToFail = entry.task
            } else {
                taskToFail = nil
            }
            stateLock.unlock()
            taskToFail?.didFailWithError(timeoutError)
        }
    }

    private func releaseInFlightIfCancelled(canonicalPath: String, generation: Int, groupID: UUID) {
        let groupKey = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        let pool = physicalPoolForTesting
        stateLock.lock()
        guard isGenerationLiveLocked(generation),
              let group = inFlightTasksByKey[groupKey],
              group.id == groupID else {
            stateLock.unlock()
            return
        }
        group.timeoutWorkItem?.cancel()
        group.payloadHolder.clear()
        inFlightTasksByKey.removeValue(forKey: groupKey)
        reservedBytesByKey.removeValue(forKey: groupKey)
        let waiters = group.waiters
        stateLock.unlock()

        pool.removePending(handlerID: handlerID, generation: generation, canonicalPath: canonicalPath, groupID: groupID)

        for entry in waiters {
            stateLock.lock()
            let taskToFail: WKURLSchemeTask?
            if let active = activeTasks[entry.key], active.token == entry.token, active.groupID == groupID {
                activeTasks.removeValue(forKey: entry.key)
                taskToFail = entry.task
            } else {
                taskToFail = nil
            }
            stateLock.unlock()
            taskToFail?.didFailWithError(CocoaError(.userCancelled))
        }
    }

    private func isWaiterLiveLocked(_ entry: InFlightWaiter, generation: Int, groupID: UUID) -> Bool {
        guard isGenerationLiveLocked(generation),
              let active = activeTasks[entry.key],
              active.token == entry.token,
              active.groupID == groupID else {
            return false
        }
        return true
    }

    private func completeInFlight(
        canonicalPath: String,
        generation: Int,
        groupID: UUID,
        resource: AuthorizedLocalResource,
        payloadHolder: DeliveryPayloadHolder
    ) {
        let groupKey = GenerationPathKey(generation: generation, canonicalPath: canonicalPath)
        stateLock.lock()
        let isLive = isGenerationLiveLocked(generation)
        let waiters: [InFlightWaiter]
        let capturedResult = payloadHolder.result
        payloadHolder.clear()
        if isLive,
           let group = inFlightTasksByKey[groupKey],
           group.id == groupID {
            group.timeoutWorkItem?.cancel()
            inFlightTasksByKey.removeValue(forKey: groupKey)
            reservedBytesByKey.removeValue(forKey: groupKey)
            waiters = group.waiters
            for entry in waiters {
                deliveringWaiters[entry.key] = (waiter: entry, generation: generation)
            }
        } else {
            waiters = []
        }
        let currentLimits = activeLimits
        let usageWithoutPath = aggregateUsageLocked(for: generation, excluding: canonicalPath)
        stateLock.unlock()

        guard !waiters.isEmpty else { return }

        guard isLive, let result = capturedResult else {
            for entry in waiters {
                stateLock.lock()
                if deliveringWaiters[entry.key]?.waiter.token == entry.token {
                    deliveringWaiters.removeValue(forKey: entry.key)
                }
                let taskToFail: WKURLSchemeTask?
                if let active = activeTasks[entry.key], active.token == entry.token, active.groupID == groupID {
                    activeTasks.removeValue(forKey: entry.key)
                    taskToFail = entry.task
                } else {
                    taskToFail = nil
                }
                stateLock.unlock()
                taskToFail?.didFailWithError(CocoaError(.userCancelled))
            }
            return
        }

        do {
            let data = try result.get()
            guard usageWithoutPath.distinctCount < currentLimits.maxImageCount,
                  UInt64(usageWithoutPath.totalBytes) + UInt64(data.count) <= currentLimits.maxTotalBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            stateLock.lock()
            if isGenerationLiveLocked(generation) {
                committedBytesByKey[groupKey] = data.count
            }
            stateLock.unlock()

            // Deliver per waiter while keeping each waiter cancellable up to its own terminal callback (S2-25, S5-16).
            for entry in waiters {
                stateLock.lock()
                let canSendResponse = isWaiterLiveLocked(entry, generation: generation, groupID: groupID)
                stateLock.unlock()
                guard canSendResponse else { continue }
                entry.task.didReceive(buildResponse(for: entry.url, data: data))

                stateLock.lock()
                let canSendData = isWaiterLiveLocked(entry, generation: generation, groupID: groupID)
                stateLock.unlock()
                guard canSendData else { continue }
                entry.task.didReceive(data)

                stateLock.lock()
                let canFinish = isWaiterLiveLocked(entry, generation: generation, groupID: groupID)
                if canFinish {
                    activeTasks.removeValue(forKey: entry.key)
                    if deliveringWaiters[entry.key]?.waiter.token == entry.token {
                        deliveringWaiters.removeValue(forKey: entry.key)
                    }
                }
                stateLock.unlock()
                guard canFinish else { continue }
                entry.task.didFinish()
            }
        } catch {
            let isCancel = (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue
            if !isCancel {
                LocalResourceDiagnostics.log(error, operation: "scheme-read")
                onReadFailure?()
                onReadFailureWithGeneration?(generation)
            }
            for entry in waiters {
                stateLock.lock()
                if deliveringWaiters[entry.key]?.waiter.token == entry.token {
                    deliveringWaiters.removeValue(forKey: entry.key)
                }
                let taskToFail: WKURLSchemeTask?
                if let active = activeTasks[entry.key], active.token == entry.token, active.groupID == groupID {
                    activeTasks.removeValue(forKey: entry.key)
                    taskToFail = entry.task
                } else {
                    taskToFail = nil
                }
                stateLock.unlock()
                taskToFail?.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let pool = physicalPoolForTesting
        var retiredGroup: (generation: Int, canonicalPath: String, groupID: UUID)?
        stateLock.lock()
        pendingGenerationCancelledTasks.removeValue(forKey: key)
        deliveringWaiters.removeValue(forKey: key)
        if let stopped = activeTasks.removeValue(forKey: key), isGenerationLiveLocked(stopped.generation) {
            let groupKey = GenerationPathKey(generation: stopped.generation, canonicalPath: stopped.canonicalPath)
            if var group = inFlightTasksByKey[groupKey], group.id == stopped.groupID {
                group.waiters.removeAll { $0.key == key && $0.token == stopped.token }
                if group.waiters.isEmpty {
                    // Synchronously release any buffered Data before clearing the byte reservation (S2-10).
                    group.timeoutWorkItem?.cancel()
                    group.payloadHolder.clear()
                    inFlightTasksByKey.removeValue(forKey: groupKey)
                    reservedBytesByKey.removeValue(forKey: groupKey)
                    retiredGroup = (stopped.generation, stopped.canonicalPath, stopped.groupID)
                } else {
                    inFlightTasksByKey[groupKey] = group
                }
            }
        }
        stateLock.unlock()
        if let retiredGroup {
            pool.removePending(
                handlerID: handlerID,
                generation: retiredGroup.generation,
                canonicalPath: retiredGroup.canonicalPath,
                groupID: retiredGroup.groupID
            )
        }
    }

    func resolveFilePath(from url: URL) -> String {
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            if let host = components.host, !host.isEmpty {
                return "/" + host + components.path
            }
            return components.path
        }

        if let host = url.host, !host.isEmpty {
            return "/" + host + url.path
        }
        return url.path
    }

    /// Pure in-memory lookup (zero filesystem syscalls) resolving pre-validated resources.
    func resolveContainedFileURL(from url: URL) -> URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _baseDirectory != nil else { return nil }
        return lookupAuthorizedResourceLocked(for: url)?.canonicalURL
    }

    func resolveAuthorizedResource(for url: URL) -> AuthorizedLocalResource? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _baseDirectory != nil else { return nil }
        return lookupAuthorizedResourceLocked(for: url)
    }

    private func lookupAuthorizedResourceLocked(for url: URL) -> AuthorizedLocalResource? {
        let rawPath = resolveFilePath(from: url)
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        return Self.lookupNormalizedResource(
            standardizedPath: standardized,
            resources: authorizedResourcesByPath,
            prefixAliases: prefixAliases
        )
    }

    func buildResponse(for url: URL, data: Data) -> URLResponse {
        let mime = mimeType(for: url)
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache, no-store, must-revalidate"
        ]

        if let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            return httpResponse
        }

        return URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
    }

    private func mimeType(for url: URL) -> String {
        let fileURL = URL(fileURLWithPath: resolveFilePath(from: url))
        return MarkdownImageDataCollector.mimeType(for: fileURL) ?? "application/octet-stream"
    }
}
