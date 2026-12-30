import Foundation
import SwiftUI
import AppKit

public enum AppearanceMode: String, CaseIterable, Identifiable {
    case light = "light"
    case dark = "dark"
    case system = "system"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .light: return NSLocalizedString("Light", comment: "Light appearance mode")
        case .dark: return NSLocalizedString("Dark", comment: "Dark appearance mode")
        case .system: return NSLocalizedString("System", comment: "System appearance mode")
        }
    }
    
    public var nsAppearance: NSAppearance? {
        switch self {
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .system: return nil // System handles it (nil implies inherited)
        }
    }
}

public enum ContentsSidebarSide: String, CaseIterable, Identifiable {
    case left, right
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .left: return NSLocalizedString("Left", comment: "Contents position")
        case .right: return NSLocalizedString("Right", comment: "Contents position")
        }
    }
}

public enum DefaultCopyFormat: String, CaseIterable, Identifiable {
    case richText = "rich-text"
    case markdown = "markdown"
    case plainText = "plain-text"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .richText: return NSLocalizedString("Rich Text", comment: "Default copy format option")
        case .markdown: return NSLocalizedString("Markdown Source", comment: "Default copy format option")
        case .plainText: return NSLocalizedString("Plain Text", comment: "Default copy format option")
        }
    }
}

public class AppearancePreference: ObservableObject {
    public static let shared = AppearancePreference()

    /// Reads the persisted UI language preference under a bounded deadline without initializing
    /// `shared`, creating Application Support directories, or triggering App Group migration (B7-33, R53 H-02).
    public static func readOnlyUILanguage(from fileURL: URL? = nil, timeout: TimeInterval? = nil) -> String {
        let snapshot = SharedPreferenceStore.readOnlySnapshot(from: fileURL, timeout: timeout)
        return validatedUILanguage(snapshot["uiLanguage"] as? String)
    }
    
    // Key for UserDefaults
    private let key = "preferredAppearanceMode"
    private let quickLookSizeKey = "quickLookWindowSize"
    private let hostWindowFrameKey = "hostWindowFrame"
    private let zoomLevelKey = "markdownZoomLevel"
    private let scrollPositionsKey = "markdownScrollPositions"
    private let feedbackFollowRepliesKey = "feedbackFollowRepliesEnabled"
    
    // File-based store for settings shared between main app and QuickLook extension.
    // Replaces App Group UserDefaults which fails on macOS 26 (Tahoe) for ad-hoc signed apps.
    // See: https://github.com/xykong/flux-markdown/issues/13
    private let sharedStore: SharedPreferenceStore
    private var pendingSyncWorkItem: DispatchWorkItem?
    let history: SettingsHistoryStore?

    /// Backing store for currentMode — @Published ensures SwiftUI views (including
    /// the Settings scene) reliably re-render when the value changes.
    @Published private var _currentMode: AppearanceMode = .system
    /// Persistent inline incident surfaced when a routine host preference write fails (H15).
    @Published private(set) var lastSaveFailureIncident: ErrorIncident? = nil
    /// Whether this instance runs in the host app (as opposed to the read-only Quick Look extension).
    private let reportSaveFailures: Bool
    /// Debounce interval for shared preference flushes (injectable for deterministic testing).
    var syncDebounceInterval: TimeInterval = 0.3

    public var currentMode: AppearanceMode {
        get { _currentMode }
        set {
            // R45 F-08: Mark local appearance mutation so an already-queued async bootstrap
            // completion can never overwrite a theme choice made via Settings buttons.
            userEditedAppearanceDuringBootstrap = true
            recordSetting(key: key, newValue: newValue.rawValue, source: .settings)
            _currentMode = newValue
            sharedStore.set(newValue.rawValue, forKey: key)
            scheduleSyncToSharedStore()
        }
    }

    /// Mirrored reply-tracking preference readable by Quick Look so direct Quick Look reports
    /// respect host opt-out without granting Quick Look access to host UserDefaults (Q16-11).
    /// Treats an unreadable/unverified cold plist as `false` rather than default `true` so a
    /// transient read failure never overrides a saved opt-out (Q26-09).
    public var feedbackFollowRepliesEnabled: Bool {
        get {
            switch sharedStore.verifiedBool(forKey: feedbackFollowRepliesKey) {
            case .explicit(let value): return value
            case .verifiedMissing: return true
            case .unavailable: return false
            }
        }
        set {
            sharedStore.set(newValue, forKey: feedbackFollowRepliesKey)
            scheduleSyncToSharedStore()
        }
    }

    /// Purely in-memory verified reply-tracking preference with ZERO disk I/O for non-blocking
    /// request sizing on the main thread (Q26-06, Q26-09).
    var cachedFeedbackFollowRepliesPreference: SharedPreferenceStore.VerifiedBoolPreference {
        sharedStore.cachedVerifiedBool(forKey: feedbackFollowRepliesKey)
    }

    /// Resolves `feedbackFollowRepliesEnabled` off the main thread under a bounded deadline so
    /// Quick Look direct reporting never stalls on an unresponsive home volume and defaults to
    /// `false` if the plist cannot be verified within the deadline (Q26-06, Q26-09).
    func resolveFeedbackFollowRepliesEnabledAsync(
        timeout: TimeInterval = 1.0,
        completion: @escaping (Bool) -> Void
    ) {
        sharedStore.resolveVerifiedBoolAsync(forKey: feedbackFollowRepliesKey, timeout: timeout) { state in
            switch state {
            case .explicit(let value): completion(value)
            case .verifiedMissing: completion(true)
            case .unavailable: completion(false)
            }
        }
    }
    
    private let hostWindowFrameLock = NSLock()
    private var cachedHostWindowFrame: CGRect?
    private var hasCachedHostWindowFrame = false
    private var hostWindowFrameDirty = false
    private var hostWindowFramePersistenceSeq: UInt64 = 0
    private var hostWindowFramePersistedSeq: UInt64 = 0
    private var pendingHostWindowFrameWorkItem: DispatchWorkItem?
    private let hostWindowFrameIOQueue = DispatchQueue(label: "com.xykong.Markdown.HostWindowFrameIO", qos: .utility)
    /// Test seams for debounced off-main window frame persistence and error surfacing (R53 Host F-03).
    internal var hostWindowFrameDebounceForTesting: TimeInterval?
    internal var hostWindowFrameWriterForTesting: ((CGRect?) -> Bool)?
    /// Optional test seam for local UserDefaults synchronize during lifecycle flush (R56 P2-01).
    internal var localStoreSynchronizeForTesting: (() -> Bool)?
    /// Optional test seam paused between registering local sync obligation and publishing frame completion (R62 Q-F09).
    internal var afterFrameSyncRegisteredBeforePublishForTesting: (() -> Void)?

    @discardableResult
    private func persistHostWindowFrame(expectedSeq: UInt64?) -> (saved: Bool, wroteLocalStore: Bool) {
        hostWindowFrameLock.lock()
        let currentSeq = hostWindowFramePersistenceSeq
        if let expectedSeq, currentSeq != expectedSeq {
            hostWindowFrameLock.unlock()
            return (true, false)
        }
        if currentSeq == hostWindowFramePersistedSeq {
            pendingHostWindowFrameWorkItem = nil
            hostWindowFrameLock.unlock()
            return (true, false)
        }
        let frameToWrite = cachedHostWindowFrame
        let customWriter = hostWindowFrameWriterForTesting
        hostWindowFrameLock.unlock()

        let saved: Bool
        let wroteLocalStore: Bool
        if let customWriter {
            saved = customWriter(frameToWrite)
            wroteLocalStore = false
        } else {
            if let v = frameToWrite {
                localStore.set(["x": v.origin.x, "y": v.origin.y, "w": v.width, "h": v.height], forKey: hostWindowFrameKey)
            } else {
                localStore.removeObject(forKey: hostWindowFrameKey)
            }
            saved = true
            wroteLocalStore = true
        }

        if saved {
            // R62 Q-F09: Register the local-store synchronization obligation BEFORE publishing
            // frame write completion so `hasPendingLocalPreferenceWrites` and
            // `flushLocalPreferencesAsync` never observe an intermediate clean gap.
            if wroteLocalStore {
                localPrefsLock.lock()
                localStoreSyncPendingSeq &+= 1
                localPrefsLock.unlock()
                afterFrameSyncRegisteredBeforePublishForTesting?()
            }
            hostWindowFrameLock.lock()
            if hostWindowFramePersistedSeq < currentSeq {
                hostWindowFramePersistedSeq = currentSeq
            }
            if hostWindowFramePersistenceSeq == currentSeq {
                pendingHostWindowFrameWorkItem = nil
            }
            hostWindowFrameLock.unlock()
        } else {
            recordSyncOutcome(false)
        }
        return (saved, wroteLocalStore)
    }

