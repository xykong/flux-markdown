import Darwin
import Foundation

enum ViewMode {
    case preview
    case source
}

/// The theme-only fast path is valid only when all parser/style inputs agree.
struct RenderFeatureConfiguration: Equatable {
    var fontSize: Double
    var mermaid: Bool
    var katex: Bool
    var emoji: Bool
    var typst: Bool
    var codeTheme: String
    var uiLanguage: String = "system"
}

/// Decides whether a preview render can safely take the theme-only fast path
/// (`window.updateTheme`) instead of performing a full render that rebuilds
/// local image allowlists, inline SVG data, and cache-busted resource URLs.
enum RenderExecutionPolicy {
    static func shouldUseThemeOnlyFastPath(
        forceFullRender: Bool,
        isPreviewMode: Bool,
        wasPreviewMode: Bool,
        renderingPositionContent: Bool,
        contentUnchanged: Bool,
        fileURLUnchanged: Bool,
        truncatedUnchanged: Bool,
        featuresUnchanged: Bool,
        presentationUnchanged: Bool
    ) -> Bool {
        !forceFullRender
            && truncatedUnchanged
            && !renderingPositionContent
            && featuresUnchanged
            && fileURLUnchanged
            && contentUnchanged
            && isPreviewMode
            && wasPreviewMode
            && presentationUnchanged
    }

    /// Production theme-only fast-path JS builder shared by host rendering and tests (P3-06).
    static func updateThemeJavaScript(for appearanceMode: AppearanceMode) -> String {
        let theme: String
        switch appearanceMode {
        case .dark:   theme = "dark"
        case .light:  theme = "light"
        case .system: theme = "system"
        }
        return "window.updateTheme('\(theme)');"
    }

    /// Disk reloads always bypass the theme-only fast path so updated or newly added local
    /// images are re-scanned and authorized even when the Markdown text did not change (P3-06).
    static let diskReloadForcesFullRender = true

    /// True ONLY when the latest requested native render AND theme target have cleanly committed
    /// and no render/scan/reload/deferred read is pending (H11, H9-09).
    static func canExportCommittedRender(
        isWebViewLoaded: Bool,
        renderingPositionContent: Bool,
        hasPendingRenderRequest: Bool,
        requestedNativeGeneration: Int,
        lastCommittedNativeGeneration: Int,
        isFileReadInFlight: Bool = false,
        hasPendingReloadWhileReading: Bool = false,
        hasDeferredRenderAfterPDFExport: Bool = false,
        hasPendingThemeUpdate: Bool = false
    ) -> Bool {
        isWebViewLoaded
            && !renderingPositionContent
            && !hasPendingRenderRequest
            && !isFileReadInFlight
            && !hasPendingReloadWhileReading
            && !hasDeferredRenderAfterPDFExport
            && !hasPendingThemeUpdate
            && requestedNativeGeneration > 0
            && lastCommittedNativeGeneration == requestedNativeGeneration
    }

