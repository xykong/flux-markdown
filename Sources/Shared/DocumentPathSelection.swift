import AppKit
import Combine

/// Track the native key window, including when WKWebView owns first responder.
/// SwiftUI FocusedValue alone does not cover AppKit-backed document focus on macOS 11.
final class DocumentPathSelection: ObservableObject {
    static let shared = DocumentPathSelection()
    @Published private(set) var url: URL?
    /// True whenever an attached document window (saved OR untitled) is active or registered,
    /// enabling/disabling File export commands cleanly without silent no-ops (H22-11).
    @Published private(set) var hasActiveDocumentWindow: Bool = false
    /// True whenever the uniquely resolved command target window is backed by a saved file URL,
    /// matching ReadingJourney Back/Forward dispatch eligibility (H35-10).
    @Published private(set) var hasActiveFileBackedDocumentWindow: Bool = false
    private weak var selectedWindow: NSWindow?
    private let urls = NSMapTable<NSWindow, NSURL>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private let registeredWindows = NSHashTable<NSWindow>.weakObjects()
    private var observers: [NSObjectProtocol] = []

    init(observeWindows: Bool = true) {
        guard observeWindows else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            self?.select(note.object as? NSWindow)
        })
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let window = note.object as? NSWindow else { return }
                if name == NSWindow.willCloseNotification {
                    self.registeredWindows.remove(window)
                    self.urls.removeObject(forKey: window)
                }
                if self.selectedWindow === window {
                    self.select(nil)
                } else {
                    self.refreshActiveDocumentWindowState()
                }
            })
        }
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshActiveDocumentWindowState()
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func register(_ url: URL?, for window: NSWindow) {
        registeredWindows.add(window)
        if let url, url.isFileURL { urls.setObject(url as NSURL, forKey: window) }
        else { urls.removeObject(forKey: window) }
        if window.isKeyWindow || selectedWindow === window {
            select(window)
        } else {
            refreshActiveDocumentWindowState()
        }
    }

    func select(_ window: NSWindow?) {
        selectedWindow = window
        let next = window.flatMap { urls.object(forKey: $0) as URL? }
        if url != next { url = next }
        refreshActiveDocumentWindowState()
    }

    internal func refreshActiveDocumentWindowState(
        keyWindow: NSWindow? = NSApp?.keyWindow,
        mainWindow: NSWindow? = NSApp?.mainWindow,
        currentDocument: NSDocument? = NSDocumentController.shared.currentDocument
    ) {
        let active = resolveUniqueCommandTargetWindow(
            keyWindow: keyWindow,
            mainWindow: mainWindow,
            currentDocument: currentDocument
        ) != nil
        if hasActiveDocumentWindow != active {
            hasActiveDocumentWindow = active
        }
        let fileBacked = resolveUniqueFileBackedDocumentTargetWindow(
            keyWindow: keyWindow,
            mainWindow: mainWindow,
            currentDocument: currentDocument
        ) != nil
        if hasActiveFileBackedDocumentWindow != fileBacked {
            hasActiveFileBackedDocumentWindow = fileBacked
        }
    }

    /// Resolves AT MOST ONE concrete target window for document commands (Reload, Export, Reset Zoom,
    /// Open in External Editor, Find) so broadcast notifications never trigger multiple views of the
    /// same document or an unbound background window with `document == nil` (H22-11).
    func resolveUniqueCommandTargetWindow(
        keyWindow: NSWindow? = NSApp?.keyWindow,
        mainWindow: NSWindow? = NSApp?.mainWindow,
        currentDocument: NSDocument? = NSDocumentController.shared.currentDocument
    ) -> NSWindow? {
        if let keyWindow, registeredWindows.contains(keyWindow) || keyWindow.windowController?.document != nil {
            return keyWindow
        }
        if let selectedWindow, registeredWindows.contains(selectedWindow) {
            return selectedWindow
        }
        if let mainWindow, registeredWindows.contains(mainWindow) || mainWindow.windowController?.document != nil {
            return mainWindow
        }
        if let currentDocument, let docWindow = currentDocument.windowControllers.first?.window {
            return docWindow
        }
        return nil
    }

    /// Resolves AT MOST ONE saved, file-backed document window for reading-history Back/Forward
    /// navigation, excluding untitled documents and non-document utility/feedback windows (H35-10).
    func resolveUniqueFileBackedDocumentTargetWindow(
        keyWindow: NSWindow? = NSApp?.keyWindow,
        mainWindow: NSWindow? = NSApp?.mainWindow,
        currentDocument: NSDocument? = NSDocumentController.shared.currentDocument
    ) -> NSWindow? {
        guard let target = resolveUniqueCommandTargetWindow(
            keyWindow: keyWindow,
            mainWindow: mainWindow,
            currentDocument: currentDocument
        ) else {
            return nil
        }
        if let registeredURL = urls.object(forKey: target) as URL?, registeredURL.isFileURL {
            return target
        }
        if let doc = target.windowController?.document as? NSDocument,
           let docURL = doc.fileURL,
           docURL.isFileURL {
            return target
        }
        return nil
    }
}

/// Track per-window Preview/Source view mode across the native key window,
/// including when WKWebView owns first responder and on macOS 11 (where
/// `.focusedSceneValue` is unavailable).
final class DocumentViewModeSelection: ObservableObject {
    static let shared = DocumentViewModeSelection()
    @Published private(set) var isSourceMode: Bool?

    private final class Entry {
        var isSource: Bool
        var toggle: () -> Void
        var selectSource: (() -> Void)?
        init(isSource: Bool, toggle: @escaping () -> Void, selectSource: (() -> Void)? = nil) {
            self.isSource = isSource
            self.toggle = toggle
            self.selectSource = selectSource
        }
    }

    private weak var selectedWindow: NSWindow?
    private let entries = NSMapTable<NSWindow, Entry>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private var observers: [NSObjectProtocol] = []

    init(observeWindows: Bool = true) {
        guard observeWindows else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            self?.select(note.object as? NSWindow)
        })
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let window = note.object as? NSWindow else { return }
                if name == NSWindow.willCloseNotification {
                    self.entries.removeObject(forKey: window)
                }
                if self.selectedWindow === window {
                    self.select(nil)
                }
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func register(
        isSource: Bool,
        toggle: @escaping () -> Void,
        selectSource: (() -> Void)? = nil,
        for window: NSWindow
    ) {
        entries.setObject(Entry(isSource: isSource, toggle: toggle, selectSource: selectSource), forKey: window)
        if window.isKeyWindow || selectedWindow === window { select(window) }
    }

    func unregister(_ window: NSWindow) {
        entries.removeObject(forKey: window)
        if selectedWindow === window {
            select(nil)
        }
    }

    func select(_ window: NSWindow?) {
        selectedWindow = window
        let next = window.flatMap { entries.object(forKey: $0)?.isSource }
        if isSourceMode != next { isSourceMode = next }
    }

    func toggleActiveWindow() {
        guard let window = selectedWindow ?? NSApp?.keyWindow,
              let entry = entries.object(forKey: window) else { return }
        entry.toggle()
    }

    /// Idempotently selects Source mode for `window` without toggling an already-Source window
    /// back to Preview (R60 H-F05).
    func selectSourceMode(for window: NSWindow) {
        guard let entry = entries.object(forKey: window) else { return }
        if let selectSource = entry.selectSource {
            selectSource()
        } else if !entry.isSource {
            entry.toggle()
        }
    }
}
