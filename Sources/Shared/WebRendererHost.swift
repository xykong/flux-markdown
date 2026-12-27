import AppKit
import ApplicationServices
import WebKit

/// Shared WKWebView host primitives that keep the Host App, QuickLook Extension,
/// and CLI Exporter aligned on process pooling, message-handler teardown,
/// rendering preferences, `.mmd` preprocessing, dark-mode resolution, and navigation boundaries.
enum WebRendererHost {
    static let sharedProcessPool = WKProcessPool()

    static let appMessageHandlers: [String] = [
        "logger",
        "linkClicked",
        "readingToolsLayout",
        "errorFeedback",
        "blockCopy",
        "readingJourney",
        "diagramAction",
        "domCommitted",
    ]

    static let quickLookMessageHandlers: [String] = appMessageHandlers + [
        "selectionCopy",
    ]

    /// Weak proxy preventing WKUserContentController from strongly retaining view controllers or
    /// coordinators if a view is torn down before `viewWillDisappear` runs (B5-41).
    private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) {
            self.target = target
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    static func registerMessageHandlers(_ handler: WKScriptMessageHandler,
                                        on controller: WKUserContentController,
                                        names: [String]) {
        let proxy = WeakScriptMessageHandler(handler)
        for name in names {
            controller.add(proxy, name: name)
        }
    }

    static func removeMessageHandlers(from controller: WKUserContentController, names: [String]) {
        for name in names {
            controller.removeScriptMessageHandler(forName: name)
        }
    }

    /// Resolves `"dark"` / `"light"` / `"system"` from the view's live `effectiveAppearance`
    /// so both Preview and Source views follow macOS System Dark Mode accurately.
    static func resolvedTheme(for view: NSView) -> String {
        let name = view.effectiveAppearance.name
        if name == .darkAqua || name == .vibrantDark ||
            name == .accessibilityHighContrastDarkAqua || name == .accessibilityHighContrastVibrantDark {
            return "dark"
        }
        if name == .aqua || name == .vibrantLight ||
            name == .accessibilityHighContrastAqua || name == .accessibilityHighContrastVibrantLight {
            return "light"
        }
        return "system"
    }

    /// Wraps standalone `.mmd` files in a Mermaid fence for rendered preview while
    /// preserving raw source text when showing Source View.
    static func prepareRenderContent(_ content: String, for url: URL?, isSourceView: Bool) -> String {
        guard !isSourceView, let url else { return content }
        return PreviewFileReader.wrapMermaidIfNeeded(content, for: url)
    }

    /// Immutable preference snapshot safe to pass across threads into detached render builders.
    struct RenderingPreferences: Equatable {
        let fontSize: Double
        let codeHighlightTheme: String
        let enableMermaid: Bool
        let enableKatex: Bool
        let enableEmoji: Bool
        let enableTypst: Bool
        let collapseBlockquotesByDefault: Bool
        let showLineNumbers: Bool
        let showCopyButtons: Bool
        let defaultCopyFormat: String
        let contentsSide: String
        let uiLanguage: String

        func differsOnlyInFontSize(from other: RenderingPreferences) -> Bool {
            fontSize != other.fontSize
                && codeHighlightTheme == other.codeHighlightTheme
                && enableMermaid == other.enableMermaid
                && enableKatex == other.enableKatex
                && enableEmoji == other.enableEmoji
                && enableTypst == other.enableTypst
                && collapseBlockquotesByDefault == other.collapseBlockquotesByDefault
                && showLineNumbers == other.showLineNumbers
                && showCopyButtons == other.showCopyButtons
                && defaultCopyFormat == other.defaultCopyFormat
                && contentsSide == other.contentsSide
                && uiLanguage == other.uiLanguage
        }

        init(from preference: AppearancePreference = .shared, fontSizeOverride: Double? = nil) {
            self.init(fromSnapshot: preference.sharedSnapshot(), fontSizeOverride: fontSizeOverride)
        }

        /// Builds an immutable rendering preference snapshot from ONE already-validated preference
        /// dictionary so rendering never re-parses a malformed plist once per key (Q13-18).
        init(fromSnapshot dict: [String: Any], fontSizeOverride: Double? = nil) {
            self.fontSize = fontSizeOverride ?? AppearancePreference.validatedBaseFontSize(dict["baseFontSize"])
            self.codeHighlightTheme = AppearancePreference.validatedCodeHighlightTheme(dict["codeHighlightTheme"])
            self.enableMermaid = AppearancePreference.validatedBool(dict["enableMermaid"], defaultValue: true)
            self.enableKatex = AppearancePreference.validatedBool(dict["enableKatex"], defaultValue: true)
            self.enableEmoji = AppearancePreference.validatedBool(dict["enableEmoji"], defaultValue: true)
            self.enableTypst = AppearancePreference.validatedBool(dict["enableTypst"], defaultValue: true)
            self.collapseBlockquotesByDefault = AppearancePreference.validatedBool(dict["collapseBlockquotesByDefault"], defaultValue: false)
            self.showLineNumbers = AppearancePreference.validatedBool(dict["showLineNumbers"], defaultValue: false)
            self.showCopyButtons = AppearancePreference.validatedBool(dict["showCopyButtons"], defaultValue: true)
            self.defaultCopyFormat = DefaultCopyFormat(rawValue: (dict["defaultCopyFormat"] as? String) ?? "")?.rawValue ?? DefaultCopyFormat.richText.rawValue
            self.contentsSide = ContentsSidebarSide(rawValue: (dict["contentsSide"] as? String) ?? "")?.rawValue ?? ContentsSidebarSide.right.rawValue
            self.uiLanguage = AppearancePreference.validatedUILanguage(dict["uiLanguage"] as? String)
        }

        /// Builds an immutable rendering preference snapshot purely from a non-migrating read-only
        /// disk read WITHOUT initializing `AppearancePreference.shared`, creating directories, or
        /// running App Group migration (H8-08). Uses the exact same pure defaults and validation
        /// helpers as `AppearancePreference` so fresh CLI and interactive renders always match (Q9-26, H9-40).
        static func readOnly(from fileURL: URL? = nil, fontSizeOverride: Double? = nil) -> RenderingPreferences {
            let dict = SharedPreferenceStore.readOnlySnapshot(from: fileURL)
            let effectiveFont = fontSizeOverride ?? AppearancePreference.validatedBaseFontSize(dict["baseFontSize"])
            let highlight = AppearancePreference.validatedCodeHighlightTheme(dict["codeHighlightTheme"])
            let enableMermaid = AppearancePreference.validatedBool(dict["enableMermaid"], defaultValue: true)
            let enableKatex = AppearancePreference.validatedBool(dict["enableKatex"], defaultValue: true)
            let enableEmoji = AppearancePreference.validatedBool(dict["enableEmoji"], defaultValue: true)
            let enableTypst = AppearancePreference.validatedBool(dict["enableTypst"], defaultValue: true)
            let collapseBlockquotes = AppearancePreference.validatedBool(dict["collapseBlockquotesByDefault"], defaultValue: false)
            let showLineNumbers = AppearancePreference.validatedBool(dict["showLineNumbers"], defaultValue: false)
            let showCopyButtons = AppearancePreference.validatedBool(dict["showCopyButtons"], defaultValue: true)
            let defaultCopyFormat = DefaultCopyFormat(rawValue: (dict["defaultCopyFormat"] as? String) ?? "")?.rawValue ?? DefaultCopyFormat.richText.rawValue
            let contentsSide = ContentsSidebarSide(rawValue: (dict["contentsSide"] as? String) ?? "")?.rawValue ?? ContentsSidebarSide.right.rawValue
            let uiLanguage = AppearancePreference.validatedUILanguage(dict["uiLanguage"] as? String)
            return RenderingPreferences(
                fontSize: effectiveFont,
                codeHighlightTheme: highlight,
                enableMermaid: enableMermaid,
                enableKatex: enableKatex,
                enableEmoji: enableEmoji,
                enableTypst: enableTypst,
                collapseBlockquotesByDefault: collapseBlockquotes,
                showLineNumbers: showLineNumbers,
                showCopyButtons: showCopyButtons,
                defaultCopyFormat: defaultCopyFormat,
                contentsSide: contentsSide,
                uiLanguage: uiLanguage
            )
        }

        init(
            fontSize: Double,
            codeHighlightTheme: String,
            enableMermaid: Bool,
            enableKatex: Bool,
            enableEmoji: Bool,
            enableTypst: Bool,
            collapseBlockquotesByDefault: Bool,
            showLineNumbers: Bool,
            showCopyButtons: Bool,
            defaultCopyFormat: String,
            contentsSide: String,
            uiLanguage: String
        ) {
            self.fontSize = fontSize
            self.codeHighlightTheme = codeHighlightTheme
            self.enableMermaid = enableMermaid
            self.enableKatex = enableKatex
            self.enableEmoji = enableEmoji
            self.enableTypst = enableTypst
            self.collapseBlockquotesByDefault = collapseBlockquotesByDefault
            self.showLineNumbers = showLineNumbers
            self.showCopyButtons = showCopyButtons
            self.defaultCopyFormat = defaultCopyFormat
            self.contentsSide = contentsSide
            self.uiLanguage = uiLanguage
        }
    }

    /// Applies user rendering preferences consistently across Host App, QuickLook, and CLI.
    static func applyRenderingPreferences(to options: inout [String: Any],
                                          preferences: RenderingPreferences) {
        options["fontSize"] = preferences.fontSize
        options["codeHighlightTheme"] = preferences.codeHighlightTheme
        options["enableMermaid"] = preferences.enableMermaid
        options["enableKatex"] = preferences.enableKatex
        options["enableEmoji"] = preferences.enableEmoji
        options["enableTypst"] = preferences.enableTypst
        options["collapseBlockquotes"] = preferences.collapseBlockquotesByDefault
        options["showLineNumbers"] = preferences.showLineNumbers
        options["showCopyButtons"] = preferences.showCopyButtons
        options["defaultCopyFormat"] = preferences.defaultCopyFormat
        options["contentsSide"] = preferences.contentsSide
        options["uiLanguage"] = preferences.uiLanguage
    }

    static func applyRenderingPreferences(to options: inout [String: Any],
                                          preference: AppearancePreference = .shared,
                                          fontSizeOverride: Double? = nil) {
        applyRenderingPreferences(to: &options, preferences: RenderingPreferences(from: preference, fontSizeOverride: fontSizeOverride))
    }

    /// Enforces that non-user-click main-frame navigations may only load the bundled renderer scheme.
    static func allowsNonLinkNavigation(url: URL?, isMainFrame: Bool) -> Bool {
        guard isMainFrame else { return true }
        guard let url else { return false }
        return url.scheme == RendererBundleSchemeHandler.scheme || url.absoluteString == "about:blank"
    }

    /// Validates that an export destination is not a directory and does not alias any protected input file.
    static func isProtectedOutputCollision(
        destinationURL: URL,
        protectedInputURLs: [URL],
        protectedInputIdentity: FileIdentity?
    ) -> Bool {
        let destStd = destinationURL.standardizedFileURL.path
        let destResolved = destinationURL.resolvingSymlinksInPath().standardizedFileURL.path
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: destStd, isDirectory: &isDir), isDir.boolValue {
            return true
        }
        if FileManager.default.fileExists(atPath: destResolved, isDirectory: &isDir), isDir.boolValue {
            return true
        }
        for input in protectedInputURLs {
            if destStd == input.standardizedFileURL.path
                || destResolved == input.resolvingSymlinksInPath().standardizedFileURL.path {
                return true
            }
        }
        if let expected = protectedInputIdentity {
            var st = stat()
            let rcStat = destinationURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return stat(p, &st)
            }
            if rcStat == 0 && FileIdentity(st) == expected {
                return true
            }
            var lst = stat()
            let rcLstat = destinationURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.lstat(p, &lst)
            }
            if rcLstat == 0 && FileIdentity(lst) == expected {
                return true
            }
        }
        return false
    }

    /// Exports a `WKWebView` to a multi-page A4 PDF using `NSPrintOperation.runModal(for:delegate:didRun:contextInfo:)`
    /// on the main thread. Calling synchronous `NSPrintOperation.run()` on a `WKWebView` blocks/spins
    /// inside `WKPrintingView`, whereas calling it off the main thread violates AppKit threading rules.
    /// Attaches an in-memory CorePrinting generic printer (`PMCreateGenericPrinter`) so PDF export
    /// succeeds even on Macs with zero configured printers (avoiding `-30872 kPMNoDefaultPrinter`).
    /// Returns a cancellation closure that cleans up any staging PDF file if the caller times out.
    /// Concurrent I/O pool for PDF preflight and destination commits so a stalled destination
    /// volume never blocks unrelated PDF exports to healthy volumes (`DestinationPublicationQueue`
    /// serializes writes targeting the same physical destination) (H8-06, H14-09).
    private static let pdfExportIOQueue = DispatchQueue(
        label: "com.xykong.Markdown.PDFExportIO",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// Exposed internally for verifying concurrency directly on the production PDF I/O queue (B15-48).
    internal static var pdfExportIOQueueForTesting: DispatchQueue { pdfExportIOQueue }
    /// Test hook invoked on `pdfExportIOQueue` before preflight checks (H8-06).
    static var beforePDFExportPreflightHook: (() -> Void)?
    /// Test hook invoked on `pdfExportIOQueue` immediately before probing whether destination exists (cancellable pre-commit phase, H13-08).
    static var beforePDFDestinationProbeHook: (() -> Void)?
    /// Test hook invoked on `pdfExportIOQueue` immediately before attempting destination commit inside PDF export.
    static var beforePDFDestinationCommitHook: (() -> Void)?
    /// Test hook invoked on `pdfExportIOQueue` AFTER claiming `.committing` and immediately before atomic replace/move (H13-08).
    static var beforePDFReplaceItemHook: (() -> Void)?

    @discardableResult
    static func exportPDF(from webView: WKWebView,
                          in window: NSWindow,
                          to destinationURL: URL,
                          paperSize: NSSize = NSSize(width: 595.0, height: 842.0),
                          protectedInputURLs: [URL] = [],
                          protectedInputIdentity: FileIdentity? = nil,
                          arbiter: PDFPublicationArbiter = PDFPublicationArbiter(),
                          destinationTicket: DestinationPublicationQueue.Ticket? = nil,
                          destinationExpectation: DestinationExpectation? = nil,
                          publicationQueue: DestinationPublicationQueue = .shared,
                          replaceConfirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
                          beginCommit: (() -> Bool)? = nil,
                          onRunnerCreated: ((@escaping () -> Void) -> Void)? = nil,
                          onRunnerCreatedWithOutcome: ((@escaping (DestinationPublicationQueue.PublicationOutcome) -> Void) -> Void)? = nil,
                          onRunnerCreatedWithCleanupCompletion: ((@escaping (@escaping () -> Void) -> Void) -> Void)? = nil,
                          onPrintCaptureCompleted: (() -> Void)? = nil,
                          onCommitSettledOffMain: ((Bool) -> Void)? = nil,
                          onCommitResultSettledOffMain: ((PDFPublicationArbiter.TerminalResult) -> Void)? = nil,
                          onPreservedConflict: ((URL, Bool) -> Void)? = nil,
                          onCancelled: (() -> Void)? = nil,
                          completion: @escaping (Bool) -> Void) -> () -> Void {
        dispatchPrecondition(condition: .onQueue(.main))
        let parentDir = destinationURL.deletingLastPathComponent()
        let stagingURL = parentDir
            .appendingPathComponent(".flux-pdf-\(UUID().uuidString).pdf")

        // Q29-01: When neither an explicit ticket nor an explicit expectation was supplied,
        // reserve a real destination ticket AT EXPORT START so a file created while printing
        // cannot be overwritten silently and an existing file requires revision-bound confirmation.
        let effectiveTicket: DestinationPublicationQueue.Ticket?
        if let destinationTicket {
            effectiveTicket = destinationTicket
        } else if destinationExpectation == nil {
            effectiveTicket = publicationQueue.reserveTicket(for: destinationURL)
        } else {
            effectiveTicket = nil
        }

        let runner = PDFPrintOperationRunner(
            stagingURL: stagingURL,
            destinationURL: destinationURL,
            protectedInputURLs: protectedInputURLs,
            protectedInputIdentity: protectedInputIdentity,
            ioQueue: pdfExportIOQueue,
            arbiter: arbiter,
            destinationTicket: effectiveTicket,
            destinationExpectation: destinationExpectation,
            publicationQueue: publicationQueue,
            hostWindow: window,
            replaceConfirmationProvider: replaceConfirmationProvider,
            beginCommit: beginCommit,
            onPrintCaptureCompleted: onPrintCaptureCompleted,
            onCommitSettledOffMain: onCommitSettledOffMain,
            onCommitResultSettledOffMain: onCommitResultSettledOffMain,
            onPreservedConflict: onPreservedConflict,
            onCancelled: onCancelled,
            completion: completion
        )
        let cancelWithOutcome: (DestinationPublicationQueue.PublicationOutcome) -> Void = { outcome in
            runner.cancelAndCleanup(ticketOutcome: outcome)
        }
        let cancelWithCompletion: (@escaping () -> Void) -> Void = { done in
            runner.cancelAndCleanup(ticketOutcome: .cancelled, completion: done)
        }
        let cancel: () -> Void = { cancelWithOutcome(.cancelled) }
        // Register cancellation BEFORE starting async preflight/print so an immediate timeout
        // cannot miss cleanup ownership (H14, H16-10, H18-15).
        onRunnerCreatedWithCleanupCompletion?(cancelWithCompletion)
        onRunnerCreatedWithOutcome?(cancelWithOutcome)
        onRunnerCreated?(cancel)
        guard !arbiter.isCancelled else {
            cancel()
            return cancel
        }

        let preflightHook = beforePDFExportPreflightHook
        pdfExportIOQueue.async { [weak webView, weak window] in
            preflightHook?()
            guard !arbiter.isCancelled else {
                runner.releaseDestinationTicketIfUnused()
                return
            }
            let resolvedIdentity = protectedInputIdentity
                ?? protectedInputURLs.compactMap { BoundedFileReader.revision(at: $0)?.identity }.first
            runner.updateProtectedInputIdentity(resolvedIdentity)
            let isCollision = isProtectedOutputCollision(
                destinationURL: destinationURL,
                protectedInputURLs: protectedInputURLs,
                protectedInputIdentity: resolvedIdentity
            )
            var isDir: ObjCBool = false
            let parentWritable = !isCollision
                && FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDir)
                && isDir.boolValue
                && FileManager.default.isWritableFile(atPath: parentDir.path)

            DispatchQueue.main.async {
                guard !arbiter.isCancelled else {
                    runner.cancelAndCleanup()
                    return
                }
                guard parentWritable, let webView, let window, webView.window === window else {
                    // Preflight failure after user confirmed a PDF destination must report `.failed`
                    // to DestinationPublicationQueue rather than silent `.cancelled` so quit warns (Q15-02).
                    runner.releaseDestinationTicketIfUnused(outcome: .failed)
                    if arbiter.tryCancelBeforeCommit() {
                        completion(false)
                    }
                    return
                }

                // Build a fresh NSPrintInfo — do NOT use NSPrintInfo.shared to avoid the
                // no-printer imageable-area scaling bug.
                let printInfo = NSPrintInfo(dictionary: [
                    .jobDisposition: NSPrintInfo.JobDisposition.save,
                    .jobSavingURL: stagingURL,
                ])
                printInfo.paperSize = paperSize
                printInfo.horizontalPagination = .fit
                printInfo.verticalPagination = .automatic
                printInfo.topMargin    = 0
                printInfo.bottomMargin = 0
                printInfo.leftMargin   = 0
                printInfo.rightMargin  = 0
                printInfo.isHorizontallyCentered = false
                printInfo.isVerticallyCentered   = false

                let session = PMPrintSession(printInfo.pmPrintSession())
                let settings = PMPrintSettings(printInfo.pmPrintSettings())
                var genericPrinter: PMPrinter?
                if PMCreateGenericPrinter(&genericPrinter) == noErr, let printer = genericPrinter {
                    _ = PMSessionSetCurrentPMPrinter(session, printer)
                    _ = PMRelease(PMObject(printer))
                }
                _ = PMSessionSetDestination(
                    session,
                    settings,
                    PMDestinationType(kPMDestinationFile),
                    kPMDocumentFormatPDF as CFString,
                    stagingURL as CFURL
                )
                printInfo.updateFromPMPrintSettings()

                let printOperation = webView.printOperation(with: printInfo)
                printOperation.showsPrintPanel    = false
                printOperation.showsProgressPanel = false
                printOperation.view?.frame = NSRect(origin: .zero, size: paperSize)

                runner.start(printOperation, for: window)
            }
        }
        return cancel
    }
}

