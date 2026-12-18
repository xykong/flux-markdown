import XCTest
import AppKit
import UniformTypeIdentifiers

final class DocumentOpenSupportTests: XCTestCase {

    // MARK: - Readable Content Types

    func testReadableContentTypesCoverDeclaredMarkdownAndTSVTypesWithMarkdownFirst() throws {
        let types = DocumentContentTypes.readableContentTypes
        let identifiers = types.map(\.identifier)

        XCTAssertEqual(identifiers.first, "net.daringfireball.markdown",
                       "Canonical Markdown type must come first so new documents default to .md")
        XCTAssertEqual(identifiers.count, Set(identifiers).count,
                       "readableContentTypes must not contain duplicate identifiers")
        XCTAssertTrue(types.contains(.plainText), "plainText must remain readable")
        XCTAssertTrue(types.contains(.tabSeparatedText), "TSV must remain readable")

        // Every LaunchServices UTI mapped to a supported extension (including third-party UTIs
        // like Microsoft Word's public.markdown that omit public.plain-text conformance) must be included.
        for ext in DocumentContentTypes.supportedExtensions {
            let registered = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
            for type in registered {
                XCTAssertTrue(types.contains(type),
                              "Missing LaunchServices type \(type.identifier) for .\(ext)")
            }
            if let preferred = UTType(filenameExtension: ext) {
                XCTAssertTrue(types.contains(preferred),
                              "Missing preferred type \(preferred.identifier) for .\(ext)")
            }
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

        // Imported declarations must include public.markdown and net.ia.markdown conforming to public.plain-text
        // so SwiftUI's DocumentGroup can resolve and open them even without Word/iA Writer installed.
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

    // MARK: - Symlink and Finder Alias Resolution

    func testResolveForOpeningFollowsAbsoluteRelativeChainedSymlinksAndFinderAliases() throws {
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

        let canonicalTarget = target.standardizedFileURL.resolvingSymlinksInPath().path

        for candidate in [target, absSymlink, relSymlink, chainedSymlink, aliasURL] {
            let resolved = try DocumentOpenSupport.resolveForOpening(candidate).get()
            XCTAssertEqual(resolved.standardizedFileURL.resolvingSymlinksInPath().path, canonicalTarget,
                           "Failed to resolve \(candidate.lastPathComponent)")
        }

        // Plain regular files keep their exact standardized path (preserving /var vs /private/var).
        XCTAssertEqual(try DocumentOpenSupport.resolveForOpening(target).get().path, target.standardizedFileURL.path)
    }

    func testResolveForOpeningResolvesBrokenSymlinkToTargetAndFailsExplicitlyOnBrokenAliasOrLoop() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportBroken-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Broken symlink resolves to its missing destination so AppKit produces fileReadNoSuchFile (260),
        // not NSCocoaErrorDomain:256 "cannot open symbolic link".
        let brokenSymlink = dir.appendingPathComponent("broken.md")
        try FileManager.default.createSymbolicLink(atPath: brokenSymlink.path, withDestinationPath: "missing-target.md")
        let resolvedBroken = try DocumentOpenSupport.resolveForOpening(brokenSymlink).get()
        XCTAssertEqual(resolvedBroken.lastPathComponent, "missing-target.md")

        // Symlink loop returns failure immediately instead of hanging or passing public.symlink to AppKit.
        let loopA = dir.appendingPathComponent("loopA.md")
        let loopB = dir.appendingPathComponent("loopB.md")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loopB.md")
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loopA.md")
        if case .success = DocumentOpenSupport.resolveForOpening(loopA) {
            XCTFail("Symlink loop must fail resolution")
        }

        // Broken Finder alias returns failure immediately instead of passing com.apple.alias-file to AppKit.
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

    // MARK: - Error Classification and DocumentReadFailure Preservation

    func testCaptureOpenFailurePreservesWrappedDocumentReadFailureWithoutDowngradingFileTooLarge() {
        let original = DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge))
        let bridged = original as NSError
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadTooLarge.rawValue,
            userInfo: [NSUnderlyingErrorKey: bridged]
        )

        let captured = DocumentOpenSupport.captureOpenFailure(wrapped, for: URL(fileURLWithPath: "/private/secret/huge.md"))
        XCTAssertEqual(captured.id, original.incident.id, "Must reuse original frozen incident without double-capturing")
        XCTAssertEqual(captured.kind, .fileTooLarge, "Must preserve .fileTooLarge instead of downgrading to .fileRead")
        XCTAssertEqual(captured.codes.first?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(captured.codes.first?.code, CocoaError.fileReadTooLarge.rawValue)
        XCTAssertFalse(captured.report.contains("secret"))
        XCTAssertFalse(captured.report.contains("huge.md"))
    }

    func testFailureReasonClassifiesUnsupportedTypesDirectoriesMissingAndICloudStubsPrivately() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentOpenSupportReasons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let unknown256 = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue)]
        )

        // 1. Directory -> invalidInput
        let folder = dir.appendingPathComponent("notes.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: folder), .invalidInput)

        // 2. Unsupported file type (.pdf) -> invalidInput
        let pdf = dir.appendingPathComponent("secret-report.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdf)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: pdf), .invalidInput)

        // 3. iCloud stub (.icloud) -> resourceUnavailable
        let icloudStub = dir.appendingPathComponent(".private-note.md.icloud")
        try Data("bplist00".utf8).write(to: icloudStub)
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: unknown256, url: icloudStub), .resourceUnavailable)

        // 4. Missing file (260) -> resourceUnavailable
        let missing = dir.appendingPathComponent("gone.md")
        let missingErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadNoSuchFile.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))]
        )
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: missingErr, url: missing), .resourceUnavailable)

        // 5. Permission denied (257) -> resourceUnavailable
        let permErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadNoPermission.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))]
        )
        XCTAssertEqual(DocumentOpenSupport.failureReason(for: permErr, url: pdf), .resourceUnavailable)

        // 6. Captured incident includes typed reason and excludes private paths/filenames
        let incident = DocumentOpenSupport.captureOpenFailure(unknown256, for: pdf)
        XCTAssertEqual(incident.kind, .fileRead)
        XCTAssertEqual(incident.reason, .invalidInput)
        XCTAssertTrue(incident.report.contains("Failure category: invalidInput"))
        XCTAssertFalse(incident.report.contains("secret-report"))
        XCTAssertFalse(incident.report.contains(dir.path))
    }
}
