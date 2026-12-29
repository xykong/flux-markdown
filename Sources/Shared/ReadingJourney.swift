import AppKit
import WebKit
import CryptoKit
import Combine

enum ReadingViewMode: String, Codable, Equatable {
    case preview
    case source
}

enum ReadingBlockKind: String, Codable, Equatable {
    case heading
    case block
}

struct ReadingSnapshot: Codable, Equatable {
    var id: String
    var hash: String
    var index: Int
    var top: Double
    var scrollY: Double
    var zoom: Double
    var sourceLine: Int?
    var mode: ReadingViewMode?
    var kind: ReadingBlockKind?
    static let initial = ReadingSnapshot(id:"", hash:"", index:0, top:0, scrollY:0, zoom:1)
    var valid: Bool {
        let validLine = sourceLine.map { (1...10_000_000).contains($0) } ?? true
        return id.utf8.count <= 1024 && hash.utf8.count <= 16 && (0...1_000_000).contains(index) && top.isFinite && abs(top) <= 10_000_000 && scrollY.isFinite && (0...1_000_000_000).contains(scrollY) && zoom.isFinite && (0.5...3).contains(zoom) && validLine
    }
    init?(body: Any) {
        let requiredKeys = Set(["id","hash","index","top","scrollY","zoom"])
        let allowedKeys = requiredKeys.union(["sourceLine", "mode", "kind"])
        guard let value=body as? [String:Any],
              requiredKeys.isSubset(of: value.keys),
              Set(value.keys).isSubset(of: allowedKeys),
              let data=try? JSONSerialization.data(withJSONObject:value),
              let decoded=try? JSONDecoder().decode(Self.self,from:data), decoded.valid else {return nil}
        self=decoded
    }
    init(id:String,hash:String,index:Int,top:Double,scrollY:Double,zoom:Double,sourceLine:Int? = nil,mode:ReadingViewMode? = nil,kind:ReadingBlockKind? = nil) {
        self.id=id;self.hash=hash;self.index=index;self.top=top;self.scrollY=scrollY;self.zoom=zoom;self.sourceLine=sourceLine;self.mode=mode;self.kind=kind
    }
    var object: [String:Any] {
        var dict: [String:Any] = ["id":id,"hash":hash,"index":index,"top":top,"scrollY":scrollY,"zoom":zoom]
        if let sourceLine { dict["sourceLine"] = sourceLine }
        if let mode { dict["mode"] = mode.rawValue }
        if let kind { dict["kind"] = kind.rawValue }
        return dict
    }
}

protocol DocumentOpening: AnyObject {
    func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void)
    func openDocument(_ sender: Any?)
}

extension NSDocumentController: DocumentOpening {}