/// Shared terminal-state transition arbiter for atomic destination commit vs timeout/cancellation.
final class PDFPublicationArbiter {
    /// R43 F-01: Preserved displaced-file details recorded atomically alongside a failed commit
    /// so external deadlines competing with main-queue delivery never lose recovery access.
    struct PreservedConflict: Equatable, Sendable {
        let url: URL
        let isHidden: Bool
    }

    struct TerminalResult: Equatable, Sendable {
        let succeeded: Bool
        let preservedConflict: PreservedConflict?
    }

    enum State: Equatable {
        case running
        case committing
        case completed(Bool)
        case cancelledByRunner
        case cancelled
    }

    private let lock = NSLock()
    private(set) var state: State = .running
    private var terminalPreservedConflict: PreservedConflict?

    /// Attempts to claim exclusive ownership for destination commit. Returns false if already cancelled/finished.
    func tryBeginCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .running else { return false }
        state = .committing
        return true
    }

    /// Marks a claimed commit as finished with its actual outcome and optional preserved conflict.
    func finishCommit(succeeded: Bool, preservedConflict: PreservedConflict? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .committing else { return false }
        terminalPreservedConflict = succeeded ? nil : preservedConflict
        state = .completed(succeeded)
        return true
    }

    /// Attempts to cancel before commit begins. Returns false if commit has already started or completed.
    /// Also succeeds if the runner already marked pre-commit failure (`.cancelledByRunner`) and stalled
    /// during staging cleanup so an outer watchdog can still finalize and exit cleanly (H10-11).
    func tryCancelBeforeCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .running, .cancelledByRunner:
            state = .cancelled
            return true
        case .committing, .completed, .cancelled:
            return false
        }
    }

    /// Marks pre-commit runner failure (failed print / protected output collision) without blocking
    /// an external watchdog from finalizing if staging cleanup stalls on a disconnected volume (H10-11).
    func tryMarkRunnerPreCommitFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .running else { return false }
        state = .cancelledByRunner
        return true
    }

    /// Atomically claims terminal main-queue delivery from `.cancelledByRunner` so a late runner
    /// failure or user-cancel callback can NEVER fire after `resolveExternalInterrupt()` already
    /// transitioned the arbiter to `.cancelled` (Q29-25).
    func tryClaimRunnerPreCommitDelivery() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .cancelledByRunner else { return false }
        state = .completed(false)
        return true
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .running, .committing, .cancelledByRunner: return false
        case .completed, .cancelled: return true
        }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .cancelled, .cancelledByRunner: return true
        case .running, .committing, .completed: return false
        }
    }

    /// Resolution for an external timeout, signal, or teardown competing with PDF commit (H12-06).
    enum ExternalInterruptResolution: Equatable {
        case cancelledBeforeCommit
        case commitInProgress
        case alreadyCompleted(Bool)
        case alreadyCancelled
    }

    /// R43 F-01: Full-result counterpart to `ExternalInterruptResolution` preserving any
    /// displaced-file conflict metadata stored when the commit settled.
    enum ExternalInterruptOutcome: Equatable {
        case cancelledBeforeCommit
        case commitInProgress
        case alreadyCompleted(TerminalResult)
        case alreadyCancelled
    }

    /// Atomically arbitrates an external timeout/signal against the commit state machine, exposing
    /// an already-completed commit outcome even when the main thread is blocked while preserving
    /// mutual exclusion during an active `.committing` file rename (H12-06).
    func resolveExternalInterrupt() -> ExternalInterruptResolution {
        switch resolveExternalInterruptWithResult() {
        case .cancelledBeforeCommit: return .cancelledBeforeCommit
        case .commitInProgress: return .commitInProgress
        case .alreadyCompleted(let result): return .alreadyCompleted(result.succeeded)
        case .alreadyCancelled: return .alreadyCancelled
        }
    }

    /// Atomically arbitrates an external timeout/signal and returns the full `TerminalResult`,
    /// including any preserved displaced-file conflict URL/visibility (R43 F-01).
    func resolveExternalInterruptWithResult() -> ExternalInterruptOutcome {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .running, .cancelledByRunner:
            state = .cancelled
            return .cancelledBeforeCommit
        case .committing:
            return .commitInProgress
        case .completed(let succeeded):
            return .alreadyCompleted(TerminalResult(succeeded: succeeded, preservedConflict: terminalPreservedConflict))
        case .cancelled:
            return .alreadyCancelled
        }
    }

    /// Exposes a settled commit outcome under the arbiter lock without mutating state (H12-06).
    var completedOutcome: Bool? {
        lock.lock()
        defer { lock.unlock() }
        if case .completed(let succeeded) = state { return succeeded }
        return nil
    }

    /// Exposes the full settled commit result (including optional preserved conflict) under the arbiter lock (R43 F-01).
    var completedResult: TerminalResult? {
        lock.lock()
        defer { lock.unlock() }
        if case .completed(let succeeded) = state {
            return TerminalResult(succeeded: succeeded, preservedConflict: terminalPreservedConflict)
        }
        return nil
    }

    var completedPreservedConflict: PreservedConflict? {
        completedResult?.preservedConflict
    }

    var isExternallyCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .cancelled
    }
}

