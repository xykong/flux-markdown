import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Exercise SwiftUI's real DocumentGroup menu injection in a disposable app, verifying exact
// Cmd+O modifier mask, enabled state after menu validation, responder routing, and key-equivalent
// dispatch plus negative controls for disabled and extra-modifier items (B7-42, B8-29).
private struct ProbeDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    init() {}
    init(configuration: ReadConfiguration) throws {}
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data())
    }
}

private struct ProbeCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Probe New") { NSDocumentController.shared.newDocument(nil) }
            Menu("Probe Recent") { Button(NSLocalizedString("Clear Menu", comment: "")) {} }
        }
    }
}

private enum ProbeState {
    static var welcomeReady = false
    static var documentSceneReady = false
}

private final class RecordingOpenTarget: NSObject {
    var openCount = 0
    @objc func recordOpen(_ sender: Any?) {
        openCount += 1
    }
}

private enum OpenDocumentInterceptor {
    static var hitCount = 0
    static var active = false
    private static var swizzled = false

    static func withInterception(_ body: () -> Void) {
        if !swizzled {
            let cls: AnyClass = type(of: NSDocumentController.shared)
            if let orig = class_getInstanceMethod(cls, #selector(NSDocumentController.openDocument(_:))),
               let repl = class_getInstanceMethod(NSDocumentController.self, #selector(NSDocumentController.fluxProbe_openDocument(_:))) {
                method_exchangeImplementations(orig, repl)
                swizzled = true
            }
        }
        hitCount = 0
        active = true
        defer { active = false }
        body()
    }
}

private extension NSDocumentController {
    @objc func fluxProbe_openDocument(_ sender: Any?) {
        if OpenDocumentInterceptor.active {
            OpenDocumentInterceptor.hitCount += 1
            return
        }
        fluxProbe_openDocument(sender)
    }
}

private struct ProbeValidationError: Error {
    let message: String
}

private func collectAllMenuItems(in menu: NSMenu?) -> [NSMenuItem] {
    guard let menu else { return [] }
    menu.update()
    var result: [NSMenuItem] = []
    for item in menu.items {
        result.append(item)
        if let sub = item.submenu {
            result.append(contentsOf: collectAllMenuItems(in: sub))
        }
    }
    return result
}

private func makeCmdOKeyEvent() -> NSEvent? {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command],
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: "o",
        charactersIgnoringModifiers: "o",
        isARepeat: false,
        keyCode: 31
    )
}

private func validateOpenShortcut(in mainMenu: NSMenu?, requireResponderRouting: Bool) -> Result<NSMenuItem, ProbeValidationError> {
    guard let mainMenu else { return .failure(.init(message: "missing mainMenu")) }
    // Recursively inspect ALL submenus (including nested submenus) so a deeper conflicting Cmd+O
    // item cannot slip past top-level inspection (B9-61).
    let items = collectAllMenuItems(in: mainMenu)
    let exactCmdO = items.filter { item in
        let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
        return item.keyEquivalent == "o" && mask == [.command]
    }
    let anyCmdO = items.filter { item in
        let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
        return item.keyEquivalent == "o" && mask.contains(.command)
    }
    guard exactCmdO.count == 1, anyCmdO.count == 1 else {
        return .failure(.init(message: "expected exactly 1 exact Cmd+O item across entire menu tree (exact=\(exactCmdO.count), anyCmdO=\(anyCmdO.count))"))
    }
    let openItem = exactCmdO[0]
    guard openItem.action == #selector(NSDocumentController.openDocument(_:)) else {
        return .failure(.init(message: "unexpected action on Cmd+O item: \(String(describing: openItem.action))"))
    }
    guard openItem.isEnabled else {
        return .failure(.init(message: "Cmd+O item is disabled after submenu.update()"))
    }
    if requireResponderRouting {
        guard let action = openItem.action,
              NSApplication.shared.target(forAction: action, to: openItem.target, from: openItem) != nil else {
            return .failure(.init(message: "Cmd+O openDocument: has no resolved responder target"))
        }
    }
    return .success(openItem)
}

