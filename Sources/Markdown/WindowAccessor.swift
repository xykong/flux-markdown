import SwiftUI
import AppKit
import os.log

struct WindowAccessor: NSViewRepresentable {
    var fileURL: URL? = nil
    var onWindowAttached: ((NSWindow) -> Void)? = nil
    private final class DeferredPlacementBinding: NSObject {
        let url: URL
        let canonicalPath: String?
        let id: UUID
        let ownerID: UUID?
        weak var store: DocumentWindowPlacementStore?
        init(url: URL, canonicalPath: String?, id: UUID, ownerID: UUID?, store: DocumentWindowPlacementStore) {
            self.url = url
            self.canonicalPath = canonicalPath
            self.id = id
            self.ownerID = ownerID
            self.store = store
        }
    }

    private static let frameVersions = NSMapTable<NSWindow, NSUUID>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let initializedWindows = NSHashTable<NSWindow>.weakObjects()
    private static let preAttachSearchFrames = NSMapTable<NSWindow, NSValue>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let programmaticFrameWindows = NSHashTable<NSWindow>.weakObjects()
    private static let deferredSearchPlacements = NSMapTable<NSWindow, DeferredPlacementBinding>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// Discards any unconsumed deferred search placement owned by `window` when it closes or changes document.
    /// When `expectedOwnerID` is supplied, only discards if the current deferred binding belongs to that
    /// attachment so a retiring coordinator on a reused window never deletes a newer tab's placement (H6-22, H9-06, H17-25).
    static func clearDeferredSearchPlacement(for window: NSWindow, matchingOwner expectedOwnerID: UUID? = nil) {
        guard let binding = deferredSearchPlacements.object(forKey: window) else { return }
        if let expectedOwnerID, binding.ownerID != expectedOwnerID {
            return
        }
        deferredSearchPlacements.removeObject(forKey: window)
        // H30-10: Discard strictly by stable placement ID with ZERO synchronous symlink resolution
        // on the main thread when closing/reusing a window while other placements remain pending.
        binding.store?.discard(id: binding.id)
    }

    /// Transfers ownership of an unowned deferred binding (or one matching the coordinator's URL)
    /// to `ownerID` when a coordinator begins monitoring `window` (H17-25).
    static func adoptDeferredSearchPlacementOwner(_ ownerID: UUID, for window: NSWindow, fileURL: URL? = nil) {
        guard let existing = deferredSearchPlacements.object(forKey: window),
              let store = existing.store else { return }
        if existing.ownerID == nil || (fileURL != nil && existing.url.standardizedFileURL == fileURL?.standardizedFileURL) {
            deferredSearchPlacements.setObject(
                DeferredPlacementBinding(
                    url: existing.url,
                    canonicalPath: existing.canonicalPath,
                    id: existing.id,
                    ownerID: ownerID,
                    store: store
                ),
                forKey: window
            )
        }
    }

    private final class UserInteractionStateBox: NSObject {
        var interactionGeneration: UInt64 = 0
        var retiredSequenceByStore: [ObjectIdentifier: UInt64] = [:]
    }

    private static let userInteractionStates = NSMapTable<NSWindow, UserInteractionStateBox>.weakToStrongObjects()
    /// Test hook to delay or override canonical symlink resolution in `scheduleAsyncPlacementLookupIfNeeded` (H20-15).
    static var canonicalPathResolverForTesting: ((URL) -> String)?

    private static func userInteractionState(for window: NSWindow) -> UserInteractionStateBox {
        if let existing = userInteractionStates.object(forKey: window) {
            return existing
        }
        let box = UserInteractionStateBox()
        userInteractionStates.setObject(box, forKey: window)
        return box
    }

