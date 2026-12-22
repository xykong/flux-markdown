import Foundation

/// Serializes confirmed file publications (HTML exports, PDF exports, reproduction ZIPs,
/// text reports) per physical destination in confirmation order without performing any
/// filesystem symlink resolution on the main thread and without retaining per-destination
/// entries after in-flight writes drain (H11-02, H11-03, H11-14, H11-16).
final class DestinationPublicationQueue {
    static let shared = DestinationPublicationQueue()

    struct Ticket: Hashable {
        fileprivate let sequence: UInt64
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
    private var drainWaiters: [(id: UUID, timer: DispatchSourceTimer, completion: (Bool) -> Void)] = []

    /// True when one or more confirmed destination saves (reports, HTML/PDF exports, ZIPs, drafts)
    /// are still resolving or writing and must survive view closure/quit (H13-02).
    var hasPendingConfirmedWrites: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !inFlightTickets.isEmpty
    }

    /// Waits up to `timeout` seconds for all currently in-flight confirmed destination writes to
    /// finish before quitting, without blocking the caller thread (H13-02).
    func flushPendingWritesAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        lock.lock()
        if inFlightTickets.isEmpty {
            lock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let waiterID = UUID()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idx = self.drainWaiters.firstIndex { $0.id == waiterID }
            let removed = idx.map { self.drainWaiters.remove(at: $0) }
            self.lock.unlock()
            removed?.timer.cancel()
            if let cb = removed?.completion {
                DispatchQueue.main.async { cb(false) }
            }
        }
        drainWaiters.append((id: waiterID, timer: timer, completion: completion))
        lock.unlock()
        timer.resume()
    }

    private func takeDrainWaitersIfIdleLocked() -> [(id: UUID, timer: DispatchSourceTimer, completion: (Bool) -> Void)] {
        guard inFlightTickets.isEmpty, !drainWaiters.isEmpty else { return [] }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        return waiters
    }

    private func notifyDrainedWaiters(_ waiters: [(id: UUID, timer: DispatchSourceTimer, completion: (Bool) -> Void)]) {
        for waiter in waiters {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(true) }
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
    func cancelTicket(_ ticket: Ticket) {
        lock.lock()
        inFlightTickets.remove(ticket.sequence)
        pruneHighWaterLocked()
        let waiters = takeDrainWaitersIfIdleLocked()
        lock.unlock()
        notifyDrainedWaiters(waiters)
    }

    /// Enqueues a confirmed destination write ordered by `ticket` (allocating a fresh ticket when omitted).
    /// Resolves canonical destination path off the caller thread, rejects tickets superseded by a newer
    /// confirmed ticket for the same physical file, and evicts per-destination state once drained.
    @discardableResult
    func enqueueConfirmedWrite(
        ticket existingTicket: Ticket? = nil,
        to url: URL,
        execute: @escaping (_ isSuperseded: @escaping () -> Bool, _ done: @escaping () -> Void) -> Void
    ) -> Ticket {
        let ticket = existingTicket ?? reserveTicket()
        let mySeq = ticket.sequence
        let resolver = canonicalPathResolverForTesting

        resolveQueue.async { [weak self] in
            guard let self else {
                execute({ true }, {})
                return
            }
            let destKey = resolver?(url) ?? url.standardizedFileURL.resolvingSymlinksInPath().path

            self.lock.lock()
            let existingHigh = self.highWaterByKey[destKey] ?? 0
            if mySeq < existingHigh {
                self.inFlightTickets.remove(mySeq)
                self.pruneHighWaterLocked()
                let waiters = self.takeDrainWaitersIfIdleLocked()
                self.lock.unlock()
                self.notifyDrainedWaiters(waiters)
                execute({ true }, {})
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
                let finish: () -> Void = {
                    releaseLock.lock()
                    guard !released else { releaseLock.unlock(); return }
                    released = true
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
                self.pruneHighWaterLocked()
                let waiters = self.takeDrainWaitersIfIdleLocked()
                self.lock.unlock()
                self.notifyDrainedWaiters(waiters)
            }
        }
        return ticket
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
