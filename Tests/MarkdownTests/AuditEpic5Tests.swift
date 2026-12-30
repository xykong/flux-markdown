import XCTest
import AppKit
import Combine
import WebKit

final class AuditEpic5Tests: XCTestCase {

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testWindowAccessorCoordinatorDoesNotRetainNSWindow() {
        let coordinator = WindowAccessor.Coordinator()
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            weakWindow = window
            coordinator.monitor(window: window, startupPhase: .settled)
        }
        XCTAssertNil(weakWindow, "WindowAccessor.Coordinator must hold NSWindow weakly and not capture it strongly in NotificationCenter observers.")
    }

    @MainActor
    func testPreviewViewControllerDeallocatesCleanlyAfterCleanup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit5-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "com.fluxmarkdown.test.audit5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: dir.appendingPathComponent("prefs.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            history: nil
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        let prevPrefs = PreviewViewController.defaultAppearancePreferencesProvider
        let prevBoot = PreviewViewController.localizationBootstrapper
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        defer {
            PreviewViewController.defaultAppearancePreferencesProvider = prevPrefs
            PreviewViewController.localizationBootstrapper = prevBoot
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        weak var weakController: PreviewViewController?
        autoreleasepool {
            let controller = PreviewViewController()
            weakController = controller
            _ = controller.view
            controller.viewWillDisappear()
        }
        let deadline = Date().addingTimeInterval(1.5)
        while weakController != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(weakController, "PreviewViewController must remove all registered WKScriptMessageHandlers (including readingJourney and diagramAction) on cleanup so it deallocates without leaking.")
    }

    func testQuickLookUsesSharedWebRendererHostForHandlersPreferencesAndNavigation() throws {
        let quickLookSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/MarkdownPreview/PreviewViewController.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(quickLookSource.contains("WebRendererHost.registerMessageHandlers"),
                      "QuickLook must register handlers via WebRendererHost.")
        XCTAssertTrue(quickLookSource.contains("WebRendererHost.removeMessageHandlers"),
                      "QuickLook must remove all handlers via WebRendererHost.")
        XCTAssertTrue(quickLookSource.contains("WebRendererHost.applyRenderingPreferences"),
                      "QuickLook must forward enableMermaid/enableKatex/enableEmoji/enableTypst/codeHighlightTheme via WebRendererHost.")
        XCTAssertTrue(quickLookSource.contains("WebRendererHost.allowsNonLinkNavigation"),
                      "QuickLook decidePolicyFor must enforce WebRendererHost.allowsNonLinkNavigation.")
        XCTAssertTrue(quickLookSource.contains("PreviewFileReader.readTail(url, window: limit, previous:"),
                      "QuickLook Follow polling must pass the previous snapshot for O(delta) tail scanning.")
    }

    func testSettingsViewCoversAllAppLocalizationsAndUsesValidSFSymbols() throws {
        let root = projectRoot()
        let settingsSource = try String(
            contentsOf: root.appendingPathComponent("Sources/Markdown/SettingsView.swift"),
            encoding: .utf8
        )

        // Every .lproj bundled in Sources/Markdown must be selectable in SettingsView.
        let lprojDirs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Sources/Markdown").path)
            .filter { $0.hasSuffix(".lproj") }
            .map { String($0.dropLast(".lproj".count)) }
        XCTAssertTrue(lprojDirs.contains("es"))
        for lproj in lprojDirs {
            let expectedValue = lproj == "zh-Hans" ? "zh" : lproj
            XCTAssertTrue(
                settingsSource.contains("value: \"\(expectedValue)\""),
                "SettingsView language picker is missing value \"\(expectedValue)\" for \(lproj).lproj"
            )
        }

        // Every SF Symbol referenced in SettingsView must exist on macOS.
        let regex = try NSRegularExpression(pattern: #"(?:icon:|systemName:|return)\s*"([a-z0-9]+(?:\.[a-z0-9]+)*)""#)
        let fullRange = NSRange(settingsSource.startIndex..<settingsSource.endIndex, in: settingsSource)
        let nonSymbolTokens: Set<String> = ["system", "en", "de", "fr", "es", "zh", "ar", "default", "github", "monokai", "general", "appearance", "rendering", "editor"]
        var checkedSymbols = 0
        for match in regex.matches(in: settingsSource, range: fullRange) {
            guard let r = Range(match.range(at: 1), in: settingsSource) else { continue }
            let name = String(settingsSource[r])
            if nonSymbolTokens.contains(name) { continue }
            checkedSymbols += 1
            XCTAssertNotNil(
                NSImage(systemSymbolName: name, accessibilityDescription: nil),
                "SF Symbol \"\(name)\" in SettingsView.swift does not resolve to an NSImage on macOS."
            )
        }
        XCTAssertGreaterThan(checkedSymbols, 8)
    }

    private func validateSyncedLocalizedValue(
        key: String,
        lang: String,
        appDict: [String: String],
        qlDict: [String: String]
    ) -> String? {
        guard let appValue = appDict[key] else {
            return "Markdown/\(lang).lproj missing required synced key '\(key)'"
        }
        guard let qlValue = qlDict[key] else {
            return "MarkdownPreview/\(lang).lproj missing required synced key '\(key)'"
        }
        if appValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Markdown/\(lang).lproj has empty translation for '\(key)'"
        }
        if qlValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "MarkdownPreview/\(lang).lproj has empty translation for '\(key)'"
        }
        if qlValue != appValue {
            return "Translation drift in \(lang) for '\(key)': app='\(appValue)' vs ql='\(qlValue)'"
        }
        return nil
    }

    func testLocalizationParityAndNoCommentKeys() throws {
        let root = projectRoot()
        let langs = ["en", "de", "fr", "es", "zh-Hans", "ar"]
        let requiredSharedKeys = [
            "Cancel", "Diagnostic report", "Light", "Dark", "System",
            "Rich Text", "Markdown Source", "Plain Text", "Clear Menu",
        ]
        let syncedErrorKey = "Could not save the report. You can copy it instead."

        for lang in langs {
            let appURL = root.appendingPathComponent("Sources/Markdown/\(lang).lproj/Localizable.strings")
            let qlURL = root.appendingPathComponent("Sources/MarkdownPreview/\(lang).lproj/Localizable.strings")
            let appDict = try XCTUnwrap(NSDictionary(contentsOf: appURL) as? [String: String], "Invalid plist: \(appURL.path)")
            let qlDict = try XCTUnwrap(NSDictionary(contentsOf: qlURL) as? [String: String], "Invalid plist: \(qlURL.path)")

            XCTAssertNil(appDict["Context menu search item"], "\(lang) still has comment-as-key 'Context menu search item'")
            XCTAssertNil(appDict["Search menu item"], "\(lang) still has comment-as-key 'Search menu item'")

            for key in requiredSharedKeys {
                let appShared = try XCTUnwrap(appDict[key], "Markdown/\(lang).lproj missing shared key '\(key)'")
                let qlShared = try XCTUnwrap(qlDict[key], "MarkdownPreview/\(lang).lproj missing shared key '\(key)'")
                XCTAssertFalse(appShared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               "Markdown/\(lang).lproj has empty shared key '\(key)'")
                XCTAssertFalse(qlShared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               "MarkdownPreview/\(lang).lproj has empty shared key '\(key)'")
            }
            // T-F23: Unwrap and verify non-empty trimmed translations in BOTH targets before comparing equality.
            let appSynced = try XCTUnwrap(appDict[syncedErrorKey], "Markdown/\(lang).lproj missing synced key '\(syncedErrorKey)'")
            let qlSynced = try XCTUnwrap(qlDict[syncedErrorKey], "MarkdownPreview/\(lang).lproj missing synced key '\(syncedErrorKey)'")
            XCTAssertFalse(appSynced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(qlSynced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertNil(validateSyncedLocalizedValue(key: syncedErrorKey, lang: lang, appDict: appDict, qlDict: qlDict))
            XCTAssertEqual(qlSynced, appSynced, "Translation drift in \(lang) for '\(syncedErrorKey)'")
        }

        // T-F23 negative controls: simultaneous deletion, simultaneous empty strings, and one-sided drift MUST fail!
        XCTAssertNotNil(validateSyncedLocalizedValue(key: syncedErrorKey, lang: "fr", appDict: [:], qlDict: [:]),
                        "T-F23: Simultaneous deletion from both dictionaries must fail parity check")
        XCTAssertNotNil(validateSyncedLocalizedValue(key: syncedErrorKey, lang: "fr", appDict: [syncedErrorKey: "   \n"], qlDict: [syncedErrorKey: "   \n"]),
                        "T-F23: Simultaneous whitespace-only translations must fail parity check")
        XCTAssertNotNil(validateSyncedLocalizedValue(key: syncedErrorKey, lang: "fr", appDict: [syncedErrorKey: "A"], qlDict: [syncedErrorKey: "B"]),
                        "T-F23: One-sided translation drift must fail parity check")
    }

    func testMarkdownAppScopesViewModePerWindowAndRemovesDeadToastAndPollingTimer() throws {
        let source = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Markdown/MarkdownApp.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains("private struct ToolbarFeedbackToast: View"),
                       "Dead SwiftUI ToolbarFeedbackToast must be removed.")
        XCTAssertFalse(source.contains("preferenceObservationTimer"),
                       "Redundant 10-second polling timer in AppDelegate must be removed.")
        XCTAssertFalse(source.contains(".focusedSceneValue"),
                       "MarkdownApp must not use macOS 12-only .focusedSceneValue (deploymentTarget is macOS 11.0).")
        XCTAssertTrue(source.contains("DocumentViewModeContext") && source.contains("DocumentViewModeSelection"),
                      "ViewMode should be scoped per document window via macOS 11-compatible DocumentViewModeSelection.")
        XCTAssertEqual(source.components(separatedBy: "showToolbarToast(reloadSuccessToastMessage)").count - 1, 1,
                       "Reload toast should only fire after ToolbarFeedbackObserver confirms actual reload success.")
    }

    func testFeedbackNotifiedIDsEvictsOldestInOrder() {
        var log: [String] = []
        for i in 1...1005 {
            log = FeedbackFollowUpController.appendNotifiedID("reply-\(i)", to: log, limit: 1000)
        }
        XCTAssertEqual(log.count, 1000)
        XCTAssertEqual(log.first, "reply-6")
        XCTAssertEqual(log.last, "reply-1005")
        // Inserting an already-present ID does not duplicate it.
        let deduped = FeedbackFollowUpController.appendNotifiedID("reply-1005", to: log, limit: 1000)
        XCTAssertEqual(deduped.count, 1000)
        XCTAssertEqual(deduped.last, "reply-1005")
    }

    func testObservePreferenceChangesEmitsObjectWillChangeForNonAppearanceKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pref-obs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("preferences.plist")
        let suiteName = "AuditEpic5Prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writerStore = SharedPreferenceStore(fileURL: fileURL, alwaysReload: false)
        let readerStore = SharedPreferenceStore(fileURL: fileURL, alwaysReload: true)
        let history = SettingsHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        let pref = AppearancePreference(sharedStore: readerStore, localStore: defaults, migrateFromAppGroup: false, history: history)

        var emitted = 0
        let cancellable = pref.objectWillChange.sink { _ in emitted += 1 }
        defer { cancellable.cancel() }

        writerStore.set(18.0, forKey: "baseFontSize")
        writerStore.synchronize()
        pref.observePreferenceChanges()
        XCTAssertGreaterThan(emitted, 0, "External change to baseFontSize should emit objectWillChange.")
        XCTAssertEqual(pref.baseFontSize, 18.0)
    }

    func testLocalizationManagerConcurrentApplyIsThreadSafe() {
        let group = DispatchGroup()
        for i in 0..<40 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let code = (i % 2 == 0) ? "en" : "system"
                LocalizationManager.apply(languageCode: code)
                _ = NSLocalizedString("Cancel", comment: "")
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        LocalizationManager.apply(languageCode: "system")
    }

    func testDocumentViewModeSelectionTracksPerWindowModeIndependently() {
        let selection = DocumentViewModeSelection(observeWindows: false)
        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let winB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        winB.isReleasedWhenClosed = false
        defer {
            selection.select(nil)
            selection.unregister(winA)
            selection.unregister(winB)
            winA.close()
            winB.close()
        }

        var modeA = false
        var modeB = true
        selection.register(isSource: modeA, toggle: { [weak selection, weak winA] in
            modeA.toggle()
            if let selection, let winA {
                selection.register(isSource: modeA, toggle: {}, for: winA)
            }
        }, for: winA)
        selection.register(isSource: modeB, toggle: { [weak selection, weak winB] in
            modeB.toggle()
            if let selection, let winB {
                selection.register(isSource: modeB, toggle: {}, for: winB)
            }
        }, for: winB)

        XCTAssertNil(selection.isSourceMode)

        selection.select(winA)
        XCTAssertEqual(selection.isSourceMode, false)
        selection.toggleActiveWindow()
        XCTAssertEqual(modeA, true)
        XCTAssertEqual(modeB, true, "Toggling Window A must not affect Window B.")
        XCTAssertEqual(selection.isSourceMode, true)

        selection.select(winB)
        XCTAssertEqual(selection.isSourceMode, true)
        selection.select(nil)
        XCTAssertNil(selection.isSourceMode)
    }

    func testSharedPreferenceStoreClearsCacheWhenFileDeleted() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pref-del-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("preferences.plist")
        let writer = SharedPreferenceStore(fileURL: fileURL, alwaysReload: false)
        let reader = SharedPreferenceStore(fileURL: fileURL, alwaysReload: true)

        writer.set("dark", forKey: "appearanceMode")
        writer.synchronize()
        XCTAssertEqual(reader.string(forKey: "appearanceMode"), "dark")

        try FileManager.default.removeItem(at: fileURL)
        XCTAssertNil(reader.string(forKey: "appearanceMode"), "Deleted preference plist must clear cached values.")
    }
}
