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

    private enum PSProbeResult: Equatable {
        case running(String)
        case exited
        case inspectFailed(String)
    }

    /// Bounded, typed `/bin/ps` probe that distinguishes confirmed exit, running identity, and
    /// inspection failure so missing evidence is never misclassified as clean termination (B14-24).
    private func probePSField(_ pid: Int32, field: String, timeout: TimeInterval = 2.0) -> PSProbeResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", String(pid), "-o", "\(field)="]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            return .inspectFailed("launch-error:\(error)")
        }
        let dataLock = NSLock()
        var outBytes = Data()
        var errBytes = Data()
        let outDone = DispatchSemaphore(value: 0)
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let b = out.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock(); outBytes = b; dataLock.unlock()
            outDone.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let b = err.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock(); errBytes = b; dataLock.unlock()
            errDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            p.waitUntilExit()
            exited.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 0.5)
            }
            try? out.fileHandleForReading.close()
            try? err.fileHandleForReading.close()
            return .inspectFailed("ps-timeout")
        }
        guard outDone.wait(timeout: .now() + 1.0) == .success,
              errDone.wait(timeout: .now() + 1.0) == .success else {
            try? out.fileHandleForReading.close()
            try? err.fileHandleForReading.close()
            return .inspectFailed("ps-pipe-timeout")
        }
        dataLock.lock()
        let value = String(decoding: outBytes, as: UTF8.self)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let errText = String(decoding: errBytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        dataLock.unlock()
        if p.terminationStatus == 0 {
            return value.isEmpty ? .exited : .running(value)
        }
        if p.terminationStatus == 1 && value.isEmpty && errText.isEmpty {
            return .exited
        }
        return .inspectFailed("ps-status:\(p.terminationStatus):\(errText)")
    }

    private func isSameProcessRunning(_ pid: Int32, expectedLstart: String, expectedPPID: String? = nil) -> Bool {
        guard case .running(let liveLstart) = probePSField(pid, field: "lstart"),
              liveLstart == expectedLstart else {
            return false
        }
        if let expectedPPID {
            guard case .running(let livePPID) = probePSField(pid, field: "ppid"),
                  livePPID == expectedPPID else {
                return false
            }
        }
        return true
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
        // B13-30, B13-38, B14-24: Publish ready marker ONLY after PID file write succeeds!
        try """
        #!/bin/bash
        if echo "$$" > "\(helperPIDFile.path).tmp" && mv "\(helperPIDFile.path).tmp" "\(helperPIDFile.path)"; then
          touch "\(startedMarker.path)"
        else
          exit 91
        fi
        sleep 30
        """.write(to: hungPK, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hungPK.path)

        // B27-54: Provide deterministic fast substitutes for preliminary system checks (sw_vers,
        // uname, PlistBuddy, codesign, spctl) while preserving the real supervisor and slow
        // pluginkit child so machine load on Gatekeeper/codesign can never prevent startup!
        func makeFastShim(_ name: String, body: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try ("#!/bin/bash\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let fastSwVers = try makeFastShim("fast-sw_vers", body: "echo 15.0")
        let fastUname = try makeFastShim("fast-uname", body: "echo arm64")
        let fastPlist = try makeFastShim("fast-plistbuddy", body: "echo 1.0.0")
        let fastPass = try makeFastShim("fast-pass", body: "exit 0")

        let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("scripts/diagnose-quicklook.sh").path, "--app", app.path]
        var env = ProcessInfo.processInfo.environment
        env["FLUX_DIAG_MOCK_MODE"] = "0"
        env["FLUX_DIAG_CMD_TIMEOUT"] = "20"
        env["FLUX_DIAG_SW_VERS_BIN"] = fastSwVers.path
        env["FLUX_DIAG_UNAME_BIN"] = fastUname.path
        env["FLUX_DIAG_PLISTBUDDY_BIN"] = fastPlist.path
        env["FLUX_DIAG_CODESIGN_BIN"] = fastPass.path
        env["FLUX_DIAG_SPCTL_BIN"] = fastPass.path
        env["FLUX_DIAG_PLUGINKIT_BIN"] = hungPK.path
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let childPID = process.processIdentifier
        let expectedPPID = String(getpid())
        guard case .running(let expectedLstart) = probePSField(childPID, field: "lstart") else {
            process.terminate()
            XCTFail("Failed to capture collector initial process identity")
            return
        }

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
        var trackedHelperPID: Int32? = nil
        var trackedHelperLstart: String? = nil
        defer {
            // B13-38: Revalidate (pid, ppid, lstart) before any teardown signal and require confirmed exit.
            if process.isRunning && isSameProcessRunning(childPID, expectedLstart: expectedLstart, expectedPPID: expectedPPID) {
                kill(childPID, SIGKILL)
                _ = exited.wait(timeout: .now() + 3.0)
            }
            if let hp = trackedHelperPID, let hl = trackedHelperLstart,
               isSameProcessRunning(hp, expectedLstart: hl) {
                kill(hp, SIGKILL)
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
        // B14-24: Require a valid helper PID and initial running identity BEFORE signaling collector!
        let helperPIDText = try String(contentsOf: helperPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let helperPID = try XCTUnwrap(Int32(helperPIDText), "Invalid helper PID file content: \(helperPIDText)")
        guard case .running(let helperLstart) = probePSField(helperPID, field: "lstart") else {
            XCTFail("Failed to verify running helper identity for pid=\(helperPID) before SIGTERM")
            return
        }
        trackedHelperPID = helperPID
        trackedHelperLstart = helperLstart

        // Revalidate (pid, ppid, lstart) before sending SIGTERM!
        guard isSameProcessRunning(childPID, expectedLstart: expectedLstart, expectedPPID: expectedPPID) else {
            XCTFail("Collector process identity changed before SIGTERM")
            return
        }
        kill(childPID, SIGTERM)

        if exited.wait(timeout: .now() + 6.0) == .timedOut {
            if process.isRunning && isSameProcessRunning(childPID, expectedLstart: expectedLstart, expectedPPID: expectedPPID) {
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

        // B13-30 & B14-24: Confirm the slow pluginkit helper exited (distinguishing confirmed exit / replaced
        // identity from ps inspection failure with bounded retry).
        let verifyDeadline = ProcessInfo.processInfo.systemUptime + 3.0
        var lastProbe: PSProbeResult = .inspectFailed("not-polled")
        while ProcessInfo.processInfo.systemUptime < verifyDeadline {
            lastProbe = probePSField(helperPID, field: "lstart")
            switch lastProbe {
            case .exited:
                return
            case .running(let live) where live != helperLstart:
                return
            case .running, .inspectFailed:
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        XCTFail("Slow pluginkit helper (pid=\(helperPID)) did not confirm exit after collector SIGTERM; lastProbe=\(lastProbe)")
    }

    /// B27-54: Verify a slow/timing-out preliminary check (spctl) is cleanly distinguished from a
    /// pluginkit interruption, completes within its bounded timeout, and never silently passes.
    func testSlowPreliminaryCheckFailureIsDistinguishedFromPluginkitInterruption() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ql-prelim-slow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("FluxMarkdown.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = app.appendingPathComponent("Contents/Info.plist")
        let metadata: [String: Any] = ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: info)

        func makeShim(_ name: String, body: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try ("#!/bin/bash\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let fastSwVers = try makeShim("fast-sw_vers", body: "echo 15.0")
        let fastUname = try makeShim("fast-uname", body: "echo arm64")
        let fastPlist = try makeShim("fast-plistbuddy", body: "echo 1.0.0")
        let fastPass = try makeShim("fast-pass", body: "exit 0")
        let slowSpctl = try makeShim("slow-spctl", body: "sleep 10")
        let pkMarker = directory.appendingPathComponent("pk-ran")
        let fastPK = try makeShim("fast-pk", body: "touch \"\(pkMarker.path)\"; echo '+ com.xykong.Markdown.QuickLook(1.0.0)'")

        let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["FLUX_DIAG_MOCK_MODE"] = "0"
        env["FLUX_DIAG_CMD_TIMEOUT"] = "1"
        env["FLUX_DIAG_SW_VERS_BIN"] = fastSwVers.path
        env["FLUX_DIAG_UNAME_BIN"] = fastUname.path
        env["FLUX_DIAG_PLISTBUDDY_BIN"] = fastPlist.path
        env["FLUX_DIAG_CODESIGN_BIN"] = fastPass.path
        env["FLUX_DIAG_SPCTL_BIN"] = slowSpctl.path
        env["FLUX_DIAG_PLUGINKIT_BIN"] = fastPK.path

        // B28-63: Drain stdout/stderr concurrently in a dedicated process group and take an explicit
        // timeout branch that terminates and reaps the group before returning (never calling blocking
        // `readDataToEndOfFile()` after a failed wait assertion or full pipe!).
        let runResult = try runBoundedDiagnosticProcess(
            executablePath: "/bin/bash",
            arguments: [root.appendingPathComponent("scripts/diagnose-quicklook.sh").path, "--app", app.path],
            environment: env,
            timeout: 8.0
        )
        guard !runResult.timedOut else {
            XCTFail("Collector with 1s bounded command timeout did not finish within 8.0s; output=\(runResult.output)")
            return
        }
        let output = runResult.output
        XCTAssertEqual(runResult.terminationStatus, 0, "Bounded preliminary timeout must not look like a SIGTERM interruption (143)")
        XCTAssertTrue(output.contains("gatekeeper_assessment=timeout"), "Slow preliminary spctl check must be explicitly recorded as gatekeeper_assessment=timeout; output=\(output)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pkMarker.path), "After bounded preliminary timeout, pluginkit must still execute cleanly")
    }

    struct BoundedDiagnosticResult {
        let timedOut: Bool
        let terminationStatus: Int32
        let output: String
        let killedSurvivingDescendants: Bool
        let unresolvedOwnership: Bool
    }

    func runBoundedDiagnosticProcess(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> BoundedDiagnosticResult {
        // B29-19: Delegate to the shared bounded subprocess supervisor (`runBoundedSubprocess` in
        // TestEnvironmentIsolation.swift) which isolates output via temp files, checks the ENTIRE
        // POSIX process group independently after leader exit (catching even `>/dev/null 2>&1 &`
        // survivors!), escalates SIGTERM -> SIGKILL -> reap, and reports surviving descendants or
        // unresolved cleanup as non-zero failures!
        let result = try runBoundedSubprocess(
            executable: executablePath,
            arguments: arguments,
            environment: environment,
            timeout: timeout
        )
        let failedBySurvivors = result.killedSurvivingDescendants || result.unresolvedOwnership
        let effectiveStatus: Int32
        if result.unresolvedOwnership || result.killedSurvivingDescendants {
            effectiveStatus = 125
        } else if result.timedOut {
            effectiveStatus = 124
        } else {
            effectiveStatus = result.terminationStatus
        }
        let combined = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        return BoundedDiagnosticResult(
            timedOut: result.timedOut || failedBySurvivors,
            terminationStatus: effectiveStatus,
            output: combined,
            killedSurvivingDescendants: result.killedSurvivingDescendants,
            unresolvedOwnership: result.unresolvedOwnership
        )
    }

    /// B28-63 & B29-19: Verify bounded diagnostic helper catches BOTH pipe-holding AND redirected-output
    /// surviving descendants after leader exit, escalates SIGTERM->SIGKILL for SIGTERM-ignoring
    /// descendants on timeout, and drains output exceeding the OS pipe buffer without deadlocking.
    func testBoundedDiagnosticHelperHandlesPipeHoldingDescendantAndLargeOutput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ql-b28-63-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Leader exits immediately while a descendant keeps stdout open -> fails boundedly, zero surviving children!
        let holderPidFile = dir.appendingPathComponent("holder.pid")
        let leakScript = dir.appendingPathComponent("leak.sh")
        try """
        #!/bin/bash
        sleep 30 &
        echo $! > "\(holderPidFile.path).tmp"
        mv "\(holderPidFile.path).tmp" "\(holderPidFile.path)"
        exit 0
        """.write(to: leakScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leakScript.path)

        let start1 = ProcessInfo.processInfo.systemUptime
        let r1 = try runBoundedDiagnosticProcess(
            executablePath: leakScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            timeout: 4.0
        )
        let elapsed1 = ProcessInfo.processInfo.systemUptime - start1
        XCTAssertTrue(r1.timedOut, "Pipe-holding descendant after leader exit must fail boundedly instead of hanging")
        XCTAssertTrue(r1.killedSurvivingDescendants, "Surviving pipe-holding descendant must be reported")
        XCTAssertEqual(r1.terminationStatus, 125, "Surviving descendant must fail with bounded status 125")
        XCTAssertLessThan(elapsed1, 8.0, "Bounded cleanup must complete promptly")
        let hpidStr = try String(contentsOf: holderPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let hpid = try XCTUnwrap(Int32(hpidStr), "T-F17: holder.pid must be written and parseable: \(hpidStr)")
        XCTAssertGreaterThan(hpid, 0)
        do {
            let dl = ProcessInfo.processInfo.systemUptime + 2.0
            while ProcessInfo.processInfo.systemUptime < dl && kill(hpid, 0) == 0 {
                Thread.sleep(forTimeInterval: 0.05)
            }
            errno = 0
            XCTAssertNotEqual(kill(hpid, 0), 0, "Pipe-holding descendant pid=\(hpid) must not survive bounded cleanup")
            XCTAssertEqual(errno, ESRCH, "T-F17: Pipe-holding descendant probe must confirm ESRCH")
        }

        // 2. B29-19: Leader exits 0 while a descendant redirects stdout/stderr to /dev/null ->
        // MUST STILL fail non-zero and terminate the surviving child process group!
        let redirectedPidFile = dir.appendingPathComponent("redirected.pid")
        let redirectedLeakScript = dir.appendingPathComponent("redirected-leak.sh")
        try """
        #!/bin/bash
        sleep 30 >/dev/null 2>&1 &
        echo $! > "\(redirectedPidFile.path).tmp"
        mv "\(redirectedPidFile.path).tmp" "\(redirectedPidFile.path)"
        exit 0
        """.write(to: redirectedLeakScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: redirectedLeakScript.path)

        let rRedirect = try runBoundedDiagnosticProcess(
            executablePath: redirectedLeakScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            timeout: 4.0
        )
        XCTAssertTrue(rRedirect.killedSurvivingDescendants, "B29-19: redirected-output descendant surviving leader exit must be detected")
        XCTAssertEqual(rRedirect.terminationStatus, 125, "B29-19: redirected-output surviving descendant must never report status 0")
        XCTAssertFalse(rRedirect.unresolvedOwnership)
        let rpidStr = try String(contentsOf: redirectedPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let rpid = try XCTUnwrap(Int32(rpidStr), "T-F17: redirected.pid must be written and parseable: \(rpidStr)")
        XCTAssertGreaterThan(rpid, 0)
        do {
            let dl = ProcessInfo.processInfo.systemUptime + 2.0
            while ProcessInfo.processInfo.systemUptime < dl && kill(rpid, 0) == 0 {
                Thread.sleep(forTimeInterval: 0.05)
            }
            errno = 0
            XCTAssertNotEqual(kill(rpid, 0), 0, "B29-19: redirected-output descendant pid=\(rpid) must not survive")
            XCTAssertEqual(errno, ESRCH, "T-F17: redirected-output descendant probe must confirm ESRCH")
        }

        // 3. B29-19: Timeout with a SIGTERM-ignoring descendant after leader exits on SIGTERM ->
        // group supervisor must escalate to SIGKILL instead of stopping when leader exits!
        let stubPidFile = dir.appendingPathComponent("stubborn.pid")
        let stubbornScript = dir.appendingPathComponent("stubborn.sh")
        try """
        #!/bin/bash
        /bin/bash -c 'trap "" TERM; sleep 30' >/dev/null 2>&1 &
        echo $! > "\(stubPidFile.path).tmp"
        mv "\(stubPidFile.path).tmp" "\(stubPidFile.path)"
        sleep 30
        """.write(to: stubbornScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubbornScript.path)

        let rStubborn = try runBoundedDiagnosticProcess(
            executablePath: stubbornScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            timeout: 0.8
        )
        XCTAssertTrue(rStubborn.timedOut, "B29-19: stubborn descendant script must time out boundedly")
        XCTAssertEqual(rStubborn.terminationStatus, 124, "T-F17: stubborn descendant timeout must report exact status 124")
        XCTAssertFalse(rStubborn.unresolvedOwnership)
        let spidStr = try String(contentsOf: stubPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let spid = try XCTUnwrap(Int32(spidStr), "T-F17: stubborn.pid must be written and parseable: \(spidStr)")
        XCTAssertGreaterThan(spid, 0)
        do {
            let dl = ProcessInfo.processInfo.systemUptime + 2.0
            while ProcessInfo.processInfo.systemUptime < dl && kill(spid, 0) == 0 {
                Thread.sleep(forTimeInterval: 0.05)
            }
            errno = 0
            XCTAssertNotEqual(kill(spid, 0), 0, "B29-19: SIGTERM-ignoring descendant pid=\(spid) must be SIGKILLed")
            XCTAssertEqual(errno, ESRCH, "T-F17: SIGTERM-ignoring descendant probe must confirm ESRCH")
        }

        // 4. Output larger than the macOS 64 KiB pipe buffer (256 KiB) must drain concurrently without deadlocking!
        let bigScript = dir.appendingPathComponent("big.sh")
        try """
        #!/bin/bash
        /usr/bin/perl -e 'print "X" x (256 * 1024);'
        exit 0
        """.write(to: bigScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bigScript.path)

        let r2 = try runBoundedDiagnosticProcess(
            executablePath: bigScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            timeout: 5.0
        )
        XCTAssertFalse(r2.timedOut, "256 KiB output must drain concurrently without pipe-buffer deadlock")
        XCTAssertEqual(r2.terminationStatus, 0)
        XCTAssertEqual(r2.output.count, 256 * 1024)

        // 5. T-F17 negative control: Early nonzero exit without spawning children must report its
        // exact exit status (7), never timedOut or killedSurvivingDescendants.
        let earlyFailScript = dir.appendingPathComponent("early-fail.sh")
        try "#!/bin/bash\necho 'early-error' >&2\nexit 7\n".write(to: earlyFailScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: earlyFailScript.path)
        let rEarly = try runBoundedDiagnosticProcess(
            executablePath: earlyFailScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            timeout: 4.0
        )
        XCTAssertFalse(rEarly.timedOut)
        XCTAssertFalse(rEarly.killedSurvivingDescendants)
        XCTAssertFalse(rEarly.unresolvedOwnership)
        XCTAssertEqual(rEarly.terminationStatus, 7)
    }
}
