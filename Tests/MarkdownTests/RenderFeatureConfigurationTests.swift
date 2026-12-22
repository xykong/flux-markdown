import XCTest

final class RenderFeatureConfigurationTests: XCTestCase {
    func testEachFeatureInvalidatesTheThemeOnlyFastPath() {
        let original = RenderFeatureConfiguration(fontSize: 14, mermaid: true, katex: true, emoji: true, typst: true, codeTheme: "default", uiLanguage: "en")
        let equivalent = RenderFeatureConfiguration(fontSize: 14, mermaid: true, katex: true, emoji: true, typst: true, codeTheme: "default", uiLanguage: "en")

        // Positive control: independently constructed equal feature config MUST allow the theme-only fast path (B5-40).
        XCTAssertTrue(
            RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: false,
                isPreviewMode: true,
                wasPreviewMode: true,
                renderingPositionContent: false,
                contentUnchanged: true,
                fileURLUnchanged: true,
                truncatedUnchanged: true,
                featuresUnchanged: (original == equivalent),
                presentationUnchanged: true
            ),
            "Equivalent feature configuration must allow the theme-only fast path"
        )

        let mutations: [(String, (inout RenderFeatureConfiguration) -> Void)] = [
            ("fontSize", { $0.fontSize = 16 }),
            ("mermaid", { $0.mermaid = false }),
            ("katex", { $0.katex = false }),
            ("emoji", { $0.emoji = false }),
            ("typst", { $0.typst = false }),
            ("codeTheme", { $0.codeTheme = "dark" }),
            ("uiLanguage", { $0.uiLanguage = "zh" }),
        ]
        for (label, mutate) in mutations {
            var changed = original
            mutate(&changed)
            XCTAssertNotEqual(changed, original, "Mutating \(label) must change RenderFeatureConfiguration")
            XCTAssertFalse(
                RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                    forceFullRender: false,
                    isPreviewMode: true,
                    wasPreviewMode: true,
                    renderingPositionContent: false,
                    contentUnchanged: true,
                    fileURLUnchanged: true,
                    truncatedUnchanged: true,
                    featuresUnchanged: (changed == original),
                    presentationUnchanged: true
                ),
                "Mutating \(label) must invalidate the theme-only fast path in RenderExecutionPolicy"
            )
        }
    }
}