final class PDFPrintOperationRunner: NSObject {
    private static var activeRunners: Set<PDFPrintOperationRunner> = []
    private let arbiter: PDFPublicationArbiter
    private let stagingURL: URL
    private let destinationURL: URL
    private let protectedInputURLs: [URL]
    private let identityLock = NSLock()
    private var protectedInputIdentity: FileIdentity?
    private var stagingStarted = false
    private let ioQueue: DispatchQueue
    private let destinationTicket: DestinationPublicationQueue.Ticket?
    private let destinationExpectation: DestinationExpectation?
    private let publicationQueue: DestinationPublicationQueue
    private weak var hostWindow: NSWindow?
    private let replaceConfirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    private var ticketConsumedOrCancelled = false
    private let beginCommit: (() -> Bool)?
    private let onPrintCaptureCompleted: (() -> Void)?
    private let onCommitSettledOffMain: ((Bool) -> Void)?
    private let onCommitResultSettledOffMain: ((PDFPublicationArbiter.TerminalResult) -> Void)?
    private let onPreservedConflict: ((URL, Bool) -> Void)?
    private let onCancelled: (() -> Void)?
    private let completion: (Bool) -> Void
    /// Bounded wait for failed-commit staging removal before firing terminal CLI callbacks (H14-08).
    static var stagingCleanupWaitTimeoutForTesting: TimeInterval?
    /// Test hook invoked right after `arbiter.finishCommit` and BEFORE scheduling main-queue
    /// delivery so deadline races between arbiter completion and main delivery are deterministic (R43 F-01).
    static var beforeMainDeliveryAfterFinishCommitHookForTesting: (() -> Void)?

