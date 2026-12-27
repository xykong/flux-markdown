import AppKit

enum DocumentPathClipboard {
    /// Test seam overriding clipboard writes without touching `NSPasteboard.general`.
    static var copyOverrideForTesting: ((URL) -> Bool)?

    /// Plain filesystem path, not a percent-encoded URL or shell command.
    static func copy(_ url: URL, to pasteboard: NSPasteboard = .general) -> Bool {
        if let override = copyOverrideForTesting {
            return override(url)
        }
        guard url.isFileURL else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(url.path, forType: .string)
    }
}
