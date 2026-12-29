import AppKit
import Combine
import QuickLookUI

/// User-initiated actual QuickLook preview. No default editor changes, cache deletion or content collection.
final class QuickLookSelfTest: NSObject, ObservableObject, NSWindowDelegate {
    enum Outcome: Equatable {
        case passed
        case unconfirmed
        case evidenceUnavailable
        case setupFailed
        case cancelled
        case alreadyRunning
    }

    static let shared = QuickLookSelfTest()
    @Published private(set) var isRunning = false
    private var window: NSWindow?
    private var preview: QLPreviewView?
    private var directory: URL?
    private var token = ""
    private var runID = UUID()
    private var runStartDate = Date()
    private var generation = UUID()
    private let pollStateLock = NSLock()
    private var activeGeneration = UUID()
    private var pendingPollWorkItem: DispatchWorkItem?
    /// R43 Host F-13 & R44 Host F-14: Immutable terminal snapshot freezing run order, outcome,
    /// query failure status, and incident details at the exact moment a run finalizes so a later
    /// run or settings change during async cleanup cannot corrupt its environment/settings or
    /// invert presentation order.
    struct RunResult: Equatable {
        let runSequence: UInt64
        let outcome: Outcome
        let queryFailureStatus: Int32?
        let capturedIncident: ErrorIncident?

        init(
            runSequence: UInt64 = 0,
            outcome: Outcome,
            queryFailureStatus: Int32?,
            capturedIncident: ErrorIncident? = nil
        ) {
            self.runSequence = runSequence
            self.outcome = outcome
            self.queryFailureStatus = queryFailureStatus
            self.capturedIncident = capturedIncident
        }

        static func == (lhs: RunResult, rhs: RunResult) -> Bool {
            lhs.runSequence == rhs.runSequence
                && lhs.outcome == rhs.outcome
                && lhs.queryFailureStatus == rhs.queryFailureStatus
                && lhs.capturedIncident?.id == rhs.capturedIncident?.id
        }
    }

    private var runSequenceCounter: UInt64 = 0
    private var activeRunSequence: UInt64 = 0
    private var completion: ((RunResult) -> Void)?
    /// R43 Host F-13 & R44 Host F-14: Deferred presentations ordered by run sequence so completed
    /// runs present chronologically without interrupting an active run.
    private var deferredPresentations: [(runSequence: UInt64, deliver: () -> Void)] = []
    /// R45 Host F-13: Highest run sequence already presented in UI so a delayed cleanup completion
    /// from an older run A can never present after a newer run B has already been shown.
    private var latestPresentedRunSequence: UInt64 = 0
    private var attempts = 0
    private var completedQueryCount = 0
    private var lastQueryCompleted = false
    private var lastQueryFailureStatus: Int32?
    private var isProgrammaticClose = false
    private var preparedExtensionInfo: (executableURL: URL, version: String, build: String)?
    private var activeSetupTimeoutWorkItem: DispatchWorkItem?

    /// Test-injectable UserDefaults store so tests never write `quickLookLastProbe*` into `UserDefaults.standard`.
    var defaultsStoreForTesting: UserDefaults?
    /// Test-injectable poll runner `(token, nonce, startDate, completion)` for deterministic cancellation/outcome tests (H7-23).
    var pollRunnerForTesting: ((String, String, Date, @escaping (Bool) -> Void) -> Void)?
    /// Test-injectable `log show` runner returning `RegistrationCommandResult` to test failed vs empty evidence queries (H9-42).
    var logQueryRunnerForTesting: (([String]) -> RegistrationCommandResult)?
    /// Test-injectable poll delay (defaults to 2.0s; lowered in tests for fast deterministic verification).
    var pollDelayForTesting: TimeInterval?
    /// Test-injectable extension bundle metadata so hidden XCTest runs exercise all 8 polls
    /// even when the test host bundle does not embed `MarkdownPreview.appex` (H17-31).
    var extensionInfoProviderForTesting: (() -> (executableURL: URL, version: String, build: String)?)?
    /// R42 Host F-12: Test-injectable bounded off-main fixture setup/cleanup hooks and timeouts.
    var createDirectoryForTesting: ((URL) throws -> Void)?
    var writeFixtureForTesting: ((String, URL) throws -> Void)?
    var removeDirectoryForTesting: ((URL) throws -> Void)?
    var setupTimeoutForTesting: TimeInterval?
    var cleanupTimeoutForTesting: TimeInterval?

