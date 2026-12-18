import SwiftUI
import AppKit

/// SwiftUI owns its document controller. Keep durable history in the app menu
/// rather than replacing SwiftUI's private controller and breaking DocumentGroup.
struct RecentDocumentCommands: Commands {
    @ObservedObject private var history = RecentDocumentHistory.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(NSLocalizedString("New Document", comment: "File menu")) {
                NSDocumentController.shared.newDocument(nil)
            }.keyboardShortcut("n")
            Menu(NSLocalizedString("Open Recent", comment: "File menu")) {
                ForEach(history.urls, id: \.self) { url in
                    Button(url.lastPathComponent) { open(url) }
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