final class ReadingJourneyStore:ObservableObject {
    struct Entry: Codable { let path: String; var state: ReadingSnapshot; var url: URL { URL(fileURLWithPath:path) } }
    private static let _defaultShared=ReadingJourneyStore(deferInitialLoad: true)
    /// R44 F-29: Optional isolated store override installed by `TestEnvironmentIsolationGuard`
    /// so XCTests never read or mutate `UserDefaults.standard` (`readingSnapshots.v1`) or
    /// process-wide navigation state across tests.
    static var sharedOverrideForTesting: ReadingJourneyStore?
    static var shared: ReadingJourneyStore { sharedOverrideForTesting ?? _defaultShared }
    static let changed=Notification.Name("FluxMarkdown.readingJourneyChanged")
    static let restore=Notification.Name("FluxMarkdown.restoreReadingSnapshot")
    private func changed() {objectWillChange.send();NotificationCenter.default.post(name:Self.changed,object:nil)}
    private let defaults: UserDefaults
    private let key="readingSnapshots.v1"
    private let recordsLock = NSRecursiveLock()
    private let deferInitialLoad: Bool
    private let ioQueue: DispatchQueue?
    private var isInitialLoadPending: Bool
    private var didCompleteDiskHydration: Bool
    private var localModifiedPathsBeforeHydration: Set<String> = []
    private var initialLoadWaiters: [() -> Void] = []
    private var persistenceGeneration: UInt64 = 0
    private var completedPersistenceGeneration: UInt64 = 0
    private var pendingHydrationMergePersistence: Bool = false
    private var persistenceFlushWaiters: [(targetGen: UInt64, waitForHydrationMerge: Bool, completion: (Bool) -> Void)] = []
    private var records: [Entry]=[]
    private(set) var history: [Entry]=[]
    private(set) var committedCursor = -1
    private var pendingTargetCursor: Int?
    var cursor: Int { pendingTargetCursor ?? committedCursor }
    private var pending: [String: (token: UInt64, state: ReadingSnapshot)]=[:]
    private var navigationToken: UInt64 = 0
    /// Test hooks invoked around serialized save lock acquisition and defaults persistence (S2-24, B12-52, R53 H-01).
    var beforeLockAcquireForTesting: (() -> Void)?
    var beforePersistForTesting: (() -> Void)?
    var persistenceWriterForTesting: ((Data) -> Void)?
    internal var isInitialLoadPendingForTesting: Bool {
        recordsLock.lock()
        defer { recordsLock.unlock() }
        return isInitialLoadPending
    }
    /// True while a deferred store's initial disk hydration has not yet physically completed
    /// (even if the 1.5 s UI settle watchdog already fired) so automatic post-render saves never
    /// overwrite an unhydrated saved reading position (R60 Q-F01 / H-F01).
    internal var isAwaitingInitialDiskHydration: Bool {
        recordsLock.lock()
        defer { recordsLock.unlock() }
        return deferInitialLoad && !didCompleteDiskHydration
    }
    /// Test hook intercepting modal error presentation on failed history navigation (H21).
    var presentFailureForTesting: ((ErrorIncident, String?) -> Void)?