    private var defaultsStore: UserDefaults { defaultsStoreForTesting ?? .standard }

    @discardableResult
    func bringToFrontIfRunning() -> Bool {
        guard isRunning else { return false }
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func start(probeToken: UUID = UUID(), completion: @escaping (Bool) -> Void) {
        startWithOutcome(probeToken: probeToken) { outcome in
            completion(outcome == .passed)
        }
    }

    func startWithOutcome(probeToken: UUID = UUID(), completion: @escaping (Outcome) -> Void) {
        startWithResult(probeToken: probeToken) { result in
            completion(result.outcome)
        }
    }

    /// R59 H-F09: Optional monotonic deadline bounding CLI self-test setup, polling delays, and
    /// `log show` subprocess runs so fixture cleanup and localized CLI output finish BEFORE any
    /// outer process watchdog (`_exit(124)`).
    private var activeDeadlineUptime: TimeInterval?
    var monotonicClockForTesting: (() -> TimeInterval)?
    var logQueryTimedRunnerForTesting: (([String], TimeInterval) -> RegistrationCommandResult)?

    private func currentMonotonicTime() -> TimeInterval {
        monotonicClockForTesting?() ?? ProcessInfo.processInfo.systemUptime
    }

    func startWithResult(
        probeToken: UUID = UUID(),
        deadlineUptime: TimeInterval? = nil,
        completion: @escaping (RunResult) -> Void
    ) {
        // Distinguish an already-running self-test from a failure so re-triggering brings the
        // active test window forward instead of presenting a false failure alert (H5-32).
        guard self.completion == nil else {
            _ = bringToFrontIfRunning()
            completion(RunResult(outcome: .alreadyRunning, queryFailureStatus: nil))
            return
        }
        isRunning = true
        runSequenceCounter &+= 1
        activeRunSequence = runSequenceCounter
        activeDeadlineUptime = deadlineUptime
        self.completion = completion
        let newGen = UUID()
        generation = newGen
        pollStateLock.lock()
        pendingPollWorkItem?.cancel()
        pendingPollWorkItem = nil
        activeGeneration = newGen
        pollStateLock.unlock()
        runID = UUID()
        runStartDate = Date()
        token = probeToken.uuidString
        attempts = 0
        completedQueryCount = 0
        lastQueryCompleted = false
        lastQueryFailureStatus = nil
        preparedExtensionInfo = nil
        activeSetupTimeoutWorkItem?.cancel()
        activeSetupTimeoutWorkItem = nil

        // R42 Host F-12: Perform fixture directory creation, atomic file write, and immutable
        // extension bundle inspection OFF the main thread under a bounded deadline so slow
        // temporary storage never freezes AppKit or blocks the CLI exit path.
        let capturedRunID = runID
        let capturedToken = token
        let nonce = capturedRunID.uuidString
        let targetDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluxMarkdown-QuickLook-\(capturedToken)-\(nonce)", isDirectory: true)
        let targetFile = targetDirectory.appendingPathComponent(QuickLookProbeEvidence.filename(token: capturedToken, nonce: nonce))
        let fixtureText = QuickLookProbeEvidence.fixture(nonce: nonce)
        let createDir = createDirectoryForTesting ?? { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let writeFixture = writeFixtureForTesting ?? { text, url in
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let removeDir = removeDirectoryForTesting ?? { url in
            try FileManager.default.removeItem(at: url)
        }
        let extInfoProvider = extensionInfoProviderForTesting
        let hasCustomPollRunner = (pollRunnerForTesting != nil)
        let mainBundleURL = Bundle.main.bundleURL

        let baseSetupTimeout = max(0.05, setupTimeoutForTesting ?? 5.0)
        let setupTimeout: TimeInterval = {
            guard let dl = activeDeadlineUptime else { return baseSetupTimeout }
            return max(0.05, min(baseSetupTimeout, dl - currentMonotonicTime()))
        }()
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self, self.generation == newGen, self.completion != nil else { return }
            self.activeSetupTimeoutWorkItem = nil
            self.finish(.setupFailed)
        }
        activeSetupTimeoutWorkItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + setupTimeout, execute: timeoutItem)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var createdDirectory = false
            do {
                guard self?.isGenerationActive(newGen) == true else { return }
                try createDir(targetDirectory)
                createdDirectory = true
                guard self?.isGenerationActive(newGen) == true else {
                    try? removeDir(targetDirectory)
                    return
                }
                try writeFixture(fixtureText, targetFile)
                guard self?.isGenerationActive(newGen) == true else {
                    try? removeDir(targetDirectory)
                    return
                }
                let resolvedExtInfo: (executableURL: URL, version: String, build: String)?
                if hasCustomPollRunner {
                    resolvedExtInfo = nil
                } else if let extInfoProvider {
                    resolvedExtInfo = extInfoProvider()
                } else {
                    let extensionURL = mainBundleURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
                    if let bundle = Bundle(url: extensionURL),
                       let bundleExecutableURL = bundle.executableURL,
                       let bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                       let bundleBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                        resolvedExtInfo = (bundleExecutableURL, bundleVersion, bundleBuild)
                    } else {
                        resolvedExtInfo = nil
                    }
                }
                DispatchQueue.main.async {
                    guard let self else {
                        try? removeDir(targetDirectory)
                        return
                    }
                    guard self.generation == newGen, self.completion != nil else {
                        DispatchQueue.global(qos: .utility).async {
                            try? removeDir(targetDirectory)
                        }
                        return
                    }
                    self.activeSetupTimeoutWorkItem?.cancel()
                    self.activeSetupTimeoutWorkItem = nil
                    self.directory = targetDirectory
                    self.preparedExtensionInfo = resolvedExtInfo
                    if !hasCustomPollRunner && resolvedExtInfo == nil {
                        self.finish(.setupFailed)
                        return
                    }
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                    window.title = NSLocalizedString("Test Quick Look", comment: "QuickLook self-test")
                    window.isReleasedWhenClosed = false
                    window.delegate = self
                    guard let preview = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), style: .normal) else {
                        self.finish(.setupFailed); return
                    }
                    self.window = window; self.preview = preview
                    preview.autoresizingMask = [.width, .height]
                    window.contentView = preview
                    preview.previewItem = targetFile as NSURL
                    if !FeedbackPanelStyle.isRunningUnderXCTest {
                        window.center(); window.makeKeyAndOrderFront(nil)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    self.poll()
                }
            } catch {
                if createdDirectory {
                    try? removeDir(targetDirectory)
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == newGen, self.completion != nil else { return }
                    self.activeSetupTimeoutWorkItem?.cancel()
                    self.activeSetupTimeoutWorkItem = nil
                    self.finish(.setupFailed)
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !isProgrammaticClose,
              let closedWindow = notification.object as? NSWindow,
              closedWindow === self.window,
              self.completion != nil else { return }
        // User explicitly closed the self-test window: cancel cleanly, preserve previous result,
        // clean up temporary fixture, and do not show a failure prompt (H7-23).
        cancelFromUserClose()
    }

    /// Exposed internally for deterministic testing of user window closure before/during polling (H7-23).
    func simulateUserWindowCloseForTesting() {
        cancelFromUserClose()
    }

    private func isGenerationActive(_ candidate: UUID) -> Bool {
        pollStateLock.lock()
        defer { pollStateLock.unlock() }
        return activeGeneration == candidate
    }

    private func invalidateActiveGenerationAndCancelScheduledPoll() {
        let nextGen = UUID()
        generation = nextGen
        activeSetupTimeoutWorkItem?.cancel()
        activeSetupTimeoutWorkItem = nil
        pollStateLock.lock()
        activeGeneration = nextGen
        let pending = pendingPollWorkItem
        pendingPollWorkItem = nil
        pollStateLock.unlock()
        pending?.cancel()
    }

    private func flushDeferredPresentationsIfIdle() {
        guard !isRunning, !deferredPresentations.isEmpty else { return }
        deferredPresentations.sort { $0.runSequence < $1.runSequence }
        while !isRunning, !deferredPresentations.isEmpty {
            let next = deferredPresentations.removeFirst()
            // R45 Host F-13: Suppress obsolete presentations from runs older than a run that has
            // already presented, while still delivering earlier runs that arrived before B presented.
            guard next.runSequence > latestPresentedRunSequence else { continue }
            latestPresentedRunSequence = next.runSequence
            next.deliver()
        }
    }

    private func cleanupDirectoryOffMainAndComplete(
        _ dirToRemove: URL?,
        completion: ((RunResult) -> Void)?,
        result: RunResult
    ) {
        let deliverInOrder: () -> Void = { [weak self] in
            // R44 Host F-14: Drain any deferred presentations from earlier runs BEFORE delivering
            // this newer run's presentation so results appear in exact chronological run order.
            self?.flushDeferredPresentationsIfIdle()
            completion?(result)
            self?.flushDeferredPresentationsIfIdle()
        }
        guard let dirToRemove else {
            deliverInOrder()
            return
        }
        let removeDir = removeDirectoryForTesting ?? { url in
            try FileManager.default.removeItem(at: url)
        }
        let cleanupTimeout = max(0.05, cleanupTimeoutForTesting ?? 2.0)
        final class CleanupOnceBox: @unchecked Sendable {
            let lock = NSLock()
            var delivered = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !delivered else { return false }
                delivered = true
                return true
            }
        }
        let once = CleanupOnceBox()
        let deadlineItem = DispatchWorkItem {
            guard once.claim() else { return }
            deliverInOrder()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + cleanupTimeout, execute: deadlineItem)
        DispatchQueue.global(qos: .utility).async {
            try? removeDir(dirToRemove)
            guard once.claim() else { return }
            deadlineItem.cancel()
            DispatchQueue.main.async {
                deliverInOrder()
            }
        }
    }

