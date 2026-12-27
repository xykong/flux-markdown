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
    /// R43 Host F-13: Immutable terminal snapshot freezing outcome and query failure status
    /// together at completion so a subsequent run starting during async cleanup cannot overwrite
    /// the prior run's error code.
    struct RunResult: Equatable {
        let outcome: Outcome
        let queryFailureStatus: Int32?
    }

    private var completion: ((RunResult) -> Void)?
    /// R43 Host F-13: Serialized deferred presentations for completed runs whose cleanup finished
    /// while a subsequent run is already active, preventing an earlier run's alert from interrupting
    /// the active run while still guaranteeing delivery once idle.
    private var deferredPresentations: [() -> Void] = []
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

    func startWithResult(probeToken: UUID = UUID(), completion: @escaping (RunResult) -> Void) {
        // Distinguish an already-running self-test from a failure so re-triggering brings the
        // active test window forward instead of presenting a false failure alert (H5-32).
        guard self.completion == nil else {
            _ = bringToFrontIfRunning()
            completion(RunResult(outcome: .alreadyRunning, queryFailureStatus: nil))
            return
        }
        isRunning = true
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

        let setupTimeout = max(0.05, setupTimeoutForTesting ?? 5.0)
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
        while !isRunning, !deferredPresentations.isEmpty {
            let next = deferredPresentations.removeFirst()
            next()
        }
    }

    private func cleanupDirectoryOffMainAndComplete(
        _ dirToRemove: URL?,
        completion: ((RunResult) -> Void)?,
        result: RunResult
    ) {
        guard let dirToRemove else {
            completion?(result)
            flushDeferredPresentationsIfIdle()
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
        let deadlineItem = DispatchWorkItem { [weak self] in
            guard once.claim() else { return }
            completion?(result)
            self?.flushDeferredPresentationsIfIdle()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + cleanupTimeout, execute: deadlineItem)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? removeDir(dirToRemove)
            guard once.claim() else { return }
            deadlineItem.cancel()
            DispatchQueue.main.async {
                completion?(result)
                self?.flushDeferredPresentationsIfIdle()
            }
        }
    }

    private func cancelFromUserClose() {
        let completion = self.completion
        self.completion = nil
        isRunning = false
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
        let queryRunner = logQueryRunnerForTesting ?? { args in
            // Capture stdout separately from stderr so log warnings on stderr never corrupt JSON output (H10-28).
            QuickLookRegistration.runStdoutOnly("/usr/bin/log", args)
        }
        let delay = pollDelayForTesting ?? 2.0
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
                } else if self.attempts >= 8 {
                    // H-13: Require a complete final query spanning the entire probe interval
                    // before declaring `.unconfirmed`; if later queries failed or truncated, report
                    // `.evidenceUnavailable` so prior verified probe records are preserved.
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

    private func finish(_ outcome: Outcome) {
        let completion = self.completion; self.completion = nil
        // R43 Host F-13: Freeze the query failure status alongside outcome BEFORE resetting
        // `isRunning` so a second run starting during async cleanup cannot mutate Run A's result.
        let frozenResult = RunResult(outcome: outcome, queryFailureStatus: self.lastQueryFailureStatus)
        isRunning = false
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
        let now = Date()
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        switch outcome {
        case .passed:
            defaultsStore.set("rendered", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            defaultsStore.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastVerifiedProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastVerifiedProbeVersion")
        case .unconfirmed:
            defaultsStore.set("unconfirmed", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
            defaultsStore.set("unconfirmed", forKey: "quickLookLastVerifiedProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastVerifiedProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastVerifiedProbeVersion")
        case .evidenceUnavailable:
            // Record the latest completed attempt's missing-evidence status so an earlier
            // rendered result never masquerades as the latest explicit preview test (H18-20).
            defaultsStore.set("evidence-unavailable", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
        case .setupFailed:
            // Record setup failure as the latest explicit preview attempt while separately
            // preserving the last verified outcome (H22-23).
            defaultsStore.set("setup-failed", forKey: "quickLookLastProbeResult")
            defaultsStore.set(now, forKey: "quickLookLastProbeDate")
            defaultsStore.set(currentVersion, forKey: "quickLookLastProbeVersion")
        case .alreadyRunning, .cancelled:
            break
        }
        cleanupDirectoryOffMainAndComplete(dirToRemove, completion: completion, result: frozenResult)
    }

    /// Test hook to simulate an active run without launching QLPreviewView or writing UserDefaults.
    func setRunningForTesting(_ active: Bool) {
        isRunning = active
        completion = active ? { _ in } : nil
    }

    func show(presentFailure: ((ErrorIncident) -> Void)? = nil) {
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
                    let incident = ErrorFeedback.capture(.quickLook, reason: .resourceUnavailable, stage: "self-test-setup", useCachedPreferences: true)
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
                    let queryError: Error? = result.queryFailureStatus.map { code in
                        if code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
                        if code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
                        return NSError(domain: "other", code: Int(code))
                    }
                    let incident = ErrorFeedback.capture(.quickLook, error: queryError, reason: .operationFailed, stage: "self-test-log-unavailable", useCachedPreferences: true)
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
                    let incident = ErrorFeedback.capture(.quickLook, stage: "self-test-unconfirmed", useCachedPreferences: true)
                    if let presentFailure {
                        presentFailure(incident)
                    } else {
                        ErrorFeedback.present(incident, recoveryTitle: "Try Again", recovery: { self.show() })
                    }
                case .passed:
                    let alert = NSAlert()
                    alert.messageText = NSLocalizedString("Quick Look preview verified", comment: "QuickLook probe result")
                    alert.informativeText = NSLocalizedString("The installed extension rendered the test document.", comment: "QuickLook probe guidance")
                    alert.runModal()
                }
            }
            if self.isRunning {
                self.deferredPresentations.append(deliverPresentation)
            } else {
                deliverPresentation()
            }
        }
    }
}
