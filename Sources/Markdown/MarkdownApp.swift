import SwiftUI
import AppKit
import Sparkle
import os.log

class AppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "App")
    static var isRegisterOnlyLaunch = false
    /// Test-injectable factory so tests can verify `--register-only` creates zero Sparkle updaters (H7-21).
    static var updaterFactoryForTesting: (() -> AppUpdaterController)?
    private var _updaterController: AppUpdaterController?

    /// Constructed lazily ONLY on the normal GUI path so `--register-only` never starts Sparkle (H7-21).
    var updaterController: AppUpdaterController? {
        guard !Self.isRegisterOnlyLaunch else { return nil }
        if _updaterController == nil {
            _updaterController = Self.updaterFactoryForTesting?() ?? AppUpdaterController()
        }
        return _updaterController
    }

    private var launchWelcomeWindow: NSWindowController?

    func applicationWillUpdate(_ notification: Notification) {
        DocumentMenuPolicy.reconcile(NSApp.mainMenu)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppearancePreference.shared.observePreferenceChanges()
        FeedbackFollowUpController.shared.refresh()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Install notification delegate synchronously before launch events arrive so clicking a
        // reply notification during startup is queued instead of silently consumed (H9-29).
        if !Self.isRegisterOnlyLaunch {
            MainActor.assumeIsolated {
                FeedbackFollowUpController.shared.installNotificationDelegateIfNeeded()
            }
        }
        // Register before launch events are delivered, including a URL that
        // starts the application rather than targeting an existing process.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Dispatch explicit `--register-only` launches before restoring pending feedback windows or history.
        if Self.isRegisterOnlyLaunch {
            NSApplication.shared.terminate(nil)
            return
        }

        _ = updaterController
        TabMRUController.shared.start()
        DocumentMenuPolicy.startObserving()
        ErrorFeedback.supplementProvider = { incident, completion in
            DispatchQueue.global(qos: .utility).async {
                let summary = QuickLookRegistration.diagnosticSummary()
                var fields: [String: String] = [:]
                for line in summary.components(separatedBy: "\n") where line.hasPrefix("- ") {
                    let parts = line.dropFirst(2).components(separatedBy: ": ")
                    if parts.count == 2 { fields[parts[0]] = parts[1] }
                }
                var enriched = incident
                enriched.quickLookCheck = IncidentQuickLookCheck(date: Date(), fields: IncidentQuickLookCheck.sanitize(fields))
                completion(enriched)
            }
        }
        ErrorFeedback.materialPresenter = { FeedbackMaterialWindow.show($0) }
        ErrorFeedback.reportPrepared = { incident in
            Task { @MainActor in FeedbackFollowUpController.shared.register(incident) }
        }
        ErrorFeedback.showFollowUp = {
            Task { @MainActor in FeedbackFollowUpController.shared.show() }
        }
        ErrorFeedback.followRepliesEnabled = { UserDefaults.standard.bool(forKey: "feedback.followReplies") }
        ErrorFeedback.setFollowReplies = { enabled in
            Task { @MainActor in FeedbackFollowUpController.shared.enable(enabled) }
        }
        Task { @MainActor in FeedbackFollowUpController.shared.start() }
        ErrorFeedback.restorePendingUploads()
        _ = StarReminderStore.shared
        NotificationCenter.default.addObserver(forName: Notification.Name("FluxMarkdown.TestQuickLook"), object: nil, queue: .main) { _ in
            QuickLookSelfTest.shared.show()
        }
        os_log("Sparkle updater controller initialized", log: AppDelegate.logger, type: .info)

        RecentDocumentHistory.shared.migrate(NSDocumentController.shared.recentDocumentURLs)
        UpdateRestorationManager.shared.restoreLastOpenedFile()
        showWelcomeIfRestorationWasSkipped()
    }

    private func showWelcomeIfRestorationWasSkipped() {
        guard !LaunchDocumentRestoration.isEnabled(in: .standard) else { return }

        // In a Resume launch, SwiftUI on some macOS versions doesn't create its
        // WindowGroup when AppKit declines the saved window. Let SwiftUI and any
        // explicit open event run first, then supply the same welcome view if needed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self,
                  !LaunchDocumentRestoration.isEnabled(in: .standard),
                  NSDocumentController.shared.documents.isEmpty,
                  !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "FluxMarkdown"
            window.isRestorable = false
            window.contentViewController = NSHostingController(rootView: WelcomeView())
            window.center()
            let controller = NSWindowController(window: window)
            self.launchWelcomeWindow = controller
            controller.showWindow(nil)
        }
    }

    @objc func handleURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlString) else {
            os_log("Invalid URL event received", log: AppDelegate.logger, type: .error)
            return
        }

        if PromotionAttributionController.shared.receive(url) { return }
        if ErrorFeedback.receive(url) { return }

        guard let request = DocumentOpenRequest(url: url) else { return }
        os_log("Document URL request received; position=%{public}@ placement=%{public}d", type: .info,
               request.position == nil ? "none" : "explicit", request.windowPlacement == nil ? 0 : 1)
        DocumentOpenSupport.resolveForOpeningAsync(request.fileURL) { result in
            switch result {
            case .failure(let error):
                DocumentOpenSupport.captureOpenFailureAsync(error, for: request.fileURL) { incident in
                    let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: request.fileURL) {
                        NSDocumentController.shared.openDocument(nil)
                    }
                    ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                }
            case .success(let resolvedURL):
                let canonicalPath = resolvedURL.path
                let id = request.position.map { DocumentPositionStore.shared.set($0, for: resolvedURL, canonicalPath: canonicalPath) }
                let searchID = request.wantsSearch ? DocumentPositionStore.searchRequests.set(.search, for: resolvedURL, canonicalPath: canonicalPath) : nil
                let placementID = request.windowPlacement.map { DocumentWindowPlacementStore.shared.set($0, for: resolvedURL, canonicalPath: canonicalPath) }
                NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { document, alreadyOpen, error in
                    DispatchQueue.main.async {
                        if let error {
                            if let id { DocumentPositionStore.shared.discard(for: resolvedURL, id: id, canonicalPath: canonicalPath) }
                            if let searchID { DocumentPositionStore.searchRequests.discard(for: resolvedURL, id: searchID, canonicalPath: canonicalPath) }
                            if let placementID { DocumentWindowPlacementStore.shared.discard(for: resolvedURL, id: placementID, canonicalPath: canonicalPath) }
                            DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) {
                                    NSDocumentController.shared.openDocument(nil)
                                }
                                ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                            }
                            return
                        }
                        if alreadyOpen, let window = document?.windowControllers.first?.window {
                            WindowAccessor.applyPendingSearchPlacement(to: window, for: resolvedURL, canonicalPath: canonicalPath)
                        }
                        NotificationCenter.default.post(
                            name: DocumentPositionStore.notification,
                            object: resolvedURL,
                            userInfo: ["canonicalPath": canonicalPath]
                        )
                    }
                }
            }
        }
    }

    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        // Do NOT record `lastOpenedFile` before opening succeeds; `DocumentPreviewScene.onAppear`
        // persists only confirmed open documents so failed opens never become update-restore targets (H9-15).
        return false
    }

    /// Injectable termination hooks for deterministic testing of bounded async shutdown flushes (H9-16, H9-30).
    static var terminationFlushTimeoutForTesting: TimeInterval?
    static var terminationFailureDeciderForTesting: ((Bool, Bool) -> Bool)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isRegisterOnlyLaunch { return .terminateNow }
        let needsPrefFlush = AppearancePreference.shared.hasPendingSharedPreferenceWrites
        let needsFollowUpFlush = MainActor.assumeIsolated {
            FeedbackFollowUpController.shared.hasPendingTerminationPersistence
        }
        guard needsPrefFlush || needsFollowUpFlush else { return .terminateNow }

        let timeout = Self.terminationFlushTimeoutForTesting ?? 2.5
        let group = DispatchGroup()
        var prefSaved = !needsPrefFlush
        var followUpSaved = !needsFollowUpFlush

        if needsPrefFlush {
            group.enter()
            AppearancePreference.shared.flushSharedPreferencesAsync(timeout: timeout) { ok in
                prefSaved = ok
                group.leave()
            }
        }
        if needsFollowUpFlush {
            group.enter()
            MainActor.assumeIsolated {
                FeedbackFollowUpController.shared.flushPendingPersistenceForTermination(timeout: timeout) { ok in
                    followUpSaved = ok
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            if prefSaved && followUpSaved {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            if let decider = Self.terminationFailureDeciderForTesting {
                sender.reply(toApplicationShouldTerminate: decider(prefSaved, followUpSaved))
                return
            }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Some changes could not be saved before quitting", comment: "Termination flush warning title")
            alert.informativeText = NSLocalizedString("Your latest preference or feedback tracking changes are still waiting to be written to disk. Cancel quitting to keep trying, or quit now without waiting.", comment: "Termination flush warning body")
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel"))
            alert.addButton(withTitle: NSLocalizedString("Quit Anyway", comment: "Quit anyway button"))
            let shouldQuit = (alert.runModal() == .alertSecondButtonReturn)
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Bounded asynchronous persistence now runs in `applicationShouldTerminate(_:)` so quit
        // never deadlocks on an unbounded interprocess `flock` (H9-16, H9-30).
    }
}

private struct DocumentViewModeContext: NSViewRepresentable {
    let isSource: Bool
    let toggle: () -> Void

    final class ContextView: NSView {
        var isSource: Bool = false
        var toggle: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }

        func refresh() {
            guard let window else { return }
            let currentIsSource = isSource
            let currentToggle = toggle
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                DocumentViewModeSelection.shared.register(isSource: currentIsSource, toggle: currentToggle, for: window)
            }
        }
    }

    func makeNSView(context: Context) -> ContextView {
        let view = ContextView()
        view.isSource = isSource
        view.toggle = toggle
        return view
    }

    func updateNSView(_ view: ContextView, context: Context) {
        view.isSource = isSource
        view.toggle = toggle
        view.refresh()
    }
}