    /// True ONLY when a navigation failure callback belongs to the currently active renderer load/retry,
    /// preventing a cancelled/superseded navigation A from cancelling retry B's timeout protection (H5-05).
    static func shouldHandleNavigationFailure(
        failingNavigationID: ObjectIdentifier?,
        activeNavigationID: ObjectIdentifier?,
        hasExplicitNavigationObject: Bool,
        error: Error
    ) -> Bool {
        if let failingNavigationID {
            if let activeNavigationID {
                return failingNavigationID == activeNavigationID
            }
            if hasExplicitNavigationObject {
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled && !hasExplicitNavigationObject {
            return false
        }
        return true
    }

    /// Notices retired upon a clean render commit. `.reload` notices are retired ONLY when the
    /// committed render came from a successful disk read whose read generation supersedes the latest read (H12).
    static func retiredNoticeKindsOnRenderCommit(
        isDiskReload: Bool,
        readGeneration: Int = 0,
        latestReadGeneration: Int = 0
    ) -> Set<FailureKind> {
        let supersedesLatestRead = isDiskReload && (readGeneration >= latestReadGeneration)
        return supersedesLatestRead
            ? [.renderer, .source, .reload, .images]
            : [.renderer, .source, .images]
    }
}

/// Tracks pre-fstat access failures (`open` failing before `fstat` captures a descriptor revision)
/// so 2-second polling does not repeatedly replace or re-show a dismissed notice for the same
/// unreadable state, while still allowing automatic recovery when permissions are restored (H16).
struct HostAccessFailureTracker: Equatable {
    struct Fingerprint: Equatable {
        let path: String
        let errorDomain: String
        let errorCode: Int
        let statRevision: BoundedFileReader.FileRevisionSnapshot?
    }

    private(set) var activeFailure: Fingerprint?
    private(set) var noticeDismissed = false

    mutating func reset() {
        activeFailure = nil
        noticeDismissed = false
    }

    mutating func markDismissed(for fingerprint: Fingerprint) {
        if activeFailure == fingerprint {
            noticeDismissed = true
        }
    }

    /// Returns true if a notice should be presented/replaced; returns false if this exact
    /// pre-fstat access failure was already presented (or dismissed by the user).
    mutating func shouldPresentNotice(
        path: String,
        error: Error,
        statRevision: BoundedFileReader.FileRevisionSnapshot?,
        force: Bool
    ) -> (shouldPresent: Bool, fingerprint: Fingerprint) {
        let nsError = error as NSError
        let fp = Fingerprint(
            path: path,
            errorDomain: nsError.domain,
            errorCode: nsError.code,
            statRevision: statRevision
        )
        if !force && activeFailure == fp {
            return (false, fp)
        }
        activeFailure = fp
        noticeDismissed = false
        return (true, fp)
    }
}

/// Production reload-retry and failure-revision decision policy shared with tests.
enum HostReloadDecision: Equatable {
    case commit
    case retry(nextAttempt: Int)
    case failBudgetExhausted
}

enum HostReloadPolicy {
    static let maxInternalRetries = 3

    static func afterSuccessfulRead(
        readRevision: BoundedFileReader.FileRevisionSnapshot?,
        changedDuringRead: Bool,
        pendingReloadWhileReading: Bool,
        lastObservedDiskRevision: BoundedFileReader.FileRevisionSnapshot?,
        internalRetryCount: Int,
        unverifiedWritePending: Bool = false
    ) -> HostReloadDecision {
        let dirtyDifferentRevision = pendingReloadWhileReading && (
            unverifiedWritePending || lastObservedDiskRevision == nil || readRevision == nil || lastObservedDiskRevision != readRevision
        )
        guard changedDuringRead || dirtyDifferentRevision else {
            return .commit
        }
        if internalRetryCount < maxInternalRetries {
            return .retry(nextAttempt: internalRetryCount + 1)
        }
        return .failBudgetExhausted
    }

    static func afterFailedRead(
        capturedReadRevision: BoundedFileReader.FileRevisionSnapshot?,
        postFailureRevision: BoundedFileReader.FileRevisionSnapshot?,
        pendingReloadWhileReading: Bool,
        internalRetryCount: Int
    ) -> (pinnedFailedRevision: BoundedFileReader.FileRevisionSnapshot?, shouldRetry: Bool, nextAttempt: Int) {
        let newerArrived = pendingReloadWhileReading || (
            postFailureRevision != nil && capturedReadRevision != nil && postFailureRevision != capturedReadRevision
        )
        if newerArrived && internalRetryCount < maxInternalRetries {
            return (capturedReadRevision, true, internalRetryCount + 1)
        }
        return (capturedReadRevision, false, internalRetryCount)
    }
}

/// Off-main-thread file monitor with immutable descriptor cleanup and generation-isolated polling (Q15-08).
final class HostFileMonitor {
    private final class GenerationCancelToken {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private let customIOQueue: DispatchQueue?
    private let startupTimeout: TimeInterval
    private let pollTimeout: TimeInterval
    private let revisionProvider: (URL) -> BoundedFileReader.FileRevisionSnapshot?
    private let openDescriptor: (URL) -> Int32
    private let closeDescriptor: (Int32) -> Void
    private var monitorGeneration = 0
    private var activeStartupQueue: DispatchQueue?
    private var activePollQueue: DispatchQueue?
    private var activeCancelToken: GenerationCancelToken?
    private var startupFallbackWorkItem: DispatchWorkItem?
    private var startupFallbackActive = false
    private var didObserveFallbackPollRevision = false
    private var fileMonitor: DispatchSourceFileSystemObject?
    private var pollingTimer: Timer?
    private var pendingRenameWorkItem: DispatchWorkItem?
    private var activePollToken: UUID?
    private var activePollTicket: BoundedProbeAdmission.Ticket?
    private var activePollTimeoutWorkItem: DispatchWorkItem?
    private let maxPhysicalPollProbes = 2
    private lazy var pollAdmission = BoundedProbeAdmission(maxActive: maxPhysicalPollProbes, maxStalledTotal: maxPhysicalPollProbes * 4)
    private var unavailableNotifiedInGeneration = false
    /// Shared bounded admission pool for initial monitor startup (`revisionProvider` + `openDescriptor`)
    /// with stalled-worker quarantine and a serialized healthy reserve lane so timed-out startup
    /// probes on stalled volumes never block event-driven monitor installation for unrelated healthy
    /// documents (R42 F-14, R53 Q-09).
    private final class StartupAdmissionPool {
        struct PendingStartup {
            let monitorKey: ObjectIdentifier
            let pathKey: String
            let cancelToken: GenerationCancelToken
            let queue: DispatchQueue?
            let onTicketAcquired: (BoundedProbeAdmission.Ticket) -> Void
            let work: () -> Void
        }
        static let shared = StartupAdmissionPool(maxConcurrent: 2, maxStalledTotal: 8)
        private let lock = NSLock()
        private let admission: BoundedProbeAdmission
        private var pending: [PendingStartup] = []
        private let defaultQueue = DispatchQueue(
            label: "com.xykong.Markdown.FileMonitorIO.startup",
            qos: .utility,
            attributes: .concurrent
        )

        init(maxConcurrent: Int, maxStalledTotal: Int? = nil) {
            self.admission = BoundedProbeAdmission(maxActive: maxConcurrent, maxStalledTotal: maxStalledTotal)
        }

        func enqueue(
            monitorKey: ObjectIdentifier,
            pathKey: String,
            cancelToken: GenerationCancelToken,
            customQueue: DispatchQueue?,
            onTicketAcquired: @escaping (BoundedProbeAdmission.Ticket) -> Void,
            work: @escaping () -> Void
        ) {
            var toDispatch: (DispatchQueue, BoundedProbeAdmission.Ticket, (BoundedProbeAdmission.Ticket) -> Void, () -> Void)?
            lock.lock()
            // Replace any prior pending startup for the same monitor immediately.
            pending.removeAll { $0.monitorKey == monitorKey || $0.cancelToken.isCancelled }
            if let ticket = admission.tryAcquire(pathKey: pathKey) {
                toDispatch = (customQueue ?? defaultQueue, ticket, onTicketAcquired, work)
            } else {
                pending.append(PendingStartup(
                    monitorKey: monitorKey,
                    pathKey: pathKey,
                    cancelToken: cancelToken,
                    queue: customQueue,
                    onTicketAcquired: onTicketAcquired,
                    work: work
                ))
            }
            lock.unlock()
            if let (q, ticket, attach, fn) = toDispatch {
                attach(ticket)
                run(on: q, ticket: ticket, work: fn)
            }
        }

        func markTimedOut(_ ticket: BoundedProbeAdmission.Ticket) {
            ticket.markTimedOut()
            drainPending()
        }

        func cancelPending(for monitorKey: ObjectIdentifier) {
            lock.lock()
            pending.removeAll { $0.monitorKey == monitorKey || $0.cancelToken.isCancelled }
            lock.unlock()
        }

        var metricsForTesting: (active: Int, pending: Int) {
            let c = admission.counts
            lock.lock()
            let p = pending.count
            lock.unlock()
            return (c.active, p)
        }

        var countsForTesting: (active: Int, stalled: Int, pending: Int) {
            let c = admission.counts
            lock.lock()
            let p = pending.count
            lock.unlock()
            return (c.active, c.stalled, p)
        }

        private func run(on queue: DispatchQueue, ticket: BoundedProbeAdmission.Ticket, work: @escaping () -> Void) {
            queue.async { [weak self] in
                defer {
                    ticket.finishPhysicalWork()
                    self?.drainPending()
                }
                work()
            }
        }

        private func drainPending() {
            var ready: [(DispatchQueue, BoundedProbeAdmission.Ticket, (BoundedProbeAdmission.Ticket) -> Void, () -> Void)] = []
            lock.lock()
            var idx = 0
            while idx < pending.count {
                let candidate = pending[idx]
                if candidate.cancelToken.isCancelled {
                    pending.remove(at: idx)
                    continue
                }
                if let ticket = admission.tryAcquire(pathKey: candidate.pathKey) {
                    pending.remove(at: idx)
                    ready.append((candidate.queue ?? defaultQueue, ticket, candidate.onTicketAcquired, candidate.work))
                } else {
                    idx += 1
                }
            }
            lock.unlock()
            for (q, ticket, attach, fn) in ready {
                attach(ticket)
                run(on: q, ticket: ticket, work: fn)
            }
        }
    }

    internal static var startupPoolMetricsForTesting: (active: Int, pending: Int) {
        StartupAdmissionPool.shared.metricsForTesting
    }
    internal static var startupPoolCountsForTesting: (active: Int, stalled: Int, pending: Int) {
        StartupAdmissionPool.shared.countsForTesting
    }
    private let startupTicketLock = NSLock()
    private var activeStartupTicket: BoundedProbeAdmission.Ticket?
    internal var isStartupFallbackActiveForTesting: Bool { startupFallbackActive }
    private(set) var isPollProbeInFlight = false
    private(set) var lastKnownRevision: BoundedFileReader.FileRevisionSnapshot?
    private(set) var lastObservedDiskRevision: BoundedFileReader.FileRevisionSnapshot?
    /// R43 F-08: Generation that recorded `lastObservedDiskRevision` so a reused monitor never
    /// rejects a late descriptor for document B against document A's previous revision.
    private var lastObservedDiskRevisionGeneration: Int = 0

    init(
        ioQueue: DispatchQueue? = nil,
        startupTimeout: TimeInterval = 5.0,
        pollTimeout: TimeInterval = 5.0,
        revisionProvider: @escaping (URL) -> BoundedFileReader.FileRevisionSnapshot? = { BoundedFileReader.revision(at: $0) },
        openDescriptor: @escaping (URL) -> Int32 = { Darwin.open($0.path, O_EVTONLY) },
        closeDescriptor: @escaping (Int32) -> Void = { _ = Darwin.close($0) }
    ) {
        self.customIOQueue = ioQueue
        self.startupTimeout = max(0.05, startupTimeout)
        self.pollTimeout = max(0.05, pollTimeout)
        self.revisionProvider = revisionProvider
        self.openDescriptor = openDescriptor
        self.closeDescriptor = closeDescriptor
    }

    deinit {
        stop()
    }

    func updateKnownRevision(_ rev: BoundedFileReader.FileRevisionSnapshot?) {
        lastKnownRevision = rev
        if let rev {
            lastObservedDiskRevision = rev
            lastObservedDiskRevisionGeneration = monitorGeneration
        }
    }

    private func installDispatchSourceIfValid(
        fd: Int32,
        expectedGeneration: Int,
        isStillActive: @escaping () -> Bool,
        onWriteEvent: @escaping () -> Void,
        onRenameOrDelete: @escaping () -> Void
    ) {
        let closeFD = closeDescriptor
        guard fd >= 0, fileMonitor == nil, monitorGeneration == expectedGeneration, isStillActive() else {
            if fd >= 0 { closeFD(fd) }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, self.monitorGeneration == expectedGeneration, isStillActive() else { return }
            let flags = source.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.stopDispatchMonitor()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.monitorGeneration == expectedGeneration, isStillActive() else { return }
                    self.pendingRenameWorkItem = nil
                    onRenameOrDelete()
                }
                self.pendingRenameWorkItem?.cancel()
                self.pendingRenameWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
                return
            }
            onWriteEvent()
        }
        let capturedFD = fd
        source.setCancelHandler {
            closeFD(capturedFD)
        }
        source.resume()
        self.fileMonitor = source
    }

    private func ensurePollingTimerInstalled(
        url: URL,
        pollingInterval: TimeInterval,
        expectedGeneration: Int,
        isStillActive: @escaping () -> Bool,
        onPollRevision: @escaping (BoundedFileReader.FileRevisionSnapshot) -> Void,
        onPollUnavailable: (() -> Void)? = nil,
        onFallbackFirstRevision: ((BoundedFileReader.FileRevisionSnapshot) -> Void)? = nil
    ) {
        guard monitorGeneration == expectedGeneration, pollingTimer == nil else { return }
        pollingTimer = Timer.scheduledTimer(withTimeInterval: pollingInterval, repeats: true) { [weak self] _ in
            self?.pollOnce(
                url: url,
                expectedGeneration: expectedGeneration,
                isStillActive: isStillActive,
                onPollRevision: onPollRevision,
                onPollUnavailable: onPollUnavailable,
                onFallbackFirstRevision: onFallbackFirstRevision
            )
        }
    }

    func start(
        url: URL,
        pollingInterval: TimeInterval = 2.0,
        isStillActive: @escaping () -> Bool,
        onInitialRevision: @escaping (BoundedFileReader.FileRevisionSnapshot?) -> Void,
        onPollRevision: @escaping (BoundedFileReader.FileRevisionSnapshot) -> Void,
        onWriteEvent: @escaping () -> Void,
        onRenameOrDelete: @escaping () -> Void,
        onPollUnavailable: (() -> Void)? = nil,
        onFallbackFirstRevision: ((BoundedFileReader.FileRevisionSnapshot) -> Void)? = nil
    ) {
        stop()
        monitorGeneration += 1
        let capturedGen = monitorGeneration
        let pollQueue = DispatchQueue(
            label: "com.xykong.Markdown.FileMonitorIO.poll-\(capturedGen)",
            qos: .utility,
            attributes: .concurrent
        )
        let cancelToken = GenerationCancelToken()
        activeStartupQueue = customIOQueue
        activePollQueue = pollQueue
        activeCancelToken = cancelToken
        startupFallbackActive = false
        didObserveFallbackPollRevision = false
        unavailableNotifiedInGeneration = false
        // R43 F-08: Clear stale revision state from any previous document binding on reuse.
        lastObservedDiskRevision = nil
        lastObservedDiskRevisionGeneration = 0
        let revProvider = revisionProvider
        let openFD = openDescriptor
        let closeFD = closeDescriptor
        let monitorKey = ObjectIdentifier(self)

        // Fallback timer ensures polling starts independently on the separate poll queue AND
        // retires either an active blocked startup worker into stalled quarantine OR any still-queued
        // pending request so a queued monitor can never start later with no deadline (Q15-08, Q16-04, R53 Q-09, R59 Q-F16).
        var startupFallbackFired = false
        let fallbackWork = DispatchWorkItem { [weak self] in
            guard let self,
                  self.monitorGeneration == capturedGen,
                  !cancelToken.isCancelled,
                  isStillActive() else { return }
            self.startupFallbackWorkItem = nil
            self.startupFallbackActive = true
            self.startupTicketLock.lock()
            startupFallbackFired = true
            let stalledTicket = self.activeStartupTicket
            self.startupTicketLock.unlock()
            StartupAdmissionPool.shared.cancelPending(for: monitorKey)
            if let stalledTicket {
                StartupAdmissionPool.shared.markTimedOut(stalledTicket)
            }
            self.ensurePollingTimerInstalled(
                url: url,
                pollingInterval: pollingInterval,
                expectedGeneration: capturedGen,
                isStillActive: isStillActive,
                onPollRevision: onPollRevision,
                onPollUnavailable: onPollUnavailable,
                onFallbackFirstRevision: onFallbackFirstRevision
            )
            self.pollOnce(
                url: url,
                expectedGeneration: capturedGen,
                isStillActive: isStillActive,
                onPollRevision: onPollRevision,
                onPollUnavailable: onPollUnavailable,
                onFallbackFirstRevision: onFallbackFirstRevision
            )
        }
        startupFallbackWorkItem = fallbackWork
        DispatchQueue.main.asyncAfter(deadline: .now() + startupTimeout, execute: fallbackWork)

        let pathKey = url.standardizedFileURL.path
        let lateAdmissionTimeout = startupTimeout
        StartupAdmissionPool.shared.enqueue(
            monitorKey: monitorKey,
            pathKey: pathKey,
            cancelToken: cancelToken,
            customQueue: customIOQueue,
            onTicketAcquired: { [weak self] ticket in
                guard let self else { return }
                self.startupTicketLock.lock()
                if cancelToken.isCancelled {
                    self.startupTicketLock.unlock()
                    StartupAdmissionPool.shared.markTimedOut(ticket)
                } else if startupFallbackFired {
                    // R59 Q-F16: Request was dequeued right as its initial startup fallback fired;
                    // cancel it atomically before physical open runs (or arm a fresh bounded timeout
                    // if already running) so no late queued worker can occupy a slot without a deadline.
                    self.activeStartupTicket = ticket
                    self.startupTicketLock.unlock()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lateAdmissionTimeout) { [weak self] in
                        guard let self else { return }
                        self.startupTicketLock.lock()
                        let stillSame = (self.activeStartupTicket === ticket)
                        self.startupTicketLock.unlock()
                        if stillSame {
                            StartupAdmissionPool.shared.markTimedOut(ticket)
                        }
                    }
                } else {
                    self.activeStartupTicket = ticket
                    self.startupTicketLock.unlock()
                }
            }
        ) { [weak self] in
            guard !cancelToken.isCancelled else { return }
            if let self {
                self.startupTicketLock.lock()
                let skipAfterFallback = startupFallbackFired
                self.startupTicketLock.unlock()
                if skipAfterFallback { return }
            }
            let initialRev = revProvider(url)
            guard !cancelToken.isCancelled else { return }
            let fd = openFD(url)
            if cancelToken.isCancelled {
                if fd >= 0 { closeFD(fd) }
                return
            }
            // Validate the late descriptor's live stat if needed before hopping to main.
            var fdStat = stat()
            let fdStatOK = (fd >= 0) && (Darwin.fstat(fd, &fdStat) == 0)
            let fdIdentity: FileIdentity? = fdStatOK ? FileIdentity(fdStat) : nil
            DispatchQueue.main.async {
                guard let self,
                      self.monitorGeneration == capturedGen,
                      !cancelToken.isCancelled,
                      isStillActive() else {
                    if fd >= 0 { closeFD(fd) }
                    return
                }
                self.startupFallbackWorkItem?.cancel()
                self.startupFallbackWorkItem = nil
                // Once fallback polling has taken over after startup timeout, never let a stale
                // pre-stall initial revision regress a newer poll baseline; however, if the late
                // descriptor is valid (and matches any observed poll inode or fallback has not yet
                // observed a revision), adopt it for live kernel write/rename events (Q16-04, Q22-14).
                if self.startupFallbackActive {
                    let canAdoptFD: Bool
                    if fd >= 0 {
                        if self.lastObservedDiskRevisionGeneration == capturedGen,
                           let observed = self.lastObservedDiskRevision,
                           let fdIdentity {
                            canAdoptFD = (observed.identity == fdIdentity)
                        } else {
                            canAdoptFD = !self.didObserveFallbackPollRevision
                        }
                    } else {
                        canAdoptFD = false
                    }
                    if canAdoptFD {
                        self.installDispatchSourceIfValid(
                            fd: fd,
                            expectedGeneration: capturedGen,
                            isStillActive: isStillActive,
                            onWriteEvent: onWriteEvent,
                            onRenameOrDelete: onRenameOrDelete
                        )
                    } else if fd >= 0 {
                        closeFD(fd)
                    }
                    return
                }
                // Keep observed disk revision separate from displayed `lastKnownRevision` on monitor startup
                // so a file modified between wrapper read and initial stat is never marked already displayed (H13).
                self.lastObservedDiskRevision = initialRev
                self.lastObservedDiskRevisionGeneration = initialRev != nil ? capturedGen : 0
                onInitialRevision(initialRev)

                // Recheck generation and activity AFTER `onInitialRevision` so calling `stop()` from
                // the initial callback closes the unadopted descriptor once without installing handles (Q9-24).
                guard self.monitorGeneration == capturedGen, !cancelToken.isCancelled, isStillActive() else {
                    if fd >= 0 { closeFD(fd) }
                    return
                }

                if fd >= 0 {
                    self.installDispatchSourceIfValid(
                        fd: fd,
                        expectedGeneration: capturedGen,
                        isStillActive: isStillActive,
                        onWriteEvent: onWriteEvent,
                        onRenameOrDelete: onRenameOrDelete
                    )
                }

                self.ensurePollingTimerInstalled(
                    url: url,
                    pollingInterval: pollingInterval,
                    expectedGeneration: capturedGen,
                    isStillActive: isStillActive,
                    onPollRevision: onPollRevision,
                    onPollUnavailable: onPollUnavailable,
                    onFallbackFirstRevision: onFallbackFirstRevision
                )
            }
        }
    }

