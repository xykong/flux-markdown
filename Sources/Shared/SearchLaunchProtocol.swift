import Foundation

enum BrokerLaunchStatus: Int {
    case failed = 0
    case confirmed = 1
    case unconfirmed = 2
}

@objc(FluxMarkdownSearchLaunchServing)
protocol SearchLaunchServing {
    func flushUsage(reply: @escaping (Bool) -> Void)
    func reportDocumentError(_ transfer: Data, reply: @escaping (Int) -> Void)
    func reportError(_ request: Data, reply: @escaping (Int) -> Void)
    func openPrefilledFeedbackIssue(_ request: Data, reply: @escaping (Bool) -> Void)
    func openDocument(_ request: String, reply: @escaping (Bool) -> Void)
    func openGitHubRepository(reply: @escaping (Bool) -> Void)
    func openDocumentSearch(_ request: String, reply: @escaping (Bool) -> Void)
}

enum SearchLaunchPolicy {
    static let serviceName = "com.xykong.Markdown.SearchLauncher"
    static func request(_ value: String) -> DocumentOpenRequest? {
        guard value.utf8.count <= 8192, let url = URL(string: value), url.host == "open",
              let request = DocumentOpenRequest(url: url), request.wantsSearch else { return nil }
        let extensions: Set<String> = ["md", "markdown", "mdown", "mdx", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "mkd", "mkdn", "mkdown", "mdwn", "tsv"]
        return extensions.contains(request.fileURL.pathExtension.lowercased()) ? request : nil
    }
    static func acceptsPeer(sameUser: Bool, validSignature: Bool, identifier: String,
                            expectedExecutable: Bool,
                            expectedTeamIdentifier: String? = nil,
                            peerTeamIdentifier: String? = nil) -> Bool {
        guard sameUser && validSignature && identifier == "com.xykong.Markdown.QuickLook" && expectedExecutable else {
            return false
        }
        if let expectedTeam = expectedTeamIdentifier, !expectedTeam.isEmpty {
            return peerTeamIdentifier == expectedTeam
        }
        return true
    }
}
