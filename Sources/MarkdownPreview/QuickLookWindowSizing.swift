import AppKit
import os.log

/// Encapsulates QuickLook preview window size persistence, screen clamping,
/// and full-screen resize exclusion rules.
enum QuickLookWindowSizing {
    static let minimumPersistedWindowSize = CGSize(width: 320, height: 240)

    static func isSizeValidForPersistence(_ size: CGSize) -> Bool {
        size.width.isFinite &&
            size.height.isFinite &&
            size.width >= minimumPersistedWindowSize.width &&
            size.height >= minimumPersistedWindowSize.height
    }

    static func clampPersistedSizeForRestore(_ size: CGSize?) -> CGSize? {
        guard let size else { return nil }
        return isSizeValidForPersistence(size) ? size : nil
    }

    static func shouldClearInvalidPersistedSize(_ size: CGSize?) -> Bool {
        guard let size else { return false }
        return !isSizeValidForPersistence(size)
    }

    static func shouldTrackWindowSize(
        styleMask: NSWindow.StyleMask,
        isFullScreenTransitionInProgress: Bool,
        windowFrame: CGRect? = nil,
        visibleScreenFrame: CGRect? = nil
    ) -> Bool {
        guard !isFullScreenTransitionInProgress, !styleMask.contains(.fullScreen) else {
            return false
        }
        guard let windowFrame, let visibleScreenFrame else {
            return true
        }
        let tolerance: CGFloat = 2
        let fillsVisibleScreen =
            abs(windowFrame.minX - visibleScreenFrame.minX) <= tolerance &&
            abs(windowFrame.minY - visibleScreenFrame.minY) <= tolerance &&
            abs(windowFrame.maxX - visibleScreenFrame.maxX) <= tolerance &&
            abs(windowFrame.maxY - visibleScreenFrame.maxY) <= tolerance
        return !fillsVisibleScreen
    }

    static func constrainSize(_ size: CGSize, toVisibleFrame screenFrame: CGRect, logger: OSLog? = nil) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return CGSize(width: 900, height: 700)
        }
        let maxWidth = screenFrame.width * 0.95
        let maxHeight = screenFrame.height * 0.95
        guard maxWidth.isFinite, maxHeight.isFinite, maxWidth > 0, maxHeight > 0 else { return size }
        let feasibleMinWidth = min(minimumPersistedWindowSize.width, maxWidth)
        let feasibleMinHeight = min(minimumPersistedWindowSize.height, maxHeight)

        var width = size.width
        var height = size.height
        if width > maxWidth || height > maxHeight {
            let ratio = min(maxWidth / width, maxHeight / height)
            width *= ratio
            height *= ratio
        }
        // Clamp each dimension against the available maximum and feasible minimum AFTER proportional
        // scaling so extreme aspect ratios never undershoot 320x240 when the screen can fit it (Q22-52).
        let constrainedSize = CGSize(
            width: min(maxWidth, max(feasibleMinWidth, width)),
            height: min(maxHeight, max(feasibleMinHeight, height))
        )
        guard constrainedSize.width.isFinite, constrainedSize.height.isFinite else {
            return CGSize(width: 900, height: 700)
        }
        if let logger, (abs(constrainedSize.width - size.width) > 0.5 || abs(constrainedSize.height - size.height) > 0.5) {
            os_log("Constraining size from %.0fx%.0f to %.0fx%.0f for screen %.0fx%.0f",
                   log: logger, type: .debug,
                   size.width, size.height,
                   constrainedSize.width, constrainedSize.height,
                   screenFrame.width, screenFrame.height)
        }
        return constrainedSize
    }

    static func constrainSizeToScreen(_ size: CGSize, screen: NSScreen?, logger: OSLog) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return CGSize(width: 900, height: 700)
        }
        guard let screen else { return size }
        return constrainSize(size, toVisibleFrame: screen.visibleFrame, logger: logger)
    }
}
