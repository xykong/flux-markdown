import SwiftUI
import AppKit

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
        DocumentOpenSupport.resolveForOpeningAsync(url) { result in
            switch result {
            case .failure(let error):
                DocumentOpenSupport.captureOpenFailureAsync(error, for: url) { incident in
                    let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: url) {
                        NSDocumentController.shared.openDocument(nil)
                    }
                    ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                }
            case .success(let resolvedURL):
                NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                    DispatchQueue.main.async {
                        if let error {
                            DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) {
                                    NSDocumentController.shared.openDocument(nil)
                                }
                                ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                            }
                        } else {
                            history.record(resolvedURL, replacing: resolvedURL != url ? url : nil)
                        }
                    }
                }
            }
        }
    }
}
