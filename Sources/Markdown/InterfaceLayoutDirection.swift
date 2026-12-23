import AppKit
import SwiftUI

/// Resolves the layout direction for the in-app language picker.
///
/// AppKit and SwiftUI resolve `AppleLanguages` once at launch, so a language
/// change made from Settings would otherwise leave the current windows in the
/// previous direction until the app restarts. Explicit overrides keep SwiftUI
/// content mirrored immediately; `.system` keeps the OS-resolved direction.
enum InterfaceLayoutDirection {
    static func override(for preference: String) -> LayoutDirection? {
        switch preference {
        case "ar": return .rightToLeft
        case "system": return nil
        default: return .leftToRight
        }
    }

    static func appKit(for preference: String) -> NSUserInterfaceLayoutDirection {
        switch preference {
        case "ar": return .rightToLeft
        case "system": return NSApp?.userInterfaceLayoutDirection ?? .leftToRight
        default: return .leftToRight
        }
    }
}

private struct InterfaceLayoutDirectionModifier: ViewModifier {
    let preference: String
    @Environment(\.layoutDirection) private var inheritedDirection

    func body(content: Content) -> some View {
        content.environment(
            \.layoutDirection,
            InterfaceLayoutDirection.override(for: preference) ?? inheritedDirection
        )
    }
}

extension View {
    /// Applies any explicit UI language layout-direction override through a single invariant
    /// modifier structure so switching between `"system"` and an explicit language never alters
    /// SwiftUI view identity or dismantles hosted representables such as `MarkdownWebView` (H23-09).
    func interfaceLayoutDirection(for preference: String) -> some View {
        modifier(InterfaceLayoutDirectionModifier(preference: preference))
    }
}