private func runNegativeAndDispatchControls() {
    // 1. Negative control: extra modifier (Cmd+Shift+O) must FAIL validation.
    let extraModMenu = NSMenu(title: "Main")
    let fileTop1 = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
    let fileSub1 = NSMenu(title: "File")
    let shiftOpen = NSMenuItem(title: "Open…", action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "o")
    shiftOpen.keyEquivalentModifierMask = [.command, .shift]
    fileSub1.addItem(shiftOpen)
    fileTop1.submenu = fileSub1
    extraModMenu.addItem(fileTop1)
    if case .success = validateOpenShortcut(in: extraModMenu, requireResponderRouting: false) {
        fputs("FAIL negative control: Cmd+Shift+O must be rejected\n", stderr); exit(1)
    }

    // 2. Negative control: disabled Cmd+O item must FAIL validation.
    let disabledMenu = NSMenu(title: "Main")
    let fileTop2 = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
    let fileSub2 = NSMenu(title: "File")
    fileSub2.autoenablesItems = false
    let disabledOpen = NSMenuItem(title: "Open…", action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "o")
    disabledOpen.keyEquivalentModifierMask = [.command]
    disabledOpen.isEnabled = false
    fileSub2.addItem(disabledOpen)
    fileTop2.submenu = fileSub2
    disabledMenu.addItem(fileTop2)
    if case .success = validateOpenShortcut(in: disabledMenu, requireResponderRouting: false) {
        fputs("FAIL negative control: disabled Cmd+O must be rejected\n", stderr); exit(1)
    }

    // 3. Negative control: conflicting Cmd+O hidden inside a deeper submenu must FAIL validation (B9-61).
    let nestedConflictMenu = NSMenu(title: "Main")
    let fileTop3 = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
    let fileSub3 = NSMenu(title: "File")
    let goodOpen = NSMenuItem(title: "Open…", action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "o")
    goodOpen.keyEquivalentModifierMask = [.command]
    fileSub3.addItem(goodOpen)
    let nestedParent = NSMenuItem(title: "Nested", action: nil, keyEquivalent: "")
    let nestedSub = NSMenu(title: "Nested")
    let rogueOpen = NSMenuItem(title: "Rogue", action: #selector(RecordingOpenTarget.recordOpen(_:)), keyEquivalent: "o")
    rogueOpen.keyEquivalentModifierMask = [.command]
    nestedSub.addItem(rogueOpen)
    nestedParent.submenu = nestedSub
    fileSub3.addItem(nestedParent)
    fileTop3.submenu = fileSub3
    nestedConflictMenu.addItem(fileTop3)
    if case .success = validateOpenShortcut(in: nestedConflictMenu, requireResponderRouting: false) {
        fputs("FAIL negative control: duplicate Cmd+O in nested submenu must be rejected\n", stderr); exit(1)
    }

    print("PASS DocumentMenuIntegration controls (extra-modifier, disabled, and nested Cmd+O conflict rejected)")
}

private func checkMenu(_ stage: String) {
    guard let main = NSApplication.shared.mainMenu else {
        fputs("FAIL document menu: \(stage) missing mainMenu\n", stderr)
        exit(1)
    }
    DocumentMenuPolicy.reconcile(main)
    let items = collectAllMenuItems(in: main)
    let recentItems = items.filter { $0.title == "Probe Recent" }
    guard recentItems.count == 1,
          let recentSubmenu = recentItems[0].submenu,
          !recentSubmenu.items.isEmpty,
          let clearItem = recentSubmenu.items.first(where: { $0.title == NSLocalizedString("Clear Menu", comment: "") }),
          clearItem.action != nil else {
        fputs("FAIL document menu: \(stage) expected 1 Probe Recent submenu containing an actionable Clear Menu item (found \(recentItems.count))\n", stderr)
        exit(1)
    }
    switch validateOpenShortcut(in: main, requireResponderRouting: true) {
    case .success:
        // Dispatch a real Cmd+O key event through NSApp.mainMenu and assert it actually reaches
        // NSDocumentController.openDocument(_:) exactly once without popping an open panel (B9-61).
        guard let cmdOEvent = makeCmdOKeyEvent() else {
            fputs("FAIL document menu: \(stage) could not synthesize Cmd+O event\n", stderr)
            exit(1)
        }
        var handled = false
        OpenDocumentInterceptor.withInterception {
            handled = main.performKeyEquivalent(with: cmdOEvent)
        }
        guard handled, OpenDocumentInterceptor.hitCount == 1 else {
            fputs("FAIL document menu: \(stage) real mainMenu Cmd+O dispatch failed (handled=\(handled), openDocumentHits=\(OpenDocumentInterceptor.hitCount))\n", stderr)
            exit(1)
        }
        print("PASS SwiftUI document menu: \(stage), real mainMenu Cmd+O dispatched openDocument: exactly once and Probe Recent submenu verified")
    case .failure(let err):
        fputs("FAIL document menu: \(stage) — \(err.message)\n", stderr)
        exit(1)
    }
}

private func waitForCondition(
    _ description: String,
    deadline: Date,
    condition: @escaping () -> Bool,
    then action: @escaping () -> Void
) {
    if condition() {
        action()
        return
    }
    if Date() >= deadline {
        fputs("FAIL timed out waiting for: \(description)\n", stderr)
        exit(1)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
        waitForCondition(description, deadline: deadline, condition: condition, then: action)
    }
}

@main private struct MenuProbe: App {
    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        DocumentMenuPolicy.startObserving()
        let startDeadline = Date().addingTimeInterval(8)
        waitForCondition("welcome scene readiness", deadline: startDeadline, condition: {
            ProbeState.welcomeReady && NSApplication.shared.mainMenu != nil
        }) {
            runNegativeAndDispatchControls()
            checkMenu("welcome")
            let initialDocCount = NSDocumentController.shared.documents.count
            NSDocumentController.shared.newDocument(nil)
            // Explicitly verify a real DocumentGroup scene and NSDocument appeared before checking menu (B7-42).
            let docDeadline = Date().addingTimeInterval(8)
            waitForCondition("document scene readiness", deadline: docDeadline, condition: {
                ProbeState.documentSceneReady
                    && NSDocumentController.shared.documents.count > initialDocCount
                    && !NSApplication.shared.windows.isEmpty
            }) {
                checkMenu("document")
                exit(0)
            }
        }
    }
    var body: some Scene {
        WindowGroup {
            Text("Menu probe")
                .onAppear { ProbeState.welcomeReady = true }
        }
        DocumentGroup(newDocument: ProbeDocument()) { _ in
            Text("Document")
                .onAppear { ProbeState.documentSceneReady = true }
        }
        .commands { ProbeCommands() }
    }
}
