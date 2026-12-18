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
        switch DocumentOpenSupport.resolveForOpening(url) {
        case .failure(let error):
            let incident = DocumentOpenSupport.captureOpenFailure(error, for: url)
            ErrorFeedback.present(incident, recoveryTitle: "Choose Another File", recovery: {
                NSDocumentController.shared.openDocument(nil)
            })
        case .success(let resolvedURL):
            NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                if let error {
                    let incident = DocumentOpenSupport.captureOpenFailure(error, for: resolvedURL)
                    ErrorFeedback.present(incident, recoveryTitle: "Choose Another File", recovery: {
                        NSDocumentController.shared.openDocument(nil)
                    })
                } else { history.record(resolvedURL) }
            }
        }
    }
}
