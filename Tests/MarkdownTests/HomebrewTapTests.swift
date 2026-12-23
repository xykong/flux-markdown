import XCTest

final class HomebrewTapTests: XCTestCase {
    func testHomebrewUpdateScriptKeepsOfficialDraftOutOfTapCasksDirectory() throws {
        let root = projectRoot()
        let updateScript = try String(
            contentsOf: root.appendingPathComponent("scripts/update-homebrew-cask.sh"),
            encoding: .utf8
        )
        let submitScript = try String(
            contentsOf: root.appendingPathComponent("scripts/submit-to-homebrew.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(updateScript.contains("Drafts/flux-markdown-official.rb"))
        XCTAssertTrue(updateScript.contains("../homebrew-tap"))
        XCTAssertTrue(submitScript.contains("../homebrew-tap/Drafts/flux-markdown-official.rb"))
        XCTAssertFalse(updateScript.contains("Casks/flux-markdown-official.rb"))
        XCTAssertFalse(submitScript.contains("Casks/flux-markdown-official.rb"))
    }

    func testOfficialCaskDraftIsGeneratedOutsideTapCasksDirectoryInIsolatedTempTap() throws {
        // Default XCTest runs deterministically against a disposable temp repo + tap instead of
        // depending on an unpinned sibling checkout (B9-62).
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-hb-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let repo = tempRoot.appendingPathComponent("repo", isDirectory: true)
        let tap = tempRoot.appendingPathComponent("homebrew-tap", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("scripts/homebrew"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("build/artifacts"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tap.appendingPathComponent("Casks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tap.appendingPathComponent("Drafts"), withIntermediateDirectories: true)

        let srcRoot = projectRoot()
        for rel in [
            "scripts/update-homebrew-cask.sh",
            "scripts/release-repo-guard.sh",
            "scripts/homebrew/flux-markdown-installer.rb.in",
        ] {
            try FileManager.default.copyItem(
                at: srcRoot.appendingPathComponent(rel),
                to: repo.appendingPathComponent(rel)
            )
        }
        try "1.2.3\n".write(to: repo.appendingPathComponent(".version"), atomically: true, encoding: .utf8)
        // Build a minimal real DMG containing the executable vendor installer so update-homebrew-cask.sh
        // exercises its genuine hdiutil mount & installer verification path (B9-62).
        let dmgStage = tempRoot.appendingPathComponent("dmg-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: dmgStage, withIntermediateDirectories: true)
        let installerURL = dmgStage.appendingPathComponent("install-flux-markdown.sh")
        try "#!/bin/bash\nexit 0\n".write(to: installerURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installerURL.path)
        let appContents = dmgStage.appendingPathComponent("FluxMarkdown.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: appContents, withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.xykong.Markdown",
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "3",
            ],
            format: .xml,
            options: 0
        )
        try plistData.write(to: appContents.appendingPathComponent("Info.plist"))
        let dmgProc = Process()
        dmgProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        dmgProc.arguments = [
            "create", "-quiet", "-volname", "FluxMarkdown",
            "-srcfolder", dmgStage.path, "-ov", "-format", "UDZO",
            repo.appendingPathComponent("build/artifacts/FluxMarkdown.dmg").path,
        ]
        dmgProc.standardOutput = Pipe()
        dmgProc.standardError = Pipe()
        try dmgProc.run()
        dmgProc.waitUntilExit()
        XCTAssertEqual(dmgProc.terminationStatus, 0, "Failed to create disposable test DMG")
        let officialSeed = """
        cask "flux-markdown" do
          version "1.0.0"
          sha256 "0000000000000000000000000000000000000000000000000000000000000000"

          url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"
          name "FluxMarkdown"

          livecheck do
            url :stable
            strategy :github_latest
          end
        end
        """
        try officialSeed.write(
            to: tap.appendingPathComponent("Casks/flux-markdown.rb"),
            atomically: true,
            encoding: .utf8
        )
        try officialSeed.write(
            to: tap.appendingPathComponent("Drafts/flux-markdown-official.rb"),
            atomically: true,
            encoding: .utf8
        )

        // B10-02 & B19-28: Use ONE sanitized environment for ALL git and bash child processes
        // (stripping GIT_* variables AND operator release/DMG overrides like FLUX_DMG_PATH /
        // FLUX_EXPECTED_DMG_SHA256 / HOMEBREW_TAP_* / RELEASE_TARGET_REPO) so neither the live
        // Git index nor inherited operator release inputs can contaminate fixture execution!
        let strippedReleaseOverrides: Set<String> = [
            "GH_REPO",
            "FLUX_DMG_PATH",
            "FLUX_EXPECTED_DMG_SHA256",
            "HOMEBREW_TAP_DIR",
            "HOMEBREW_TAP_REPO",
            "FLUX_ALLOW_LOCAL_TAP_ORIGIN",
            "RELEASE_TARGET_REPO",
            "GITHUB_REPOSITORY",
        ]
        func sanitizedEnvironment(extra: [String: String] = [:]) -> [String: String] {
            var env = ProcessInfo.processInfo.environment.filter { key, _ in
                !key.hasPrefix("GIT_") && !strippedReleaseOverrides.contains(key)
            }
            env["GIT_CONFIG_GLOBAL"] = "/dev/null"
            env["GIT_CONFIG_NOSYSTEM"] = "1"
            env["GIT_TERMINAL_PROMPT"] = "0"
            env["LC_ALL"] = "C"
            for (k, v) in extra {
                env[k] = v
            }
            return env
        }

        @discardableResult
        func runGit(_ args: [String], in dir: URL) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.environment = sanitizedEnvironment()
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            try p.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(
                p.terminationStatus,
                0,
                "git \(args.joined(separator: " ")) failed: \(String(decoding: errData, as: UTF8.self))"
            )
            return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let originBare = tempRoot.appendingPathComponent("origin.git", isDirectory: true)
        try FileManager.default.createDirectory(at: originBare, withIntermediateDirectories: true)
        try runGit(["init", "--bare", "-b", "master"], in: originBare)
        try runGit(["init", "-b", "master"], in: tap)
        // Verify resolved git directory belongs strictly inside the temporary tap before any write (B10-02).
        let resolvedGitDir = URL(fileURLWithPath: try runGit(["rev-parse", "--absolute-git-dir"], in: tap))
            .resolvingSymlinksInPath().path
        let canonicalTap = tap.resolvingSymlinksInPath().path
        XCTAssertTrue(
            resolvedGitDir == canonicalTap + "/.git" || resolvedGitDir.hasPrefix(canonicalTap + "/"),
            "Resolved git dir \(resolvedGitDir) must stay inside temporary tap \(canonicalTap)"
        )
        try runGit(["config", "user.email", "test@example.com"], in: tap)
        try runGit(["config", "user.name", "Test"], in: tap)
        try runGit(["remote", "add", "origin", originBare.path], in: tap)
        try runGit(["add", "."], in: tap)
        try runGit(["commit", "-m", "init"], in: tap)
        try runGit(["push", "-u", "origin", "master"], in: tap)

        // B17-29: Record exact initial local HEAD, bare remote master ref, and DMG sha256 BEFORE running the script.
        let initialHead = try runGit(["rev-parse", "HEAD"], in: tap)
        let initialRemoteRef = try runGit(["rev-parse", "refs/heads/master"], in: originBare)
        let shaProc = Process()
        shaProc.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        shaProc.arguments = ["-a", "256", repo.appendingPathComponent("build/artifacts/FluxMarkdown.dmg").path]
        let shaPipe = Pipe()
        shaProc.standardOutput = shaPipe
        try shaProc.run()
        let shaOut = String(decoding: shaPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shaProc.waitUntilExit()
        XCTAssertEqual(shaProc.terminationStatus, 0)
        let expectedSHA256 = try XCTUnwrap(shaOut.split(separator: " ").first.map(String.init))
        XCTAssertEqual(expectedSHA256.count, 64)

        let fixtureDMGPath = repo.appendingPathComponent("build/artifacts/FluxMarkdown.dmg").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [repo.appendingPathComponent("scripts/update-homebrew-cask.sh").path, "1.2.3"]
        proc.currentDirectoryURL = repo
        proc.environment = sanitizedEnvironment(extra: [
            "HOMEBREW_TAP_DIR": tap.path,
            "FLUX_ALLOW_LOCAL_TAP_ORIGIN": "1",
            "FLUX_DMG_PATH": fixtureDMGPath,
            "FLUX_EXPECTED_DMG_SHA256": expectedSHA256,
            "CI": "true",
        ])
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let outputText = String(decoding: outData, as: UTF8.self)
        proc.waitUntilExit()
        // B17-29: Non-interactive update MUST return exact exit code 2 (pending manual commit),
        // print pending-commit guidance, leave local HEAD and bare remote ref untouched, and write exact sha256!
        XCTAssertEqual(proc.terminationStatus, 2, "Non-interactive CI update must return exit 2 (pending commit); output:\n\(outputText)")
        XCTAssertTrue(
            outputText.lowercased().contains("commit") || outputText.lowercased().contains("push") || outputText.lowercased().contains("pending"),
            "Exit-2 output must include explicit pending-commit guidance; got:\n\(outputText)"
        )
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: tap), initialHead, "Non-interactive mode must NOT auto-commit local tap")
        XCTAssertEqual(try runGit(["rev-parse", "refs/heads/master"], in: originBare), initialRemoteRef, "Non-interactive mode must NOT push to bare remote")

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tap.appendingPathComponent("Casks/flux-markdown-official.rb").path),
            "The official cask draft must never be written under Casks/flux-markdown-official.rb"
        )
        let draftContent = try String(contentsOf: tap.appendingPathComponent("Drafts/flux-markdown-official.rb"), encoding: .utf8)
        XCTAssertTrue(draftContent.contains("version \"1.2.3\""))
        XCTAssertTrue(draftContent.contains("sha256 \"\(expectedSHA256)\""), "Official cask draft must contain exact DMG sha256")
        let tapContent = try String(contentsOf: tap.appendingPathComponent("Casks/flux-markdown.rb"), encoding: .utf8)
        XCTAssertTrue(tapContent.contains("version \"1.2.3\""))
        XCTAssertTrue(tapContent.contains("sha256 \"\(expectedSHA256)\""), "Tap cask must contain exact DMG sha256")
    }

    func testOfficialCaskDraftIgnoresConflictingInheritedReleaseOverrides() throws {
        // B19-28: Even if the parent process environment carries conflicting FLUX_DMG_PATH and
        // FLUX_EXPECTED_DMG_SHA256 values, the Homebrew tap test harness must isolate and bind
        // strictly to the fixture DMG and produce identical cask output!
        let priorPath = ProcessInfo.processInfo.environment["FLUX_DMG_PATH"]
        let priorSha = ProcessInfo.processInfo.environment["FLUX_EXPECTED_DMG_SHA256"]
        setenv("FLUX_DMG_PATH", "/nonexistent/operator/FluxMarkdown.dmg", 1)
        setenv("FLUX_EXPECTED_DMG_SHA256", String(repeating: "0", count: 64), 1)
        defer {
            if let priorPath {
                setenv("FLUX_DMG_PATH", priorPath, 1)
            } else {
                unsetenv("FLUX_DMG_PATH")
            }
            if let priorSha {
                setenv("FLUX_EXPECTED_DMG_SHA256", priorSha, 1)
            } else {
                unsetenv("FLUX_EXPECTED_DMG_SHA256")
            }
        }
        try testOfficialCaskDraftIsGeneratedOutsideTapCasksDirectoryInIsolatedTempTap()
    }

    func testLiveAdjacentHomebrewTapLayoutWhenExplicitlyEnabled() throws {
        guard ProcessInfo.processInfo.environment["FLUX_VERIFY_LIVE_HOMEBREW_TAP"] == "1" else {
            throw XCTSkip("Set FLUX_VERIFY_LIVE_HOMEBREW_TAP=1 to verify the adjacent live homebrew-tap checkout.")
        }
        let tapRoot = projectRoot()
            .deletingLastPathComponent()
            .appendingPathComponent("homebrew-tap")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tapRoot.path), "Adjacent homebrew-tap checkout missing")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tapRoot.appendingPathComponent("Casks/flux-markdown-official.rb").path),
            "The official cask draft uses cask \"flux-markdown\", so storing it under Casks/flux-markdown-official.rb breaks tap validation."
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: tapRoot.appendingPathComponent("Drafts/flux-markdown-official.rb").path)
        )
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
