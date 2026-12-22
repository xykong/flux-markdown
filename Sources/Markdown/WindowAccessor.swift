import SwiftUI
import AppKit
import os.log

struct WindowAccessor: NSViewRepresentable {
    var fileURL: URL? = nil
    var onWindowAttached: ((NSWindow) -> Void)? = nil
    private final class DeferredPlacementBinding: NSObject {
        let url: URL
        let id: UUID
        weak var store: DocumentWindowPlacementStore?
        init(url: URL, id: UUID, store: DocumentWindowPlacementStore) {
            self.url = url
            self.id = id
            self.store = store
        }
    }

    private static let frameVersions = NSMapTable<NSWindow, NSUUID>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let initializedWindows = NSHashTable<NSWindow>.weakObjects()
    private static let preAttachSearchFrames = NSMapTable<NSWindow, NSValue>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let programmaticFrameWindows = NSHashTable<NSWindow>.weakObjects()
    private static let deferredSearchPlacements = NSMapTable<NSWindow, DeferredPlacementBinding>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// Discards any unconsumed deferred search placement owned by `window` when it closes (H6-22).
    static func clearDeferredSearchPlacement(for window: NSWindow) {
        guard let binding = deferredSearchPlacements.object(forKey: window) else { return }
        deferredSearchPlacements.removeObject(forKey: window)
        binding.store?.discard(for: binding.url, id: binding.id)
    }

    static func invalidatePendingFrameApplications(for window: NSWindow) {
        frameVersions.setObject(NSUUID(), forKey: window)
    }

