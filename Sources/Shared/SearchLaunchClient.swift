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

    /// R45 F-11 & R46 F-01: Synchronized one-shot XPC launch state retained in an active table
    /// until one terminal callback (reply, error, interruption, invalidation, or deadline timer)
    /// wins, then immediately unregistered while cancelling its timer and releasing captures/XPC.
    private final class OneShotLaunchState: @unchecked Sendable {
        private static let activeLock = NSLock()
        private static var activeStates: [ObjectIdentifier: OneShotLaunchState] = [:]

        static var activeStateCountForTesting: Int {
            activeLock.lock()
            defer { activeLock.unlock() }
            return activeStates.count
        }

        private let lock = NSLock()
        private var completed = false
        private var dispatched = false
        private var connection: NSXPCConnection?
        private var completion: ((SearchLaunchOutcome) -> Void)?
        private var timer: DispatchSourceTimer?

        init(connection: NSXPCConnection?, completion: @escaping (SearchLaunchOutcome) -> Void) {
            self.connection = connection
            self.completion = completion
            let key = ObjectIdentifier(self)
            Self.activeLock.lock()
            Self.activeStates[key] = self
            Self.activeLock.unlock()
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

            let key = ObjectIdentifier(self)
            Self.activeLock.lock()
            Self.activeStates.removeValue(forKey: key)
            Self.activeLock.unlock()

            t?.cancel()
            conn?.interruptionHandler = nil
            conn?.invalidationHandler = nil
            conn?.invalidate()
            if let cb {
                DispatchQueue.main.async { cb(outcome) }
            }
        }
    }

    internal static var activeLaunchStateCountForTesting: Int {
        OneShotLaunchState.activeStateCountForTesting
    }

    /// Test seam exercising the exact production weak-handler ownership graph (weak reply, weak
    /// interruption/invalidation, weak timer) without requiring a live XPC Mach service (R46 F-01).
    internal static func performWithWeakHandlerGraphForTesting(
        timeout: TimeInterval = 8,
        completion: @escaping (SearchLaunchOutcome) -> Void,
        bind: (
            _ deliverReply: @escaping (SearchLaunchOutcome) -> Void,
            _ triggerInterruption: @escaping () -> Void,
            _ triggerError: @escaping () -> Void
        ) -> Void
    ) {
        let state = OneShotLaunchState(connection: nil, completion: completion)
        let triggerInterruption: () -> Void = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        let triggerError: () -> Void = { [weak state] in
            guard let state else { return }
            state.finish(state.wasDispatched ? .unconfirmedTimeout : .failed)
        }
        let deliverReply: (SearchLaunchOutcome) -> Void = { [weak state] outcome in
            state?.finish(outcome)
        }
        state.markDispatched()
        state.armTimeout(timeout)
        bind(deliverReply, triggerInterruption, triggerError)
    }

    internal static func performWithProxyForTesting(
        _ action: (@escaping (SearchLaunchOutcome) -> Void) -> Void,
        timeout: TimeInterval = 8,
        completion: @escaping (SearchLaunchOutcome) -> Void
    ) {
        let state = OneShotLaunchState(connection: nil, completion: completion)
        state.markDispatched()
        state.armTimeout(timeout)
        action { [weak state] outcome in
            state?.finish(outcome)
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
