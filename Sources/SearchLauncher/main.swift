import AppKit
import Foundation
import Security
import os.log

private let extensionURL = Bundle.main.bundleURL.deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
private let appURL = extensionURL.deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

private let selfTeamIdentifier: String? = {
    var selfCode: SecCode?
    guard SecCodeCopySelf(SecCSFlags(rawValue: 0), &selfCode) == errSecSuccess, let selfCode else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(selfCode, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess, let staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any],
          let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
          !team.isEmpty else { return nil }
    return team
}()

private func auditTokenData(for connection: NSXPCConnection) -> Data? {
    guard connection.responds(to: NSSelectorFromString("auditToken")),
          let value = connection.value(forKey: "auditToken") as? NSValue else { return nil }
    var token = audit_token_t()
    let size = MemoryLayout<audit_token_t>.size
    var valueSize = 0
    NSGetSizeAndAlignment(value.objCType, &valueSize, nil)
    guard valueSize == size else { return nil }
    value.getValue(&token, size: size)
    return withUnsafeBytes(of: &token) { Data($0) }
}

private func trustedPreview(_ connection: NSXPCConnection) -> Bool {
    guard connection.effectiveUserIdentifier == getuid(), connection.processIdentifier > 0 else { return false }
    var code: SecCode?
    let attributes: CFDictionary
    if let tokenData = auditTokenData(for: connection) {
        attributes = [kSecGuestAttributeAudit as String: tokenData as CFData] as CFDictionary
    } else {
        return false
    }
    guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(rawValue: 0), &code) == errSecSuccess,
          let code, SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else { return false }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess,
          let staticCode else { return false }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dictionary = info as? [String: Any],
          let executable = dictionary[kSecCodeInfoMainExecutable as String] as? URL else { return false }
    let expected = extensionURL.appendingPathComponent("Contents/MacOS/MarkdownPreview")
    return SearchLaunchPolicy.acceptsPeer(
        sameUser: true,
        validSignature: true,
        identifier: dictionary[kSecCodeInfoIdentifier as String] as? String ?? "",
        expectedExecutable: executable.standardizedFileURL.resolvingSymlinksInPath() == expected.standardizedFileURL.resolvingSymlinksInPath(),
        expectedTeamIdentifier: selfTeamIdentifier,
        peerTeamIdentifier: dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    )
}

private final class Launcher: NSObject, SearchLaunchServing {
    func flushUsage(reply: @escaping (Bool) -> Void) {
        UsageTelemetry.shared.flush(completion: reply)
    }
    func openDocument(_ value: String, reply: @escaping (Bool) -> Void) {
        guard value.utf8.count <= 8192, let url = URL(string: value), url.host == "open",
              let request = DocumentOpenRequest(url: url), !request.wantsSearch,
              let searchURL = DocumentOpenRequest.searchURL(for: request.fileURL), SearchLaunchPolicy.request(searchURL.absoluteString) != nil,
              Bundle(url: appURL)?.bundleIdentifier == "com.xykong.Markdown" else { reply(false); return }
        DispatchQueue.main.async {
            let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true; configuration.promptsUserIfNeeded = false
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in reply(error == nil) }
        }
    }
    func reportDocumentError(_ data: Data, reply: @escaping (Bool) -> Void) {
        guard Bundle(url: appURL)?.bundleIdentifier == "com.xykong.Markdown",
              let transfer = IncidentDocumentTransfer.decode(data) else { reply(false); return }
        FeedbackHandoffBrokerCoordinator.shared.dispatch(operationID: transfer.request.operationID, reply: reply) { settle in
            do {
                let token = try transfer.persist()
                var request = transfer.request
                request.transferToken = token
                self.deliverFeedbackRequest(request, cleanupTransferToken: token, reply: settle)
            } catch {
                settle(false)
            }
        }
    }
    func reportError(_ data: Data, reply: @escaping (Bool) -> Void) {
        guard Bundle(url: appURL)?.bundleIdentifier == "com.xykong.Markdown",
              var request = IncidentFeedbackRequest.decode(data) else { reply(false); return }
        // Only reportDocumentError mints and attaches a document transfer token.
        request.transferToken = nil
        FeedbackHandoffBrokerCoordinator.shared.dispatch(operationID: request.operationID, reply: reply) { settle in
            self.deliverFeedbackRequest(request, cleanupTransferToken: nil, reply: settle)
        }
    }
    func openPrefilledFeedbackIssue(_ data: Data, reply: @escaping (Bool) -> Void) {
        guard let request = IncidentFeedbackRequest.decode(data),
              !request.review,
              request.materialReview != true,
              request.followUp != true,
              request.transferToken == nil,
              request.includeDocument != true else {
            reply(false)
            return
        }
        let githubURL = request.incident.feedbackURL(
            includeDiagnostics: request.includeDiagnostics,
            notes: request.notes
        )
        FeedbackHandoffBrokerCoordinator.shared.dispatch(operationID: request.operationID, reply: reply) { settle in
            DispatchQueue.main.async {
                let opened = NSWorkspace.shared.open(githubURL)
                if opened, request.trackReplies != false {
                    // Persist an ID-only pending discovery marker after confirmed browser handoff
                    // so My Feedback can match the published issue without carrying notes/documents (Q16-11).
                    _ = try? PendingDirectFeedbackRegistration(
                        incidentID: request.incident.id,
                        date: request.incident.date,
                        createdAt: Date()
                    ).persist()
                }
                settle(opened)
            }
        }
    }
    private func deliverFeedbackRequest(_ request: IncidentFeedbackRequest, cleanupTransferToken: UUID?, reply: @escaping (Bool) -> Void) {
        let handoffToken: UUID
        do {
            handoffToken = try IncidentFeedbackHandoff(request: request, createdAt: Date()).persist()
        } catch {
            if let cleanupTransferToken { IncidentDocumentTransfer.remove(token: cleanupTransferToken) }
            reply(false)
            return
        }
        let url = IncidentFeedbackHandoff.hostURL(for: handoffToken)
        DispatchQueue.main.async {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.promptsUserIfNeeded = false
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
                if error != nil {
                    IncidentFeedbackHandoff.remove(token: handoffToken)
                    if let cleanupTransferToken { IncidentDocumentTransfer.remove(token: cleanupTransferToken) }
                    reply(false)
                } else {
                    reply(true)
                }
            }
        }
    }
    func openGitHubRepository(reply: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            reply(NSWorkspace.shared.open(URL(string: "https://github.com/xykong/flux-markdown")!))
        }
    }

    func openDocumentSearch(_ value: String, reply: @escaping (Bool) -> Void) {
        guard SearchLaunchPolicy.request(value) != nil, let url = URL(string: value),
              Bundle(url: appURL)?.bundleIdentifier == "com.xykong.Markdown" else { reply(false); return }
        DispatchQueue.main.async {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.promptsUserIfNeeded = false
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
                if let error = error as NSError? {
                    os_log("Search broker launch failed (domain=%{public}@ code=%{public}ld)",
                        log: OSLog(subsystem: "com.markdownquicklook.app", category: "SearchLauncher"),
                        type: .error, error.domain, error.code)
                }
                reply(error == nil)
            }
        }
    }
}

private final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard trustedPreview(connection) else { return false }
        connection.exportedInterface = NSXPCInterface(with: SearchLaunchServing.self)
        connection.exportedObject = Launcher()
        connection.resume()
        return true
    }
}

private let delegate = ServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