    static func isProgrammaticFrameChange(for window: NSWindow) -> Bool {
        programmaticFrameWindows.contains(window)
    }
    static let minimumRestorableWindowSize = CGSize(width: 320, height: 200)
    private static let initialFrameReapplyDelays: [TimeInterval] = [0.20, 0.80]
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "WindowAccessor")

    struct FrameApplication: Equatable {
        let delay: TimeInterval
        let frame: CGRect
    }

    static func isFrameValidForRestore(_ frame: CGRect) -> Bool {
        guard !frame.isNull, !frame.isInfinite else { return false }

        return frame.origin.x.isFinite &&
            frame.origin.y.isFinite &&
            frame.width.isFinite &&
            frame.height.isFinite &&
            frame.width >= minimumRestorableWindowSize.width &&
            frame.height >= minimumRestorableWindowSize.height
    }

    static func isFrameRestorable(_ frame: CGRect, visibleFrames: [CGRect]) -> Bool {
        guard isFrameValidForRestore(frame) else { return false }
        guard !visibleFrames.isEmpty else { return true }

        return visibleFrames.contains { visibleFrame in
            let intersection = frame.intersection(visibleFrame)
            guard !intersection.isNull else { return false }

            return intersection.width >= minimumRestorableWindowSize.width &&
                intersection.height >= minimumRestorableWindowSize.height
        }
    }

    static func defaultDocumentFrame(currentFrame: CGRect, visibleFrame: CGRect) -> CGRect {
        let targetWidth = min(max(currentFrame.width, minimumRestorableWindowSize.width), visibleFrame.width)
        let targetHeight = max(minimumRestorableWindowSize.height, visibleFrame.height * 0.80)
        let x = visibleFrame.midX - (targetWidth / 2)
        let y = visibleFrame.minY + (visibleFrame.height * 0.05)

        return CGRect(x: x, y: y, width: targetWidth, height: targetHeight)
    }

    static func defaultFrameApplications(currentFrame: CGRect, targetFrame: CGRect, visibleFrame: CGRect) -> [FrameApplication] {
        frameApplications(
            currentFrame: currentFrame,
            targetFrame: targetFrame,
            visibleFrames: [visibleFrame]
        )
    }

    static func initialDocumentContentSize(savedFrame: CGRect?, visibleFrames: [CGRect] = currentVisibleFrames()) -> CGSize {
        guard let savedFrame, isFrameRestorable(savedFrame, visibleFrames: visibleFrames) else {
            return CGSize(width: 1_000, height: 800)
        }

        return contentSize(forWindowFrame: savedFrame)
    }

    static func contentSize(forWindowFrame frame: CGRect) -> CGSize {
        let contentRect = NSWindow.contentRect(
            forFrameRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable]
        )

        return contentRect.size
    }

    static func isInFullScreenContext(
        styleMask: NSWindow.StyleMask,
        tabbedWindowStyleMasks: [NSWindow.StyleMask]
    ) -> Bool {
        styleMask.contains(.fullScreen) ||
            tabbedWindowStyleMasks.contains { $0.contains(.fullScreen) }
    }

    private static func isInFullScreenContext(_ window: NSWindow) -> Bool {
        isInFullScreenContext(
            styleMask: window.styleMask,
            tabbedWindowStyleMasks: window.tabbedWindows?.map(\.styleMask) ?? []
        )
    }

    static func isInMultiTabGroup(tabbedWindowCount: Int) -> Bool {
        tabbedWindowCount > 1
    }

    private static func isInMultiTabGroup(_ window: NSWindow) -> Bool {
        isInMultiTabGroup(
            tabbedWindowCount: max(window.tabGroup?.windows.count ?? 0, window.tabbedWindows?.count ?? 0)
        )
    }

    private static func frameApplications(currentFrame: CGRect, targetFrame: CGRect, visibleFrames: [CGRect]) -> [FrameApplication] {
        guard isFrameRestorable(targetFrame, visibleFrames: visibleFrames) else { return [] }

        let immediateApplication = FrameApplication(delay: 0, frame: targetFrame)
        guard !framesApproximatelyEqual(currentFrame, targetFrame) else {
            return [immediateApplication]
        }

        return [
            immediateApplication
        ] + initialFrameReapplyDelays.map {
            FrameApplication(delay: $0, frame: targetFrame)
        }
    }

    func makeNSView(context: Context) -> WindowObservingView {
        let view = WindowObservingView()
        view.onWindowAttach = { window in
            onWindowAttached?(window)
            window.minSize = Self.minimumRestorableWindowSize
            let preAttachFrame = Self.takePreAttachSearchFrame(for: window)

            let startupPhase: Coordinator.StartupPhase
            if let fileURL, let frame = Self.applyPendingSearchPlacement(to: window, for: fileURL) {
                startupPhase = .restoring(targetFrame: frame)
            } else if let preAttachFrame, !Self.isInFullScreenContext(window) {
                Self.applyFrameApplications(to: window, targetFrame: preAttachFrame, visibleFrames: Self.currentVisibleFrames())
                startupPhase = .restoring(targetFrame: preAttachFrame)
            } else if Self.isInFullScreenContext(window) {
                startupPhase = .applyingDefault
                os_log("Skipping startup frame restore in full-screen context", log: Self.logger, type: .debug)
            } else if Self.isInMultiTabGroup(window) {
                startupPhase = .applyingDefault
                os_log("Skipping startup frame restore for window joining an existing tab group", log: Self.logger, type: .debug)
            } else if let savedFrame = AppearancePreference.shared.hostWindowFrame {
                let visibleFrames = Self.currentVisibleFrames()
                if Self.isFrameRestorable(savedFrame, visibleFrames: visibleFrames) {
                    startupPhase = .restoring(targetFrame: savedFrame)
                    Self.applyFrameApplications(to: window, targetFrame: savedFrame, visibleFrames: visibleFrames)
                } else {
                    AppearancePreference.shared.hostWindowFrame = nil
                    startupPhase = .applyingDefault
                    Self.applyDefaultFrame(to: window)
                }
            } else {
                startupPhase = .applyingDefault
                Self.applyDefaultFrame(to: window)
            }
            // Start observing changes
            context.coordinator.monitor(window: window, startupPhase: startupPhase)
        }
        return view
    }
    
    func updateNSView(_ nsView: WindowObservingView, context: Context) {
        if let fileURL, let window = nsView.window { Self.applyPendingSearchPlacement(to: window, for: fileURL) }
    }

    static func dismantleNSView(_ nsView: WindowObservingView, coordinator: Coordinator) {
        nsView.onWindowAttach = nil
        coordinator.stopMonitoring()
    }

    @discardableResult
    static func applyPendingSearchPlacement(
        to window: NSWindow,
        for url: URL,
        store: DocumentWindowPlacementStore = .shared,
        fullScreenContextProvider: ((NSWindow) -> Bool)? = nil,
        multiTabContextProvider: ((NSWindow) -> Bool)? = nil,
        screensProvider: (() -> [SearchWindowPlacement.Screen])? = nil
    ) -> CGRect? {
        let isFullScreen = fullScreenContextProvider ?? isInFullScreenContext
        let isMultiTab = multiTabContextProvider ?? isInMultiTabGroup
        // Do NOT consume or report `.restoring` when the target window cannot be moved
        // (full-screen or part of an existing multi-tab group, H5-17), but bind the pending
        // request ID to this window's lifecycle so closing it discards the stale placement (H6-22).
        guard !isFullScreen(window), !isMultiTab(window) else {
            if let pendingID = store.peekID(for: url) {
                deferredSearchPlacements.setObject(
                    DeferredPlacementBinding(url: url, id: pendingID, store: store),
                    forKey: window
                )
            }
            return nil
        }
        let screens = screensProvider?() ?? NSScreen.screens.compactMap { screen -> SearchWindowPlacement.Screen? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return .init(id: id.uint32Value, visibleFrame: screen.visibleFrame)
        }
        guard let placement = store.consume(for: url),
              let frame = placement.fittedFrame(screens: screens) else {
            deferredSearchPlacements.removeObject(forKey: window)
            return nil
        }
        deferredSearchPlacements.removeObject(forKey: window)
        if !initializedWindows.contains(window) { preAttachSearchFrames.setObject(NSValue(rect: frame), forKey: window) }
        applyFrameApplications(
            to: window,
            targetFrame: frame,
            visibleFrames: screens.map(\.visibleFrame),
            fullScreenContextProvider: isFullScreen,
            multiTabContextProvider: isMultiTab
        )
        return frame
    }

    static func takePreAttachSearchFrame(for window: NSWindow) -> CGRect? {
        initializedWindows.add(window)
        let frame = preAttachSearchFrames.object(forKey: window)?.rectValue
        preAttachSearchFrames.removeObject(forKey: window)
        return frame
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private static func applyDefaultFrame(to window: NSWindow) {
        guard !isInFullScreenContext(window) else { return }
        guard let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }

        let frame = defaultDocumentFrame(
            currentFrame: window.frame,
            visibleFrame: screen.visibleFrame
        )

        applyFrameApplications(to: window, targetFrame: frame, visibleFrames: [screen.visibleFrame])
    }

    static func applyFrameApplications(
        to window: NSWindow,
        targetFrame: CGRect,
        visibleFrames: [CGRect],
        fullScreenContextProvider: ((NSWindow) -> Bool)? = nil,
        multiTabContextProvider: ((NSWindow) -> Bool)? = nil
    ) {
        let isFullScreen = fullScreenContextProvider ?? isInFullScreenContext
        let isMultiTab = multiTabContextProvider ?? isInMultiTabGroup
        guard !isFullScreen(window), !isMultiTab(window) else { return }

        let applications = frameApplications(
            currentFrame: window.frame,
            targetFrame: targetFrame,
            visibleFrames: visibleFrames
        )
        let version = NSUUID()
        frameVersions.setObject(version, forKey: window)

        for application in applications {
            if application.delay == 0 {
                applyFrame(application.frame, to: window)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + application.delay) { [weak window] in
                    guard let window else { return }
                    guard frameVersions.object(forKey: window) == version else { return }
                    guard !window.inLiveResize else { return }
                    guard !isFullScreen(window) else {
                        os_log("Cancelled delayed frame restore after window entered full-screen context", log: logger, type: .debug)
                        return
                    }
                    guard !isMultiTab(window) else {
                        os_log("Cancelled delayed frame restore after window joined a multi-tab group", log: logger, type: .debug)
                        return
                    }
                    guard !framesApproximatelyEqual(window.frame, application.frame) else { return }
                    applyFrame(application.frame, to: window)
                }
            }
        }
    }

    private static func applyFrame(_ frame: CGRect, to window: NSWindow) {
        guard !isInFullScreenContext(window) else { return }
        guard !framesApproximatelyEqual(window.frame, frame) else { return }
        programmaticFrameWindows.add(window)
        defer { programmaticFrameWindows.remove(window) }
        window.setFrame(frame, display: true)
    }

    static func screenIdentifier(for screen: NSScreen?) -> UInt32? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Returns a frame that preserves the pre-move size when AppKit changes it
    /// while crossing displays with different backing scales or visible areas.
    /// The origin comes from the current drag position; only the size is restored.
    static func framePreservingSizeAcrossScreens(
        currentFrame: CGRect,
        frameBeforeMove: CGRect?,
        previousScreenID: UInt32?,
        currentScreenID: UInt32?,
        isLiveResize: Bool,
        isFullScreen: Bool
    ) -> CGRect? {
        guard !isLiveResize, !isFullScreen,
              let frameBeforeMove,
              let previousScreenID, let currentScreenID,
              previousScreenID != currentScreenID,
              isFrameValidForRestore(frameBeforeMove),
              !framesApproximatelyEqual(currentFrame, frameBeforeMove),
              abs(currentFrame.width - frameBeforeMove.width) >= 0.5 ||
              abs(currentFrame.height - frameBeforeMove.height) >= 0.5 else { return nil }
        return CGRect(origin: currentFrame.origin, size: frameBeforeMove.size)
    }

    static func shouldSaveFrame(for window: NSWindow, isFullScreenTransitionInProgress: Bool = false) -> Bool {
        guard !isFullScreenTransitionInProgress, !isInFullScreenContext(window) else { return false }
        return window.title.hasSuffix(".md") || window.representedURL != nil
    }

    private static func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.5 &&
            abs(lhs.origin.y - rhs.origin.y) < 0.5 &&
            abs(lhs.width - rhs.width) < 0.5 &&
            abs(lhs.height - rhs.height) < 0.5
    }

    private static func currentVisibleFrames() -> [CGRect] {
        NSScreen.screens.map(\.visibleFrame)
    }
    
    /// Custom NSView that reliably detects when it's added to a window.
    class WindowObservingView: NSView {
        var onWindowAttach: ((NSWindow) -> Void)?
        private var didAttach = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !didAttach, let window = self.window else { return }
            didAttach = true
            onWindowAttach?(window)
        }
    }
    
    class Coordinator: NSObject {
        enum StartupPhase {
            case restoring(targetFrame: CGRect)
            case applyingDefault
            case settled
        }

        weak var window: NSWindow?
        var observers: [NSObjectProtocol] = []
        private var startupPhase: StartupPhase = .settled
        private var isFullScreenTransitionInProgress = false
        private var lastScreenID: UInt32?
        private var frameBeforeScreenMove: CGRect?
        private var screenBeforeMoveID: UInt32?
        private var isRestoringCrossScreenSize = false
        
        deinit {
            stopMonitoring()
        }

        func stopMonitoring() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            if let window {
                WindowAccessor.clearDeferredSearchPlacement(for: window)
            }
            window = nil
        }
        
        func monitor(window: NSWindow, startupPhase: StartupPhase) {
            stopMonitoring()
            self.window = window
            self.startupPhase = startupPhase
            self.lastScreenID = WindowAccessor.screenIdentifier(for: window.screen)
            
            let center = NotificationCenter.default
            
            observers.append(center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    WindowAccessor.invalidatePendingFrameApplications(for: window)
                    self.startupPhase = .settled
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.startupPhase = .settled
                    self?.saveFrame()
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveFrame() }
            })

            observers.append(center.addObserver(forName: NSWindow.willMoveNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    if !WindowAccessor.isProgrammaticFrameChange(for: window) && !self.isRestoringCrossScreenSize {
                        WindowAccessor.invalidatePendingFrameApplications(for: window)
                        self.startupPhase = .settled
                    }
                    guard !window.inLiveResize, !WindowAccessor.isInFullScreenContext(window) else { return }
                    self.frameBeforeScreenMove = window.frame
                    self.screenBeforeMoveID = self.lastScreenID ?? WindowAccessor.screenIdentifier(for: window.screen)
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let window else { return }
                    self?.handleWindowMove(window)
                }
            })

            observers.append(center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isFullScreenTransitionInProgress = true }
            })

            observers.append(center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isFullScreenTransitionInProgress = false }
            })

            observers.append(center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isFullScreenTransitionInProgress = true }
            })

            observers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isFullScreenTransitionInProgress = false
                    self?.saveFrame()
                }
            })

            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopMonitoring() }
            })

            settleStartupPersistenceGate(after: 1.0)
        }

        @MainActor
        private func handleWindowMove(_ window: NSWindow) {
            let currentScreenID = WindowAccessor.screenIdentifier(for: window.screen)
            let previousScreenID = screenBeforeMoveID ?? lastScreenID
            if let restored = WindowAccessor.framePreservingSizeAcrossScreens(
                currentFrame: window.frame,
                frameBeforeMove: frameBeforeScreenMove,
                previousScreenID: previousScreenID,
                currentScreenID: currentScreenID,
                isLiveResize: window.inLiveResize,
                isFullScreen: WindowAccessor.isInFullScreenContext(window)
            ) {
                isRestoringCrossScreenSize = true
                window.setFrame(restored, display: true)
                isRestoringCrossScreenSize = false
                os_log("Preserved window size across screen change: %.0fx%.0f", log: WindowAccessor.logger, type: .debug, restored.width, restored.height)
            }
            lastScreenID = currentScreenID
            frameBeforeScreenMove = nil
            screenBeforeMoveID = nil
            saveFrame()
        }

        private func settleStartupPersistenceGate(after delay: TimeInterval) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.startupPhase = .settled }
            }
        }
        
        @MainActor
        private func saveFrame() {
            guard let window = window else { return }
            guard !isRestoringCrossScreenSize,
                  WindowAccessor.shouldSaveFrame(
                for: window,
                isFullScreenTransitionInProgress: isFullScreenTransitionInProgress
            ) else { return }
            guard WindowAccessor.isFrameValidForRestore(window.frame) else { return }
            guard shouldPersistCurrentFrame(window.frame) else { return }
            AppearancePreference.shared.hostWindowFrame = window.frame
        }

        private func shouldPersistCurrentFrame(_ frame: CGRect) -> Bool {
            switch startupPhase {
            case .settled:
                return true
            case .applyingDefault:
                return false
            case .restoring(let targetFrame):
                return WindowAccessor.framesApproximatelyEqual(frame, targetFrame)
            }
        }
    }
}
