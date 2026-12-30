import Foundation
import Combine

/// Host-only history, independent of LaunchServices' code-signing requirement.
/// An explicitly empty array is a tombstone: never migrate old system entries again.
final class RecentDocumentHistory: ObservableObject {
    /// Side-effect-free policy constant indicating that the shared instance defers defaults I/O (R60 B-F14).
    static let defaultSharedUsesDeferredDefaultsIO = true
    private static let _defaultShared = RecentDocumentHistory(
        defaults: .standard,
        limit: 20,
        deferDefaultsIO: defaultSharedUsesDeferredDefaultsIO
    )
    /// Optional test override so XCTests never touch `UserDefaults.standard` through `.shared` (R60 B-F14).
    static var sharedOverrideForTesting: RecentDocumentHistory?
    static var shared: RecentDocumentHistory { sharedOverrideForTesting ?? _defaultShared }
    private let defaults: UserDefaults
    private let limit: Int
    private let key = "FluxRecentDocumentPaths.v1"
    private let deferDefaultsIO: Bool
    private let ioQueue = DispatchQueue(label: "com.xykong.Markdown.RecentDocumentHistory.IO", qos: .utility)
    private let persistenceLock = NSLock()
    private var cachedPaths: [String]?
    private var hasHydratedFromDefaults: Bool = false
    /// R60 Q-F04: Records whether the persisted key existed in defaults (including an explicit `[]`
    /// tombstone) separately from `cachedPaths.isEmpty` so late `migrate()` calls cannot overwrite
    /// an explicitly cleared list.
    private var hadStoredKeyInDefaults: Bool = false
    private var hasLocalWriteBeforeHydration: Bool = false
    /// R60 Q-F03: Protected by `persistenceLock`. Tracks whether deferred baseline hydration has
    /// finished reconciling on MainActor and whether any pre-hydration mutation is waiting for
    /// that reconciliation before its authoritative merged write is enqueued.
    private var hydrationReconciled: Bool = false
    private var preHydrationMutationPending: Bool = false
    private var pendingMigrationURLs: [URL]?
    /// R59 Q-F10: Paths explicitly removed or replaced before deferred hydration settles so late
    /// hydration merges never resurrect already-moved or obsolete paths.
    private var removedPathsBeforeHydration: Set<String> = []
    private var pendingWriteSequence: UInt64 = 0
    private var completedWriteSequence: UInt64 = 0
    /// R62 Q-F08: Count of admitted/queued move probes awaiting main-queue settlement and
    /// potential removal write registration, protected by `persistenceLock`.
    private var pendingMoveProbeBarrierCount: Int = 0
    private var flushWaiters: [(targetSeq: UInt64, requiresHydrationReconciliation: Bool, requiresMoveProbeSettlement: Bool, completion: (Bool) -> Void)] = []
    private var clearGeneration: UInt64 = 0
    private var pathRecordSequence: UInt64 = 0
    private var lastRecordedSequenceByPath: [String: UInt64] = [:]
    /// Ordered entries displaced past `limit` while one or more mounted move probes are still in flight (Q18-12).
    private var pendingMoveProbeCount: Int = 0
    private var activeMoveProbePaths: [String: Int] = [:]
    private var overflowPaths: [String] = []
    /// Pre-probe baseline preserved while move probes are in flight so a long rename burst on one
    /// file never evicts unrelated recent documents before probes settle (R42 F-15).
    private var preProbeBaselinePaths: [String] = []
    /// Exposed for regression testing bounded sequence-map retention (Q29-30).
    internal var recordedSequenceKeyCountForTesting: Int { lastRecordedSequenceByPath.count }
    /// Exposed for regression testing whether this instance defers UserDefaults I/O off-main (R58 Q-04).
    internal var usesDeferredDefaultsIOForTesting: Bool { deferDefaultsIO }
    /// Optional test seams for off-main hydration & persistence verification (R58 Q-04).
    internal var defaultsReaderForTesting: (() -> [String]?)?
    internal var defaultsWriterForTesting: (([String]) -> Void)?

