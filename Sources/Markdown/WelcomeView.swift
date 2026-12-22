import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct WelcomeView: View {
    @ObservedObject private var preference = AppearancePreference.shared
    @State private var isTargeted = false
    @State private var window: NSWindow?
    @State private var isOpening = false

    private let settingsWindowManager = SettingsWindowManager.shared

    private var allowedContentTypes: [UTType] {
        DocumentContentTypes.readableContentTypes
    }

    var body: some View {
        ZStack {
            background

            VStack(spacing: 22) {
                header
                dropZone
                tips
            }
            .padding(36)
        }
        .background(WelcomeWindowAccessor { window in
            self.window = window
            closeIfAnyDocumentIsOpen()
        })
        .onAppear {
            closeIfAnyDocumentIsOpen()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { _ in
            closeIfAnyDocumentIsOpen()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            closeIfAnyDocumentIsOpen()
        }
        .interfaceLayoutDirection(for: preference.uiLanguage)
    }

    private var background: some View {
        LinearGradient(
            colors: [
                Color(NSColor.windowBackgroundColor),
                Color(NSColor.controlBackgroundColor)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }

    private var header: some View {
        VStack(spacing: 10) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color(NSColor.separatorColor).opacity(0.8), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 6)
                    .accessibilityLabel(Text(NSLocalizedString("FluxMarkdown App Icon", comment: "App icon accessibility label")))
            }

            Text("FluxMarkdown")
                .font(.system(size: 26, weight: .semibold))
                .foregroundColor(.primary)

            Text(NSLocalizedString("Open a Markdown file or drop it here to start.", comment: "Welcome subtitle"))
                .font(.system(size: 13))
                .foregroundColor(.secondary)
        }
    }

    private var dropZone: some View {
        Button(action: openFilePicker) {
            VStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(borderColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))

                    VStack(spacing: 10) {
                        Image(systemName: "plus")
                            .font(.system(size: 44, weight: .semibold))
                            .foregroundColor(isTargeted ? Color.accentColor : Color.secondary)

                        Text(NSLocalizedString("Open Markdown File…", comment: "Open file button"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)

                        Text(NSLocalizedString("Drag & drop .md/.mdx/.txt here", comment: "Drop hint"))
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)

                        if isOpening {
                            ProgressView()
                        }
                    }
                    .padding(.horizontal, 26)
                }
                .frame(width: 520, height: 240)
            }
        }
        .buttonStyle(PlainButtonStyle())
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .disabled(isOpening)
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 10) {
            let quickLookTitle = NSLocalizedString("QuickLook", comment: "Tip title")
            let quickLookSubtitle = NSLocalizedString("In Finder, select a file and press Space.", comment: "QuickLook tip subtitle")
            if #available(macOS 12.0, *) {
                TipRow(icon: "space", title: quickLookTitle, subtitle: quickLookSubtitle)
            } else {
                TipRow(icon: "keyboard", title: quickLookTitle, subtitle: quickLookSubtitle)
            }
            TipRow(icon: "doc.text",
                   title: NSLocalizedString("Open with App", comment: "Tip title"),
                   subtitle: NSLocalizedString("In Finder, right-click a .md file and choose Open With → FluxMarkdown, or use Open Markdown File above.", comment: "Open with App tip subtitle"))
            TipRow(icon: "arrow.down.doc",
                   title: NSLocalizedString("Drag & Drop", comment: "Tip title"),
                   subtitle: NSLocalizedString("Drop files onto the + area to open.", comment: "Drag and drop tip subtitle"))

            Divider()
                .padding(.top, 2)

            HStack(spacing: 10) {
                Button(NSLocalizedString("Open Settings", comment: "Open settings button")) {
                    settingsWindowManager.show()
                }
                .buttonStyle(BorderlessButtonStyle())
                .foregroundColor(.accentColor)

                Text("•")
                    .foregroundColor(Color.secondary.opacity(0.6))

                Button(NSLocalizedString("Troubleshooting", comment: "Troubleshooting button")) {
                    if let url = URL(string: "https://github.com/xykong/flux-markdown/blob/master/docs/user/HELP.md"),
                       !NSWorkspace.shared.open(url) {
                        let incident = ErrorFeedback.capture(.browser)
                        ErrorFeedback.present(incident, recoveryTitle: "Copy Link", recovery: {
                            SafePasteboard.copyLinkWithAlertFallback(url.absoluteString)
                        })
                    }
                }
                .buttonStyle(BorderlessButtonStyle())
                .foregroundColor(.accentColor)

                Spacer()

                Button(action: GitHubStar.showRepository) {
                    Label(NSLocalizedString("Star on GitHub", comment: "Support project"), systemImage: "star")
                }
                .buttonStyle(BorderlessButtonStyle())
                .foregroundColor(.accentColor)
                .help(NSLocalizedString("Open GitHub and click Star to support FluxMarkdown.", comment: "GitHub star hint"))
            }
            .font(.system(size: 12, weight: .semibold))
        }
        .frame(maxWidth: 520, alignment: .leading)
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.8), lineWidth: 1)
        )
    }

    private var borderColor: Color {
        if isTargeted {
            return Color.accentColor.opacity(0.9)
        }
        return Color(NSColor.separatorColor).opacity(0.9)
    }

    private func openFilePicker() {
        isOpening = true

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = allowedContentTypes
        panel.prompt = NSLocalizedString("Open", comment: "Open file panel prompt")

        if panel.runModal() == .OK {
            open(urls: panel.urls)
        } else {
            isOpening = false
        }
    }

    /// Aggregates per-item failures from a multi-file open/drop batch so every failure is accounted for
    /// without dropping subsequent errors or leaking private file names into default diagnostics (H7-25).
    static func summarizeBatchFailures(_ failures: [(error: Error, url: URL?)]) -> (primary: (error: Error, url: URL?), summaryGuidance: String)? {
        guard let first = failures.first else { return nil }
        guard failures.count > 1 else { return nil }
        let guidance = String(
            format: NSLocalizedString("%d files could not be opened. Check that they are readable Markdown files within the 32 MB limit, or choose other files.", comment: "Batch open failure summary"),
            failures.count
        )
        return (primary: first, summaryGuidance: guidance)
    }

    private func reportOpenFailure(_ error: Error, for url: URL? = nil, guidanceOverride: String? = nil) {
        DocumentOpenSupport.captureOpenFailureAsync(error, for: url) { incident in
            let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: url) {
                openFilePicker()
            }
            ErrorFeedback.present(incident, guidance: guidanceOverride, recoveryTitle: recovery.title, recovery: recovery.action)
        }
    }

    private func reportBatchFailures(_ failures: [(error: Error, url: URL?)]) {
        guard !failures.isEmpty else { return }
        if failures.count == 1, let single = failures.first {
            reportOpenFailure(single.error, for: single.url)
            return
        }
        if let summary = Self.summarizeBatchFailures(failures) {
            reportOpenFailure(summary.primary.error, for: nil, guidanceOverride: summary.summaryGuidance)
        }
    }

    /// Resolves dropped file URL providers with per-provider exactly-once completion, progress
    /// cancellation, and a finite deadline so one stalled provider never blocks valid files in the batch (H13-04).
    static func resolveDroppedProviders(
        _ fileProviders: [NSItemProvider],
        timeout: TimeInterval = 10.0,
        loader: ((NSItemProvider, @escaping (NSSecureCoding?, Error?) -> Void) -> Progress?)? = nil,
        completion: @escaping (_ urls: [URL], _ failures: [(error: Error, url: URL?)]) -> Void
    ) {
        guard !fileProviders.isEmpty else {
            DispatchQueue.main.async { completion([], []) }
            return
        }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        var providerFailures: [(error: Error, url: URL?)] = []
        let timeoutSeconds = max(0.05, timeout)

        for provider in fileProviders {
            group.enter()
            let itemLock = NSLock()
            var settled = false
            var timer: DispatchWorkItem?
            var progress: Progress?

            func finishOnce(url: URL?, error: Error?) {
                itemLock.lock()
                guard !settled else {
                    itemLock.unlock()
                    return
                }
                settled = true
                let activeTimer = timer
                timer = nil
                itemLock.unlock()
                activeTimer?.cancel()

                lock.lock()
                if let url {
                    urls.append(url)
                } else if let error {
                    providerFailures.append((error, nil))
                }
                lock.unlock()
                group.leave()
            }

            let timeoutWork = DispatchWorkItem {
                itemLock.lock()
                let activeProgress = progress
                itemLock.unlock()
                activeProgress?.cancel()
                finishOnce(url: nil, error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            itemLock.lock()
            timer = timeoutWork
            itemLock.unlock()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)

            let handleItem: (NSSecureCoding?, Error?) -> Void = { item, error in
                if let error {
                    finishOnce(url: nil, error: error)
                    return
                }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let raw = item as? URL {
                    url = raw
                } else if let raw = item as? String {
                    url = URL(string: raw)
                } else {
                    url = nil
                }
                if let url, url.isFileURL {
                    finishOnce(url: url, error: nil)
                } else {
                    finishOnce(url: nil, error: CocoaError(.fileReadUnsupportedScheme))
                }
            }

            let loadProgress: Progress?
            if let loader {
                loadProgress = loader(provider, handleItem)
            } else {
                loadProgress = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    handleItem(data as NSSecureCoding?, error)
                }
            }
            itemLock.lock()
            let alreadySettled = settled
            progress = loadProgress
            itemLock.unlock()
            if alreadySettled {
                loadProgress?.cancel()
            }
        }

        group.notify(queue: .main) {
            completion(urls, providerFailures)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        isOpening = true

        Self.resolveDroppedProviders(fileProviders) { urls, providerFailures in
            if !urls.isEmpty {
                open(urls: urls, initialFailures: providerFailures)
            } else {
                isOpening = false
                reportBatchFailures(providerFailures)
            }
        }
        return true
    }

    private func open(urls: [URL], initialFailures: [(error: Error, url: URL?)] = []) {
        guard !urls.isEmpty else {
            isOpening = false
            reportBatchFailures(initialFailures)
            return
        }

        var remaining = urls.count
        var failures: [(error: Error, url: URL?)] = initialFailures
        func finishOne(error: Error?, url: URL?) {
            if let error {
                failures.append((error, url))
            }
            remaining -= 1
            guard remaining <= 0 else { return }
            isOpening = false
            closeIfAnyDocumentIsOpen()
            reportBatchFailures(failures)
        }

        for url in urls {
            DocumentOpenSupport.resolveForOpeningAsync(url) { result in
                switch result {
                case .failure(let error):
                    finishOne(error: error, url: url)
                case .success(let resolvedURL):
                    NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                        DispatchQueue.main.async {
                            finishOne(error: error, url: resolvedURL)
                        }
                    }
                }
            }
        }
    }

    private func closeIfAnyDocumentIsOpen() {
        guard window != nil else { return }
        if !NSDocumentController.shared.documents.isEmpty {
            window?.close()
            window = nil
        }
    }
}

