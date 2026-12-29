import AppKit
import Foundation

/// User preference governing Control-Tab most-recently-used tab switching.
/// Hydrates `UserDefaults.standard` off-main into a process-local cache so main-thread menu
/// reconciliation and event dispatch never block on stalled `cfprefsd` (R58 Q-04).
enum TabMRUSwitching {
    static let preferenceKey = "switchTabsInRecentlyUsedOrder"
    static let defaultEnabled = true
    static let preferenceChangedNotification = Notification.Name("FluxMarkdown.tabMRUSwitchingChanged")

    private static let lock = NSLock()
    private static let ioQueue = DispatchQueue(label: "com.xykong.Markdown.TabMRUSwitching.IO", qos: .utility)
    private static var cachedByStore: [ObjectIdentifier: Bool] = [:]
    private static var explicitWriteByStore: Set<ObjectIdentifier> = []
    private static var hydrationScheduledStores: Set<ObjectIdentifier> = []
    private static var pendingWriteSequence: UInt64 = 0
    private static var completedWriteSequence: UInt64 = 0
    private static var flushWaiters: [(targetSeq: UInt64, completion: (Bool) -> Void)] = []
    /// Optional test seams for off-main hydration & persistence verification (R58 Q-04).
    internal static var readerForTesting: ((UserDefaults) -> Bool?)?
    internal static var writerForTesting: ((UserDefaults, Bool) -> Void)?

    static var hasPendingPersistence: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingWriteSequence > completedWriteSequence
    }

    static func waitForPendingPersistenceAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        lock.lock()
        let targetSeq = pendingWriteSequence
        if completedWriteSequence >= targetSeq {
            lock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        func finish(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer
            timer = nil
            settleLock.unlock()
            t?.cancel()
            DispatchQueue.main.async { completion(ok) }
        }
        flushWaiters.append((targetSeq: targetSeq, completion: finish))
        lock.unlock()

        let work = DispatchWorkItem { finish(false) }
        settleLock.lock()
        if !settled {
            timer = work
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: work)
        } else {
            settleLock.unlock()
        }
    }

    static func hydrateAsync(in store: UserDefaults = .standard, completion: ((Bool) -> Void)? = nil) {
        let storeID = ObjectIdentifier(store)
        lock.lock()
        if let cached = cachedByStore[storeID] {
            lock.unlock()
            if let completion { DispatchQueue.main.async { completion(cached) } }
            return
        }
        hydrationScheduledStores.insert(storeID)
        let reader = readerForTesting
        lock.unlock()

        ioQueue.async {
            let loaded: Bool
            if let reader {
                loaded = reader(store) ?? defaultEnabled
            } else {
                loaded = store.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
            }
            var shouldNotify = false
            var effective = loaded
            lock.lock()
            if explicitWriteByStore.contains(storeID), let explicit = cachedByStore[storeID] {
                effective = explicit
            } else {
                let prev = cachedByStore[storeID] ?? defaultEnabled
                cachedByStore[storeID] = loaded
                shouldNotify = (loaded != prev)
            }
            lock.unlock()
            if shouldNotify || completion != nil {
                DispatchQueue.main.async {
                    if shouldNotify {
                        NotificationCenter.default.post(name: preferenceChangedNotification, object: nil)
                    }
                    completion?(effective)
                }
            }
        }
    }

    static func isEnabled(in store: UserDefaults = .standard) -> Bool {
        let storeID = ObjectIdentifier(store)
        lock.lock()
        if let cached = cachedByStore[storeID] {
            lock.unlock()
            return cached
        }
        if store === UserDefaults.standard {
            let shouldHydrate = !hydrationScheduledStores.contains(storeID)
            if shouldHydrate {
                hydrationScheduledStores.insert(storeID)
            }
            lock.unlock()
            if shouldHydrate {
                hydrateAsync(in: store)
            }
            return defaultEnabled
        }
        lock.unlock()
        return store.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
    }

    static func setEnabled(_ enabled: Bool, in store: UserDefaults = .standard) {
        let storeID = ObjectIdentifier(store)
        lock.lock()
        let prev = cachedByStore[storeID] ?? defaultEnabled
        cachedByStore[storeID] = enabled
        explicitWriteByStore.insert(storeID)
        pendingWriteSequence &+= 1
        let seq = pendingWriteSequence
        let writer = writerForTesting
        lock.unlock()

        ioQueue.async {
            if let writer {
                writer(store, enabled)
            } else {
                store.set(enabled, forKey: preferenceKey)
            }
            var toNotify: [(Bool) -> Void] = []
            lock.lock()
            if seq > completedWriteSequence {
                completedWriteSequence = seq
            }
            var remaining: [(targetSeq: UInt64, completion: (Bool) -> Void)] = []
            for waiter in flushWaiters {
                if completedWriteSequence >= waiter.targetSeq {
                    toNotify.append(waiter.completion)
                } else {
                    remaining.append(waiter)
                }
            }
            flushWaiters = remaining
            lock.unlock()
            for cb in toNotify { cb(true) }
        }

        if enabled != prev {
            if Thread.isMainThread {
                NotificationCenter.default.post(name: preferenceChangedNotification, object: nil)
            } else {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: preferenceChangedNotification, object: nil)
                }
            }
        }
    }

    /// Resets in-memory cache state for isolated unit tests.
    internal static func resetCacheForTesting(store: UserDefaults? = nil) {
        lock.lock()
        if let store {
            let id = ObjectIdentifier(store)
            cachedByStore.removeValue(forKey: id)
            explicitWriteByStore.remove(id)
            hydrationScheduledStores.remove(id)
        } else {
            cachedByStore.removeAll()
            explicitWriteByStore.removeAll()
            hydrationScheduledStores.removeAll()
        }
        readerForTesting = nil
        writerForTesting = nil
        lock.unlock()
    }
}