    func pollOnce(
        url: URL,
        expectedGeneration: Int? = nil,
        isStillActive: @escaping () -> Bool,
        onPollRevision: @escaping (BoundedFileReader.FileRevisionSnapshot) -> Void,
        onPollUnavailable: (() -> Void)? = nil,
        onFallbackFirstRevision: ((BoundedFileReader.FileRevisionSnapshot) -> Void)? = nil
    ) {
        let targetGen = expectedGeneration ?? monitorGeneration
        guard !isPollProbeInFlight, monitorGeneration == targetGen, isStillActive() else { return }
        guard let pollTicket = pollAdmission.tryAcquire(pathKey: url.standardizedFileURL.path) else {
            if !unavailableNotifiedInGeneration {
                unavailableNotifiedInGeneration = true
                onPollUnavailable?()
            }
            return
        }
        let cancelToken = activeCancelToken ?? GenerationCancelToken()
        let queue = activePollQueue ?? DispatchQueue(
            label: "com.xykong.Markdown.FileMonitorIO.poll-\(targetGen)",
            qos: .utility,
            attributes: .concurrent
        )
        let pollToken = UUID()
        isPollProbeInFlight = true
        activePollToken = pollToken
        activePollTicket = pollTicket

        // Expire a stalled poll owner after `pollTimeout` so monitoring never stays silenced
        // for the rest of the session, transferring physical ownership to the bounded stalled
        // quarantine while rejecting any late stale result from the expired probe (Q22-14, R51 Q-01).
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self,
                  self.monitorGeneration == targetGen,
                  self.activePollToken == pollToken else { return }
            self.activePollToken = nil
            self.activePollTicket = nil
            self.activePollTimeoutWorkItem = nil
            self.isPollProbeInFlight = false
            pollTicket.markTimedOut()
            // Q29-15: Check activity before latching or firing unavailable callback while keeping
            // token cleanup independent so reactivation resumes cleanly.
            guard isStillActive() else { return }
            if !self.unavailableNotifiedInGeneration {
                self.unavailableNotifiedInGeneration = true
                onPollUnavailable?()
            }
        }
        activePollTimeoutWorkItem?.cancel()
        activePollTimeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + pollTimeout, execute: timeoutWork)

        let revProvider = revisionProvider
        queue.async { [weak self] in
            let rev = cancelToken.isCancelled ? nil : revProvider(url)
            pollTicket.finishPhysicalWork()
            DispatchQueue.main.async {
                guard let self else { return }
                // Only the current unexpired poll owner may clear `isPollProbeInFlight` or publish results (Q22-14).
                guard self.monitorGeneration == targetGen,
                      self.activePollToken == pollToken,
                      !cancelToken.isCancelled else { return }
                self.activePollTimeoutWorkItem?.cancel()
                self.activePollTimeoutWorkItem = nil
                self.activePollToken = nil
                self.activePollTicket = nil
                self.isPollProbeInFlight = false
                guard isStillActive() else { return }
                guard let rev else {
                    if !self.unavailableNotifiedInGeneration {
                        self.unavailableNotifiedInGeneration = true
                        onPollUnavailable?()
                    }
                    return
                }
                self.unavailableNotifiedInGeneration = false
                let isFirstFallbackObservation = self.startupFallbackActive && !self.didObserveFallbackPollRevision
                if isFirstFallbackObservation {
                    self.didObserveFallbackPollRevision = true
                }
                self.lastObservedDiskRevision = rev
                self.lastObservedDiskRevisionGeneration = targetGen
                if isFirstFallbackObservation, let onFallbackFirstRevision {
                    onFallbackFirstRevision(rev)
                    guard self.monitorGeneration == targetGen,
                          !cancelToken.isCancelled,
                          isStillActive() else { return }
                }
                onPollRevision(rev)
            }
        }
    }

    private func stopDispatchMonitor() {
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil
        fileMonitor?.cancel()
        fileMonitor = nil
    }

    func stop() {
        monitorGeneration += 1
        activeCancelToken?.cancel()
        activeCancelToken = nil
        StartupAdmissionPool.shared.cancelPending(for: ObjectIdentifier(self))
        startupTicketLock.lock()
        let retiredStartup = activeStartupTicket
        activeStartupTicket = nil
        startupTicketLock.unlock()
        if let retiredStartup {
            StartupAdmissionPool.shared.markTimedOut(retiredStartup)
        }
        activeStartupQueue = nil
        activePollQueue = nil
        startupFallbackWorkItem?.cancel()
        startupFallbackWorkItem = nil
        activePollTimeoutWorkItem?.cancel()
        activePollTimeoutWorkItem = nil
        activePollToken = nil
        activePollTicket?.markTimedOut()
        activePollTicket = nil
        startupFallbackActive = false
        didObserveFallbackPollRevision = false
        unavailableNotifiedInGeneration = false
        // R43 F-08: Disassociate any prior document's observed revision from future generations
        // (start() clears `lastObservedDiskRevision` on rebind, while stop() keeps the last
        // observed snapshot inspectable alongside `lastKnownRevision`, H13).
        lastObservedDiskRevisionGeneration = 0
        isPollProbeInFlight = false
        stopDispatchMonitor()
        pollingTimer?.invalidate()
        pollingTimer = nil
    }
}
