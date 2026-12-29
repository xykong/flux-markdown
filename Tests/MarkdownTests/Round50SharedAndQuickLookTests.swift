import Foundation
import XCTest

final class Round50SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r50-shared")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
    }

    override func tearDown() {
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    // MARK: - F-01 (P2): Corrupt or oversized shared preferences preserve saved AppleLanguages override during cold GUI bootstrap

    func testF01_CorruptAndOversizedSharedPreferencesPreserveAppleLanguagesAndMarkStartupUnavailable() throws {
        let cases: [(label: String, payload: Data)] = [
            ("corrupt", Data("<<<not-a-valid-plist>>>".utf8)),
            (
                "oversized",
                try {
                    let pad = String(repeating: "A", count: SharedPreferenceStore.maxPreferenceFileBytes + 4096)
                    let dict: [String: Any] = ["uiLanguage": "fr", "padding": pad]
                    return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
                }()
            ),
        ]

        for (label, payload) in cases {
            let subDir = isolation.rootDirectory.appendingPathComponent("f01-\(label)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let plistURL = subDir.appendingPathComponent("prefs.plist")
            let historyURL = subDir.appendingPathComponent("settings-history.json")
            try payload.write(to: plistURL, options: .atomic)

            // Seed prior successful launch override: French (`AppleLanguages = ["fr"]`).
            let suiteName = "com.xykong.Markdown.test.r50.\(label).\(UUID().uuidString)"
            let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
            isolatedDefaults.set(["fr"], forKey: "AppleLanguages")
            LocalizationManager.resetForTesting(defaults: isolatedDefaults)
            let hydratedLangExp = expectation(description: "hydrate AppleLanguages \(label)")
            LocalizationManager.hydratePersistedLaunchPreferenceAsync(defaults: isolatedDefaults) { _ in
                hydratedLangExp.fulfill()
            }
            wait(for: [hydratedLangExp], timeout: 2.0)
            let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
                .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
            LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }

            // 1) Deferred cold GUI launch (matching production main.swift):
            let deferredStore = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: true)
            let history = SettingsHistoryStore(fileURL: historyURL, appVersion: "1.0.0", deferInitialDiskLoad: false)
            let pref = AppearancePreference(
                sharedStore: deferredStore,
                localStore: isolatedDefaults,
                migrateFromAppGroup: false,
                history: history,
                reportSaveFailures: false,
                useCachedInitialRead: true,
                deferHostBootstrap: false
            )
            var localApplied: [String] = []
            var observedApplied: [String] = []
            pref.applyLocalLanguage = { code in
                localApplied.append(code)
                LocalizationManager.apply(languageCode: code)
                LocalizationManager.applyAppleLanguages(for: code, defaults: isolatedDefaults)
            }
            pref.applyObservedLanguage = { code in
                observedApplied.append(code)
                LocalizationManager.apply(languageCode: code)
            }

            let earlyLang = pref.bootstrapUILanguage
            XCTAssertEqual(earlyLang, "fr", "\(label): Early bootstrap must preserve persisted French override")
            XCTAssertFalse(pref.hasAuthoritativeDiskSnapshot)
            LocalizationManager.bootstrap(
                initialPreference: earlyLang,
                preservePersistedOverride: !pref.hasAuthoritativeDiskSnapshot
            )
            XCTAssertEqual(LocalizationManager.launchPreference, "fr")
            XCTAssertEqual(LocalizationManager.activeLanguage, "fr")
            XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["fr"])

            pref.startDiagnosticSession(environment: ["appVersion": "1.0.0", "languagePreference": earlyLang])

            let bootDone = expectation(description: "deferred bootstrap \(label)")
            pref.startAsyncHostBootstrap(migrateFromAppGroup: false) {
                bootDone.fulfill()
            }
            wait(for: [bootDone], timeout: 5.0)

            // Damaged/oversized disk read MUST NOT claim authoritative snapshot or reset AppleLanguages/runtime bundle to system!
            XCTAssertFalse(deferredStore.hasAuthoritativeDiskSnapshot, "\(label): Damaged/oversized plist is not an authoritative language snapshot")
            XCTAssertFalse(pref.hasAuthoritativeDiskSnapshot)
            XCTAssertEqual(pref.bootstrapUILanguage, "fr", "\(label): bootstrapUILanguage must still preserve persisted AppleLanguages")
            XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["fr"], "\(label): AppleLanguages override must survive async bootstrap")
            XCTAssertEqual(LocalizationManager.activeLanguage, "fr", "\(label): Active process language must not revert to system")
            XCTAssertTrue(localApplied.isEmpty, "\(label): Must not call applyLocalLanguage(system) on unavailable snapshot")
            XCTAssertTrue(observedApplied.isEmpty, "\(label): Must not call applyObservedLanguage(system) on unavailable snapshot")

            // Diagnostic history must record an unavailable startup (`preferencesState: "unavailable"`) rather than a normal "system" baseline.
            history.flush()
            let historyJSON = try String(contentsOf: historyURL, encoding: .utf8)
            XCTAssertTrue(
                historyJSON.contains("\"preferencesState\":\"unavailable\""),
                "\(label): Startup diagnostic history must mark damaged/oversized prefs unavailable; got: \(historyJSON)"
            )
            XCTAssertFalse(
                historyJSON.contains("\"uiLanguage\":\"system\""),
                "\(label): Startup diagnostic history must not fabricate system uiLanguage from damaged/oversized prefs; got: \(historyJSON)"
            )

            // 2) Synchronous init path must also keep hasAuthoritativeDiskSnapshot == false and preserve AppleLanguages!
            let syncStore = SharedPreferenceStore(fileURL: plistURL, alwaysReload: false, deferInitialDiskLoad: false)
            XCTAssertFalse(syncStore.hasAuthoritativeDiskSnapshot, "\(label): Synchronous init on damaged/oversized plist must not claim authoritative snapshot")
            let syncPref = AppearancePreference(
                sharedStore: syncStore,
                localStore: isolatedDefaults,
                migrateFromAppGroup: false,
                history: nil,
                reportSaveFailures: false,
                useCachedInitialRead: true,
                deferHostBootstrap: false
            )
            XCTAssertEqual(syncPref.bootstrapUILanguage, "fr")
            XCTAssertEqual(isolatedDefaults.stringArray(forKey: "AppleLanguages"), ["fr"])

            // 3) Explicit user reset in Settings still works normally!
            pref.uiLanguage = "system"
            XCTAssertEqual(localApplied, ["system"])
            XCTAssertNil(isolatedDefaults.persistentDomain(forName: suiteName)?["AppleLanguages"])
        }
    }
}