/// Pure, deterministic MRU ordering and hold-modifier session state machine.
/// Tracks recency globally per tab identity and projects live membership on demand
/// so window splits, merges, drags, reorders, and closes never drift out of sync.
struct TabMRUOrdering<ID: Hashable> {
    struct Session: Equatable {
        var snapshot: [ID]
        var cursor: Int
        var origin: ID
        var cursorInvalidatedByClose: Bool = false
    }

    private var sequence: UInt64 = 0
    private var lastActivated: [ID: UInt64] = [:]
    private(set) var session: Session?

    mutating func recordActivation(_ id: ID) {
        session = nil
        sequence &+= 1
        lastActivated[id] = sequence
    }

    /// Records a tab close while keeping the MRU hold-modifier cursor sound when the currently
    /// highlighted tab closes: rebases onto the actual selected window if supplied and still in
    /// the snapshot, otherwise marks the cursor invalidated so releasing Control never commits an
    /// unvisited successor tab as most recently used while a subsequent step still rebases onto
    /// AppKit's actual selected tab without skipping remaining tabs (Q22-58).
    mutating func recordClose(_ id: ID, actualSelected: ID? = nil) {
        lastActivated.removeValue(forKey: id)
        guard var current = session else { return }
        guard let removedIndex = current.snapshot.firstIndex(of: id) else { return }
        let closedActiveCursor = !current.cursorInvalidatedByClose && (removedIndex == current.cursor)
        current.snapshot.remove(at: removedIndex)
        if current.snapshot.count < 2 {
            session = nil
            return
        }
        if closedActiveCursor {
            if let actualSelected, let rebasedIndex = current.snapshot.firstIndex(of: actualSelected) {
                current.cursor = rebasedIndex
                current.cursorInvalidatedByClose = false
                session = current
            } else {
                current.cursorInvalidatedByClose = true
                current.cursor = min(removedIndex, current.snapshot.count - 1)
                session = current
            }
            return
        }
        if !current.cursorInvalidatedByClose {
            if removedIndex < current.cursor {
                current.cursor -= 1
            } else if current.cursor >= current.snapshot.count {
                current.cursor = current.snapshot.count - 1
            }
        } else {
            current.cursor = min(current.cursor, current.snapshot.count - 1)
        }
        session = current
    }

