import Foundation
import XCTest

/// Shared test isolation guard that replaces EVERY global preference, language,
/// update-diagnostics, Quick Look, magnification, and attachment directory provider
/// with disposable per-test storage so XCTests can never initialize or mutate live user state (B7-33, B8-01, B8-19).
final class TestEnvironmentIsolationGuard {
    let rootDirectory: URL
    let attachmentJobsDirectory: URL
    let attachmentStagingDirectory: URL
    let suiteName: String
    let defaults: UserDefaults
    let preference: AppearancePreference
    let updateDiagnostics: UpdateDiagnostics

    private let savedPrefProvider: () -> AppearancePreference
    private let savedLanguageProvider: () -> String
    private let savedUpdateDiagProvider: () -> UpdateDiagnostics
    private let savedAttachmentJobsDir: URL?
    private let savedAttachmentStagingDir: URL?
    private let savedQLPrefProvider: () -> AppearancePreference
    private let savedQLLocBootstrapper: (String) -> Void
    private let savedMagnifyingPrefProvider: () -> AppearancePreference
    private let savedQLLedgerURL: URL?
    private let savedQLGlobalLockURL: URL?
    private let savedMaterialSpillDir: URL?

    init(label: String = "isolated") {
        let uuid = UUID().uuidString
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-test-iso-\(label)-\(uuid)", isDirectory: true)
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.rootDirectory = root
        self.attachmentJobsDirectory = jobsDir
        self.attachmentStagingDirectory = stagingDir
        self.suiteName = "flux.test.iso.\(label).\(uuid)"
        let localDefaults = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        self.defaults = localDefaults

        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-preferences.plist"),
            alwaysReload: false
        )
        let pref = AppearancePreference(
            sharedStore: store,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        pref.applyLocalLanguage = { _ in }
        pref.applyObservedLanguage = { _ in }
        self.preference = pref
        self.updateDiagnostics = UpdateDiagnostics(defaults: localDefaults)

        self.savedPrefProvider = ErrorFeedback.preferenceProvider
        self.savedLanguageProvider = DiagnosticEnvironment.defaultLanguageProvider
        self.savedUpdateDiagProvider = ErrorFeedback.updateDiagnosticsProvider
        self.savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        self.savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        self.savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        self.savedQLLocBootstrapper = PreviewViewController.localizationBootstrapper
        self.savedMagnifyingPrefProvider = NativeMagnifyingWebView.defaultAppearancePreferencesProvider
        self.savedQLLedgerURL = QuickLookRegistration.defaultLedgerURLForTesting
        self.savedQLGlobalLockURL = QuickLookRegistration.globalRepairLockURLForTesting
        self.savedMaterialSpillDir = FeedbackMaterialWindow.spillDirectoryForTesting

        ErrorFeedback.preferenceProvider = { pref }
        DiagnosticEnvironment.defaultLanguageProvider = { pref.uiLanguage }
        ErrorFeedback.updateDiagnosticsProvider = { [weak updateDiagnostics = self.updateDiagnostics] in
            updateDiagnostics ?? UpdateDiagnostics(defaults: localDefaults)
        }
        FeedbackAttachmentJob.directoryOverride = jobsDir
        IncidentDraft.attachmentDirectoryOverride = stagingDir
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = { pref }
        QuickLookRegistration.defaultLedgerURLForTesting = root.appendingPathComponent("QuickLookRepairLedger.json")
        QuickLookRegistration.globalRepairLockURLForTesting = root.appendingPathComponent("QuickLookRepairGlobal.lock")
        FeedbackMaterialWindow.spillDirectoryForTesting = root.appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
    }

    func tearDown() {
        ErrorFeedback.preferenceProvider = savedPrefProvider
        DiagnosticEnvironment.defaultLanguageProvider = savedLanguageProvider
        ErrorFeedback.updateDiagnosticsProvider = savedUpdateDiagProvider
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrapper
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = savedMagnifyingPrefProvider
        QuickLookRegistration.defaultLedgerURLForTesting = savedQLLedgerURL
        QuickLookRegistration.globalRepairLockURLForTesting = savedQLGlobalLockURL
        FeedbackMaterialWindow.spillDirectoryForTesting = savedMaterialSpillDir
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}