    init(
        stagingURL: URL,
        destinationURL: URL,
        protectedInputURLs: [URL],
        protectedInputIdentity: FileIdentity?,
        ioQueue: DispatchQueue,
        arbiter: PDFPublicationArbiter,
        destinationTicket: DestinationPublicationQueue.Ticket? = nil,
        destinationExpectation: DestinationExpectation? = nil,
        publicationQueue: DestinationPublicationQueue = .shared,
        hostWindow: NSWindow? = nil,
        replaceConfirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil,
        beginCommit: (() -> Bool)?,
        onPrintCaptureCompleted: (() -> Void)? = nil,
        onCommitSettledOffMain: ((Bool) -> Void)? = nil,
        onCommitResultSettledOffMain: ((PDFPublicationArbiter.TerminalResult) -> Void)? = nil,
        onPreservedConflict: ((URL, Bool) -> Void)? = nil,
        onCancelled: (() -> Void)? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        self.stagingURL = stagingURL
        self.destinationURL = destinationURL
        self.protectedInputURLs = protectedInputURLs
        self.protectedInputIdentity = protectedInputIdentity
        self.ioQueue = ioQueue
        self.arbiter = arbiter
        self.destinationTicket = destinationTicket
        self.destinationExpectation = destinationExpectation
        self.publicationQueue = publicationQueue
        self.hostWindow = hostWindow
        self.replaceConfirmationProvider = replaceConfirmationProvider
        self.beginCommit = beginCommit
        self.onPrintCaptureCompleted = onPrintCaptureCompleted
        self.onCommitSettledOffMain = onCommitSettledOffMain
        self.onCommitResultSettledOffMain = onCommitResultSettledOffMain
        self.onPreservedConflict = onPreservedConflict
        self.onCancelled = onCancelled
        self.completion = completion
    }

