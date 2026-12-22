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

    struct Ticket: Hashable {
        fileprivate let sequence: UInt64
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

    /// Allocates a confirmation-order ticket synchronously with ZERO filesystem I/O.
    /// Every reserved ticket MUST either be passed to `enqueueConfirmedWrite(ticket:to:execute:)`
    /// or retired via `cancelTicket(_:)` if aborted before enqueue.
    func reserveTicket() -> Ticket {
        lock.lock()
        nextSequence &+= 1
        let seq = nextSequence
        inFlightTickets.insert(seq)
        lock.unlock()
        return Ticket(sequence: seq)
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

    /// Enqueues a confirmed destination write ordered by `ticket`, capturing the explicit
    /// `PublicationOutcome` so drain waiters distinguish succeeded, failed, cancelled, and
    /// superseded writes (Q14-11, H14-05).
    @discardableResult
    func enqueueConfirmedWriteWithOutcome(
        ticket existingTicket: Ticket? = nil,
        to url: URL,
        execute: @escaping (_ isSuperseded: @escaping () -> Bool, _ done: @escaping (PublicationOutcome) -> Void) -> Void
    ) -> Ticket {
        let ticket = existingTicket ?? reserveTicket()
        let mySeq = ticket.sequence
        let resolver = canonicalPathResolverForTesting

        resolveQueue.async { [weak self] in
            guard let self else {
                execute({ true }, { _ in })
                return
            }
            let destKey = resolver?(url) ?? url.standardizedFileURL.resolvingSymlinksInPath().path

            self.lock.lock()
            let existingHigh = self.highWaterByKey[destKey] ?? 0
            if mySeq < existingHigh {
                self.inFlightTickets.remove(mySeq)
                self.recordOutcomeLocked(.superseded)
                self.pruneHighWaterLocked()
                let waiters = self.takeDrainWaitersIfIdleLocked()
                self.lock.unlock()
                self.notifyDrainedWaiters(waiters)
                execute({ true }, { _ in })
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
                let sem = DispatchSemaphore(value: 0)
                let releaseLock = NSLock()
                var released = false
                var reportedOutcome: PublicationOutcome = .succeeded
                let finish: (PublicationOutcome) -> Void = { outcome in
                    releaseLock.lock()
                    guard !released else { releaseLock.unlock(); return }
                    released = true
                    reportedOutcome = outcome
                    releaseLock.unlock()
                    sem.signal()
                }
                execute(isSuperseded, finish)
                sem.wait()

                guard let self else { return }
                self.lock.lock()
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
            return
        }
        guard let oldestInFlight = inFlightTickets.min() else { return }
        // Only retain high-water marks that could still supersede an older in-flight ticket
        // AND keep any key with currently pending writes.
        highWaterByKey = highWaterByKey.filter { key, highSeq in
            pendingCountByKey[key] != nil || highSeq >= oldestInFlight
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
