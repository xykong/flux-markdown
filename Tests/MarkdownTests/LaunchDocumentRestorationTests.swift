import XCTest

final class LaunchDocumentRestorationTests: XCTestCase {
    func testDefaultPreservesExistingBehaviorWithoutCreatingOrdinaryReopens() throws {
        try withFixture { defaults, manager, file in
            XCTAssertTrue(LaunchDocumentRestoration.isEnabled(in: defaults))
            manager.saveLastOpenedFile(url: file)
            XCTAssertNil(manager.takePendingRestoration())
            XCTAssertEqual(manager.getLastOpenedFile(), file)

            manager.markUpdatePending()
            XCTAssertEqual(manager.takePendingRestoration(), file)
            XCTAssertNil(manager.takePendingRestoration(), "An update can restore at most once")
        }
    }

    func testOptOutConsumesPendingUpdateWithoutRemovingLastDocument() throws {
        try withFixture { defaults, manager, file in
            manager.saveLastOpenedFile(url: file)
            manager.markUpdatePending()
            defaults.set(false, forKey: LaunchDocumentRestoration.preferenceKey)

            XCTAssertFalse(LaunchDocumentRestoration.isEnabled(in: defaults))
            XCTAssertNil(manager.takePendingRestoration())
            XCTAssertFalse(manager.isUpdatePending())
            XCTAssertEqual(manager.getLastOpenedFile(), file)

            defaults.set(true, forKey: LaunchDocumentRestoration.preferenceKey)
            XCTAssertNil(manager.takePendingRestoration(), "Re-enabling must not replay an old update")
            manager.markUpdatePending()
            XCTAssertEqual(manager.takePendingRestoration(), file)
        }
    }

    func testMissingDocumentDoesNotLeavePendingUpdate() throws {
        try withFixture { _, manager, file in
            manager.saveLastOpenedFile(url: file)
            try FileManager.default.removeItem(at: file)
            manager.markUpdatePending()
            XCTAssertNil(manager.takePendingRestoration())
            XCTAssertFalse(manager.isUpdatePending())
            XCTAssertNil(manager.getLastOpenedFile())
        }
    }

    private func withFixture(_ body: (UserDefaults, UpdateRestorationManager, URL) throws -> Void) throws {
        let suite = "LaunchDocumentRestorationTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Previous.md")
        try "# Previous".write(to: file, atomically: true, encoding: .utf8)
        try body(defaults, UpdateRestorationManager(store: defaults), file)
    }
}
