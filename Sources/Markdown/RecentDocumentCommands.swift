import SwiftUI
import AppKit

/// Serializes Open Recent activation tokens so a slow earlier selection can never open,
/// overwrite recent history, or present its failure over a newer Open Recent selection (R52 F-02, R59 H-F13).
final class RecentDocumentOpenSequencer {
    static let shared = RecentDocumentOpenSequencer()

    private let lock = NSLock()
    private var latestActivationSequence: UInt64 = 0
    /// Tracks recently superseded Open Recent URLs so a SwiftUI scene that still runs `onAppear`
    /// for a cancelled/superseded document open does not prepend it to recent history or update
    /// restoration state over the newer winning selection (R59 H-F13).
    private var suppressedScenePaths: [String: UInt64] = [:]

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

    func markSupersededScenePath(_ url: URL, sequence: UInt64) {
        let key = url.standardizedFileURL.path
        lock.lock()
        if sequence < latestActivationSequence {
            suppressedScenePaths[key] = latestActivationSequence
        }
        lock.unlock()
    }

    func clearSuppressedScenePath(_ url: URL) {
        let key = url.standardizedFileURL.path
        lock.lock()
        suppressedScenePaths.removeValue(forKey: key)
        lock.unlock()
    }

    func shouldRecordSceneAppearance(for url: URL) -> Bool {
        let key = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        guard let suppressedAt = suppressedScenePaths[key] else { return true }
        if suppressedAt == latestActivationSequence {
            suppressedScenePaths.removeValue(forKey: key)
            return false
        }
        suppressedScenePaths.removeValue(forKey: key)
        return true
    }

    func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        latestActivationSequence = 0
        suppressedScenePaths.removeAll()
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
        let arrivalLease = AppDelegate.beginRequestedURLArrival(arrivalSeq, for: requestedPath)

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

        let showDoc: (NSDocument, Bool) -> Void = presentDocument ?? { doc, alreadyOpen in
            if !alreadyOpen && doc.windowControllers.isEmpty {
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
                    arrivalLease.finish()
                    onSuperseded?()
                    return
                }
                captureFailure(error, url) { incident in
                    defer { arrivalLease.finish() }
                    guard isCurrent() else {
                        onSuperseded?()
                        return
                    }
                    presentRecovery(incident, url)
                }
            case .success(let resolvedURL):
                guard isCurrent() else {
                    // R60 H-F04: No document was opened for this superseded request, so never
                    // install a dangling scene-appearance suppression marker that could suppress a
                    // later independent open of the same file.
                    arrivalLease.finish()
                    onSuperseded?()
                    return
                }
                sequencer.clearSuppressedScenePath(resolvedURL)
                openDocument(resolvedURL) { document, documentWasAlreadyOpen, error in
                    DispatchQueue.main.async {
                        guard isCurrent() else {
                            // Suppress SwiftUI scene appearance ONLY when this superseded request
                            // actually opened a new document instance that might still emit `onAppear`.
                            if let document, !documentWasAlreadyOpen {
                                sequencer.markSupersededScenePath(url, sequence: activationSeq)
                                sequencer.markSupersededScenePath(resolvedURL, sequence: activationSeq)
                                closeDoc(document)
                            }
                            arrivalLease.finish()
                            onSuperseded?()
                            return
                        }
                        if let error {
                            captureFailure(error, resolvedURL) { incident in
                                defer { arrivalLease.finish() }
                                guard isCurrent() else {
                                    onSuperseded?()
                                    return
                                }
                                presentRecovery(incident, resolvedURL)
                            }
                        } else {
                            defer { arrivalLease.finish() }
                            if let document {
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
