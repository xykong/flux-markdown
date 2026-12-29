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

    func testMaterialsEditorGetsTheSameDraftAfterAcknowledgement() throws {
        let previousPresenter = ErrorFeedback.materialPresenter
        defer { ErrorFeedback.materialPresenter = previousPresenter }
        var order: [String] = []
        var capturedPanelDraft: IncidentDraft?
        var presentedDraft: IncidentDraft?

        ErrorFeedback.materialPresenter = { draft in
            order.append("materials")
            presentedDraft = draft
        }

        // H17-39: Drive the REAL embedded IncidentFeedbackControls button inside UpdateRecoveryPanel
        // without modal UI, editing the draft first and verifying exact object identity & options!
        let driver = makeDriver(
            presentRecovery: { panel in
                capturedPanelDraft = panel.draftForTesting
                var emittedResponse: NSApplication.ModalResponse?
                panel.onFinishForTesting = { emittedResponse = $0 }

                let controls = panel.details.arrangedSubviews.compactMap { $0 as? IncidentFeedbackControls }.first
                XCTAssertNotNil(controls, "UpdateRecoveryPanel details must embed IncidentFeedbackControls")
                // Mutate notes and uncheck Include diagnostics on the live panel controls before clicking materials.
                panel.draftForTesting.notes = "edited-before-materials-click"
                if let diagCheckbox = controls?.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: {
                    $0.title == ErrorFeedback.text("Include diagnostics")
                }) {
                    diagCheckbox.performClick(nil)
                } else {
                    XCTFail("Expected Include diagnostics checkbox inside IncidentFeedbackControls")
                }
                if let materialsButton = controls?.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: {
                    $0.title == ErrorFeedback.text("Attach Reproduction Materials…")
                }) {
                    materialsButton.performClick(nil)
                } else {
                    XCTFail("Expected Attach Reproduction Materials… button inside IncidentFeedbackControls")
                }
                return emittedResponse ?? .alertThirdButtonReturn
            },
            reportIncident: { _ in XCTFail("Editing an attachment does not open GitHub") }
        )
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) {
            order.append("acknowledge")
        }

        XCTAssertEqual(order, ["acknowledge", "materials"],
                       "Sparkle acknowledgement MUST run before presenting the materials editor")
        let expectedDraft = try XCTUnwrap(capturedPanelDraft)
        let actualDraft = try XCTUnwrap(presentedDraft)
        XCTAssertTrue(actualDraft === expectedDraft,
                      "Materials editor MUST receive the exact same IncidentDraft instance configured in the panel")
        XCTAssertFalse(actualDraft.includeDiagnostics, "Diagnostics opt-out edited in the panel must survive to materials handoff")
        XCTAssertEqual(actualDraft.notes, "edited-before-materials-click")
        XCTAssertTrue(actualDraft.incident.report.contains("SUSparkleErrorDomain:4005"))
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

    /// Non-presenting Sparkle `SPUUserDriver` that suppresses checking/progress windows during XCTest
    /// while forwarding real updater failures into `UpdateErrorUserDriver` under test (B14-26).
    private final class NonPresentingSparkleTestUserDriver: NSObject, SPUUserDriver {
        private let errorDriver: UpdateErrorUserDriver
        var checkingUIInvocations = 0

        init(errorDriver: UpdateErrorUserDriver) {
            self.errorDriver = errorDriver
            super.init()
        }

        func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
            reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
        }

        func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
            checkingUIInvocations += 1
        }

        func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
            reply(.dismiss)
        }

        func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
        func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

        func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
            acknowledgement()
        }

        func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
            errorDriver.showUpdaterError(error, acknowledgement: acknowledgement)
        }

        func showDownloadInitiated(cancellation: @escaping () -> Void) {}
        func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
        func showDownloadDidReceiveData(ofLength length: UInt64) {}
        func showDownloadDidStartExtractingUpdate() {}
        func showExtractionReceivedProgress(_ progress: Double) {}

        func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
            reply(.dismiss)
        }

        func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}

        func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
            acknowledgement()
        }

        func dismissUpdateInstallation() {}
    }

    func testRealFailedCheckCanBeRepeatedAfterAcknowledgement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = root.appendingPathComponent("UpdateTest.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = "com.xykong.UpdateTest.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: identifier)?.removePersistentDomain(forName: identifier) }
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

        let visibleWindowsBefore = Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) })
        var alerts = 0
        let recoveryDriver = makeDriver(hostBundle: bundle, presentRecovery: { _ in
            alerts += 1
            return .alertThirdButtonReturn
        }, targetVersionProvider: { delegate.targetVersion })
        let silentDriver = NonPresentingSparkleTestUserDriver(errorDriver: recoveryDriver)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: silentDriver, delegate: delegate)
        try updater.start()

        var seenSessionIDs: [UUID] = []
        for expectedAlerts in 1...2 {
            // B14-25: Clear isolated last-failure record between attempts so cycle 1 can NEVER
            // satisfy cycle 2's diagnostic assertion, and assert a fresh distinct frozen session ID per cycle.
            defaults.removeObject(forKey: "lastUpdateFailure.v1")
            let previousSessionID = diagnostics.latestSession?.id
            updater.checkForUpdates()
            let deadline = Date().addingTimeInterval(10)
            while (alerts < expectedAlerts
                   || !updater.canCheckForUpdates
                   || diagnostics.summary().contains("No recorded update failure")
                   || diagnostics.latestSession?.id == previousSessionID
                   || diagnostics.latestSession?.failure == nil), Date() < deadline {
                // B14-26: No Sparkle checking/progress windows may become visible while checking!
                let newlyVisible = NSApp.windows.filter { $0.isVisible && !visibleWindowsBefore.contains(ObjectIdentifier($0)) }
                XCTAssertTrue(newlyVisible.isEmpty, "Unexpected visible update window during XCTest: \(newlyVisible.map(\.title))")
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(alerts, expectedAlerts)
            XCTAssertTrue(updater.canCheckForUpdates, "Acknowledgement must release the update cycle")
            XCTAssertFalse(diagnostics.summary().contains("No recorded update failure"), "Cycle \(expectedAlerts) must record a fresh diagnostic failure")
            let session = try XCTUnwrap(diagnostics.latestSession, "Cycle \(expectedAlerts) must persist a frozen update session")
            XCTAssertNotNil(session.failure, "Cycle \(expectedAlerts) session must record failure category")
            XCTAssertFalse(seenSessionIDs.contains(session.id), "Cycle \(expectedAlerts) must produce a distinct session ID")
            seenSessionIDs.append(session.id)
        }
        XCTAssertEqual(seenSessionIDs.count, 2)
        XCTAssertGreaterThanOrEqual(silentDriver.checkingUIInvocations, 2, "Test driver must intercept Sparkle checking UI for both checks")
        let visibleAfter = NSApp.windows.filter { $0.isVisible && !visibleWindowsBefore.contains(ObjectIdentifier($0)) }
        XCTAssertTrue(visibleAfter.isEmpty, "No test-owned update windows may remain visible")

        // B14-25 negative control: suppressing the second diagnostic write is caught when last-failure is cleared!
        defaults.removeObject(forKey: "lastUpdateFailure.v1")
        XCTAssertTrue(diagnostics.summary().contains("No recorded update failure"),
                      "Clearing isolated lastUpdateFailure.v1 must detect missing diagnostic record on a suppressed second cycle")

        // B14-26 delayed-failure control: even when error delivery is delayed behind an active check,
        // non-presenting driver produces both acknowledgements with zero visible windows.
        var delayedAcks = 0
        let delayedRecovery = makeDriver(hostBundle: bundle, presentRecovery: { _ in .alertThirdButtonReturn })
        let delayedSilent = NonPresentingSparkleTestUserDriver(errorDriver: delayedRecovery)
        for _ in 1...2 {
            delayedSilent.showUserInitiatedUpdateCheck(cancellation: {})
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let midVisible = NSApp.windows.filter { $0.isVisible && !visibleWindowsBefore.contains(ObjectIdentifier($0)) }
            XCTAssertTrue(midVisible.isEmpty, "Delayed update check must never pop a visible Sparkle checking window")
            delayedSilent.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) {
                delayedAcks += 1
            }
        }
        XCTAssertEqual(delayedAcks, 2)
        withExtendedLifetime(delegate) {}
    }
}
#endif