    init(
        defaults: UserDefaults = .standard,
        deferInitialLoad: Bool = false,
        initialLoaderForTesting: (() -> Data?)? = nil,
        initialLoadTimeoutForTesting: TimeInterval? = nil,
        persistenceWriterForTesting: ((Data) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.deferInitialLoad = deferInitialLoad
        self.persistenceWriterForTesting = persistenceWriterForTesting
        if deferInitialLoad {
            let queue = DispatchQueue(label: "com.xykong.Markdown.ReadingJourneyIO", qos: .utility)
            self.ioQueue = queue
            self.isInitialLoadPending = true
            self.didCompleteDiskHydration = false
            // R53 Host F-01 & R54 Q-03: Hydrate reading snapshots off the main thread under a
            // bounded watchdog so cold startup never blocks on UserDefaults / cfprefsd I/O, while
            // still merging late valid snapshots for untouched documents and notifying observers
            // when a temporarily slow preferences daemon recovers.
            let timeout = max(0.03, initialLoadTimeoutForTesting ?? 1.5)
            let settleLock = NSLock()
            var settled = false
            var timeoutItem: DispatchWorkItem?
            func claim() -> Bool {
                settleLock.lock()
                defer { settleLock.unlock() }
                guard !settled else { return false }
                settled = true
                let item = timeoutItem
                timeoutItem = nil
                item?.cancel()
                return true
            }
            let watchdog = DispatchWorkItem { [weak self] in
                guard claim(), let self else { return }
                self.recordsLock.lock()
                self.isInitialLoadPending = false
                let waiters = self.initialLoadWaiters
                self.initialLoadWaiters.removeAll()
                self.recordsLock.unlock()
                if !waiters.isEmpty {
                    DispatchQueue.main.async {
                        for cb in waiters { cb() }
                    }
                }
            }
            settleLock.lock()
            timeoutItem = watchdog
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

            let storageKey = self.key
            let loader = initialLoaderForTesting ?? { defaults.data(forKey: storageKey) }
            queue.async { [weak self] in
                let raw = loader()
                let decoded: [Entry]
                if let data = raw, data.count <= 1024 * 1024,
                   let values = try? JSONDecoder().decode([Entry].self, from: data) {
                    decoded = Array(values.filter { $0.path.hasPrefix("/") && !$0.path.contains("\0") && $0.state.valid }.prefix(100))
                } else {
                    decoded = []
                }
                _ = claim()
                guard let self else { return }
                self.recordsLock.lock()
                self.isInitialLoadPending = false
                self.didCompleteDiskHydration = true
                var mergedToPersist: [Entry]?
                var mergePersistenceGen: UInt64?
                if !decoded.isEmpty {
                    let localModified = self.localModifiedPathsBeforeHydration
                    let localEntries = self.records.filter { localModified.contains($0.path) }
                    let localPaths = Set(localEntries.map(\.path))
                    let merged = Array((localEntries + decoded.filter { !localPaths.contains($0.path) }).prefix(100))
                    self.records = merged
                    if !localEntries.isEmpty {
                        // R59 Q-F03: Advance persistenceGeneration and persist the merged snapshot
                        // so any earlier pre-hydration save queued behind this loader cannot
                        // overwrite the merged history with `[C]` alone.
                        self.persistenceGeneration &+= 1
                        mergePersistenceGen = self.persistenceGeneration
                        mergedToPersist = merged
                    }
                }
                let waiters = self.initialLoadWaiters
                self.initialLoadWaiters.removeAll()
                self.localModifiedPathsBeforeHydration.removeAll()
                let writerHook = self.persistenceWriterForTesting
                var flushReadyBeforeWrite: [(Bool) -> Void] = []
                if mergedToPersist == nil {
                    self.pendingHydrationMergePersistence = false
                    flushReadyBeforeWrite = self.popSatisfiedPersistenceWaitersLocked()
                }
                self.recordsLock.unlock()
                for cb in flushReadyBeforeWrite { cb(true) }
                if let mergedToPersist {
                    if let data = try? JSONEncoder().encode(mergedToPersist) {
                        if let writerHook {
                            writerHook(data)
                        } else {
                            defaults.set(data, forKey: storageKey)
                        }
                    }
                    self.recordsLock.lock()
                    if let mergePersistenceGen, mergePersistenceGen > self.completedPersistenceGeneration {
                        self.completedPersistenceGeneration = mergePersistenceGen
                    }
                    self.pendingHydrationMergePersistence = false
                    let flushReady = self.popSatisfiedPersistenceWaitersLocked()
                    self.recordsLock.unlock()
                    for cb in flushReady { cb(true) }
                }
                DispatchQueue.main.async { [weak self] in
                    for cb in waiters { cb() }
                    self?.changed()
                }
            }
        } else {
            self.ioQueue = nil
            self.isInitialLoadPending = false
            self.didCompleteDiskHydration = true
            if let data = initialLoaderForTesting?() ?? defaults.data(forKey: key), data.count <= 1024 * 1024,
               let values = try? JSONDecoder().decode([Entry].self, from: data) {
                records = Array(values.filter { $0.path.hasPrefix("/") && !$0.path.contains("\0") && $0.state.valid }.prefix(100))
            }
        }
    }

    func whenInitialLoadSettled(timeout: TimeInterval = 0.25, completion: @escaping () -> Void) {
        recordsLock.lock()
        if !isInitialLoadPending {
            recordsLock.unlock()
            if Thread.isMainThread { completion() }
            else { DispatchQueue.main.async(execute: completion) }
            return
        }
        let settleLock = NSLock()
        var done = false
        let fireOnce: () -> Void = {
            settleLock.lock()
            guard !done else { settleLock.unlock(); return }
            done = true
            settleLock.unlock()
            if Thread.isMainThread { completion() }
            else { DispatchQueue.main.async(execute: completion) }
        }
        initialLoadWaiters.append(fireOnce)
        recordsLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, timeout), execute: fireOnce)
    }

    /// True while one or more accepted reading-state writes (or an unmerged pre-hydration save
    /// awaiting baseline hydration reconciliation and its merged write) are still pending off-main (R61 H-F04).
    var hasPendingPersistence: Bool {
        recordsLock.lock()
        defer { recordsLock.unlock() }
        return persistenceGeneration > completedPersistenceGeneration || pendingHydrationMergePersistence
    }

    private func popSatisfiedPersistenceWaitersLocked() -> [(Bool) -> Void] {
        guard !persistenceFlushWaiters.isEmpty else { return [] }
        var ready: [(Bool) -> Void] = []
        var remaining: [(targetGen: UInt64, waitForHydrationMerge: Bool, completion: (Bool) -> Void)] = []
        for waiter in persistenceFlushWaiters {
            let mergeDone = !waiter.waitForHydrationMerge || !pendingHydrationMergePersistence
            if completedPersistenceGeneration >= waiter.targetGen && mergeDone {
                ready.append(waiter.completion)
            } else {
                remaining.append(waiter)
            }
        }
        persistenceFlushWaiters = remaining
        return ready
    }

    /// Waits boundedly for all currently accepted reading-state persistence writes — including any
    /// outstanding initial-hydration merge write — to complete off-main (R61 H-F04).
    func waitForPendingPersistenceAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        recordsLock.lock()
        let targetGen = persistenceGeneration
        let waitForMerge = pendingHydrationMergePersistence
        if completedPersistenceGeneration >= targetGen && !waitForMerge {
            recordsLock.unlock()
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
        persistenceFlushWaiters.append((
            targetGen: targetGen,
            waitForHydrationMerge: waitForMerge,
            completion: { finish($0) }
        ))
        let timeoutItem = DispatchWorkItem { [weak self] in
            if let self {
                self.recordsLock.lock()
                if self.persistenceFlushWaiters.count > 16 {
                    // Keep waiter list bounded if repeated timeouts occur under stalled storage.
                    self.persistenceFlushWaiters.removeFirst(self.persistenceFlushWaiters.count - 16)
                }
                self.recordsLock.unlock()
            }
            finish(false)
        }
        settleLock.lock()
        timer = timeoutItem
        settleLock.unlock()
        recordsLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: timeoutItem)
    }

    internal func waitForPersistenceForTesting(timeout: TimeInterval = 2.0) -> Bool {
        guard let ioQueue else { return true }
        let sem = DispatchSemaphore(value: 0)
        ioQueue.async { sem.signal() }
        return sem.wait(timeout: .now() + timeout) == .success
    }
    /// Optional test observer fired whenever synchronous `ReadingJourneyStore.path(_:)` executes (H35-01).
    static var onSynchronousPathResolveForTesting: ((URL) -> Void)?
    static func path(_ url:URL)->String {
        onSynchronousPathResolveForTesting?(url)
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    static func documentID(canonicalPath: String) -> String {
        SHA256.hash(data: Data(canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func documentID(_ url:URL)->String { documentID(canonicalPath: path(url)) }
    var canBack:Bool {cursor>0}
    var canForward:Bool {cursor>=0 && cursor<history.count-1}
    func state(canonicalPath: String) -> ReadingSnapshot? {
        beforeLockAcquireForTesting?()
        recordsLock.lock()
        defer { recordsLock.unlock() }
        return records.first { $0.path == canonicalPath }?.state
    }
    func state(for url:URL)->ReadingSnapshot? {
        state(canonicalPath: Self.path(url))
    }
    func save(_ state:ReadingSnapshot,for url:URL,canonicalPath:String? = nil) {
        guard url.isFileURL,state.valid else{return}
        let path = canonicalPath ?? Self.path(url)
        // Serialize in-memory mutation and committed history update under `recordsLock`, then
        // persist asynchronously on `ioQueue` (for deferred/shared stores) without holding
        // `recordsLock` across UserDefaults I/O so main-thread scroll saves never stall (S2-24, R53 H-01).
        beforeLockAcquireForTesting?()
        recordsLock.lock()
        records.removeAll{$0.path==path};records.insert(Entry(path:path,state:state),at:0)
        records=Array(records.prefix(100))
        if !didCompleteDiskHydration {
            localModifiedPathsBeforeHydration.insert(path)
            pendingHydrationMergePersistence = true
        }
        let snapshotRecords = records
        persistenceGeneration &+= 1
        let capturedGen = persistenceGeneration
        // Always update the displayed committed entry (never an uncommitted pendingTargetCursor).
        if history.indices.contains(committedCursor),history[committedCursor].path==path{history[committedCursor].state=state}
        if let ioQueue {
            let targetDefaults = defaults
            let storageKey = key
            let writerHook = persistenceWriterForTesting
            recordsLock.unlock()
            ioQueue.async { [weak self] in
                guard let self else { return }
                self.recordsLock.lock()
                let isLatest = (self.persistenceGeneration == capturedGen)
                let liveRecords = isLatest ? self.records : []
                self.recordsLock.unlock()
                guard isLatest else { return }
                if let data = try? JSONEncoder().encode(liveRecords) {
                    if let writerHook {
                        writerHook(data)
                    } else {
                        targetDefaults.set(data, forKey: storageKey)
                    }
                }
                self.recordsLock.lock()
                if capturedGen > self.completedPersistenceGeneration {
                    self.completedPersistenceGeneration = capturedGen
                }
                let flushReady = self.popSatisfiedPersistenceWaitersLocked()
                self.recordsLock.unlock()
                for cb in flushReady { cb(true) }
            }
        } else {
            let encoded = try? JSONEncoder().encode(snapshotRecords)
            beforePersistForTesting?()
            if let data = encoded {
                if let writerHook = persistenceWriterForTesting {
                    writerHook(data)
                } else {
                    defaults.set(data, forKey: key)
                }
            }
            completedPersistenceGeneration = capturedGen
            recordsLock.unlock()
        }
    }
    private static let maxHistoryEntries = 100

    private func invalidateInFlightNavigation() {
        navigationToken &+= 1
        pendingTargetCursor = nil
        pending.removeAll()
    }

    private func start(_ entry: Entry) {
        let base = committedCursor
        if history.indices.contains(base), history[base].path == entry.path {
            history[base] = entry
        } else {
            history = Array(history.prefix(base + 1))
            history.append(entry)
            committedCursor = history.count - 1
        }
    }

    private func append(_ entry: Entry) {
        history = Array(history.prefix(committedCursor + 1))
        history.append(entry)
        if history.count > Self.maxHistoryEntries {
            history = Array(history.suffix(Self.maxHistoryEntries))
        }
        committedCursor = history.count - 1
        pendingTargetCursor = nil
        changed()
    }

    func jump(in url: URL, from before: ReadingSnapshot, to after: ReadingSnapshot, canonicalPath: String? = nil) {
        let resolvedPath = canonicalPath ?? Self.path(url)
        invalidateInFlightNavigation()
        start(Entry(path: resolvedPath, state: before))
        append(Entry(path: resolvedPath, state: after))
        save(after, for: url, canonicalPath: resolvedPath)
    }

    func followedLink(from origin: URL, state: ReadingSnapshot, to target: URL, originCanonicalPath: String? = nil, targetCanonicalPath: String? = nil) {
        let origPath = originCanonicalPath ?? Self.path(origin)
        let tgtPath = targetCanonicalPath ?? Self.path(target)
        invalidateInFlightNavigation()
        start(Entry(path: origPath, state: state))
        append(Entry(path: tgtPath, state: self.state(canonicalPath: tgtPath) ?? .initial))
    }

    func step(_ direction: Int, from url: URL, state: ReadingSnapshot, canonicalPath: String? = nil) -> Entry? {
        invalidateInFlightNavigation()
        save(state, for: url, canonicalPath: canonicalPath)
        let next = committedCursor + (direction < 0 ? -1 : 1)
        guard history.indices.contains(next) else { return nil }
        committedCursor = next
        let entry = history[next]
        pending[entry.path] = (navigationToken, entry.state)
        save(entry.state, for: entry.url, canonicalPath: entry.path)
        changed()
        return entry
    }

    /// Consumes a pending reading-state restore using an already-resolved canonical path with
    /// ZERO synchronous filesystem/symlink resolution on the caller thread (`H28-05`).
    func consumeRestore(canonicalPath: String) -> ReadingSnapshot? {
        guard let item = pending.removeValue(forKey: canonicalPath) else { return nil }
        guard item.token == navigationToken else { return nil }
        return item.state
    }

    func consumeRestore(for url: URL, canonicalPath: String? = nil) -> ReadingSnapshot? {
        let key = canonicalPath ?? Self.path(url)
        return consumeRestore(canonicalPath: key)
    }

    func navigate(_ direction: Int, from url: URL, state: ReadingSnapshot, canonicalPath: String? = nil, controller: DocumentOpening = NSDocumentController.shared) {
        save(state, for: url, canonicalPath: canonicalPath)
        let base = pendingTargetCursor ?? committedCursor
        let next = base + (direction < 0 ? -1 : 1)
        guard history.indices.contains(next) else { return }
        let entry = history[next]
        navigationToken &+= 1
        let token = navigationToken
        pendingTargetCursor = next
        pending.removeAll()
        changed()
        DocumentOpenSupport.resolveForOpeningWithCanonicalPathAsync(entry.url) { result in
            guard self.navigationToken == token else { return }
            switch result {
            case .failure(let error):
                // Revert cleanly to the last truly committed document (never an unopened intermediate target).
                self.pendingTargetCursor = nil
                self.changed()
                DocumentOpenSupport.captureOpenFailureAsync(error, for: entry.url) { incident in
                    // Recheck navigation token after async classification before presenting a modal (H21).
                    guard self.navigationToken == token else { return }
                    let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: entry.url) { controller.openDocument(nil) }
                    if let testPresenter = self.presentFailureForTesting {
                        testPresenter(incident, recovery.title)
                    } else {
                        ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                    }
                }
            case .success(let resolved):
                let resolvedURL = resolved.url
                let resolvedKey = resolved.canonicalPath
                self.pending[resolvedKey] = (token, entry.state)
                controller.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                    let complete = {
                        if let error {
                            if self.pending[resolvedKey]?.token == token {
                                self.pending.removeValue(forKey: resolvedKey)
                            }
                            guard self.navigationToken == token else { return }
                            self.pendingTargetCursor = nil
                            self.changed()
                            DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                // Recheck navigation token after async classification before presenting a modal (H21).
                                guard self.navigationToken == token else { return }
                                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) { controller.openDocument(nil) }
                                if let testPresenter = self.presentFailureForTesting {
                                    testPresenter(incident, recovery.title)
                                } else {
                                    ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                                }
                            }
                        } else {
                            guard self.navigationToken == token else {
                                if self.pending[resolvedKey]?.token == token {
                                    self.pending.removeValue(forKey: resolvedKey)
                                }
                                return
                            }
                            if self.history.indices.contains(next) {
                                self.committedCursor = next
                            }
                            self.pendingTargetCursor = nil
                            self.save(entry.state, for: resolvedURL, canonicalPath: resolvedKey)
                            self.changed()
                            NotificationCenter.default.post(name: Self.restore, object: resolvedURL)
                        }
                    }
                    if Thread.isMainThread { complete() }
                    else { DispatchQueue.main.async(execute: complete) }
                }
            }
        }
    }
}

