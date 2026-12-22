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

        let dataLock = NSLock()
        var capturedData = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            capturedData = bytes
            dataLock.unlock()
            readDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            exited.signal()
        }
        // B12-26: Require BOTH child termination AND pipe EOF completion; escalate to SIGKILL
        // with bounded reap on timeout and NEVER read shared output buffer if either timed out.
        if exited.wait(timeout: .now() + 10.0) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 1.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2.0)
            }
            try? pipe.fileHandleForReading.close()
            XCTFail("diagnose-quicklook.sh exceeded 10s deadline")
            return
        }
        if readDone.wait(timeout: .now() + 3.0) == .timedOut {
            try? pipe.fileHandleForReading.close()
            XCTFail("diagnose-quicklook.sh output pipe did not reach EOF within 3s of exit")
            return
        }
        dataLock.lock()
        let data = capturedData
        dataLock.unlock()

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

    private func readPSField(_ pid: Int32, field: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", String(pid), "-o", "\(field)="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    func testCollectorExitsWithSignalStatusAndDoesNotResumeOnSIGTERM() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ql-sigterm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("FluxMarkdown.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = app.appendingPathComponent("Contents/Info.plist")
        let metadata: [String: Any] = ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: info)

        let startedMarker = directory.appendingPathComponent("pluginkit-started")
        let helperPIDFile = directory.appendingPathComponent("helper.pid")
        let hungPK = directory.appendingPathComponent("hung-pk")
        // B13-30 & B13-38: Record the helper's own PID so we verify the helper itself is terminated!
        try """
        #!/bin/bash
        echo "$$" > "\(helperPIDFile.path).tmp" && mv "\(helperPIDFile.path).tmp" "\(helperPIDFile.path)"
        touch "\(startedMarker.path)"
        sleep 30
        """.write(to: hungPK, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hungPK.path)

        let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("scripts/diagnose-quicklook.sh").path, "--app", app.path]
        var env = ProcessInfo.processInfo.environment
        env["FLUX_DIAG_MOCK_MODE"] = "0"
        env["FLUX_DIAG_CMD_TIMEOUT"] = "20"
        env["FLUX_DIAG_PLUGINKIT_BIN"] = hungPK.path
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let childPID = process.processIdentifier
        let expectedPPID = String(getpid())
        let expectedLstart = readPSField(childPID, field: "lstart")

        let dataLock = NSLock()
        var captured = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock(); captured = bytes; dataLock.unlock()
            readDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            exited.signal()
        }
        defer {
            // B13-38: Revalidate (pid, ppid, lstart) before any teardown signal and require confirmed exit.
            if process.isRunning && !expectedLstart.isEmpty
                && readPSField(childPID, field: "lstart") == expectedLstart
                && readPSField(childPID, field: "ppid") == expectedPPID {
                kill(childPID, SIGKILL)
                _ = exited.wait(timeout: .now() + 3.0)
            }
            try? pipe.fileHandleForReading.close()
        }

        // B13-38: Monotonic startup deadline; fail & return immediately if marker is missing or process already exited!
        let startupDeadline = ProcessInfo.processInfo.systemUptime + 10.0
        while ProcessInfo.processInfo.systemUptime < startupDeadline
                && process.isRunning
                && !FileManager.default.fileExists(atPath: startedMarker.path) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard FileManager.default.fileExists(atPath: startedMarker.path), process.isRunning else {
            XCTFail("Slow pluginkit step failed to start or collector exited early (isRunning=\(process.isRunning))")
            return
        }
        let helperPIDText = (try? String(contentsOf: helperPIDFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let helperPID = Int32(helperPIDText)
        let helperLstart = helperPID.map { readPSField($0, field: "lstart") } ?? ""

        // Revalidate (pid, ppid, lstart) before sending SIGTERM!
        guard !expectedLstart.isEmpty,
              readPSField(childPID, field: "lstart") == expectedLstart,
              readPSField(childPID, field: "ppid") == expectedPPID else {
            XCTFail("Collector process identity changed before SIGTERM")
            return
        }
        kill(childPID, SIGTERM)

        if exited.wait(timeout: .now() + 6.0) == .timedOut {
            if process.isRunning
                && readPSField(childPID, field: "lstart") == expectedLstart
                && readPSField(childPID, field: "ppid") == expectedPPID {
                kill(childPID, SIGKILL)
                XCTAssertEqual(exited.wait(timeout: .now() + 3.0), .success, "Collector did not terminate after SIGKILL")
            }
            XCTFail("diagnose-quicklook.sh resumed collection instead of terminating promptly on SIGTERM")
            return
        }
        guard readDone.wait(timeout: .now() + 3.0) == .success else {
            XCTFail("diagnose-quicklook.sh output pipe did not close after SIGTERM")
            return
        }
        dataLock.lock()
        let output = String(decoding: captured, as: UTF8.self)
        dataLock.unlock()
        XCTAssertTrue(
            process.terminationStatus == 143 || (process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM),
            "Expected SIGTERM termination status (143 or signal 15), got status=\(process.terminationStatus) reason=\(process.terminationReason.rawValue)"
        )
        XCTAssertFalse(output.contains("selected_preview_provider="), "SIGTERM must terminate without resuming later diagnostic checks")

        // Confirm the slow pluginkit helper itself disappeared after collector SIGTERM (B13-30)!
        if let helperPID, !helperLstart.isEmpty {
            let helperDead = readPSField(helperPID, field: "lstart") != helperLstart
            XCTAssertTrue(helperDead, "Slow pluginkit helper (pid=\(helperPID)) must not survive collector SIGTERM")
        }
    }
}
