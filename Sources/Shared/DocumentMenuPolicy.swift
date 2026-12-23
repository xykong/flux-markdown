import AppKit

/// Idempotent governance for dynamically injected AppKit menus:
/// 1. Keep DocumentGroup's Open command while substituting the durable recent-documents menu.
/// 2. Reconcile AppKit's Window tabbing menu items with Control-Tab MRU switching while
///    preserving any user-defined System Settings shortcuts (`NSUserKeyEquivalents`).
enum DocumentMenuPolicy {
    private static var observers: [NSObjectProtocol] = []
    private static var scheduled = false
    private static var isReconciling = false
    private static var needsAnotherReconcile = false
    private static var reconcilingWindowTabMenu = false

    static func startObserving() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { note in
            if !reconcilingWindowTabMenu,
               let menu = note.object as? NSMenu,
               let index = note.userInfo?["NSMenuItemIndex"] as? Int,
               index >= 0, index < menu.items.count {
                let action = menu.items[index].action
                if action == #selector(NSWindow.selectPreviousTab(_:)) || action == #selector(NSWindow.selectNextTab(_:)) {
                    reconcileWindowTabMenu(NSApp.mainMenu, mruEnabled: TabMRUSwitching.isEnabled())
                }
            }
            scheduleReconcile()
        })
        let deferredNames: [Notification.Name] = [
            NSMenu.didChangeItemNotification,
            TabMRUSwitching.preferenceChangedNotification
        ]
        for name in deferredNames {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                scheduleReconcile()
            })
        }
        reconcile(NSApp.mainMenu)
    }

    private static func scheduleReconcile() {
        if isReconciling {
            needsAnotherReconcile = true
            return
        }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async {
            scheduled = false
            isReconciling = true
            needsAnotherReconcile = false
            reconcile(NSApp.mainMenu)
            isReconciling = false
            if needsAnotherReconcile {
                needsAnotherReconcile = false
                scheduleReconcile()
            }
        }
    }

    static func reconcile(_ mainMenu: NSMenu?, mruEnabled: Bool = TabMRUSwitching.isEnabled()) {
        reconcileRecentDocumentsMenu(mainMenu)
        reconcileWindowTabMenu(mainMenu, mruEnabled: mruEnabled)
    }

    private static func reconcileRecentDocumentsMenu(_ mainMenu: NSMenu?) {
        let clear = #selector(NSDocumentController.clearRecentDocuments(_:))
        for menu in mainMenu?.items.compactMap(\.submenu) ?? [] {
            let customRecent = menu.items.first { item in
                item.submenu?.items.contains(where: {
                    $0.title == NSLocalizedString("Clear Menu", comment: "Recent documents menu") && $0.action != clear
                }) == true
            }
            guard let customRecent else { continue }
            for item in menu.items where item !== customRecent {
                if item.submenu?.items.contains(where: { $0.action == clear }) == true { menu.removeItem(item) }
            }
            if let open = menu.items.first(where: {
                $0.keyEquivalent.lowercased() == "o" && $0.keyEquivalentModifierMask.contains(.command)
            }),
               menu.index(of: customRecent) != menu.index(of: open) + 1 {
                menu.removeItem(customRecent)
                menu.insertItem(customRecent, at: menu.index(of: open) + 1)
            }
            var previousSeparator = false
            for item in menu.items {
                if item.isSeparatorItem && previousSeparator { menu.removeItem(item) }
                previousSeparator = item.isSeparatorItem
            }
        }
    }

    private static func reconcileWindowTabMenu(_ mainMenu: NSMenu?, mruEnabled: Bool) {
        guard !reconcilingWindowTabMenu else { return }
        reconcilingWindowTabMenu = true
        defer { reconcilingWindowTabMenu = false }
        let selectPrev = #selector(NSWindow.selectPreviousTab(_:))
        let selectNext = #selector(NSWindow.selectNextTab(_:))
        let nextRecentAction = #selector(TabMRUController.selectNextRecentTab(_:))
        let prevRecentAction = #selector(TabMRUController.selectPreviousRecentTab(_:))

        guard let windowMenu = (mainMenu?.items.compactMap(\.submenu) ?? []).first(where: { menu in
            menu.items.contains(where: { $0.action == selectPrev || $0.action == selectNext })
        }) else {
            return
        }

        let prevTabItem = windowMenu.items.first { $0.action == selectPrev }
        let nextTabItem = windowMenu.items.first { $0.action == selectNext }

        if let prevTabItem {
            if mruEnabled {
                if isDefaultPreviousTabShortcut(prevTabItem) {
                    applyShortcut("{", modifiers: [.command], to: prevTabItem)
                }
            } else if isReassignedPreviousTabShortcut(prevTabItem) {
                applyShortcut("\t", modifiers: [.control, .shift], to: prevTabItem)
            }
        }

        if let nextTabItem {
            if mruEnabled {
                if isDefaultNextTabShortcut(nextTabItem) {
                    applyShortcut("}", modifiers: [.command], to: nextTabItem)
                }
            } else if isReassignedNextTabShortcut(nextTabItem) {
                applyShortcut("\t", modifiers: [.control], to: nextTabItem)
            }
        }

        let nextRecentTitle = NSLocalizedString("Show Next Recent Tab", comment: "Window menu item for MRU tab switching")
        let prevRecentTitle = NSLocalizedString("Show Previous Recent Tab", comment: "Window menu item for reverse MRU tab switching")

        let nextRecentItem = ensureWindowMenuItem(
            in: windowMenu,
            action: nextRecentAction,
            title: nextRecentTitle
        )
        let prevRecentItem = ensureWindowMenuItem(
            in: windowMenu,
            action: prevRecentAction,
            title: prevRecentTitle
        )

        if nextRecentItem.userKeyEquivalent.isEmpty {
            if mruEnabled {
                applyShortcut("\t", modifiers: [.control], to: nextRecentItem)
            } else {
                applyShortcut("", modifiers: [], to: nextRecentItem)
            }
        }

        if prevRecentItem.userKeyEquivalent.isEmpty {
            if mruEnabled {
                applyShortcut("\t", modifiers: [.control, .shift], to: prevRecentItem)
            } else {
                applyShortcut("", modifiers: [], to: prevRecentItem)
            }
        }

        if let anchor = nextTabItem ?? prevTabItem {
            let currentAnchorIdx = windowMenu.index(of: anchor)
            if currentAnchorIdx >= 0 {
                let alreadyAdjacent = windowMenu.index(of: nextRecentItem) == currentAnchorIdx + 1
                    && windowMenu.index(of: prevRecentItem) == currentAnchorIdx + 2
                if !alreadyAdjacent {
                    // Remove moved items BEFORE computing final anchor index so removing an earlier
                    // item cannot shift the anchor left and misplace recent-tab commands (Q22-59).
                    if windowMenu.index(of: nextRecentItem) >= 0 {
                        windowMenu.removeItem(nextRecentItem)
                    }
                    if windowMenu.index(of: prevRecentItem) >= 0 {
                        windowMenu.removeItem(prevRecentItem)
                    }
                    let finalAnchorIndex = windowMenu.index(of: anchor)
                    if finalAnchorIndex >= 0 {
                        let insertNext = min(finalAnchorIndex + 1, windowMenu.items.count)
                        windowMenu.insertItem(nextRecentItem, at: insertNext)
                        let insertPrev = min(windowMenu.index(of: nextRecentItem) + 1, windowMenu.items.count)
                        windowMenu.insertItem(prevRecentItem, at: insertPrev)
                    }
                }
            }
        }
    }

    private static func ensureWindowMenuItem(in menu: NSMenu, action: Selector, title: String) -> NSMenuItem {
        if let existing = menu.items.first(where: { $0.action == action }) {
            if existing.title != title { existing.title = title }
            if existing.target !== TabMRUController.shared { existing.target = TabMRUController.shared }
            return existing
        }
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = TabMRUController.shared
        menu.addItem(item)
        return item
    }

    private static func applyShortcut(_ keyEquivalent: String, modifiers: NSEvent.ModifierFlags, to item: NSMenuItem) {
        if item.keyEquivalent != keyEquivalent {
            item.keyEquivalent = keyEquivalent
        }
        if item.keyEquivalentModifierMask != modifiers {
            item.keyEquivalentModifierMask = modifiers
        }
    }

    private static func isDefaultPreviousTabShortcut(_ item: NSMenuItem) -> Bool {
        item.userKeyEquivalent.isEmpty &&
            item.keyEquivalent == "\t" &&
            item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.control, .shift]
    }

    private static func isDefaultNextTabShortcut(_ item: NSMenuItem) -> Bool {
        item.userKeyEquivalent.isEmpty &&
            item.keyEquivalent == "\t" &&
            item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.control]
    }

    private static func isReassignedPreviousTabShortcut(_ item: NSMenuItem) -> Bool {
        item.userKeyEquivalent.isEmpty &&
            item.keyEquivalent == "{" &&
            item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.command]
    }

    private static func isReassignedNextTabShortcut(_ item: NSMenuItem) -> Bool {
        item.userKeyEquivalent.isEmpty &&
            item.keyEquivalent == "}" &&
            item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.command]
    }

    /// Returns whether Control-Tab / Control-Shift-Tab should still be intercepted by `TabMRUController`.
    /// Yields to AppKit menu dispatch if the user rebound our MRU menu item to another shortcut
    /// or assigned Control-Tab / Control-Shift-Tab to another menu command.
    static func shouldInterceptControlTab(backward: Bool, in mainMenu: NSMenu?) -> Bool {
        guard let mainMenu else { return true }
        let expectedAction = backward
            ? #selector(TabMRUController.selectPreviousRecentTab(_:))
            : #selector(TabMRUController.selectNextRecentTab(_:))
        let expectedMods: NSEvent.ModifierFlags = backward ? [.control, .shift] : [.control]

        var sawExpectedItem = false
        var expectedItemStillBoundToControlTab = false
        var otherItemClaimsControlTab = false

        func inspect(_ menu: NSMenu) {
            for item in menu.items {
                if let sub = item.submenu {
                    inspect(sub)
                }
                let effectiveKey = item.userKeyEquivalent.isEmpty ? item.keyEquivalent : item.userKeyEquivalent
                let effectiveMods = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
                let matchesControlTab = effectiveKey == "\t" && effectiveMods == expectedMods
                if item.action == expectedAction {
                    sawExpectedItem = true
                    if matchesControlTab {
                        expectedItemStillBoundToControlTab = true
                    }
                } else if !item.userKeyEquivalent.isEmpty && matchesControlTab {
                    otherItemClaimsControlTab = true
                }
            }
        }
        inspect(mainMenu)

        if otherItemClaimsControlTab { return false }
        if sawExpectedItem && !expectedItemStillBoundToControlTab { return false }
        return true
    }
}