    private func cancelFromUserClose() {
        let completion = self.completion
        self.completion = nil
        isRunning = false
        activeDeadlineUptime = nil
        invalidateActiveGenerationAndCancelScheduledPoll()
        preview?.close()
        preview = nil
        if let activeWindow = window {
            activeWindow.delegate = nil
            isProgrammaticClose = true
            activeWindow.close()
            isProgrammaticClose = false
        }
        window = nil
        let dirToRemove = directory
        directory = nil
        preparedExtensionInfo = nil
        cleanupDirectoryOffMainAndComplete(
            dirToRemove,
            completion: completion,
            result: RunResult(outcome: .cancelled, queryFailureStatus: nil)
        )
    }

    private func poll() {
        let generation = self.generation, token = self.token, nonce = self.runID.uuidString, startDate = self.runStartDate
        if let testRunner = pollRunnerForTesting {
            attempts += 1
            testRunner(token, nonce, startDate) { [weak self] success in
                DispatchQueue.main.async {
                    guard let self, generation == self.generation, self.completion != nil else { return }
                    if success { self.finish(.passed) }
                    else if self.attempts >= 8 { self.finish(.unconfirmed) }
                    else { self.poll() }
                }
            }
            return
        }
        guard let info = preparedExtensionInfo else {
            finish(.setupFailed); return
        }
        let executableURL = info.executableURL
        let version = info.version
        let build = info.build
        attempts += 1
        let startFormatter = DateFormatter()
        startFormatter.locale = Locale(identifier: "en_US_POSIX")
        startFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let startArg = startFormatter.string(from: startDate.addingTimeInterval(-1))
        let capturedDeadline = activeDeadlineUptime
        if let capturedDeadline, (capturedDeadline - currentMonotonicTime()) <= 0.1 {
            // R59 H-F09: Monotonic CLI budget expired before starting the next poll; finalize
            // cleanly now so temporary fixtures are deleted and localized CLI output is emitted.
            finish(lastQueryCompleted ? .unconfirmed : .evidenceUnavailable)
            return
        }
        let baseDelay = pollDelayForTesting ?? 2.0
        let delay: TimeInterval = {
            guard let capturedDeadline else { return baseDelay }
            let remaining = capturedDeadline - currentMonotonicTime()
            return max(0.01, min(baseDelay, max(0.01, remaining - 0.15)))
        }()
        let queryRunner: ([String]) -> RegistrationCommandResult
        if let timedTestRunner = logQueryTimedRunnerForTesting {
            queryRunner = { args in
                let stepTimeout: TimeInterval
                if let capturedDeadline {
                    let rem = capturedDeadline - self.currentMonotonicTime()
                    guard rem > 0.05 else {
                        return RegistrationCommandResult(status: -15, output: "")
                    }
                    stepTimeout = min(15.0, rem)
                } else {
                    stepTimeout = 15.0
                }
                return timedTestRunner(args, stepTimeout)
            }
        } else if let legacyTestRunner = logQueryRunnerForTesting {
            queryRunner = legacyTestRunner
        } else {
            queryRunner = { args in
                let stepTimeout: TimeInterval
                if let capturedDeadline {
                    let rem = capturedDeadline - self.currentMonotonicTime()
                    guard rem > 0.05 else {
                        return RegistrationCommandResult(status: -15, output: "")
                    }
                    stepTimeout = min(15.0, rem)
                } else {
                    stepTimeout = 15.0
                }
                // Capture stdout separately from stderr so log warnings on stderr never corrupt JSON output (H10-28).
                return QuickLookRegistration.runStdoutOnly("/usr/bin/log", args, timeout: stepTimeout)
            }
        }
        let args = ["show", "--start", startArg, "--style", "json", "--predicate",
                    "subsystem == 'com.markdownquicklook.app' AND eventMessage CONTAINS '\(token)' AND eventMessage CONTAINS '\(nonce)'"]
        // Retain and cancel scheduled poll work items and check a thread-safe generation token
        // BEFORE launching `log show` so closing/cancelling skips redundant subprocess work (H22-31).
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isGenerationActive(generation) else { return }
            let result = queryRunner(args)
            guard self.isGenerationActive(generation) else { return }
            let parseResult: QuickLookProbeEvidence.LogParseResult = (result.status == 0 && result.isOutputComplete)
                ? QuickLookProbeEvidence.inspectRendered(
                    in: result.output,
                    token: token,
                    version: version,
                    build: build,
                    executableURL: executableURL,
                    notBefore: startDate,
                    nonce: nonce
                )
                : .invalidJSON
            // Count ONLY a zero-exit complete response whose stdout decoded as a valid JSON log array (H10-28, H22-21).
            let queryCompleted = (result.status == 0 && result.isOutputComplete && parseResult != .invalidJSON)
            let success = (parseResult == .matched)
            DispatchQueue.main.async {
                guard generation == self.generation, self.completion != nil else { return }
                self.lastQueryCompleted = queryCompleted
                if queryCompleted {
                    self.completedQueryCount += 1
                } else {
                    self.lastQueryFailureStatus = (result.status == 0) ? -2 : result.status
                }
                if success {
                    self.finish(.passed)
                } else if self.attempts >= 8 || (capturedDeadline.map { ($0 - self.currentMonotonicTime()) <= 0.15 } ?? false) {
                    // H-13 & R59 H-F09: Require a complete final query spanning the entire probe interval
                    // before declaring `.unconfirmed`; also stop cleanly when the monotonic CLI budget
                    // is exhausted so fixtures are removed and localized CLI output is emitted.
                    self.finish(self.lastQueryCompleted ? .unconfirmed : .evidenceUnavailable)
                } else {
                    // Do not equate hidden window visibility with user close; explicit window closure
                    // is handled by `windowWillClose` + `generation` (H17-31).
                    self.poll()
                }
            }
        }
        pollStateLock.lock()
        let previous = pendingPollWorkItem
        pendingPollWorkItem = workItem
        pollStateLock.unlock()
        previous?.cancel()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func captureTerminalIncident(for outcome: Outcome, queryFailureStatus: Int32?) -> ErrorIncident? {
        switch outcome {
        case .setupFailed:
            return ErrorFeedback.capture(.quickLook, reason: .resourceUnavailable, stage: "self-test-setup", useCachedPreferences: true, previewTestOverride: "setup-failed")
        case .evidenceUnavailable:
            let queryError: Error? = queryFailureStatus.map { code in
                if code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
                if code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
                return NSError(domain: "other", code: Int(code))
            }
            return ErrorFeedback.capture(.quickLook, error: queryError, reason: .operationFailed, stage: "self-test-log-unavailable", useCachedPreferences: true, previewTestOverride: "evidence-unavailable")
        case .unconfirmed:
            return ErrorFeedback.capture(.quickLook, stage: "self-test-unconfirmed", useCachedPreferences: true, previewTestOverride: "unconfirmed")
        case .passed, .alreadyRunning, .cancelled:
            return nil
        }
    }