    func ordered(live: [ID], selected: ID?) -> [ID] {
        let uniqueLive = deduplicated(live)
        guard uniqueLive.count >= 2 else { return uniqueLive }
        let entries = uniqueLive.enumerated().map { index, id in
            (index: index, id: id, timestamp: lastActivated[id] ?? 0)
        }
        return entries.sorted { lhs, rhs in
            if let selected {
                if lhs.id == selected && rhs.id != selected { return true }
                if rhs.id == selected && lhs.id != selected { return false }
            }
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return lhs.index < rhs.index
        }.map(\.id)
    }

    mutating func step(live: [ID], selected: ID?, backward: Bool, holdModifier: Bool) -> ID? {
        let uniqueLive = deduplicated(live)
        guard uniqueLive.count >= 2 else {
            session = nil
            return nil
        }

        let liveSet = Set(uniqueLive)
        var active: Session
        if var existing = session {
            let previousCurrent = (!existing.cursorInvalidatedByClose && existing.snapshot.indices.contains(existing.cursor))
                ? existing.snapshot[existing.cursor]
                : nil
            existing.snapshot = existing.snapshot.filter { liveSet.contains($0) }
            if existing.snapshot.count >= 2 {
                if let previousCurrent, let keptIndex = existing.snapshot.firstIndex(of: previousCurrent) {
                    existing.cursor = keptIndex
                    existing.cursorInvalidatedByClose = false
                    active = existing
                } else if let selected, let selectedIndex = existing.snapshot.firstIndex(of: selected) {
                    existing.cursor = selectedIndex
                    existing.cursorInvalidatedByClose = false
                    active = existing
                } else {
                    let snap = ordered(live: uniqueLive, selected: selected)
                    active = Session(snapshot: snap, cursor: 0, origin: selected ?? snap[0])
                }
            } else {
                let snap = ordered(live: uniqueLive, selected: selected)
                active = Session(snapshot: snap, cursor: 0, origin: selected ?? snap[0])
            }
        } else {
            let snap = ordered(live: uniqueLive, selected: selected)
            active = Session(snapshot: snap, cursor: 0, origin: selected ?? snap[0])
        }

        let count = active.snapshot.count
        active.cursor = backward
            ? (active.cursor - 1 + count) % count
            : (active.cursor + 1) % count
        active.cursorInvalidatedByClose = false
        let target = active.snapshot[active.cursor]
        session = active

        if !holdModifier {
            _ = commit(live: uniqueLive)
        }
        return target
    }

    @discardableResult
    mutating func commit(live: [ID]) -> ID? {
        guard let active = session else { return nil }
        session = nil
        guard !active.cursorInvalidatedByClose else { return nil }
        let liveSet = Set(live)
        guard active.snapshot.indices.contains(active.cursor) else { return nil }
        let chosen = active.snapshot[active.cursor]
        guard liveSet.contains(chosen) else { return nil }
        sequence &+= 1
        lastActivated[chosen] = sequence
        return chosen
    }

    @discardableResult
    mutating func cancel(live: [ID]) -> ID? {
        guard let active = session else { return nil }
        session = nil
        return live.contains(active.origin) ? active.origin : nil
    }

    mutating func resetSession() {
        session = nil
    }

    private func deduplicated(_ items: [ID]) -> [ID] {
        var seen: Set<ID> = []
        seen.reserveCapacity(items.count)
        var result: [ID] = []
        result.reserveCapacity(items.count)
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}

/// Pure keyboard event classifier for Control-Tab MRU cycling.
enum TabMRUShortcut {
    static let tabKeyCode: UInt16 = 48
    static let escapeKeyCode: UInt16 = 53
    static let ignoredModifierMask: NSEvent.ModifierFlags = [.capsLock, .numericPad, .function]

    enum Action: Equatable {
        case stepForward
        case stepBackward
        case cancel
        case commitOnModifierRelease
    }

    static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(.deviceIndependentFlagsMask).subtracting(ignoredModifierMask)
    }

