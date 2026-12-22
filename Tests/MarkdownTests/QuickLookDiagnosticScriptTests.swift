import XCTest

final class QuickLookDiagnosticScriptTests: XCTestCase {
    func testCollectorDoesNotExposePathsOrMalformedMetadataAndDoesNotModifyBundle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("private-person-private-doc.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = contents.appendingPathComponent("Info.plist")
        let metadata: [String: Any] = ["CFBundleShortVersionString": "/Users/private-person/private-doc.md", "CFBundleVersion": "475"]
        let bytes = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
        try bytes.write(to: info)
        let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        // Inject deterministic mock system outputs and enforce a hard timeout so unit tests never
        // depend on live host LaunchServices/pluginkit/defaults or block indefinitely (B9-38).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("scripts/diagnose-quicklook.sh").path, "--app", app.path]
        var env = ProcessInfo.processInfo.environment
        env["FLUX_DIAG_MOCK_MODE"] = "1"
        env["FLUX_DIAG_MOCK_MACOS_VERSION"] = "15.1"
        env["FLUX_DIAG_MOCK_MACOS_BUILD"] = "24B83"
        env["FLUX_DIAG_MOCK_ARCH"] = "arm64"
        env["FLUX_DIAG_MOCK_APP_SIG_RC"] = "1"
        env["FLUX_DIAG_MOCK_EXT_SIG_RC"] = "1"
        env["FLUX_DIAG_MOCK_SPCTL_RC"] = "1"
        env["FLUX_DIAG_MOCK_PLUGINKIT_RC"] = "0"
        env["FLUX_DIAG_MOCK_PLUGINKIT_OUT"] = "+ com.xykong.Markdown.QuickLook(1.0) id date /Users/private-person/MarkdownPreview.appex"
        env["FLUX_DIAG_MOCK_DISPLAY_ORDER"] = "(\n    \"com.xykong.Markdown.QuickLook\"\n)"
        env["FLUX_DIAG_MOCK_DEFAULT_MD_HANDLER"] = "com.example.Editor"
        env["FLUX_DIAG_CMD_TIMEOUT"] = "5"
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        var data = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            exited.signal()
        }
        if exited.wait(timeout: .now() + 10.0) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2.0)
            XCTFail("diagnose-quicklook.sh exceeded 10s deadline")
            return
        }
        _ = readDone.wait(timeout: .now() + 2.0)

        let output = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(output.contains("app_version=invalid"))
        XCTAssertTrue(output.contains("app_build=475"))
        XCTAssertTrue(output.contains("extension_registrations=1"))
        XCTAssertTrue(output.contains("extension_enabled_registrations=1"))
        XCTAssertTrue(output.contains("flux_first_in_saved_order=true"))
        XCTAssertTrue(output.contains("default_md_handler=com.example.Editor"))
        XCTAssertTrue(output.contains("selected_preview_provider=unknown"))
        XCTAssertFalse(output.contains("private-person"))
        XCTAssertFalse(output.contains(app.path))
        XCTAssertEqual(try Data(contentsOf: info), bytes)
    }
}
