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
    private var completion: ((Outcome) -> Void)?
    private var attempts = 0
    private var completedQueryCount = 0
    private var lastQueryCompleted = false
    private var lastQueryFailureStatus: Int32?
    private var isProgrammaticClose = false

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
        // Distinguish an already-running self-test from a failure so re-triggering brings the
        // active test window forward instead of presenting a false failure alert (H5-32).
        guard self.completion == nil else {
            _ = bringToFrontIfRunning()
            completion(.alreadyRunning)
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
        do {
            // Use an exclusive per-run directory keyed by internal runID so concurrent runs
            // with the same caller-supplied probeToken never share or delete each other's files.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("FluxMarkdown-QuickLook-\(token)-\(runID.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            self.directory = directory
            let nonce = runID.uuidString
            let file = directory.appendingPathComponent(QuickLookProbeEvidence.filename(token: token, nonce: nonce))
            try QuickLookProbeEvidence.fixture(nonce: nonce).write(to: file, atomically: true, encoding: .utf8)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = NSLocalizedString("Test Quick Look", comment: "QuickLook self-test")
            window.isReleasedWhenClosed = false
            window.delegate = self
            guard let preview = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), style: .normal) else {
                finish(.setupFailed); return
            }
            self.window = window; self.preview = preview
            preview.autoresizingMask = [.width, .height]
            window.contentView = preview
            preview.previewItem = file as NSURL
            if !FeedbackPanelStyle.isRunningUnderXCTest {
                window.center(); window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            poll()
        } catch { finish(.setupFailed) }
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
        pollStateLock.lock()
        activeGeneration = nextGen
        let pending = pendingPollWorkItem
        pendingPollWorkItem = nil
        pollStateLock.unlock()
        pending?.cancel()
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
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        completion?(.cancelled)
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
        let executableURL: URL
        let version: String
        let build: String
        if let provider = extensionInfoProviderForTesting {
            guard let info = provider() else {
                finish(.setupFailed); return
            }
            executableURL = info.executableURL
            version = info.version
            build = info.build
        } else {
            let extensionURL = Bundle.main.bundleURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
            guard let bundle = Bundle(url: extensionURL), let bundleExecutableURL = bundle.executableURL,
                  let bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let bundleBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
                finish(.setupFailed); return
            }
            executableURL = bundleExecutableURL
            version = bundleVersion
            build = bundleBuild
        }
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
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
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
        completion?(outcome)
    }

    /// Test hook to simulate an active run without launching QLPreviewView or writing UserDefaults.
    func setRunningForTesting(_ active: Bool) {
        isRunning = active
        completion = active ? { _ in } : nil
    }

    func show(presentFailure: ((ErrorIncident) -> Void)? = nil) {
        if bringToFrontIfRunning() { return }
        startWithOutcome { outcome in
            switch outcome {
            case .alreadyRunning, .cancelled:
                return
            case .setupFailed:
                let incident = ErrorFeedback.capture(.quickLook, reason: .resourceUnavailable, stage: "self-test-setup")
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
                let queryError: Error? = self.lastQueryFailureStatus.map { code in
                    if code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
                    if code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
                    return NSError(domain: "other", code: Int(code))
                }
                let incident = ErrorFeedback.capture(.quickLook, error: queryError, reason: .operationFailed, stage: "self-test-log-unavailable")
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
                let incident = ErrorFeedback.capture(.quickLook, stage: "self-test-unconfirmed")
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
    }
}
