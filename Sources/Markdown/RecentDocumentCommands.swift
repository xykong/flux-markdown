import SwiftUI
import AppKit

/// Serializes Open Recent activation tokens so a slow earlier selection can never open,
/// overwrite recent history, or present its failure over a newer Open Recent selection (R52 F-02, R59 H-F13).
final class RecentDocumentOpenSequencer {
    static let shared = RecentDocumentOpenSequencer()

    private struct SuppressedSceneEntry {
        let token: UUID
        let sequence: UInt64
        weak var document: NSDocument?
        let cancelledWindowIDs: Set<ObjectIdentifier>
    }

    private struct AdoptedDocumentEntry {
        weak var document: NSDocument?
    }

    private struct PendingDeferredClose {
        var paths: Set<String>
        weak var document: NSDocument?
        let url: URL
        let resolvedURL: URL
        let activationSeq: UInt64
        let closeAction: (NSDocument) -> Void
    }

    private let lock = NSLock()
    private var latestActivationSequence: UInt64 = 0
    /// Tracks recently superseded Open Recent URLs bound to the cancelled document/window instance
    /// so a SwiftUI scene that still runs `onAppear` for a cancelled document open does not prepend
    /// it over the newer winning selection, while controller-less hidden opens and independent
    /// subsequent opens of the same file are never suppressed (R59 H-F13, R61 H-F05).
    private var suppressedScenesByPath: [String: SuppressedSceneEntry] = [:]
    private var closeObserversByToken: [UUID: [NSObjectProtocol]] = [:]
    /// R62 H-F02: Tracks active open requests per standardized path, documents adopted by a
    /// winning open, and deferred closes of superseded hidden opens so a stale callback can never
    /// close a document reused by a newer competing open.
    private var inFlightOpenRequestsByPath: [String: Set<UUID>] = [:]
    private var adoptedDocumentsByID: [ObjectIdentifier: AdoptedDocumentEntry] = [:]
    private var pendingDeferredClosesByDocID: [ObjectIdentifier: PendingDeferredClose] = [:]

    func registerInFlightOpen(_ requestID: UUID, paths: [String]) {
        lock.lock()
        for path in paths where !path.isEmpty {
            inFlightOpenRequestsByPath[path, default: []].insert(requestID)
        }
        lock.unlock()
    }

    func addInFlightOpenPaths(_ requestID: UUID, paths: [String]) {
        registerInFlightOpen(requestID, paths: paths)
    }

    func markDocumentAdopted(_ document: NSDocument) {
        let docID = ObjectIdentifier(document)
        lock.lock()
        adoptedDocumentsByID = adoptedDocumentsByID.filter { $0.value.document != nil }
        adoptedDocumentsByID[docID] = AdoptedDocumentEntry(document: document)
        pendingDeferredClosesByDocID.removeValue(forKey: docID)
        lock.unlock()
    }

    func isDocumentAdopted(_ document: NSDocument) -> Bool {
        let docID = ObjectIdentifier(document)
        lock.lock()
        defer { lock.unlock() }
        return adoptedDocumentsByID[docID]?.document === document
    }

    private func isDocumentVisiblyPresentedOnMain(_ document: NSDocument) -> Bool {
        document.windowControllers.contains { $0.isWindowLoaded && ($0.window?.isVisible == true) }
    }

    private func performUnadoptedCloseOnMain(
        document: NSDocument,
        url: URL,
        resolvedURL: URL,
        activationSeq: UInt64,
        closeAction: (NSDocument) -> Void
    ) {
        guard !isDocumentAdopted(document), !isDocumentVisiblyPresentedOnMain(document) else {
            return
        }
        if !document.windowControllers.isEmpty {
            let cancelledWindows = document.windowControllers.compactMap {
                $0.isWindowLoaded ? $0.window : nil
            }
            markSupersededScenePath(
                url,
                sequence: activationSeq,
                document: document,
                windows: cancelledWindows
            )
            if resolvedURL.standardizedFileURL.path != url.standardizedFileURL.path {
                markSupersededScenePath(
                    resolvedURL,
                    sequence: activationSeq,
                    document: document,
                    windows: cancelledWindows
                )
            }
        }
        closeAction(document)
    }