    /// F-03: Cancels any open revision-bound Replace sheet and unblocks the destination queue
    /// immediately when the export watchdog or caller cancels this runner.
    private let replaceConfirmationCancellation = DestinationPublicationQueue.ConfirmationCancellationToken()

    private func claimDestinationTicket() -> DestinationPublicationQueue.Ticket? {
        identityLock.lock()
        defer { identityLock.unlock() }
        guard !ticketConsumedOrCancelled, let ticket = destinationTicket else { return nil }
        ticketConsumedOrCancelled = true
        return ticket
    }

    func releaseDestinationTicketIfUnused(outcome: DestinationPublicationQueue.PublicationOutcome = .cancelled) {
        if let ticket = claimDestinationTicket() {
            publicationQueue.cancelTicket(ticket, outcome: outcome)
        }
    }

    func updateProtectedInputIdentity(_ identity: FileIdentity?) {
        identityLock.lock()
        protectedInputIdentity = identity
        identityLock.unlock()
    }

    private func currentProtectedInputIdentity() -> FileIdentity? {
        identityLock.lock()
        defer { identityLock.unlock() }
        return protectedInputIdentity
    }

    func start(_ printOperation: NSPrintOperation, for window: NSWindow) {
        dispatchPrecondition(condition: .onQueue(.main))
        identityLock.lock()
        stagingStarted = true
        identityLock.unlock()
        Self.activeRunners.insert(self)
        printOperation.runModal(
            for: window,
            delegate: self,
            didRun: #selector(printOperationDidRun(_:success:contextInfo:)),
            contextInfo: nil
        )
    }

