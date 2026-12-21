import XCTest

final class ReleaseEntitlementsTests: XCTestCase {
    func testProjectUsesReleaseSpecificEntitlements() throws {
        let project = try String(
            contentsOf: projectRoot().appendingPathComponent("project.yml"),
            encoding: .utf8
        )

        XCTAssertTrue(project.contains("CODE_SIGN_ENTITLEMENTS: Sources/Markdown/MarkdownRelease.entitlements"))
        XCTAssertTrue(project.contains("CODE_SIGN_ENTITLEMENTS: Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements"))
        XCTAssertEqual(
            project.components(separatedBy: "CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO").count - 1,
            3,
            "App, QuickLook and search launch service Release configurations must disable Xcode's base entitlement injection."
        )
    }

    func testReleaseEntitlementsUsePortableReadOnlyHomeAccessWithoutDebugger() throws {
        let root = projectRoot()
        let appRelease = try String(
            contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownRelease.entitlements"),
            encoding: .utf8
        )
        let previewRelease = try String(
            contentsOf: root.appendingPathComponent("Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements"),
            encoding: .utf8
        )

        XCTAssertFalse(appRelease.contains("com.apple.security.get-task-allow"))
        XCTAssertFalse(previewRelease.contains("com.apple.security.get-task-allow"))
        XCTAssertFalse(previewRelease.contains("temporary-exception.files.absolute-path.read-only"))
        XCTAssertFalse(previewRelease.contains("$HOME"))
        XCTAssertFalse(previewRelease.contains("/Users/"))
        XCTAssertTrue(previewRelease.contains("temporary-exception.files.home-relative-path.read-only"))
        XCTAssertTrue(previewRelease.contains("<string>/</string>"))
        XCTAssertTrue(previewRelease.contains("com.apple.security.app-sandbox"))
    }

    func testReleaseVerificationRejectsDebugEntitlementsAndExecutesPlistValidator() throws {
        let root = projectRoot()
        let script = try String(
            contentsOf: root.appendingPathComponent("scripts/verify-release-entitlements.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(script.contains("com.apple.security.get-task-allow"))
        XCTAssertTrue(script.contains("com.apple.security.temporary-exception.files.absolute-path.read-only"))
        XCTAssertTrue(script.contains("/Users/"))
        XCTAssertTrue(script.contains("release entitlements must not include"))
        XCTAssertTrue(script.contains("verify-entitlements-plist.py"))

        // Execute the real Python validator via stdin with a valid plist, an integer-for-bool plist, and a debug entitlement plist.
        let validator = root.appendingPathComponent("scripts/verify-entitlements-plist.py").path
        func runValidator(role: String, plist: [String: Any]) throws -> Int32 {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [validator, role, "arm64"]
            let inPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            inPipe.fileHandleForWriting.write(data)
            inPipe.fileHandleForWriting.closeFile()
            proc.waitUntilExit()
            return proc.terminationStatus
        }

        let validApp: [String: Any] = [
            "com.apple.security.files.user-selected.read-only": true,
            "com.apple.security.network.client": true,
            "com.apple.security.cs.allow-jit": true,
            "com.apple.security.print": true,
            "com.apple.security.files.downloads.read-write": true,
        ]
        XCTAssertEqual(try runValidator(role: "FluxMarkdown.app", plist: validApp), 0)

        var badInt = validApp
        badInt["com.apple.security.print"] = 1 // integer instead of boolean
        XCTAssertNotEqual(try runValidator(role: "FluxMarkdown.app", plist: badInt), 0)

        var badDebug = validApp
        badDebug["com.apple.security.get-task-allow"] = true
        XCTAssertNotEqual(try runValidator(role: "FluxMarkdown.app", plist: badDebug), 0)
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