    /// Defers disposal of a superseded hidden document while competing opens for any of its paths
    /// remain in flight, and closes it once settled ONLY if no winner adopted or presented it (R62 H-F02).
    func deferOrCloseSupersededDocument(
        _ document: NSDocument,
        requestID: UUID,
        paths: [String],
        url: URL,
        resolvedURL: URL,
        activationSeq: UInt64,
        closeAction: @escaping (NSDocument) -> Void
    ) {
        let docID = ObjectIdentifier(document)
        let normalizedPaths = Set(paths.filter { !$0.isEmpty })
        lock.lock()
        if adoptedDocumentsByID[docID]?.document === document {
            lock.unlock()
            return
        }
        let hasOtherCompetingOpen = normalizedPaths.contains { path in
            guard let active = inFlightOpenRequestsByPath[path] else { return false }
            return active.contains { $0 != requestID }
        }
        if hasOtherCompetingOpen {
            if var existing = pendingDeferredClosesByDocID[docID] {
                existing.paths.formUnion(normalizedPaths)
                pendingDeferredClosesByDocID[docID] = existing
            } else {
                pendingDeferredClosesByDocID[docID] = PendingDeferredClose(
                    paths: normalizedPaths,
                    document: document,
                    url: url,
                    resolvedURL: resolvedURL,
                    activationSeq: activationSeq,
                    closeAction: closeAction
                )
            }
            lock.unlock()
            return
        }
        lock.unlock()
        performUnadoptedCloseOnMain(
            document: document,
            url: url,
            resolvedURL: resolvedURL,
            activationSeq: activationSeq,
            closeAction: closeAction
        )
    }

    func finishInFlightOpen(_ requestID: UUID) {
        var readyToDispose: [PendingDeferredClose] = []
        lock.lock()
        var emptiedPaths: [String] = []
        for (path, var ids) in inFlightOpenRequestsByPath {
            if ids.remove(requestID) != nil {
                if ids.isEmpty {
                    emptiedPaths.append(path)
                } else {
                    inFlightOpenRequestsByPath[path] = ids
                }
            }
        }
        for path in emptiedPaths {
            inFlightOpenRequestsByPath.removeValue(forKey: path)
        }
        var remainingDeferred: [ObjectIdentifier: PendingDeferredClose] = [:]
        for (docID, entry) in pendingDeferredClosesByDocID {
            guard let doc = entry.document else { continue }
            if adoptedDocumentsByID[docID]?.document === doc {
                continue
            }
            let stillCompeting = entry.paths.contains { path in
                !(inFlightOpenRequestsByPath[path]?.isEmpty ?? true)
            }
            if stillCompeting {
                remainingDeferred[docID] = entry
            } else {
                readyToDispose.append(entry)
            }
        }
        pendingDeferredClosesByDocID = remainingDeferred
        lock.unlock()
        guard !readyToDispose.isEmpty else { return }
        let executeDisposals = { [weak self] in
            guard let self else { return }
            for entry in readyToDispose {
                guard let doc = entry.document else { continue }
                self.performUnadoptedCloseOnMain(
                    document: doc,
                    url: entry.url,
                    resolvedURL: entry.resolvedURL,
                    activationSeq: entry.activationSeq,
                    closeAction: entry.closeAction
                )
            }
        }
        if Thread.isMainThread {
            executeDisposals()
        } else {
            DispatchQueue.main.async(execute: executeDisposals)
        }
    }

