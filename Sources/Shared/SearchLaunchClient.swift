import Foundation

enum SearchLaunchOutcome: Equatable {
    case confirmed
    case confirmedTrackingPending
    case failed
    case unconfirmedTimeout
}

enum SearchLaunchClient {
    static func flushUsage(completion: @escaping (Bool) -> Void) {
        perform({ $0.flushUsage(reply: $1) }, timeout: 20, completion: completion)
    }
    static func openForReading(_ fileURL: URL, completion: @escaping (Bool) -> Void) {
        openForReadingWithOutcome(fileURL) { completion($0 == .confirmed) }
    }
    static func openForReadingWithOutcome(_ fileURL: URL, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard let searchURL = DocumentOpenRequest.searchURL(for: fileURL), SearchLaunchPolicy.request(searchURL.absoluteString) != nil,
              var components = URLComponents(url: searchURL, resolvingAgainstBaseURL: false) else { completion(.failed); return }
        components.queryItems?.removeAll { $0.name == "find" }
        guard let url = components.url else { completion(.failed); return }
        performWithOutcome({ $0.openDocument(url.absoluteString, reply: $1) }, completion: completion)
    }
    static func reportDocumentError(_ data: Data, completion: @escaping (Bool) -> Void) {
        reportDocumentErrorWithOutcome(data) { completion($0 == .confirmed) }
    }
    static func reportDocumentErrorWithOutcome(_ data: Data, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard IncidentDocumentTransfer.decode(data) != nil else { completion(.failed); return }
        performWithStatusOutcome({ $0.reportDocumentError(data, reply: $1) }, timeout: 20, completion: completion)
    }
    static func reportError(_ data: Data, completion: @escaping (Bool) -> Void) {
        reportErrorWithOutcome(data) { completion($0 == .confirmed) }
    }
    static func reportErrorWithOutcome(_ data: Data, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard IncidentFeedbackRequest.decode(data) != nil else { completion(.failed); return }
        performWithStatusOutcome({ $0.reportError(data, reply: $1) }, timeout: 8, completion: completion)
    }
    static func openPrefilledFeedbackIssue(_ data: Data, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard let req = IncidentFeedbackRequest.decode(data),
              !req.review, req.materialReview != true, req.followUp != true,
              req.transferToken == nil, req.includeDocument != true else {
            completion(.failed)
            return
        }
        performWithStatusOutcome({ $0.openPrefilledFeedbackIssue(data, reply: $1) }, timeout: 8, completion: completion)
    }
    /// Marker-only reply-tracking registration retry that NEVER launches a browser tab (Q24-12).
    static func registerFeedbackTracking(_ data: Data, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard PendingDirectFeedbackRegistration.decode(data) != nil else {
            completion(.failed)
            return
        }
        performWithStatusOutcome({ $0.registerFeedbackTracking(data, reply: $1) }, timeout: 8, completion: completion)
    }
    static func open(_ url: URL, completion: @escaping (Bool) -> Void) {
        openWithOutcome(url) { completion($0 == .confirmed) }
    }
    static func openWithOutcome(_ url: URL, completion: @escaping (SearchLaunchOutcome) -> Void) {
        guard SearchLaunchPolicy.request(url.absoluteString) != nil else { completion(.failed); return }
        performWithOutcome({ $0.openDocumentSearch(url.absoluteString, reply: $1) }, completion: completion)
    }

    static func openGitHubRepository(completion: @escaping (Bool) -> Void) {
        openGitHubRepositoryWithOutcome { completion($0 == .confirmed) }
    }

    static func openGitHubRepositoryWithOutcome(completion: @escaping (SearchLaunchOutcome) -> Void) {
        performWithOutcome { $0.openGitHubRepository(reply: $1) } completion: { completion($0) }
    }

    private static func perform(_ action: (SearchLaunchServing, @escaping (Bool) -> Void) -> Void,
                                timeout: TimeInterval = 8, completion: @escaping (Bool) -> Void) {
        performWithOutcome(action, timeout: timeout) { completion($0 == .confirmed) }
    }

    private static func performWithStatusOutcome(_ action: (SearchLaunchServing, @escaping (Int) -> Void) -> Void,
                                                 timeout: TimeInterval = 8,
                                                 completion: @escaping (SearchLaunchOutcome) -> Void) {
        let connection = NSXPCConnection(serviceName: SearchLaunchPolicy.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: SearchLaunchServing.self)
        let lock = NSLock()
        var completed = false
        var dispatched = false
        func finish(_ outcome: SearchLaunchOutcome) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            lock.unlock()
            connection.interruptionHandler = nil
            connection.invalidationHandler = nil
            connection.invalidate()
            DispatchQueue.main.async { completion(outcome) }
        }
        connection.interruptionHandler = {
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.invalidationHandler = {
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }) as? SearchLaunchServing else {
            finish(.failed); return
        }
        lock.lock(); dispatched = true; lock.unlock()
        action(proxy) { rawStatus in
            switch BrokerLaunchStatus(rawValue: rawStatus) {
            case .confirmed: finish(.confirmed)
            case .confirmedTrackingPending: finish(.confirmedTrackingPending)
            case .unconfirmed: finish(.unconfirmedTimeout)
            case .failed, .none: finish(.failed)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            finish(.unconfirmedTimeout)
        }
    }

    private static func performWithOutcome(_ action: (SearchLaunchServing, @escaping (Bool) -> Void) -> Void,
                                           timeout: TimeInterval = 8,
                                           completion: @escaping (SearchLaunchOutcome) -> Void) {
        let connection = NSXPCConnection(serviceName: SearchLaunchPolicy.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: SearchLaunchServing.self)
        let lock = NSLock()
        var completed = false
        var dispatched = false
        func finish(_ outcome: SearchLaunchOutcome) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            lock.unlock()
            connection.interruptionHandler = nil
            connection.invalidationHandler = nil
            connection.invalidate()
            DispatchQueue.main.async { completion(outcome) }
        }
        connection.interruptionHandler = {
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.invalidationHandler = {
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            lock.lock(); let wasDispatched = dispatched; lock.unlock()
            finish(wasDispatched ? .unconfirmedTimeout : .failed)
        }) as? SearchLaunchServing else {
            finish(.failed); return
        }
        lock.lock(); dispatched = true; lock.unlock()
        action(proxy) { ok in
            finish(ok ? .confirmed : .failed)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            finish(.unconfirmedTimeout)
        }
    }
}
