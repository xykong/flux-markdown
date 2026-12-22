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

        func runGit(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }
        try runGit(["init", "-b", "master"], in: tap)
        try runGit(["config", "user.email", "test@example.com"], in: tap)
        try runGit(["config", "user.name", "Test"], in: tap)
        try runGit(["add", "."], in: tap)
        try runGit(["commit", "-m", "init"], in: tap)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [repo.appendingPathComponent("scripts/update-homebrew-cask.sh").path, "1.2.3"]
        proc.currentDirectoryURL = repo
        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_TAP_DIR"] = tap.path
        env["FLUX_ALLOW_LOCAL_TAP_ORIGIN"] = "1"
        env["CI"] = "true"
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        // Non-interactive update without remote returns 2 (pending-manual-commit).
        XCTAssertTrue([0, 2].contains(proc.terminationStatus), String(decoding: outData, as: UTF8.self))

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tap.appendingPathComponent("Casks/flux-markdown-official.rb").path),
            "The official cask draft must never be written under Casks/flux-markdown-official.rb"
        )
        let draftContent = try String(contentsOf: tap.appendingPathComponent("Drafts/flux-markdown-official.rb"), encoding: .utf8)
        XCTAssertTrue(draftContent.contains("version \"1.2.3\""))
        let tapContent = try String(contentsOf: tap.appendingPathComponent("Casks/flux-markdown.rb"), encoding: .utf8)
        XCTAssertTrue(tapContent.contains("version \"1.2.3\""))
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
