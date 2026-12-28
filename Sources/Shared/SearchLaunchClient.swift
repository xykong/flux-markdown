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

    /// R45 F-11: Synchronized one-shot XPC launch state that cancels its deadline timer and
    /// releases both completion callback captures and the `NSXPCConnection` immediately on settlement
    /// so completed requests never retain objects or wake the main queue until timeout expires.
    private final class OneShotLaunchState: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false
        private var dispatched = false
        private var connection: NSXPCConnection?
        private var completion: ((SearchLaunchOutcome) -> Void)?
        private var timer: DispatchSourceTimer?

        init(connection: NSXPCConnection?, completion: @escaping (SearchLaunchOutcome) -> Void) {
            self.connection = connection
            self.completion = completion
        }

        func markDispatched() {
            lock.lock()
            dispatched = true
            lock.unlock()
        }

        var wasDispatched: Bool {
            lock.lock()
            defer { lock.unlock() }
            return dispatched
        }

        func armTimeout(_ timeout: TimeInterval) {
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            source.schedule(deadline: .now() + max(0.01, timeout))
            source.setEventHandler { [weak self] in
                self?.finish(.unconfirmedTimeout)
            }
            lock.lock()
            if completed {
                lock.unlock()
                source.cancel()
                return
            }
            timer = source
            lock.unlock()
            source.resume()
        }

        func finish(_ outcome: SearchLaunchOutcome) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let cb = completion
            completion = nil
            let conn = connection
            connection = nil
            let t = timer
            timer = nil
            lock.unlock()

            t?.cancel()
            conn?.interruptionHandler = nil
            conn?.invalidationHandler = nil
            conn?.invalidate()
            if let cb {
                DispatchQueue.main.async { cb(outcome) }
            }
        }
    }

    internal static func performWithProxyForTesting(
        _ action: (@escaping (SearchLaunchOutcome) -> Void) -> Void,
        timeout: TimeInterval = 8,
        completion: @escaping (SearchLaunchOutcome) -> Void
    ) {
        let state = OneShotLaunchState(connection: nil, completion: completion)
        state.markDispatched()
        state.armTimeout(timeout)
        action { outcome in
            state.finish(outcome)
        }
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
        let state = OneShotLaunchState(connection: connection, completion: completion)
        connection.interruptionHandler = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.invalidationHandler = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak state] _ in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }) as? SearchLaunchServing else {
            state.finish(.failed)
            return
        }
        state.markDispatched()
        state.armTimeout(timeout)
        action(proxy) { [weak state] rawStatus in
            guard let state else { return }
            switch BrokerLaunchStatus(rawValue: rawStatus) {
            case .confirmed: state.finish(.confirmed)
            case .confirmedTrackingPending: state.finish(.confirmedTrackingPending)
            case .unconfirmed: state.finish(.unconfirmedTimeout)
            case .failed, .none: state.finish(.failed)
            }
        }
    }

    private static func performWithOutcome(_ action: (SearchLaunchServing, @escaping (Bool) -> Void) -> Void,
                                           timeout: TimeInterval = 8,
                                           completion: @escaping (SearchLaunchOutcome) -> Void) {
        let connection = NSXPCConnection(serviceName: SearchLaunchPolicy.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: SearchLaunchServing.self)
        let state = OneShotLaunchState(connection: connection, completion: completion)
        connection.interruptionHandler = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.invalidationHandler = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak state] _ in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }) as? SearchLaunchServing else {
            state.finish(.failed)
            return
        }
        state.markDispatched()
        state.armTimeout(timeout)
        action(proxy) { [weak state] ok in
            state?.finish(ok ? .confirmed : .failed)
        }
    }
}