private struct ViewModeCommandButton: View {
    @ObservedObject private var selection = DocumentViewModeSelection.shared

    var body: some View {
        Button(action: {
            selection.toggleActiveWindow()
        }) {
            Text(selection.isSourceMode == true
                 ? NSLocalizedString("Show Preview", comment: "Show preview menu item")
                 : NSLocalizedString("Show Source", comment: "Show source menu item"))
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .disabled(selection.isSourceMode == nil)
    }
}

@MainActor
private final class ErrorHistoryMenuState: ObservableObject {
    static let shared = ErrorHistoryMenuState()
    @Published private(set) var hasReviewableIncident: Bool = ErrorFeedback.hasReviewableIncident
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: ErrorFeedback.historyDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hasReviewableIncident = ErrorFeedback.hasReviewableIncident
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

private final class WeakHostWindowBox {
    weak var window: NSWindow?
}

struct MarkdownApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject var preference = AppearancePreference.shared
    @ObservedObject private var readingJourney=ReadingJourneyStore.shared
    @ObservedObject private var feedbackFollowUp = FeedbackFollowUpController.shared
    @ObservedObject private var quickLookSelfTest = QuickLookSelfTest.shared
    @ObservedObject private var errorHistory = ErrorHistoryMenuState.shared

    var body: some Scene {
        WindowGroup {
            WelcomeView()
        }
        .windowStyle(.titleBar)

        DocumentGroup(newDocument: MarkdownDocument()) { file in
            DocumentPreviewScene(file: file, preference: preference)
        }
        .commands {
            DocumentPathCommands()
            RecentDocumentCommands()
            CommandGroup(after: .saveItem) {
                Button(action: {
                    NotificationCenter.default.post(name: .reloadFile, object: nil)
                }) {
                    Text(NSLocalizedString("Reload File", comment: "Reload file menu item"))
                }
                .keyboardShortcut("r", modifiers: [.command])
                Button(action: {
                    NotificationCenter.default.post(name: .openInExternalEditor, object: nil)
                }) {
                    Text(NSLocalizedString("Open in External Editor", comment: "Open in external editor menu item"))
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                Divider()
                Button(action: {
                    NotificationCenter.default.post(name: .exportHTML, object: nil)
                }) {
                    Text(NSLocalizedString("Export as HTML…", comment: "Export HTML menu item"))
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                
                Button(action: {
                    NotificationCenter.default.post(name: .exportPDF, object: nil)
                }) {
                    Text(NSLocalizedString("Export as PDF…", comment: "Export PDF menu item"))
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            
            CommandGroup(after: .appInfo) {
                if let updater = appDelegate.updaterController {
                    CheckForUpdatesView(updaterController: updater)
                }
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button(action: {
                    NotificationCenter.default.post(name: .toggleSearch, object: nil)
                }) {
                    Text(NSLocalizedString("Find...", comment: "Search menu item"))
                }
                .keyboardShortcut("f", modifiers: [.command])
            }

            CommandGroup(replacing: .help) {
                Button(NSLocalizedString("FluxMarkdown Help", comment: "Help menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown/blob/master/docs/user/HELP.md")
                }
                .keyboardShortcut("?", modifiers: [.command])
                
                Divider()
                
                Button(NSLocalizedString("README", comment: "README menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown#readme")
                }
                
                Button(NSLocalizedString("Repair Quick Look…", comment: "QuickLook recovery menu")) {
                    QuickLookRepairController.shared.show()
                }
                Button(NSLocalizedString("Report an Issue", comment: "Report issue menu item")) {
                    FeedbackWindowController.shared.show()
                }
                Button(ErrorFeedback.text("Review Last Error…")) { ErrorFeedback.showLatest() }
                    .disabled(!errorHistory.hasReviewableIncident)
                Button(ErrorFeedback.text("Clear Error History")) { ErrorFeedback.clearHistory() }
                Button(NSLocalizedString("Suggest a Feature…", comment: "Feature feedback menu")) {
                    if !NSWorkspace.shared.open(FeedbackIssueLink.feature) {
                        FeedbackWindowController.shared.showFeatureFallback()
                    }
                }
                
                Divider()
                
                Button(ErrorFeedback.text("My Feedback") + (feedbackFollowUp.unreadCount > 0 ? " (\(feedbackFollowUp.unreadCount))" : "")) { feedbackFollowUp.show() }

                Button(NSLocalizedString("Test Quick Look", comment: "QuickLook self-test")) { quickLookSelfTest.show() }
                    .disabled(quickLookSelfTest.isRunning)

                Button(action: GitHubStar.showRepository) {
                    Label(NSLocalizedString("Star on GitHub", comment: "Support project"), systemImage: "star")
                }

                Button(NSLocalizedString("Release Notes", comment: "Release notes menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown/releases")
                }
            }
            CommandGroup(after: .toolbar) {
                Button(NSLocalizedString("Back",comment:"Reading navigation")){NotificationCenter.default.post(name:Notification.Name("FluxMarkdown.readingBack"),object:nil)}.keyboardShortcut("[").disabled(!readingJourney.canBack)
                Button(NSLocalizedString("Forward",comment:"Reading navigation")){NotificationCenter.default.post(name:Notification.Name("FluxMarkdown.readingForward"),object:nil)}.keyboardShortcut("]").disabled(!readingJourney.canForward)
                Divider()

                ViewModeCommandButton()

                ForEach(NativeMagnifyingWebView.ZoomKeyAction.menuOrder, id: \.self) { action in
                    Button(NSLocalizedString(action.menuTitleKey, comment: "Zoom menu item")) {
                        action.postNotification()
                    }
                    .keyboardShortcut(KeyEquivalent(action.shortcutCharacter), modifiers: .command)
                }

                Divider()

                Menu(NSLocalizedString("Appearance", comment: "Appearance submenu")) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Button(action: {
                            preference.setAppearance(mode, source: .toolbar)
                        }) {
                            HStack {
                                Text(mode.displayName)
                                if preference.currentMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }

        Settings {
            SettingsView()
        }
    }

    private static func openExternalURL(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        if !NSWorkspace.shared.open(url) {
            let incident = ErrorFeedback.capture(.browser)
            ErrorFeedback.present(incident, recoveryTitle: "Copy Link", recovery: {
                SafePasteboard.copyLinkWithAlertFallback(url.absoluteString)
            })
        }
    }
}

private struct DocumentPreviewScene: View {
    let file: FileDocumentConfiguration<MarkdownDocument>
    @ObservedObject var preference: AppearancePreference
    @State private var viewMode: ViewMode = .preview
    @StateObject private var starReminder = StarReminderSession()
    @State private var toolbarToast: ToolbarToastState?
    @State private var nativeToolbarTrailingInset: CGFloat = 10
    @State private var trackedFileURL: URL?
    @State private var hostWindowBox = WeakHostWindowBox()

    private let initialContentSize: CGSize
    private let reloadSuccessToastMessage = NSLocalizedString("Document reloaded", comment: "Reload success toast")
    private let reloadFailureToastMessage = NSLocalizedString("Reload failed", comment: "Reload failure toast")
    private let resetZoomToastMessage = NSLocalizedString("Zoom reset", comment: "Reset zoom toast")

    init(file: FileDocumentConfiguration<MarkdownDocument>, preference: AppearancePreference) {
        self.file = file
        self.preference = preference
        let savedFrame = AppearancePreference.shared.hostWindowFrame
        self.initialContentSize = WindowAccessor.initialDocumentContentSize(savedFrame: savedFrame)
    }

    private var nativeToolbarWidth: Int {
        // 8 buttons (with Reveal in Finder) = 8*30 + 7*8 = 296pt; 7 buttons (unsaved) = 7*30 + 6*8 = 258pt.
        let hasFinderButton = file.fileURL?.isFileURL == true
        let count = hasFinderButton ? 8 : 7
        return count * 30 + (count - 1) * 8
    }

    var body: some View {
        VStack(spacing: 0) {
        ZStack(alignment: .topTrailing) {
            MarkdownWebView(
                content: file.document.effectiveText,
                isTruncated: file.document.effectiveIsTruncated,
                fileURL: file.fileURL,
                appearanceMode: preference.currentMode,
                viewMode: viewMode,
                baseFontSize: preference.baseFontSize,
                enableMermaid: preference.enableMermaid,
                enableKatex: preference.enableKatex,
                enableEmoji: preference.enableEmoji,
                enableTypst: preference.enableTypst,
                codeHighlightTheme: preference.codeHighlightTheme,
                collapseBlockquotesByDefault: preference.collapseBlockquotesByDefault,
                showLineNumbers: preference.showLineNumbers,
                showCopyButtons: preference.showCopyButtons,
                defaultCopyFormat: preference.defaultCopyFormat,
                contentsSide: preference.contentsSide,
                nativeToolbarWidth: nativeToolbarWidth,
                starReminder: starReminder,
                onDiskReload: { text, isTruncated, originalData in
                    file.document.recordDiskReload(text: text, isTruncated: isTruncated, originalData: originalData)
                }
            )

            if let version = DisplayVersion.text(in: .main) {
                Text("v\(version)")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.5))
                    .padding(.top, 48)
                    .padding(.trailing, 72)
            }

            HStack(spacing: 8) {
                if let fileURL = file.fileURL, fileURL.isFileURL {
                    CircularToolbarIconButton(
                        systemName: "folder",
                        foregroundColor: Color(NSColor.labelColor),
                        helpText: NSLocalizedString("Reveal in Finder (⌥⌘R)", comment: "Reveal in Finder tooltip"),
                        appearance: preference.currentMode.nsAppearance
                    ) {
                        DocumentFinderReveal.revealWithFeedback(fileURL)
                    }
                }

                CircularToolbarIconButton(
                    systemName: "arrow.clockwise",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Reload File (⌘R)", comment: "Reload file tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    NotificationCenter.default.post(name: .reloadFile, object: nil)
                }

                CircularToolbarIconButton(
                    systemName: "textformat.size.smaller",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Zoom Out", comment: "Zoom out tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    NativeMagnifyingWebView.ZoomKeyAction.zoomOut.postNotification()
                }

                CircularToolbarIconButton(
                    systemName: "arrow.uturn.backward",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Reset Zoom (⌘0)", comment: "Reset zoom tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    NativeMagnifyingWebView.ZoomKeyAction.reset.postNotification()
                }

                CircularToolbarIconButton(
                    systemName: "textformat.size.larger",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Zoom In", comment: "Zoom in tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    NativeMagnifyingWebView.ZoomKeyAction.zoomIn.postNotification()
                }

                CircularToolbarIconButton(
                    systemName: "questionmark.circle",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Show Help", comment: "Show help tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    NotificationCenter.default.post(name: .toggleHelp, object: nil)
                }

                CircularToolbarIconButton(
                    systemName: viewMode == .source ? "eye.fill" : "doc.text.fill",
                    foregroundColor: viewMode == .source ? .blue : Color(NSColor.labelColor),
                    helpText: viewMode == .source
                        ? NSLocalizedString("Show Preview", comment: "Show preview tooltip")
                        : NSLocalizedString("Show Source", comment: "Show source tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    viewMode = (viewMode == .preview) ? .source : .preview
                }

                CircularToolbarIconButton(
                    systemName: preference.currentMode == .light ? "sun.max.fill" : preference.currentMode == .dark ? "moon.fill" : "circle.lefthalf.filled",
                    foregroundColor: preference.currentMode == .light ? .yellow : Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Toggle Theme (System / Light / Dark)", comment: "Theme toggle tooltip"),
                    appearance: preference.currentMode.nsAppearance
                ) {
                    switch preference.currentMode {
                    case .system: preference.setAppearance(.light, source: .toolbar)
                    case .light:  preference.setAppearance(.dark, source: .toolbar)
                    case .dark:   preference.setAppearance(.system, source: .toolbar)
                    }
                }
            }
            .padding(.top, 10)
            .padding(.trailing, nativeToolbarTrailingInset)

            ToolbarFeedbackToastHost(toast: toolbarToast)
                .allowsHitTesting(false)
                .zIndex(3)
        }
        // Match the renderer's physical right-edge reservation in every language.
        .environment(\.layoutDirection, .leftToRight)
        StarReminderCard(session: starReminder)
            .preferredColorScheme(preference.currentMode == .system ? nil : (preference.currentMode == .dark ? .dark : .light))
        }
        .onDisappear { starReminder.invalidate() }
        .onChange(of: file.fileURL) { url in
            let previousURL = trackedFileURL
            trackedFileURL = url
            if let url { RecentDocumentHistory.shared.record(url) }
            let isActive = hostWindowBox.window.map { $0.isKeyWindow || $0.isMainWindow }
                ?? (url != nil && NSDocumentController.shared.currentDocument?.fileURL == url)
            UpdateRestorationManager.shared.handleMountedDocumentURLChange(
                from: previousURL,
                to: url,
                isActiveWindow: isActive
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: ReadingToolbarLayout.notification)) { note in
            guard (note.object as? URL)?.standardizedFileURL == file.fileURL?.standardizedFileURL,
                  let inset = note.userInfo?["inset"] as? CGFloat else { return }
            if nativeToolbarTrailingInset != inset { nativeToolbarTrailingInset = inset }
        }
        .onAppear {
            trackedFileURL = file.fileURL
            if let fileURL = file.fileURL {
                RecentDocumentHistory.shared.record(fileURL)
                UpdateRestorationManager.shared.saveLastOpenedFile(url: fileURL)
            }
        }
        .frame(
            minWidth: WindowAccessor.minimumRestorableWindowSize.width,
            idealWidth: initialContentSize.width,
            maxWidth: .infinity,
            minHeight: WindowAccessor.minimumRestorableWindowSize.height,
            idealHeight: initialContentSize.height,
            maxHeight: .infinity
        )
        .environmentObject(preference)
        .background(DocumentPathContext(url: file.fileURL))
        .background(WindowAccessor(fileURL: file.fileURL, onWindowAttached: { window in
            hostWindowBox.window = window
        }))
        .background(ToolbarFeedbackObserver { result in
            switch result {
            case .reloadSuccess:
                showToolbarToast(reloadSuccessToastMessage)
            case .reloadFailure:
                showToolbarToast(reloadFailureToastMessage)
            case .resetZoom:
                showToolbarToast(resetZoomToastMessage)
            }
        })
        .background(DocumentViewModeContext(isSource: viewMode == .source) {
            viewMode = (viewMode == .preview) ? .source : .preview
        })
        .interfaceLayoutDirection(for: preference.uiLanguage)
    }

    private func showToolbarToast(_ message: String) {
        os_log("Toolbar feedback toast requested: %{public}@", log: OSLog(subsystem: "com.markdownquicklook.app", category: "Toolbar"), type: .debug, message)
        let id = UUID()
        let toast = ToolbarToastState(id: id, message: message)

        withAnimation(.easeOut(duration: 0.16)) {
            toolbarToast = toast
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeIn(duration: 0.18)) {
                if toolbarToast?.id == id {
                    toolbarToast = nil
                }
            }
        }
    }
}

private struct ToolbarToastState: Equatable {
    let id: UUID
    let message: String
}

private struct ToolbarFeedbackToastHost: NSViewRepresentable {
    let toast: ToolbarToastState?

    func makeNSView(context: Context) -> ToolbarFeedbackToastHostView {
        ToolbarFeedbackToastHostView()
    }

    func updateNSView(_ nsView: ToolbarFeedbackToastHostView, context: Context) {
        nsView.update(toast: toast)
    }
}

private final class ToolbarFeedbackToastHostView: NSView {
    private var currentToastID: UUID?
    private weak var toastView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(toast: ToolbarToastState?) {
        guard let toast else {
            removeToast()
            return
        }

        guard currentToastID != toast.id else { return }
        showToast(message: toast.message, id: toast.id)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeToast()
        }
    }

    private func showToast(message: String, id: UUID) {
        removeToast()
        currentToastID = id

        let toastContainer = ToolbarToastContainerView()
        toastContainer.setAccessibilityElement(true)
        toastContainer.setAccessibilityLabel(message)

        let messageLabel = NSTextField(labelWithString: message)
        messageLabel.font = .systemFont(ofSize: 13, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        toastContainer.addSubview(messageLabel)
        addSubview(toastContainer)

        NSLayoutConstraint.activate([
            toastContainer.topAnchor.constraint(equalTo: topAnchor, constant: 52),
            toastContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            messageLabel.topAnchor.constraint(equalTo: toastContainer.topAnchor, constant: 8),
            messageLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -8),
            messageLabel.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: 14),
            messageLabel.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor, constant: -14)
        ])

        toastContainer.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            toastContainer.animator().alphaValue = 1
        }

        toastView = toastContainer
    }

    private func removeToast() {
        toastView?.removeFromSuperview()
        toastView = nil
        currentToastID = nil
    }

    private final class ToolbarToastContainerView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }

