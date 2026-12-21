/// The theme-only fast path is valid only when all parser/style inputs agree.
struct RenderFeatureConfiguration: Equatable {
    var fontSize: Double
    var mermaid: Bool
    var katex: Bool
    var emoji: Bool
    var typst: Bool
    var codeTheme: String
    var uiLanguage: String = "system"
}

/// Decides whether a preview render can safely take the theme-only fast path
/// (`window.updateTheme`) instead of performing a full render that rebuilds
/// local image allowlists, inline SVG data, and cache-busted resource URLs.
enum RenderExecutionPolicy {
    static func shouldUseThemeOnlyFastPath(
        forceFullRender: Bool,
        isPreviewMode: Bool,
        wasPreviewMode: Bool,
        renderingPositionContent: Bool,
        contentUnchanged: Bool,
        fileURLUnchanged: Bool,
        truncatedUnchanged: Bool,
        featuresUnchanged: Bool,
        presentationUnchanged: Bool
    ) -> Bool {
        !forceFullRender
            && truncatedUnchanged
            && !renderingPositionContent
            && featuresUnchanged
            && fileURLUnchanged
            && contentUnchanged
            && isPreviewMode
            && wasPreviewMode
            && presentationUnchanged
    }
}
