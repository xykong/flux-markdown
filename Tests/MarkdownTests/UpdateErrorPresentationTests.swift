#if canImport(Sparkle)
import XCTest
import Sparkle

final class UpdateErrorPresentationTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var isolatedDefaults: UserDefaults!
    private var isolatedDiagnostics: UpdateDiagnostics!
    private var isolatedPreferences: AppearancePreference!
    private var savedPreferenceProvider: (() -> AppearancePreference)!
    private var savedDiagnosticsProvider: (() -> UpdateDiagnostics)!
    private var savedAttachmentJobsDir: URL?
    private var savedAttachmentStagingDir: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPreferenceProvider = ErrorFeedback.preferenceProvider
        savedDiagnosticsProvider = ErrorFeedback.updateDiagnosticsProvider
        savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride

        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-error-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        suiteName = "UpdateErrorPresentationTests.\(UUID().uuidString)"
        isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedDiagnostics = UpdateDiagnostics(defaults: isolatedDefaults)

        // Fully isolated shared-preference store (never initializes AppearancePreference.shared or
        // migrates/writes the real ~/Library/Application Support/FluxMarkdown/shared-preferences.plist, P1-02).
        let store = SharedPreferenceStore(
            fileURL: tempRoot.appendingPathComponent("shared-preferences.plist")
        )
        isolatedPreferences = AppearancePreference(
            sharedStore: store,
            localStore: isolatedDefaults,
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        isolatedPreferences.applyLocalLanguage = { _ in }
        isolatedPreferences.applyObservedLanguage = { _ in }

        ErrorFeedback.preferenceProvider = { [unowned self] in self.isolatedPreferences }
        ErrorFeedback.updateDiagnosticsProvider = { [unowned self] in self.isolatedDiagnostics }
        FeedbackAttachmentJob.directoryOverride = tempRoot.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = tempRoot.appendingPathComponent("staging", isDirectory: true)
    }

    override func tearDownWithError() throws {
        ErrorFeedback.preferenceProvider = savedPreferenceProvider
        ErrorFeedback.updateDiagnosticsProvider = savedDiagnosticsProvider
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func makeDriver(
        hostBundle: Bundle = .main,
        presentRecovery: @escaping (UpdateRecoveryPanel) -> NSApplication.ModalResponse = { $0.runModal() },
        presentAlert: @escaping (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        openURL: @escaping (URL) -> Bool = { _ in true },
        reportIncident: @escaping (IncidentDraft) -> Void = { _ in },
        copyToPasteboard: @escaping (String) -> Bool = { _ in true },
        targetVersionProvider: @escaping () -> String? = { nil }
    ) -> UpdateErrorUserDriver {
        UpdateErrorUserDriver(
            hostBundle: hostBundle,
            presentRecovery: presentRecovery,
            presentAlert: presentAlert,
            openURL: openURL,
            reportIncident: reportIncident,
            copyToPasteboard: copyToPasteboard,
            targetVersionProvider: targetVersionProvider
        )
    }

    func testPublicStageSelectorsAndFrozenPresentationHistory() throws {
        let standardBefore = UserDefaults.standard.data(forKey: "updateSessions.v1")
        let delegate = UpdateDelegate(diagnostics: isolatedDiagnostics, clearPending: {})
        for selector in ["updater:mayPerformUpdateCheck:error:", "updater:didFinishLoadingAppcast:",
                         "updater:willDownloadUpdate:withRequest:", "updater:didDownloadUpdate:",
                         "updater:failedToDownloadUpdate:error:", "userDidCancelDownload:",
                         "updater:willExtractUpdate:", "updater:didExtractUpdate:"] {
            XCTAssertTrue(delegate.responds(to: NSSelectorFromString(selector)), selector)
        }
        isolatedDiagnostics.beginSession()
        isolatedDiagnostics.event(.downloadCompleted)
        let driver = makeDriver(presentRecovery: { _ in
            self.isolatedDiagnostics.event(.cycleFinished)
            return .alertSecondButtonReturn
        }, reportIncident: { draft in
            XCTAssertEqual(draft.incident.updateSession?.events.map(\.stage), [.checkStarted, .downloadCompleted, .failed])
            XCTAssertTrue(draft.incident.isValid)
        }, targetVersionProvider: { delegate.targetVersion })
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) {
            self.isolatedDiagnostics.beginSession()
        }
        XCTAssertEqual(
            UserDefaults.standard.data(forKey: "updateSessions.v1"),
            standardBefore,
            "Isolated update tests must NEVER write updateSessions.v1 into UserDefaults.standard (P1-02)"
        )
    }

    func testDownloadActionShowsRecoveryAndAcknowledgesOnce() {
        var opened: URL?
        var acknowledgements = 0
        let driver = makeDriver(presentRecovery: { panel in
            XCTAssertEqual(panel.heading.stringValue, "Update could not be completed")
            XCTAssertTrue(panel.guidance.stringValue.contains("download"))
            XCTAssertTrue(panel.guidance.stringValue.contains("manually"))
            XCTAssertEqual(panel.actionButtons.map(\.title), ["Close", "Report This Problem", "Download Latest Version"])
            XCTAssertEqual(panel.actionButtons.first?.keyEquivalent, "\u{1b}")
            XCTAssertEqual(panel.actionButtons.last?.keyEquivalent, "\r")
            XCTAssertTrue(panel.details.isHidden)
            panel.disclosure.performClick(nil)
            XCTAssertFalse(panel.details.isHidden)
            panel.disclosure.performClick(nil)
            XCTAssertTrue(panel.details.isHidden)
            return .alertFirstButtonReturn
        }, openURL: { opened = $0; return true })
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) { acknowledgements += 1 }
        XCTAssertEqual(opened?.absoluteString, "https://github.com/xykong/flux-markdown/releases/latest")
        XCTAssertEqual(acknowledgements, 1)
    }

    func testReportCapturesFailureBeforeHandoffAndAcknowledgesFirst() {
        var actions: [String] = []
        let driver = makeDriver(presentRecovery: { _ in .alertSecondButtonReturn },
                                openURL: { _ in XCTFail("Reporting must use its own route"); return false },
                                reportIncident: { draft in
            actions.append("report")
            XCTAssertTrue(draft.incident.report.contains("SUSparkleErrorDomain:4005"))
            XCTAssertFalse(draft.incident.report.contains("private"))
        })
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: [NSLocalizedDescriptionKey: "private text"])) { actions.append("acknowledge") }
        XCTAssertEqual(actions, ["acknowledge", "report"])
    }

    func testCloseAcknowledgesWithoutOpeningBrowser() {
        var acknowledgements = 0
        let driver = makeDriver(presentRecovery: { _ in .alertThirdButtonReturn },
                                openURL: { _ in XCTFail("Close must not open a website"); return false })
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) { acknowledgements += 1 }
        XCTAssertEqual(acknowledgements, 1)
    }

    func testMaterialsEditorGetsTheSameDraftAfterAcknowledgement() {
        let previousPresenter = ErrorFeedback.materialPresenter
        defer { ErrorFeedback.materialPresenter = previousPresenter }
        var acknowledged = false
        var presentations = 0
        ErrorFeedback.materialPresenter = { draft in
            XCTAssertTrue(acknowledged, "The modal must release the updater before opening the editor")
            XCTAssertTrue(draft.incident.report.contains("SUSparkleErrorDomain:4005"))
            presentations += 1
        }
        let driver = makeDriver(
            presentRecovery: { _ in UpdateRecoveryPanel.materialsResponse },
            reportIncident: { _ in XCTFail("Editing an attachment does not open GitHub") }
        )
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) { acknowledged = true }
        XCTAssertEqual(presentations, 1)
    }

    func testBrowserFailureOffersCopyableDownloadURL() {
        var alerts = 0
        let driver = makeDriver(presentRecovery: { _ in .alertFirstButtonReturn },
                                presentAlert: { alert in
            alerts += 1
            XCTAssertEqual(alert.messageText, "Could Not Open Download Page")
            let field = (alert.accessoryView as? NSTextField)
                ?? alert.accessoryView?.subviews.compactMap({ $0 as? NSTextField }).first
            XCTAssertEqual(field?.stringValue, UpdateErrorUserDriver.downloadURL.absoluteString)
            XCTAssertEqual(field?.isSelectable, true)
            XCTAssertTrue(alert.accessoryView?.subviews.contains(where: { $0 is IncidentFeedbackControls }) == true)
            return .alertSecondButtonReturn
        }, openURL: { _ in false })
        var acknowledgements = 0
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) { acknowledgements += 1 }
        XCTAssertEqual(alerts, 1)
        XCTAssertEqual(acknowledgements, 1)
    }

    func testActualSparkleAbortSelectorRecordsFailureButIgnoresNormalOutcomes() throws {
        let suite = "UpdateErrorPresentationTests.abort.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let diagnostics = UpdateDiagnostics(defaults: defaults)
        let delegate = UpdateDelegate(diagnostics: diagnostics, clearPending: {})
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("updater:didAbortWithError:")))
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("updater:didFinishUpdateCycleForUpdateCheck:error:")))
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: delegate)
        for code in [1001, 4007] {
            delegate.updater(updater, didAbortWithError: NSError(domain: "SUSparkleErrorDomain", code: code))
        }
        XCTAssertTrue(diagnostics.summary().contains("No recorded update failure"))
        delegate.updater(updater, didAbortWithError: NSError(domain: "SUSparkleErrorDomain", code: 4005))
        XCTAssertTrue(diagnostics.summary().contains("SUSparkleErrorDomain:4005"))
    }

    func testRealFailedCheckCanBeRepeatedAfterAcknowledgement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = root.appendingPathComponent("UpdateTest.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = "com.xykong.UpdateTest.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: identifier) }
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleName": "UpdateTest",
                                   "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
                                   "SUFeedURL": "http://127.0.0.1:1/unavailable.xml", "SUEnableAutomaticChecks": false,
                                   "SUPublicEDKey": "BDhsLBTgtRax5K78RrmvkB2wCcLeKM7FxsuHu47soaU="]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: contents.deletingLastPathComponent()))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        let diagnostics = UpdateDiagnostics(defaults: defaults)
        let delegate = UpdateDelegate(diagnostics: diagnostics, clearPending: {})
        ErrorFeedback.updateDiagnosticsProvider = { diagnostics }

        var alerts = 0
        let driver = makeDriver(hostBundle: bundle, presentRecovery: { _ in
            alerts += 1
            return .alertThirdButtonReturn
        }, targetVersionProvider: { delegate.targetVersion })
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: delegate)
        try updater.start()
        for expectedAlerts in 1...2 {
            updater.checkForUpdates()
            let deadline = Date().addingTimeInterval(10)
            while (alerts < expectedAlerts || !updater.canCheckForUpdates || diagnostics.summary().contains("No recorded update failure")), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(alerts, expectedAlerts)
            XCTAssertTrue(updater.canCheckForUpdates, "Acknowledgement must release the update cycle")
            XCTAssertFalse(diagnostics.summary().contains("No recorded update failure"), "Real Sparkle failures must reach the diagnostic delegate")
        }
        withExtendedLifetime(delegate) {}
    }
}
#endif