    init(
        defaults: UserDefaults = .standard,
        limit: Int = 20,
        deferDefaultsIO: Bool = false,
        defaultsReaderForTesting: (() -> [String]?)? = nil
    ) {
        self.defaults = defaults
        self.limit = max(1, limit)
        self.deferDefaultsIO = deferDefaultsIO
        self.defaultsReaderForTesting = defaultsReaderForTesting
        if deferDefaultsIO {
            self.cachedPaths = []
            self.hydrationReconciled = false
            hydrateFromDefaultsAsync()
        } else {
            self.hydrationReconciled = true
        }
    }

    /// True while one or more serialized off-main `UserDefaults` writes, pre-hydration edits
    /// awaiting baseline reconciliation, or admitted/queued move probes awaiting settlement and
    /// removal write registration are still pending (R58 Q-04, R60 Q-F03, R62 Q-F08).
    var hasPendingPersistence: Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        return pendingWriteSequence > completedWriteSequence
            || (preHydrationMutationPending && !hydrationReconciled)
            || pendingMoveProbeBarrierCount > 0
    }

    /// Waits boundedly for all currently queued recent-document history writes — including
    /// pre-hydration baseline merges and admitted/queued rename probes plus their resulting
    /// removal writes — to finish off-main (R58 Q-04, R60 Q-F03, R62 Q-F08).
    func waitForPendingPersistenceAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        persistenceLock.lock()
        let needsReconciliation = preHydrationMutationPending && !hydrationReconciled
        let needsMoveProbes = pendingMoveProbeBarrierCount > 0
        let targetSeq = pendingWriteSequence
        if !needsReconciliation && !needsMoveProbes && completedWriteSequence >= targetSeq {
            persistenceLock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        func finish(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer
            timer = nil
            settleLock.unlock()
            t?.cancel()
            DispatchQueue.main.async { completion(ok) }
        }
        flushWaiters.append((
            targetSeq: targetSeq,
            requiresHydrationReconciliation: needsReconciliation,
            requiresMoveProbeSettlement: needsMoveProbes,
            completion: finish
        ))
        persistenceLock.unlock()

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

    private func hydrateFromDefaultsAsync() {
        let targetDefaults = defaults
        let storageKey = key
        let reader = defaultsReaderForTesting
        ioQueue.async { [weak self] in
            let stored: [String]?
            if let reader {
                stored = reader()
            } else {
                stored = targetDefaults.stringArray(forKey: storageKey)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasHydratedFromDefaults = true
                self.hadStoredKeyInDefaults = (stored != nil)
                let pendingMigration = self.pendingMigrationURLs
                self.pendingMigrationURLs = nil
                let removedBeforeHydration = self.removedPathsBeforeHydration
                self.removedPathsBeforeHydration.removeAll()
                // R59 Q-F09 & Q-F10, R60 Q-F03: Reconcile pre-hydration edits with the stored
                // baseline (or startup migration when the key was genuinely absent) BEFORE
                // enqueuing the authoritative merged write so neither disk nor quit waiters can
                // observe an incomplete pre-merge slice.
                let baselinePaths: [String]?
                if let stored {
                    baselinePaths = stored
                } else if let pendingMigration {
                    baselinePaths = pendingMigration.filter(\.isFileURL).map { $0.standardizedFileURL.path }
                } else {
                    baselinePaths = nil
                }
                if self.hasLocalWriteBeforeHydration {
                    let current = self.cachedPaths ?? []
                    if self.clearGeneration == 0, let baselinePaths, !baselinePaths.isEmpty {
                        // R61 Q-F08: Pass the full deduplicated merge (including any pending
                        // overflow items) into the overflow-aware `savePaths` without pre-truncating
                        // to `limit`, so an in-flight rename probe can still backfill entry #limit.
                        var seen = Set<String>()
                        var merged: [String] = []
                        for path in current where seen.insert(path).inserted {
                            merged.append(path)
                        }
                        for path in self.overflowPaths where !removedBeforeHydration.contains(path) && seen.insert(path).inserted {
                            merged.append(path)
                        }
                        for path in baselinePaths where !removedBeforeHydration.contains(path) && seen.insert(path).inserted {
                            merged.append(path)
                        }
                        self.savePaths(merged)
                    } else {
                        // Persist the exact pre-hydration edit (e.g. Clear Menu `[]`, or `record(C)`
                        // when baseline was empty/absent) now that baseline reconciliation settled.
                        self.persistPaths(current)
                    }
                } else if let stored {
                    let filtered = stored.filter { !removedBeforeHydration.contains($0) }
                    self.cachedPaths = Array(filtered.prefix(self.limit))
                    self.objectWillChange.send()
                } else if let pendingMigration {
                    let filtered = pendingMigration.filter {
                        $0.isFileURL && !removedBeforeHydration.contains($0.standardizedFileURL.path)
                    }
                    self.save(filtered)
                }
                var toNotify: [(Bool) -> Void] = []
                self.persistenceLock.lock()
                self.hydrationReconciled = true
                self.preHydrationMutationPending = false
                let reconciledSeq = self.pendingWriteSequence
                var remaining: [(targetSeq: UInt64, requiresHydrationReconciliation: Bool, requiresMoveProbeSettlement: Bool, completion: (Bool) -> Void)] = []
                for waiter in self.flushWaiters {
                    let effectiveTarget = waiter.requiresHydrationReconciliation
                        ? max(waiter.targetSeq, reconciledSeq)
                        : waiter.targetSeq
                    let stillNeedsProbes = waiter.requiresMoveProbeSettlement && self.pendingMoveProbeBarrierCount > 0
                    let finalTarget = (waiter.requiresMoveProbeSettlement && !stillNeedsProbes)
                        ? max(effectiveTarget, reconciledSeq)
                        : effectiveTarget
                    if !stillNeedsProbes && self.completedWriteSequence >= finalTarget {
                        toNotify.append(waiter.completion)
                    } else {
                        remaining.append((
                            targetSeq: finalTarget,
                            requiresHydrationReconciliation: false,
                            requiresMoveProbeSettlement: stillNeedsProbes,
                            completion: waiter.completion
                        ))
                    }
                }
                self.flushWaiters = remaining
                self.persistenceLock.unlock()
                for cb in toNotify { cb(true) }
            }
        }
    }

    private func persistPaths(_ persisted: [String]) {
        cachedPaths = persisted
        if deferDefaultsIO {
            hasLocalWriteBeforeHydration = true
            if !hasHydratedFromDefaults {
                // R60 Q-F03: Hold pre-hydration mutations in memory until baseline hydration
                // reconciles on MainActor so partial writes never overwrite stored history or
                // prematurely satisfy quit barriers before the merged write completes.
                persistenceLock.lock()
                preHydrationMutationPending = true
                persistenceLock.unlock()
                return
            }
            persistenceLock.lock()
            pendingWriteSequence &+= 1
            let seq = pendingWriteSequence
            persistenceLock.unlock()
            let targetDefaults = defaults
            let storageKey = key
            let writer = defaultsWriterForTesting
            ioQueue.async { [weak self] in
                if let writer {
                    writer(persisted)
                } else {
                    targetDefaults.set(persisted, forKey: storageKey)
                }
                guard let self else { return }
                var toNotify: [(Bool) -> Void] = []
                self.persistenceLock.lock()
                if seq > self.completedWriteSequence {
                    self.completedWriteSequence = seq
                }
                var remaining: [(targetSeq: UInt64, requiresHydrationReconciliation: Bool, requiresMoveProbeSettlement: Bool, completion: (Bool) -> Void)] = []
                for waiter in self.flushWaiters {
                    if !waiter.requiresHydrationReconciliation
                        && !waiter.requiresMoveProbeSettlement
                        && self.completedWriteSequence >= waiter.targetSeq {
                        toNotify.append(waiter.completion)
                    } else {
                        remaining.append(waiter)
                    }
                }
                self.flushWaiters = remaining
                self.persistenceLock.unlock()
                for cb in toNotify { cb(true) }
            }
        } else {
            if let writer = defaultsWriterForTesting {
                writer(persisted)
            } else {
                defaults.set(persisted, forKey: key)
            }
        }
    }

    private func currentPathsSnapshot() -> [String] {
        if deferDefaultsIO {
            return cachedPaths ?? []
        }
        if let cached = cachedPaths {
            return cached
        }
        let loaded = defaultsReaderForTesting?() ?? defaults.stringArray(forKey: key) ?? []
        cachedPaths = loaded
        return loaded
    }

    var urls: [URL] {
        currentPathsSnapshot().map { URL(fileURLWithPath: $0) }
    }

    func migrate(_ systemURLs: [URL]) {
        if deferDefaultsIO {
            if !hasHydratedFromDefaults {
                // R59 Q-F09: Retain migration candidate even if a document was recorded first,
                // unless the user explicitly cleared history.
                if clearGeneration == 0 && pendingMigrationURLs == nil {
                    pendingMigrationURLs = systemURLs
                }
                return
            }
            // R60 Q-F04: Allow migration ONLY on confirmed absence of the persisted key, never
            // overwriting an explicitly stored `[]` tombstone after hydration completed first.
            guard !hadStoredKeyInDefaults, clearGeneration == 0, !hasLocalWriteBeforeHydration, (cachedPaths ?? []).isEmpty else { return }
            save(systemURLs)
            return
        }
        guard defaults.object(forKey: key) == nil else { return }
        save(systemURLs)
    }

    func record(_ url: URL, replacing previousURL: URL? = nil) {
        guard url.isFileURL else { return }
        let newPath = url.standardizedFileURL.path
        if deferDefaultsIO && !hasHydratedFromDefaults {
            removedPathsBeforeHydration.remove(newPath)
        }
        let existing: [URL]
        if let previousURL, previousURL.isFileURL {
            let previousPath = previousURL.standardizedFileURL.path
            existing = urls.filter { $0.standardizedFileURL.path != previousPath }
            if previousPath != newPath {
                if deferDefaultsIO && !hasHydratedFromDefaults {
                    removedPathsBeforeHydration.insert(previousPath)
                }
                overflowPaths.removeAll { $0 == previousPath }
                preProbeBaselinePaths.removeAll { $0 == previousPath }
                lastRecordedSequenceByPath.removeValue(forKey: previousPath)
            }
        } else {
            existing = urls
        }
        pathRecordSequence &+= 1
        lastRecordedSequenceByPath[newPath] = pathRecordSequence
        save([url] + existing)
    }

    /// Removes `path` in place without re-inserting or reordering other entries, backfilling any
    /// slot freed below `limit` from ordered overflow entries captured while move probes were in flight (Q16-05, H16-12, Q17-13, Q18-12).
    private func removePathInPlace(_ path: String) {
        if deferDefaultsIO && !hasHydratedFromDefaults {
            removedPathsBeforeHydration.insert(path)
        }
        let current = urls
        var combinedPaths = current.map { $0.standardizedFileURL.path }
        var seen = Set(combinedPaths)
        for extra in overflowPaths where seen.insert(extra).inserted {
            combinedPaths.append(extra)
        }
        for base in preProbeBaselinePaths where seen.insert(base).inserted {
            combinedPaths.append(base)
        }
        preProbeBaselinePaths.removeAll { $0 == path }
        let filteredPaths = combinedPaths.filter { $0 != path }
        guard filteredPaths.count != combinedPaths.count else { return }
        lastRecordedSequenceByPath.removeValue(forKey: path)
        savePaths(filteredPaths)
    }

    /// Test-injectable off-main classifier distinguishing a confirmed same-document rename/move
    /// (`true`, so `previousURL` is replaced) from a Save As copy (`false`, keeping both entries) (H15-20).
    static var mountedMoveClassifierForTesting: ((URL, URL) -> Bool)?
    /// Optional test seam for bounded per-probe move classification timeout (R59 Q-F11).
    static var moveProbeTimeoutForTesting: TimeInterval?

    /// Self-contained bounded concurrent admission pool for move probes (R59 Q-F11) so a single
    /// stalled `lstat` on an unavailable volume never blocks unrelated local document move checks
    /// or causes unbounded queue/bookkeeping growth, while healthy burst renames queue boundedly
    /// up to `maxPending` instead of being silently dropped when `maxActive` workers are busy.
    /// Keeps `RecentDocumentHistory.swift` standalone-compilable for `Tests/RecentDocumentIntegration/main.swift`.
    private final class MoveProbeAdmission {
        final class Ticket {
            fileprivate weak var pool: MoveProbeAdmission?
            fileprivate let pathKey: String
            fileprivate var timedOut = false
            fileprivate var finished = false
            fileprivate init(pool: MoveProbeAdmission, pathKey: String) {
                self.pool = pool
                self.pathKey = pathKey
            }
            func markTimedOut() { pool?.markTimedOut(self) }
            func finishPhysicalWork() { pool?.finishPhysicalWork(self) }
        }
        private struct PendingProbe {
            let pathKey: String
            let onAdmitted: (Ticket) -> Void
            let onRejected: () -> Void
        }
        static let shared = MoveProbeAdmission(maxActive: 4, maxStalledTotal: 8, maxPending: 64)
        private let lock = NSLock()
        private let maxActive: Int
        private let maxStalledTotal: Int
        private let maxPending: Int
        private var activeCount = 0
        private var stalledCount = 0
        private var stalledByPath: [String: Int] = [:]
        private var pending: [PendingProbe] = []

        init(maxActive: Int, maxStalledTotal: Int, maxPending: Int = 64) {
            self.maxActive = max(1, maxActive)
            self.maxStalledTotal = max(self.maxActive, maxStalledTotal)
            self.maxPending = max(0, maxPending)
        }

        enum SubmitOutcome {
            case admitted(Ticket)
            case queued
            case rejected
        }

        func submit(
            pathKey: String,
            onAdmitted: @escaping (Ticket) -> Void,
            onRejected: @escaping () -> Void
        ) -> SubmitOutcome {
            lock.lock()
            defer { lock.unlock() }
            if (stalledByPath[pathKey] ?? 0) > 0 || stalledCount >= maxStalledTotal {
                return .rejected
            }
            if activeCount < maxActive && (activeCount + stalledCount) < maxStalledTotal {
                activeCount += 1
                return .admitted(Ticket(pool: self, pathKey: pathKey))
            }
            guard pending.count < maxPending else {
                return .rejected
            }
            pending.append(PendingProbe(pathKey: pathKey, onAdmitted: onAdmitted, onRejected: onRejected))
            return .queued
        }

        private func drainPendingLocked() -> (admitted: [(Ticket, (Ticket) -> Void)], rejected: [() -> Void]) {
            guard !pending.isEmpty else { return ([], []) }
            var admitted: [(Ticket, (Ticket) -> Void)] = []
            var rejected: [() -> Void] = []
            if stalledCount >= maxStalledTotal {
                rejected = pending.map(\.onRejected)
                pending.removeAll()
                return (admitted, rejected)
            }
            var remaining: [PendingProbe] = []
            remaining.reserveCapacity(pending.count)
            for item in pending {
                if (stalledByPath[item.pathKey] ?? 0) > 0 {
                    rejected.append(item.onRejected)
                } else if activeCount < maxActive && (activeCount + stalledCount) < maxStalledTotal {
                    activeCount += 1
                    admitted.append((Ticket(pool: self, pathKey: item.pathKey), item.onAdmitted))
                } else {
                    remaining.append(item)
                }
            }
            pending = remaining
            return (admitted, rejected)
        }

        fileprivate func markTimedOut(_ ticket: Ticket) {
            lock.lock()
            guard !ticket.timedOut, !ticket.finished, ticket.pool === self else { lock.unlock(); return }
            ticket.timedOut = true
            activeCount = max(0, activeCount - 1)
            stalledCount += 1
            stalledByPath[ticket.pathKey, default: 0] += 1
            let drained = drainPendingLocked()
            lock.unlock()
            for reject in drained.rejected { reject() }
            for (nextTicket, start) in drained.admitted { start(nextTicket) }
        }

        fileprivate func finishPhysicalWork(_ ticket: Ticket) {
            lock.lock()
            guard !ticket.finished, ticket.pool === self else { lock.unlock(); return }
            let wasTimedOut = ticket.timedOut
            ticket.finished = true
            ticket.pool = nil
            if wasTimedOut {
                stalledCount = max(0, stalledCount - 1)
                if let c = stalledByPath[ticket.pathKey] {
                    if c <= 1 { stalledByPath.removeValue(forKey: ticket.pathKey) }
                    else { stalledByPath[ticket.pathKey] = c - 1 }
                }
            } else {
                activeCount = max(0, activeCount - 1)
            }
            let drained = drainPendingLocked()
            lock.unlock()
            for reject in drained.rejected { reject() }
            for (nextTicket, start) in drained.admitted { start(nextTicket) }
        }
    }

    private static let moveProbeQueue = DispatchQueue(
        label: "com.xykong.Markdown.RecentMoveProbe",
        qos: .utility,
        attributes: .concurrent
    )

    /// Records a mounted document URL transition without performing synchronous disk I/O on the
    /// view callback. Immediately records `newURL` once, then off-main checks under bounded
    /// concurrent admission and a monotonic deadline whether `previousURL` moved/renamed to `newURL`
    /// (old path absent OR identical physical `(dev, ino)`). A late positive classification only
    /// removes `previousURL` in place if history has not been cleared and `previousURL` has not been
    /// independently re-recorded since (H15-20, Q16-05, H16-12, Q17-13, Q18-12, R59 Q-F11).
    func recordMountedDocumentURLChange(
        from previousURL: URL?,
        to newURL: URL?,
        completion: (() -> Void)? = nil
    ) {
        guard let newURL, newURL.isFileURL else {
            completion?()
            return
        }
        let newPath = newURL.standardizedFileURL.path
        let previousPath = previousURL?.isFileURL == true ? previousURL!.standardizedFileURL.path : nil
        let expectedPreviousSeq = previousPath.flatMap { lastRecordedSequenceByPath[$0] }
        let willProbeMove = previousURL != nil && previousPath != nil && previousPath != newPath
        guard willProbeMove, let previousURL, let previousPath else {
            record(newURL)
            completion?()
            return
        }

        let expectedClearGen = clearGeneration
        let timeout = max(0.05, Self.moveProbeTimeoutForTesting ?? 5.0)
        let classifier = Self.mountedMoveClassifierForTesting ?? Self.isConfirmedFileMoveOffMain

        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        var activeTicket: MoveProbeAdmission.Ticket?
        func settleOnce(moved: Bool, timedOut: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let item = watchdog
            watchdog = nil
            let ticketToMark = timedOut ? activeTicket : nil
            settleLock.unlock()
            item?.cancel()
            ticketToMark?.markTimedOut()
            DispatchQueue.main.async { [weak self] in
                if let self, self.clearGeneration == expectedClearGen {
                    if moved, self.lastRecordedSequenceByPath[previousPath] == expectedPreviousSeq {
                        self.removePathInPlace(previousPath)
                    }
                    if let remaining = self.activeMoveProbePaths[previousPath] {
                        if remaining <= 1 {
                            self.activeMoveProbePaths.removeValue(forKey: previousPath)
                        } else {
                            self.activeMoveProbePaths[previousPath] = remaining - 1
                        }
                    }
                    self.pendingMoveProbeCount = max(0, self.pendingMoveProbeCount - 1)
                    if self.pendingMoveProbeCount == 0 {
                        self.overflowPaths.removeAll()
                        self.preProbeBaselinePaths.removeAll()
                    }
                    self.pruneRecordedSequences(retaining: self.currentPathsSnapshot())
                }
                if let self {
                    // R62 Q-F08: Release the move-probe persistence barrier ONLY AFTER any
                    // confirmed removal write has been registered on MainActor, then wake waiters
                    // once that final write sequence completes.
                    var toNotify: [(Bool) -> Void] = []
                    self.persistenceLock.lock()
                    if self.clearGeneration == expectedClearGen {
                        self.pendingMoveProbeBarrierCount = max(0, self.pendingMoveProbeBarrierCount - 1)
                    }
                    let latestSeq = self.pendingWriteSequence
                    let probesDrained = (self.pendingMoveProbeBarrierCount == 0)
                    if probesDrained {
                        var remaining: [(targetSeq: UInt64, requiresHydrationReconciliation: Bool, requiresMoveProbeSettlement: Bool, completion: (Bool) -> Void)] = []
                        for waiter in self.flushWaiters {
                            let effectiveTarget = waiter.requiresMoveProbeSettlement
                                ? max(waiter.targetSeq, latestSeq)
                                : waiter.targetSeq
                            if !waiter.requiresHydrationReconciliation && self.completedWriteSequence >= effectiveTarget {
                                toNotify.append(waiter.completion)
                            } else {
                                remaining.append((
                                    targetSeq: effectiveTarget,
                                    requiresHydrationReconciliation: waiter.requiresHydrationReconciliation,
                                    requiresMoveProbeSettlement: false,
                                    completion: waiter.completion
                                ))
                            }
                        }
                        self.flushWaiters = remaining
                    }
                    self.persistenceLock.unlock()
                    for cb in toNotify { cb(true) }
                }
                completion?()
            }
        }

        func startProbe(with ticket: MoveProbeAdmission.Ticket) {
            let timer = DispatchWorkItem {
                settleOnce(moved: false, timedOut: true)
            }
            settleLock.lock()
            if settled {
                settleLock.unlock()
                ticket.finishPhysicalWork()
                return
            }
            activeTicket = ticket
            watchdog = timer
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            Self.moveProbeQueue.async {
                defer { ticket.finishPhysicalWork() }
                let moved = classifier(previousURL, newURL)
                settleOnce(moved: moved, timedOut: false)
            }
        }

        // Acquire a bounded concurrent move-probe slot (or bounded wait-queue spot) BEFORE
        // installing provisional bookkeeping so stalled paths or exhausted capacity fail fast
        // without unbounded bookkeeping growth, while healthy burst renames still complete cleanly.
        let outcome = MoveProbeAdmission.shared.submit(
            pathKey: previousPath,
            onAdmitted: { ticket in
                startProbe(with: ticket)
            },
            onRejected: {
                settleOnce(moved: false, timedOut: false)
            }
        )
        guard case .rejected = outcome else {
            if pendingMoveProbeCount == 0 {
                preProbeBaselinePaths = urls.map { $0.standardizedFileURL.path }
            }
            pendingMoveProbeCount += 1
            persistenceLock.lock()
            pendingMoveProbeBarrierCount += 1
            persistenceLock.unlock()
            activeMoveProbePaths[previousPath, default: 0] += 1
            record(newURL)
            if case .admitted(let ticket) = outcome {
                startProbe(with: ticket)
            }
            return
        }
        record(newURL)
        completion?()
    }

    private static func isConfirmedFileMoveOffMain(from oldURL: URL, to newURL: URL) -> Bool {
        var oldStat = stat()
        let oldExists = oldURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &oldStat) == 0
        }
        if !oldExists {
            return errno == ENOENT || errno == ENOTDIR
        }
        var newStat = stat()
        let newExists = newURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &newStat) == 0
        }
        if newExists && oldStat.st_dev == newStat.st_dev && oldStat.st_ino == newStat.st_ino {
            // Case-only rename on a case-insensitive APFS volume (same inode!).
            return true
        }
        // Both distinct files exist on disk (e.g. Save As copy): keep both entries.
        return false
    }

    func clear() {
        clearGeneration &+= 1
        pendingMigrationURLs = nil
        removedPathsBeforeHydration.removeAll()
        pendingMoveProbeCount = 0
        activeMoveProbePaths.removeAll()
        lastRecordedSequenceByPath.removeAll()
        overflowPaths.removeAll()
        preProbeBaselinePaths.removeAll()
        objectWillChange.send()
        persistPaths([])
        var toNotify: [(Bool) -> Void] = []
        persistenceLock.lock()
        pendingMoveProbeBarrierCount = 0
        let latestSeq = pendingWriteSequence
        var remaining: [(targetSeq: UInt64, requiresHydrationReconciliation: Bool, requiresMoveProbeSettlement: Bool, completion: (Bool) -> Void)] = []
        for waiter in flushWaiters {
            let effectiveTarget = waiter.requiresMoveProbeSettlement ? max(waiter.targetSeq, latestSeq) : waiter.targetSeq
            if !waiter.requiresHydrationReconciliation && completedWriteSequence >= effectiveTarget {
                toNotify.append(waiter.completion)
            } else {
                remaining.append((
                    targetSeq: effectiveTarget,
                    requiresHydrationReconciliation: waiter.requiresHydrationReconciliation,
                    requiresMoveProbeSettlement: false,
                    completion: waiter.completion
                ))
            }
        }
        flushWaiters = remaining
        persistenceLock.unlock()
        for cb in toNotify { cb(true) }
    }

    private func save(_ urls: [URL]) {
        var combined = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
        if pendingMoveProbeCount > 0 {
            if !overflowPaths.isEmpty {
                combined.append(contentsOf: overflowPaths)
            }
            if !preProbeBaselinePaths.isEmpty {
                combined.append(contentsOf: preProbeBaselinePaths)
            }
        }
        savePaths(combined)
    }

    private func pruneRecordedSequences(retaining visiblePaths: [String]) {
        var retain = Set(visiblePaths)
        retain.formUnion(overflowPaths)
        retain.formUnion(preProbeBaselinePaths)
        retain.formUnion(activeMoveProbePaths.keys)
        lastRecordedSequenceByPath = lastRecordedSequenceByPath.filter { retain.contains($0.key) }
    }

    private func savePaths(_ rawPaths: [String]) {
        var seen = Set<String>()
        let unique = rawPaths.filter { seen.insert($0).inserted }
        if pendingMoveProbeCount > 0 {
            // R42 F-15: Preserve displaced baseline entries in overflow alongside recent overflow
            // without letting a burst of chained renames of a single file evict unrelated entries.
            let tail = Array(unique.dropFirst(limit))
            let regularCap = max(limit, 20)
            let baselineSet = Set(preProbeBaselinePaths)
            var kept: [String] = []
            var nonBaselineCount = 0
            for p in tail {
                if baselineSet.contains(p) {
                    kept.append(p)
                } else if nonBaselineCount < regularCap {
                    kept.append(p)
                    nonBaselineCount += 1
                }
            }
            overflowPaths = kept
        } else {
            overflowPaths.removeAll()
        }
        let persisted = Array(unique.prefix(limit))
        pruneRecordedSequences(retaining: persisted)
        objectWillChange.send()
        persistPaths(persisted)
    }
}
