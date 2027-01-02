import AppKit
import Foundation

/// Serializes confirmed file publications (HTML exports, PDF exports, reproduction ZIPs,
/// text reports) per physical destination in confirmation order without performing any
/// filesystem symlink resolution on the main thread and without retaining per-destination
/// entries after in-flight writes drain (H11-02, H11-03, H11-14, H11-16).
final class DestinationPublicationQueue {
    static let shared = DestinationPublicationQueue()

    enum PublicationOutcome: Equatable {
        case succeeded
        case failed
        case cancelled
        case superseded
    }

    struct FlushSummary: Equatable {
        let drained: Bool
        let failedCount: Int
        var allSucceeded: Bool { drained && failedCount == 0 }
    }

    /// Controllable monotonic uptime clock for deterministic timeout testing (R41 F-24).
    var uptimeProviderForTesting: (() -> TimeInterval)?
    private func currentUptime() -> TimeInterval {
        uptimeProviderForTesting?() ?? ProcessInfo.processInfo.systemUptime
    }

    /// Observes `hostWindow` forwarded into `resolveEffectiveExpectationAsync` for sheet-vs-modal tests (R41 F-18).
    var replaceConfirmationHostWindowObserverForTesting: ((NSWindow?) -> Void)?

    /// Test helper tracking live `ExpectationBox` allocations to verify cancelled tickets release
    /// their captured state instead of retaining unbounded state (R41 F-24).
    private static let liveBoxCounterLock = NSLock()
    private static var _liveExpectationBoxCount: Int = 0
    static var liveExpectationBoxCountForTesting: Int {
        liveBoxCounterLock.lock(); defer { liveBoxCounterLock.unlock() }
        return _liveExpectationBoxCount
    }

    fileprivate final class ExpectationBox: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var resolved: DestinationExpectation?
        private var cancelled = false
        private let deadlineUptime: TimeInterval?
        private let uptimeProvider: () -> TimeInterval
        private var waiters: Int = 0

        init(immediate: DestinationExpectation) {
            self.resolved = immediate
            self.deadlineUptime = nil
            self.uptimeProvider = { ProcessInfo.processInfo.systemUptime }
            DestinationPublicationQueue.liveBoxCounterLock.lock()
            DestinationPublicationQueue._liveExpectationBoxCount += 1
            DestinationPublicationQueue.liveBoxCounterLock.unlock()
        }

        init(deadlineUptime: TimeInterval? = nil, uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
            self.resolved = nil
            self.deadlineUptime = deadlineUptime
            self.uptimeProvider = uptimeProvider
            DestinationPublicationQueue.liveBoxCounterLock.lock()
            DestinationPublicationQueue._liveExpectationBoxCount += 1
            DestinationPublicationQueue.liveBoxCounterLock.unlock()
        }

        deinit {
            DestinationPublicationQueue.liveBoxCounterLock.lock()
            DestinationPublicationQueue._liveExpectationBoxCount = max(0, DestinationPublicationQueue._liveExpectationBoxCount - 1)
            DestinationPublicationQueue.liveBoxCounterLock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            if resolved == nil {
                resolved = .captureTimedOut
            }
            let toSignal = waiters
            waiters = 0
            lock.unlock()
            for _ in 0..<toSignal {
                semaphore.signal()
            }
        }

        func fulfill(_ value: DestinationExpectation, enforceDeadline: Bool = true) {
            lock.lock()
            guard resolved == nil else {
                lock.unlock()
                return
            }
            // R40 F-09: Enforce the reservation completion deadline inside ExpectationBox so a
            // slow probe returning after its budget can never escape timeout even if enqueue
            // occurs after lengthy export preparation.
            if cancelled || (enforceDeadline && deadlineUptime.map { uptimeProvider() >= $0 } == true) {
                resolved = .captureTimedOut
            } else {
                resolved = value
            }
            let toSignal = waiters
            waiters = 0
            lock.unlock()
            for _ in 0..<toSignal {
                semaphore.signal()
            }
        }

        var immediateValue: DestinationExpectation? {
            lock.lock()
            defer { lock.unlock() }
            if resolved == nil, let deadlineUptime, uptimeProvider() >= deadlineUptime {
                resolved = .captureTimedOut
            }
            return resolved
        }

