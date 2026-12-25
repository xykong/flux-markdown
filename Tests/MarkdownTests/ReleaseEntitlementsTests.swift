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
        // B30-29: Assert a cleanly reaped subprocess (no timeout, no lost status, no unresolved ownership,
        // no forced descendant cleanup), exact exit status 1 on negative cases, AND the policy-difference
        // diagnostic naming the exact offending key (never passing on usage/malformed-input/125 errors!).
        let validator = root.appendingPathComponent("scripts/verify-entitlements-plist.py").path
        func runValidator(role: String, plist: [String: Any]) throws -> BoundedSubprocessResult {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let res = try runBoundedSubprocess(
                executable: "/usr/bin/python3",
                arguments: [validator, role, "arm64"],
                stdinData: data,
                timeout: 15.0
            )
            XCTAssertFalse(res.timedOut, "verify-entitlements-plist.py timed out for role \(role)")
            XCTAssertTrue(res.leaderReaped, "verify-entitlements-plist.py leader was not cleanly reaped")
            XCTAssertFalse(res.statusUnavailable, "verify-entitlements-plist.py wait status was unavailable")
            XCTAssertFalse(res.unresolvedOwnership, "verify-entitlements-plist.py had unresolved process ownership")
            XCTAssertFalse(res.killedSurvivingDescendants, "verify-entitlements-plist.py required forced descendant cleanup")
            return res
        }

        let validApp: [String: Any] = [
            "com.apple.security.files.user-selected.read-only": true,
            "com.apple.security.network.client": true,
            "com.apple.security.cs.allow-jit": true,
            "com.apple.security.print": true,
            "com.apple.security.files.downloads.read-write": true,
        ]
        let validRes = try runValidator(role: "FluxMarkdown.app", plist: validApp)
        XCTAssertEqual(validRes.terminationStatus, 0, "Expected valid app entitlements to pass; stderr=\(validRes.stderrString)")

        var badInt = validApp
        badInt["com.apple.security.print"] = 1 // integer instead of boolean
        let badIntRes = try runValidator(role: "FluxMarkdown.app", plist: badInt)
        XCTAssertEqual(badIntRes.terminationStatus, 1, "Expected integer-for-bool rejection with status 1; stderr=\(badIntRes.stderrString)")
        XCTAssertTrue(badIntRes.stderrString.contains("release entitlements differ from audited policy:"),
                      "Expected policy-difference diagnostic; got: \(badIntRes.stderrString)")
        XCTAssertTrue(badIntRes.stderrString.contains("changed={") && badIntRes.stderrString.contains("com.apple.security.print"),
                      "Expected changed key com.apple.security.print in diagnostic; got: \(badIntRes.stderrString)")
        XCTAssertFalse(badIntRes.stderrString.contains("invalid entitlements plist"))

        var badDebug = validApp
        badDebug["com.apple.security.get-task-allow"] = true
        let badDebugRes = try runValidator(role: "FluxMarkdown.app", plist: badDebug)
        XCTAssertEqual(badDebugRes.terminationStatus, 1, "Expected debug entitlement rejection with status 1; stderr=\(badDebugRes.stderrString)")
        XCTAssertTrue(badDebugRes.stderrString.contains("release entitlements differ from audited policy:"),
                      "Expected policy-difference diagnostic; got: \(badDebugRes.stderrString)")
        XCTAssertTrue(badDebugRes.stderrString.contains("extra=['com.apple.security.get-task-allow']"),
                      "Expected extra debug entitlement key in diagnostic; got: \(badDebugRes.stderrString)")
        XCTAssertFalse(badDebugRes.stderrString.contains("invalid entitlements plist"))
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