        private func configure() {
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        override func layout() {
            super.layout()
            applyToastStyle()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyToastStyle()
        }

        private func applyToastStyle() {
            guard let layer else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)

            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2

            layer.masksToBounds = false
            layer.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.97).cgColor
            layer.cornerRadius = 12
            layer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            layer.borderWidth = 1 / scale
            layer.shadowColor = NSColor.black.withAlphaComponent(0.18).cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 10
            layer.shadowOffset = NSSize(width: 0, height: -4)
            layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)

            CATransaction.commit()
        }
    }

}

private struct ToolbarFeedbackObserver: NSViewRepresentable {
    let onResult: (ToolbarFeedbackResult) -> Void

    func makeNSView(context: Context) -> WindowObservingToolbarFeedbackView {
        let view = WindowObservingToolbarFeedbackView()
        view.onWindowAttach = { window in
            context.coordinator.router.monitor(window: window)
        }
        return view
    }

    func updateNSView(_ nsView: WindowObservingToolbarFeedbackView, context: Context) {
        context.coordinator.router.onResult = onResult
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onResult: onResult)
    }

    final class Coordinator: NSObject {
        let router: ToolbarFeedbackNotificationRouter

        init(onResult: @escaping (ToolbarFeedbackResult) -> Void) {
            router = ToolbarFeedbackNotificationRouter(onResult: onResult)
        }
    }
}

private final class WindowObservingToolbarFeedbackView: NSView {
    var onWindowAttach: ((NSWindow) -> Void)?
    private weak var attachedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, attachedWindow !== window else { return }
        attachedWindow = window
        onWindowAttach?(window)
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject var updaterController: AppUpdaterController

    var body: some View {
        Button(NSLocalizedString("Check for Updates...", comment: "Check for updates menu item")) {
            os_log("Triggering manual update check", log: OSLog(subsystem: "com.markdownquicklook.app", category: "Updater"), type: .info)
            updaterController.checkForUpdates()
        }
        .disabled(!updaterController.canCheckForUpdates)
        .keyboardShortcut("u", modifiers: [.command])
        Divider()
    }
}
