import AppKit
import WebKit

/// Shared WKWebView host primitives that keep the Host App, QuickLook Extension,
/// and CLI Exporter aligned on process pooling, message-handler teardown,
/// rendering preferences, `.mmd` preprocessing, dark-mode resolution, and navigation boundaries.
enum WebRendererHost {
    static let sharedProcessPool = WKProcessPool()

    static let appMessageHandlers: [String] = [
        "logger",
        "linkClicked",
        "readingToolsLayout",
        "errorFeedback",
        "blockCopy",
        "readingJourney",
        "diagramAction",
    ]

    static let quickLookMessageHandlers: [String] = appMessageHandlers + [
        "selectionCopy",
    ]

    static func registerMessageHandlers(_ handler: WKScriptMessageHandler,
                                        on controller: WKUserContentController,
                                        names: [String]) {
        for name in names {
            controller.add(handler, name: name)
        }
    }

    static func removeMessageHandlers(from controller: WKUserContentController, names: [String]) {
        for name in names {
            controller.removeScriptMessageHandler(forName: name)
        }
    }

    /// Resolves `"dark"` / `"light"` / `"system"` from the view's live `effectiveAppearance`
    /// so both Preview and Source views follow macOS System Dark Mode accurately.
    static func resolvedTheme(for view: NSView) -> String {
        let name = view.effectiveAppearance.name
        if name == .darkAqua || name == .vibrantDark ||
            name == .accessibilityHighContrastDarkAqua || name == .accessibilityHighContrastVibrantDark {
            return "dark"
        }
        if name == .aqua || name == .vibrantLight ||
            name == .accessibilityHighContrastAqua || name == .accessibilityHighContrastVibrantLight {
            return "light"
        }
        return "system"
    }

    /// Wraps standalone `.mmd` files in a Mermaid fence for rendered preview while
    /// preserving raw source text when showing Source View.
    static func prepareRenderContent(_ content: String, for url: URL?, isSourceView: Bool) -> String {
        guard !isSourceView, let url else { return content }
        return PreviewFileReader.wrapMermaidIfNeeded(content, for: url)
    }

    /// Applies user rendering preferences consistently across Host App, QuickLook, and CLI.
    static func applyRenderingPreferences(to options: inout [String: Any],
                                          preference: AppearancePreference = .shared,
                                          fontSizeOverride: Double? = nil) {
        options["fontSize"] = fontSizeOverride ?? preference.baseFontSize
        options["codeHighlightTheme"] = preference.codeHighlightTheme
        options["enableMermaid"] = preference.enableMermaid
        options["enableKatex"] = preference.enableKatex
        options["enableEmoji"] = preference.enableEmoji
        options["enableTypst"] = preference.enableTypst
        options["collapseBlockquotes"] = preference.collapseBlockquotesByDefault
        options["showLineNumbers"] = preference.showLineNumbers
        options["showCopyButtons"] = preference.showCopyButtons
        options["defaultCopyFormat"] = preference.defaultCopyFormat.rawValue
        options["contentsSide"] = preference.contentsSide.rawValue
        options["uiLanguage"] = preference.uiLanguage
    }

    /// Enforces that non-user-click main-frame navigations may only load the bundled renderer scheme.
    static func allowsNonLinkNavigation(url: URL?, isMainFrame: Bool) -> Bool {
        guard isMainFrame else { return true }
        guard let url else { return false }
        return url.scheme == RendererBundleSchemeHandler.scheme || url.absoluteString == "about:blank"
    }
}
