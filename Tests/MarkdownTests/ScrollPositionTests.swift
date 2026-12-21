import XCTest

@MainActor
final class ScrollPositionTests: XCTestCase {
    
    private var tempDir: URL!
    private var tempPlist: URL!
    private var suiteName: String!
    private var localDefaults: UserDefaults!
    var preference: AppearancePreference!
    
    private func makeIsolatedPreference() -> AppearancePreference {
        AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: tempPlist, alwaysReload: false),
            localStore: localDefaults,
            migrateFromAppGroup: false
        )
    }

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScrollPositionTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        tempPlist = tempDir.appendingPathComponent("shared-preferences.plist")
        suiteName = "ScrollPositionTests.\(UUID().uuidString)"
        localDefaults = UserDefaults(suiteName: suiteName)!
        preference = makeIsolatedPreference()
        preference.clearScrollPositions()
    }
    
    override func tearDown() {
        preference?.clearScrollPositions()
        preference = nil
        if let suiteName {
            localDefaults?.removePersistentDomain(forName: suiteName)
        }
        localDefaults = nil
        suiteName = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        tempPlist = nil
        super.tearDown()
    }
    
    func testSetAndGetScrollPosition() {
        let path = "/Users/test/README.md"
        let scrollY = 1250.5
        
        preference.setScrollPosition(for: path, value: scrollY)
        
        let retrieved = preference.getScrollPosition(for: path)
        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved!, scrollY, accuracy: 0.01)
    }
    
    func testGetNonExistentPath() {
        let retrieved = preference.getScrollPosition(for: "/non/existent/path.md")
        XCTAssertNil(retrieved)
    }
    
    func testUpdateExistingPosition() {
        let path = "/Users/test/README.md"
        
        preference.setScrollPosition(for: path, value: 100.0)
        preference.setScrollPosition(for: path, value: 200.0)
        
        let retrieved = preference.getScrollPosition(for: path)
        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved!, 200.0, accuracy: 0.01)
    }
    
    func testMultipleFiles() {
        preference.setScrollPosition(for: "/path/A.md", value: 100.0)
        preference.setScrollPosition(for: "/path/B.md", value: 200.0)
        preference.setScrollPosition(for: "/path/C.md", value: 300.0)
        
        XCTAssertEqual(preference.getScrollPosition(for: "/path/A.md")!, 100.0, accuracy: 0.01)
        XCTAssertEqual(preference.getScrollPosition(for: "/path/B.md")!, 200.0, accuracy: 0.01)
        XCTAssertEqual(preference.getScrollPosition(for: "/path/C.md")!, 300.0, accuracy: 0.01)
    }
    
    func testLRUOrderingNewFilesAtFront() {
        // Fill exactly to the 100-entry LRU cap: file0 is oldest, file99 is newest.
        for i in 0..<100 {
            preference.setScrollPosition(for: "/path/file\(i).md", value: Double(i * 10))
        }
        // Inserting one more file must evict the oldest entry (file0), while keeping file1..file99.
        preference.setScrollPosition(for: "/path/file100.md", value: 1000.0)

        XCTAssertNil(preference.getScrollPosition(for: "/path/file0.md"), "Oldest untouched entry must be evicted first")
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file1.md")!, 10.0, accuracy: 0.01)
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file100.md")!, 1000.0, accuracy: 0.01)
    }
    
    func testUpdateMovesToFront() {
        // Fill exactly to the 100-entry LRU cap: file0 is oldest, file1 is second oldest.
        for i in 0..<100 {
            preference.setScrollPosition(for: "/path/file\(i).md", value: Double(i * 10))
        }

        // Update the oldest entry (file0), promoting it to the front of the LRU list.
        preference.setScrollPosition(for: "/path/file0.md", value: 500.0)

        // Inserting one more file must now evict file1 (the new oldest), while retaining promoted file0!
        preference.setScrollPosition(for: "/path/file100.md", value: 1000.0)

        XCTAssertEqual(preference.getScrollPosition(for: "/path/file0.md")!, 500.0, accuracy: 0.01, "Recently updated oldest entry must survive eviction")
        XCTAssertNil(preference.getScrollPosition(for: "/path/file1.md"), "Next-oldest untouched entry must be evicted after file0 moved to front")
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file2.md")!, 20.0, accuracy: 0.01)
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file100.md")!, 1000.0, accuracy: 0.01)
    }
    
    func testMaxLimitEnforced() {
        for i in 0..<150 {
            preference.setScrollPosition(for: "/path/file\(i).md", value: Double(i * 100))
        }
        
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file149.md")!, 14900.0, accuracy: 0.01)
        XCTAssertEqual(preference.getScrollPosition(for: "/path/file50.md")!, 5000.0, accuracy: 0.01)
        
        XCTAssertNil(preference.getScrollPosition(for: "/path/file0.md"))
        XCTAssertNil(preference.getScrollPosition(for: "/path/file49.md"))
    }
    
    func testClearAllPositions() {
        preference.setScrollPosition(for: "/path/A.md", value: 100.0)
        preference.setScrollPosition(for: "/path/B.md", value: 200.0)
        
        preference.clearScrollPositions()
        
        XCTAssertNil(preference.getScrollPosition(for: "/path/A.md"))
        XCTAssertNil(preference.getScrollPosition(for: "/path/B.md"))
    }
    
    func testZeroScrollYIsStored() {
        let path = "/Users/test/README.md"
        
        preference.setScrollPosition(for: path, value: 0.0)
        
        let retrieved = preference.getScrollPosition(for: path)
        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved!, 0.0, accuracy: 0.01)
    }
    
    func testNegativeScrollYIsStored() {
        let path = "/Users/test/README.md"
        
        preference.setScrollPosition(for: path, value: -50.0)
        
        let retrieved = preference.getScrollPosition(for: path)
        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved!, -50.0, accuracy: 0.01)
    }
    
    func testSpecialCharactersInPath() {
        let paths = [
            "/Users/test/文档/README.md",
            "/Users/test/📝 Notes.md",
            "/Users/test/File with spaces.md",
            "/Users/test/File'with\"quotes.md"
        ]
        
        for (index, path) in paths.enumerated() {
            let scrollY = Double(index * 100)
            preference.setScrollPosition(for: path, value: scrollY)
            
            let retrieved = preference.getScrollPosition(for: path)
            XCTAssertNotNil(retrieved, "Failed for path: \(path)")
            XCTAssertEqual(retrieved!, scrollY, accuracy: 0.01, "Failed for path: \(path)")
        }
    }
    
    func testPersistenceAcrossInstances() {
        let path = "/Users/test/README.md"
        let scrollY = 1234.5
        
        preference.setScrollPosition(for: path, value: scrollY)
        
        // Construct a brand new independent AppearancePreference instance backed by the same isolated stores.
        let reloadedDefaults = UserDefaults(suiteName: suiteName)!
        let newPreference = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: tempPlist, alwaysReload: false),
            localStore: reloadedDefaults,
            migrateFromAppGroup: false
        )
        XCTAssertTrue(newPreference !== preference, "Must verify persistence with a distinct instance, not the same handle")
        let retrieved = newPreference.getScrollPosition(for: path)
        
        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved!, scrollY, accuracy: 0.01)
    }
}
