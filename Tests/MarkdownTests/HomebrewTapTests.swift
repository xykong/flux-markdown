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
        var preserveTempRoot = false
        defer {
            if !preserveTempRoot {
                try? FileManager.default.removeItem(at: tempRoot)
            }
        }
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
        let dmgRes = try runBoundedSubprocess(
            executable: "/usr/bin/hdiutil",
            arguments: [
                "create", "-quiet", "-volname", "FluxMarkdown",
                "-srcfolder", dmgStage.path, "-ov", "-format", "UDZO",
                repo.appendingPathComponent("build/artifacts/FluxMarkdown.dmg").path,
            ],
            timeout: 60.0
        )
        if dmgRes.unresolvedOwnership { preserveTempRoot = true }
        guard !dmgRes.unresolvedOwnership, !dmgRes.killedSurvivingDescendants, !dmgRes.timedOut, dmgRes.terminationStatus == 0 else {
            throw NSError(
                domain: "HomebrewTapTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create disposable test DMG (rc=\(dmgRes.terminationStatus), timedOut=\(dmgRes.timedOut), unresolved=\(dmgRes.unresolvedOwnership)): \(dmgRes.stderrString)"]
            )
        }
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

        // B10-02, B19-28 & B31-42: Use ONE sanitized environment for ALL git and bash child processes
        // (stripping GIT_* variables AND operator release/DMG/installer overrides including
        // FLUX_EXPECTED_INSTALLER_SHA256) so neither the live Git index nor inherited operator
        // release inputs can contaminate fixture execution!
        let strippedReleaseOverrides: Set<String> = [
            "GH_REPO",
            "FLUX_DMG_PATH",
            "FLUX_EXPECTED_DMG_SHA256",
            "FLUX_EXPECTED_INSTALLER_SHA256",
            "FLUX_RELEASE_MANIFEST",
            "HOMEBREW_TAP_DIR",
            "HOMEBREW_TAP_REPO",
            "FLUX_ALLOW_LOCAL_TAP_ORIGIN",
            "RELEASE_TARGET_REPO",
            "GITHUB_REPOSITORY",
        ]
        func sanitizedEnvironment(extra: [String: String] = [:]) -> [String: String] {
            // B32-24: Strip inherited FLUX_TEST_* fault-injection switches and FLUX_* operator
            // overrides alongside GIT_* so outer test/operator shells cannot alter fixture execution.
            var env = ProcessInfo.processInfo.environment.filter { key, _ in
                !key.hasPrefix("GIT_")
                    && !key.hasPrefix("FLUX_TEST_")
                    && !key.hasPrefix("FLUX_")
                    && !strippedReleaseOverrides.contains(key)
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

        // B31-15: Throw immediately on unsuccessful, timed-out, or incompletely reaped Git setup
        // commands so XCTest's continue-after-failure behavior can NEVER issue follow-up writes
        // into an enclosing repository!
        @discardableResult
        func runGit(_ args: [String], in dir: URL) throws -> String {
            let res = try runBoundedSubprocess(
                executable: "/usr/bin/git",
                arguments: args,
                currentDirectory: dir,
                environment: sanitizedEnvironment(),
                timeout: 30.0
            )
            if res.unresolvedOwnership { preserveTempRoot = true }
            guard !res.unresolvedOwnership, !res.killedSurvivingDescendants, !res.timedOut, res.terminationStatus == 0 else {
                throw NSError(
                    domain: "HomebrewTapTests",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed (rc=\(res.terminationStatus), timedOut=\(res.timedOut), killedDescendants=\(res.killedSurvivingDescendants), unresolved=\(res.unresolvedOwnership)): \(res.stderrString)",
                    ]
                )
            }
            return res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let originBare = tempRoot.appendingPathComponent("origin.git", isDirectory: true)
        try FileManager.default.createDirectory(at: originBare, withIntermediateDirectories: true)
        try Self.initializeIsolatedTapRepository(tap: tap, originBare: originBare, runGit: runGit)

        // B17-29 & B31-42: Record exact initial local HEAD, bare remote master ref, DMG sha256,
        // and fixture installer sha256 BEFORE running the script.
        let initialHead = try runGit(["rev-parse", "HEAD"], in: tap)
        let initialRemoteRef = try runGit(["rev-parse", "refs/heads/master"], in: originBare)
        func computeFileSHA256(_ filePath: String) throws -> String {
            let res = try runBoundedSubprocess(
                executable: "/usr/bin/shasum",
                arguments: ["-a", "256", filePath],
                timeout: 30.0
            )
            if res.unresolvedOwnership { preserveTempRoot = true }
            guard !res.unresolvedOwnership, !res.killedSurvivingDescendants, !res.timedOut, res.terminationStatus == 0 else {
                throw NSError(
                    domain: "HomebrewTapTests",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "shasum failed for \(filePath) (rc=\(res.terminationStatus)): \(res.stderrString)"]
                )
            }
            let digest = try XCTUnwrap(res.stdoutString.split(separator: " ").first.map(String.init))
            XCTAssertEqual(digest.count, 64)
            return digest
        }
        let fixtureDMGPath = repo.appendingPathComponent("build/artifacts/FluxMarkdown.dmg").path
        let expectedSHA256 = try computeFileSHA256(fixtureDMGPath)
        let expectedInstallerSHA256 = try computeFileSHA256(installerURL.path)

        let procRes = try runBoundedSubprocess(
            executable: "/bin/bash",
            arguments: [repo.appendingPathComponent("scripts/update-homebrew-cask.sh").path, "1.2.3"],
            currentDirectory: repo,
            environment: sanitizedEnvironment(extra: [
                "HOMEBREW_TAP_DIR": tap.path,
                "FLUX_ALLOW_LOCAL_TAP_ORIGIN": "1",
                "FLUX_DMG_PATH": fixtureDMGPath,
                "FLUX_EXPECTED_DMG_SHA256": expectedSHA256,
                "FLUX_EXPECTED_INSTALLER_SHA256": expectedInstallerSHA256,
                "CI": "true",
            ]),
            timeout: 45.0
        )
        let outputText = procRes.stdoutString + procRes.stderrString
        // B17-29: Non-interactive update MUST return exact exit code 2 (pending manual commit),
        // print pending-commit guidance, leave local HEAD and bare remote ref untouched, and write exact sha256!
        if procRes.unresolvedOwnership { preserveTempRoot = true }
        XCTAssertFalse(procRes.unresolvedOwnership, "Non-interactive CI update left unresolved process group:\n\(outputText)")
        XCTAssertFalse(procRes.killedSurvivingDescendants, "Non-interactive CI update left surviving descendants:\n\(outputText)")
        XCTAssertFalse(procRes.timedOut, "Non-interactive CI update timed out:\n\(outputText)")
        XCTAssertEqual(procRes.terminationStatus, 2, "Non-interactive CI update must return exit 2 (pending commit); output:\n\(outputText)")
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

    /// B31-15: Initialize isolated bare origin + tap repository and strictly guard BOTH canonical
    /// top-level AND exact `.git` directory before issuing ANY Git write (`config`/`remote`/`add`/`commit`/`push`).
    private static func initializeIsolatedTapRepository(
        tap: URL,
        originBare: URL,
        runGit: ([String], URL) throws -> String
    ) throws {
        _ = try runGit(["init", "--bare", "-b", "master"], originBare)
        _ = try runGit(["init", "-b", "master"], tap)
        let canonicalTap = tap.resolvingSymlinksInPath().path
        let resolvedTopLevel = URL(fileURLWithPath: try runGit(["rev-parse", "--show-toplevel"], tap))
            .resolvingSymlinksInPath().path
        let resolvedGitDir = URL(fileURLWithPath: try runGit(["rev-parse", "--absolute-git-dir"], tap))
            .resolvingSymlinksInPath().path
        guard resolvedTopLevel == canonicalTap, resolvedGitDir == canonicalTap + "/.git" else {
            throw NSError(
                domain: "HomebrewTapTests",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: "Refusing Git writes outside isolated tap \(canonicalTap): topLevel=\(resolvedTopLevel), gitDir=\(resolvedGitDir)",
                ]
            )
        }
        _ = try runGit(["config", "user.email", "test@example.com"], tap)
        _ = try runGit(["config", "user.name", "Test"], tap)
        _ = try runGit(["remote", "add", "origin", originBare.path], tap)
        _ = try runGit(["add", "."], tap)
        _ = try runGit(["commit", "-m", "init"], tap)
        _ = try runGit(["push", "-u", "origin", "master"], tap)
    }

    func testFailedTapGitInitOrContainmentGuardIssuesZeroFollowUpWrites() throws {
        // B31-15: Verify both a failed `git init` AND a containment mismatch throw immediately
        // before ANY Git write (`config`, `remote`, `add`, `commit`, `push`) can ever be invoked!
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b31-15-\(UUID().uuidString)", isDirectory: true)
        let tap = tempRoot.appendingPathComponent("tap", isDirectory: true)
        let origin = tempRoot.appendingPathComponent("origin.git", isDirectory: true)
        try FileManager.default.createDirectory(at: tap, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let mutatingSubcommands: Set<String> = ["config", "remote", "add", "commit", "push"]

        // Case 1: `git init` for tap fails -> must throw with zero follow-up writes.
        var initFailCalls: [[String]] = []
        XCTAssertThrowsError(
            try Self.initializeIsolatedTapRepository(tap: tap, originBare: origin) { args, dir in
                initFailCalls.append(args)
                if args.first == "init" && dir == tap {
                    throw NSError(domain: "TestStub", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated git init failure"])
                }
                return ""
            }
        )
        XCTAssertTrue(
            initFailCalls.allSatisfy { !mutatingSubcommands.contains($0.first ?? "") },
            "No Git mutations may run after failed git init: \(initFailCalls)"
        )

        // Case 2: `rev-parse` resolves to an enclosing repository outside `tap` -> must throw with zero writes.
        var containmentFailCalls: [[String]] = []
        XCTAssertThrowsError(
            try Self.initializeIsolatedTapRepository(tap: tap, originBare: origin) { args, _ in
                containmentFailCalls.append(args)
                if args == ["rev-parse", "--show-toplevel"] { return "/tmp/enclosing-repo" }
                if args == ["rev-parse", "--absolute-git-dir"] { return "/tmp/enclosing-repo/.git" }
                return ""
            }
        )
        XCTAssertTrue(
            containmentFailCalls.allSatisfy { !mutatingSubcommands.contains($0.first ?? "") },
            "No Git mutations may run after containment guard failure: \(containmentFailCalls)"
        )
    }

    func testOfficialCaskDraftIgnoresConflictingInheritedReleaseOverrides() throws {
        // B19-28 & B31-42: Even if the parent process environment carries conflicting FLUX_DMG_PATH,
        // FLUX_EXPECTED_DMG_SHA256, and FLUX_EXPECTED_INSTALLER_SHA256 values, the Homebrew tap test
        // harness must isolate and bind strictly to the fixture DMG & installer bytes!
        let priorPath = ProcessInfo.processInfo.environment["FLUX_DMG_PATH"]
        let priorSha = ProcessInfo.processInfo.environment["FLUX_EXPECTED_DMG_SHA256"]
        let priorInstallerSha = ProcessInfo.processInfo.environment["FLUX_EXPECTED_INSTALLER_SHA256"]
        setenv("FLUX_DMG_PATH", "/nonexistent/operator/FluxMarkdown.dmg", 1)
        setenv("FLUX_EXPECTED_DMG_SHA256", String(repeating: "0", count: 64), 1)
        setenv("FLUX_EXPECTED_INSTALLER_SHA256", String(repeating: "0", count: 64), 1)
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
            if let priorInstallerSha {
                setenv("FLUX_EXPECTED_INSTALLER_SHA256", priorInstallerSha, 1)
            } else {
                unsetenv("FLUX_EXPECTED_INSTALLER_SHA256")
            }
        }
        try testOfficialCaskDraftIsGeneratedOutsideTapCasksDirectoryInIsolatedTempTap()
    }

    func testRunBoundedSubprocessTerminatesDelayedDescendantsOnZeroExitAndTimeout() throws {
        // B23-37: Verify both a zero-exit leader AND a timed-out leader that spawn a delayed
        // TERM-ignoring child have their entire process group terminated and reaped before
        // runBoundedSubprocess returns, so the delayed child never writes a sentinel file!
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b23-37-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let zeroSentinel = tempRoot.appendingPathComponent("zero-exit-sentinel")
        let zeroRes = try runBoundedSubprocess(
            executable: "/bin/bash",
            arguments: [
                "-c",
                "(trap '' TERM; sleep 0.6; printf leaked > \"$1\") >/dev/null 2>&1 & exit 0",
                "_",
                zeroSentinel.path,
            ],
            timeout: 5.0,
            termGrace: 0.2,
            killGrace: 1.0
        )
        XCTAssertFalse(zeroRes.timedOut)
        XCTAssertFalse(zeroRes.unresolvedOwnership)
        XCTAssertTrue(zeroRes.killedSurvivingDescendants, "Zero-exit leader's surviving child group must be detected and terminated")
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: zeroSentinel.path),
            "Delayed child from zero-exit leader must never write sentinel after runBoundedSubprocess returns"
        )

        let timeoutSentinel = tempRoot.appendingPathComponent("timeout-sentinel")
        let timeoutRes = try runBoundedSubprocess(
            executable: "/bin/bash",
            arguments: [
                "-c",
                "trap '' TERM; (trap '' TERM; sleep 0.7; printf leaked > \"$1\") >/dev/null 2>&1 & sleep 10",
                "_",
                timeoutSentinel.path,
            ],
            timeout: 0.25,
            termGrace: 0.2,
            killGrace: 1.0
        )
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertEqual(timeoutRes.terminationStatus, 124)
        XCTAssertFalse(timeoutRes.unresolvedOwnership)
        Thread.sleep(forTimeInterval: 0.9)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: timeoutSentinel.path),
            "Delayed child from timed-out leader must never write sentinel after runBoundedSubprocess returns"
        )
    }

    func testB24_43_SubprocessCompletionObservedAfterDeadlineReturns124() {
        // B24-43: Inject a monotonic clock that observes child completion just BEFORE (48ms)
        // vs just AFTER (60ms) a 50ms deadline; post-expiry completion MUST return timedOut=true & 124!
        let deadline: UInt64 = 50_000_000

        var clockBefore: UInt64 = 45_000_000
        var pollsBefore = 0
        let beforeOutcome = evaluateBoundedSubprocessWait(
            mainDeadline: deadline,
            termGrace: 0.05,
            killGrace: 0.05,
            nowNanos: { clockBefore },
            sleepSeconds: { _ in clockBefore = 48_000_000 },
            pollLeader: {
                pollsBefore += 1
                return pollsBefore >= 2 ? 0 : nil
            },
            isGroupAlive: { false },
            sendTerm: {},
            sendKill: {}
        )
        XCTAssertFalse(beforeOutcome.timedOut)
        XCTAssertEqual(beforeOutcome.terminationStatus, 0)

        var clockAfter: UInt64 = 45_000_000
        var pollsAfter = 0
        var groupAliveAfter = true
        var termSent = false
        let afterOutcome = evaluateBoundedSubprocessWait(
            mainDeadline: deadline,
            termGrace: 0.05,
            killGrace: 0.05,
            nowNanos: { clockAfter },
            sleepSeconds: { _ in clockAfter = 60_000_000 },
            pollLeader: {
                pollsAfter += 1
                // Child completed between 45ms and 60ms, observed first at 60ms (> 50ms deadline)!
                return pollsAfter >= 2 ? 0 : nil
            },
            isGroupAlive: { groupAliveAfter },
            sendTerm: {
                termSent = true
                groupAliveAfter = false
            },
            sendKill: {}
        )
        XCTAssertTrue(afterOutcome.timedOut, "Completion first observed past deadline must be marked timedOut")
        XCTAssertEqual(afterOutcome.terminationStatus, 124, "Post-expiry completion must return 124")
        XCTAssertTrue(termSent, "Surviving group must still be cleaned up after post-expiry completion")
    }

    func testB24_44_StalledArchiveExtractorStubTimesOutBoundedlyAndCleansUp() throws {
        // B24-44: Verify a stalled archive extraction stub under runBoundedSubprocess terminates
        // boundedly with status 124 and leaves zero surviving children.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b24-44-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stub = tempRoot.appendingPathComponent("stalled-unzip.sh")
        try "#!/bin/sh\nsleep 30\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let started = Date()
        let res = try runBoundedSubprocess(
            executable: stub.path,
            arguments: ["-Z1", "dummy.zip"],
            timeout: 0.15,
            termGrace: 0.15,
            killGrace: 0.5
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(res.timedOut)
        XCTAssertEqual(res.terminationStatus, 124)
        XCTAssertFalse(res.unresolvedOwnership)
        XCTAssertLessThan(elapsed, 3.0, "Stalled archive extractor must fail boundedly without hanging XCTest")
    }

    func testB25_45_MissingWaitStatusNeverDecodesAsExitZeroAndRetriesEINTR() {
        // 1. ECHILD with empty group MUST return nonzero supervision failure (125), NEVER exit 0!
        var clock: UInt64 = 1_000_000_000
        let dl = clock + 500_000_000
        var calls = 0
        let echildOutcome = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.1,
            killGrace: 0.1,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: {
                pollLeaderWithWaitCall(expectedPid: 4242) {
                    calls += 1
                    if calls == 1 { return (-1, 0, EINTR) }
                    return (-1, 0, ECHILD)
                }
            },
            isGroupAlive: { false },
            sendTerm: {},
            sendKill: {}
        )
        XCTAssertEqual(calls, 2, "pollLeaderWithWaitCall must retry EINTR before returning ECHILD")
        XCTAssertTrue(echildOutcome.statusUnavailable)
        XCTAssertEqual(echildOutcome.terminationStatus, 125, "ECHILD with empty group must never decode as exit 0")

        // 2. EINTR followed by real nonzero exit (status 7 -> rawStatus = 7 << 8) decodes as 7!
        var nzCalls = 0
        let nzOutcome = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.1,
            killGrace: 0.1,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: {
                pollLeaderWithWaitCall(expectedPid: 4242) {
                    nzCalls += 1
                    if nzCalls == 1 { return (-1, 0, EINTR) }
                    return (4242, 7 << 8, 0)
                }
            },
            isGroupAlive: { false },
            sendTerm: {},
            sendKill: {}
        )
        XCTAssertFalse(nzOutcome.statusUnavailable)
        XCTAssertEqual(nzOutcome.terminationStatus, 7)

        // 3. Real zero exit still decodes as 0!
        let zeroOutcome = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.1,
            killGrace: 0.1,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: {
                pollLeaderWithWaitCall(expectedPid: 4242) { (4242, 0, 0) }
            },
            isGroupAlive: { false },
            sendTerm: {},
            sendKill: {}
        )
        XCTAssertFalse(zeroOutcome.statusUnavailable)
        XCTAssertEqual(zeroOutcome.terminationStatus, 0)
    }

    func testB25_51_UnzipExtractorFailureAndOpenPipeDescendantDetectedPromptly() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b25-51-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 1. Extractor writes expected bytes then exits nonzero (e.g. CRC error): MUST NOT pass!
        let crcStub = tempRoot.appendingPathComponent("crc-fail-unzip.sh")
        try "#!/bin/sh\nprintf 'public image fixture'\nexit 2\n".write(to: crcStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: crcStub.path)
        let crcRes = try runBoundedSubprocess(executable: crcStub.path, arguments: ["-p", "x.zip", "image.png"], timeout: 5.0)
        XCTAssertEqual(crcRes.stdoutString, "public image fixture")
        XCTAssertEqual(crcRes.terminationStatus, 2, "Nonzero extractor exit must be surfaced even when expected stdout bytes appeared")

        // 2. Extractor spawns a child keeping stdout open and exits: MUST fail promptly and kill descendant!
        let leakStub = tempRoot.appendingPathComponent("pipe-leak-unzip.sh")
        try "#!/bin/sh\nprintf 'sample.md\\n'\nsleep 30 &\nexit 0\n".write(to: leakStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leakStub.path)
        let started = Date()
        let leakRes = try runBoundedSubprocess(
            executable: leakStub.path,
            arguments: ["-Z1", "x.zip"],
            timeout: 2.0,
            termGrace: 0.2,
            killGrace: 0.5
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
        XCTAssertTrue(leakRes.killedSurvivingDescendants, "Surviving descendant keeping pipe open must be detected and cleaned up")
        XCTAssertFalse(leakRes.unresolvedOwnership)
    }

    func testB31_21_NaturalDescendantDrainRespectsMainDeadline() throws {
        // B31-21: When a zero-exit leader exits just before mainDeadline and a same-group
        // descendant finishes naturally AFTER mainDeadline (inside the old 20ms grace window),
        // evaluateBoundedSubprocessWaitDetailed MUST return timedOut=true (exit 124), NOT 0!
        // Case A: Natural late descendant exit at t=+13ms (past 10ms deadline, inside old +20ms grace)
        // MUST still return timedOut=true (exit 124), NOT 0!
        var clock: UInt64 = 1_000_000_000
        let dl: UInt64 = clock + 10_000_000 // +10ms budget
        var polls = 0
        var termSent = false
        let outcomeNatural = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.05,
            killGrace: 0.05,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: {
                polls += 1
                if polls == 1 {
                    clock += 8_000_000
                    return .exited(0)
                }
                return .exited(0)
            },
            isGroupAlive: { clock < 1_013_000_000 },
            sendTerm: { termSent = true },
            sendKill: {}
        )
        XCTAssertTrue(outcomeNatural.timedOut, "Late natural descendant drain past mainDeadline must time out")
        XCTAssertEqual(outcomeNatural.terminationStatus, 124)
        XCTAssertFalse(termSent)
        XCTAssertFalse(outcomeNatural.unresolvedOwnership)

        // Case B: Descendant still alive past mainDeadline MUST trigger immediate SIGTERM teardown and exit 124!
        clock = 1_000_000_000
        polls = 0
        termSent = false
        let outcomeAlive = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.05,
            killGrace: 0.05,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: {
                polls += 1
                if polls == 1 {
                    clock += 8_000_000
                    return .exited(0)
                }
                return .exited(0)
            },
            isGroupAlive: { !termSent && clock < 1_050_000_000 },
            sendTerm: { termSent = true },
            sendKill: {}
        )
        XCTAssertTrue(outcomeAlive.timedOut)
        XCTAssertEqual(outcomeAlive.terminationStatus, 124)
        XCTAssertTrue(termSent, "Descendant still alive at mainDeadline must be terminated immediately")
        XCTAssertFalse(outcomeAlive.unresolvedOwnership)

        // T-F16: Shared coordinator also handles live runner's `beforePoll` overflow abort path!
        clock = 1_000_000_000
        termSent = false
        let outcomeOverflow = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: dl,
            termGrace: 0.05,
            killGrace: 0.05,
            nowNanos: { clock },
            sleepSeconds: { clock += UInt64($0 * 1_000_000_000) },
            pollLeader: { termSent ? .exited(15) : .running },
            isGroupAlive: { !termSent },
            sendTerm: { termSent = true },
            sendKill: {},
            beforePoll: { _ in true }
        )
        XCTAssertTrue(outcomeOverflow.abortedByCaller)
        XCTAssertTrue(termSent, "T-F16: Caller overflow abort must send SIGTERM through shared coordinator")
        XCTAssertEqual(outcomeOverflow.terminationStatus, 2)
        XCTAssertFalse(outcomeOverflow.timedOut)
        XCTAssertFalse(outcomeOverflow.unresolvedOwnership)
    }

    func testHomebrewTapFixtureStripsInheritedFaultInjectionSwitches() throws {
        // B32-24: Ensure inherited FLUX_TEST_* fault switches (such as
        // FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP=1) cannot disrupt the disposable tap fixture!
        let prior = getenv("FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP").map { String(cString: $0) }
        setenv("FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP", "1", 1)
        defer {
            if let prior {
                setenv("FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP", prior, 1)
            } else {
                unsetenv("FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP")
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
