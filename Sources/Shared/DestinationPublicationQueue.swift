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

    fileprivate final class ExpectationBox: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var resolved: DestinationExpectation?
        private var waiters: Int = 0

        init(immediate: DestinationExpectation) {
            self.resolved = immediate
        }

        init() {
            self.resolved = nil
        }

        func fulfill(_ value: DestinationExpectation) {
            lock.lock()
            guard resolved == nil else {
                lock.unlock()
                return
            }
            resolved = value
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
            return resolved
        }

        func awaitResult(timeout: TimeInterval) -> DestinationExpectation {
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            waiters += 1
            lock.unlock()
            let waitResult = semaphore.wait(timeout: .now() + max(0.01, timeout))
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

    fileprivate final class KeyBox: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var resolved: String??
        private var waiters: Int = 0

        func fulfill(_ value: String?) {
            lock.lock()
            guard resolved == nil else {
                lock.unlock()
                return
            }
            resolved = .some(value)
            let toSignal = waiters
            waiters = 0
            lock.unlock()
            for _ in 0..<toSignal {
                semaphore.signal()
            }
        }

        func awaitResult(timeout: TimeInterval) -> String? {
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if timeout <= 0 {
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
            let waitResult = semaphore.wait(timeout: .now() + timeout)
            lock.lock()
            if let value = resolved {
                lock.unlock()
                return value
            }
            if waitResult == .timedOut {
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

    struct Ticket: Hashable {
        fileprivate let sequence: UInt64
        fileprivate let expectationBox: ExpectationBox
        fileprivate let captureTimeout: TimeInterval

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
        }

        fileprivate init(
            sequence: UInt64,
            expectationBox: ExpectationBox,
            captureTimeout: TimeInterval
        ) {
            self.sequence = sequence
            self.expectationBox = expectationBox
            self.captureTimeout = captureTimeout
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

        let box = ExpectationBox()
        let timeout = max(0.05, expectationCaptureTimeoutForTesting ?? defaultExpectationCaptureTimeout)
        let provider = destinationExpectationProviderForTesting ?? { DestinationExpectation.capture(at: $0) }
        expectationCaptureQueue.async {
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
            box.fulfill(captured)
        }
        return Ticket(sequence: seq, expectationBox: box, captureTimeout: timeout)
    }

    /// Test hook for deterministic revision-bound replacement confirmation without modal UI (Q28-02, H28-04).
    /// Returning `true` approves replacing that exact observed revision; `false` cancels or declines.
    var replaceExistingConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?

    /// Resolves an `.unconfirmedExisting(observed)` ticket expectation using shared revision-bound
    /// confirmation before publication (Q27-01, Q28-02, H28-04):
    /// - Non-`.unconfirmedExisting` expectations pass through untouched.
    /// - A file matching `selfPublishedRevision` upgrades cleanly to `.replaceExisting(observed)`.
    /// - Otherwise, obtains revision-bound consent via `confirmationProvider` (or the queue test seam,
    ///   or a GUI `NSAlert` sheet outside XCTest). Approval yields `.replaceExisting(observed)` so
    ///   atomic publication still verifies the destination did not change after consent; cancellation
    ///   yields `CocoaError(.userCancelled)` (distinct from failure) unless `rejectAsDestinationChangedOnDecline`
    ///   is requested for callers that map declined test seams to conflict errors.
    func resolveEffectiveExpectationAsync(
        targetURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        hostWindow: NSWindow? = nil,
        confirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
        rejectAsDestinationChangedOnDecline: Bool = false,
        completion: @escaping (Result<DestinationExpectation, Error>) -> Void
    ) {
        guard case .unconfirmedExisting(let observed) = expectation else {
            completion(.success(expectation))
            return
        }
        if let selfPublishedRevision, selfPublishedRevision == observed {
            completion(.success(.replaceExisting(observed)))
            return
        }
        let provider = confirmationProvider ?? replaceExistingConfirmationProviderForTesting
        if let provider {
            if provider(targetURL, observed) {
                completion(.success(.replaceExisting(observed)))
            } else {
                let err: Error = rejectAsDestinationChangedOnDecline
                    ? DestinationPublicationError.destinationChanged
                    : CocoaError(.userCancelled)
                completion(.failure(err))
            }
            return
        }
        // Never present modal UI under XCTest; refuse unconfirmed overwrite safely (Q27-01).
        if NSClassFromString("XCTestCase") != nil {
            completion(.failure(DestinationPublicationError.destinationChanged))
            return
        }
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Replace existing file?")
            alert.informativeText = String(
                format: ErrorFeedback.text("“%@” already exists at this location. Replace it with this export?"),
                targetURL.lastPathComponent
            )
            alert.addButton(withTitle: ErrorFeedback.text("Replace"))
            alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                let outcome: Result<DestinationExpectation, Error> = (response == .alertFirstButtonReturn)
                    ? .success(.replaceExisting(observed))
                    : .failure(CocoaError(.userCancelled))
                DispatchQueue.global(qos: .userInitiated).async {
                    completion(outcome)
                }
            }
            if let hostWindow, hostWindow.isVisible {
                alert.beginSheetModal(for: hostWindow, completionHandler: finish)
            } else {
                finish(alert.runModal())
            }
        }
    }

    /// Synchronous off-main wrapper around `resolveEffectiveExpectationAsync` for background
    /// destination publication workers already serialized off the main thread (Q28-02, H28-04).
    func resolveEffectiveExpectationOffMain(
        targetURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        hostWindow: NSWindow? = nil,
        confirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
        rejectAsDestinationChangedOnDecline: Bool = false
    ) -> Result<DestinationExpectation, Error> {
        let sem = DispatchSemaphore(value: 0)
        var resolved: Result<DestinationExpectation, Error> = .failure(DestinationPublicationError.destinationChanged)
        resolveEffectiveExpectationAsync(
            targetURL: targetURL,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            hostWindow: hostWindow,
            confirmationProvider: confirmationProvider,
            rejectAsDestinationChangedOnDecline: rejectAsDestinationChangedOnDecline
        ) { outcome in
            resolved = outcome
            sem.signal()
        }
        sem.wait()
        return resolved
    }

    /// Retires an unused ticket that aborted before reaching destination publication.
    func cancelTicket(_ ticket: Ticket, outcome: PublicationOutcome = .cancelled) {
        lock.lock()
        if inFlightTickets.remove(ticket.sequence) != nil {
            recordOutcomeLocked(outcome)
        }
        pruneHighWaterLocked()
        let waiters = takeDrainWaitersIfIdleLocked()
        lock.unlock()
        notifyDrainedWaiters(waiters)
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
        if mySeq > (enqueuedHighWaterByRawPath[rawPathKey] ?? 0) {
            enqueuedHighWaterByRawPath[rawPathKey] = mySeq
        }
        lock.unlock()
        let expectationBox = ticket.expectationBox
        let effectiveBudget = max(0.05, ticket.captureTimeout > 0 ? ticket.captureTimeout : (expectationCaptureTimeoutForTesting ?? defaultExpectationCaptureTimeout))
        let deadlineUptime = ProcessInfo.processInfo.systemUptime + effectiveBudget
        let resolver = canonicalPathResolverForTesting
        let caseOverride = volumeCaseSensitiveOverrideForTesting

        resolveQueue.async { [weak self] in
            guard let self else {
                execute({ true }, expectationBox.immediateValue ?? .captureTimedOut, nil, { _, _ in })
                return
            }
            let settleTimedOutTicket: () -> Void = {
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
                    self.inFlightTickets.remove(mySeq)
                    self.recordOutcomeLocked(.failed)
                    self.pruneHighWaterLocked()
                    let waiters = self.takeDrainWaitersIfIdleLocked()
                    self.lock.unlock()
                    self.notifyDrainedWaiters(waiters)
                }
                execute({ false }, .captureTimedOut, nil, finishOnce)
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
            let keyBox = KeyBox()
            self.keyResolveQueue.async { [weak self] in
                let computed = resolver?(url) ?? Self.canonicalDestinationKey(for: url, volumeCaseSensitiveOverride: caseOverride)
                if let self {
                    self.keyLookupCapLock.lock()
                    self.activePhysicalKeyLookups = max(0, self.activePhysicalKeyLookups - 1)
                    self.keyLookupCapLock.unlock()
                }
                keyBox.fulfill(computed)
            }
            guard let destKey = keyBox.awaitResult(timeout: keyRemaining) else {
                settleTimedOutTicket()
                return
            }

            self.lock.lock()
            let existingHigh = max(
                self.highWaterByKey[destKey] ?? 0,
                self.enqueuedHighWaterByRawPath[rawPathKey] ?? 0
            )
            if mySeq < existingHigh {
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
                    self.inFlightTickets.remove(mySeq)
                    self.recordOutcomeLocked(.superseded)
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
                let latest = max(
                    self.highWaterByKey[destKey] ?? mySeq,
                    self.enqueuedHighWaterByRawPath[rawPathKey] ?? mySeq
                )
                self.lock.unlock()
                return mySeq < latest
            }

            destQueue.async { [weak self] in
                guard let self else {
                    execute({ true }, ticketExpectation, nil, { _, _ in })
                    return
                }
                self.lock.lock()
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
                self.inFlightTickets.remove(mySeq)
                self.recordOutcomeLocked(reportedOutcome)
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
}