final class ReadingJourneyBridge {
    static func options(canonicalPath: String, store: ReadingJourneyStore = .shared) -> [String: Any] {
        var options: [String: Any] = ["documentId": ReadingJourneyStore.documentID(canonicalPath: canonicalPath)]
        if let state = store.state(canonicalPath: canonicalPath) {
            options["readingState"] = state.object
        }
        return options
    }
    static func options(for url:URL, store: ReadingJourneyStore = .shared)->[String:Any] {
        options(canonicalPath: ReadingJourneyStore.path(url), store: store)
    }
    static func update(_ webView:WKWebView, store: ReadingJourneyStore = .shared) {
        webView.callAsyncJavaScript("window.updateReadingNavigation?.(back,forward)",arguments:["back":store.canBack,"forward":store.canForward],in:nil,in:.page,completionHandler:nil)
    }
    static func restore(_ webView:WKWebView,canonicalPath:String,store:ReadingJourneyStore = .shared) {
        guard let state=store.consumeRestore(canonicalPath:canonicalPath) else{return}
        webView.callAsyncJavaScript("window.closeDiagramFocus?.();window.restoreReadingState?.(state)",arguments:["state":state.object],in:nil,in:.page){_ in}
        (webView as? NativeMagnifyingWebView)?.adoptReadingZoom(CGFloat(state.zoom))
    }
    static func restore(_ webView:WKWebView,url:URL,canonicalPath:String? = nil,store:ReadingJourneyStore = .shared) {
        let key = canonicalPath ?? ReadingJourneyStore.path(url)
        restore(webView, canonicalPath: key, store: store)
    }
    struct HandleResult: Equatable {
        let accepted: Bool
        let isUserInteraction: Bool
    }