    static func action(for event: NSEvent, sessionActive: Bool) -> Action? {
        switch event.type {
        case .flagsChanged:
            guard sessionActive, !event.modifierFlags.contains(.control) else { return nil }
            return .commitOnModifierRelease
        case .keyDown:
            let mods = normalizedModifiers(event.modifierFlags)
            if sessionActive && event.keyCode == escapeKeyCode && mods.isSubset(of: [.control, .shift]) {
                return .cancel
            }
            let isTabKey = event.keyCode == tabKeyCode ||
                (event.keyCode == 0 && (event.characters == "\t" || event.characters == "\u{19}"))
            guard isTabKey else { return nil }
            if mods == [.control] {
                return .stepForward
            }
            if mods == [.control, .shift] {
                return .stepBackward
            }
            return nil
        default:
            return nil
        }
    }
}

/// AppKit coordinator that tracks document window activation recency and drives
/// Control-Tab / Control-Shift-Tab MRU switching across native NSWindowTabGroups.
final class TabMRUController: NSObject, NSMenuItemValidation {
    static let shared = TabMRUController()

    private let store: UserDefaults
    private var ordering = TabMRUOrdering<UUID>()
    private let windowIDs = NSMapTable<NSWindow, NSUUID>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private weak var activeSessionGroup: NSWindowTabGroup?
    private var isProgrammaticSwitch = false
    private var observers: [NSObjectProtocol] = []

    var isEnabled: Bool {
        TabMRUSwitching.isEnabled(in: store)
    }

    var hasActiveSession: Bool {
        ordering.session != nil
    }