    func nextActivationSequence() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        latestActivationSequence &+= 1
        return latestActivationSequence
    }

    func isActivationCurrent(_ sequence: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sequence == latestActivationSequence
    }

    func markSupersededScenePath(
        _ url: URL,
        sequence: UInt64,
        document: NSDocument? = nil,
        windows: [NSWindow] = []
    ) {
        let key = url.standardizedFileURL.path
        let windowIDs = Set(windows.map { ObjectIdentifier($0) })
        let token = UUID()
        var observersToRemove: [NSObjectProtocol] = []
        lock.lock()
        guard sequence < latestActivationSequence else {
            lock.unlock()
            return
        }
        if let existing = suppressedScenesByPath[key],
           let oldObservers = closeObserversByToken.removeValue(forKey: existing.token) {
            observersToRemove = oldObservers
        }
        suppressedScenesByPath[key] = SuppressedSceneEntry(
            token: token,
            sequence: latestActivationSequence,
            document: document,
            cancelledWindowIDs: windowIDs
        )
        lock.unlock()
        for obs in observersToRemove {
            NotificationCenter.default.removeObserver(obs)
        }
        if !windows.isEmpty {
            let remainingLock = NSLock()
            var remainingWindowIDs = windowIDs
            var registered: [NSObjectProtocol] = []
            for win in windows {
                let winID = ObjectIdentifier(win)
                let obs = NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: win,
                    queue: .main
                ) { [weak self] _ in
                    remainingLock.lock()
                    remainingWindowIDs.remove(winID)
                    let allClosed = remainingWindowIDs.isEmpty
                    remainingLock.unlock()
                    if allClosed {
                        // Retire on the next main-queue turn so any in-flight same-tick `onAppear`
                        // of the closing cancelled scene is still suppressed, while any later
                        // independent open of the same path is never suppressed (R61 H-F05).
                        DispatchQueue.main.async { [weak self] in
                            self?.retireSuppressedScene(token: token)
                        }
                    }
                }
                registered.append(obs)
            }
            lock.lock()
            if suppressedScenesByPath[key]?.token == token {
                closeObserversByToken[token] = registered
            } else {
                lock.unlock()
                for obs in registered {
                    NotificationCenter.default.removeObserver(obs)
                }
                return
            }
            lock.unlock()
        }
    }

    private func retireSuppressedScene(token: UUID) {
        lock.lock()
        suppressedScenesByPath = suppressedScenesByPath.filter { $0.value.token != token }
        let removedObservers = closeObserversByToken.removeValue(forKey: token) ?? []
        lock.unlock()
        for obs in removedObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func clearSuppressedScenePath(_ url: URL) {
        let key = url.standardizedFileURL.path
        lock.lock()
        let removed = suppressedScenesByPath.removeValue(forKey: key)
        let observers = removed.flatMap { closeObserversByToken.removeValue(forKey: $0.token) } ?? []
        lock.unlock()
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func shouldRecordSceneAppearance(for url: URL, window: NSWindow? = nil) -> Bool {
        let key = url.standardizedFileURL.path
        var observersToRemove: [NSObjectProtocol] = []
        let result: Bool
        lock.lock()
        guard let entry = suppressedScenesByPath[key] else {
            lock.unlock()
            return true
        }
        // If a real window is provided and it is NOT one of the cancelled scene's windows,
        // this is a fresh independent open — never suppress it!
        if let window, !entry.cancelledWindowIDs.isEmpty {
            let incomingID = ObjectIdentifier(window)
            if entry.cancelledWindowIDs.contains(incomingID) {
                suppressedScenesByPath.removeValue(forKey: key)
                observersToRemove = closeObserversByToken.removeValue(forKey: entry.token) ?? []
                result = (entry.sequence != latestActivationSequence)
            } else {
                result = true
            }
            lock.unlock()
            for obs in observersToRemove { NotificationCenter.default.removeObserver(obs) }
            return result
        }
        suppressedScenesByPath.removeValue(forKey: key)
        observersToRemove = closeObserversByToken.removeValue(forKey: entry.token) ?? []
        // If the cancelled document already deallocated (closed without creating a scene),
        // treat the entry as retired so it cannot suppress a subsequent independent open.
        if entry.document == nil && !entry.cancelledWindowIDs.isEmpty {
            result = true
        } else if entry.sequence == latestActivationSequence {
            result = false
        } else {
            result = true
        }
        lock.unlock()
        for obs in observersToRemove { NotificationCenter.default.removeObserver(obs) }
        return result
    }

    func resetForTesting() {
        lock.lock()
        latestActivationSequence = 0
        suppressedScenesByPath.removeAll()
        inFlightOpenRequestsByPath.removeAll()
        adoptedDocumentsByID.removeAll()
        pendingDeferredClosesByDocID.removeAll()
        let allObservers = closeObserversByToken.values.flatMap { $0 }
        closeObserversByToken.removeAll()
        lock.unlock()
        for obs in allObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

/// SwiftUI owns its document controller. Keep durable history in the app menu
/// rather than replacing SwiftUI's private controller and breaking DocumentGroup.
struct RecentDocumentCommands: Commands {
    @ObservedObject private var history = RecentDocumentHistory.shared

    /// Computes concise menu titles for Open Recent items: uses `lastPathComponent` for unique
    /// basenames and appends the shortest unique parent path suffix when multiple entries share
    /// the same filename so keyboard navigation and VoiceOver distinguish them cleanly (H17-42).
    static func displayTitles(for urls: [URL]) -> [URL: String] {
        var groups: [String: [URL]] = [:]
        for url in urls {
            groups[url.lastPathComponent, default: []].append(url)
        }
        var result: [URL: String] = [:]
        for (filename, group) in groups {
            if group.count <= 1 {
                if let only = group.first {
                    result[only] = filename
                }
                continue
            }
            let parentLists: [(URL, [String])] = group.map { url in
                let comps = url.standardizedFileURL.deletingLastPathComponent().pathComponents
                    .filter { $0 != "/" && !$0.isEmpty }
                return (url, comps)
            }
            let maxDepth = parentLists.map { $0.1.count }.max() ?? 0
            for (url, comps) in parentLists {
                var chosenSuffix: String?
                if maxDepth > 0 {
                    for depth in 1...maxDepth {
                        let suffixFor: ([String]) -> String = { list in
                            let tail = list.suffix(depth)
                            return tail.isEmpty ? "/" : tail.joined(separator: "/")
                        }
                        let candidate = suffixFor(comps)
                        let collisions = parentLists.filter { $0.0 != url && suffixFor($0.1) == candidate }
                        if collisions.isEmpty {
                            chosenSuffix = candidate
                            break
                        }
                    }
                }
                let disambiguator = chosenSuffix ?? url.standardizedFileURL.deletingLastPathComponent().path
                result[url] = "\(filename) — \(disambiguator)"
            }
        }
        return result
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(NSLocalizedString("New Document", comment: "File menu")) {
                NSDocumentController.shared.newDocument(nil)
            }.keyboardShortcut("n")
            Menu(NSLocalizedString("Open Recent", comment: "File menu")) {
                let titles = Self.displayTitles(for: history.urls)
                ForEach(history.urls, id: \.self) { url in
                    let label = titles[url] ?? url.lastPathComponent
                    Button(label) { open(url) }
                        .accessibilityLabel(Text(label))
                        .help(url.path)
                }
                Divider()
                Button(NSLocalizedString("Clear Menu", comment: "Recent documents menu")) {
                    history.clear()
                    NSDocumentController.shared.clearRecentDocuments(nil)
                }.disabled(history.urls.isEmpty)
            }
        }
    }

    private func open(_ url: URL) {
        Self.openURL(url, history: history)
    }

    /// Executes an Open Recent selection with monotonic activation and requested-path arrival
    /// sequencing checked at every async boundary (before opening, before presentation, before
    /// history recording, before failure capture, and immediately before presenting recovery).
    /// Opens with `display: false` until the activation token is rechecked on MainActor so a
    /// superseded document is never shown over a newer selection or allowed to prepend itself
    /// via scene appearance (R52 Host F-02, R59 H-F13).
    static func openURL(
        _ url: URL,
        history: RecentDocumentHistory = .shared,
        sequencer: RecentDocumentOpenSequencer = .shared,
        resolve: @escaping (URL, @escaping (Result<URL, Error>) -> Void) -> Void = { target, completion in
            DocumentOpenSupport.resolveForOpeningAsync(target, completion: completion)
        },
        openDocument: @escaping (URL, @escaping (NSDocument?, Bool, Error?) -> Void) -> Void = { resolvedURL, completion in
            NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: false, completionHandler: completion)
        },
        presentDocument: ((NSDocument, Bool) -> Void)? = nil,
        closeSupersededDocument: ((NSDocument) -> Void)? = nil,
        recordHistory: ((URL, URL?) -> Void)? = nil,
        captureFailure: @escaping (Error, URL, @escaping (ErrorIncident) -> Void) -> Void = { error, target, completion in
            DocumentOpenSupport.captureOpenFailureAsync(error, for: target, completion: completion)
        },
        presentFailure: ((ErrorIncident, URL) -> Void)? = nil,
        onSuperseded: (() -> Void)? = nil
    ) {
        let activationSeq = sequencer.nextActivationSequence()
        sequencer.clearSuppressedScenePath(url)
        let arrivalSeq = DocumentPositionStore.nextArrivalSequence()
        let requestedPath = url.standardizedFileURL.path
        let openRequestID = UUID()
        sequencer.registerInFlightOpen(openRequestID, paths: [requestedPath])
        let arrivalLease = AppDelegate.beginRequestedURLArrival(arrivalSeq, for: requestedPath)

        func finishRequest() {
            sequencer.finishInFlightOpen(openRequestID)
            arrivalLease.finish()
        }

        func isCurrent() -> Bool {
            sequencer.isActivationCurrent(activationSeq)
                && AppDelegate.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath)
        }

        let presentRecovery: (ErrorIncident, URL) -> Void = presentFailure ?? { incident, targetURL in
            let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: targetURL) {
                NSDocumentController.shared.openDocument(nil)
            }
            ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
        }

        let commitHistory: (URL, URL?) -> Void = recordHistory ?? { resolvedURL, replacedURL in
            history.record(resolvedURL, replacing: replacedURL)
        }

        // R62 H-F02: Always ensure a winning hidden open creates window controllers when the
        // reused NSDocument currently has none, even if AppKit reported `alreadyOpen == true`.
        let showDoc: (NSDocument, Bool) -> Void = presentDocument ?? { doc, _ in
            if doc.windowControllers.isEmpty {
                doc.makeWindowControllers()
            }
            doc.showWindows()
        }

        let closeDoc: (NSDocument) -> Void = closeSupersededDocument ?? { doc in
            doc.close()
        }

        resolve(url) { result in
            switch result {
            case .failure(let error):
                guard isCurrent() else {
                    finishRequest()
                    onSuperseded?()
                    return
                }
                captureFailure(error, url) { incident in
                    defer { finishRequest() }
                    guard isCurrent() else {
                        onSuperseded?()
                        return
                    }
                    presentRecovery(incident, url)
                }
            case .success(let resolvedURL):
                let resolvedPath = resolvedURL.standardizedFileURL.path
                sequencer.addInFlightOpenPaths(openRequestID, paths: [resolvedPath])
                guard isCurrent() else {
                    // R60 H-F04: No document was opened for this superseded request, so never
                    // install a dangling scene-appearance suppression marker that could suppress a
                    // later independent open of the same file.
                    finishRequest()
                    onSuperseded?()
                    return
                }
                sequencer.clearSuppressedScenePath(resolvedURL)
                openDocument(resolvedURL) { document, documentWasAlreadyOpen, error in
                    DispatchQueue.main.async {
                        guard isCurrent() else {
                            // R61 H-F05 & R62 H-F02: Never close a document adopted or visibly
                            // presented by a newer competing open, and defer disposal until
                            // competing opens for the same path settle.
                            if let document, !documentWasAlreadyOpen {
                                sequencer.deferOrCloseSupersededDocument(
                                    document,
                                    requestID: openRequestID,
                                    paths: [requestedPath, resolvedPath],
                                    url: url,
                                    resolvedURL: resolvedURL,
                                    activationSeq: activationSeq,
                                    closeAction: closeDoc
                                )
                            }
                            finishRequest()
                            onSuperseded?()
                            return
                        }
                        if let error {
                            captureFailure(error, resolvedURL) { incident in
                                defer { finishRequest() }
                                guard isCurrent() else {
                                    onSuperseded?()
                                    return
                                }
                                presentRecovery(incident, resolvedURL)
                            }
                        } else {
                            defer { finishRequest() }
                            if let document {
                                sequencer.markDocumentAdopted(document)
                                showDoc(document, documentWasAlreadyOpen)
                            }
                            commitHistory(resolvedURL, resolvedURL != url ? url : nil)
                        }
                    }
                }
            }
        }
    }
}