    @discardableResult
    static func handle(_ message:WKScriptMessage,url:URL?,canonicalPath:String? = nil,generation:String,allowNavigation:Bool,allowSave:Bool = true,suppressAutomaticSave:Bool = false,allowSynchronousPathResolution:Bool = true,store:ReadingJourneyStore = .shared) -> HandleResult {
        guard RendererBridgePolicy.accepts(message) else { return HandleResult(accepted: false, isUserInteraction: false) }
        return handleBody(message.body, webView: message.webView, url: url, canonicalPath: canonicalPath, generation: generation, allowNavigation: allowNavigation, allowSave: allowSave, suppressAutomaticSave: suppressAutomaticSave, allowSynchronousPathResolution: allowSynchronousPathResolution, store: store)
    }

    @discardableResult
    static func handleBody(_ rawBody:Any,webView:WKWebView?,url:URL?,canonicalPath:String? = nil,generation:String,allowNavigation:Bool,allowSave:Bool = true,suppressAutomaticSave:Bool = false,allowSynchronousPathResolution:Bool = true,store:ReadingJourneyStore = .shared) -> HandleResult {
        // QS-06 & R59 Q-F08: Validate message shape, generation, and document ID BEFORE recording
        // interaction or mutating store state, and distinguish automatic post-render saves from
        // real user scroll/zoom/jump interactions so cold-open hydration restores saved positions.
        guard let url,
              let body = rawBody as? [String: Any],
              body["generation"] as? String == generation,
              Set(body.keys).isSubset(of: ["action", "generation", "documentId", "state", "before", "after", "direction", "automatic"]),
              let action = body["action"] as? String else { return HandleResult(accepted: false, isUserInteraction: false) }
        let isAutomatic = (body["automatic"] as? Bool) == true
        let resolvedCanonical: String
        if let canonicalPath {
            resolvedCanonical = canonicalPath
        } else if allowSynchronousPathResolution {
            resolvedCanonical = ReadingJourneyStore.path(url)
        } else {
            return HandleResult(accepted: false, isUserInteraction: false)
        }
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: resolvedCanonical)
        guard body["documentId"] as? String == expectedDocID else { return HandleResult(accepted: false, isUserInteraction: false) }
        var isUserInteraction = false
        switch action {
        case "save":
            if allowSave, let state=body["state"].flatMap(ReadingSnapshot.init(body:)){
                if isAutomatic && (suppressAutomaticSave || store.isAwaitingInitialDiskHydration) {
                    // Defer automatic initial-render save while disk hydration is still physically
                    // outstanding (including after the 1.5 s watchdog) or while a hydrated restore
                    // has not yet been applied to this render generation (R60 Q-F01 / H-F01).
                    break
                }
                store.save(state,for:url,canonicalPath:resolvedCanonical)
                if !isAutomatic {
                    isUserInteraction = true
                    (webView as? NativeMagnifyingWebView)?.adoptReadingZoom(CGFloat(state.zoom), fromUserInteraction: true)
                }
            }
        case "jump":
            if allowNavigation,let before=body["before"].flatMap(ReadingSnapshot.init(body:)),let after=body["after"].flatMap(ReadingSnapshot.init(body:)){
                isUserInteraction = true
                store.jump(in:url,from:before,to:after,canonicalPath:resolvedCanonical)
            }
        case "navigate":
            if allowNavigation,let direction=body["direction"] as? Int,[-1,1].contains(direction),let state=body["state"].flatMap(ReadingSnapshot.init(body:)){
                isUserInteraction = true
                store.navigate(direction,from:url,state:state,canonicalPath:resolvedCanonical)
            }
        case "availability":break
        default:return HandleResult(accepted: false, isUserInteraction: false)
        }
        if let webView{update(webView, store: store)}
        return HandleResult(accepted: true, isUserInteraction: isUserInteraction)
    }
}