    init(store: UserDefaults = .standard, observeNotifications: Bool = true) {
        self.store = store
        super.init()
        if observeNotifications {
            start()
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func start() {
        guard observers.isEmpty else { return }
        if store === UserDefaults.standard {
            TabMRUSwitching.hydrateAsync(in: store)
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let window = note.object as? NSWindow else { return }
            self.recordActivation(window)
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let window = note.object as? NSWindow else { return }
            self.recordClose(window)
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.commitActiveSession()
        })
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.commitActiveSession()
        })
        observers.append(center.addObserver(forName: TabMRUSwitching.preferenceChangedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handlePreferenceChanged()
        })
        if let mainWindow = NSApp?.mainWindow {
            recordActivation(mainWindow)
        }
    }

    func handlePreferenceChanged() {
        if !isEnabled {
            commitActiveSession()
        }
    }

    func recordActivation(_ window: NSWindow) {
        guard !isProgrammaticSwitch else { return }
        activeSessionGroup = nil
        ordering.recordActivation(token(for: window))
    }

    func recordClose(_ window: NSWindow) {
        guard let id = windowIDs.object(forKey: window) as UUID? else { return }
        let actualSelectedID: UUID? = {
            guard let selected = activeSessionGroup?.selectedWindow, selected !== window else { return nil }
            return windowIDs.object(forKey: selected) as UUID?
        }()
        windowIDs.removeObject(forKey: window)
        ordering.recordClose(id, actualSelected: actualSelectedID)
        if ordering.session == nil {
            activeSessionGroup = nil
        }
    }

    /// Intercepts Control-Tab / Control-Shift-Tab, Escape (cancel), and Control release
    /// inside NSApplication.sendEvent(_:). Returns true when the event was consumed.
    func handleEvent(_ event: NSEvent, in application: NSApplication) -> Bool {
        guard isEnabled else {
            if hasActiveSession {
                commitActiveSession()
            }
            return false
        }

        if hasActiveSession {
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if !event.modifierFlags.contains(.control) {
                    commitActiveSession()
                }
                return false
            default:
                break
            }
        }

        guard let action = TabMRUShortcut.action(for: event, sessionActive: hasActiveSession) else {
            return false
        }

        switch action {
        case .commitOnModifierRelease:
            commitActiveSession()
            return false // Allow AppKit to finish processing flagsChanged normally.
        case .cancel:
            return cancelActiveSession(in: application)
        case .stepForward:
            guard DocumentMenuPolicy.shouldInterceptControlTab(backward: false, in: application.mainMenu) else { return false }
            guard let group = eligibleTabGroup(in: application) else { return false }
            return step(in: group, backward: false, holdModifier: event.modifierFlags.contains(.control), application: application)
        case .stepBackward:
            guard DocumentMenuPolicy.shouldInterceptControlTab(backward: true, in: application.mainMenu) else { return false }
            guard let group = eligibleTabGroup(in: application) else { return false }
            return step(in: group, backward: true, holdModifier: event.modifierFlags.contains(.control), application: application)
        }
    }

    @discardableResult
    func step(
        in group: NSWindowTabGroup,
        backward: Bool,
        holdModifier: Bool,
        application: NSApplication? = NSApp
    ) -> Bool {
        let liveWindows = group.windows
        guard liveWindows.count >= 2, !group.isOverviewVisible else {
            commitActiveSession()
            return false
        }

        if let existingGroup = activeSessionGroup, existingGroup !== group {
            commitActiveSession()
        }

        let liveIDs = liveWindows.map { token(for: $0) }
        let selectedID = group.selectedWindow.map { token(for: $0) }
        guard let targetID = ordering.step(
            live: liveIDs,
            selected: selectedID,
            backward: backward,
            holdModifier: holdModifier
        ) else {
            activeSessionGroup = nil
            return false
        }

        guard let targetWindow = liveWindows.first(where: { token(for: $0) == targetID }) else {
            ordering.resetSession()
            activeSessionGroup = nil
            return false
        }

        activeSessionGroup = holdModifier ? group : nil
        activate(targetWindow, in: group, application: application)
        return true
    }

    func commitActiveSession() {
        let liveIDs = activeSessionGroup?.windows.map { token(for: $0) } ?? []
        _ = ordering.commit(live: liveIDs)
        activeSessionGroup = nil
    }

    @discardableResult
    func cancelActiveSession(in application: NSApplication? = NSApp) -> Bool {
        guard let group = activeSessionGroup else {
            ordering.resetSession()
            return false
        }
        let liveWindows = group.windows
        let liveIDs = liveWindows.map { token(for: $0) }
        activeSessionGroup = nil
        guard let originID = ordering.cancel(live: liveIDs),
              let originWindow = liveWindows.first(where: { token(for: $0) == originID }) else {
            return true
        }
        activate(originWindow, in: group, application: application)
        return true
    }

    // MARK: - Window Menu Actions

    @objc func selectNextRecentTab(_ sender: Any?) {
        guard let app = NSApp, let group = eligibleTabGroup(in: app) else { return }
        _ = step(in: group, backward: false, holdModifier: isEnabled && NSEvent.modifierFlags.contains(.control), application: app)
    }

    @objc func selectPreviousRecentTab(_ sender: Any?) {
        guard let app = NSApp, let group = eligibleTabGroup(in: app) else { return }
        _ = step(in: group, backward: true, holdModifier: isEnabled && NSEvent.modifierFlags.contains(.control), application: app)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let app = NSApp else { return false }
        return eligibleTabGroup(in: app) != nil
    }

    // MARK: - Helpers

    private func eligibleTabGroup(in application: NSApplication) -> NSWindowTabGroup? {
        guard application.modalWindow == nil,
              let keyWindow = application.keyWindow,
              keyWindow.attachedSheet == nil,
              let group = keyWindow.tabGroup,
              group.windows.count >= 2,
              !group.isOverviewVisible else {
            return nil
        }
        return group
    }

    private func activate(_ target: NSWindow, in group: NSWindowTabGroup, application: NSApplication?) {
        guard group.windows.contains(target) else { return }
        isProgrammaticSwitch = true
        defer { isProgrammaticSwitch = false }
        group.selectedWindow = target
        if let application, application.keyWindow !== target {
            target.makeKey()
        }
    }

    private func token(for window: NSWindow) -> UUID {
        if let existing = windowIDs.object(forKey: window) {
            return existing as UUID
        }
        let created = UUID()
        windowIDs.setObject(created as NSUUID, forKey: window)
        return created
    }
}