    /// Dedicated concurrent cleanup queue so deleting an orphaned PDF staging file on a stalled
    /// volume never blocks the main UI thread or healthy exports on `pdfExportIOQueue` (Q13-12 / H13-09).
    private static let pdfStagingCleanupQueue = DispatchQueue(
        label: "com.xykong.Markdown.PDFStagingCleanup",
        qos: .utility,
        attributes: .concurrent
    )
    /// Test hook for verifying asynchronous off-main staging removal during PDF cancellation (Q13-12).
    static var removeStagingItemForTesting: ((URL) -> Void)?

    func cancelAndCleanup(
        ticketOutcome: DestinationPublicationQueue.PublicationOutcome = .cancelled,
        completion: (() -> Void)? = nil
    ) {
        // Claim cancellation, abort any open Replace confirmation sheet so the destination queue
        // unblocks immediately (F-03), and release the unused destination ticket synchronously with
        // the exact caller outcome (`.failed` on timeout vs `.cancelled` on ordinary cancel), then
        // dispatch staging file deletion off main and signal `completion` AFTER removal finishes (H14, H9-18, Q13-12, H13-09, H16-10, H18-15).
        replaceConfirmationCancellation.cancel()
        releaseDestinationTicketIfUnused(outcome: ticketOutcome)
        guard arbiter.tryCancelBeforeCommit() || arbiter.isCancelled else {
            completion?()
            return
        }
        identityLock.lock()
        let hadStaging = stagingStarted
        identityLock.unlock()
        if hadStaging {
            let staging = stagingURL
            let remover = Self.removeStagingItemForTesting
            Self.pdfStagingCleanupQueue.async {
                if let remover {
                    remover(staging)
                } else {
                    try? FileManager.default.removeItem(at: staging)
                }
                completion?()
            }
        } else {
            completion?()
        }
    }