    private func finish(_ outcome: Outcome) {
        let completion = self.completion; self.completion = nil
        let capturedRunSeq = activeRunSequence
        let capturedQueryFailureStatus = self.lastQueryFailureStatus
        let now = Date()
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        switch outcome {
        case .passed:
            defaultsStore.set("rendered", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            defaultsStore.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
            if defaultsStore === UserDefaults.standard {
                ErrorFeedback.updateCachedQuickLookProbeResult("rendered")
            }
            defaultsStore.set(now, forKey: "quickLookLastVerifiedProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastVerifiedProbeVersion")
        case .unconfirmed:
            defaultsStore.set("unconfirmed", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            defaultsStore.set("unconfirmed", forKey: "quickLookLastVerifiedProbeResult")
            if defaultsStore === UserDefaults.standard {
                ErrorFeedback.updateCachedQuickLookProbeResult("unconfirmed")
            }
            defaultsStore.set(now, forKey: "quickLookLastVerifiedProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastVerifiedProbeVersion")
        case .evidenceUnavailable:
            // Record the latest completed attempt's missing-evidence status so an earlier
            // rendered result never masquerades as the latest explicit preview test (H18-20).
            defaultsStore.set("evidence-unavailable", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            if defaultsStore === UserDefaults.standard {
                ErrorFeedback.updateCachedQuickLookProbeResult("evidence-unavailable")
            }
        case .setupFailed:
            // Record setup failure as the latest explicit preview attempt while separately
            // preserving the last verified outcome (H22-23).
            defaultsStore.set("setup-failed", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            if defaultsStore === UserDefaults.standard {
                ErrorFeedback.updateCachedQuickLookProbeResult("setup-failed")
            }
        case .alreadyRunning, .cancelled:
            break
        }
        // R43 Host F-13 & R44 Host F-14: Capture the incident right here while `defaultsStore`
        // and cached settings reflect THIS exact finalized run, BEFORE clearing `isRunning` so a
        // subsequent run starting during async cleanup can never alter this run's incident data.
        let frozenIncident = captureTerminalIncident(for: outcome, queryFailureStatus: capturedQueryFailureStatus)
        let frozenResult = RunResult(
            runSequence: capturedRunSeq,
            outcome: outcome,
            queryFailureStatus: capturedQueryFailureStatus,
            capturedIncident: frozenIncident
        )
        isRunning = false
        activeDeadlineUptime = nil
        invalidateActiveGenerationAndCancelScheduledPoll()
        preview?.close(); preview = nil
        if let activeWindow = window {
            activeWindow.delegate = nil
            isProgrammaticClose = true
            activeWindow.close()
            isProgrammaticClose = false
        }
        window = nil
        let dirToRemove = directory
        directory = nil
        preparedExtensionInfo = nil
        cleanupDirectoryOffMainAndComplete(dirToRemove, completion: completion, result: frozenResult)
    }

    /// Test hook to simulate an active run without launching QLPreviewView or writing UserDefaults.
    func setRunningForTesting(_ active: Bool) {
        isRunning = active
        completion = active ? { _ in } : nil
    }

    func show(
        presentFailure: ((ErrorIncident) -> Void)? = nil,
        presentSuccess: (() -> Void)? = nil
    ) {
        if bringToFrontIfRunning() { return }
        startWithResult { [weak self] result in
            guard let self else { return }
            switch result.outcome {
            case .alreadyRunning, .cancelled:
                return
            case .setupFailed, .evidenceUnavailable, .unconfirmed, .passed:
                break
            }
            let deliverPresentation: () -> Void = { [weak self] in
                guard let self else { return }
                switch result.outcome {
                case .alreadyRunning, .cancelled:
                    return
                case .setupFailed:
                    let incident = result.capturedIncident
                        ?? self.captureTerminalIncident(for: .setupFailed, queryFailureStatus: result.queryFailureStatus)!
                    let guidance = NSLocalizedString(
                        "The Quick Look self-test could not create its fixture or preview window. Verify FluxMarkdown is installed in Applications and try again.",
                        comment: "QuickLook self-test setup failure guidance"
                    )
                    if let presentFailure {
                        presentFailure(incident)
                    } else {
                        ErrorFeedback.present(incident, guidance: guidance, recoveryTitle: "Try Again", recovery: { self.show() })
                    }
                case .evidenceUnavailable:
                    let incident = result.capturedIncident
                        ?? self.captureTerminalIncident(for: .evidenceUnavailable, queryFailureStatus: result.queryFailureStatus)!
                    let guidance = NSLocalizedString(
                        "FluxMarkdown could not query macOS Quick Look logs to verify rendering. Test Quick Look manually by selecting a Markdown file in Finder and pressing Space.",
                        comment: "QuickLook self-test evidence unavailable guidance"
                    )
                    if let presentFailure {
                        presentFailure(incident)
                    } else {
                        ErrorFeedback.present(incident, guidance: guidance, recoveryTitle: "Try Again", recovery: { self.show() })
                    }
                case .unconfirmed:
                    let incident = result.capturedIncident
                        ?? self.captureTerminalIncident(for: .unconfirmed, queryFailureStatus: result.queryFailureStatus)!
                    if let presentFailure {
                        presentFailure(incident)
                    } else {
                        ErrorFeedback.present(incident, recoveryTitle: "Try Again", recovery: { self.show() })
                    }
                case .passed:
                    if let presentSuccess {
                        presentSuccess()
                    } else {
                        let alert = NSAlert()
                        alert.messageText = NSLocalizedString("Quick Look preview verified", comment: "QuickLook probe result")
                        alert.informativeText = NSLocalizedString("The installed extension rendered the test document.", comment: "QuickLook probe guidance")
                        alert.runModal()
                    }
                }
            }
            // R45 Host F-13: Suppress obsolete delayed presentations when a newer run B has
            // already presented (e.g. run A delayed in fixture cleanup finishing after run B
            // already failed and presented). Callers of `startWithResult` still receive their
            // exact one completion callback, and runs queued before B presents still flush in order.
            guard result.runSequence > self.latestPresentedRunSequence else {
                return
            }
            if self.isRunning {
                self.deferredPresentations.append((runSequence: result.runSequence, deliver: deliverPresentation))
            } else {
                self.latestPresentedRunSequence = result.runSequence
                deliverPresentation()
            }
        }
    }
}
