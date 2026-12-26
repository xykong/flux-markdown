import AppKit

/// A browser handoff, not an authenticated GitHub starring operation.
enum GitHubStar {
    static let didOpenRepository = Notification.Name("FluxMarkdown.GitHubRepositoryOpened")
    static let repository = URL(string: "https://github.com/xykong/flux-markdown")!

    @discardableResult
    static func openRepository(
        using open: (URL) -> Bool = { NSWorkspace.shared.open($0) },
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        let success = open(repository)
        if success { notificationCenter.post(name: didOpenRepository, object: nil) }
        return success
    }

    static func showRepository() {
        guard !openRepository() else { return }
        ErrorFeedback.present(ErrorFeedback.capture(.browser, useCachedPreferences: Thread.isMainThread), recoveryTitle: "Copy Link", recovery: {
            SafePasteboard.copyLinkWithAlertFallback(repository.absoluteString)
        })
        return
    }
}