    /// Records a manual move/resize on `window`, immediately retiring any in-flight canonical
    /// placement lookup AND any older pending placement in `store` (and `.shared`) across all
    /// consumers (including `MarkdownWebView`'s render-completion path), while allowing newer
    /// post-interaction placements to apply normally (H20-15).
    static func recordUserPlacementInteraction(
        for window: NSWindow,
        stores: [DocumentWindowPlacementStore] = [.shared]
    ) {
        invalidatePendingFrameApplications(for: window)
        // H29-19 & H-11: Advance `interactionGeneration` and `retiredSequenceByStore` without
        // invalidating `pendingCanonicalResolveGenByWindow`, so an in-flight canonical lookup for
        // the SAME alias still completes its cache update and discards pre-interaction stale
        // placements, while a newer authoritative direct `canonicalPath` (which DOES bump
        // `pendingCanonicalResolveGenByWindow`) prevents an older lookup from touching the cache.
        let box = userInteractionState(for: window)
        box.interactionGeneration &+= 1
        // Allocate on the shared arrival clock so an in-flight URL request received BEFORE this
        // manual move/resize is still retired even if its canonical lookup finishes later (H25-23).
        let interactionSeq = DocumentPositionStore.nextArrivalSequence()
        var seen: Set<ObjectIdentifier> = []
        for store in stores + [.shared] {
            let sid = ObjectIdentifier(store)
            guard seen.insert(sid).inserted else { continue }
            let seq = max(interactionSeq, store.currentSequence)
            box.retiredSequenceByStore[sid] = max(box.retiredSequenceByStore[sid] ?? 0, seq)
        }
        if let deferred = deferredSearchPlacements.object(forKey: window),
           let deferredStore = deferred.store {
            let sid = ObjectIdentifier(deferredStore)
            let seq = max(interactionSeq, deferredStore.currentSequence)
            box.retiredSequenceByStore[sid] = max(box.retiredSequenceByStore[sid] ?? 0, seq)
            deferredSearchPlacements.removeObject(forKey: window)
            deferredStore.discard(
                for: deferred.url,
                id: deferred.id,
                canonicalPath: deferred.canonicalPath,
                allowBlockingResolve: false
            )
        }
    }

    private static func retiredPlacementSequence(for window: NSWindow, store: DocumentWindowPlacementStore) -> UInt64 {
        userInteractionStates.object(forKey: window)?.retiredSequenceByStore[ObjectIdentifier(store)] ?? 0
    }