        func awaitResult(timeout: TimeInterval) -> DestinationExpectation {
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if let deadlineUptime, uptimeProvider() >= deadlineUptime {
                resolved = .captureTimedOut
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return .captureTimedOut
            }
            let boundedTimeout: TimeInterval
            if let deadlineUptime {
                boundedTimeout = min(timeout, max(0, deadlineUptime - uptimeProvider()))
            } else {
                boundedTimeout = timeout
            }
            if boundedTimeout <= 0 {
                resolved = .captureTimedOut
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return .captureTimedOut
            }
            waiters += 1
            lock.unlock()
            let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if waitResult == .timedOut {
                waiters = max(0, waiters - 1)
                resolved = .captureTimedOut
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return .captureTimedOut
            }
            let finalValue = resolved ?? .captureTimedOut
            lock.unlock()
            return finalValue
        }
    }

    internal final class KeyBox: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private let deadlineUptime: TimeInterval?
        private let uptimeProvider: () -> TimeInterval
        private var resolved: String??
        private var waiters: Int = 0

        init(
            deadlineUptime: TimeInterval? = nil,
            uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) {
            self.deadlineUptime = deadlineUptime
            self.uptimeProvider = uptimeProvider
        }

        func cancel() {
            lock.lock()
            guard resolved == nil else {
                lock.unlock()
                return
            }
            resolved = .some(nil)
            let toSignal = waiters
            waiters = 0
            lock.unlock()
            for _ in 0..<toSignal {
                semaphore.signal()
            }
        }

        func fulfill(_ value: String?, enforceDeadline: Bool = true) {
            lock.lock()
            guard resolved == nil else {
                lock.unlock()
                return
            }
            // R46 F-09: Enforce the same monotonic publication deadline as ExpectationBox so a
            // key resolver finishing after the deadline cannot admit a late destination key.
            if enforceDeadline, let deadlineUptime, uptimeProvider() >= deadlineUptime {
                resolved = .some(nil)
            } else {
                resolved = .some(value)
            }
            let toSignal = waiters
            waiters = 0
            lock.unlock()
            for _ in 0..<toSignal {
                semaphore.signal()
            }
        }

        func awaitResult(timeout: TimeInterval, afterWaitBeforeRelockHook: (() -> Void)? = nil) -> String? {
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if let deadlineUptime, uptimeProvider() >= deadlineUptime {
                resolved = .some(nil)
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return nil
            }
            let boundedTimeout: TimeInterval
            if let deadlineUptime {
                boundedTimeout = min(timeout, max(0, deadlineUptime - uptimeProvider()))
            } else {
                boundedTimeout = timeout
            }
            if boundedTimeout <= 0 {
                resolved = .some(nil)
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return nil
            }
            waiters += 1
            lock.unlock()
            let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
            afterWaitBeforeRelockHook?()
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if waitResult == .timedOut || (deadlineUptime.map { uptimeProvider() >= $0 } == true) {
                waiters = max(0, waiters - 1)
                resolved = .some(nil)
                let toSignal = waiters
                waiters = 0
                lock.unlock()
                for _ in 0..<toSignal {
                    semaphore.signal()
                }
                return nil
            }
            let finalValue = resolved ?? nil
            lock.unlock()
            return finalValue
        }
    }

    /// Thread-safe, idempotent cancellation token for revision-bound replacement confirmations so
    /// an export watchdog timeout can dismiss an open Replace sheet and release the destination
    /// publication queue immediately without waiting for user input (F-03).
    final class ConfirmationCancellationToken {
        private let lock = NSLock()
        private var cancelled = false
        private var handlers: [(id: UUID, handler: () -> Void)] = []

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        @discardableResult
        func onCancel(_ handler: @escaping () -> Void) -> UUID? {
            lock.lock()
            let alreadyCancelled = cancelled
            let tokenID: UUID?
            if !alreadyCancelled {
                let id = UUID()
                handlers.append((id: id, handler: handler))
                tokenID = id
            } else {
                tokenID = nil
            }
            lock.unlock()
            if alreadyCancelled {
                handler()
            }
            return tokenID
        }

        /// R46 F-10: Retires a prompt-scoped cancellation handler when its modal/sheet finishes so
        /// a subsequent pre-commit timeout cannot abort an unrelated later modal dialog.
        func removeCancelHandler(_ id: UUID) {
            lock.lock()
            handlers.removeAll { $0.id == id }
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            guard !cancelled else { lock.unlock(); return }
            cancelled = true
            let toRun = handlers.map(\.handler)
            handlers.removeAll()
            lock.unlock()
            for fn in toRun { fn() }
        }
    }

    struct Ticket: Hashable {
        fileprivate let sequence: UInt64
        fileprivate let expectationBox: ExpectationBox
        fileprivate let captureTimeout: TimeInterval
        fileprivate let reservedDeadlineUptime: TimeInterval

        var expectation: DestinationExpectation {
            expectationBox.immediateValue ?? .allowOverwrite
        }

        fileprivate init(
            sequence: UInt64,
            expectation: DestinationExpectation = .allowOverwrite
        ) {
            self.sequence = sequence
            self.expectationBox = ExpectationBox(immediate: expectation)
            self.captureTimeout = 0
            self.reservedDeadlineUptime = 0
        }

        fileprivate init(
            sequence: UInt64,
            expectationBox: ExpectationBox,
            captureTimeout: TimeInterval,
            reservedDeadlineUptime: TimeInterval
        ) {
            self.sequence = sequence
            self.expectationBox = expectationBox
            self.captureTimeout = captureTimeout
            self.reservedDeadlineUptime = reservedDeadlineUptime
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(sequence)
        }

        static func == (lhs: Ticket, rhs: Ticket) -> Bool {
            lhs.sequence == rhs.sequence
        }
    }

    private final class DrainWaiter {
        let id = UUID()
        let timer: DispatchSourceTimer
        let completion: (FlushSummary) -> Void
        var failedCount = 0

        init(timer: DispatchSourceTimer, completion: @escaping (FlushSummary) -> Void) {
            self.timer = timer
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private let resolveQueue = DispatchQueue(
        label: "com.xykong.Markdown.DestinationPublication.Resolve",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var nextSequence: UInt64 = 0
    private var inFlightTickets = Set<UInt64>()
    private var activeKeyBoxByTicket: [UInt64: KeyBox] = [:]
    private var queuesByKey: [String: DispatchQueue] = [:]
    private var pendingCountByKey: [String: Int] = [:]
    private var highWaterByKey: [String: UInt64] = [:]
    /// Synchronous raw-path enqueue high-water mark so an older ticket enqueued AFTER a newer
    /// ticket for the same destination URL is deterministically superseded even if concurrent
    /// resolution blocks race under heavy CPU load (`Q24-10`, `QS-03`).
    private var enqueuedHighWaterByRawPath: [String: UInt64] = [:]
    private struct PublishedRevisionEntry {
        let revision: BoundedFileReader.FileRevisionSnapshot
        let validThroughSequence: UInt64
    }
    private var lastPublishedRevisionByKey: [String: PublishedRevisionEntry] = [:]
    private var drainWaiters: [DrainWaiter] = []

    /// True when one or more confirmed destination saves (reports, HTML/PDF exports, ZIPs, drafts)
    /// are still resolving or writing and must survive view closure/quit (H13-02).
    var hasPendingConfirmedWrites: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !inFlightTickets.isEmpty
    }

    /// Waits up to `timeout` seconds for all currently in-flight confirmed destination writes to
    /// finish before quitting, reporting both drain completion and whether any write failed (H13-02, Q14-11, H14-05).
    func flushPendingWritesWithSummaryAsync(timeout: TimeInterval, completion: @escaping (FlushSummary) -> Void) {
        lock.lock()
        if inFlightTickets.isEmpty {
            lock.unlock()
            DispatchQueue.main.async { completion(FlushSummary(drained: true, failedCount: 0)) }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        let waiter = DrainWaiter(timer: timer, completion: completion)
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self, weak waiter] in
            guard let self, let waiter else { return }
            self.lock.lock()
            let idx = self.drainWaiters.firstIndex { $0.id == waiter.id }
            let removed = idx.map { self.drainWaiters.remove(at: $0) }
            let failed = removed?.failedCount ?? 0
            self.lock.unlock()
            removed?.timer.cancel()
            if let cb = removed?.completion {
                DispatchQueue.main.async { cb(FlushSummary(drained: false, failedCount: failed)) }
            }
        }
        drainWaiters.append(waiter)
        lock.unlock()
        timer.resume()
    }

    /// Waits up to `timeout` seconds for all currently in-flight confirmed destination writes to
    /// finish before quitting; returns `true` ONLY when all writes drained with zero failures (H13-02, Q14-11, H14-05).
    func flushPendingWritesAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        flushPendingWritesWithSummaryAsync(timeout: timeout) { summary in
            completion(summary.allSucceeded)
        }
    }

    private func recordOutcomeLocked(_ outcome: PublicationOutcome) {
        if outcome == .failed {
            for waiter in drainWaiters {
                waiter.failedCount += 1
            }
        }
    }

    private func takeDrainWaitersIfIdleLocked() -> [(waiter: DrainWaiter, failedCount: Int)] {
        guard inFlightTickets.isEmpty, !drainWaiters.isEmpty else { return [] }
        let waiters = drainWaiters.map { (waiter: $0, failedCount: $0.failedCount) }
        drainWaiters.removeAll()
        return waiters
    }

    private func notifyDrainedWaiters(_ waiters: [(waiter: DrainWaiter, failedCount: Int)]) {
        for entry in waiters {
            entry.waiter.timer.cancel()
            let summary = FlushSummary(drained: true, failedCount: entry.failedCount)
            DispatchQueue.main.async { entry.waiter.completion(summary) }
        }
    }

    /// Optional test hook replacing off-main canonical path resolution to simulate slow mounts (H11-14).
    var canonicalPathResolverForTesting: ((URL) -> String)?
    /// Optional test hook overriding volume case-sensitivity detection for deterministic
    /// case-insensitive vs case-sensitive destination key verification (Q22-02).
    var volumeCaseSensitiveOverrideForTesting: ((URL) -> Bool)?
    /// Optional test hook overriding off-main destination metadata capture so stalled shares can
    /// be tested without blocking the UI thread (Q24-10).
    var destinationExpectationProviderForTesting: ((URL) -> DestinationExpectation)?
    /// Optional bounded wait for off-main destination metadata capture (Q24-10).
    var expectationCaptureTimeoutForTesting: TimeInterval?
    internal var hasPendingTicketsForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !inFlightTickets.isEmpty
    }
    private let defaultExpectationCaptureTimeout: TimeInterval = 5.0
    /// Optional test cap on concurrent physical expectation probes (F-04).
    var maxPhysicalExpectationProbesForTesting: Int?
    private let defaultMaxPhysicalExpectationProbes = 8
    private let expectationProbeCapLock = NSLock()
    private var activePhysicalExpectationProbes = 0
    internal var activePhysicalExpectationProbeCountForTesting: Int {
        expectationProbeCapLock.lock(); defer { expectationProbeCapLock.unlock() }
        return activePhysicalExpectationProbes
    }
    /// R40 F-15: Cancellation lives on each ticket's `ExpectationBox` rather than a queue-wide
    /// sequence set, so cancelled ticket IDs never accumulate for the life of the queue.
    internal var retainedCancelledTicketCountForTesting: Int { 0 }
    /// Optional test cap on concurrent physical destination-key resolutions (QS-03).
    var maxPhysicalKeyLookupsForTesting: Int?
    private let defaultMaxPhysicalKeyLookups = 8
    private let keyLookupCapLock = NSLock()
    private var activePhysicalKeyLookups = 0
    private let expectationCaptureQueue = DispatchQueue(
        label: "com.xykong.Markdown.DestinationPublication.Expectation",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let keyResolveQueue = DispatchQueue(
        label: "com.xykong.Markdown.DestinationPublication.KeyResolve",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Computes a stable physical destination key anchored on the nearest existing ancestor
    /// directory's kernel `(st_dev, st_ino)` identity plus volume-aware leaf case folding so
    /// case variants of an absent file (e.g. `Diagram.png` vs `diagram.png`) serialize on a
    /// case-insensitive volume while remaining distinct on a case-sensitive volume (Q22-02).
    static func canonicalDestinationKey(
        for url: URL,
        volumeCaseSensitiveOverride: ((URL) -> Bool)? = nil
    ) -> String {
        let standardized = url.standardizedFileURL
        var trailingComponents: [String] = []
        var cursor = standardized
        let fm = FileManager.default

        // Walk up to the nearest existing ancestor (starting from parent so an existing leaf
        // still anchors on its parent directory + leaf spelling, or resolves directory symlinks).
        var ancestor = cursor.deletingLastPathComponent()
        trailingComponents.append(cursor.lastPathComponent)
        while !fm.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            trailingComponents.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        trailingComponents.reverse()

        let resolvedAncestor = ancestor.resolvingSymlinksInPath().standardizedFileURL
        var st = stat()
        let hasStat = resolvedAncestor.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return stat(path, &st) == 0
        }
        let anchorPrefix: String
        if hasStat {
            anchorPrefix = "dev:\(st.st_dev):ino:\(st.st_ino)"
        } else {
            anchorPrefix = "path:\(resolvedAncestor.path)"
        }

        let isCaseSensitive: Bool
        if let override = volumeCaseSensitiveOverride {
            isCaseSensitive = override(resolvedAncestor)
        } else if let values = try? resolvedAncestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
                  let flag = values.volumeSupportsCaseSensitiveNames {
            isCaseSensitive = flag
        } else {
            let pc = resolvedAncestor.withUnsafeFileSystemRepresentation { path -> Int in
                guard let path else { return -1 }
                return pathconf(path, _PC_CASE_SENSITIVE)
            }
            // Default to case-insensitive (macOS APFS/HFS+ default) when indeterminate.
            isCaseSensitive = (pc == 1)
        }

        let normalizedTail = trailingComponents.map { component -> String in
            if isCaseSensitive {
                return component
            }
            return component.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
        }.joined(separator: "/")

        return "\(anchorPrefix)/\(normalizedTail)"
    }

    /// Allocates a confirmation-order ticket synchronously with ZERO filesystem I/O.
    /// Every reserved ticket MUST either be passed to `enqueueConfirmedWrite*`
    /// or retired via `cancelTicket(_:)` if aborted before enqueue.
    func reserveTicket(expectation: DestinationExpectation = .allowOverwrite) -> Ticket {
        lock.lock()
        nextSequence &+= 1
        let seq = nextSequence
        inFlightTickets.insert(seq)
        lock.unlock()
        return Ticket(sequence: seq, expectation: expectation)
    }

    /// Allocates a confirmation-order ticket synchronously with ZERO main-thread filesystem I/O,
    /// immediately registering the ticket in `inFlightTickets` while capturing the destination's
    /// `.mustNotExist` / `.replaceExisting(revision)` / `.unconfirmedExisting(revision)` state
    /// off-main under a bounded deadline (Q22-01, Q24-10, Q27-01).
    /// When an existing file is observed off-main without a matching `confirmedExistingRevision`,
    /// the ticket resolves to `.unconfirmedExisting(observed)` so competing files created after
    /// Save confirmation are never overwritten without revision-bound consent.
    func reserveTicket(
        for destinationURL: URL,
        confirmedExistingRevision: BoundedFileReader.FileRevisionSnapshot? = nil
    ) -> Ticket {
        lock.lock()
        nextSequence &+= 1
        let seq = nextSequence
        inFlightTickets.insert(seq)
        lock.unlock()

        let timeout = max(0.05, expectationCaptureTimeoutForTesting ?? defaultExpectationCaptureTimeout)
        let uptimeFn: () -> TimeInterval = uptimeProviderForTesting ?? { ProcessInfo.processInfo.systemUptime }
        let reservedDeadline = uptimeFn() + timeout
        let box = ExpectationBox(deadlineUptime: reservedDeadline, uptimeProvider: uptimeFn)
        let provider = destinationExpectationProviderForTesting ?? { DestinationExpectation.capture(at: $0) }
        let maxProbes = max(1, maxPhysicalExpectationProbesForTesting ?? defaultMaxPhysicalExpectationProbes)

        // F-04 & R40 F-15: Cap physical expectation probes globally from reservation onward so
        // repeated cancelled or timed-out saves on a stalled volume cannot accumulate unbounded
        // blocked filesystem workers; track cancellation directly on `box` so no ticket IDs leak.
        expectationProbeCapLock.lock()
        let acquiredProbeSlot: Bool
        if activePhysicalExpectationProbes < maxProbes {
            activePhysicalExpectationProbes += 1
            acquiredProbeSlot = true
        } else {
            acquiredProbeSlot = false
        }
        expectationProbeCapLock.unlock()

        if !acquiredProbeSlot {
            box.fulfill(.captureTimedOut, enforceDeadline: false)
        } else {
            expectationCaptureQueue.async { [weak self] in
                guard let self else {
                    box.fulfill(.captureTimedOut, enforceDeadline: false)
                    return
                }
                defer {
                    self.expectationProbeCapLock.lock()
                    self.activePhysicalExpectationProbes = max(0, self.activePhysicalExpectationProbes - 1)
                    self.expectationProbeCapLock.unlock()
                }
                if box.isCancelled || uptimeFn() >= reservedDeadline {
                    box.fulfill(.captureTimedOut, enforceDeadline: false)
                    return
                }
                let rawCaptured = provider(destinationURL)
                let captured: DestinationExpectation
                switch rawCaptured {
                case .replaceExisting(let observed):
                    if let confirmedExistingRevision, confirmedExistingRevision == observed {
                        captured = .replaceExisting(observed)
                    } else {
                        captured = .unconfirmedExisting(observed)
                    }
                default:
                    captured = rawCaptured
                }
                box.fulfill(captured, enforceDeadline: true)
            }
        }
        return Ticket(
            sequence: seq,
            expectationBox: box,
            captureTimeout: timeout,
            reservedDeadlineUptime: reservedDeadline
        )
    }

    /// Test hook for deterministic revision-bound replacement confirmation without modal UI (Q28-02, H28-04).
    /// Returning `true` approves replacing that exact observed revision; `false` cancels or declines.
    var replaceExistingConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    /// Asynchronous cancellable confirmation hook for testing open sheets across export watchdogs (F-03).
    /// Receives `(url, observedRevision, reply)` and returns an optional cancellation/dismissal closure.
    var replaceExistingConfirmationAsyncProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot, @escaping (Bool) -> Void) -> (() -> Void)?)?

    /// Test seam exercising the exact production app-modal prompt cancellation lifecycle without
    /// presenting a visible `NSAlert` under XCTest (R46 F-10).
    var runModalAlertForTesting: ((_ alertWindow: NSWindow, _ isPromptActive: @escaping () -> Bool, _ abortModal: @escaping () -> Void) -> NSApplication.ModalResponse)?

    /// Resolves an `.unconfirmedExisting(observed)` ticket expectation using shared revision-bound
    /// confirmation before publication (Q27-01, Q28-02, H28-04, F-03):
    /// - Non-`.unconfirmedExisting` expectations pass through untouched.
    /// - A file matching `selfPublishedRevision` upgrades cleanly to `.replaceExisting(observed)`.
    /// - Otherwise, obtains revision-bound consent via `confirmationProvider` (or the queue test seams,
    ///   or a GUI `NSAlert` sheet outside XCTest) with cancellable, exactly-once completion so a
    ///   watchdog timeout dismisses the sheet and releases the destination queue immediately.
    func resolveEffectiveExpectationAsync(
        targetURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        hostWindow: NSWindow? = nil,
        confirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
        rejectAsDestinationChangedOnDecline: Bool = false,
        cancellationToken: ConfirmationCancellationToken? = nil,
        completion: @escaping (Result<DestinationExpectation, Error>) -> Void
    ) {
        let finishLock = NSLock()
        var settled = false
        let finishOnce: (Result<DestinationExpectation, Error>) -> Void = { outcome in
            finishLock.lock()
            guard !settled else { finishLock.unlock(); return }
            settled = true
            finishLock.unlock()
            completion(outcome)
        }
        if cancellationToken?.isCancelled == true {
            finishOnce(.failure(CocoaError(.userCancelled)))
            return
        }
        guard case .unconfirmedExisting(let observed) = expectation else {
            finishOnce(.success(expectation))
            return
        }
        if let selfPublishedRevision, selfPublishedRevision == observed {
            finishOnce(.success(.replaceExisting(observed)))
            return
        }
        replaceConfirmationHostWindowObserverForTesting?(hostWindow)
        if confirmationProvider == nil, let asyncProvider = replaceExistingConfirmationAsyncProviderForTesting {
            let cancelIDLock = NSLock()
            var asyncCancelID: UUID?
            let cancelDismiss = asyncProvider(targetURL, observed) { approved in
                cancelIDLock.lock()
                let idToRemove = asyncCancelID
                asyncCancelID = nil
                cancelIDLock.unlock()
                if let idToRemove {
                    cancellationToken?.removeCancelHandler(idToRemove)
                }
                if approved {
                    finishOnce(.success(.replaceExisting(observed)))
                } else {
                    let err: Error = rejectAsDestinationChangedOnDecline
                        ? DestinationPublicationError.destinationChanged
                        : CocoaError(.userCancelled)
                    finishOnce(.failure(err))
                }
            }
            let registeredID = cancellationToken?.onCancel {
                cancelDismiss?()
                finishOnce(.failure(CocoaError(.userCancelled)))
            }
            cancelIDLock.lock()
            asyncCancelID = registeredID
            cancelIDLock.unlock()
            return
        }
        if confirmationProvider == nil, let testModalRunner = runModalAlertForTesting {
            DispatchQueue.main.async {
                if cancellationToken?.isCancelled == true {
                    finishOnce(.failure(CocoaError(.userCancelled)))
                    return
                }
                let syntheticWindow = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 100, height: 60),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: true
                )
                syntheticWindow.isReleasedWhenClosed = false
                var promptActive = true
                var abortedCount = 0
                let abortAction: () -> Void = {
                    guard promptActive else { return }
                    abortedCount += 1
                }
                let promptCancelID = cancellationToken?.onCancel { [weak syntheticWindow] in
                    DispatchQueue.main.async {
                        guard promptActive, syntheticWindow != nil else { return }
                        abortAction()
                        finishOnce(.failure(CocoaError(.userCancelled)))
                    }
                }
                let response = testModalRunner(syntheticWindow, { promptActive }, abortAction)
                promptActive = false
                if let promptCancelID {
                    cancellationToken?.removeCancelHandler(promptCancelID)
                }
                _ = abortedCount
                let outcome: Result<DestinationExpectation, Error> = (response == .alertFirstButtonReturn)
                    ? .success(.replaceExisting(observed))
                    : .failure(CocoaError(.userCancelled))
                DispatchQueue.global(qos: .userInitiated).async {
                    finishOnce(outcome)
                }
            }
            return
        }
        let provider = confirmationProvider ?? replaceExistingConfirmationProviderForTesting
        if let provider {
            if provider(targetURL, observed) {
                finishOnce(.success(.replaceExisting(observed)))
            } else {
                let err: Error = rejectAsDestinationChangedOnDecline
                    ? DestinationPublicationError.destinationChanged
                    : CocoaError(.userCancelled)
                finishOnce(.failure(err))
            }
            return
        }
        // Never present modal UI under XCTest; refuse unconfirmed overwrite safely (Q27-01).
        if NSClassFromString("XCTestCase") != nil {
            finishOnce(.failure(DestinationPublicationError.destinationChanged))
            return
        }
        let prePresentCancelID = cancellationToken?.onCancel {
            finishOnce(.failure(CocoaError(.userCancelled)))
        }
        DispatchQueue.main.async {
            if let prePresentCancelID {
                cancellationToken?.removeCancelHandler(prePresentCancelID)
            }
            if cancellationToken?.isCancelled == true {
                finishOnce(.failure(CocoaError(.userCancelled)))
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Replace existing file?")
            alert.informativeText = String(
                format: ErrorFeedback.text("“%@” already exists at this location. Replace it with this export?"),
                targetURL.lastPathComponent
            )
            alert.addButton(withTitle: ErrorFeedback.text("Replace"))
            alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
            var promptActive = true
            var promptCancelID: UUID?
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                promptActive = false
                if let promptCancelID {
                    cancellationToken?.removeCancelHandler(promptCancelID)
                }
                let outcome: Result<DestinationExpectation, Error> = (response == .alertFirstButtonReturn)
                    ? .success(.replaceExisting(observed))
                    : .failure(CocoaError(.userCancelled))
                DispatchQueue.global(qos: .userInitiated).async {
                    finishOnce(outcome)
                }
            }
            if let hostWindow, hostWindow.isVisible {
                promptCancelID = cancellationToken?.onCancel { [weak hostWindow, weak alertWindow = alert.window] in
                    DispatchQueue.main.async {
                        guard promptActive else { return }
                        if let hostWindow, let alertWindow {
                            hostWindow.endSheet(alertWindow, returnCode: .cancel)
                        }
                        finishOnce(.failure(CocoaError(.userCancelled)))
                    }
                }
                alert.beginSheetModal(for: hostWindow, completionHandler: finish)
            } else {
                // R46 F-10: Scope modal abort strictly to THIS alert window while THIS prompt is
                // active and retire the registration immediately when `runModal()` returns.
                let alertWindow = alert.window
                promptCancelID = cancellationToken?.onCancel { [weak alertWindow] in
                    DispatchQueue.main.async {
                        guard promptActive,
                              let alertWindow,
                              NSApp.modalWindow === alertWindow else { return }
                        NSApp.abortModal()
                        finishOnce(.failure(CocoaError(.userCancelled)))
                    }
                }
                let response = alert.runModal()
                promptActive = false
                if let promptCancelID {
                    cancellationToken?.removeCancelHandler(promptCancelID)
                }
                finish(response)
            }
        }
    }

    /// Synchronous off-main wrapper around `resolveEffectiveExpectationAsync` for background
    /// destination publication workers already serialized off the main thread (Q28-02, H28-04, F-03).
    func resolveEffectiveExpectationOffMain(
        targetURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        hostWindow: NSWindow? = nil,
        confirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
        rejectAsDestinationChangedOnDecline: Bool = false,
        cancellationToken: ConfirmationCancellationToken? = nil
    ) -> Result<DestinationExpectation, Error> {
        let sem = DispatchSemaphore(value: 0)
        let boxLock = NSLock()
        var resolved: Result<DestinationExpectation, Error> = .failure(DestinationPublicationError.destinationChanged)
        var signalled = false
        resolveEffectiveExpectationAsync(
            targetURL: targetURL,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            hostWindow: hostWindow,
            confirmationProvider: confirmationProvider,
            rejectAsDestinationChangedOnDecline: rejectAsDestinationChangedOnDecline,
            cancellationToken: cancellationToken
        ) { outcome in
            boxLock.lock()
            guard !signalled else { boxLock.unlock(); return }
            signalled = true
            resolved = outcome
            boxLock.unlock()
            sem.signal()
        }
        sem.wait()
        boxLock.lock()
        defer { boxLock.unlock() }
        return resolved
    }

    /// Retires an unused ticket that aborted before reaching destination publication.
    func cancelTicket(_ ticket: Ticket, outcome: PublicationOutcome = .cancelled) {
        ticket.expectationBox.cancel()
        lock.lock()
        let activeKeyBox = activeKeyBoxByTicket.removeValue(forKey: ticket.sequence)
        if inFlightTickets.remove(ticket.sequence) != nil {
            recordOutcomeLocked(outcome)
        }
        pruneHighWaterLocked()
        let waiters = takeDrainWaitersIfIdleLocked()
        lock.unlock()
        activeKeyBox?.cancel()
        notifyDrainedWaiters(waiters)
    }

    /// Registers an already-confirmed standalone destination write (such as `Save Preserved Copy…`)
    /// with the quit-time flush gate before dispatching async I/O so quitting waits for completion
    /// (R45 Host F-08).
    func beginExternalConfirmedWrite() -> Ticket {
        reserveTicket(expectation: .mustNotExist)
    }

    /// Settles a standalone confirmed write registered via `beginExternalConfirmedWrite()`, recording
    /// `.succeeded` or `.failed` for quit-time flush summaries and waking drain waiters once idle.
    func finishExternalConfirmedWrite(_ ticket: Ticket, succeeded: Bool) {
        cancelTicket(ticket, outcome: succeeded ? .succeeded : .failed)
    }

    /// Enqueues a confirmed destination write ordered by `ticket`, providing the captured
    /// `DestinationExpectation` and any self-published revision from an earlier ticket on the
    /// same destination key so external sentinel files are never silently overwritten (Q22-01, Q22-02).
    @discardableResult
    func enqueueConfirmedWriteWithExpectation(
        ticket existingTicket: Ticket? = nil,
        to url: URL,
        execute: @escaping (
            _ isSuperseded: @escaping () -> Bool,
            _ expectation: DestinationExpectation,
            _ selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
            _ done: @escaping (PublicationOutcome, BoundedFileReader.FileRevisionSnapshot?) -> Void
        ) -> Void
    ) -> Ticket {
        let ticket = existingTicket ?? reserveTicket()
        let mySeq = ticket.sequence
        let rawPathKey = url.standardizedFileURL.path
        lock.lock()
        if ticket.expectationBox.isCancelled || !inFlightTickets.contains(mySeq) {
            lock.unlock()
            return ticket
        }
        let alreadySupersededAtEnqueue = mySeq < (enqueuedHighWaterByRawPath[rawPathKey] ?? 0)
        if mySeq > (enqueuedHighWaterByRawPath[rawPathKey] ?? 0) {
            enqueuedHighWaterByRawPath[rawPathKey] = mySeq
        }
        lock.unlock()
        let expectationBox = ticket.expectationBox
        let effectiveBudget = max(0.05, ticket.captureTimeout > 0 ? ticket.captureTimeout : (expectationCaptureTimeoutForTesting ?? defaultExpectationCaptureTimeout))
        let enqueueNow = ProcessInfo.processInfo.systemUptime
        // F-04 & R40 F-09: Carry the absolute deadline started at `reserveTicket(for:)` across any
        // in-flight expectation wait AND key lookup, giving a fresh bounded key-lookup window ONLY
        // when the probe completed timely (not `.captureTimedOut`) before enqueue.
        let expectationDeadlineUptime = ticket.reservedDeadlineUptime > 0
            ? ticket.reservedDeadlineUptime
            : (enqueueNow + effectiveBudget)
        let preResolvedAtEnqueue = expectationBox.immediateValue
        let hasTimelyPreResolvedCapture = (preResolvedAtEnqueue != nil && preResolvedAtEnqueue != .captureTimedOut)
        let deadlineUptime = hasTimelyPreResolvedCapture
            ? (enqueueNow + effectiveBudget)
            : expectationDeadlineUptime
        let resolver = canonicalPathResolverForTesting
        let caseOverride = volumeCaseSensitiveOverrideForTesting

        resolveQueue.async { [weak self] in
            guard let self else {
                if !expectationBox.isCancelled {
                    execute({ true }, expectationBox.immediateValue ?? .captureTimedOut, nil, { _, _ in })
                }
                return
            }
            let isTicketCancelled: () -> Bool = {
                self.lock.lock()
                let cancelled = expectationBox.isCancelled || !self.inFlightTickets.contains(mySeq)
                self.lock.unlock()
                return cancelled
            }
            let settleTimedOutTicket: () -> Void = {
                // R48 F-01: Never invoke `execute` or record a timeout failure for a ticket that
                // was already retired via `cancelTicket(_:)`.
                if isTicketCancelled() {
                    return
                }
                // H26-01, Q29-24 & QS-03: Wait for the caller's once-only `done` cleanup completion
                // (even when `execute` dispatches asynchronously onto `ioQueue`) BEFORE retiring
                // the ticket and waking drain waiters so flush never reports drained while a
                // timed-out runner or its staging file is still active.
                let finishLock = NSLock()
                var finished = false
                let finishOnce: (PublicationOutcome, BoundedFileReader.FileRevisionSnapshot?) -> Void = { [weak self] _, _ in
                    finishLock.lock()
                    guard !finished else { finishLock.unlock(); return }
                    finished = true
                    finishLock.unlock()
                    guard let self else { return }
                    self.lock.lock()
                    if self.inFlightTickets.remove(mySeq) != nil {
                        self.recordOutcomeLocked(.failed)
                    }
                    self.pruneHighWaterLocked()
                    let waiters = self.takeDrainWaitersIfIdleLocked()
                    self.lock.unlock()
                    self.notifyDrainedWaiters(waiters)
                }
                execute({ false }, .captureTimedOut, nil, finishOnce)
            }

            if isTicketCancelled() {
                return
            }

            let expRemaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
            let ticketExpectation: DestinationExpectation
            if let immediate = expectationBox.immediateValue {
                ticketExpectation = immediate
            } else if expRemaining <= 0 {
                ticketExpectation = .captureTimedOut
            } else {
                ticketExpectation = expectationBox.awaitResult(timeout: expRemaining)
            }
            if isTicketCancelled() {
                return
            }
            if ticketExpectation == .captureTimedOut {
                settleTimedOutTicket()
                return
            }

            // QS-03: Bound physical destination-key lookups under the SAME monotonic deadline as
            // expectation capture so a stalled parent/volume query settles cleanly via `.captureTimedOut`.
            let keyRemaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
            guard keyRemaining > 0 else {
                settleTimedOutTicket()
                return
            }
            let maxLookups = max(1, self.maxPhysicalKeyLookupsForTesting ?? self.defaultMaxPhysicalKeyLookups)
            self.keyLookupCapLock.lock()
            let acquiredSlot: Bool
            if self.activePhysicalKeyLookups < maxLookups {
                self.activePhysicalKeyLookups += 1
                acquiredSlot = true
            } else {
                acquiredSlot = false
            }
            self.keyLookupCapLock.unlock()
            guard acquiredSlot else {
                settleTimedOutTicket()
                return
            }
            let keyBox = KeyBox(deadlineUptime: deadlineUptime)
            self.lock.lock()
            if expectationBox.isCancelled || !self.inFlightTickets.contains(mySeq) {
                self.lock.unlock()
                self.keyLookupCapLock.lock()
                self.activePhysicalKeyLookups = max(0, self.activePhysicalKeyLookups - 1)
                self.keyLookupCapLock.unlock()
                return
            }
            self.activeKeyBoxByTicket[mySeq] = keyBox
            self.lock.unlock()

            self.keyResolveQueue.async { [weak self] in
                let computed = resolver?(url) ?? Self.canonicalDestinationKey(for: url, volumeCaseSensitiveOverride: caseOverride)
                if let self {
                    self.keyLookupCapLock.lock()
                    self.activePhysicalKeyLookups = max(0, self.activePhysicalKeyLookups - 1)
                    self.keyLookupCapLock.unlock()
                }
                keyBox.fulfill(computed, enforceDeadline: true)
            }
            let resolvedDestKey = keyBox.awaitResult(timeout: keyRemaining)

            self.lock.lock()
            self.activeKeyBoxByTicket.removeValue(forKey: mySeq)
            // R48 F-01: Recheck BOTH `expectationBox.isCancelled` and `inFlightTickets` membership
            // under `self.lock` AFTER key resolution returns so a ticket cancelled during a slow
            // canonical lookup can never update high-water/pending counts or execute a late write.
            if expectationBox.isCancelled || !self.inFlightTickets.contains(mySeq) {
                self.lock.unlock()
                return
            }
            guard let destKey = resolvedDestKey else {
                self.lock.unlock()
                settleTimedOutTicket()
                return
            }
            let existingHigh = self.highWaterByKey[destKey] ?? 0
            if alreadySupersededAtEnqueue || mySeq < existingHigh {
                self.lock.unlock()
                // Q30-13: Keep superseded ticket registered in `inFlightTickets` until its caller
                // settles cleanup and signals completion so `waitUntilDrained` never reports idle
                // while staging cleanup or replacement handlers are still running!
                let finishLock = NSLock()
                var finished = false
                let finishSupersededOnce: (PublicationOutcome, BoundedFileReader.FileRevisionSnapshot?) -> Void = { _, _ in
                    finishLock.lock()
                    guard !finished else { finishLock.unlock(); return }
                    finished = true
                    finishLock.unlock()
                    self.lock.lock()
                    if self.inFlightTickets.remove(mySeq) != nil {
                        self.recordOutcomeLocked(.superseded)
                    }
                    self.pruneHighWaterLocked()
                    let waiters = self.takeDrainWaitersIfIdleLocked()
                    self.lock.unlock()
                    self.notifyDrainedWaiters(waiters)
                }
                execute({ true }, ticketExpectation, nil, finishSupersededOnce)
                return
            }
            self.highWaterByKey[destKey] = mySeq
            self.pendingCountByKey[destKey, default: 0] += 1
            let destQueue: DispatchQueue
            if let existing = self.queuesByKey[destKey] {
                destQueue = existing
            } else {
                let created = DispatchQueue(label: "com.xykong.Markdown.DestinationPub.\(mySeq)", qos: .userInitiated)
                self.queuesByKey[destKey] = created
                destQueue = created
            }
            self.lock.unlock()

            let isSuperseded: () -> Bool = { [weak self] in
                guard let self else { return true }
                self.lock.lock()
                let latest = self.highWaterByKey[destKey] ?? mySeq
                self.lock.unlock()
                return mySeq < latest
            }

            destQueue.async { [weak self] in
                guard let self else {
                    if !expectationBox.isCancelled {
                        execute({ true }, ticketExpectation, nil, { _, _ in })
                    }
                    return
                }
                self.lock.lock()
                if expectationBox.isCancelled || !self.inFlightTickets.contains(mySeq) {
                    let remaining = (self.pendingCountByKey[destKey] ?? 1) - 1
                    if remaining <= 0 {
                        self.pendingCountByKey.removeValue(forKey: destKey)
                        self.queuesByKey.removeValue(forKey: destKey)
                    } else {
                        self.pendingCountByKey[destKey] = remaining
                    }
                    self.pruneHighWaterLocked()
                    let waiters = self.takeDrainWaitersIfIdleLocked()
                    self.lock.unlock()
                    self.notifyDrainedWaiters(waiters)
                    return
                }
                let priorSelfPublished = self.lastPublishedRevisionByKey[destKey].flatMap { entry in
                    mySeq <= entry.validThroughSequence ? entry.revision : nil
                }
                self.lock.unlock()

                let sem = DispatchSemaphore(value: 0)
                let releaseLock = NSLock()
                var released = false
                var reportedOutcome: PublicationOutcome = .succeeded
                var newlyPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil
                let finish: (PublicationOutcome, BoundedFileReader.FileRevisionSnapshot?) -> Void = { outcome, publishedRev in
                    releaseLock.lock()
                    guard !released else { releaseLock.unlock(); return }
                    released = true
                    reportedOutcome = outcome
                    newlyPublishedRevision = publishedRev
                    releaseLock.unlock()
                    sem.signal()
                }
                execute(isSuperseded, ticketExpectation, priorSelfPublished, finish)
                sem.wait()

                self.lock.lock()
                if reportedOutcome == .succeeded, let rev = newlyPublishedRevision {
                    // Retain this self-published revision for every ticket already reserved at or
                    // before this write completed so overlapping reservations still recognize it
                    // even after highWaterByKey ages out (Q23-03).
                    let validThrough = max(
                        self.nextSequence,
                        self.lastPublishedRevisionByKey[destKey]?.validThroughSequence ?? 0
                    )
                    self.lastPublishedRevisionByKey[destKey] = PublishedRevisionEntry(
                        revision: rev,
                        validThroughSequence: validThrough
                    )
                }
                let remaining = (self.pendingCountByKey[destKey] ?? 1) - 1
                if remaining <= 0 {
                    self.pendingCountByKey.removeValue(forKey: destKey)
                    self.queuesByKey.removeValue(forKey: destKey)
                } else {
                    self.pendingCountByKey[destKey] = remaining
                }
                if self.inFlightTickets.remove(mySeq) != nil {
                    self.recordOutcomeLocked(reportedOutcome)
                }
                self.pruneHighWaterLocked()
                let waiters = self.takeDrainWaitersIfIdleLocked()
                self.lock.unlock()
                self.notifyDrainedWaiters(waiters)
            }
        }
        return ticket
    }

    /// Enqueues a confirmed destination write ordered by `ticket`, capturing the explicit
    /// `PublicationOutcome` so drain waiters distinguish succeeded, failed, cancelled, and
    /// superseded writes (Q14-11, H14-05).
    @discardableResult
    func enqueueConfirmedWriteWithOutcome(
        ticket existingTicket: Ticket? = nil,
        to url: URL,
        execute: @escaping (_ isSuperseded: @escaping () -> Bool, _ done: @escaping (PublicationOutcome) -> Void) -> Void
    ) -> Ticket {
        enqueueConfirmedWriteWithExpectation(ticket: existingTicket, to: url) { isSuperseded, _, _, done in
            execute(isSuperseded) { outcome in
                let rev = (outcome == .succeeded) ? PrivateFileWriter.lstatRevision(at: url) : nil
                done(outcome, rev)
            }
        }
    }

    /// Backwards-compatible wrapper for callers that settle without an explicit outcome.
    @discardableResult
    func enqueueConfirmedWrite(
        ticket existingTicket: Ticket? = nil,
        to url: URL,
        execute: @escaping (_ isSuperseded: @escaping () -> Bool, _ done: @escaping () -> Void) -> Void
    ) -> Ticket {
        enqueueConfirmedWriteWithOutcome(ticket: existingTicket, to: url) { isSuperseded, done in
            execute(isSuperseded) { done(.succeeded) }
        }
    }

    private func pruneHighWaterLocked() {
        if inFlightTickets.isEmpty {
            highWaterByKey.removeAll()
            enqueuedHighWaterByRawPath.removeAll()
            lastPublishedRevisionByKey.removeAll()
            return
        }
        guard let oldestInFlight = inFlightTickets.min() else { return }
        // Only retain high-water marks that could still supersede an older in-flight ticket
        // AND keep any key with currently pending writes.
        highWaterByKey = highWaterByKey.filter { key, highSeq in
            pendingCountByKey[key] != nil || highSeq >= oldestInFlight
        }
        enqueuedHighWaterByRawPath = enqueuedHighWaterByRawPath.filter { _, highSeq in
            highSeq >= oldestInFlight
        }
        // Retain self-published revisions independently of highWaterByKey until every overlapping
        // reservation that was allocated before the write completed has resolved (Q23-03).
        lastPublishedRevisionByKey = lastPublishedRevisionByKey.filter { key, entry in
            pendingCountByKey[key] != nil || oldestInFlight <= entry.validThroughSequence
        }
    }

    /// Testing inspection hooks verifying zero retained destination state after drain (H11-14).
    var activeDestinationQueueCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return queuesByKey.count
    }

    var activeHighWaterCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return highWaterByKey.count
    }

    var inFlightTicketCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlightTickets.count
    }

    internal func isTicketSupersededForTesting(_ ticket: Ticket, for url: URL) -> Bool {
        let key = Self.canonicalDestinationKey(for: url, volumeCaseSensitiveOverride: volumeCaseSensitiveOverrideForTesting)
        lock.lock(); defer { lock.unlock() }
        return ticket.sequence < (highWaterByKey[key] ?? 0)
    }
}