    public var hostWindowFrame: CGRect? {
        get {
            hostWindowFrameLock.lock()
            if hasCachedHostWindowFrame || deferLocalStoreIO {
                let value = cachedHostWindowFrame
                hostWindowFrameLock.unlock()
                return value
            }
            hostWindowFrameLock.unlock()
            let reader = localStoreDictionaryReaderForTesting ?? { self.localStore.dictionary(forKey: $0) }
            guard let dict = reader(hostWindowFrameKey) else { return nil }
            let loaded = Self.hostWindowFrame(from: dict)
            hostWindowFrameLock.lock()
            if !hasCachedHostWindowFrame {
                cachedHostWindowFrame = loaded
                hasCachedHostWindowFrame = true
            }
            let finalValue = cachedHostWindowFrame
            hostWindowFrameLock.unlock()
            return finalValue
        }
        set {
            // R53 Host F-03 & R55 Q-02: Keep the latest window frame in memory immediately and persist
            // coalesced updates on a debounced background queue so resize/move events never
            // stall AppKit event handling on synchronous UserDefaults writes.
            hostWindowFrameLock.lock()
            cachedHostWindowFrame = newValue
            hasCachedHostWindowFrame = true
            hostWindowFrameDirty = true
            hostWindowFramePersistenceSeq &+= 1
            let capturedSeq = hostWindowFramePersistenceSeq
            pendingHostWindowFrameWorkItem?.cancel()
            let delay = max(0.01, hostWindowFrameDebounceForTesting ?? 0.25)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                _ = self.persistHostWindowFrame(expectedSeq: capturedSeq)
            }
            pendingHostWindowFrameWorkItem = work
            hostWindowFrameLock.unlock()
            hostWindowFrameIOQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    static func hostWindowFrame(from dict: [String: Any]) -> CGRect {
        CGRect(
            x: numericValue(for: "x", in: dict),
            y: numericValue(for: "y", in: dict),
            width: numericValue(for: "w", in: dict),
            height: numericValue(for: "h", in: dict)
        )
    }

    private static func numericValue(for key: String, in dict: [String: Any]) -> Double {
        if let value = dict[key] as? NSNumber {
            let d = value.doubleValue
            return d.isFinite ? d : 0
        }

        if let value = dict[key] as? Int {
            return Double(value)
        }

        if let value = dict[key] as? CGFloat {
            let d = Double(value)
            return d.isFinite ? d : 0
        }

        if let value = dict[key] as? String, let number = Double(value), number.isFinite {
            return number
        }

        if let d = dict[key] as? Double, d.isFinite {
            return d
        }
        return 0
    }

    private let localPrefsLock = NSLock()
    private let localPrefsIOQueue = DispatchQueue(label: "com.xykong.Markdown.LocalAppearanceIO", qos: .utility)
    private let deferLocalStoreIO: Bool
    private var cachedQuickLookSize: CGSize?
    private var hasCachedQuickLookSize = false
    private var quickLookSizeDirty = false
    private var quickLookSizeWriteSeq: UInt64 = 0
    private var quickLookSizePersistedSeq: UInt64 = 0
    private var pendingQuickLookSizeWork: DispatchWorkItem?
    private var cachedZoomLevel: Double = 1.0
    private var hasCachedZoomLevel = false
    private var zoomLevelDirty = false
    private var zoomLevelWriteSeq: UInt64 = 0
    private var zoomLevelPersistedSeq: UInt64 = 0
    private var pendingZoomLevelWork: DispatchWorkItem?
    private var cachedScrollPositions: [ScrollPosition] = []
    private var hasCachedScrollPositions = false
    private var hasHydratedScrollPositionsFromDefaults = false
    private var scrollPositionsDirty = false
    private var scrollPositionsClearedBeforeHydration = false
    private var scrollPositionsWriteSeq: UInt64 = 0
    private var scrollPositionsPersistedSeq: UInt64 = 0
    private var pendingScrollPositionsWork: DispatchWorkItem?
    /// R59 Q-F04: Track local UserDefaults synchronization durability separately from handing
    /// values to `localStore.set(...)` so a failed `synchronize()` stays pending and actually
    /// retries on Retry instead of clearing the incident without re-synchronizing.
    private var localStoreSyncPendingSeq: UInt64 = 0
    private var localStoreSyncedSeq: UInt64 = 0
    private var cachedSystemStyle: String?
    private var hasCachedSystemStyle = false
    internal var localPrefsDebounceForTesting: TimeInterval?
    internal var localStoreDictionaryReaderForTesting: ((String) -> [String: Any]?)?
    internal var localStoreDoubleReaderForTesting: ((String) -> Double)?
    internal var localStoreArrayReaderForTesting: ((String) -> [Any]?)?
    internal var localStoreStringReaderForTesting: ((String) -> String?)?
    internal var localStoreWriteObserverForTesting: ((String, Any?) -> Void)?

    private func decodeQuickLookSize(from dict: [String: Any]?) -> (size: CGSize?, hadInvalidStoredValue: Bool) {
        guard let dict else { return (nil, false) }
        let w = dict["w"] as? Double ?? 0
        let h = dict["h"] as? Double ?? 0
        guard w.isFinite, h.isFinite, w > 0, h > 0 else {
            return (nil, true)
        }
        return (CGSize(width: w, height: h), false)
    }

    @discardableResult
    private func persistQuickLookSize(expectedSeq: UInt64?) -> Bool {
        localPrefsLock.lock()
        let currentSeq = quickLookSizeWriteSeq
        if let expectedSeq, currentSeq != expectedSeq {
            localPrefsLock.unlock()
            return false
        }
        if currentSeq == quickLookSizePersistedSeq {
            pendingQuickLookSizeWork = nil
            localPrefsLock.unlock()
            return false
        }
        let value = cachedQuickLookSize
        let observer = localStoreWriteObserverForTesting
        localPrefsLock.unlock()

        let wroteLocalStore: Bool
        if let v = value, v.width.isFinite, v.height.isFinite, v.width > 0, v.height > 0 {
            let dict: [String: Double] = ["w": Double(v.width), "h": Double(v.height)]
            if let observer {
                observer(quickLookSizeKey, dict)
                wroteLocalStore = false
            } else {
                localStore.set(dict, forKey: quickLookSizeKey)
                wroteLocalStore = true
            }
        } else {
            if let observer {
                observer(quickLookSizeKey, nil)
                wroteLocalStore = false
            } else {
                localStore.removeObject(forKey: quickLookSizeKey)
                wroteLocalStore = true
            }
        }

        localPrefsLock.lock()
        if quickLookSizePersistedSeq < currentSeq {
            quickLookSizePersistedSeq = currentSeq
        }
        if quickLookSizeWriteSeq == currentSeq {
            pendingQuickLookSizeWork = nil
        }
        if wroteLocalStore {
            localStoreSyncPendingSeq &+= 1
        }
        localPrefsLock.unlock()
        return wroteLocalStore
    }

    @discardableResult
    private func persistZoomLevel(expectedSeq: UInt64?) -> Bool {
        localPrefsLock.lock()
        let currentSeq = zoomLevelWriteSeq
        if let expectedSeq, currentSeq != expectedSeq {
            localPrefsLock.unlock()
            return false
        }
        if currentSeq == zoomLevelPersistedSeq {
            pendingZoomLevelWork = nil
            localPrefsLock.unlock()
            return false
        }
        let clamped = cachedZoomLevel
        let observer = localStoreWriteObserverForTesting
        localPrefsLock.unlock()

        let wroteLocalStore: Bool
        if let observer {
            observer(zoomLevelKey, clamped)
            wroteLocalStore = false
        } else {
            localStore.set(clamped, forKey: zoomLevelKey)
            wroteLocalStore = true
        }

        localPrefsLock.lock()
        if zoomLevelPersistedSeq < currentSeq {
            zoomLevelPersistedSeq = currentSeq
        }
        if zoomLevelWriteSeq == currentSeq {
            pendingZoomLevelWork = nil
        }
        if wroteLocalStore {
            localStoreSyncPendingSeq &+= 1
        }
        localPrefsLock.unlock()
        return wroteLocalStore
    }

    @discardableResult
    private func persistScrollPositions(expectedSeq: UInt64?) -> Bool {
        localPrefsLock.lock()
        let currentSeq = scrollPositionsWriteSeq
        if let expectedSeq, currentSeq != expectedSeq {
            localPrefsLock.unlock()
            return false
        }
        if currentSeq == scrollPositionsPersistedSeq {
            pendingScrollPositionsWork = nil
            localPrefsLock.unlock()
            return false
        }
        let payload = cachedScrollPositions.map { $0.toDictionary() }
        let observer = localStoreWriteObserverForTesting
        localPrefsLock.unlock()

        let wroteLocalStore: Bool
        if payload.isEmpty {
            if let observer {
                observer(scrollPositionsKey, nil)
                wroteLocalStore = false
            } else {
                localStore.removeObject(forKey: scrollPositionsKey)
                wroteLocalStore = true
            }
        } else {
            if let observer {
                observer(scrollPositionsKey, payload)
                wroteLocalStore = false
            } else {
                localStore.set(payload, forKey: scrollPositionsKey)
                wroteLocalStore = true
            }
        }

        localPrefsLock.lock()
        if scrollPositionsPersistedSeq < currentSeq {
            scrollPositionsPersistedSeq = currentSeq
        }
        if scrollPositionsWriteSeq == currentSeq {
            pendingScrollPositionsWork = nil
        }
        if wroteLocalStore {
            localStoreSyncPendingSeq &+= 1
        }
        localPrefsLock.unlock()
        return wroteLocalStore
    }

    private func scheduleLocalQuickLookSizeWrite(_ value: CGSize?) {
        let delay = max(0.005, localPrefsDebounceForTesting ?? 0.15)
        localPrefsLock.lock()
        quickLookSizeWriteSeq &+= 1
        let seq = quickLookSizeWriteSeq
        pendingQuickLookSizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.persistQuickLookSize(expectedSeq: seq)
        }
        pendingQuickLookSizeWork = work
        localPrefsLock.unlock()
        localPrefsIOQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleLocalZoomLevelWrite(_ clamped: Double) {
        let delay = max(0.005, localPrefsDebounceForTesting ?? 0.15)
        localPrefsLock.lock()
        zoomLevelWriteSeq &+= 1
        let seq = zoomLevelWriteSeq
        pendingZoomLevelWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.persistZoomLevel(expectedSeq: seq)
        }
        pendingZoomLevelWork = work
        localPrefsLock.unlock()
        localPrefsIOQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleLocalScrollPositionsWrite(_ positions: [ScrollPosition]) {
        let delay = max(0.005, localPrefsDebounceForTesting ?? 0.15)
        localPrefsLock.lock()
        scrollPositionsWriteSeq &+= 1
        let seq = scrollPositionsWriteSeq
        pendingScrollPositionsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.persistScrollPositions(expectedSeq: seq)
        }
        pendingScrollPositionsWork = work
        localPrefsLock.unlock()
        localPrefsIOQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    internal func hydrateLocalPreferencesAsync(timeout: TimeInterval = 1.5, completion: (() -> Void)? = nil) {
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = watchdog
            watchdog = nil
            item?.cancel()
            return true
        }
        let timer = DispatchWorkItem {
            guard claim() else { return }
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
        settleLock.lock()
        watchdog = timer
        settleLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)

        localPrefsIOQueue.async { [weak self] in
            guard let self else { return }
            let dictReader = self.localStoreDictionaryReaderForTesting ?? { self.localStore.dictionary(forKey: $0) }
            let doubleReader = self.localStoreDoubleReaderForTesting ?? { self.localStore.double(forKey: $0) }
            let arrayReader = self.localStoreArrayReaderForTesting ?? { self.localStore.array(forKey: $0) }
            let stringReader = self.localStoreStringReaderForTesting ?? { self.localStore.string(forKey: $0) }

            let decodedSize = self.decodeQuickLookSize(from: dictReader(self.quickLookSizeKey))
            if decodedSize.hadInvalidStoredValue && self.localStoreWriteObserverForTesting == nil {
                self.localStore.removeObject(forKey: self.quickLookSizeKey)
            }
            let decodedHostFrame = dictReader(self.hostWindowFrameKey).map { Self.hostWindowFrame(from: $0) }
            let rawZoom = doubleReader(self.zoomLevelKey)
            let validZoom = (rawZoom.isFinite && rawZoom >= 0.5 && rawZoom <= 3.0) ? rawZoom : 1.0
            let rawScrolls = (arrayReader(self.scrollPositionsKey) as? [[String: Any]]) ?? []
            let validScrolls = rawScrolls.compactMap { ScrollPosition(dict: $0) }
            let style = stringReader("AppleInterfaceStyle")
            let rawAppleLanguages = LocalizationManager.appleLanguagesReaderForTesting?(self.localStore)
                ?? self.localStore.stringArray(forKey: "AppleLanguages")
            let hydratedLaunchLang = LocalizationManager.normalizeAppleLanguages(rawAppleLanguages)

            self.hostWindowFrameLock.lock()
            if !self.hostWindowFrameDirty {
                self.cachedHostWindowFrame = decodedHostFrame
                self.hasCachedHostWindowFrame = true
            }
            self.hostWindowFrameLock.unlock()

            var mergedScrollsToPersist: [ScrollPosition]?
            self.localPrefsLock.lock()
            if !self.quickLookSizeDirty {
                self.cachedQuickLookSize = decodedSize.size
                self.hasCachedQuickLookSize = true
            }
            if !self.zoomLevelDirty {
                self.cachedZoomLevel = validZoom
                self.hasCachedZoomLevel = true
            }
            self.hasHydratedScrollPositionsFromDefaults = true
            if self.scrollPositionsClearedBeforeHydration {
                self.hasCachedScrollPositions = true
            } else if !self.scrollPositionsDirty {
                self.cachedScrollPositions = validScrolls
                self.hasCachedScrollPositions = true
            } else if !validScrolls.isEmpty {
                // R59 Q-F12: Merge locally touched Quick Look scroll positions ahead of untouched
                // hydrated entries and persist the merged list so closing one preview during slow
                // hydration never wipes legacy scroll positions for all other documents.
                let localEntries = self.cachedScrollPositions
                let touchedPaths = Set(localEntries.map(\.path))
                let merged = Array((localEntries + validScrolls.filter { !touchedPaths.contains($0.path) }).prefix(self.maxScrollPositions))
                self.cachedScrollPositions = merged
                self.hasCachedScrollPositions = true
                mergedScrollsToPersist = merged
            }
            self.cachedSystemStyle = style
            self.hasCachedSystemStyle = true
            self.localPrefsLock.unlock()
            if let mergedScrollsToPersist {
                self.scheduleLocalScrollPositionsWrite(mergedScrollsToPersist)
            }

            LocalizationManager.recordHydratedPersistedLaunchPreference(hydratedLaunchLang, defaults: self.localStore)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reconcileLateHydratedLaunchLanguage(hydratedLaunchLang)
                // R57 F-02: Publish a versioned local-preferences hydration event so host windows
                // and Quick Look previews that opened with empty/default caches can re-apply saved
                // frame, size, zoom, and system theme unless the user has already interacted.
                self.localPreferencesHydrationRevision &+= 1
                self.objectWillChange.send()
                NotificationCenter.default.post(name: Self.localPreferencesHydratedNotification, object: self)
            }

            guard claim() else { return }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    /// Posted on the main thread once deferred local `UserDefaults` preferences (host frame,
    /// Quick Look size/zoom/scroll, and system interface style) finish hydrating (R57 F-02).
    public static let localPreferencesHydratedNotification = Notification.Name("AppearancePreference.localPreferencesHydrated")
    /// Monotonic revision incremented on MainActor whenever deferred local preferences finish hydrating.
    public private(set) var localPreferencesHydrationRevision: UInt64 = 0

    /// True once deferred local preference caches have been populated from `localStore` (or when
    /// local store I/O is non-deferred).
    public var hasHydratedLocalPreferences: Bool {
        if !deferLocalStoreIO { return true }
        hostWindowFrameLock.lock()
        let hostReady = hasCachedHostWindowFrame
        hostWindowFrameLock.unlock()
        localPrefsLock.lock()
        let localReady = hasCachedQuickLookSize && hasCachedZoomLevel && hasCachedScrollPositions && hasCachedSystemStyle
        localPrefsLock.unlock()
        return hostReady && localReady
    }

    public var cachedSystemInterfaceStyle: String? {
        if deferLocalStoreIO {
            localPrefsLock.lock()
            let cached = hasCachedSystemStyle ? cachedSystemStyle : nil
            localPrefsLock.unlock()
            return cached
        }
        let fresh = localStoreStringReaderForTesting?("AppleInterfaceStyle") ?? localStore.string(forKey: "AppleInterfaceStyle")
        localPrefsLock.lock()
        cachedSystemStyle = fresh
        hasCachedSystemStyle = true
        localPrefsLock.unlock()
        return fresh
    }

    /// Posted on the main thread whenever an off-main macOS system interface style refresh finishes
    /// (including late completions after the watchdog deadline) with a changed or newly cached style (R60 Q-F05).
    public static let systemInterfaceStyleDidChangeNotification = Notification.Name("AppearancePreference.systemInterfaceStyleDidChange")

    public func refreshSystemInterfaceStyleAsync(timeout: TimeInterval = 0.75, completion: @escaping (String?) -> Void) {
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = watchdog
            watchdog = nil
            item?.cancel()
            return true
        }
        let timer = DispatchWorkItem { [weak self] in
            guard claim() else { return }
            let fallback = self?.cachedSystemInterfaceStyle
            DispatchQueue.main.async { completion(fallback) }
        }
        settleLock.lock()
        watchdog = timer
        settleLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)

