import XCTest

final class FinderPanePreviewTests: XCTestCase {
    private var tempDir: URL!
    private var tempFile: URL!
    private var localDefaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderPanePreviewTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        tempFile = tempDir.appendingPathComponent("test-preferences.plist")
        suiteName = "com.xykong.Markdown.Tests.FinderPanePreviewTests.\(UUID().uuidString)"
        localDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        localDefaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        localDefaults = nil
        suiteName = nil
        tempFile = nil
        tempDir = nil
        super.tearDown()
    }

    private func makePreference() -> AppearancePreference {
        AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: tempFile),
            localStore: localDefaults,
            migrateFromAppGroup: false
        )
    }
    
    func testFinderPaneFontSizeDefaultIs13() {
        let pref = makePreference()
        XCTAssertEqual(pref.finderPaneFontSize, 13)
    }
    
    func testFinderPaneFontSizePersistsRoundTrip() {
        let pref = makePreference()
        pref.finderPaneFontSize = 18
        XCTAssertEqual(pref.finderPaneFontSize, 18)

        // T-F19: Flush to disk and reopen with a brand-new SharedPreferenceStore & UserDefaults
        // suite so the round trip verifies real on-disk persistence rather than writer cache only.
        XCTAssertTrue(pref.flushSharedPreferences(), "T-F19: Shared preference flush must succeed on writable fixture")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFile.path), "T-F19: Preference plist must exist on disk after flush")

        let readerSuite = "com.xykong.Markdown.Tests.FinderPanePreviewTests.reader.\(UUID().uuidString)"
        let readerDefaults = UserDefaults(suiteName: readerSuite)!
        defer { readerDefaults.removePersistentDomain(forName: readerSuite) }
        let reloaded = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: tempFile, alwaysReload: true),
            localStore: readerDefaults,
            migrateFromAppGroup: false
        )
        XCTAssertEqual(reloaded.finderPaneFontSize, 18, "T-F19: Fresh store must reload persisted Finder pane font size from disk")
    }

    func testFinderPaneFontSizeFailingWriterDistinguishesCacheFromDisk() throws {
        // T-F19 negative control: When the parent path is a regular file (not a directory),
        // writing fails cleanly while the in-memory cache still holds 18 and a fresh store
        // reads the default (13), proving the round-trip test truly requires on-disk persistence.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFile)
        let unwritablePlist = blockingFile.appendingPathComponent("prefs.plist")

        let failSuite = "com.xykong.Markdown.Tests.FinderPanePreviewTests.fail.\(UUID().uuidString)"
        let failDefaults = UserDefaults(suiteName: failSuite)!
        defer { failDefaults.removePersistentDomain(forName: failSuite) }
        let writer = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: unwritablePlist),
            localStore: failDefaults,
            migrateFromAppGroup: false
        )
        writer.finderPaneFontSize = 18
        XCTAssertEqual(writer.finderPaneFontSize, 18, "Writer cache reflects pending dirty value")
        XCTAssertFalse(writer.flushSharedPreferences(), "T-F19: Flush to unwritable parent path must return false")

        let readerSuite = "com.xykong.Markdown.Tests.FinderPanePreviewTests.failReader.\(UUID().uuidString)"
        let readerDefaults = UserDefaults(suiteName: readerSuite)!
        defer { readerDefaults.removePersistentDomain(forName: readerSuite) }
        let freshReader = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: unwritablePlist, alwaysReload: true),
            localStore: readerDefaults,
            migrateFromAppGroup: false
        )
        XCTAssertEqual(freshReader.finderPaneFontSize, 13, "T-F19: Unpersisted write must not be visible to a fresh reader")
    }
}
