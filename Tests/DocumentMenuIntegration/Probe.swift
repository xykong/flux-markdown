import AppKit
import Darwin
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

// R44 F-27: Independent background-queue monotonic watchdog (nonblocking stderr write + _exit(124))
// so a stalled synchronous AppKit dispatch (`newDocument`, menu validation) never outlives the probe.
private final class ProbeWatchdog {
    private let timer: DispatchSourceTimer

    init(timeoutSeconds: Double, label: String, onTimeout: (() -> Void)? = nil) {
        let clamped = timeoutSeconds.isFinite && timeoutSeconds > 0 ? timeoutSeconds : 20.0
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        t.schedule(deadline: .now() + clamped)
        t.setEventHandler {
            if let onTimeout {
                onTimeout()
                return
            }
            let msg = "FAIL document menu probe timed out (\(label), watchdog \(clamped)s)\n"
            let flags = fcntl(STDERR_FILENO, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK) }
            _ = msg.withCString { ptr in Darwin.write(STDERR_FILENO, ptr, strlen(ptr)) }
            Darwin._exit(124)
        }
        t.resume()
        self.timer = t
    }

    func cancel() {
        timer.cancel()
    }
}

private enum ReadinessStepResult: Equatable {
    case timedOut
    case ready
    case pending
}

/// R44 F-27: Always check the monotonic deadline BEFORE evaluating `condition()` so a late
/// transition that crosses the deadline can never be counted as timely.
private func evaluateReadinessStep(
    nowNanos: UInt64,
    deadlineNanos: UInt64,
    condition: () -> Bool
) -> ReadinessStepResult {
    if nowNanos >= deadlineNanos {
        return .timedOut
    }
    return condition() ? .ready : .pending
}

private func monotonicDeadline(afterSeconds seconds: Double, from start: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
    let clamped = max(0.001, seconds.isFinite ? seconds : 8.0)
    let delta = UInt64(clamped * 1_000_000_000.0)
    let (dl, ovf) = start.addingReportingOverflow(delta)
    return ovf ? UInt64.max : dl
}

private var activeProbeWatchdog: ProbeWatchdog?

private func waitForCondition(
    _ description: String,
    deadlineNanos: UInt64,
    nowNanos: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
    condition: @escaping () -> Bool,
    then action: @escaping () -> Void
) {
    switch evaluateReadinessStep(nowNanos: nowNanos(), deadlineNanos: deadlineNanos, condition: condition) {
    case .timedOut:
        fputs("FAIL timed out waiting for: \(description)\n", stderr)
        exit(124)
    case .ready:
        action()
        return
    case .pending:
        break
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
        waitForCondition(description, deadlineNanos: deadlineNanos, nowNanos: nowNanos, condition: condition, then: action)
    }
}

private func runDeadlineSelfTest() -> Int32 {
    // 1. Fake clock crossing the deadline boundary rejects even when condition() returns true!
    var fakeNow: UInt64 = 1_000_000_000
    let dl: UInt64 = fakeNow + 50_000_000
    var conditionCalledAfterExpiry = false
    if evaluateReadinessStep(nowNanos: fakeNow, deadlineNanos: dl, condition: { false }) != .pending {
        fputs("FAIL self-test: expected pending before deadline\n", stderr)
        return 1
    }
    fakeNow = dl
    let atBoundary = evaluateReadinessStep(nowNanos: fakeNow, deadlineNanos: dl, condition: {
        conditionCalledAfterExpiry = true
        return true
    })
    if atBoundary != .timedOut || conditionCalledAfterExpiry {
        fputs("FAIL self-test: deadline expiry must reject BEFORE evaluating readiness condition\n", stderr)
        return 1
    }
    if evaluateReadinessStep(nowNanos: dl - 1, deadlineNanos: dl, condition: { true }) != .ready {
        fputs("FAIL self-test: timely condition must return ready\n", stderr)
        return 1
    }

    // 2. Blocked synchronous callback on caller thread is still caught by independent watchdog!
    let fired = DispatchSemaphore(value: 0)
    let wd = ProbeWatchdog(timeoutSeconds: 0.15, label: "self-test-blocked-dispatch") {
        fired.signal()
    }
    defer { wd.cancel() }
    if fired.wait(timeout: .now() + 2.0) != .success {
        fputs("FAIL self-test: independent watchdog failed to fire while caller thread was blocked\n", stderr)
        return 1
    }
    print("PASS DocumentMenuIntegration deadline & watchdog self-test")
    return 0
}

@main private enum MenuProbeEntry {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            exit(runDeadlineSelfTest())
        }
        let overallTimeout: Double = {
            if let raw = ProcessInfo.processInfo.environment["FLUX_DOC_MENU_PROBE_TIMEOUT_SECONDS"],
               let val = Double(raw), val.isFinite, val > 0, val <= 120 {
                return val
            }
            return 20.0
        }()
        // Arm the independent monotonic watchdog BEFORE SwiftUI/AppKit startup and both dispatches!
        activeProbeWatchdog = ProbeWatchdog(timeoutSeconds: overallTimeout, label: "overall")
        if CommandLine.arguments.contains("--test-blocked-dispatch") {
            // Simulate a blocked synchronous main-thread dispatch; watchdog must terminate with 124.
            while true { Thread.sleep(forTimeInterval: 1.0) }
        }
        MenuProbeApp.main()
    }
}

private struct MenuProbeApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        DocumentMenuPolicy.startObserving()
        let startDeadline = monotonicDeadline(afterSeconds: 8)
        waitForCondition("welcome scene readiness", deadlineNanos: startDeadline, condition: {
            ProbeState.welcomeReady && NSApplication.shared.mainMenu != nil
        }) {
            runNegativeAndDispatchControls()
            checkMenu("welcome")
            let initialDocCount = NSDocumentController.shared.documents.count
            NSDocumentController.shared.newDocument(nil)
            // Explicitly verify a real DocumentGroup scene and NSDocument appeared before checking menu (B7-42).
            let docDeadline = monotonicDeadline(afterSeconds: 8)
            waitForCondition("document scene readiness", deadlineNanos: docDeadline, condition: {
                ProbeState.documentSceneReady
                    && NSDocumentController.shared.documents.count > initialDocCount
                    && !NSApplication.shared.windows.isEmpty
            }) {
                checkMenu("document")
                activeProbeWatchdog?.cancel()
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