private struct TipRow: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color.accentColor)
                .frame(width: 20, height: 20, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WelcomeWindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                onWindow(window)
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.isMovableByWindowBackground = true
                window.setContentSize(NSSize(width: 720, height: 620))
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class SettingsWindowManager: NSObject {
    static let shared = SettingsWindowManager()

    private var settingsWindow: NSWindow?

    @objc func show() {
        NSApp.activate(ignoringOtherApps: true)

        let keyWindowBefore = NSApp.keyWindow

        _ = tryPerformCmdCommaKeyEquivalent()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if self.didOpenSettingsWindow(keyWindowBefore: keyWindowBefore) {
                return
            }

            if self.trySendAction(Selector(("showSettingsWindow:"))) {
                return
            }

            if self.trySendAction(Selector(("showPreferencesWindow:"))) {
                return
            }

            if self.tryPerformSettingsMenuItem() {
                return
            }

            self.showFallbackSettingsWindow()
        }
    }

    private func trySendAction(_ selector: Selector) -> Bool {
        NSApp.sendAction(selector, to: nil, from: nil)
    }

    private func tryPerformSettingsMenuItem() -> Bool {
        guard let mainMenu = NSApp.mainMenu else { return false }
        let items = allMenuItems(in: mainMenu)

        if let item = items.first(where: { isSettingsMenuItem($0) }) {
            if let action = item.action {
                return NSApp.sendAction(action, to: nil, from: item)
            }
        }

        return false
    }

    private func tryPerformCmdCommaKeyEquivalent() -> Bool {
        guard let menu = NSApp.mainMenu else { return false }
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: ",",
            charactersIgnoringModifiers: ",",
            isARepeat: false,
            keyCode: 43
        ) else {
            return false
        }

        return menu.performKeyEquivalent(with: event)
    }

    private func didOpenSettingsWindow(keyWindowBefore: NSWindow?) -> Bool {
        if let settingsWindow {
            return settingsWindow.isVisible
        }

        guard let keyAfter = NSApp.keyWindow else { return false }
        if let before = keyWindowBefore, keyAfter === before {
            return false
        }

        let title = keyAfter.title.lowercased()
        let localizedSettings = NSLocalizedString("Settings", comment: "Settings window title").lowercased()
        if title.contains("settings") || title.contains("preferences") || title.contains(localizedSettings) {
            return true
        }

        return keyAfter.identifier?.rawValue.lowercased().contains("settings") == true
    }

    private func isSettingsMenuItem(_ item: NSMenuItem) -> Bool {
        let hasCmdComma = item.keyEquivalent == "," && item.keyEquivalentModifierMask.contains(.command)
        if hasCmdComma {
            return true
        }

        if let actionName = item.action.map({ NSStringFromSelector($0).lowercased() }) {
            if actionName.contains("showsettings") || actionName.contains("showpreferences") {
                return true
            }
        }

        let title = item.title.lowercased()
        let localizedSettings = NSLocalizedString("Settings", comment: "Settings window title").lowercased()
        if title.contains("settings") || title.contains("preferences") || title.contains(localizedSettings) {
            return true
        }

        return false
    }

    private func allMenuItems(in menu: NSMenu) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        for item in menu.items {
            result.append(item)
            if let submenu = item.submenu {
                result.append(contentsOf: allMenuItems(in: submenu))
            }
        }
        return result
    }

    private func showFallbackSettingsWindow() {
        let shouldPresent = !FeedbackPanelStyle.isRunningUnderXCTest
        if let window = settingsWindow {
            if shouldPresent {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return
        }

        let view = SettingsView()
        let hostingView = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsView.preferredWidth, height: SettingsView.preferredHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentMinSize = NSSize(width: SettingsView.preferredWidth, height: SettingsView.preferredHeight)
        window.title = NSLocalizedString("Settings", comment: "Settings window title")
        window.center()
        window.contentView = hostingView
        window.isReleasedWhenClosed = false
        if shouldPresent {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        settingsWindow = window
    }
}
