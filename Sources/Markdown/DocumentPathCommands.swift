import SwiftUI
import AppKit

struct DocumentPathCommands: Commands {
    @ObservedObject private var selection = DocumentPathSelection.shared
    private var url: URL? { selection.url }

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            Button(NSLocalizedString("Copy Document Path", comment: "Copy absolute document path")) {
                guard let url, url.isFileURL else { return }
                copy(url)
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(url?.isFileURL != true)

            Button(NSLocalizedString("Reveal in Finder", comment: "Reveal document in Finder")) {
                guard let url, url.isFileURL else { return }
                DocumentFinderReveal.revealWithFeedback(url)
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(url?.isFileURL != true)
        }
    }

    /// Injectable hooks for deterministic verification of retry and selectable-path fallback (H16-25).
    static var copyWriterForTesting: ((URL) -> Bool)?
    static var failurePresenterForTesting: ((ErrorIncident, String, @escaping () -> Void) -> Void)?
    static var selectableFallbackPresenterForTesting: ((ErrorIncident, String) -> Void)?

    static func copyPathWithRecovery(_ url: URL) {
        let writer = copyWriterForTesting ?? { DocumentPathClipboard.copy($0) }
        guard !writer(url) else { return }
        let incident = ErrorFeedback.capture(.copy)
        func attemptRetry() {
            if writer(url) { return }
            if let fallbackPresenter = selectableFallbackPresenterForTesting {
                fallbackPresenter(incident, url.path)
                return
            }
            guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text(incident.displayTitle)
            alert.informativeText = ErrorFeedback.text("Could not copy the document path. Select it below to copy manually.")
            alert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(address: url.path, draft: IncidentDraft(incident))
            alert.addButton(withTitle: ErrorFeedback.text("Close"))
            alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
            if alert.runModal() == .alertSecondButtonReturn {
                ErrorFeedback.report(IncidentDraft(incident), failure: { ErrorFeedback.showDraft($0, failed: true) })
            }
        }
        if let presenter = failurePresenterForTesting {
            presenter(incident, "Try Again", attemptRetry)
        } else {
            ErrorFeedback.present(incident, recoveryTitle: "Try Again", recovery: attemptRetry)
        }
    }

    private func copy(_ url: URL) {
        Self.copyPathWithRecovery(url)
    }
}

struct DocumentPathContext: NSViewRepresentable {
    let url: URL?
    final class ContextView: NSView {
        var url: URL?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }
        func refresh() {
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                DocumentPathSelection.shared.register(self.url, for: window)
            }
        }
    }
    func makeNSView(context: Context) -> ContextView {
        let view = ContextView(); view.url = url; return view
    }
    func updateNSView(_ view: ContextView, context: Context) { view.url = url; view.refresh() }
}
