import AppKit
import Foundation
import WebKit
import XCTest

final class Round48HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r48-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        MainActor.assumeIsolated {
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }


    // MARK: - F-01 (P1): Post-release ZIP readback failure surfaces detached recovery and stays in termination drain after window closes


    // MARK: - F-02 (P2): Open-window partial recovery with 1 readable spill + 1 damaged sibling keeps parent gate active


    // MARK: - F-03 (P2): Source render canonical lookup runs on independent pool even when image-analysis workers are saturated

    @MainActor
    func testF03_SourceRenderCanonicalLookupSucceedsWhileImageAnalysisWorkersAreSaturated() throws {
        let doc1 = isolation.rootDirectory.appendingPathComponent("f03-img1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("f03-img2.md")
        let sourceDoc = isolation.rootDirectory.appendingPathComponent("f03-source.md")
        try "![a](a.png)\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "![b](b.png)\n".write(to: doc2, atomically: true, encoding: .utf8)
        try "# Source View Target\n".write(to: sourceDoc, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer {
            releaseAnalysis.signal()
            releaseAnalysis.signal()
        }
        coord.renderAnalysisProviderForTesting = { url, _, _, _ in
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }
        let releaseCanonical = DispatchSemaphore(value: 0)
        let canonicalEnteredLock = NSLock()
        var canonicalEntered = false
        defer { releaseCanonical.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url.standardizedFileURL == sourceDoc.standardizedFileURL {
                canonicalEnteredLock.lock()
                canonicalEntered = true
                canonicalEnteredLock.unlock()
                _ = releaseCanonical.wait(timeout: .now() + 5.0)
            }
            return url.standardizedFileURL.path
        }

        var renderCount = 0
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { script, cb in
            renderCount += 1
            renderedScripts.append(script)
            cb(.success(["status": "completed"]))
        }
        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }
        coord.simulateRendererReadyForTesting()

        // Saturate BOTH preview image-analysis workers (capacity = 2) with doc1 and doc2.
        for doc in [doc1, doc2] {
            coord.render(
                webView: webView, content: "![img](x.png)\n", fileURL: doc,
                viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
                enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
                codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
                showLineNumbers: false, showCopyButtons: false
            )
        }
        XCTAssertTrue(
            waitUntil(timeout: 3.0) { coord.activeAnalysisWorkerCountForTesting == 2 },
            "F-03: Both image-analysis worker permits should be saturated"
        )

        // Now render `sourceDoc` in `.source` mode while BOTH unrelated image-analysis workers remain blocked!
        coord.render(
            webView: webView, content: "# Source View Target\n", fileURL: sourceDoc,
            viewMode: .source, appearanceMode: .light, baseFontSize: 16,
            enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
            codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: false
        )

        // Verify Source render mounted immediately AND started the canonical lookup on the independent pool!
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                canonicalEnteredLock.lock()
                let started = canonicalEntered
                canonicalEnteredLock.unlock()
                return renderCount >= 1 && started
            },
            "F-03: Source render must mount and start canonical lookup even while image-analysis workers are saturated"
        )
        XCTAssertEqual(coord.activeAnalysisWorkerCountForTesting, 2, "Image-analysis workers remain saturated")

        // Release canonical lookup -> late-binds canonical reading identity on the mounted Source render!
        releaseCanonical.signal()
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: sourceDoc.standardizedFileURL.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                boundDocIDs.contains(expectedDocID) || renderedScripts.contains(where: { $0.contains(expectedDocID) })
            },
            "F-03: Source render must bind canonical reading identity on independent lookup pool despite saturated image-analysis workers (boundDocIDs=\(boundDocIDs), committedCanonical=\(String(describing: coord.committedDOMCanonicalPathForTesting)), committedGen=\(String(describing: coord.committedDOMGenerationForTesting)), renderCount=\(renderCount))"
        )
        XCTAssertEqual(coord.activeAnalysisWorkerCountForTesting, 2, "Image-analysis workers were still saturated when canonical lookup succeeded")

        releaseAnalysis.signal()
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.activeAnalysisWorkerCountForTesting == 0 })
    }
}