    @objc internal func printOperationDidRun(_ printOperation: NSPrintOperation,
                                            success: Bool,
                                            contextInfo: UnsafeMutableRawPointer?) {
        let staging = stagingURL
        let destination = destinationURL
        let protectedURLs = protectedInputURLs
        let protectedIdentity = currentProtectedInputIdentity()
        let beginCommit = self.beginCommit
        let callback = completion
        let probeHook = WebRendererHost.beforePDFDestinationProbeHook
        let commitHook = WebRendererHost.beforePDFDestinationCommitHook
        let replaceHook = WebRendererHost.beforePDFReplaceItemHook
        DispatchQueue.main.async {
            Self.activeRunners.remove(self)
            // NSPrintOperation has finished capturing the WebView into the immutable staging file:
            // release the host WebView immediately so rendering never stalls behind destination I/O (H14-09).
            self.onPrintCaptureCompleted?()

            let runCommitBody: (
                _ isSuperseded: @escaping () -> Bool,
                _ ticketExpectation: DestinationExpectation?,
                _ selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
                _ done: @escaping (DestinationPublicationQueue.PublicationOutcome, BoundedFileReader.FileRevisionSnapshot?) -> Void
            ) -> Void = { isSuperseded, ticketExpectation, selfPublishedRevision, done in
                let fm = FileManager.default
                func removeStagingFileBounded(wait: Bool) {
                    let remover = Self.removeStagingItemForTesting
                    let cleanupDone = wait ? DispatchSemaphore(value: 0) : nil
                    Self.pdfStagingCleanupQueue.async {
                        if let remover {
                            remover(staging)
                        } else {
                            try? FileManager.default.removeItem(at: staging)
                        }
                        cleanupDone?.signal()
                    }
                    if let cleanupDone {
                        let waitSecs = max(0.05, Self.stagingCleanupWaitTimeoutForTesting ?? 0.5)
                        _ = cleanupDone.wait(timeout: .now() + waitSecs)
                    }
                }
                var settledOutcome: DestinationPublicationQueue.PublicationOutcome = .cancelled
                var publishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil
                defer {
                    done(settledOutcome, publishedRevision)
                }
                guard !self.arbiter.isCancelled else {
                    settledOutcome = .cancelled
                    removeStagingFileBounded(wait: false)
                    return
                }

                let attrs = try? fm.attributesOfItem(atPath: staging.path)
                let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                guard success && fileSize > 0 else {
                    settledOutcome = .failed
                    if self.arbiter.tryMarkRunnerPreCommitFailure() {
                        removeStagingFileBounded(wait: true)
                        guard !self.arbiter.isExternallyCancelled else { return }
                        DispatchQueue.main.async {
                            guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                            callback(false)
                        }
                    }
                    return
                }
                // Q29-24: A capture-timed-out destination ticket is strictly terminal; never let
                // an explicit expectation such as `.mustNotExist` override it or publish afterward.
                if ticketExpectation == .captureTimedOut {
                    settledOutcome = .failed
                    if self.arbiter.tryMarkRunnerPreCommitFailure() {
                        removeStagingFileBounded(wait: true)
                        guard !self.arbiter.isExternallyCancelled else { return }
                        DispatchQueue.main.async {
                            guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                            callback(false)
                        }
                    }
                    return
                }
                // Re-verify destination is not a directory or a protected input file right before replacing.
                guard !WebRendererHost.isProtectedOutputCollision(
                    destinationURL: destination,
                    protectedInputURLs: protectedURLs,
                    protectedInputIdentity: protectedIdentity
                ) else {
                    settledOutcome = .failed
                    if self.arbiter.tryMarkRunnerPreCommitFailure() {
                        removeStagingFileBounded(wait: true)
                        guard !self.arbiter.isExternallyCancelled else { return }
                        DispatchQueue.main.async {
                            guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                            callback(false)
                        }
                    }
                    return
                }

                // Run cancellable destination existence probe BEFORE claiming `.committing` so a
                // stalled probe on a slow volume remains bounded by CLI deadlines and signals (H13-08).
                probeHook?()
                guard !self.arbiter.isCancelled else {
                    settledOutcome = .cancelled
                    removeStagingFileBounded(wait: false)
                    return
                }
                // Bind destination absence or confirmed identity before committing so an unrelated
                // file appearing or changing after probe/confirmation is never silently overwritten (Q22-01, Q28-02, H28-04, Q29-01).
                let rawProbedExpectation = DestinationExpectation.capture(at: destination)
                let probedExpectation: DestinationExpectation
                if case .replaceExisting(let observed) = rawProbedExpectation {
                    probedExpectation = .unconfirmedExisting(observed)
                } else {
                    probedExpectation = rawProbedExpectation
                }
                let candidateExpectation: DestinationExpectation
                if let explicit = self.destinationExpectation, explicit != .allowOverwrite {
                    candidateExpectation = explicit
                } else if let ticketExp = ticketExpectation, ticketExp != .allowOverwrite {
                    candidateExpectation = ticketExp
                } else if self.destinationExpectation == .allowOverwrite {
                    candidateExpectation = .allowOverwrite
                } else {
                    candidateExpectation = probedExpectation
                }
                guard !self.arbiter.isCancelled else {
                    settledOutcome = .cancelled
                    removeStagingFileBounded(wait: false)
                    return
                }
                // Q30-13: Check supersession BEFORE prompting for existing-destination replacement
                // confirmation and clean up staging before signaling completion!
                if isSuperseded() {
                    settledOutcome = .superseded
                    removeStagingFileBounded(wait: true)
                    if self.arbiter.tryMarkRunnerPreCommitFailure() {
                        guard !self.arbiter.isExternallyCancelled else { return }
                        DispatchQueue.main.async {
                            guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                            callback(false)
                        }
                    }
                    return
                }
                // Resolve `.unconfirmedExisting(observed)` through shared revision-bound replacement
                // confirmation BEFORE claiming `.committing`, keeping user cancel distinct from failure (Q28-02, H28-04).
                let effectiveExpectation: DestinationExpectation
                if case .unconfirmedExisting = candidateExpectation {
                    let resolved = self.publicationQueue.resolveEffectiveExpectationOffMain(
                        targetURL: destination,
                        expectation: candidateExpectation,
                        selfPublishedRevision: selfPublishedRevision,
                        hostWindow: self.hostWindow,
                        confirmationProvider: self.replaceConfirmationProvider,
                        cancellationToken: self.replaceConfirmationCancellation
                    )
                    switch resolved {
                    case .success(let confirmed):
                        effectiveExpectation = confirmed
                    case .failure(let resolveError):
                        let isUserCancelled = (resolveError as? CocoaError)?.code == .userCancelled
                        settledOutcome = isUserCancelled ? .cancelled : .failed
                        removeStagingFileBounded(wait: true)
                        if self.arbiter.tryMarkRunnerPreCommitFailure() {
                            guard !self.arbiter.isExternallyCancelled else { return }
                            if isUserCancelled, let cancelHandler = self.onCancelled {
                                DispatchQueue.main.async {
                                    guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                                    cancelHandler()
                                }
                            } else {
                                DispatchQueue.main.async {
                                    guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                                    callback(false)
                                }
                            }
                        }
                        return
                    }
                } else {
                    effectiveExpectation = candidateExpectation
                }
                guard !self.arbiter.isCancelled else {
                    settledOutcome = .cancelled
                    removeStagingFileBounded(wait: false)
                    return
                }

                commitHook?()
                // Reject tickets superseded by a newer confirmed export to the same destination (H11-03).
                // R43 F-07: Wait boundedly for staging cleanup BEFORE releasing the destination queue
                // (matching the pre-confirmation and post-commit checks) so app-quit flush cannot
                // observe `drained = true` while this superseded export's hidden staging PDF remains.
                if isSuperseded() {
                    settledOutcome = .superseded
                    removeStagingFileBounded(wait: true)
                    if self.arbiter.tryMarkRunnerPreCommitFailure() {
                        guard !self.arbiter.isExternallyCancelled else { return }
                        DispatchQueue.main.async {
                            guard self.arbiter.tryClaimRunnerPreCommitDelivery() else { return }
                            callback(false)
                        }
                    }
                    return
                }
                // Narrow `.committing` strictly to the final atomic publication step (H13-08).
                guard self.arbiter.tryBeginCommit() else {
                    settledOutcome = .cancelled
                    removeStagingFileBounded(wait: false)
                    return
                }
                if isSuperseded() || (beginCommit != nil && beginCommit?() == false) {
                    settledOutcome = isSuperseded() ? .superseded : .failed
                    removeStagingFileBounded(wait: true)
                    let rejectedResult = PDFPublicationArbiter.TerminalResult(succeeded: false, preservedConflict: nil)
                    _ = self.arbiter.finishCommit(succeeded: false, preservedConflict: nil)
                    self.onCommitResultSettledOffMain?(rejectedResult)
                    self.onCommitSettledOffMain?(false)
                    // Always deliver a single terminal callback when commit is rejected (H11-03).
                    DispatchQueue.main.async { callback(false) }
                    return
                }

                replaceHook?()
                let committed: Bool
                var preserveStagingOnError = false
                var preservedConflict: (url: URL, isHidden: Bool)? = nil
                // Revalidate protected input collisions immediately prior to atomic publication so
                // a protected source moved onto the destination after preflight is never lost (Q22-01).
                if WebRendererHost.isProtectedOutputCollision(
                    destinationURL: destination,
                    protectedInputURLs: protectedURLs,
                    protectedInputIdentity: protectedIdentity
                ) {
                    committed = false
                } else {
                    do {
                        publishedRevision = try PrivateFileWriter.publishStagingFile(
                            at: staging,
                            to: destination,
                            expectation: effectiveExpectation,
                            selfPublishedRevision: selfPublishedRevision,
                            useReplaceItemAtForExisting: true,
                            preserveStagingOnError: &preserveStagingOnError
                        )
                        committed = true
                    } catch let pubErr as DestinationPublicationError {
                        if let preservedURL = pubErr.preservedConflictFileURL {
                            preservedConflict = (preservedURL, pubErr.isPreservedConflictHidden)
                        }
                        committed = false
                    } catch {
                        committed = false
                    }
                }
                settledOutcome = committed ? .succeeded : .failed
                // Clean up failed staging file BEFORE firing terminal off-main CLI callbacks so
                // `exit(1)` never leaves hidden `.flux-pdf-*` remnants in the destination directory,
                // while preserving `staging` untouched whenever `preserveStagingOnError` reports
                // that a displaced concurrent save could not be swapped back or moved safely (H13-08, H14-08, Q22-01, QS-01).
                if !committed && !preserveStagingOnError {
                    removeStagingFileBounded(wait: true)
                }
                let conflictValue = preservedConflict.map {
                    PDFPublicationArbiter.PreservedConflict(url: $0.url, isHidden: $0.isHidden)
                }
                let terminalResult = PDFPublicationArbiter.TerminalResult(
                    succeeded: committed,
                    preservedConflict: committed ? nil : conflictValue
                )
                _ = self.arbiter.finishCommit(succeeded: committed, preservedConflict: conflictValue)
                self.onCommitResultSettledOffMain?(terminalResult)
                self.onCommitSettledOffMain?(committed)
                Self.beforeMainDeliveryAfterFinishCommitHookForTesting?()
                DispatchQueue.main.async {
                    if let preservedConflict {
                        self.onPreservedConflict?(preservedConflict.url, preservedConflict.isHidden)
                    }
                    callback(committed)
                }
            }

            if let ticket = self.claimDestinationTicket() {
                self.publicationQueue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: destination) { isSuperseded, expectation, selfPubRev, done in
                    self.ioQueue.async {
                        runCommitBody(isSuperseded, expectation, selfPubRev, done)
                    }
                }
            } else {
                self.ioQueue.async {
                    runCommitBody({ false }, nil, nil, { _, _ in })
                }
            }
        }
    }
}