    static func invalidatePendingFrameApplications(for window: NSWindow, matchingVersion expectedVersion: NSUUID? = nil) {
        if let expectedVersion {
            guard frameVersions.object(forKey: window) == expectedVersion else { return }
        }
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

    private static let canonicalPathResolutionQueue = DispatchQueue(label: "com.xykong.Markdown.WindowAccessor.CanonicalPath", qos: .userInitiated)
    private static let cachedCanonicalPathByWindow = NSMapTable<NSWindow, CachedCanonicalPathBox>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let pendingCanonicalResolveGenByWindow = NSMapTable<NSWindow, NSNumber>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    /// F-11: Synchronized in-flight canonical lookup state per window so repeated SwiftUI view
    /// updates for the same `(attachmentEpoch, standardizedPath)` coalesce onto ONE queued
    /// lookup, and superseded/detached work cancels BEFORE entering the blocking symlink resolver.
    private static let canonicalLookupLock = NSLock()
    private static var activeCanonicalLookupByWindowID: [ObjectIdentifier: InFlightCanonicalLookup] = [:]
    private final class InFlightCanonicalLookup {
        let windowID: ObjectIdentifier
        let attachmentEpoch: UInt64
        let standardizedPath: String
        let generation: UInt64
        var cancelled: Bool = false
        var completions: [(CGRect?) -> Void] = []
        init(windowID: ObjectIdentifier, attachmentEpoch: UInt64, standardizedPath: String, generation: UInt64) {
            self.windowID = windowID
            self.attachmentEpoch = attachmentEpoch
            self.standardizedPath = standardizedPath
            self.generation = generation
        }
    }

    internal static func cancelInFlightCanonicalLookup(for window: NSWindow) {
        let key = ObjectIdentifier(window)
        canonicalLookupLock.lock()
        let removed = activeCanonicalLookupByWindowID.removeValue(forKey: key)
        removed?.cancelled = true
        let pendingCompletions = removed?.completions ?? []
        removed?.completions.removeAll()
        canonicalLookupLock.unlock()
        if !pendingCompletions.isEmpty {
            DispatchQueue.main.async {
                for cb in pendingCompletions { cb(nil) }
            }
        }
    }

    private final class CachedCanonicalPathBox: NSObject {
        let standardizedPath: String
        let canonicalPath: String
        init(standardizedPath: String, canonicalPath: String) {
            self.standardizedPath = standardizedPath
            self.canonicalPath = canonicalPath
        }
    }

    private static func cachedCanonicalPath(for window: NSWindow, url: URL) -> String? {
        guard let box = cachedCanonicalPathByWindow.object(forKey: window),
              box.standardizedPath == url.standardizedFileURL.path else { return nil }
        return box.canonicalPath
    }

    internal static func cachedCanonicalPathForTesting(for window: NSWindow, url: URL) -> String? {
        cachedCanonicalPath(for: window, url: url)
    }

    internal static func deferredSearchPlacementCanonicalPathForTesting(for window: NSWindow) -> String? {
        deferredSearchPlacements.object(forKey: window)?.canonicalPath
    }

    internal static func scheduleAsyncPlacementLookupIfNeeded(
        for window: NSWindow,
        url: URL,
        coordinator: Coordinator,
        store: DocumentWindowPlacementStore = .shared,
        screensProvider: (() -> [SearchWindowPlacement.Screen])? = nil,
        completion: ((CGRect?) -> Void)? = nil
    ) {
        guard store.hasPendingPlacements else {
            completion?(nil)
            return
        }
        guard cachedCanonicalPath(for: window, url: url) == nil else {
            completion?(nil)
            return
        }
        let windowID = ObjectIdentifier(window)
        let capturedAttachmentEpoch = coordinator.attachmentEpoch
        let stdPath = url.standardizedFileURL.path

        // F-11: Coalesce duplicate lookups for the same window attachment and standardized URL
        // instead of queuing redundant blocking symlink resolutions and bumping the generation!
        canonicalLookupLock.lock()
        if let existing = activeCanonicalLookupByWindowID[windowID],
           !existing.cancelled,
           existing.attachmentEpoch == capturedAttachmentEpoch,
           existing.standardizedPath == stdPath {
            if let completion {
                existing.completions.append(completion)
            }
            canonicalLookupLock.unlock()
            return
        }
        let superseded = activeCanonicalLookupByWindowID.removeValue(forKey: windowID)
        superseded?.cancelled = true
        let supersededCompletions = superseded?.completions ?? []
        superseded?.completions.removeAll()

        let nextGen = (pendingCanonicalResolveGenByWindow.object(forKey: window)?.uint64Value ?? 0) &+ 1
        pendingCanonicalResolveGenByWindow.setObject(NSNumber(value: nextGen), forKey: window)
        let token = InFlightCanonicalLookup(
            windowID: windowID,
            attachmentEpoch: capturedAttachmentEpoch,
            standardizedPath: stdPath,
            generation: nextGen
        )
        if let completion {
            token.completions.append(completion)
        }
        activeCanonicalLookupByWindowID[windowID] = token
        canonicalLookupLock.unlock()

        if !supersededCompletions.isEmpty {
            for cb in supersededCompletions { cb(nil) }
        }

        let capturedInteractionGen = userInteractionStates.object(forKey: window)?.interactionGeneration ?? 0
        let resolver = canonicalPathResolverForTesting ?? { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        canonicalPathResolutionQueue.async { [weak window, weak coordinator] in
            // F-11: Skip obsolete/cancelled/detached lookups BEFORE invoking the blocking
            // canonical path resolver so stale updates never stall other windows behind them!
            let shouldSkipBeforeResolve: Bool = {
                canonicalLookupLock.lock()
                defer { canonicalLookupLock.unlock() }
                if token.cancelled || activeCanonicalLookupByWindowID[windowID] !== token {
                    return true
                }
                return false
            }()
            if shouldSkipBeforeResolve || window == nil || coordinator == nil {
                let drained: [(CGRect?) -> Void] = {
                    canonicalLookupLock.lock()
                    defer { canonicalLookupLock.unlock() }
                    if activeCanonicalLookupByWindowID[windowID] === token {
                        activeCanonicalLookupByWindowID.removeValue(forKey: windowID)
                    }
                    let cbs = token.completions
                    token.completions.removeAll()
                    return cbs
                }()
                if !drained.isEmpty {
                    DispatchQueue.main.async {
                        for cb in drained { cb(nil) }
                    }
                }
                return
            }
            let resolved = resolver(url)
            DispatchQueue.main.async {
                let drainedCompletions: [(CGRect?) -> Void] = {
                    canonicalLookupLock.lock()
                    defer { canonicalLookupLock.unlock() }
                    if activeCanonicalLookupByWindowID[windowID] === token {
                        activeCanonicalLookupByWindowID.removeValue(forKey: windowID)
                    }
                    let cbs = token.completions
                    token.completions.removeAll()
                    return cbs
                }()
                func finishAll(_ rect: CGRect?) {
                    for cb in drainedCompletions { cb(rect) }
                }
                // H22-09, H29-19 & H-11: Check attachment, URL identity, AND resolver generation
                // BEFORE touching the canonical cache or any deferred binding so a delayed lookup
                // for A can never overwrite an authoritative newer target B or discard B's deferred
                // placement; when the token IS still current, preserve sequence-based manual-move handling.
                guard !token.cancelled,
                      let window, let coordinator,
                      coordinator.window === window,
                      coordinator.attachmentEpoch == capturedAttachmentEpoch,
                      coordinator.currentFileURL == url else {
                    finishAll(nil)
                    return
                }
                guard pendingCanonicalResolveGenByWindow.object(forKey: window)?.uint64Value == nextGen else {
                    finishAll(nil)
                    return
                }
                cachedCanonicalPathByWindow.setObject(
                    CachedCanonicalPathBox(standardizedPath: stdPath, canonicalPath: resolved),
                    forKey: window
                )
                let currentInteractionGen = userInteractionStates.object(forKey: window)?.interactionGeneration ?? 0
                if currentInteractionGen != capturedInteractionGen {
                    let retiredSeq = Self.retiredPlacementSequence(for: window, store: store)
                    if let peeked = store.peekEntry(for: url, canonicalPath: resolved, allowBlockingResolve: false),
                       peeked.sequence <= retiredSeq {
                        store.discard(for: url, id: peeked.id, canonicalPath: resolved, allowBlockingResolve: false)
                    }
                    finishAll(nil)
                    return
                }
                let applied = Self.applyPendingSearchPlacement(
                    to: window,
                    for: url,
                    canonicalPath: resolved,
                    store: store,
                    ownerID: coordinator.attachmentID,
                    screensProvider: screensProvider
                )
                if applied != nil {
                    coordinator.adoptOwnedFrameVersion(Self.frameVersions.object(forKey: window))
                }
                finishAll(applied)
            }
        }
    }

    func makeNSView(context: Context) -> WindowObservingView {
        let view = WindowObservingView()
        let coordinator = context.coordinator
        coordinator.currentFileURL = fileURL
        coordinator.onWindowAttachedCallback = onWindowAttached
        view.onWindowDetach = { [weak coordinator] in
            coordinator?.stopMonitoring()
        }
        view.onWindowAttach = { [weak coordinator] window in
            guard let coordinator else { return }
            let latestURL = coordinator.currentFileURL
            coordinator.onWindowAttachedCallback?(window)
            window.minSize = Self.minimumRestorableWindowSize
            let preAttachFrame = Self.takePreAttachSearchFrame(for: window)

            let startupPhase: Coordinator.StartupPhase
            var awaitingLocalFrameHydration = false
            let cachedCanon = latestURL.flatMap { Self.cachedCanonicalPath(for: window, url: $0) }
            if let latestURL, let frame = Self.applyPendingSearchPlacement(to: window, for: latestURL, canonicalPath: cachedCanon, allowBlockingSymlinkResolution: false, ownerID: coordinator.attachmentID) {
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
                awaitingLocalFrameHydration = !AppearancePreference.shared.hasHydratedLocalPreferences
                startupPhase = .applyingDefault
                Self.applyDefaultFrame(to: window)
            }
            // Capture the active frame version owned by this attachment so close/dismantle cancels
            // only this coordinator's delayed reapplications without breaking a newer owner (H11-34).
            let attachedFrameVersion = Self.frameVersions.object(forKey: window)
            coordinator.monitor(
                window: window,
                startupPhase: startupPhase,
                ownedFrameVersion: attachedFrameVersion,
                awaitingLocalFrameHydration: awaitingLocalFrameHydration
            )
            if let latestURL, cachedCanon == nil {
                Self.scheduleAsyncPlacementLookupIfNeeded(for: window, url: latestURL, coordinator: coordinator)
            }
        }
        return view
    }
    
    func updateNSView(_ nsView: WindowObservingView, context: Context) {
        let previousURL = context.coordinator.currentFileURL
        context.coordinator.currentFileURL = fileURL
        context.coordinator.onWindowAttachedCallback = onWindowAttached
        if let window = nsView.window {
            if context.coordinator.window !== window {
                nsView.rebindToCurrentWindowIfNeeded()
                return
            }
            if previousURL != fileURL,
               let binding = Self.deferredSearchPlacements.object(forKey: window),
               binding.url != fileURL {
                Self.clearDeferredSearchPlacement(for: window, matchingOwner: context.coordinator.attachmentID)
            }
            if previousURL != fileURL {
                Self.cancelInFlightCanonicalLookup(for: window)
                Self.cachedCanonicalPathByWindow.removeObject(forKey: window)
            }
            if let fileURL {
                let cachedCanon = Self.cachedCanonicalPath(for: window, url: fileURL)
                if Self.applyPendingSearchPlacement(to: window, for: fileURL, canonicalPath: cachedCanon, allowBlockingSymlinkResolution: false, ownerID: context.coordinator.attachmentID) != nil {
                    context.coordinator.adoptOwnedFrameVersion(Self.frameVersions.object(forKey: window))
                } else if cachedCanon == nil {
                    Self.scheduleAsyncPlacementLookupIfNeeded(for: window, url: fileURL, coordinator: context.coordinator)
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: WindowObservingView, coordinator: Coordinator) {
        nsView.onWindowAttach = nil
        nsView.onWindowDetach = nil
        coordinator.stopMonitoring()
    }

    @discardableResult
    static func applyPendingSearchPlacement(
        to window: NSWindow,
        for url: URL,
        canonicalPath: String? = nil,
        store: DocumentWindowPlacementStore = .shared,
        allowBlockingSymlinkResolution: Bool = false,
        ownerID: UUID? = nil,
        fullScreenContextProvider: ((NSWindow) -> Bool)? = nil,
        multiTabContextProvider: ((NSWindow) -> Bool)? = nil,
        screensProvider: (() -> [SearchWindowPlacement.Screen])? = nil
    ) -> CGRect? {
        if let canonicalPath {
            // H-11 & F-11: Invalidate any older in-flight async canonical lookup token for this window
            // when an authoritative canonical path arrives directly, so a delayed earlier lookup
            // skips blocking resolution and never reverts the cache or discards a newer placement.
            Self.cancelInFlightCanonicalLookup(for: window)
            let nextGen = (pendingCanonicalResolveGenByWindow.object(forKey: window)?.uint64Value ?? 0) &+ 1
            pendingCanonicalResolveGenByWindow.setObject(NSNumber(value: nextGen), forKey: window)
            cachedCanonicalPathByWindow.setObject(
                CachedCanonicalPathBox(standardizedPath: url.standardizedFileURL.path, canonicalPath: canonicalPath),
                forKey: window
            )
        }
        let effectiveCanonical = canonicalPath ?? cachedCanonicalPath(for: window, url: url)
        // If this window previously held a deferred placement for a DIFFERENT document (e.g. rename A -> B),
        // discard A's (URL, ID) conditionally from the global store before dropping or replacing it (H9-06).
        if let existingBinding = deferredSearchPlacements.object(forKey: window) {
            let sameTarget: Bool
            if let existingCanon = existingBinding.canonicalPath, let effectiveCanonical {
                sameTarget = (existingCanon == effectiveCanonical)
            } else {
                sameTarget = (existingBinding.url.standardizedFileURL == url.standardizedFileURL)
            }
            if !sameTarget {
                deferredSearchPlacements.removeObject(forKey: window)
                existingBinding.store?.discard(
                    for: existingBinding.url,
                    id: existingBinding.id,
                    canonicalPath: existingBinding.canonicalPath,
                    allowBlockingResolve: allowBlockingSymlinkResolution
                )
            }
        }
        // Fast O(1) path: avoid any filesystem symlink resolution on the UI thread when no placement is queued (H9-14, H12-23).
        guard store.hasPendingPlacements else {
            clearDeferredSearchPlacement(for: window, matchingOwner: ownerID)
            return nil
        }
        let isFullScreen = fullScreenContextProvider ?? isInFullScreenContext
        let isMultiTab = multiTabContextProvider ?? isInMultiTabGroup
        // Do NOT consume or report `.restoring` when the target window cannot be moved
        // (full-screen or part of an existing multi-tab group, H5-17), but bind the pending
        // request ID to this window's lifecycle and owner attachment so closing or switching
        // documents discards only this coordinator's placement (H6-22, H9-06, H17-25).
        guard !isFullScreen(window), !isMultiTab(window) else {
            if let pendingID = store.peekID(for: url, canonicalPath: effectiveCanonical, allowBlockingResolve: allowBlockingSymlinkResolution) {
                let effectiveOwnerID = ownerID ?? deferredSearchPlacements.object(forKey: window)?.ownerID
                deferredSearchPlacements.setObject(
                    DeferredPlacementBinding(
                        url: url,
                        canonicalPath: effectiveCanonical,
                        id: pendingID,
                        ownerID: effectiveOwnerID,
                        store: store
                    ),
                    forKey: window
                )
            } else {
                clearDeferredSearchPlacement(for: window, matchingOwner: ownerID)
            }
            return nil
        }
        let screens = screensProvider?() ?? NSScreen.screens.compactMap { screen -> SearchWindowPlacement.Screen? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return .init(id: id.uint32Value, visibleFrame: screen.visibleFrame)
        }
        // Retire any stale placement queued BEFORE the user manually moved or resized this window
        // across ALL consumers (async lookup AND MarkdownWebView render-completion path) (H20-15).
        let retiredSeq = retiredPlacementSequence(for: window, store: store)
        if retiredSeq > 0,
           let peeked = store.peekEntry(for: url, canonicalPath: effectiveCanonical, allowBlockingResolve: allowBlockingSymlinkResolution),
           peeked.sequence <= retiredSeq {
            store.discard(for: url, id: peeked.id, canonicalPath: effectiveCanonical, allowBlockingResolve: allowBlockingSymlinkResolution)
            clearDeferredSearchPlacement(for: window, matchingOwner: ownerID)
            return nil
        }
        guard let placement = store.consume(for: url, canonicalPath: effectiveCanonical, allowBlockingResolve: allowBlockingSymlinkResolution),
              let frame = placement.fittedFrame(screens: screens) else {
            clearDeferredSearchPlacement(for: window, matchingOwner: ownerID)
            return nil
        }
        deferredSearchPlacements.removeObject(forKey: window)
        if !initializedWindows.contains(window) { preAttachSearchFrames.setObject(NSValue(rect: frame), forKey: window) }
        recordExplicitPlacementApplied(for: window)
        applyFrameApplications(
            to: window,
            targetFrame: frame,
            visibleFrames: screens.map(\.visibleFrame),
            fullScreenContextProvider: isFullScreen,
            multiTabContextProvider: isMultiTab
        )
        return frame
    }

    private static let explicitPlacementVersions = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()

    private static func currentExplicitPlacementVersion(for window: NSWindow) -> UInt64 {
        explicitPlacementVersions.object(forKey: window)?.uint64Value ?? 0
    }

    private static func recordExplicitPlacementApplied(for window: NSWindow) {
        let next = currentExplicitPlacementVersion(for: window) &+ 1
        explicitPlacementVersions.setObject(NSNumber(value: next), forKey: window)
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

    /// Optional test scheduler replacing `DispatchQueue.main.asyncAfter` in `applyFrameApplications`
    /// so delayed 0.20s / 0.80s frame applications and newer-owner preservation can be driven deterministically (B12-50).
    static var delayedFrameSchedulerForTesting: ((TimeInterval, @escaping () -> Void) -> Void)?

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
                let work: () -> Void = { [weak window] in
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
                if let scheduler = delayedFrameSchedulerForTesting {
                    scheduler(application.delay, work)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + application.delay, execute: work)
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
    
    /// Custom NSView that tracks window detachment and reparenting across windows (H22-10).
    class WindowObservingView: NSView {
        var onWindowAttach: ((NSWindow) -> Void)?
        var onWindowDetach: (() -> Void)?
        private weak var attachedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebindToCurrentWindowIfNeeded()
        }

        func rebindToCurrentWindowIfNeeded() {
            let current = self.window
            if current === attachedWindow { return }
            if attachedWindow != nil {
                attachedWindow = nil
                onWindowDetach?()
            }
            if let current {
                attachedWindow = current
                onWindowAttach?(current)
            }
        }
    }
    
    static var startupPersistenceSettlementDelayForTesting: TimeInterval?
    /// Test hook intercepting persisted window frames so XCTests never mutate live `UserDefaults.standard` (R40 F-12).
    static var framePersistenceHandlerForTesting: ((CGRect) -> Void)?

    class Coordinator: NSObject {
        enum StartupPhase {
            case restoring(targetFrame: CGRect)
            case applyingDefault
            case settled
        }

        let attachmentID = UUID()
        /// Monotonic attachment epoch incremented on every monitor bind and stop so pending
        /// off-main canonical lookups can never mutate a detached or replaced window (H22-09).
        private(set) var attachmentEpoch: UInt64 = 0
        weak var window: NSWindow?
        var currentFileURL: URL?
        var onWindowAttachedCallback: ((NSWindow) -> Void)?
        var observers: [NSObjectProtocol] = []
        private var pendingSettlementWorkItem: DispatchWorkItem?
        private var ownedFrameVersion: NSUUID?
        private var startupPhase: StartupPhase = .settled
        internal var isStartupSettledForTesting: Bool {
            if case .settled = startupPhase { return true }
            return false
        }
        private var isFullScreenTransitionInProgress = false
        internal var isFullScreenTransitionInProgressForTesting: Bool { isFullScreenTransitionInProgress }
        private var lastScreenID: UInt32?
        private var frameBeforeScreenMove: CGRect?
        private var screenBeforeMoveID: UInt32?
        private var isRestoringCrossScreenSize = false
        /// R57 F-02: Tracks whether this window fell back to the default frame before deferred
        /// local `UserDefaults` hydration completed, and whether the user manually moved/resized it.
        private var awaitingLocalFrameHydration = false
        private var explicitPlacementVersionAtAttach: UInt64 = 0
        private var didUserAdjustFrame = false
        private var observedPreferences: AppearancePreference = .shared
        
        deinit {
            stopMonitoring()
        }

        func adoptOwnedFrameVersion(_ version: NSUUID?) {
            ownedFrameVersion = version
            awaitingLocalFrameHydration = false
        }

        func stopMonitoring() {
            attachmentEpoch &+= 1
            pendingSettlementWorkItem?.cancel()
            pendingSettlementWorkItem = nil
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            if let window {
                WindowAccessor.cancelInFlightCanonicalLookup(for: window)
                WindowAccessor.clearDeferredSearchPlacement(for: window, matchingOwner: attachmentID)
                // Cancel delayed frame reapplications owned by this coordinator on close/dismantle
                // without invalidating a newer coordinator's placement on a reused window (H11-34).
                if let version = ownedFrameVersion {
                    WindowAccessor.invalidatePendingFrameApplications(for: window, matchingVersion: version)
                }
            }
            ownedFrameVersion = nil
            // H29-21: Reset all per-window full-screen transition and cross-screen move state
            // when detaching from a window so reparenting mid-transition never leaves frame
            // persistence disabled in the replacement window!
            isFullScreenTransitionInProgress = false
            lastScreenID = nil
            frameBeforeScreenMove = nil
            screenBeforeMoveID = nil
            isRestoringCrossScreenSize = false
            awaitingLocalFrameHydration = false
            didUserAdjustFrame = false
            window = nil
        }

        /// R57 F-02: Re-applies the hydrated `hostWindowFrame` once after deferred local preference
        /// hydration completes, strictly guarding against overwriting any user interaction, full-screen,
        /// multi-tab, or search-placement frame.
        @discardableResult
        func applyHydratedHostWindowFrameIfEligible(
            preferences: AppearancePreference? = nil,
            visibleFramesProvider: (() -> [CGRect])? = nil
        ) -> Bool {
            let prefs = preferences ?? observedPreferences
            guard awaitingLocalFrameHydration,
                  !didUserAdjustFrame,
                  let window,
                  !window.inLiveResize,
                  !WindowAccessor.isInFullScreenContext(window),
                  !WindowAccessor.isInMultiTabGroup(window),
                  WindowAccessor.deferredSearchPlacements.object(forKey: window) == nil,
                  WindowAccessor.currentExplicitPlacementVersion(for: window) == explicitPlacementVersionAtAttach,
                  WindowAccessor.retiredPlacementSequence(for: window, store: .shared) == 0 else {
                awaitingLocalFrameHydration = false
                return false
            }
            awaitingLocalFrameHydration = false
            guard let savedFrame = prefs.hostWindowFrame else { return false }
            let visibleFrames = visibleFramesProvider?() ?? WindowAccessor.currentVisibleFrames()
            guard WindowAccessor.isFrameRestorable(savedFrame, visibleFrames: visibleFrames) else {
                prefs.hostWindowFrame = nil
                return false
            }
            WindowAccessor.applyFrameApplications(to: window, targetFrame: savedFrame, visibleFrames: visibleFrames)
            adoptOwnedFrameVersion(WindowAccessor.frameVersions.object(forKey: window))
            startupPhase = .restoring(targetFrame: savedFrame)
            let settleDelay = WindowAccessor.startupPersistenceSettlementDelayForTesting ?? 1.0
            settleStartupPersistenceGate(after: settleDelay, for: window, epoch: attachmentEpoch)
            return true
        }
        
        func monitor(
            window: NSWindow,
            startupPhase: StartupPhase,
            ownedFrameVersion: NSUUID? = nil,
            awaitingLocalFrameHydration: Bool = false,
            preferences: AppearancePreference = .shared
        ) {
            stopMonitoring()
            attachmentEpoch &+= 1
            self.window = window
            self.ownedFrameVersion = ownedFrameVersion ?? WindowAccessor.frameVersions.object(forKey: window)
            self.startupPhase = startupPhase
            self.awaitingLocalFrameHydration = awaitingLocalFrameHydration
            self.explicitPlacementVersionAtAttach = WindowAccessor.currentExplicitPlacementVersion(for: window)
            self.didUserAdjustFrame = false
            self.observedPreferences = preferences
            self.lastScreenID = WindowAccessor.screenIdentifier(for: window.screen)
            WindowAccessor.adoptDeferredSearchPlacementOwner(attachmentID, for: window, fileURL: currentFileURL)
            
            let center = NotificationCenter.default

            if awaitingLocalFrameHydration {
                observers.append(center.addObserver(
                    forName: AppearancePreference.localPreferencesHydratedNotification,
                    object: preferences,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        _ = self?.applyHydratedHostWindowFrameIfEligible(preferences: preferences)
                    }
                })
            }
            
            observers.append(center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.didUserAdjustFrame = true
                    self.awaitingLocalFrameHydration = false
                    WindowAccessor.recordUserPlacementInteraction(for: window)
                    self.startupPhase = .settled
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    if let window {
                        WindowAccessor.recordUserPlacementInteraction(for: window)
                    }
                    self?.didUserAdjustFrame = true
                    self?.awaitingLocalFrameHydration = false
                    self?.startupPhase = .settled
                    self?.saveFrame()
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    // R53 Host F-03: Skip intermediate per-frame writes during interactive live
                    // resize; `didEndLiveResizeNotification` persists the settled frame once.
                    guard let window, !window.inLiveResize else { return }
                    self?.saveFrame()
                }
            })

            observers.append(center.addObserver(forName: NSWindow.willMoveNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    if !WindowAccessor.isProgrammaticFrameChange(for: window) && !self.isRestoringCrossScreenSize {
                        self.didUserAdjustFrame = true
                        self.awaitingLocalFrameHydration = false
                        WindowAccessor.recordUserPlacementInteraction(for: window)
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

            observers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isFullScreenTransitionInProgress = false
                    // Reattempt any deferred search placement now that the window left full screen (H9-06).
                    // R40 F-12: Keep an already-settled window settled (the deferred placement already
                    // applied synchronously), and if startup was still unsettled, rearm settlement for
                    // the current attachment so subsequent `didResize`-only resizes still persist.
                    if let window,
                       let targetURL = self.currentFileURL ?? WindowAccessor.deferredSearchPlacements.object(forKey: window)?.url {
                        let applied = WindowAccessor.applyPendingSearchPlacement(to: window, for: targetURL, ownerID: self.attachmentID)
                        if let applied {
                            self.adoptOwnedFrameVersion(WindowAccessor.frameVersions.object(forKey: window))
                            if case .settled = self.startupPhase {
                                // Already settled: stay settled so later non-live resizes persist.
                            } else {
                                self.startupPhase = .restoring(targetFrame: applied)
                                let settleDelay = WindowAccessor.startupPersistenceSettlementDelayForTesting ?? 1.0
                                self.settleStartupPersistenceGate(after: settleDelay, for: window, epoch: self.attachmentEpoch)
                            }
                        }
                    }
                    self.saveFrame()
                }
            })

            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let window,
                          let binding = WindowAccessor.deferredSearchPlacements.object(forKey: window) else { return }
                    let targetURL = self?.currentFileURL ?? binding.url
                    if WindowAccessor.applyPendingSearchPlacement(to: window, for: targetURL, ownerID: self?.attachmentID) != nil {
                        self?.adoptOwnedFrameVersion(WindowAccessor.frameVersions.object(forKey: window))
                    }
                }
            })

            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    if let window,
                       let binding = WindowAccessor.deferredSearchPlacements.object(forKey: window),
                       binding.ownerID == nil {
                        WindowAccessor.clearDeferredSearchPlacement(for: window)
                    }
                    self?.stopMonitoring()
                }
            })

            let settleDelay = WindowAccessor.startupPersistenceSettlementDelayForTesting ?? 1.0
            settleStartupPersistenceGate(after: settleDelay, for: window, epoch: attachmentEpoch)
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

        private func settleStartupPersistenceGate(after delay: TimeInterval, for targetWindow: NSWindow, epoch: UInt64) {
            pendingSettlementWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self, weak targetWindow] in
                MainActor.assumeIsolated {
                    guard let self, let targetWindow,
                          self.window === targetWindow,
                          self.attachmentEpoch == epoch else { return }
                    self.pendingSettlementWorkItem = nil
                    self.startupPhase = .settled
                }
            }
            pendingSettlementWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, delay), execute: workItem)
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
            if let testSink = WindowAccessor.framePersistenceHandlerForTesting {
                testSink(window.frame)
                return
            }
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
