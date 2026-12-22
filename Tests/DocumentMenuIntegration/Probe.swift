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

private struct ProbeValidationError: Error {
    let message: String
}

private func validateOpenShortcut(in mainMenu: NSMenu?, requireResponderRouting: Bool) -> Result<NSMenuItem, ProbeValidationError> {
    guard let mainMenu else { return .failure(.init(message: "missing mainMenu")) }
    for topItem in mainMenu.items {
        topItem.submenu?.update()
    }
    let items = mainMenu.items.compactMap(\.submenu).flatMap(\.items)
    let exactCmdO = items.filter { item in
        let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
        return item.keyEquivalent == "o" && mask == [.command]
    }
    let anyCmdO = items.filter { item in
        let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
        return item.keyEquivalent == "o" && mask.contains(.command)
    }
    guard exactCmdO.count == 1, anyCmdO.count == 1 else {
        return .failure(.init(message: "expected exactly 1 exact Cmd+O item (exact=\(exactCmdO.count), anyCmdO=\(anyCmdO.count))"))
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

    // 3. Key-equivalent dispatch control with a disposable recording target.
    let dispatchMenu = NSMenu(title: "Main")
    let fileTop3 = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
    let fileSub3 = NSMenu(title: "File")
    let recorder = RecordingOpenTarget()
    let recItem = NSMenuItem(title: "Open…", action: #selector(RecordingOpenTarget.recordOpen(_:)), keyEquivalent: "o")
    recItem.keyEquivalentModifierMask = [.command]
    recItem.target = recorder
    fileSub3.addItem(recItem)
    fileTop3.submenu = fileSub3
    dispatchMenu.addItem(fileTop3)
    guard let cmdOEvent = NSEvent.keyEvent(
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
    ), dispatchMenu.performKeyEquivalent(with: cmdOEvent), recorder.openCount == 1 else {
        fputs("FAIL key-equivalent dispatch control for Cmd+O\n", stderr); exit(1)
    }
    print("PASS DocumentMenuIntegration controls (extra-modifier rejected, disabled rejected, Cmd+O dispatched)")
}

private func checkMenu(_ stage: String) {
    let main = NSApplication.shared.mainMenu
    DocumentMenuPolicy.reconcile(main)
    let items = main?.items.compactMap(\.submenu).flatMap(\.items) ?? []
    let recentItems = items.filter { $0.title == "Probe Recent" }
    guard recentItems.count == 1 else {
        fputs("FAIL document menu: \(stage) expected 1 Probe Recent submenu (found \(recentItems.count))\n", stderr)
        exit(1)
    }
    switch validateOpenShortcut(in: main, requireResponderRouting: true) {
    case .success:
        print("PASS SwiftUI document menu: \(stage), one enabled exact Cmd+O (-> openDocument: with responder) and one Recent")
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
