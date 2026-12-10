import XCTest
import AppKit

@MainActor
final class TabMRUSwitchingTests: XCTestCase {

    // MARK: - Preference

    func testPreferenceDefaultsToEnabledAndRespectsUserToggle() throws {
        let suite = "TabMRUSwitchingTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(TabMRUSwitching.isEnabled(in: defaults))

        defaults.set(false, forKey: TabMRUSwitching.preferenceKey)
        XCTAssertFalse(TabMRUSwitching.isEnabled(in: defaults))

        defaults.set(true, forKey: TabMRUSwitching.preferenceKey)
        XCTAssertTrue(TabMRUSwitching.isEnabled(in: defaults))
    }

    // MARK: - Pure MRU State Machine (Issue #83 exact scenario)

    func testIssue83TenTabHoldCtrlForwardAndReverseSession() {
        var engine = TabMRUOrdering<Int>()
        let live = Array(1...10)

        // User viewed Tab 5, then Tab 10, then Tab 1.
        engine.recordActivation(5)
        engine.recordActivation(10)
        engine.recordActivation(1)

        var selected = 1
        XCTAssertEqual(Array(engine.ordered(live: live, selected: selected).prefix(3)), [1, 10, 5])

        // Hold Ctrl + press Tab -> Tab 10
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 10)
        XCTAssertNotNil(engine.session)

