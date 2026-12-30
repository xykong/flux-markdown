import XCTest
import WebKit

/// Deterministic correctness tests for BenchmarkWebViewHarness, RenderBenchmarkTests configuration,
/// and bounded subprocess test-isolation helpers.
///
/// Kept separate from `RenderBenchmarkTests` so routine `make test`, CI, and release-build jobs
/// (which skip the slow timing workload via `-skip-testing:MarkdownTests/RenderBenchmarkTests`)
/// always exercise these contracts (B33-41).
@MainActor
final class RenderBenchmarkHarnessTests: XCTestCase {

    // MARK: - B20 & B22: Deterministic benchmark error-render rejection, atomic publish & single-close guard

    func testB15_FulfilledErrorRenderIsRejectedByBenchmarkHarness() async throws {
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        try await harness.loadAndWaitForReady()
        // Override window.renderMarkdown to simulate the exact fulfilled-error sequence
        // (`ERROR` log + `renderStatus = 'failed'` + `.render-error` DOM + resolved promise).
        _ = try await harness.webView.evaluateJavaScript("""
            window.renderMarkdown = async function() {
                window.webkit.messageHandlers.logger.postMessage('[renderMarkdown:99] START');
                window.webkit.messageHandlers.logger.postMessage('[renderMarkdown:99] ERROR');
                window.lastRenderStatus = () => ({ status: 'failed', generation: 99, mode: 'preview', tsvLimited: false, tsvTruncated: false, frontMatterTruncated: false });
                const root = document.getElementById('markdown-preview');
                if (root) root.innerHTML = '<div class="render-error"><h3>Rendering Error</h3></div>';
            };
            true;
        """)
        do {
            _ = try await harness.renderMarkdown("# Should fail")
            XCTFail("B15: Fulfilled error-page render must be rejected by BenchmarkWebViewHarness")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "Benchmark")
            XCTAssertEqual(error.code, 10)
        }
    }

    func testB20_AtomicBenchmarkWritePreservesPriorLatestAndCreatesUniqueArchives() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b20-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let originalLatest = Data("{\"meta\":{\"layer\":\"swift\"},\"results\":[{\"fixture\":\"01.md\"}]}\n".utf8)
        let latestURL = tmpDir.appendingPathComponent("swift-bench-latest.json")
        try originalLatest.write(to: latestURL)

        // 1. Injected write failure while replacing latest must preserve prior latest file byte-for-byte!
        var writeCalls = 0
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"new\":true}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-27_12-00-00",
            writeToFD: { fd, bytes in
                writeCalls += 1
                if writeCalls == 2 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
                }
                try bytes.withUnsafeBytes { buf in
                    if let base = buf.baseAddress {
                        _ = Darwin.write(fd, base, bytes.count)
                    }
                }
            }
        ))
        XCTAssertEqual(try Data(contentsOf: latestURL), originalLatest,
                       "B20: Failed latest replacement must leave previous swift-bench-latest.json intact")

        // 2. Two writes within the exact same timestamp second must produce distinct archive files!
        let payloadA = Data("{\"run\":\"A\"}\n".utf8)
        let payloadB = Data("{\"run\":\"B\"}\n".utf8)
        let resA = try RenderBenchmarkTests.writeBenchmarkReportAtomically(data: payloadA, resultsDir: tmpDir, prefix: "swift-bench", timestamp: "2026-12-27_12-00-00")
        let resB = try RenderBenchmarkTests.writeBenchmarkReportAtomically(data: payloadB, resultsDir: tmpDir, prefix: "swift-bench", timestamp: "2026-12-27_12-00-00")
        XCTAssertNotEqual(resA.archiveURL.lastPathComponent, resB.archiveURL.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: resA.archiveURL), payloadA)
        XCTAssertEqual(try Data(contentsOf: resB.archiveURL), payloadB)
        XCTAssertEqual(try Data(contentsOf: resB.latestURL), payloadB)
    }

    func testB22_RenameFailureClosesTempDescriptorExactlyOnce() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b22-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // Inject a failing rename after close (EISDIR/EIO) without tripping B-F20 pre-rename directory refusal.
        var totalCloseCalls = 0
        var closeCallsDuringOrAfterRename = 0
        var renameAttempted = false
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"b22\":true}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-27_12-00-00",
            closeFD: { fd in
                totalCloseCalls += 1
                if renameAttempted {
                    closeCallsDuringOrAfterRename += 1
                }
                return Darwin.close(fd)
            },
            renamePath: { _, _ in
                renameAttempted = true
                errno = EISDIR
                return -1
            }
        ))
        XCTAssertTrue(renameAttempted, "B22: Rename must have been attempted")
        XCTAssertEqual(totalCloseCalls, 2, "B22: Exactly 2 descriptors (archive + temp latest) must be closed once each")
        XCTAssertEqual(closeCallsDuringOrAfterRename, 0, "B22: Rename failure must NEVER close an already-closed descriptor a second time")
        // Verify no leftover temp files remain after failed rename!
        let leftoverTemps = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
            .filter { $0.hasPrefix(".swift-bench-latest.") }
        XCTAssertTrue(leftoverTemps.isEmpty, "B22: Failed rename must clean up owned temp file")
    }

    // MARK: - B31-31, B31-32 & B33-41: Swift roundtrip, async rejection, malformed payloads

    func testBenchmarkHarnessMeasuresSwiftRoundtripAndRejectsAsyncErrorsWithoutHanging() async throws {
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        try await harness.loadAndWaitForReady()

        // 1. Normal render measures Swift roundtrip >= JS duration (positive finite values).
        let ok = try await harness.renderMarkdown("# Hello\n\nWorld", timeoutSeconds: 10.0)
        XCTAssertGreaterThan(ok.roundtripMs, 0)
        XCTAssertGreaterThanOrEqual(ok.jsDurationMs, 0)
        XCTAssertGreaterThan(ok.htmlLength, 0)

        // 2. Async rejection settles promptly with structured error (does NOT hang).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            harness.webView.evaluateJavaScript("window.renderMarkdown = () => Promise.reject(new Error('synthetic-bench-reject')); undefined;") { _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        let rejectStart = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Reject", timeoutSeconds: 5.0)
            XCTFail("Expected async renderMarkdown rejection to throw")
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - rejectStart) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 3000.0, "Async rejection must settle promptly without waiting for timeout")
            XCTAssertTrue(error.localizedDescription.contains("synthetic-bench-reject"), "Unexpected error: \(error)")
        }

        // 3. Malformed benchResult payload settles promptly with structured error (does NOT hang).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            harness.webView.evaluateJavaScript(
                "window.__benchRender = function() { window.webkit.messageHandlers.benchResult.postMessage('not-json'); }; undefined;"
            ) { _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        let malStart = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Malformed", timeoutSeconds: 5.0)
            XCTFail("Expected malformed benchResult to throw")
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - malStart) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 3000.0, "Malformed benchResult must settle promptly without hanging")
            XCTAssertTrue(error.localizedDescription.contains("Malformed"), "Unexpected error: \(error)")
        }
    }

    // MARK: - B32-31, B33-41 & R54 B-01: Validated benchmark run count overrides

    func testConfiguredRunCountsHonorsValidatedOverrides() throws {
        let defaults = try RenderBenchmarkTests.configuredRunCounts(env: [:])
        XCTAssertEqual(defaults.warmup, 3)
        XCTAssertEqual(defaults.iterations, 10)
        XCTAssertEqual(defaults.cold, 3)

        // Canonical TEST_RUNNER_BENCH_* overrides take precedence over ambient legacy BENCH_*!
        let overridden = try RenderBenchmarkTests.configuredRunCounts(env: [
            "BENCH_WARMUP": "99",
            "BENCH_ITERATIONS": "77",
            "BENCH_COLD_RUNS": "88",
            "TEST_RUNNER_BENCH_WARMUP": "1",
            "TEST_RUNNER_BENCH_ITERATIONS": "2",
            "TEST_RUNNER_BENCH_COLD_RUNS": "4",
        ])
        XCTAssertEqual(overridden.warmup, 1)
        XCTAssertEqual(overridden.iterations, 2)
        XCTAssertEqual(overridden.cold, 4)

        let zeroWarmup = try RenderBenchmarkTests.configuredRunCounts(env: [
            "BENCH_WARMUP": "0",
            "BENCH_ITERATIONS": "1",
            "BENCH_COLD_RUNS": "1",
        ])
        XCTAssertEqual(zeroWarmup.warmup, 0)
        XCTAssertEqual(zeroWarmup.iterations, 1)
        XCTAssertEqual(zeroWarmup.cold, 1)

        // Present-but-malformed keys MUST throw instead of silently falling through!
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: ["BENCH_WARMUP": "-1"]))
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: ["BENCH_ITERATIONS": "0"]))
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: ["BENCH_COLD_RUNS": "abc"]))
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: ["TEST_RUNNER_BENCH_ITERATIONS": ""]))
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: [
            "TEST_RUNNER_BENCH_ITERATIONS": "bogus",
            "BENCH_ITERATIONS": "5",
        ]), "Malformed canonical TEST_RUNNER_BENCH_* must throw rather than falling through to legacy BENCH_*")
    }

    // MARK: - B33-28: Render deadline covers initial setup JS round trip + termination + idempotency

    func testBenchmarkHarnessTimeoutCoversStalledSetupRoundTrip() async {
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        var capturedSetupCompletion: ((Any?, Error?) -> Void)?
        var evalCount = 0
        harness.evaluateJS = { _, completion in
            evalCount += 1
            capturedSetupCompletion = completion
            // Intentionally never invoke completion to simulate unresponsive WebContent during setup.
        }

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Stalled setup", timeoutSeconds: 0.15)
            XCTFail("Expected stalled setup evaluateJavaScript to time out")
        } catch let error as NSError {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            XCTAssertEqual(error.domain, "Benchmark")
            XCTAssertEqual(error.code, 6, "Expected timeout code 6, got \(error)")
            XCTAssertLessThan(elapsedMs, 2000.0, "Setup stall must settle promptly at timeoutSeconds")
            XCTAssertEqual(evalCount, 1, "Must not invoke render JS after stalled setup timed out")
        }

        // Late setup completion arriving after timeout must be ignored idempotently without double-resuming or invoking render JS.
        capturedSetupCompletion?(nil, nil)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(evalCount, 1)
    }

    func testBenchmarkHarnessWebContentTerminationDuringSetupSettlesImmediately() async {
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        var evalCount = 0
        harness.evaluateJS = { [weak harness] _, _ in
            evalCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                if let harness {
                    harness.webViewWebContentProcessDidTerminate(harness.webView)
                }
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Crash during setup", timeoutSeconds: 5.0)
            XCTFail("Expected WebContent termination during setup to throw")
        } catch let error as NSError {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            XCTAssertEqual(error.domain, "Benchmark")
            XCTAssertEqual(error.code, 10, "Expected WebContent crash code 10, got \(error)")
            XCTAssertLessThan(elapsedMs, 2000.0)
            XCTAssertEqual(evalCount, 1)
        }
    }

    func testBenchmarkHarnessSetupErrorSettlesImmediately() async {
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        var evalCount = 0
        harness.evaluateJS = { _, completion in
            evalCount += 1
            completion(nil, NSError(domain: "TestSetup", code: 42, userInfo: [NSLocalizedDescriptionKey: "synthetic-setup-fail"]))
        }

        do {
            _ = try await harness.renderMarkdown("# Setup error", timeoutSeconds: 5.0)
            XCTFail("Expected setup error to throw")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "TestSetup")
            XCTAssertEqual(error.code, 42)
            XCTAssertEqual(evalCount, 1)
        }
    }

    // MARK: - B33-36: runBoundedSubprocess cleans up temporary directory if stdin write fails

    func testBoundedSubprocessCleansTempDirectoryWhenStdinWriteFails() throws {
        let scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-b33-36-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchRoot) }

        do {
            _ = try runBoundedSubprocess(
                executable: "/usr/bin/true",
                arguments: [],
                stdinData: Data("payload".utf8),
                timeout: 2.0,
                temporaryParentDirectory: scratchRoot,
                writeStdin: { _, _ in
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), userInfo: [NSLocalizedDescriptionKey: "synthetic disk full"])
                }
            )
            XCTFail("Expected synthetic stdin write failure to throw")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(error.code, Int(ENOSPC))
        }

        let remaining = try FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)
        XCTAssertTrue(remaining.isEmpty, "Failed stdin write must not leave behind flux-subproc temp directory: \(remaining)")
    }

    // MARK: - B33-46: Oversized finite timeouts and grace periods saturate instead of trapping

    func testMonotonicDeadlineNanosAndBoundedWaitSaturateOversizedFiniteBudgets() throws {
        // Direct boundary checks with synthetic clock values.
        XCTAssertEqual(monotonicDeadlineNanos(after: 20_000_000_000.0, from: 1_000), UInt64.max)
        XCTAssertEqual(monotonicDeadlineNanos(after: Double.greatestFiniteMagnitude, from: 0), UInt64.max)
        XCTAssertEqual(monotonicDeadlineNanos(after: .infinity, from: 1_000), 1_000 + 10_000_000)
        XCTAssertEqual(monotonicDeadlineNanos(after: .nan, from: 1_000), 1_000 + 10_000_000)

        // Synthetic clock wait with oversized termGrace and killGrace must not trap.
        var clock: UInt64 = 1_000
        var polls = 0
        let outcome = evaluateBoundedSubprocessWaitDetailed(
            mainDeadline: 1_000,
            termGrace: 20_000_000_000.0,
            killGrace: 20_000_000_000.0,
            nowNanos: { clock },
            sleepSeconds: { _ in clock += 10_000_000 },
            pollLeader: {
                polls += 1
                return polls >= 2 ? .exited(0) : .running
            },
            isGroupAlive: { polls < 2 },
            sendTerm: {},
            sendKill: {}
        )
        XCTAssertTrue(outcome.timedOut)
        XCTAssertFalse(outcome.unresolvedOwnership)
        XCTAssertEqual(outcome.terminationStatus, 124)

        // Real bounded subprocess with 20_000_000_000s timeout must complete cleanly without trapping!
        let result = try runBoundedSubprocess(
            executable: "/usr/bin/true",
            arguments: [],
            timeout: 20_000_000_000.0,
            termGrace: 20_000_000_000.0,
            killGrace: 20_000_000_000.0
        )
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.unresolvedOwnership)
    }

    // MARK: - Round 39 F-11 & F-12: Mixed fixture Mermaid expectations, component error UI/log rejection, and hidden-temp hard-link archive publish

    func testF11_MixedFixtureMermaidExpectationsAndMermaidErrorRejection() async throws {
        let benchmarkDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("benchmark", isDirectory: true)
        XCTAssertEqual(RenderBenchmarkTests.expectedMermaidCount(for: "05-mermaid.md", benchmarkDir: benchmarkDir), 8)
        XCTAssertEqual(RenderBenchmarkTests.expectedMermaidCount(for: "07-mixed.md", benchmarkDir: benchmarkDir), 2)
        XCTAssertEqual(RenderBenchmarkTests.expectedMermaidCount(for: "01-tiny.md", benchmarkDir: benchmarkDir), 0)

        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        try await harness.loadAndWaitForReady()

        // 1. Completed mixed render with 0 or 1 Mermaid SVGs must be rejected when expecting 2; 2 succeeds.
        for (renderedCount, shouldSucceed) in [(0, false), (1, false), (2, true)] {
            let svgs = (0..<renderedCount).map { _ in "<div class=\\\"mermaid\\\"><svg></svg></div>" }.joined()
            _ = try await harness.webView.evaluateJavaScript("""
                window.renderMarkdown = async function() {
                    window.__gen = (window.__gen || 100) + 1;
                    window.lastRenderStatus = () => ({ status: 'completed', generation: window.__gen });
                    const root = document.getElementById('markdown-preview');
                    if (root) root.innerHTML = '<p>Mixed prose</p>\(svgs)';
                };
                true;
            """)
            if shouldSucceed {
                let m = try await harness.renderMarkdown("# Mixed", expectedMermaidCount: 2)
                XCTAssertEqual(m.mermaidCount, 2)
            } else {
                do {
                    _ = try await harness.renderMarkdown("# Mixed", expectedMermaidCount: 2)
                    XCTFail("F-11: Expected mixed render with \(renderedCount)/2 Mermaid SVGs to fail")
                } catch let error as NSError {
                    XCTAssertEqual(error.domain, "Benchmark")
                    XCTAssertEqual(error.code, 10)
                }
            }
        }

        // 2. Component `.mermaid-error` DOM or `JS Mermaid render error` log must be rejected even if generation completes!
        _ = try await harness.webView.evaluateJavaScript("""
            window.renderMarkdown = async function() {
                window.__gen = (window.__gen || 200) + 1;
                window.webkit.messageHandlers.logger.postMessage('JS Mermaid render error: syntax error');
                window.lastRenderStatus = () => ({ status: 'completed', generation: window.__gen });
                const root = document.getElementById('markdown-preview');
                if (root) root.innerHTML = '<div class="mermaid-error">Broken</div><div class="mermaid"><svg></svg></div><div class="mermaid"><svg></svg></div>';
            };
            true;
        """)
        do {
            _ = try await harness.renderMarkdown("# Mixed broken", expectedMermaidCount: 2)
            XCTFail("F-11: Render with .mermaid-error / Mermaid render error log must be rejected")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "Benchmark")
            XCTAssertEqual(error.code, 10)
        }
    }

    func testF12_SwiftArchiveWriteStaysHiddenUntilHardLinkAndRetriesEEXIST() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-f12-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // 1. Aborting during write leaves ZERO visible swift-bench-*.json archives behind!
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"incomplete\":true}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-27_12-00-00",
            writeToFD: { _, _ in
                let visible = (try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path)) ?? []
                XCTAssertTrue(visible.filter { $0.hasSuffix(".json") }.isEmpty,
                              "F-12: No visible .json archive may exist while writing temp file: \(visible)")
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            }
        ))
        let afterAbort = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        XCTAssertTrue(afterAbort.filter { $0.hasSuffix(".json") }.isEmpty)

        // 2. EEXIST collision on first link attempt retries cleanly with a new visible archive and cleans up hidden temp!
        var linkAttempts = 0
        let payload = Data("{\"complete\":true}\n".utf8)
        let res = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: payload,
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-27_12-00-00",
            linkPath: { src, dst in
                linkAttempts += 1
                if linkAttempts == 1 {
                    errno = EEXIST
                    return -1
                }
                return Darwin.link(src, dst)
            }
        )
        XCTAssertEqual(linkAttempts, 2)
        XCTAssertEqual(try Data(contentsOf: res.archiveURL), payload)
        XCTAssertEqual(try Data(contentsOf: res.latestURL), payload)
        let remainingHidden = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
            .filter { $0.hasPrefix(".swift-bench-") }
        XCTAssertTrue(remainingHidden.isEmpty, "F-12: Hidden staging temp must be unlinked after publication: \(remainingHidden)")
    }

    func testR54F05_SwiftBenchmarkReportSyncsParentDirectoryAndPreservesLatestOnSyncFailure() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r54-f05-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // 1. Seed a valid prior latest report and verify normal publication syncs resultsDir twice (archive + latest).
        let priorPayload = Data("{\"run\":\"prior\"}\n".utf8)
        var syncDirs: [String] = []
        let first = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: priorPayload,
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-29_09-00-00",
            fsyncDir: { dir in
                syncDirs.append(dir)
                return 0
            }
        )
        XCTAssertEqual(syncDirs.count, 2, "R54 F-05: Must fsync parent dir after archive hard-link AND latest rename")
        XCTAssertEqual(try Data(contentsOf: first.latestURL), priorPayload)

        // 2. Failing parent-dir sync after archive link leaves prior latest untouched and throws!
        let newPayload = Data("{\"run\":\"new-failed-archive-sync\"}\n".utf8)
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: newPayload,
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-29_09-01-00",
            fsyncDir: { _ in
                errno = EIO
                return -1
            }
        ))
        XCTAssertEqual(try Data(contentsOf: first.latestURL), priorPayload, "R54 F-05: Failed archive dir sync must preserve prior latest")

        // 3. Failing parent-dir sync after latest rename rolls back prior latest AND syncs the
        // rollback directory rename (3 total fsyncDir calls), then throws!
        var callNum = 0
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"run\":\"new-failed-latest-sync\"}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-29_09-02-00",
            fsyncDir: { _ in
                callNum += 1
                if callNum == 2 {
                    errno = EIO
                    return -1
                }
                return 0
            }
        ))
        XCTAssertEqual(callNum, 3, "R56 F-02: Rollback rename must perform a 3rd parent-dir fsync")
        XCTAssertEqual(try Data(contentsOf: first.latestURL), priorPayload, "R54 F-05: Failed latest dir sync must restore prior latest")

        // 4. R56 F-02: Failing BOTH latest dir sync (#2) AND rollback dir sync (#3) retains an
        // explicit unresolved rollback artifact and throws a distinct unresolved durability error!
        var doubleFailCalls = 0
        var caughtDoubleError: NSError?
        do {
            _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"run\":\"new-double-fail\"}\n".utf8),
                resultsDir: tmpDir,
                prefix: "swift-bench",
                timestamp: "2026-12-29_09-03-00",
                fsyncDir: { _ in
                    doubleFailCalls += 1
                    if doubleFailCalls >= 2 {
                        errno = EIO
                        return -1
                    }
                    return 0
                }
            )
            XCTFail("Expected unresolved rollback durability error")
        } catch let err as NSError {
            caughtDoubleError = err
        }
        XCTAssertEqual(doubleFailCalls, 4, "R56 F-02 & R59 B-F22: Must attempt 3rd dir sync during rollback and 4th for unresolved artifact")
        XCTAssertEqual(caughtDoubleError?.domain, "Benchmark")
        XCTAssertEqual(caughtDoubleError?.code, 12)
        XCTAssertEqual(caughtDoubleError?.userInfo["unresolvedRollbackArtifactDurabilityConfirmed"] as? Bool, false)
        let artifactPath = try XCTUnwrap(caughtDoubleError?.userInfo["unresolvedRollbackArtifactPath"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifactPath), "R56 F-02: Must retain explicit unresolved rollback artifact")
    }

    // MARK: - R59 B-F20, B-F21, B-F22, B-F23: Swift benchmark writer durability & standalone image budget

    func testR59_B20_B21_B22_B23_SwiftBenchmarkWriterHardeningAndStandaloneImageBudget() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r59-swift-bench-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpDir.path)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // B-F20: Unreadable incumbent `swift-bench-latest.json` MUST abort BEFORE replacement!
        let latestURL = tmpDir.appendingPathComponent("swift-bench-latest.json")
        let priorData = Data("{\"run\":\"unreadable-prior\"}\n".utf8)
        try priorData.write(to: latestURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: latestURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: latestURL.path) }

        if geteuid() != 0 {
            XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"run\":\"replacement-should-abort\"}\n".utf8),
                resultsDir: tmpDir,
                prefix: "swift-bench",
                timestamp: "2026-12-29_11-00-00"
            ))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: latestURL.path)
            XCTAssertEqual(try Data(contentsOf: latestURL), priorData,
                           "B-F20: Unreadable prior latest must abort BEFORE replacing swift-bench-latest.json")
        } else {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: latestURL.path)
        }

        // B-F21 (case 1: existing prior latest): Intervening writer B replaces latest before A's failed sync -> A MUST preserve B!
        let interveningB1 = Data("{\"run\":\"writer-B-wins-existing\"}\n".utf8)
        var syncCalls1 = 0
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"run\":\"writer-A-fails\"}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-29_11-01-00",
            fsyncDir: { _ in
                syncCalls1 += 1
                if syncCalls1 == 2 {
                    let bTmp = tmpDir.appendingPathComponent(".b1.tmp")
                    try? interveningB1.write(to: bTmp)
                    _ = Darwin.rename(bTmp.path, latestURL.path)
                    errno = EIO
                    return -1
                }
                return 0
            }
        ))
        XCTAssertEqual(try Data(contentsOf: latestURL), interveningB1,
                       "B-F21: Failing run A must preserve intervening writer B's replacement when prior latest existed")

        // B-F21 (case 2: initially absent latest): Intervening writer B replaces latest before A's failed sync -> A MUST NOT unlink B!
        try FileManager.default.removeItem(at: latestURL)
        let interveningB2 = Data("{\"run\":\"writer-B-wins-absent\"}\n".utf8)
        var syncCalls2 = 0
        XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
            data: Data("{\"run\":\"writer-A-fails-absent\"}\n".utf8),
            resultsDir: tmpDir,
            prefix: "swift-bench",
            timestamp: "2026-12-29_11-02-00",
            fsyncDir: { _ in
                syncCalls2 += 1
                if syncCalls2 == 2 {
                    let bTmp = tmpDir.appendingPathComponent(".b2.tmp")
                    try? interveningB2.write(to: bTmp)
                    _ = Darwin.rename(bTmp.path, latestURL.path)
                    errno = EIO
                    return -1
                }
                return 0
            }
        ))
        XCTAssertEqual(try Data(contentsOf: latestURL), interveningB2,
                       "B-F21: Failing run A must NOT unlink intervening writer B when latest was initially absent")

        // B-F22: When creating `.rollback-unresolved` fails at open (read-only resultsDir), error MUST NOT claim a retained artifact!
        if geteuid() != 0 {
            let roDir = tmpDir.appendingPathComponent("b22-ro", isDirectory: true)
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
            let seed = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"run\":\"seed\"}\n".utf8),
                resultsDir: roDir,
                prefix: "swift-bench",
                timestamp: "2026-12-29_11-03-00"
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: seed.latestURL.path))
            var roSyncCalls = 0
            var caughtRO: NSError?
            do {
                _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                    data: Data("{\"run\":\"fail-artifact-open\"}\n".utf8),
                    resultsDir: roDir,
                    prefix: "swift-bench",
                    timestamp: "2026-12-29_11-04-00",
                    fsyncDir: { _ in
                        roSyncCalls += 1
                        if roSyncCalls == 2 {
                            // Make directory read-only so BOTH rollback temp AND unresolved artifact open fail!
                            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
                            errno = EIO
                            return -1
                        }
                        return 0
                    }
                )
                XCTFail("Expected unresolved rollback error when directory becomes read-only")
            } catch let err as NSError {
                caughtRO = err
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path)
            XCTAssertEqual(caughtRO?.domain, "Benchmark")
            XCTAssertEqual(caughtRO?.code, 12)
            XCTAssertNil(caughtRO?.userInfo["unresolvedRollbackArtifactPath"],
                         "B-F22: Must NOT report an artifact path when creation failed")
            XCTAssertEqual(caughtRO?.userInfo["unresolvedRollbackArtifactDurabilityConfirmed"] as? Bool, false)
            XCTAssertTrue(caughtRO?.localizedDescription.contains("unavailable") == true,
                          "B-F22: Error message must report artifact unavailable, got: \(caughtRO?.localizedDescription ?? "")")
        }

        // B-F23: Standalone image benchmark honors BENCH_ITERATIONS=1 and validates malformed values!
        let singleCounts = try RenderBenchmarkTests.configuredRunCounts(env: ["BENCH_ITERATIONS": "1"])
        XCTAssertEqual(singleCounts.iterations, 1)
        XCTAssertThrowsError(try RenderBenchmarkTests.configuredRunCounts(env: ["BENCH_ITERATIONS": "not-a-number"]))
    }

    // MARK: - R60 B-F08, B-F12 & B-F14: Swift benchmark fail-closed rollback, bounded subprocess fairness, & RecentDocumentHistory isolation

    func testR60_BF08_BF12_BF14_SwiftRollbackFailClosed_SubprocessDeadlineFairness_AndRecentHistoryIsolation() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r60-harness-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        // 1. B-F08 (Swift): Pause Writer A AFTER ownership check while Writer B publishes -> B survives for both initial states!
        let latestURL = tmpDir.appendingPathComponent("swift-bench-latest.json")
        for hadPrior in [true, false] {
            if hadPrior {
                _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                    data: Data("{\"run\":\"prior\"}\n".utf8),
                    resultsDir: tmpDir,
                    prefix: "swift-bench",
                    timestamp: "2026-12-30_01-00-00"
                )
            } else {
                try? FileManager.default.removeItem(at: latestURL)
            }
            let bBytes = Data("{\"run\":\"writer-B-\(hadPrior)\"}\n".utf8)
            var syncCount = 0
            XCTAssertThrowsError(try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"run\":\"writer-A-\(hadPrior)\"}\n".utf8),
                resultsDir: tmpDir,
                prefix: "swift-bench",
                timestamp: "2026-12-30_01-01-00",
                fsyncDir: { _ in
                    syncCount += 1
                    if syncCount == 2 { errno = EIO; return -1 }
                    return 0
                },
                afterRollbackOwnershipCheck: { lp in
                    let bTmp = tmpDir.appendingPathComponent(".b-race-\(UUID().uuidString).tmp")
                    try? bBytes.write(to: bTmp)
                    _ = Darwin.rename(bTmp.path, lp.path)
                }
            ))
            XCTAssertEqual(try Data(contentsOf: latestURL), bBytes,
                           "B-F08 (hadPrior=\(hadPrior)): Competing writer B arriving after ownership check must survive")
        }

        // 2. B-F08 (Swift): Live lstat EIO during rollback fails closed for BOTH initial states!
        for hadPrior in [true, false] {
            if hadPrior {
                _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                    data: Data("{\"run\":\"prior-eio\"}\n".utf8),
                    resultsDir: tmpDir,
                    prefix: "swift-bench",
                    timestamp: "2026-12-30_01-02-00"
                )
            } else {
                try? FileManager.default.removeItem(at: latestURL)
            }
            var syncCount = 0
            var caught: NSError?
            do {
                _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                    data: Data("{\"run\":\"live-eio-\(hadPrior)\"}\n".utf8),
                    resultsDir: tmpDir,
                    prefix: "swift-bench",
                    timestamp: "2026-12-30_01-03-00",
                    fsyncDir: { _ in
                        syncCount += 1
                        if syncCount == 2 { errno = EIO; return -1 }
                        return 0
                    },
                    lstatFile: { _, _ in
                        errno = EIO
                        return -1
                    }
                )
                XCTFail("Expected fail-closed error on unreadable live lstat")
            } catch let err as NSError {
                caught = err
            }
            XCTAssertEqual(caught?.domain, "Benchmark")
            XCTAssertEqual(caught?.code, 13)
            XCTAssertEqual(caught?.userInfo["liveIdentityUnreadable"] as? Bool, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: latestURL.path),
                          "B-F08 (hadPrior=\(hadPrior)): Unreadable live lstat must NOT delete or overwrite latest")
        }

        // 3. B-F12: Failing nonblocking setup aborts BEFORE posix_spawn!
        XCTAssertThrowsError(try runBoundedSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", "echo should-never-run"],
            timeout: 1.0,
            configureNonblockingFD: { _ in EIO }
        )) { err in
            let nsErr = err as NSError
            XCTAssertEqual(nsErr.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsErr.code, Int(EIO))
        }

        // 4. B-F12: Continuously streaming stdout child STILL services stderr fairly and terminates promptly at deadline!
        let start = Date()
        let floodRes = try runBoundedSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", "echo STDERR_SENTINEL >&2; yes AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"],
            timeout: 0.25,
            termGrace: 0.2,
            killGrace: 0.3,
            maxStdoutBytes: 2 * 1024 * 1024,
            maxStderrBytes: 64 * 1024,
            maxBytesPerDrainPass: 16 * 1024
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.5, "B-F12: Continuously streaming child must terminate promptly within deadline/budget")
        XCTAssertFalse(floodRes.unresolvedOwnership)
        let stderrStr = String(data: floodRes.stderr, encoding: .utf8) ?? ""
        XCTAssertTrue(stderrStr.contains("STDERR_SENTINEL"),
                      "B-F12: Per-pass stdout budget must service stderr fairly while stdout is continuously ready")

        // 5. B-F14: TestEnvironmentIsolationGuard isolates RecentDocumentHistory.shared cleanly!
        XCTAssertTrue(RecentDocumentHistory.defaultSharedUsesDeferredDefaultsIO)
        let iso = try TestEnvironmentIsolationGuard(label: "bf14-recent")
        defer { iso.tearDown() }
        XCTAssertTrue(RecentDocumentHistory.shared === iso.recentDocumentHistory,
                      "B-F14: TestEnvironmentIsolationGuard must redirect RecentDocumentHistory.shared to isolated defaults")
    }

    // MARK: - R61 B-F16: Swift benchmark rollback preserves synced prior copy on non-EEXIST restore failure

    func testR61_BF16_SwiftRollbackPreservesPriorCopyOnNonEEXISTLinkErrorAndHandlesCompetingWriter() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r61-bf16-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let latestURL = tmpDir.appendingPathComponent("swift-bench-latest.json")
        let priorData = Data("{\"prior\":\"keep-me-bf16\"}\n".utf8)
        try priorData.write(to: latestURL)

        // 1. Fail latest-dir fsync AND inject EIO on rollback link -> synced rbTmp MUST survive
        // and be recorded in BOTH thrown NSError userInfo AND unresolved rollback artifact JSON!
        var syncCount = 0
        var linkCount = 0
        var caught: NSError?
        do {
            _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"new\":\"attempt-bf16\"}\n".utf8),
                resultsDir: tmpDir,
                prefix: "swift-bench",
                timestamp: "2026-12-30_05-30-00",
                linkPath: { src, dst in
                    linkCount += 1
                    if dst == latestURL.path {
                        errno = EIO
                        return -1
                    }
                    return Darwin.link(src, dst)
                },
                fsyncDir: { _ in
                    syncCount += 1
                    if syncCount == 2 { errno = EIO; return -1 }
                    return 0
                }
            )
            XCTFail("Expected unresolved rollback error when rollback link fails with EIO")
        } catch let err as NSError {
            caught = err
        }

        XCTAssertEqual(caught?.domain, "Benchmark")
        XCTAssertEqual(caught?.code, 12)
        let preservedPath = try XCTUnwrap(caught?.userInfo["preservedPriorBackupPath"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedPath),
                      "R61 B-F16: Synced prior report backup MUST survive non-EEXIST restore failure")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preservedPath)), priorData)
        let preservedID = try XCTUnwrap(caught?.userInfo["preservedPriorBackupIdentity"] as? [String: Any])
        XCTAssertEqual((preservedID["size"] as? NSNumber)?.intValue, priorData.count)

        let artifactPath = try XCTUnwrap(caught?.userInfo["unresolvedRollbackArtifactPath"] as? String)
        let artifactObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: artifactPath))) as? [String: Any]
        )
        XCTAssertEqual(artifactObj["preservedPriorBackupPath"] as? String, preservedPath)
        XCTAssertNotNil(artifactObj["preservedPriorBackupIdentity"] as? [String: Any])

        // 2. Separate competing-writer case (EEXIST on rollback link): competing writer wins cleanly
        // without stranding rbTmp!
        let tmpDir2 = tmpDir.appendingPathComponent("competing", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir2, withIntermediateDirectories: true)
        let latestURL2 = tmpDir2.appendingPathComponent("swift-bench-latest.json")
        try priorData.write(to: latestURL2)
        let competitorData = Data("{\"winner\":\"competitor\"}\n".utf8)
        var syncCount2 = 0
        var caught2: NSError?
        do {
            _ = try RenderBenchmarkTests.writeBenchmarkReportAtomically(
                data: Data("{\"new\":\"loser\"}\n".utf8),
                resultsDir: tmpDir2,
                prefix: "swift-bench",
                timestamp: "2026-12-30_05-30-01",
                linkPath: { src, dst in
                    if dst == latestURL2.path {
                        try? competitorData.write(to: latestURL2)
                        errno = EEXIST
                        return -1
                    }
                    return Darwin.link(src, dst)
                },
                fsyncDir: { _ in
                    syncCount2 += 1
                    if syncCount2 == 2 { errno = EIO; return -1 }
                    return 0
                }
            )
            XCTFail("Expected competing writer preservation error")
        } catch let err as NSError {
            caught2 = err
        }
        XCTAssertEqual(caught2?.code, 13)
        XCTAssertEqual(caught2?.userInfo["interveningWriterPreserved"] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: latestURL2), competitorData)
        let leftoverRb = try FileManager.default.contentsOfDirectory(atPath: tmpDir2.path)
            .filter { $0.contains("-latest-rb.") }
        XCTAssertTrue(leftoverRb.isEmpty, "EEXIST competing-writer path must clean up unused rollback temp")
    }

    // MARK: - R62 B-F19 & B-F20: Swift TSV table validation & round-trip measurement excludes DOM inspection

    func testR62_BF19_BF20_SwiftBenchmarkTSVValidationAndRoundtripExcludesDOMInspection() async throws {
        let benchmarkDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("benchmark", isDirectory: true)
        let tsvExp = try XCTUnwrap(RenderBenchmarkTests.expectedTsvFixture(for: "09-table.tsv", benchmarkDir: benchmarkDir))
        XCTAssertEqual(tsvExp.rowCount, 11)
        XCTAssertEqual(tsvExp.columnCount, 7)
        XCTAssertEqual(tsvExp.firstHeaderCell, "id")
        XCTAssertTrue(tsvExp.lastRowContains.contains("search-index"))

        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        try await harness.loadAndWaitForReady()

        // 1. B-F19: Reject empty <table></table>, header-only table, missing final row, and ragged row.
        let invalidTables = [
            "<table></table>",
            "<table><thead><tr><th>id</th><th>service</th><th>region</th><th>p50_ms</th><th>p95_ms</th><th>p99_ms</th><th>status</th></tr></thead></table>",
            "<table>" + (0..<10).map { i in "<tr><td>\(i == 0 ? "id" : "\(i)")</td><td>s</td><td>r</td><td>1</td><td>2</td><td>3</td><td>ok</td></tr>" }.joined() + "</table>",
            "<table>" + (0..<10).map { i in "<tr><td>\(i == 0 ? "id" : "\(i)")</td><td>s</td><td>r</td><td>1</td><td>2</td><td>3</td><td>ok</td></tr>" }.joined()
                + "<tr><td>10</td><td>search-index</td><td>ap-south</td><td>ok</td></tr></table>",
        ]
        for badHTML in invalidTables {
            let encoded = String(data: try JSONSerialization.data(withJSONObject: [badHTML]), encoding: .utf8)!
            let safeHTML = String(encoded.dropFirst().dropLast())
            _ = try await harness.webView.evaluateJavaScript("""
                window.renderMarkdown = async function() {
                    window.__gen = (window.__gen || 500) + 1;
                    window.lastRenderStatus = () => ({ status: 'completed', generation: window.__gen });
                    document.getElementById('markdown-preview').innerHTML = \(safeHTML);
                };
                true;
            """)
            do {
                _ = try await harness.renderMarkdown(
                    "id\tservice",
                    options: ["format": "tsv", "context": "quicklook"],
                    expectedTSV: tsvExp
                )
                XCTFail("B-F19: Invalid TSV table must be rejected: \(badHTML)")
            } catch let err as NSError {
                XCTAssertEqual(err.domain, "Benchmark")
                XCTAssertEqual(err.code, 10)
            }
        }

        // 2. B-F19 + B-F20: Complete 11x7 TSV table (matching real renderTSVTable DOM with generated
        // Column 1..7 `<thead>` + 11 `<tbody>` data rows) passes, and a controlled 80ms post-render
        // validation delay MUST NOT inflate measured `roundtripMs`!
        let validHeader = "<thead><tr>" + (1...7).map { "<th>Column \($0)</th>" }.joined() + "</tr></thead>"
        let validRows = [
            "<tr><td>id</td><td>service</td><td>region</td><td>p50_ms</td><td>p95_ms</td><td>p99_ms</td><td>status</td></tr>"
        ] + (1...9).map { i in
            "<tr><td>\(i)</td><td>svc-\(i)</td><td>us-west</td><td>1.0</td><td>2.0</td><td>3.0</td><td>ok</td></tr>"
        } + [
            "<tr><td>10</td><td>search-index</td><td>ap-south</td><td>3.9</td><td>8.2</td><td>13.4</td><td>ok</td></tr>"
        ]
        let validTable = "<table>" + validHeader + "<tbody>" + validRows.joined() + "</tbody></table>"
        let validEncoded = String(data: try JSONSerialization.data(withJSONObject: [validTable]), encoding: .utf8)!
        let safeValidTable = String(validEncoded.dropFirst().dropLast())
        _ = try await harness.webView.evaluateJavaScript("""
            window.renderMarkdown = async function() {
                window.__gen = (window.__gen || 600) + 1;
                window.lastRenderStatus = () => ({ status: 'completed', generation: window.__gen });
                document.getElementById('markdown-preview').innerHTML = \(safeValidTable);
            };
            window.__benchAfterRenderHook = () => new Promise(resolve => setTimeout(resolve, 80));
            true;
        """)
        let delayedMeasurement = try await harness.renderMarkdown(
            "id\tservice",
            options: ["format": "tsv", "context": "quicklook"],
            expectedTSV: tsvExp
        )
        XCTAssertLessThan(
            delayedMeasurement.roundtripMs,
            60.0,
            "B-F20: 80ms post-render DOM validation delay must NOT be included in Swift roundtripMs (got \(delayedMeasurement.roundtripMs)ms)"
        )
        _ = try await harness.webView.evaluateJavaScript("delete window.__benchAfterRenderHook; true;")
    }
}
