import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Exercise SwiftUI's real DocumentGroup menu injection in a disposable app.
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
            Menu("Probe Recent") { Button(NSLocalizedString("Clear Menu",comment:"")) {} }
        }
    }
}
private enum ProbeState {
    static var welcomeReady = false
    static var documentSceneReady = false
}

private func checkMenu(_ stage: String) {
    let main = NSApplication.shared.mainMenu
    DocumentMenuPolicy.reconcile(main)
    let items = main?.items.compactMap(\.submenu).flatMap(\.items) ?? []
    let openShortcutItems = items.filter { $0.keyEquivalent == "o" && $0.keyEquivalentModifierMask.contains(.command) }
    let recentItems = items.filter { $0.title == "Probe Recent" }
    // Verify the SAME single NSMenuItem carries BOTH Cmd+O and openDocument: (B7-42).
    guard openShortcutItems.count == 1,
          openShortcutItems[0].action == #selector(NSDocumentController.openDocument(_:)),
          recentItems.count == 1 else {
        fputs("FAIL document menu: \(stage)\n", stderr); exit(1)
    }
    print("PASS SwiftUI document menu: \(stage), one Open (Cmd+O -> openDocument:) and one Recent")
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