        localPrefsIOQueue.async { [weak self] in
            guard let self else { return }
            let fresh = self.localStoreStringReaderForTesting?("AppleInterfaceStyle") ?? self.localStore.string(forKey: "AppleInterfaceStyle")
            self.localPrefsLock.lock()
            let previousStyle = self.cachedSystemStyle
            let hadPreviousStyle = self.hasCachedSystemStyle
            self.cachedSystemStyle = fresh
            self.hasCachedSystemStyle = true
            self.localPrefsLock.unlock()
            let styleChanged = !hadPreviousStyle || previousStyle != fresh
            let deliveredToCaller = claim()
            if deliveredToCaller {
                DispatchQueue.main.async { [weak self] in
                    completion(fresh)
                    if styleChanged, let self {
                        NotificationCenter.default.post(name: Self.systemInterfaceStyleDidChangeNotification, object: self)
                    }
                }
            } else if styleChanged {
                // R60 Q-F05: Watchdog already returned the stale cached value; publish the late
                // authoritative read so System-mode views update immediately instead of staying stuck.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    NotificationCenter.default.post(name: Self.systemInterfaceStyleDidChangeNotification, object: self)
                }
            }
        }
    }

    public var quickLookSize: CGSize? {
        get {
            if deferLocalStoreIO {
                localPrefsLock.lock()
                let v = cachedQuickLookSize
                localPrefsLock.unlock()
                return v
            }

            let decoded = decodeQuickLookSize(from: localStoreDictionaryReaderForTesting?(quickLookSizeKey) ?? localStore.dictionary(forKey: quickLookSizeKey))
            if decoded.hadInvalidStoredValue {
                if let observer = localStoreWriteObserverForTesting {
                    observer(quickLookSizeKey, nil)
                } else {
                    localStore.removeObject(forKey: quickLookSizeKey)
                }
            }
            localPrefsLock.lock()
            cachedQuickLookSize = decoded.size
            hasCachedQuickLookSize = true
            localPrefsLock.unlock()
            return decoded.size
        }
        set {
            let sanitized: CGSize?
            if let v = newValue, v.width.isFinite, v.height.isFinite, v.width > 0, v.height > 0 {
                sanitized = v
            } else {
                sanitized = nil
            }
            localPrefsLock.lock()
            cachedQuickLookSize = sanitized
            hasCachedQuickLookSize = true
            quickLookSizeDirty = true
            localPrefsLock.unlock()
            if deferLocalStoreIO {
                scheduleLocalQuickLookSizeWrite(sanitized)
            } else if let v = sanitized {
                let dict: [String: Double] = ["w": Double(v.width), "h": Double(v.height)]
                if let observer = localStoreWriteObserverForTesting { observer(quickLookSizeKey, dict) }
                else { localStore.set(dict, forKey: quickLookSizeKey) }
            } else {
                if let observer = localStoreWriteObserverForTesting { observer(quickLookSizeKey, nil) }
                else { localStore.removeObject(forKey: quickLookSizeKey) }
            }
        }
    }

    public var zoomLevel: Double {
        get {
            if deferLocalStoreIO {
                localPrefsLock.lock()
                let v = cachedZoomLevel
                localPrefsLock.unlock()
                return v
            }

            let level = localStoreDoubleReaderForTesting?(zoomLevelKey) ?? localStore.double(forKey: zoomLevelKey)
            let valid = (level.isFinite && level >= 0.5 && level <= 3.0) ? level : 1.0
            localPrefsLock.lock()
            cachedZoomLevel = valid
            hasCachedZoomLevel = true
            localPrefsLock.unlock()
            return valid
        }
        set {
            guard newValue.isFinite else { return }
            let clamped = min(3.0, max(0.5, newValue))
            localPrefsLock.lock()
            cachedZoomLevel = clamped
            hasCachedZoomLevel = true
            zoomLevelDirty = true
            localPrefsLock.unlock()
            if deferLocalStoreIO {
                scheduleLocalZoomLevelWrite(clamped)
            } else {
                if let observer = localStoreWriteObserverForTesting { observer(zoomLevelKey, clamped) }
                else { localStore.set(clamped, forKey: zoomLevelKey) }
            }
        }
    }
    
    private let baseFontSizeKey = "baseFontSize"
    private let codeHighlightThemeKey = "codeHighlightTheme"
    private let enableMermaidKey = "enableMermaid"
    private let enableKatexKey = "enableKatex"
    private let enableEmojiKey = "enableEmoji"
    private let enableTypstKey = "enableTypst"
    private let collapseBlockquotesByDefaultKey = "collapseBlockquotesByDefault"
    private let uiLanguageKey = "uiLanguage"
    private let contentsSideKey = "contentsSide"
    private let showCopyButtonsKey = "showCopyButtons"
    private let defaultCopyFormatKey = "defaultCopyFormat"
    private let showLineNumbersKey = "showLineNumbers"
    private let finderPaneFontSizeKey = "finderPaneFontSize"

    static let baseFontSizeRange: ClosedRange<Double> = ErrorIncident.baseFontSizeRange
    static let finderPaneFontSizeRange: ClosedRange<Double> = ErrorIncident.finderPaneFontSizeRange
    static let defaultBaseFontSize: Double = 14
    static let defaultFinderPaneFontSize: Double = 13
    static let defaultCodeHighlightTheme: String = "default"

    static func validatedBaseFontSize(_ raw: Any?) -> Double {
        validatedFontSize(raw, range: baseFontSizeRange, defaultValue: defaultBaseFontSize)
    }

    static func validatedCodeHighlightTheme(_ raw: Any?) -> String {
        guard let str = raw as? String, !str.isEmpty else { return defaultCodeHighlightTheme }
        return str
    }

    static func validatedBool(_ raw: Any?, defaultValue: Bool) -> Bool {
        guard let raw else { return defaultValue }
        if let n = raw as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? n.boolValue : defaultValue
        }
        if let b = raw as? Bool { return b }
        return defaultValue
    }

    private static func validatedFontSize(_ raw: Any?, range: ClosedRange<Double>, defaultValue: Double) -> Double {
        let parsed: Double?
        if let n = raw as? NSNumber {
            // Reject booleans bridged via NSNumber (`CFBooleanGetTypeID()`).
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                parsed = nil
            } else {
                parsed = n.doubleValue
            }
        } else if let d = raw as? Double {
            parsed = d
        } else if let i = raw as? Int {
            parsed = Double(i)
        } else {
            parsed = nil
        }
        guard let value = parsed, value.isFinite, range.contains(value) else {
            return defaultValue
        }
        return value
    }

    public var baseFontSize: Double {
        get {
            Self.validatedBaseFontSize(sharedStore.object(forKey: baseFontSizeKey))
        }
        set {
            let sanitized = Self.validatedBaseFontSize(newValue)
            objectWillChange.send()
            recordSetting(key: baseFontSizeKey, newValue: sanitized, source: .settings)
            sharedStore.set(sanitized, forKey: baseFontSizeKey)
            scheduleSyncToSharedStore()
        }
    }

    public var codeHighlightTheme: String {
        get { Self.validatedCodeHighlightTheme(sharedStore.object(forKey: codeHighlightThemeKey)) }
        set {
            objectWillChange.send()
            recordSetting(key: codeHighlightThemeKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: codeHighlightThemeKey)
            scheduleSyncToSharedStore()
        }
    }

    public var enableMermaid: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: enableMermaidKey), defaultValue: true) }
        set {
            objectWillChange.send()
            recordSetting(key: enableMermaidKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: enableMermaidKey)
            scheduleSyncToSharedStore()
        }
    }

    public var enableKatex: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: enableKatexKey), defaultValue: true) }
        set {
            objectWillChange.send()
            recordSetting(key: enableKatexKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: enableKatexKey)
            scheduleSyncToSharedStore()
        }
    }

    public var enableEmoji: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: enableEmojiKey), defaultValue: true) }
        set {
            objectWillChange.send()
            recordSetting(key: enableEmojiKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: enableEmojiKey)
            scheduleSyncToSharedStore()
        }
    }

    public var enableTypst: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: enableTypstKey), defaultValue: true) }
        set {
            objectWillChange.send()
            recordSetting(key: enableTypstKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: enableTypstKey)
            scheduleSyncToSharedStore()
        }
    }

    public var collapseBlockquotesByDefault: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: collapseBlockquotesByDefaultKey), defaultValue: false) }
        set {
            objectWillChange.send()
            recordSetting(key: collapseBlockquotesByDefaultKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: collapseBlockquotesByDefaultKey)
            scheduleSyncToSharedStore()
        }
    }

    private var userEditedAppearanceDuringBootstrap = false
    private var userEditedLanguageDuringBootstrap = false
    private var appliedInitialBootstrapSnapshot = false
    /// R53 Q-03: Bounded transient retry tracking so temporary startup preference outages
    /// recover into a normal startup session rather than permanently recording unavailable.
    private var bootstrapTransientRetryAttempt = 0
    private var bootstrapRetryWorkItem: DispatchWorkItem?
    internal var maxBootstrapTransientRetriesForTesting: Int?
    internal var bootstrapTransientRetryDelayForTesting: TimeInterval?
    /// R46 F-12: Startup environment deferred until the initial authoritative disk preference load
    /// settles so cold launch never feeds temporary default values into `SettingsHistoryStore`.
    private var pendingStartupSessionEnvironment: [String: String]?
    /// R46 F-12: Keys explicitly edited locally by the user before initial bootstrap completed.
    private var locallyEditedKeysBeforeBootstrap: Set<String> = []
    /// R58 Q-02: Tracks whether authoritative shared bootstrap supplied an explicit non-system
    /// language override vs defaulted to `"system"` while `AppleLanguages` hydration was still pending.
    private var sharedBootstrapHadExplicitLanguageOverride = false
    private var sharedBootstrapHadExplicitLanguageKey = false
    private var pendingDeferredAppleLanguagesReconciliation = false
    private var reconciledLanguageFromAbsentSharedKey: String?
    internal var onAsyncHostBootstrapAppliedForTesting: ((_ snapshot: [String: Any], _ revision: UInt64) -> Void)?

    /// Reconciles a late off-main `AppleLanguages` read without losing a persisted launch override
    /// when the shared preference store arrived earlier with an ABSENT `uiLanguage` key (R58 Q-02, R59 Q-F13).
    /// An explicit shared `uiLanguage = "system"` key always wins identically regardless of read order.
    private func reconcileLateHydratedLaunchLanguage(_ hydratedLaunchLang: String) {
        guard !self.userEditedLanguageDuringBootstrap,
              !self.sharedBootstrapHadExplicitLanguageOverride,
              !self.sharedBootstrapHadExplicitLanguageKey else { return }
        if !self.sharedStore.hasAuthoritativeDiskSnapshot {
            self.lastObservedLanguage = hydratedLaunchLang
            LocalizationManager.reconcileDeferredLaunchPreference(hydratedLaunchLang, defaults: self.localStore)
        } else if self.pendingDeferredAppleLanguagesReconciliation {
            self.pendingDeferredAppleLanguagesReconciliation = false
            if hydratedLaunchLang != "system" {
                self.reconciledLanguageFromAbsentSharedKey = hydratedLaunchLang
                self.lastObservedLanguage = hydratedLaunchLang
                LocalizationManager.reconcileDeferredLaunchPreference(hydratedLaunchLang, defaults: self.localStore)
                self.objectWillChange.send()
            } else {
                self.reconciledLanguageFromAbsentSharedKey = nil
                self.lastObservedLanguage = "system"
                self.applyLocalLanguage("system")
            }
        }
    }

    /// True once the backing shared preference store has completed an authoritative disk load.
    public var hasAuthoritativeDiskSnapshot: Bool {
        sharedStore.hasAuthoritativeDiskSnapshot
    }

    /// Early GUI bootstrap language: returns the shared preference when already authoritative,
    /// or the persisted `AppleLanguages` launch override while the deferred store is uninitialized
    /// so cold launch preserves the actual menu language (R46 F-11).
    public var bootstrapUILanguage: String {
        if sharedStore.hasAuthoritativeDiskSnapshot {
            return cachedUILanguage
        }
        return LocalizationManager.cachedPersistedLaunchPreference(defaults: localStore)
    }

    /// Starts the diagnostic history session using the first authoritative preference snapshot,
    /// deferring until async host bootstrap finishes when launched with a deferred store (R46 F-12).
    func startDiagnosticSession(environment: [String: String]) {
        guard let history else { return }
        if sharedStore.hasAuthoritativeDiskSnapshot || appliedInitialBootstrapSnapshot {
            if sharedStore.hasAuthoritativeDiskSnapshot {
                history.startSession(
                    settings: cachedDiagnosticSettings,
                    environment: environment,
                    locallyEditedKeys: locallyEditedKeysBeforeBootstrap
                )
            } else {
                history.recordUnavailableStartup(environment: environment)
            }
            pendingStartupSessionEnvironment = nil
        } else {
            pendingStartupSessionEnvironment = environment
        }
    }

    /// R51 Host F-01: Merges asynchronously refreshed persistent-domain environment fields into
    /// either the pending startup environment or the already-recorded current session startup.
    func mergeStartupDiagnosticEnvironment(_ updates: [String: String]) {
        let safe = DiagnosticEnvironment.sanitize(updates)
        guard !safe.isEmpty else { return }
        if var pending = pendingStartupSessionEnvironment {
            for (k, v) in safe {
                pending[k] = v
            }
            pendingStartupSessionEnvironment = pending
        } else {
            history?.updateCurrentSessionStartupEnvironment(safe)
        }
    }

    public var uiLanguage: String {
        get { Self.validatedUILanguage(sharedStore.object(forKey: uiLanguageKey) as? String) }
        set {
            userEditedLanguageDuringBootstrap = true
            objectWillChange.send()
            recordSetting(key: uiLanguageKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: uiLanguageKey)
            syncObservedBaselinesAfterLocalWrite(language: newValue)
            scheduleSyncToSharedStore()
            applyLocalLanguage(newValue)
        }
    }

    public var contentsSide: ContentsSidebarSide {
        get { ContentsSidebarSide(rawValue: sharedStore.string(forKey: contentsSideKey) ?? "right") ?? .right }
        set {
            objectWillChange.send()
            recordSetting(key: contentsSideKey, newValue: newValue.rawValue, source: .settings)
            sharedStore.set(newValue.rawValue, forKey: contentsSideKey)
            scheduleSyncToSharedStore()
        }
    }

    public var showLineNumbers: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: showLineNumbersKey), defaultValue: false) }
        set {
            objectWillChange.send()
            recordSetting(key: showLineNumbersKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: showLineNumbersKey)
            scheduleSyncToSharedStore()
        }
    }

    public var showCopyButtons: Bool {
        get { Self.validatedBool(sharedStore.object(forKey: showCopyButtonsKey), defaultValue: true) }
        set {
            objectWillChange.send()
            recordSetting(key: showCopyButtonsKey, newValue: newValue, source: .settings)
            sharedStore.set(newValue, forKey: showCopyButtonsKey)
            scheduleSyncToSharedStore()
        }
    }

    public var defaultCopyFormat: DefaultCopyFormat {
        get { DefaultCopyFormat(rawValue: sharedStore.string(forKey: defaultCopyFormatKey) ?? DefaultCopyFormat.richText.rawValue) ?? .richText }
        set {
            objectWillChange.send()
            recordSetting(key: defaultCopyFormatKey, newValue: newValue.rawValue, source: .settings)
            sharedStore.set(newValue.rawValue, forKey: defaultCopyFormatKey)
            scheduleSyncToSharedStore()
        }
    }

    static func validatedFinderPaneFontSize(_ raw: Any?) -> Double {
        validatedFontSize(raw, range: finderPaneFontSizeRange, defaultValue: 13)
    }

    public var finderPaneFontSize: Double {
        get {
            Self.validatedFontSize(sharedStore.object(forKey: finderPaneFontSizeKey), range: Self.finderPaneFontSizeRange, defaultValue: 13)
        }
        set {
            let sanitized = Self.validatedFontSize(newValue, range: Self.finderPaneFontSizeRange, defaultValue: 13)
            objectWillChange.send()
            recordSetting(key: finderPaneFontSizeKey, newValue: sanitized, source: .settings)
            sharedStore.set(sanitized, forKey: finderPaneFontSizeKey)
            scheduleSyncToSharedStore()
        }
    }

    // Per-process store for settings that don't need cross-process sharing
    // (zoom level, scroll positions, window sizes)
    private let localStore: UserDefaults

    public convenience init() {
        // Detect if running inside the QuickLook extension by checking bundle identifier.
        // Both Extension and Host GUI start purely in memory (`deferInitialDiskLoad: true`,
        // `useCachedInitialRead: true`) so cold launch NEVER blocks the main thread on slow
        // preference storage or migration locks (Q25-06, R44 Host F-08). The host immediately
        // starts a versioned background bootstrap that applies saved settings once without
        // overwriting intervening user edits.
        let isExtension = Bundle.main.bundleIdentifier?.hasSuffix(".QuickLook") == true
        self.init(
            sharedStore: SharedPreferenceStore(alwaysReload: isExtension, deferInitialDiskLoad: true),
            localStore: UserDefaults.standard,
            migrateFromAppGroup: false,
            history: isExtension ? nil : SettingsHistoryStore.production(),
            reportSaveFailures: !isExtension,
            useCachedInitialRead: true,
            deferHostBootstrap: !isExtension
        )
    }

    init(sharedStore: SharedPreferenceStore, localStore: UserDefaults, migrateFromAppGroup: Bool,
         history: SettingsHistoryStore? = nil, reportSaveFailures: Bool = true,
         useCachedInitialRead: Bool = false, deferHostBootstrap: Bool = false,
         deferLocalStoreIO: Bool? = nil,
         localStoreArrayReaderForTesting: ((String) -> [Any]?)? = nil) {
        self.sharedStore = sharedStore
        self.localStore = localStore
        self.history = history
        self.reportSaveFailures = reportSaveFailures
        self.deferLocalStoreIO = deferLocalStoreIO ?? (useCachedInitialRead || deferHostBootstrap)
        self.localStoreArrayReaderForTesting = localStoreArrayReaderForTesting

        // Migrate preferences from pre-Tahoe App Group UserDefaults on first launch (synchronous
        // only for explicit non-deferred test/CLI initializers).
        if migrateFromAppGroup && !deferHostBootstrap {
            sharedStore.migrateFromAppGroupIfNeeded { key, value in
                history?.record(key: key, oldValue: DiagnosticSettings.defaults[key],
                                newValue: DiagnosticSettings.effectiveValue(value, key: key),
                                source: .migration, oldWasDefault: true)
            }
        }

        // Sync @Published backing store from memory/disk (purely in-memory for cold startup — Q25-06, R44 Host F-08).
        if useCachedInitialRead || deferHostBootstrap {
            let cached = sharedStore.cachedSnapshot()
            let raw = (cached[key] as? String) ?? AppearanceMode.system.rawValue
            self._currentMode = AppearanceMode(rawValue: raw) ?? .system
            self.lastObservedSettings = Self.diagnosticSettings(from: cached).mapValues { String(describing: $0) }
            self.lastObservedLanguage = Self.validatedUILanguage(cached[uiLanguageKey] as? String)
        } else {
            let raw = sharedStore.string(forKey: key) ?? AppearanceMode.system.rawValue
            self._currentMode = AppearanceMode(rawValue: raw) ?? .system
            self.lastObservedSettings = diagnosticSettings.mapValues { String(describing: $0) }
            self.lastObservedLanguage = Self.validatedUILanguage(sharedStore.string(forKey: uiLanguageKey))
        }

        if deferHostBootstrap {
            startAsyncHostBootstrap(migrateFromAppGroup: true)
        }
        if self.deferLocalStoreIO {
            hydrateLocalPreferencesAsync()
        }
    }

    /// R44 Host F-08: Loads persisted preferences and runs optional App Group migration on the
    /// storage worker, delivering one versioned snapshot on MainActor without clobbering any
    /// intervening user edits made before bootstrap finished.
    private func applyAuthoritativeBootstrapOrFinalize(
        effectiveSnapshot: [String: Any],
        effectiveRevision: UInt64,
        allowTransientRetry: Bool,
        migrateFromAppGroup: Bool = false,
        legacyDefaults: UserDefaults? = nil,
        lockTimeout: TimeInterval? = 0.25,
        completion: (() -> Void)? = nil
    ) {
        if !self.userEditedAppearanceDuringBootstrap {
            let raw = (effectiveSnapshot[self.key] as? String) ?? AppearanceMode.system.rawValue
            let resolvedMode = AppearanceMode(rawValue: raw) ?? .system
            if self._currentMode != resolvedMode {
                self._currentMode = resolvedMode
            }
        }
        let isAuthoritative = self.sharedStore.hasAuthoritativeDiskSnapshot
        let isTransient = !isAuthoritative && self.sharedStore.isTransientlyUnavailable
        let maxRetries = max(0, self.maxBootstrapTransientRetriesForTesting ?? 3)

        if isTransient && allowTransientRetry && self.bootstrapTransientRetryAttempt < maxRetries {
            // R53 Q-03: Keep initial bootstrap and pending startup environment open across
            // transient/unstable reads and retry via the bounded refresh path instead of
            // permanently locking the process into an unavailable startup session.
            self.bootstrapTransientRetryAttempt += 1
            if !self.userEditedLanguageDuringBootstrap && !self.appliedInitialBootstrapSnapshot {
                self.lastObservedLanguage = LocalizationManager.persistedLaunchPreference()
            }
            let retryDelay = self.bootstrapTransientRetryDelayForTesting ?? (0.5 * Double(self.bootstrapTransientRetryAttempt))
            self.bootstrapRetryWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.appliedInitialBootstrapSnapshot else { return }
                self.bootstrapRetryWorkItem = nil
                self.startAsyncHostBootstrap(
                    migrateFromAppGroup: migrateFromAppGroup,
                    legacyDefaults: legacyDefaults,
                    lockTimeout: lockTimeout,
                    completion: completion
                )
            }
            self.bootstrapRetryWorkItem = work
            self.objectWillChange.send()
            self.onAsyncHostBootstrapAppliedForTesting?(effectiveSnapshot, effectiveRevision)
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, retryDelay), execute: work)
            return
        }

        self.bootstrapRetryWorkItem?.cancel()
        self.bootstrapRetryWorkItem = nil
        if !self.userEditedLanguageDuringBootstrap && !self.appliedInitialBootstrapSnapshot {
            if isAuthoritative {
                let rawSharedLang = effectiveSnapshot[self.uiLanguageKey] as? String
                let resolvedLanguage = Self.validatedUILanguage(rawSharedLang)
                if rawSharedLang != nil {
                    // R59 Q-F13: An explicit shared `uiLanguage` key (including explicit `"system"`)
                    // takes consistent precedence over a stale `AppleLanguages` launch value
                    // regardless of whether `AppleLanguages` or the shared plist finished reading first.
                    self.sharedBootstrapHadExplicitLanguageKey = true
                    self.sharedBootstrapHadExplicitLanguageOverride = (resolvedLanguage != "system")
                    self.pendingDeferredAppleLanguagesReconciliation = false
                    self.reconciledLanguageFromAbsentSharedKey = nil
                    self.lastObservedLanguage = resolvedLanguage
                    self.applyLocalLanguage(resolvedLanguage)
                } else if !LocalizationManager.hasHydratedPersistedLaunchPreference(defaults: self.localStore) {
                    // R58 Q-02: Shared snapshot has NO explicit `uiLanguage` key and a slow
                    // `AppleLanguages` read is still in flight. Wait for the read to settle before
                    // clearing `AppleLanguages` unless the user edits language first.
                    self.pendingDeferredAppleLanguagesReconciliation = true
                    self.lastObservedLanguage = "system"
                    LocalizationManager.observeHydratedPersistedLaunchPreference(defaults: self.localStore) { [weak self] hydratedLang in
                        self?.reconcileLateHydratedLaunchLanguage(hydratedLang)
                    }
                } else {
                    let hydrated = LocalizationManager.cachedPersistedLaunchPreference(defaults: self.localStore)
                    if hydrated != "system" {
                        self.reconciledLanguageFromAbsentSharedKey = hydrated
                        self.lastObservedLanguage = hydrated
                        LocalizationManager.reconcileDeferredLaunchPreference(hydrated, defaults: self.localStore)
                    } else {
                        self.reconciledLanguageFromAbsentSharedKey = nil
                        self.lastObservedLanguage = "system"
                        self.applyLocalLanguage("system")
                    }
                }
            } else {
                // R50 F-01: When the shared plist is damaged, oversized, or remains unreadable
                // after retries, preserve the persisted `AppleLanguages` override and live
                // runtime bundle instead of resetting the process to `"system"`.
                self.lastObservedLanguage = LocalizationManager.persistedLaunchPreference()
            }
        }
        self.appliedInitialBootstrapSnapshot = true
        let effectiveDiagSettings = Self.diagnosticSettings(from: effectiveSnapshot)
        self.lastObservedSettings = effectiveDiagSettings.mapValues { String(describing: $0) }
        if let pendingEnv = self.pendingStartupSessionEnvironment {
            self.pendingStartupSessionEnvironment = nil
            if isAuthoritative {
                var updatedEnv = pendingEnv
                updatedEnv["languagePreference"] = Self.validatedUILanguage(effectiveSnapshot[self.uiLanguageKey] as? String)
                // R59 Q-F21: Use `"bundle-default"` (not `"system"`) when activeLanguage is nil,
                // matching DiagnosticEnvironment snapshot builders and sanitizer allowlist.
                updatedEnv["activeLanguage"] = LocalizationManager.activeLanguage ?? "bundle-default"
                self.history?.startSession(
                    settings: effectiveDiagSettings,
                    environment: updatedEnv,
                    locallyEditedKeys: self.locallyEditedKeysBeforeBootstrap
                )
            } else {
                self.history?.recordUnavailableStartup(environment: pendingEnv)
            }
        }
        self.objectWillChange.send()
        self.onAsyncHostBootstrapAppliedForTesting?(effectiveSnapshot, effectiveRevision)
        completion?()
    }

    func startAsyncHostBootstrap(
        migrateFromAppGroup: Bool,
        legacyDefaults: UserDefaults? = nil,
        lockTimeout: TimeInterval? = 0.25,
        completion: (() -> Void)? = nil
    ) {
        let historyStore = self.history
        sharedStore.bootstrapFromDiskAsync(
            migrateFromAppGroup: migrateFromAppGroup,
            legacyDefaults: legacyDefaults,
            lockTimeout: lockTimeout,
            onMigration: { key, value in
                historyStore?.record(
                    key: key,
                    oldValue: DiagnosticSettings.defaults[key],
                    newValue: DiagnosticSettings.effectiveValue(value, key: key),
                    source: .migration,
                    oldWasDefault: true
                )
            },
            completion: { [weak self] snapshot, revision in
                guard let self else {
                    completion?()
                    return
                }
                // R45 F-08: Prefer the freshest cached snapshot/revision when a local Settings edit
                // landed after the bootstrap worker captured `snapshot` and before MainActor delivery.
                let (latestCached, latestRevision) = self.sharedStore.cachedSnapshotWithRevision()
                let effectiveSnapshot = latestRevision > revision ? latestCached : snapshot
                let effectiveRevision = max(latestRevision, revision)
                self.applyAuthoritativeBootstrapOrFinalize(
                    effectiveSnapshot: effectiveSnapshot,
                    effectiveRevision: effectiveRevision,
                    allowTransientRetry: true,
                    migrateFromAppGroup: migrateFromAppGroup,
                    legacyDefaults: legacyDefaults,
                    lockTimeout: lockTimeout,
                    completion: completion
                )
            }
        )
    }

    internal func recordSyncFailureForTesting() {
        recordSyncOutcome(false)
    }

    private func recordSyncOutcome(_ saved: Bool) {
        guard reportSaveFailures else { return }
        let update = { [weak self] in
            guard let self else { return }
            if saved {
                self.lastSaveFailureIncident = nil
            } else if self.lastSaveFailureIncident == nil {
                // QS-08: Capture failure from cached in-memory preferences so a stalled/unreadable
                // preferences directory never blocks the main thread on synchronous disk reads.
                self.lastSaveFailureIncident = ErrorFeedback.capture(
                    .relaunch,
                    reason: .operationFailed,
                    stage: "preference-save",
                    useCachedPreferences: true
                )
            }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    /// Coalesces rapid preference changes into a single non-blocking background disk write
    /// so cross-process `flock` contention never freezes the UI thread (H7-12, QS-16).
    private func scheduleSyncToSharedStore(skipBaselineSync: Bool = false) {
        if !skipBaselineSync {
            syncObservedBaselinesAfterLocalWrite()
        }
        pendingSyncWorkItem?.cancel()
        weak var weakItem: DispatchWorkItem?
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Clear pendingSyncWorkItem once this matching debounce fires so completed saves
            // no longer look pending at quit (Q10-11), while preserving any newer scheduled item.
            if let current = weakItem, self.pendingSyncWorkItem === current {
                self.pendingSyncWorkItem = nil
            }
            self.sharedStore.synchronizeAsync { [weak self] saved in
                self?.recordSyncOutcome(saved)
            }
        }
        weakItem = workItem
        pendingSyncWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + syncDebounceInterval, execute: workItem)
    }

    /// Separate persistence outcome for the shared preference plist vs diagnostic settings history (Q11-07).
    public struct SharedPreferenceFlushResult: Equatable {
        public let preferencesSaved: Bool
        public let historySaved: Bool
        public let historyUnreadableOnDisk: Bool
    }

    /// True when the preference plist itself has queued/unflushed edits.
    public var hasPendingPreferencePlistWrites: Bool {
        sharedStore.hasPendingDirtyWrites || pendingSyncWorkItem != nil
    }

    /// True when writable diagnostic history has pending writes OR an explicit user-initiated Clear
    /// is in flight (even while replacing an unreadable/future-schema file, Q11-07, Q13-19).
    public var hasPendingDiagnosticHistoryWrites: Bool {
        history?.hasPendingQuitBlockingWrites ?? false
    }

    /// True when debounced local UserDefaults writes (host window frame, Quick Look size/zoom/scroll)
    /// have not yet been persisted to the local store (R56 P2-01).
    public var hasPendingLocalPreferenceWrites: Bool {
        let hostPending: Bool = {
            hostWindowFrameLock.lock()
            defer { hostWindowFrameLock.unlock() }
            return hostWindowFramePersistenceSeq != hostWindowFramePersistedSeq || pendingHostWindowFrameWorkItem != nil
        }()
        if hostPending { return true }
        localPrefsLock.lock()
        defer { localPrefsLock.unlock() }
        return quickLookSizeWriteSeq != quickLookSizePersistedSeq
            || pendingQuickLookSizeWork != nil
            || zoomLevelWriteSeq != zoomLevelPersistedSeq
            || pendingZoomLevelWork != nil
            || scrollPositionsWriteSeq != scrollPositionsPersistedSeq
            || pendingScrollPositionsWork != nil
            || localStoreSyncPendingSeq > localStoreSyncedSeq
    }

    /// Returns true when local preference edits, shared preference plist edits, or writable
    /// settings history writes are queued and not yet confirmed on disk (H9-16, Q10-11, Q11-07, R56 P2-01).
    public var hasPendingSharedPreferenceWrites: Bool {
        hasPendingPreferencePlistWrites || hasPendingDiagnosticHistoryWrites || hasPendingLocalPreferenceWrites
    }

    /// Coalesces and flushes any debounced local UserDefaults writes (host window frame, Quick Look
    /// size, zoom level, and scroll positions) on their background queues under a bounded deadline (R56 P2-01).
    public func flushLocalPreferencesAsync(
        timeout: TimeInterval? = 1.0,
        completion: ((Bool) -> Void)? = nil
    ) {
        let needsHost: Bool = {
            hostWindowFrameLock.lock()
            defer { hostWindowFrameLock.unlock() }
            pendingHostWindowFrameWorkItem?.cancel()
            pendingHostWindowFrameWorkItem = nil
            return hostWindowFramePersistenceSeq != hostWindowFramePersistedSeq
        }()

        let (needsLocalPrefs, needsPendingSync): (Bool, Bool) = {
            localPrefsLock.lock()
            defer { localPrefsLock.unlock() }
            pendingQuickLookSizeWork?.cancel()
            pendingQuickLookSizeWork = nil
            pendingZoomLevelWork?.cancel()
            pendingZoomLevelWork = nil
            pendingScrollPositionsWork?.cancel()
            pendingScrollPositionsWork = nil
            let dirtyValues = quickLookSizeWriteSeq != quickLookSizePersistedSeq
                || zoomLevelWriteSeq != zoomLevelPersistedSeq
                || scrollPositionsWriteSeq != scrollPositionsPersistedSeq
            let dirtySync = localStoreSyncPendingSeq > localStoreSyncedSeq
            return (dirtyValues, dirtySync)
        }()

        if !needsHost && !needsLocalPrefs && !needsPendingSync {
            if let completion {
                if Thread.isMainThread { completion(true) }
                else { DispatchQueue.main.async { completion(true) } }
            }
            return
        }

        let settleLock = NSLock()
        var settled = false
        var timer: DispatchSourceTimer?
        func finishOnce(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            settleLock.unlock()
            activeTimer?.cancel()
            guard let completion else { return }
            if Thread.isMainThread { completion(ok) }
            else { DispatchQueue.main.async { completion(ok) } }
        }

        if let timeout {
            let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            watchdog.schedule(deadline: .now() + max(0.05, timeout))
            watchdog.setEventHandler {
                finishOnce(false)
            }
            settleLock.lock()
            timer = watchdog
            settleLock.unlock()
            watchdog.resume()
        }

        let group = DispatchGroup()
        let resultLock = NSLock()
        var hostOK = true
        var wroteAnyLocalStore = false

        if needsHost {
            group.enter()
            hostWindowFrameIOQueue.async {
                let outcome = self.persistHostWindowFrame(expectedSeq: nil)
                resultLock.lock()
                if !outcome.saved { hostOK = false }
                if outcome.wroteLocalStore { wroteAnyLocalStore = true }
                resultLock.unlock()
                group.leave()
            }
        }

        if needsLocalPrefs {
            group.enter()
            localPrefsIOQueue.async {
                let wroteSize = self.persistQuickLookSize(expectedSeq: nil)
                let wroteZoom = self.persistZoomLevel(expectedSeq: nil)
                let wroteScroll = self.persistScrollPositions(expectedSeq: nil)
                resultLock.lock()
                if wroteSize || wroteZoom || wroteScroll {
                    wroteAnyLocalStore = true
                }
                resultLock.unlock()
                group.leave()
            }
        }

        let customSync = localStoreSynchronizeForTesting
        group.notify(queue: localPrefsIOQueue) {
            resultLock.lock()
            let allWritesOK = hostOK
            let wroteThisFlush = wroteAnyLocalStore
            resultLock.unlock()
            guard allWritesOK else {
                finishOnce(false)
                return
            }
            self.localPrefsLock.lock()
            let targetSyncSeq = self.localStoreSyncPendingSeq
            let hasUnsyncedWrites = targetSyncSeq > self.localStoreSyncedSeq
            self.localPrefsLock.unlock()
            let shouldSync = wroteThisFlush || hasUnsyncedWrites || customSync != nil
            if shouldSync {
                let synced = customSync?() ?? self.localStore.synchronize()
                if synced {
                    self.localPrefsLock.lock()
                    if targetSyncSeq > self.localStoreSyncedSeq {
                        self.localStoreSyncedSeq = targetSyncSeq
                    }
                    self.localPrefsLock.unlock()
                }
                finishOnce(synced)
            } else {
                finishOnce(true)
            }
        }
    }

    @discardableResult
    private func flushLocalPreferencesSync() -> Bool {
        let needsHost: Bool = {
            hostWindowFrameLock.lock()
            defer { hostWindowFrameLock.unlock() }
            pendingHostWindowFrameWorkItem?.cancel()
            pendingHostWindowFrameWorkItem = nil
            return hostWindowFramePersistenceSeq != hostWindowFramePersistedSeq
        }()
        let (needsLocalPrefs, needsPendingSync): (Bool, Bool) = {
            localPrefsLock.lock()
            defer { localPrefsLock.unlock() }
            pendingQuickLookSizeWork?.cancel()
            pendingQuickLookSizeWork = nil
            pendingZoomLevelWork?.cancel()
            pendingZoomLevelWork = nil
            pendingScrollPositionsWork?.cancel()
            pendingScrollPositionsWork = nil
            let dirtyValues = quickLookSizeWriteSeq != quickLookSizePersistedSeq
                || zoomLevelWriteSeq != zoomLevelPersistedSeq
                || scrollPositionsWriteSeq != scrollPositionsPersistedSeq
            let dirtySync = localStoreSyncPendingSeq > localStoreSyncedSeq
            return (dirtyValues, dirtySync)
        }()
        guard needsHost || needsLocalPrefs || needsPendingSync else { return true }
        var ok = true
        var wroteLocalStore = false
        if needsHost {
            let outcome = hostWindowFrameIOQueue.sync { self.persistHostWindowFrame(expectedSeq: nil) }
            if !outcome.saved { ok = false }
            if outcome.wroteLocalStore { wroteLocalStore = true }
        }
        if needsLocalPrefs {
            let wroteLocal = localPrefsIOQueue.sync { () -> Bool in
                let a = self.persistQuickLookSize(expectedSeq: nil)
                let b = self.persistZoomLevel(expectedSeq: nil)
                let c = self.persistScrollPositions(expectedSeq: nil)
                return a || b || c
            }
            if wroteLocal { wroteLocalStore = true }
        }
        guard ok else { return false }
        localPrefsLock.lock()
        let targetSyncSeq = localStoreSyncPendingSeq
        let hasUnsyncedWrites = targetSyncSeq > localStoreSyncedSeq
        localPrefsLock.unlock()
        if wroteLocalStore || hasUnsyncedWrites || localStoreSynchronizeForTesting != nil {
            let synced = localStoreSynchronizeForTesting?() ?? localStore.synchronize()
            if synced {
                localPrefsLock.lock()
                if targetSyncSeq > localStoreSyncedSeq {
                    localStoreSyncedSeq = targetSyncSeq
                }
                localPrefsLock.unlock()
            }
            return synced
        }
        return true
    }

    /// True once deferred local `UserDefaults` scroll positions have finished hydrating (or
    /// immediately when `deferLocalStoreIO == false`) so callers can distinguish genuine absence
    /// from an unhydrated empty cache (R62 Q-F06).
    public var hasHydratedLocalScrollPositions: Bool {
        if !deferLocalStoreIO { return true }
        localPrefsLock.lock()
        defer { localPrefsLock.unlock() }
        return hasHydratedScrollPositionsFromDefaults
    }

    /// True once deferred local `UserDefaults` zoom preference has hydrated (or immediately when
    /// `deferLocalStoreIO == false`) so untouched windows can adopt late-arriving saved zoom (R62 H-F04).
    public var hasHydratedLocalZoomLevel: Bool {
        if !deferLocalStoreIO { return true }
        localPrefsLock.lock()
        defer { localPrefsLock.unlock() }
        return hasCachedZoomLevel
    }

    /// Force-flush shared preferences, deferred local preferences, and diagnostic history under ONE
    /// shared deadline, returning separate outcomes so an unreadable future-schema history file never
    /// falsely fails a successful preference save on relaunch or quit (Q10-05, H10-19, Q11-07, R56 P2-01, R62 Q-F03).
    public func flushSharedPreferencesDetailedAsync(
        timeout: TimeInterval? = nil,
        completion: @escaping (SharedPreferenceFlushResult) -> Void
    ) {
        pendingSyncWorkItem?.cancel()
        pendingSyncWorkItem = nil
        let deadlineUptime = timeout.map { ProcessInfo.processInfo.systemUptime + max(0.05, $0) }
        let settleLock = NSLock()
        var settled = false
        var confirmedPreferencesSaved: Bool? = nil
        var outerTimer: DispatchSourceTimer?
        let historyUnreadableAtStart = history?.isUnreadableExistingFile ?? false

        func isSettled() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            return settled
        }

        func finishOnce(_ result: SharedPreferenceFlushResult) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = outerTimer
            outerTimer = nil
            settleLock.unlock()
            t?.cancel()
            if Thread.isMainThread {
                completion(result)
            } else {
                DispatchQueue.main.async { completion(result) }
            }
        }

        if let timeout {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + max(0.05, timeout))
            timer.setEventHandler { [weak self] in
                settleLock.lock()
                let prefsSaved = confirmedPreferencesSaved ?? false
                settleLock.unlock()
                let unreadable = self?.history?.isUnreadableExistingFile ?? historyUnreadableAtStart
                finishOnce(SharedPreferenceFlushResult(preferencesSaved: prefsSaved, historySaved: false, historyUnreadableOnDisk: unreadable))
            }
            settleLock.lock()
            outerTimer = timer
            settleLock.unlock()
            timer.resume()
        }

        func remainingBudget() -> TimeInterval? {
            guard let deadlineUptime else { return nil }
            return deadlineUptime - ProcessInfo.processInfo.systemUptime
        }

        // R62 Q-F03: Drain late main-thread preference edits that arrived while an earlier
        // `synchronizeAsync` write was in flight so a flush never acknowledges revision A as
        // saved while a newer revision B remains dirty behind the 300ms debounce timer.
        func drainSharedAndLocalPreferences(pass: Int) {
            guard !isSettled() else { return }
            let runPassOnMain: () -> Void = { [weak self] in
                guard let self, !isSettled() else { return }
                self.pendingSyncWorkItem?.cancel()
                self.pendingSyncWorkItem = nil
                let sharedTimeout: TimeInterval?
                if let left = remainingBudget() {
                    if left <= 0.01 {
                        let clean = !self.hasPendingPreferencePlistWrites && !self.hasPendingLocalPreferenceWrites
                        settleLock.lock()
                        confirmedPreferencesSaved = clean
                        settleLock.unlock()
                        self.recordSyncOutcome(clean)
                        let unreadable = self.history?.isUnreadableExistingFile ?? historyUnreadableAtStart
                        finishOnce(SharedPreferenceFlushResult(preferencesSaved: clean, historySaved: false, historyUnreadableOnDisk: unreadable))
                        return
                    }
                    sharedTimeout = left
                } else {
                    sharedTimeout = nil
                }

                self.sharedStore.synchronizeAsync(timeout: sharedTimeout) { [weak self] saved in
                    guard let self, !isSettled() else { return }
                    DispatchQueue.main.async {
                        guard !isSettled() else { return }
                        if saved && self.hasPendingPreferencePlistWrites {
                            if pass < 16 {
                                if let left = remainingBudget(), left <= 0.02 {
                                    settleLock.lock()
                                    confirmedPreferencesSaved = false
                                    settleLock.unlock()
                                    self.recordSyncOutcome(false)
                                    let unreadable = self.history?.isUnreadableExistingFile ?? historyUnreadableAtStart
                                    finishOnce(SharedPreferenceFlushResult(preferencesSaved: false, historySaved: false, historyUnreadableOnDisk: unreadable))
                                } else {
                                    drainSharedAndLocalPreferences(pass: pass + 1)
                                }
                                return
                            }
                        }

                        let remainingForLocal: TimeInterval?
                        if let left = remainingBudget() {
                            if left <= 0 {
                                let combined = saved && !self.hasPendingPreferencePlistWrites && !self.hasPendingLocalPreferenceWrites
                                settleLock.lock()
                                confirmedPreferencesSaved = combined
                                settleLock.unlock()
                                self.recordSyncOutcome(combined)
                                let unreadable = self.history?.isUnreadableExistingFile ?? historyUnreadableAtStart
                                finishOnce(SharedPreferenceFlushResult(preferencesSaved: combined, historySaved: false, historyUnreadableOnDisk: unreadable))
                                return
                            }
                            remainingForLocal = left
                        } else {
                            remainingForLocal = nil
                        }

                        self.flushLocalPreferencesAsync(timeout: remainingForLocal) { [weak self] localOK in
                            guard let self, !isSettled() else { return }
                            DispatchQueue.main.async {
                                guard !isSettled() else { return }
                                // Recheck after local flush in case another shared or local edit arrived in flight.
                                if saved && localOK && (self.hasPendingPreferencePlistWrites || self.hasPendingLocalPreferenceWrites) {
                                    if pass < 16 {
                                        if let left = remainingBudget(), left <= 0.02 {
                                            settleLock.lock()
                                            confirmedPreferencesSaved = false
                                            settleLock.unlock()
                                            self.recordSyncOutcome(false)
                                            let unreadable = self.history?.isUnreadableExistingFile ?? historyUnreadableAtStart
                                            finishOnce(SharedPreferenceFlushResult(preferencesSaved: false, historySaved: false, historyUnreadableOnDisk: unreadable))
                                        } else {
                                            drainSharedAndLocalPreferences(pass: pass + 1)
                                        }
                                        return
                                    }
                                }

                                let combinedPrefsSaved = saved && localOK && !self.hasPendingPreferencePlistWrites && !self.hasPendingLocalPreferenceWrites
                                settleLock.lock()
                                confirmedPreferencesSaved = combinedPrefsSaved
                                settleLock.unlock()
                                self.recordSyncOutcome(combinedPrefsSaved)

                                guard let history = self.history else {
                                    finishOnce(SharedPreferenceFlushResult(preferencesSaved: combinedPrefsSaved, historySaved: true, historyUnreadableOnDisk: false))
                                    return
                                }
                                let remainingForHistory: TimeInterval?
                                if let left = remainingBudget() {
                                    if left <= 0 {
                                        finishOnce(SharedPreferenceFlushResult(preferencesSaved: combinedPrefsSaved, historySaved: false, historyUnreadableOnDisk: history.isUnreadableExistingFile))
                                        return
                                    }
                                    remainingForHistory = left
                                } else {
                                    remainingForHistory = nil
                                }
                                history.flushAsync(timeout: remainingForHistory) { historyOK in
                                    DispatchQueue.main.async {
                                        guard !isSettled() else { return }
                                        if combinedPrefsSaved && (self.hasPendingPreferencePlistWrites || self.hasPendingLocalPreferenceWrites) {
                                            if pass < 16 {
                                                if let left = remainingBudget(), left <= 0.02 {
                                                    finishOnce(SharedPreferenceFlushResult(preferencesSaved: false, historySaved: historyOK, historyUnreadableOnDisk: history.isUnreadableExistingFile))
                                                } else {
                                                    drainSharedAndLocalPreferences(pass: pass + 1)
                                                }
                                                return
                                            }
                                            finishOnce(SharedPreferenceFlushResult(preferencesSaved: false, historySaved: historyOK, historyUnreadableOnDisk: history.isUnreadableExistingFile))
                                            return
                                        }
                                        finishOnce(SharedPreferenceFlushResult(
                                            preferencesSaved: combinedPrefsSaved,
                                            historySaved: historyOK,
                                            historyUnreadableOnDisk: history.isUnreadableExistingFile
                                        ))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if Thread.isMainThread {
                runPassOnMain()
            } else {
                DispatchQueue.main.async(execute: runPassOnMain)
            }
        }

        drainSharedAndLocalPreferences(pass: 0)
    }

    /// Force-flush any pending shared preference writes and settings history to disk asynchronously
    /// under ONE shared deadline so slow history I/O can never hang quit or restart (Q10-05, H10-19).
    public func flushSharedPreferencesAsync(timeout: TimeInterval? = nil, completion: @escaping (Bool) -> Void) {
        flushSharedPreferencesDetailedAsync(timeout: timeout) { result in
            completion(result.preferencesSaved && result.historySaved)
        }
    }

    /// Force-flush any pending shared and deferred local preference writes to disk immediately.
    /// Returns true if shared and local preferences were persisted (or there were no pending writes).
    @discardableResult
    public func flushSharedPreferences() -> Bool {
        pendingSyncWorkItem?.cancel()
        pendingSyncWorkItem = nil
        let saved = sharedStore.synchronize()
        let localSaved = flushLocalPreferencesSync()
        let combined = saved && localSaved
        recordSyncOutcome(combined)
        history?.flush()
        return combined
    }

    /// Retries persisting pending dirty settings without relaunching the application (H15).
    @discardableResult
    public func retrySaveSharedPreferences() -> Bool {
        flushSharedPreferences()
    }

    /// Async retry variant used by UI buttons so retries never stall the main thread (H7-12).
    public func retrySaveSharedPreferencesAsync(completion: ((Bool) -> Void)? = nil) {
        flushSharedPreferencesAsync { saved in
            completion?(saved)
        }
    }
    
    /// Single validated snapshot of shared preferences (including pending local dirty edits) so
    /// callers reading multiple settings perform at most one disk validation (Q13-18).
    func sharedSnapshot() -> [String: Any] {
        sharedStore.snapshot()
    }

    /// Returns the last validated in-memory preference snapshot with ZERO disk I/O so Quick Look
    /// UI preparation and render setup never block behind a slow preference store (Q23-05).
    func cachedSharedSnapshot() -> [String: Any] {
        sharedStore.cachedSnapshot()
    }

    /// Returns the validated in-memory preference snapshot along with its monotonic revision
    /// with ZERO disk I/O so callers can detect late disk refreshes without looping (Q26-01).
    func cachedSharedSnapshotWithRevision() -> (snapshot: [String: Any], revision: UInt64) {
        sharedStore.cachedSnapshotWithRevision()
    }

    static func diagnosticSettings(from snapshot: [String: Any]) -> [String: Any] {
        var values = DiagnosticSettings.defaults
        for key in values.keys {
            values[key] = DiagnosticSettings.effectiveValue(snapshot[key], key: key)
        }
        return values
    }

    /// A snapshot includes only settings, never document state or paths.
    var diagnosticSettings: [String: Any] {
        Self.diagnosticSettings(from: sharedStore.snapshot())
    }

    /// Validated in-memory diagnostic settings with ZERO disk I/O so main-thread incident
    /// capture never blocks on a stalled preference store (Q24-06).
    var cachedDiagnosticSettings: [String: Any] {
        Self.diagnosticSettings(from: sharedStore.cachedSnapshot())
    }

    /// Validated in-memory UI language preference with ZERO disk I/O (Q24-06).
    var cachedUILanguage: String {
        Self.validatedUILanguage(sharedStore.cachedSnapshot()[uiLanguageKey] as? String)
    }

    /// Validated in-memory cached view getters with ZERO synchronous disk I/O (R42 Host F-09).
    var cachedContentsSide: ContentsSidebarSide {
        ContentsSidebarSide(rawValue: sharedStore.cachedSnapshot()[contentsSideKey] as? String ?? "right") ?? .right
    }
    var cachedBaseFontSize: Double {
        Self.validatedBaseFontSize(sharedStore.cachedSnapshot()[baseFontSizeKey])
    }
    var cachedFinderPaneFontSize: Double {
        Self.validatedFinderPaneFontSize(sharedStore.cachedSnapshot()[finderPaneFontSizeKey])
    }
    var cachedCodeHighlightTheme: String {
        Self.validatedCodeHighlightTheme(sharedStore.cachedSnapshot()[codeHighlightThemeKey])
    }
    var cachedEnableMermaid: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[enableMermaidKey], defaultValue: true)
    }
    var cachedEnableKatex: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[enableKatexKey], defaultValue: true)
    }
    var cachedEnableEmoji: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[enableEmojiKey], defaultValue: true)
    }
    var cachedEnableTypst: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[enableTypstKey], defaultValue: true)
    }
    var cachedCollapseBlockquotesByDefault: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[collapseBlockquotesByDefaultKey], defaultValue: false)
    }
    var cachedShowLineNumbers: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[showLineNumbersKey], defaultValue: false)
    }
    var cachedShowCopyButtons: Bool {
        Self.validatedBool(sharedStore.cachedSnapshot()[showCopyButtonsKey], defaultValue: true)
    }
    var cachedDefaultCopyFormat: DefaultCopyFormat {
        DefaultCopyFormat(rawValue: sharedStore.cachedSnapshot()[defaultCopyFormatKey] as? String ?? DefaultCopyFormat.richText.rawValue) ?? .richText
    }

    /// Coherent in-memory snapshot of rendering settings with ZERO synchronous disk I/O so SwiftUI
    /// scene updates and `MarkdownWebView.executeRender` never block the main thread on stalled storage (H-07).
    struct RenderPreferencesSnapshot: Equatable {
        let appearanceMode: AppearanceMode
        let baseFontSize: Double
        let enableMermaid: Bool
        let enableKatex: Bool
        let enableEmoji: Bool
        let enableTypst: Bool
        let codeHighlightTheme: String
        let collapseBlockquotesByDefault: Bool
        let showLineNumbers: Bool
        let showCopyButtons: Bool
        let defaultCopyFormat: DefaultCopyFormat
        let contentsSide: ContentsSidebarSide
        let uiLanguage: String
    }

    func cachedRenderPreferencesSnapshot() -> RenderPreferencesSnapshot {
        let snap = sharedStore.cachedSnapshot()
        let mode = AppearanceMode(rawValue: snap[key] as? String ?? "system") ?? _currentMode
        return RenderPreferencesSnapshot(
            appearanceMode: mode,
            baseFontSize: Self.validatedBaseFontSize(snap[baseFontSizeKey]),
            enableMermaid: Self.validatedBool(snap[enableMermaidKey], defaultValue: true),
            enableKatex: Self.validatedBool(snap[enableKatexKey], defaultValue: true),
            enableEmoji: Self.validatedBool(snap[enableEmojiKey], defaultValue: true),
            enableTypst: Self.validatedBool(snap[enableTypstKey], defaultValue: true),
            codeHighlightTheme: Self.validatedCodeHighlightTheme(snap[codeHighlightThemeKey]),
            collapseBlockquotesByDefault: Self.validatedBool(snap[collapseBlockquotesByDefaultKey], defaultValue: false),
            showLineNumbers: Self.validatedBool(snap[showLineNumbersKey], defaultValue: false),
            showCopyButtons: Self.validatedBool(snap[showCopyButtonsKey], defaultValue: true),
            defaultCopyFormat: DefaultCopyFormat(rawValue: snap[defaultCopyFormatKey] as? String ?? DefaultCopyFormat.richText.rawValue) ?? .richText,
            contentsSide: ContentsSidebarSide(rawValue: snap[contentsSideKey] as? String ?? "right") ?? .right,
            uiLanguage: Self.validatedUILanguage(snap[uiLanguageKey] as? String)
        )
    }

    private var lastObservedSettings: [String: String] = [:]
    private var lastObservedLanguage: String?
    /// Hooks allowing tests to observe local and external language application without writing `UserDefaults.standard` (S2-31).
    var applyLocalLanguage: (String) -> Void = {
        LocalizationManager.apply(languageCode: $0)
        LocalizationManager.applyAppleLanguages(for: $0)
    }
    var applyObservedLanguage: (String) -> Void = { LocalizationManager.apply(languageCode: $0) }
    var onAsyncRefreshRevisionEvaluatedForTesting: ((_ refreshedRev: UInt64, _ latestRev: UInt64, _ superseded: Bool) -> Void)?

    private static let allowedUILanguages: Set<String> = ["system", "en", "zh", "zh-Hans", "de", "fr", "es", "ar"]

    static func validatedUILanguage(_ raw: String?) -> String {
        guard let raw, allowedUILanguages.contains(raw) else { return "system" }
        return raw
    }

    /// Maps equivalent Simplified Chinese spellings (`zh-Hans` / `zh`) to the single canonical
    /// Settings picker identifier (`zh`) while keeping bundle lookup on `zh-Hans` (H8-28).
    public static func canonicalPickerLanguage(_ raw: String?) -> String {
        let validated = validatedUILanguage(raw)
        return validated == "zh-Hans" ? "zh" : validated
    }

    @discardableResult
    private func applyObservedSnapshot(_ snap: [String: Any]) -> Bool {
        let currentSettings = Self.diagnosticSettings(from: snap)
        let normalized = currentSettings.mapValues { String(describing: $0) }
        let changed = !lastObservedSettings.isEmpty && normalized != lastObservedSettings
        lastObservedSettings = normalized
        history?.observe(settings: currentSettings)

        // Apply validated externally changed uiLanguage to LocalizationManager before notifying views,
        // without feeding it back into sharedStore or reverting to `"system"` when disk prefs are unavailable.
        var languageChanged = false
        if sharedStore.hasAuthoritativeDiskSnapshot {
            let rawLang = snap[uiLanguageKey] as? String
            let currentLanguage: String
            if let rawLang {
                reconciledLanguageFromAbsentSharedKey = nil
                currentLanguage = Self.validatedUILanguage(rawLang)
            } else if let reconciled = reconciledLanguageFromAbsentSharedKey {
                currentLanguage = reconciled
            } else {
                currentLanguage = "system"
            }
            languageChanged = lastObservedLanguage != nil && lastObservedLanguage != currentLanguage
            if languageChanged {
                applyObservedLanguage(currentLanguage)
            }
            lastObservedLanguage = currentLanguage
        }

        // Keep the @Published theme and SwiftUI observers in sync with any external write.
        let mode = AppearanceMode(rawValue: snap[key] as? String ?? "system") ?? .system
        let modeChanged = (mode != _currentMode)
        if modeChanged {
            _currentMode = mode
        } else if changed {
            objectWillChange.send()
        }
        return changed || languageChanged || modeChanged
    }

    @discardableResult
    func applyCachedSnapshot(_ snap: [String: Any]) -> Bool {
        applyObservedSnapshot(snap)
    }

    @discardableResult
    func observePreferenceChanges() -> [String: Any] {
        let snap = sharedStore.snapshot()
        _ = applyObservedSnapshot(snap)
        return snap
    }

    /// Applies the current in-memory cached snapshot immediately with ZERO disk I/O so Quick Look
    /// preparation never blocks before arming its document read deadline, and schedules a bounded
    /// off-main disk refresh that invokes `onRefreshed` once if settings changed (Q22-15).
    @discardableResult
    func observePreferenceChangesNonBlocking(
        timeout: TimeInterval = 2.0,
        onRefreshed: (([String: Any]) -> Void)? = nil
    ) -> [String: Any] {
        observePreferenceChangesNonBlockingWithRevision(timeout: timeout) { refreshedSnap, _ in
            onRefreshed?(refreshedSnap)
        }.snapshot
    }

    /// Non-blocking preference observation returning the monotonic snapshot revision for both the
    /// initial cached snapshot and any asynchronous disk refresh so late disk reads that settle
    /// after `timeout` never cause endless re-render loops (Q26-01).
    @discardableResult
    func observePreferenceChangesNonBlockingWithRevision(
        timeout: TimeInterval = 2.0,
        onRefreshed: (([String: Any], UInt64) -> Void)? = nil
    ) -> (snapshot: [String: Any], revision: UInt64) {
        let cached = sharedStore.cachedSnapshotWithRevision()
        _ = applyObservedSnapshot(cached.snapshot)
        sharedStore.refreshAsyncWithRevision(timeout: timeout) { [weak self] changed, refreshedSnap, refreshedRev, timedOut in
            guard let self, !timedOut else { return }
            // F-06: Recheck the live store revision on the main thread before applying any
            // observation side effect (language bundle switch, diagnostic history) so a queued
            // callback from an earlier read never reverses a newer local user selection.
            let latest = self.sharedStore.cachedSnapshotWithRevision()
            let effectiveSnap: [String: Any]
            let effectiveRev: UInt64
            let supersededByNewer: Bool
            if refreshedRev < latest.revision {
                effectiveSnap = latest.snapshot
                effectiveRev = latest.revision
                supersededByNewer = true
            } else {
                effectiveSnap = refreshedSnap
                effectiveRev = refreshedRev
                supersededByNewer = false
            }
            self.onAsyncRefreshRevisionEvaluatedForTesting?(refreshedRev, latest.revision, supersededByNewer)
            if !self.appliedInitialBootstrapSnapshot && self.sharedStore.hasAuthoritativeDiskSnapshot {
                self.applyAuthoritativeBootstrapOrFinalize(
                    effectiveSnapshot: effectiveSnap,
                    effectiveRevision: effectiveRev,
                    allowTransientRetry: false
                )
            }
            let appliedChange = self.applyObservedSnapshot(effectiveSnap)
            if (changed && !supersededByNewer) || appliedChange {
                onRefreshed?(effectiveSnap, effectiveRev)
            }
        }
        return cached
    }

    private func syncObservedBaselinesAfterLocalWrite(from snapshot: [String: Any]? = nil, language: String? = nil) {
        // QS-16: Use the in-memory cached snapshot (ZERO synchronous disk I/O) so local UI/toolbar
        // mutations never stall on a slow home volume; external changes sync via bounded async refresh.
        let snap = snapshot ?? sharedStore.cachedSnapshot()
        if let language {
            lastObservedLanguage = Self.validatedUILanguage(language)
        }
        lastObservedSettings = Self.diagnosticSettings(from: snap).mapValues { String(describing: $0) }
    }

    private func recordSetting(key: String, newValue: Any, source: SettingChangeSource, beforeSnapshot: [String: Any]? = nil) {
        if !appliedInitialBootstrapSnapshot {
            locallyEditedKeysBeforeBootstrap.insert(key)
        }
        guard let history else { return }
        let snap = beforeSnapshot ?? sharedStore.cachedSnapshot()
        let raw = snap[key]
        history.record(key: key, oldValue: DiagnosticSettings.effectiveValue(raw, key: key),
                       newValue: DiagnosticSettings.effectiveValue(newValue, key: key),
                       source: source, oldWasDefault: DiagnosticSettings.usesDefault(raw, key: key))
    }

    func setAppearance(_ mode: AppearanceMode, source: SettingChangeSource) {
        userEditedAppearanceDuringBootstrap = true
        // QS-16: Capture old and new cached values in ONE serialized in-memory mutation with ZERO
        // synchronous filesystem reads on the main thread, then refresh external changes asynchronously.
        let (before, after) = sharedStore.setReturningSnapshots(mode.rawValue, forKey: key)
        recordSetting(key: key, newValue: mode.rawValue, source: source, beforeSnapshot: before)
        _currentMode = mode
        syncObservedBaselinesAfterLocalWrite(from: after)
        scheduleSyncToSharedStore(skipBaselineSync: true)
    }

    private let maxScrollPositions = 100
    
    private struct ScrollPosition {
        let path: String
        let scrollY: Double
        
        init(path: String, scrollY: Double) {
            self.path = path
            self.scrollY = scrollY
        }
        
        init?(dict: [String: Any]) {
            guard let path = dict["path"] as? String,
                  let scrollY = dict["scrollY"] as? Double else {
                return nil
            }
            self.path = path
            self.scrollY = scrollY
        }
        
        func toDictionary() -> [String: Any] {
            return ["path": path, "scrollY": scrollY]
        }
    }
    
    private var scrollPositions: [ScrollPosition] {
        get {
            if deferLocalStoreIO {
                localPrefsLock.lock()
                let v = cachedScrollPositions
                localPrefsLock.unlock()
                return v
            }

            let array = (localStoreArrayReaderForTesting?(scrollPositionsKey) ?? localStore.array(forKey: scrollPositionsKey)) as? [[String: Any]] ?? []
            let parsed = array.compactMap { ScrollPosition(dict: $0) }
            localPrefsLock.lock()
            cachedScrollPositions = parsed
            hasCachedScrollPositions = true
            localPrefsLock.unlock()
            return parsed
        }
        set {
            localPrefsLock.lock()
            cachedScrollPositions = newValue
            hasCachedScrollPositions = true
            scrollPositionsDirty = true
            localPrefsLock.unlock()
            if deferLocalStoreIO {
                scheduleLocalScrollPositionsWrite(newValue)
            } else {
                let array = newValue.map { $0.toDictionary() }
                if let observer = localStoreWriteObserverForTesting { observer(scrollPositionsKey, array) }
                else { localStore.set(array, forKey: scrollPositionsKey) }
            }
        }
    }
    
    public func getScrollPosition(for filePath: String) -> Double? {
        return scrollPositions.first { $0.path == filePath }?.scrollY
    }
    
    public func setScrollPosition(for filePath: String, value: Double) {
        if deferLocalStoreIO {
            // R61 Q-F06: Mutate the deferred scrollPositions cache and dirty flag inside ONE
            // critical section shared with hydration so a close callback can never overwrite
            // concurrently hydrated legacy positions from other documents.
            localPrefsLock.lock()
            var positions = cachedScrollPositions
            positions.removeAll { $0.path == filePath }
            positions.insert(ScrollPosition(path: filePath, scrollY: value), at: 0)
            if positions.count > maxScrollPositions {
                positions = Array(positions.prefix(maxScrollPositions))
            }
            cachedScrollPositions = positions
            hasCachedScrollPositions = true
            scrollPositionsDirty = true
            localPrefsLock.unlock()
            scheduleLocalScrollPositionsWrite(positions)
            return
        }
        var positions = scrollPositions

        positions.removeAll { $0.path == filePath }
        positions.insert(ScrollPosition(path: filePath, scrollY: value), at: 0)

        if positions.count > maxScrollPositions {
            positions = Array(positions.prefix(maxScrollPositions))
        }

        scrollPositions = positions
    }
    
    public func clearScrollPositions() {
        localPrefsLock.lock()
        cachedScrollPositions = []
        hasCachedScrollPositions = true
        scrollPositionsDirty = true
        scrollPositionsClearedBeforeHydration = true
        localPrefsLock.unlock()
        if deferLocalStoreIO {
            scheduleLocalScrollPositionsWrite([])
        } else {
            if let observer = localStoreWriteObserverForTesting { observer(scrollPositionsKey, nil) }
            else { localStore.removeObject(forKey: scrollPositionsKey) }
        }
    }
    
    // Helper to apply appearance to a view
    public func apply(to view: NSView) {
        if let appearance = currentMode.nsAppearance {
            view.appearance = appearance
        } else {
            view.appearance = nil // Reset to system
        }
    }
}
