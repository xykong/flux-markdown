import XCTest
import AppKit
import UniformTypeIdentifiers

final class DocumentOpenSupportTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "doc-open")
    }

    override func tearDown() {
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func fileInode(at url: URL) throws -> ino_t {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &st)
        }
        XCTAssertEqual(rc, 0, "lstat failed for \(url.path) errno=\(errno)")
        return st.st_ino
    }

    // MARK: - Readable & Writable Content Types (H2)

    func testReadableContentTypesCoverDeclaredMarkdownAndTSVTypesWithMarkdownFirst() throws {
        let types = DocumentContentTypes.readableContentTypes
        let identifiers = types.map(\.identifier)

        if UTType("net.daringfireball.markdown") != nil {
            XCTAssertEqual(identifiers.first, "net.daringfireball.markdown",
                           "Canonical Markdown type must come first so new documents default to .md")
        }
        XCTAssertEqual(identifiers.count, Set(identifiers).count,
                       "readableContentTypes must not contain duplicate identifiers")
        XCTAssertTrue(types.contains(.plainText), "plainText must remain readable")
        XCTAssertTrue(types.contains(.tabSeparatedText), "TSV must remain readable")

        for ext in DocumentContentTypes.supportedExtensions {
            let registered = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
                .filter(DocumentContentTypes.isReadableCandidate)
            for type in registered {
                XCTAssertTrue(types.contains(type),
                              "Missing LaunchServices type \(type.identifier) for .\(ext)")
            }
            if let preferred = UTType(filenameExtension: ext), DocumentContentTypes.isReadableCandidate(preferred) {
                XCTAssertTrue(types.contains(preferred),
                              "Missing preferred type \(preferred.identifier) for .\(ext)")
            }
        }
    }

    func testReadableCandidateFilterBlocksPackagesDirectoriesLinksAndMediaWhileAllowingMarkdown() {
        for blocked in ["com.apple.rtfd", "public.folder", "public.directory", "public.package",
                        "public.symlink", "com.apple.alias-file", "com.adobe.pdf", "public.png",
                        "public.zip-archive"] {
            if let type = UTType(blocked) {
                XCTAssertFalse(DocumentContentTypes.isReadableCandidate(type),
                               "Candidate filter must reject \(blocked)")
            }
        }
        for allowed in ["net.daringfireball.markdown", "public.markdown",
                        "public.tab-separated-values-text", "public.plain-text"] {
            if let type = UTType(allowed) {
                XCTAssertTrue(DocumentContentTypes.isReadableCandidate(type),
                              "Candidate filter must allow \(allowed)")
            }
        }
    }

    func testWritableContentTypesStayNarrowAndDeterministic() {
        let writable = MarkdownDocument.writableContentTypes
        let ids = writable.map(\.identifier)
        XCTAssertEqual(ids.count, Set(ids).count)
        XCTAssertTrue(writable.contains(.plainText))
        XCTAssertTrue(writable.contains(.tabSeparatedText))
        if UTType("net.daringfireball.markdown") != nil {
            XCTAssertEqual(ids.first, "net.daringfireball.markdown")
        }
        XCTAssertLessThanOrEqual(writable.count, 3,
                                 "writableContentTypes must not inherit arbitrary third-party or dynamic UTIs")
        XCTAssertFalse(writable.contains { $0.isDynamic })
    }

    func testMarkdownDocumentLoadRejectsDirectoryFileWrapperWithoutThrowingObjectiveCException() {
        let directoryWrapper = FileWrapper(directoryWithFileWrappers: [:])
        XCTAssertThrowsError(try MarkdownDocument.load(from: directoryWrapper, contentType: .plainText)) { error in
            guard let failure = error as? DocumentReadFailure else {
                XCTFail("Expected DocumentReadFailure, got \(error)")
                return
            }
            XCTAssertEqual(failure.incident.kind, .fileRead)
            XCTAssertEqual(failure.incident.reason, .invalidInput)
        }
    }

    func testDeclaredContentTypesMatchAppInfoPlistCFBundleDocumentTypes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Sources/Markdown/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

        let documentTypes = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let plistIdentifiers = Set(documentTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })
        let declaredIdentifiers = Set(DocumentContentTypes.declaredIdentifiers)
        XCTAssertEqual(declaredIdentifiers, plistIdentifiers,
                       "DocumentContentTypes.declaredIdentifiers must stay in lockstep with Info.plist CFBundleDocumentTypes")

        let imported = try XCTUnwrap(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
        for required in ["net.daringfireball.markdown", "public.markdown", "net.ia.markdown"] {
            let entry = imported.first { ($0["UTTypeIdentifier"] as? String) == required }
            XCTAssertNotNil(entry, "UTImportedTypeDeclarations must declare \(required)")
            let conformsTo = entry?["UTTypeConformsTo"] as? [String] ?? []
            XCTAssertTrue(conformsTo.contains("public.plain-text"),
                          "UTImportedTypeDeclarations for \(required) must conform to public.plain-text")
        }
    }

    func testSupportedExtensionsMatchLinkNavigationDocumentExtensions() {
        XCTAssertEqual(Set(DocumentContentTypes.supportedExtensions), LinkNavigation.documentExtensions)
    }

    // MARK: - POSIX-First Symlink and Finder Alias Resolution (H1)

    func testResolveForOpeningFollowsPOSIXSymlinkThroughDirectorySymlinkAndParentIgnoringDecoy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportH1-\(UUID().uuidString)")
        let entry = root.appendingPathComponent("entry")
        let target = root.appendingPathComponent("target")
        let targetSub = target.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetSub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let decoyDoc = entry.appendingPathComponent("doc.md")
        try Data("# Entry Decoy\n".utf8).write(to: decoyDoc)

        let trueDoc = target.appendingPathComponent("doc.md")
        try Data("# True Target\n".utf8).write(to: trueDoc)

        // entry/dir -> ../target/sub ; entry/link.md -> dir/../doc.md
        // POSIX resolves entry/link.md to target/doc.md, NOT entry/doc.md.
        let dirLink = entry.appendingPathComponent("dir")
        try FileManager.default.createSymbolicLink(atPath: dirLink.path, withDestinationPath: "../target/sub")
        let linkMD = entry.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(atPath: linkMD.path, withDestinationPath: "dir/../doc.md")

        let resolved = try DocumentOpenSupport.resolveForOpening(linkMD).get()
        // Assert on RAW returned URL (do NOT call resolvingSymlinksInPath on resolved!).
        let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey])
        XCTAssertEqual(values.isRegularFile, true)
        XCTAssertNotEqual(values.isSymbolicLink, true)
        XCTAssertNotEqual(values.isAliasFile, true)
        XCTAssertEqual(try fileInode(at: resolved), try fileInode(at: trueDoc),
                       "Resolved URL must point to true target inode, not decoy sibling")
        XCTAssertNotEqual(try fileInode(at: resolved), try fileInode(at: decoyDoc))
        XCTAssertEqual(try String(contentsOf: resolved, encoding: .utf8), "# True Target\n")

        // Also test a direct path containing `..` after a symlinked directory component.
        let directRelative = entry.appendingPathComponent("dir").appendingPathComponent("..").appendingPathComponent("doc.md")
        let resolvedDirect = try DocumentOpenSupport.resolveForOpening(directRelative).get()
        XCTAssertEqual(try fileInode(at: resolvedDirect), try fileInode(at: trueDoc))
    }

    func testResolveForOpeningReturnsRealRegularTargetForSymlinksAliasesAndChainedLinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sub = dir.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let target = dir.appendingPathComponent("AGENTS.md")
        try Data("# Agents\n".utf8).write(to: target)

        let absSymlink = dir.appendingPathComponent("CLAUDE.md")
        try FileManager.default.createSymbolicLink(at: absSymlink, withDestinationURL: target)

        let relSymlink = sub.appendingPathComponent("RELATIVE.md")
        try FileManager.default.createSymbolicLink(atPath: relSymlink.path, withDestinationPath: "../AGENTS.md")

        let chainedSymlink = dir.appendingPathComponent("CHAIN.md")
        try FileManager.default.createSymbolicLink(atPath: chainedSymlink.path, withDestinationPath: "CLAUDE.md")

        let aliasURL = dir.appendingPathComponent("ALIAS.md")
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: aliasURL)

        let linkToAlias = dir.appendingPathComponent("LINK_TO_ALIAS.md")
        try FileManager.default.createSymbolicLink(atPath: linkToAlias.path, withDestinationPath: "ALIAS.md")

        let targetInode = try fileInode(at: target)

        for candidate in [target, absSymlink, relSymlink, chainedSymlink, aliasURL, linkToAlias] {
            let resolved = try DocumentOpenSupport.resolveForOpening(candidate).get()
            let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey])
            XCTAssertEqual(values.isRegularFile, true, "Raw resolved URL for \(candidate.lastPathComponent) must be regular file")
            XCTAssertNotEqual(values.isSymbolicLink, true, "Raw resolved URL for \(candidate.lastPathComponent) must not remain a symlink")
            XCTAssertNotEqual(values.isAliasFile, true, "Raw resolved URL for \(candidate.lastPathComponent) must not remain an alias")
            XCTAssertEqual(try fileInode(at: resolved), targetInode, "Inode mismatch for \(candidate.lastPathComponent)")
        }

        // Plain regular files keep their exact path (preserving /var vs /private/var).
        XCTAssertEqual(try DocumentOpenSupport.resolveForOpening(target).get().path, target.path)
    }

    func testResolveForOpeningFailsExplicitlyOnBrokenSymlinkLoopAndBrokenAlias() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportBroken-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Broken symlink fails with fileReadNoSuchFile (260) / ENOENT, never passing public.symlink to AppKit.
        let brokenSymlink = dir.appendingPathComponent("broken.md")
        try FileManager.default.createSymbolicLink(atPath: brokenSymlink.path, withDestinationPath: "missing-target.md")
        switch DocumentOpenSupport.resolveForOpening(brokenSymlink) {
        case .success(let unexpected):
            XCTFail("Broken symlink must fail resolution, got \(unexpected.path)")
        case .failure(let error):
            let ns = error as NSError
            XCTAssertEqual(ns.domain, NSCocoaErrorDomain)
            XCTAssertEqual(ns.code, CocoaError.fileReadNoSuchFile.rawValue)
            XCTAssertEqual(DocumentOpenSupport.failureReason(for: error, url: brokenSymlink), .resourceUnavailable)
        }

        // Symlink loop returns failure with ELOOP instead of hanging or passing public.symlink.
        let loopA = dir.appendingPathComponent("loopA.md")
        let loopB = dir.appendingPathComponent("loopB.md")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loopB.md")
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loopA.md")
        switch DocumentOpenSupport.resolveForOpening(loopA) {
        case .success:
            XCTFail("Symlink loop must fail resolution")
        case .failure(let error):
            XCTAssertEqual(DocumentOpenSupport.failureReason(for: error, url: loopA), .resourceUnavailable)
        }

        // Broken Finder alias returns failure immediately.
        let ephemeral = dir.appendingPathComponent("ephemeral.md")
        try Data("# Temp\n".utf8).write(to: ephemeral)
        let brokenAlias = dir.appendingPathComponent("broken-alias.md")
        let bookmark = try ephemeral.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: brokenAlias)
        try FileManager.default.removeItem(at: ephemeral)
        if case .success = DocumentOpenSupport.resolveForOpening(brokenAlias) {
            XCTFail("Broken Finder alias must fail resolution")
        }

        // Non-file URLs are returned unchanged.
        let remote = URL(string: "https://example.com/readme.md")!
        XCTAssertEqual(DocumentOpenSupport.resolve(remote), remote)
    }

    // MARK: - BoundedFileReader Non-Regular File Error Distinction (M3)

    func testBoundedFileReaderDistinguishesSymlinkAndDirectoryFromFileTooLarge() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BoundedFileReaderKind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("tiny.md")
        try Data("# Tiny\n".utf8).write(to: target)
        let link = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try BoundedFileReader.read(link, maxBytes: 1024)) { error in
            let cocoa = error as? CocoaError
            XCTAssertEqual(cocoa?.code, .fileReadUnsupportedScheme,
                           "Small symlink must not be misreported as fileReadTooLarge")
        }
        XCTAssertThrowsError(try BoundedFileReader.read(dir, maxBytes: 1024)) { error in
            let cocoa = error as? CocoaError
            XCTAssertEqual(cocoa?.code, .fileReadUnsupportedScheme)
        }
    }

    // MARK: - Error Classification, Stripped-NSError Fallback & Recovery (M8, L3)

    func testCaptureOpenFailurePreservesWrappedAndStrippedDocumentReadFailures() {
        let original = DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge), reason: .invalidInput)
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadTooLarge.rawValue,
            userInfo: [NSUnderlyingErrorKey: original as NSError]
        )
        let captured = DocumentOpenSupport.captureOpenFailure(wrapped, for: URL(fileURLWithPath: "/private/secret/huge.md"))
        XCTAssertEqual(captured.id, original.incident.id)
        XCTAssertEqual(captured.kind, .fileTooLarge)
        XCTAssertEqual(captured.codes.first?.code, CocoaError.fileReadTooLarge.rawValue)
        XCTAssertFalse(captured.report.contains("secret"))

        // Copied NSError stripped of NSRecoveryAttempterErrorKey (DocumentRead domain, code 263)
        let strippedOversize = NSError(domain: DocumentReadFailure.errorDomain, code: CocoaError.fileReadTooLarge.rawValue)
        let fallbackOversize = DocumentOpenSupport.captureOpenFailure(strippedOversize, for: URL(fileURLWithPath: "/private/big.md"))
        XCTAssertEqual(fallbackOversize.kind, .fileTooLarge)
        XCTAssertEqual(fallbackOversize.reason, .invalidInput)

        // Plain CocoaError(.fileReadTooLarge) without DocumentReadFailure wrapper
        let cocoaOversize = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadTooLarge.rawValue)
        let fallbackCocoa = DocumentOpenSupport.captureOpenFailure(cocoaOversize, for: URL(fileURLWithPath: "/private/big.md"))
        XCTAssertEqual(fallbackCocoa.kind, .fileTooLarge)
        XCTAssertEqual(fallbackCocoa.reason, .invalidInput)

        // Stripped DocumentRead domain corrupt/encoding failure -> .fileRead + .invalidInput
        let strippedCorrupt = NSError(domain: DocumentReadFailure.errorDomain, code: CocoaError.fileReadCorruptFile.rawValue)
        let fallbackCorrupt = DocumentOpenSupport.captureOpenFailure(strippedCorrupt, for: URL(fileURLWithPath: "/private/bad.md"))
        XCTAssertEqual(fallbackCorrupt.kind, .fileRead)
        XCTAssertEqual(fallbackCorrupt.reason, .invalidInput)

        // Recovery action offers Open in External Editor for .fileTooLarge when a file URL is known
        let targetURL = URL(fileURLWithPath: "/tmp/oversize.md")
        let tooLargeRecovery = DocumentOpenSupport.recoveryAction(for: fallbackOversize, targetURL: targetURL, chooseAnotherFile: {})
        XCTAssertEqual(tooLargeRecovery.title, "Open in External Editor")
        let readRecovery = DocumentOpenSupport.recoveryAction(for: fallbackCorrupt, targetURL: targetURL, chooseAnotherFile: {})
        XCTAssertEqual(readRecovery.title, "Choose Another File")
    }

    func testFailureReasonClassifiesDirectoriesUnsupportedFilesMissingAndLocalDotICloudFilesAccurately() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportReasons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let unknown256 = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue)]
        )

        let folder = dir.appendingPathComponent("notes.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: folder), .invalidInput)

        let pdf = dir.appendingPathComponent("secret-report.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdf)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: pdf), .invalidInput)

        // Real iCloud fault UTI (.icloud with bplist or com.apple.icloud-file-fault) -> resourceUnavailable;
        // ordinary local file merely named .ordinary.icloud that is NOT an iCloud fault must not falsely be resourceUnavailable
        // unless macOS itself classifies it as com.apple.icloud-file-fault or ubiquitous notDownloaded.
        let ordinaryLocal = dir.appendingPathComponent("ordinary.md")
        try Data("# Plain\n".utf8).write(to: ordinaryLocal)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: ordinaryLocal), .operationFailed)

        let missing = dir.appendingPathComponent("gone.md")
        let missingErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadNoSuchFile.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))]
        )
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: missingErr, url: missing), .resourceUnavailable)

        let permErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadNoPermission.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))]
        )
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: permErr, url: pdf), .resourceUnavailable)

        let incident = DocumentOpenSupport.captureOpenFailure(unknown256, for: pdf)
        XCTAssertEqual(incident.kind, .fileRead)
        XCTAssertEqual(incident.reason, .invalidInput)
        XCTAssertTrue(incident.report.contains("Failure category: invalidInput"))
        XCTAssertFalse(incident.report.contains("secret-report"))
        XCTAssertFalse(incident.report.contains(dir.path))
    }

    // MARK: - ReadingJourney Finder Alias Restore & Stale Failure Guard (M6)

    @MainActor
    func testReadingJourneyResolvesAliasBeforePendingAndIgnoresStaleFailedNavigation() throws {
        let name = "ReadingJourneyAliasTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ReadingJourneyAlias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetA = dir.appendingPathComponent("targetA.md")
        let targetB = dir.appendingPathComponent("targetB.md")
        try Data("# A\n".utf8).write(to: targetA)
        try Data("# B\n".utf8).write(to: targetB)

        // Replace an earlier history entry with a Finder alias pointing to targetA.
        let aliasA = dir.appendingPathComponent("aliasA.md")
        let bookmark = try targetA.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: aliasA)

        let store = ReadingJourneyStore(defaults: defaults)
        let savedState = ReadingSnapshot(id: "sec", hash: "1234", index: 7, top: 80, scrollY: 400, zoom: 1.25)
        store.followedLink(from: aliasA, state: savedState, to: targetB)

        final class MockOpenController: DocumentOpening {
            var openedURLs: [URL] = []
            var pendingHandlers: [(URL, (NSDocument?, Bool, (any Error)?) -> Void)] = []
            var autoCompleteSuccess = true
            var onOpen: ((URL) -> Void)?
            func openDocument(_ sender: Any?) {}
            func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
                openedURLs.append(url)
                onOpen?(url)
                if autoCompleteSuccess {
                    completionHandler(nil, false, nil)
                } else {
                    pendingHandlers.append((url, completionHandler))
                }
            }
        }

        let controller = MockOpenController()
        let navigated = expectation(description: "navigated back through alias")
        controller.onOpen = { _ in navigated.fulfill() }

        store.navigate(-1, from: targetB, state: .initial, controller: controller)
        wait(for: [navigated], timeout: 5)

        let opened = try XCTUnwrap(controller.openedURLs.first)
        XCTAssertEqual(try fileInode(at: opened), try fileInode(at: targetA))
        XCTAssertEqual(store.consumeRestore(for: targetA), savedState,
                       "Pending restore must be keyed by resolved target so consumeRestore(target) succeeds")
        XCTAssertNil(store.consumeRestore(for: aliasA),
                     "Unresolved alias key must not hold a leaked pending snapshot")

        // Now test stale failed navigation not clobbering a newer successful navigation.
        controller.autoCompleteSuccess = false
        let startedFirst = expectation(description: "first forward started")
        controller.onOpen = { _ in startedFirst.fulfill() }
        store.navigate(1, from: targetA, state: savedState, controller: controller)
        wait(for: [startedFirst], timeout: 5)
        let staleCompletion = controller.pendingHandlers.removeFirst().1

        // Start a newer Back navigation that succeeds before the stale one fails.
        controller.autoCompleteSuccess = true
        let startedSecond = expectation(description: "second back started")
        controller.onOpen = { _ in startedSecond.fulfill() }
        store.navigate(-1, from: targetB, state: .initial, controller: controller)
        wait(for: [startedSecond], timeout: 5)
        let cursorAfterSecond = store.cursor

        // Complete the stale first navigation with an error; it must NOT roll back cursorAfterSecond.
        staleCompletion(nil, false, CocoaError(.fileReadUnknown))
        let settled = expectation(description: "main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(store.cursor, cursorAfterSecond,
                       "A stale failed navigation must never roll back a newer navigation")
    }

    // MARK: - RecentDocumentHistory Deduplication on Alias Reopen (L2)

    func testRecentDocumentHistoryReplacesAliasWithResolvedTargetOnSuccessfulReopen() {
        let name = "RecentHistoryReplace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }

        let alias = URL(fileURLWithPath: "/tmp/alias.md")
        let target = URL(fileURLWithPath: "/tmp/target.md")
        let missing = URL(fileURLWithPath: "/tmp/unavailable.md")

        let history = RecentDocumentHistory(defaults: defaults, limit: 10)
        history.migrate([alias, missing])
        history.record(target, replacing: alias)

        XCTAssertEqual(history.urls, [target, missing],
                       "Reopening an alias must replace the alias entry with the resolved target while keeping unavailable entries")
    }
}