        // Keep holding Ctrl + press Tab -> Tab 5
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 5)

        // Keep holding Ctrl + press Shift+Tab -> back to Tab 10
        selected = engine.step(live: live, selected: selected, backward: true, holdModifier: true)!
        XCTAssertEqual(selected, 10)

        // Release Ctrl -> commit Tab 10 to front; previous Tab 1 is second, Tab 5 is third
        let committed = engine.commit(live: live)
        XCTAssertEqual(committed, 10)
        XCTAssertNil(engine.session)
        XCTAssertEqual(Array(engine.ordered(live: live, selected: selected).prefix(3)), [10, 1, 5])
    }

    func testQuickTapPingPongsBetweenTwoMostRecentTabs() {
        var engine = TabMRUOrdering<Int>()
        let live = [1, 2, 3, 4]
        engine.recordActivation(2)
        engine.recordActivation(4)

        var selected = 4
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 2)
        _ = engine.commit(live: live)

        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 4)
        _ = engine.commit(live: live)

        XCTAssertEqual(Array(engine.ordered(live: live, selected: selected).prefix(2)), [4, 2])
    }

    func testWrapAroundForwardAndBackwardAcrossAllTabs() {
        var engine = TabMRUOrdering<Int>()
        let live = [1, 2, 3]
        engine.recordActivation(2)
        engine.recordActivation(3)
        engine.recordActivation(1)
        // Order: [1, 3, 2]

        var selected = 1
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 3)
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 2)
        selected = engine.step(live: live, selected: selected, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 1)
        // Reverse from index 0 wraps to last (2)
        selected = engine.step(live: live, selected: selected, backward: true, holdModifier: true)!
        XCTAssertEqual(selected, 2)
    }

    func testUnvisitedTabsUseDeterministicVisualOrderTieBreaker() {
        var engine = TabMRUOrdering<Int>()
        let live = [10, 20, 30, 40]
        engine.recordActivation(30)
        XCTAssertEqual(engine.ordered(live: live, selected: 30), [30, 10, 20, 40])
    }

    func testEscapeCancelsSessionAndPreservesOriginalMRUOrder() {
        var engine = TabMRUOrdering<Int>()
        let live = [1, 2, 3]
        engine.recordActivation(2)
        engine.recordActivation(3)
        engine.recordActivation(1)
        let before = engine.ordered(live: live, selected: 1)

        let stepped = engine.step(live: live, selected: 1, backward: false, holdModifier: true)
        XCTAssertEqual(stepped, 3)

        let restored = engine.cancel(live: live)
        XCTAssertEqual(restored, 1)
        XCTAssertNil(engine.session)
        XCTAssertEqual(engine.ordered(live: live, selected: 1), before)
    }

    func testNonHeldTriggerCommitsImmediatelyWithoutLeavingDanglingSession() {
        var engine = TabMRUOrdering<Int>()
        let live = [1, 2, 3]
        engine.recordActivation(2)
        engine.recordActivation(1)

        let target = engine.step(live: live, selected: 1, backward: false, holdModifier: false)
        XCTAssertEqual(target, 2)
        XCTAssertNil(engine.session)
        XCTAssertEqual(Array(engine.ordered(live: live, selected: 2).prefix(2)), [2, 1])
    }

    func testClosingTabMidSessionPrunesSafelyWithoutSkippingRemainingTabs() {
        var engine = TabMRUOrdering<Int>()
        var live = [1, 2, 3, 4]
        engine.recordActivation(4)
        engine.recordActivation(3)
        engine.recordActivation(2)
        engine.recordActivation(1)
        // Snapshot: [1, 2, 3, 4]

        // Step to 2 (cursor 1)
        var selected = engine.step(live: live, selected: 1, backward: false, holdModifier: true)!
        XCTAssertEqual(selected, 2)

        // Close 2 externally while Ctrl is still held; AppKit selects 3
        live.removeAll { $0 == 2 }
        engine.recordClose(2)
        selected = 3

        // Next forward step from pruned [1, 3, 4] anchored at 3 -> 4 (never crashes or returns 2)
        let next = engine.step(live: live, selected: selected, backward: false, holdModifier: true)
        XCTAssertEqual(next, 4)
        XCTAssertTrue(live.contains(next!))
    }

    func testRecencySurvivesGroupSplitMergeAndVisualReorder() {
        var engine = TabMRUOrdering<Int>()
        engine.recordActivation(1)
        engine.recordActivation(2)
        engine.recordActivation(3)
        engine.recordActivation(4)

        // Split into two windows: group A [1, 3] (selected 3), group B [2, 4] (selected 4)
        XCTAssertEqual(engine.ordered(live: [1, 3], selected: 3), [3, 1])
        XCTAssertEqual(engine.ordered(live: [2, 4], selected: 4), [4, 2])

        // Merge back with visually reordered tab bar [4, 1, 2, 3], selected 2
        XCTAssertEqual(engine.ordered(live: [4, 1, 2, 3], selected: 2), [2, 4, 3, 1])
    }

    func testExternalActivationTerminatesActiveSession() {
        var engine = TabMRUOrdering<Int>()
        let live = [1, 2, 3]
        engine.recordActivation(2)
        engine.recordActivation(1)

        _ = engine.step(live: live, selected: 1, backward: false, holdModifier: true)
        XCTAssertNotNil(engine.session)

        // User clicks tab 3 while Ctrl is still held
        engine.recordActivation(3)
        XCTAssertNil(engine.session)
        XCTAssertEqual(engine.ordered(live: live, selected: 3), [3, 1, 2])
    }

    func testRandomizedModelPropertyInvariantsHoldAcross500Operations() {
        var engine = TabMRUOrdering<Int>()
        var nextID = 1
        var groups: [[Int]] = [[1, 2, 3], [4, 5]]
        nextID = 6
        var selectedByGroup: [Int] = [1, 4]
        var activeGroupIndex = 0
        var rng = SplitMix64(seed: 0x5EED_0083)

        engine.recordActivation(1)

        for _ in 0..<500 {
            let op = rng.next() % 10
            switch op {
            case 0: // Open new tab in active group
                let id = nextID
                nextID += 1
                groups[activeGroupIndex].append(id)
                selectedByGroup[activeGroupIndex] = id
                engine.recordActivation(id)
            case 1: // Click random tab in active group
                let live = groups[activeGroupIndex]
                if let pick = live[safe: Int(rng.next() % UInt64(live.count))] {
                    selectedByGroup[activeGroupIndex] = pick
                    engine.recordActivation(pick)
                }
            case 2, 3: // Step forward / backward (hold Ctrl)
                let live = groups[activeGroupIndex]
                let backward = (op == 3)
                let result = engine.step(live: live, selected: selectedByGroup[activeGroupIndex], backward: backward, holdModifier: true)
                if live.count >= 2 {
                    let chosen = try! XCTUnwrap(result)
                    XCTAssertTrue(live.contains(chosen), "Stepped target must belong to live tab group")
                    selectedByGroup[activeGroupIndex] = chosen
                } else {
                    XCTAssertNil(result)
                }
            case 4: // Commit session
                let live = groups[activeGroupIndex]
                if let committed = engine.commit(live: live) {
                    XCTAssertTrue(live.contains(committed))
                }
                XCTAssertNil(engine.session)
            case 5: // Cancel session (Esc)
                let live = groups[activeGroupIndex]
                if let restored = engine.cancel(live: live) {
                    XCTAssertTrue(live.contains(restored))
                    selectedByGroup[activeGroupIndex] = restored
                }
                XCTAssertNil(engine.session)
            case 6: // Close a tab if group has > 1
                if groups[activeGroupIndex].count > 1 {
                    let idx = Int(rng.next() % UInt64(groups[activeGroupIndex].count))
                    let removed = groups[activeGroupIndex].remove(at: idx)
                    engine.recordClose(removed)
                    if selectedByGroup[activeGroupIndex] == removed {
                        selectedByGroup[activeGroupIndex] = groups[activeGroupIndex][0]
                    }
                }
            case 7: // Move a tab between groups
                if groups[activeGroupIndex].count > 1 {
                    let other = 1 - activeGroupIndex
                    let moved = groups[activeGroupIndex].removeLast()
                    groups[other].append(moved)
                    if selectedByGroup[activeGroupIndex] == moved {
                        selectedByGroup[activeGroupIndex] = groups[activeGroupIndex][0]
                    }
                }
            case 8: // Visual reorder within active group
                groups[activeGroupIndex].reverse()
            default: // Switch active window group
                activeGroupIndex = 1 - activeGroupIndex
                engine.recordActivation(selectedByGroup[activeGroupIndex])
            }

            // Global invariants after every step
            let live = groups[activeGroupIndex]
            let ordered = engine.ordered(live: live, selected: selectedByGroup[activeGroupIndex])
            XCTAssertEqual(ordered.count, live.count)
            XCTAssertEqual(Set(ordered), Set(live))
            if let sel = live.first(where: { $0 == selectedByGroup[activeGroupIndex] }) {
                XCTAssertEqual(ordered.first, sel)
            }
        }
    }

    // MARK: - Shortcut Event Classification

    func testShortcutClassifierHandlesTabBackTabCapsLockAndRejectsConflicts() throws {
        func key(_ keyCode: UInt16, chars: String, ign: String? = nil, mods: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: 0, context: nil, characters: chars,
                charactersIgnoringModifiers: ign ?? chars, isARepeat: false, keyCode: keyCode
            ))
        }
        func flags(_ mods: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: 0, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59
            ))
        }

        // Forward & Backward (including BackTab U+0019 and CapsLock)
        XCTAssertEqual(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.control]), sessionActive: false), .stepForward)
        XCTAssertEqual(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.control, .capsLock]), sessionActive: false), .stepForward)
        XCTAssertEqual(TabMRUShortcut.action(for: try key(48, chars: "\u{19}", ign: "\u{19}", mods: [.control, .shift]), sessionActive: false), .stepBackward)
        XCTAssertEqual(TabMRUShortcut.action(for: try key(48, chars: "\u{19}", ign: "\t", mods: [.control, .shift, .capsLock]), sessionActive: true), .stepBackward)

        // Must NOT steal plain Tab, Shift+Tab, Cmd+Tab, Opt+Tab, Ctrl+Cmd+Tab, Ctrl+Opt+Tab
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: []), sessionActive: false))
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\u{19}", mods: [.shift]), sessionActive: false))
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.command]), sessionActive: false))
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.option]), sessionActive: false))
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.control, .command]), sessionActive: false))
        XCTAssertNil(TabMRUShortcut.action(for: try key(48, chars: "\t", mods: [.control, .option]), sessionActive: false))

        // Escape cancels ONLY when session is active
        XCTAssertNil(TabMRUShortcut.action(for: try key(53, chars: "\u{1b}", mods: []), sessionActive: false))
        XCTAssertEqual(TabMRUShortcut.action(for: try key(53, chars: "\u{1b}", mods: [.control]), sessionActive: true), .cancel)

        // FlagsChanged commits ONLY when Control is released during an active session
        XCTAssertNil(TabMRUShortcut.action(for: try flags([.control]), sessionActive: true))
        XCTAssertNil(TabMRUShortcut.action(for: try flags([.control, .shift]), sessionActive: true))
        XCTAssertEqual(TabMRUShortcut.action(for: try flags([]), sessionActive: true), .commitOnModifierRelease)
        XCTAssertNil(TabMRUShortcut.action(for: try flags([]), sessionActive: false))
    }

    // MARK: - Live AppKit NSWindowTabGroup Integration

    func testControllerCyclesRealNSWindowTabGroupWithoutBreakingPositionalNavigation() throws {
        let suite = "TabMRUControllerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = TabMRUController(store: defaults, observeNotifications: false)
        let w1 = makeTestWindow("Tab 1")
        let w2 = makeTestWindow("Tab 2")
        let w3 = makeTestWindow("Tab 3")
        defer { [w1, w2, w3].forEach { $0.close() } }

        w1.addTabbedWindow(w2, ordered: .above)
        w1.addTabbedWindow(w3, ordered: .above)
        let group = try XCTUnwrap(w1.tabGroup)
        XCTAssertEqual(group.windows.count, 3)

        // Record activation order: w2 -> w3 -> w1
        group.selectedWindow = w2; controller.recordActivation(w2)
        group.selectedWindow = w3; controller.recordActivation(w3)
        group.selectedWindow = w1; controller.recordActivation(w1)

        // Step 1 (hold Ctrl): w1 -> w3
        XCTAssertTrue(controller.step(in: group, backward: false, holdModifier: true))
        XCTAssertTrue(group.selectedWindow === w3)

        // Step 2 (hold Ctrl): w3 -> w2
        XCTAssertTrue(controller.step(in: group, backward: false, holdModifier: true))
        XCTAssertTrue(group.selectedWindow === w2)

        // Reverse (hold Ctrl + Shift): w2 -> w3
        XCTAssertTrue(controller.step(in: group, backward: true, holdModifier: true))
        XCTAssertTrue(group.selectedWindow === w3)

        // Release Ctrl -> commit w3
        controller.commitActiveSession()
        XCTAssertFalse(controller.hasActiveSession)

        // Next Ctrl+Tab jumps back to w1 (most recently viewed before w3)
        XCTAssertTrue(controller.step(in: group, backward: false, holdModifier: true))
        XCTAssertTrue(group.selectedWindow === w1)

        // Esc cancels back to w3
        XCTAssertTrue(controller.cancelActiveSession())
        XCTAssertTrue(group.selectedWindow === w3)
    }

    // MARK: - DocumentMenuPolicy Window Tab Menu Matrix

    func testWindowMenuReconciliationMatrixRespectsMRUSettingAndCustomShortcuts() {
        let main = NSMenu()
        let winTop = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let winMenu = NSMenu(title: "Window")
        winTop.submenu = winMenu
        main.addItem(winTop)

        let prevTab = NSMenuItem(title: "Show Previous Tab", action: #selector(NSWindow.selectPreviousTab(_:)), keyEquivalent: "\t")
        prevTab.keyEquivalentModifierMask = [.control, .shift]
        let nextTab = NSMenuItem(title: "Show Next Tab", action: #selector(NSWindow.selectNextTab(_:)), keyEquivalent: "\t")
        nextTab.keyEquivalentModifierMask = [.control]
        winMenu.addItem(prevTab)
        winMenu.addItem(nextTab)

        // 1. MRU ON with uncustomized Show Previous/Next Tab -> moves positional to Cmd+{ / Cmd+}, assigns Ctrl+Tab to MRU items
        DocumentMenuPolicy.reconcile(main, mruEnabled: true)
        let nextRecent = winMenu.items.first { $0.action == #selector(TabMRUController.selectNextRecentTab(_:)) }
        let prevRecent = winMenu.items.first { $0.action == #selector(TabMRUController.selectPreviousRecentTab(_:)) }
        XCTAssertNotNil(nextRecent)
        XCTAssertNotNil(prevRecent)
        XCTAssertEqual(nextRecent?.keyEquivalent, "\t")
        XCTAssertEqual(nextRecent?.keyEquivalentModifierMask, [.control])
        XCTAssertEqual(prevRecent?.keyEquivalent, "\t")
        XCTAssertEqual(prevRecent?.keyEquivalentModifierMask, [.control, .shift])
        XCTAssertEqual(prevTab.keyEquivalent, "{")
        XCTAssertEqual(prevTab.keyEquivalentModifierMask, [.command])
        XCTAssertEqual(nextTab.keyEquivalent, "}")
        XCTAssertEqual(nextTab.keyEquivalentModifierMask, [.command])

        // Idempotent on second pass
        let countAfterOn = winMenu.items.count
        DocumentMenuPolicy.reconcile(main, mruEnabled: true)
        XCTAssertEqual(winMenu.items.count, countAfterOn)

        // 2. MRU OFF -> clears MRU shortcuts and restores positional Ctrl+Tab / Ctrl+Shift+Tab
        DocumentMenuPolicy.reconcile(main, mruEnabled: false)
        XCTAssertEqual(nextRecent?.keyEquivalent, "")
        XCTAssertEqual(prevRecent?.keyEquivalent, "")
        XCTAssertEqual(prevTab.keyEquivalent, "\t")
        XCTAssertEqual(prevTab.keyEquivalentModifierMask, [.control, .shift])
        XCTAssertEqual(nextTab.keyEquivalent, "\t")
        XCTAssertEqual(nextTab.keyEquivalentModifierMask, [.control])

        // 3. User-remapped Show Previous/Next Tab (like @maprihoda's Opt+Cmd+Left/Right) is NEVER overwritten!
        prevTab.keyEquivalent = "\u{F702}"
        prevTab.keyEquivalentModifierMask = [.option, .command]
        nextTab.keyEquivalent = "\u{F703}"
        nextTab.keyEquivalentModifierMask = [.option, .command]

        DocumentMenuPolicy.reconcile(main, mruEnabled: true)
        XCTAssertEqual(prevTab.keyEquivalent, "\u{F702}")
        XCTAssertEqual(prevTab.keyEquivalentModifierMask, [.option, .command])
        XCTAssertEqual(nextTab.keyEquivalent, "\u{F703}")
        XCTAssertEqual(nextTab.keyEquivalentModifierMask, [.option, .command])
        XCTAssertEqual(nextRecent?.keyEquivalent, "\t")
        XCTAssertEqual(nextRecent?.keyEquivalentModifierMask, [.control])

        // Toggling OFF must also keep user's remapped shortcuts untouched!
        DocumentMenuPolicy.reconcile(main, mruEnabled: false)
        XCTAssertEqual(prevTab.keyEquivalent, "\u{F702}")
        XCTAssertEqual(prevTab.keyEquivalentModifierMask, [.option, .command])
        XCTAssertEqual(nextTab.keyEquivalent, "\u{F703}")
        XCTAssertEqual(nextTab.keyEquivalentModifierMask, [.option, .command])
    }

    func testTabMRULocalizationsPresentAcrossAllSixLanguages() throws {
        let root = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let requiredKeys = [
            "Switch tabs in recently used order with Control-Tab",
            "Hold Control and press Tab or Shift-Tab to move through tabs by recency. Show Previous/Next Tab continues to follow tab bar order.",
            "Show Next Recent Tab",
            "Show Previous Recent Tab"
        ]
        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            let url = root.appendingPathComponent("Sources/Markdown/\(lang).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String], "Failed to parse \(url.path)")
            for key in requiredKeys {
                let value = try XCTUnwrap(dict[key], "Missing key '\(key)' in \(lang)")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty value for '\(key)' in \(lang)")
            }
        }
    }

    // MARK: - Helpers

    private func makeTestWindow(_ title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        return window
    }
}

private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
