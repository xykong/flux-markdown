import SwiftUI
import WebKit
import os.log

/// All main-app windows share one serialized state and one visible invitation.
final class StarReminderStore: ObservableObject {
    static let shared = StarReminderStore(deferInitialLoad: true)
    static let key = "starReminderState.v1"
    @Published private(set) var state: StarReminderState
    @Published var owner: UUID?
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let deferInitialLoad: Bool
    private let ioQueue: DispatchQueue?
    private enum BaselineLoadState {
        case loading
        case unknownAfterTimeout
        case loaded
    }

    private let persistenceLock = NSLock()
    private var latestEncodedSnapshot: Data?
    private var pendingWriteSequence: UInt64 = 0
    private var completedWriteSequence: UInt64 = 0
    /// R62 H-F10: Tracks in-memory reading dates recorded while baseline hydration is still pending
    /// (`loading` or `unknownAfterTimeout`) so quit flushing waits within its bounded deadline for
    /// the baseline merge and resulting write instead of reporting immediate success at sequence 0.
    private var hasUnmergedReadingDatesLocked: Bool = false
    private var flushWaiters: [(id: UUID, targetSeq: UInt64, requiresMergeCompletion: Bool, completion: (Bool) -> Void)] = []
    private var baselineLoadState: BaselineLoadState
    private var initialLoadInFlight: Bool = false
    private var isInitialLoadPending: Bool { baselineLoadState != .loaded }
    private var hasExplicitLocalStopOrReenable = false
    /// R60 H-F10: Records the timestamp of an explicit re-enable during pending startup hydration
    /// (and any subsequent stop reason) so hydrating an older persisted record replays `reenable(at:)`
    /// cleanly, resetting `shownCount` and `lastShown` instead of inheriting stale display history.
    private var pendingReenableTimestampBeforeHydration: Date? = nil
    private var pendingFinalStopReasonBeforeHydration: StarReminderState.StopReason? = nil
    private var localReadingDatesBeforeHydration: [Date] = []
    private var readingDate: Date?
    private var readingSeconds: TimeInterval = 0
    private var observer: NSObjectProtocol?
    private let initialLoader: (() -> Data?)?
    internal var isInitialLoadPendingForTesting: Bool { baselineLoadState == .loading }
    internal var isBaselineLoadedForTesting: Bool { baselineLoadState == .loaded }
    internal var isBaselineUnknownAfterTimeoutForTesting: Bool { baselineLoadState == .unknownAfterTimeout }
    internal var flushWaiterCountForTesting: Int {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        return flushWaiters.count
    }
    internal var writerForTesting: ((Data) -> Void)?

    /// True while an asynchronous Star reminder preference write OR an unmerged reading date
    /// awaiting baseline hydration has not yet durably settled on `ioQueue` (R58 H-02, R62 H-F10).
    var hasPendingPersistence: Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        return pendingWriteSequence > completedWriteSequence || hasUnmergedReadingDatesLocked
    }

    /// Waits boundedly for all currently queued Star reminder writes (and any unmerged reading
    /// dates awaiting initial baseline hydration) to settle off-main before quit (R58 H-02, R59 H-F16, R62 H-F10).
    func waitForPendingPersistenceAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        persistenceLock.lock()
        let targetSeq = pendingWriteSequence
        let needsMerge = hasUnmergedReadingDatesLocked
        if !needsMerge && completedWriteSequence >= targetSeq {
            persistenceLock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let waiterID = UUID()
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        let finish: (Bool) -> Void = { [weak self] ok in
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer
            timer = nil
            settleLock.unlock()
            t?.cancel()
            if let self {
                self.persistenceLock.lock()
                self.flushWaiters.removeAll { $0.id == waiterID }
                self.persistenceLock.unlock()
            }
            DispatchQueue.main.async { completion(ok) }
        }
        flushWaiters.append((id: waiterID, targetSeq: targetSeq, requiresMergeCompletion: needsMerge, completion: finish))
        persistenceLock.unlock()

        let work = DispatchWorkItem { finish(false) }
        settleLock.lock()
        if !settled {
            timer = work
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: work)
        } else {
            settleLock.unlock()
        }
    }

    init(
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        notificationCenter: NotificationCenter = .default,
        deferInitialLoad: Bool = false,
        initialLoaderForTesting: (() -> Data?)? = nil,
        initialLoadTimeoutForTesting: TimeInterval? = nil
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.deferInitialLoad = deferInitialLoad
        self.initialLoader = initialLoaderForTesting
        if deferInitialLoad {
            let queue = DispatchQueue(label: "com.xykong.Markdown.StarReminderIO", qos: .utility)
            self.ioQueue = queue
            self.baselineLoadState = .loading
            self.initialLoadInFlight = true
            self.state = StarReminderState(firstSeen: now)
            // R51 Host F-01 & R59 H-F07: Hydrate persisted StarReminder state off the main thread
            // under a bounded watchdog while keeping an unknown baseline distinct from an absent key.
            // Automatic reading saves and invitations stay suppressed until the baseline recovers;
            // a late valid load merges over any local reading dates or explicit local stop/re-enable.
            let timeout = max(0.02, initialLoadTimeoutForTesting ?? 1.5)
            let watchdog = DispatchWorkItem { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.baselineLoadState == .loading else { return }
                    self.baselineLoadState = .unknownAfterTimeout
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
            let loader = initialLoaderForTesting ?? { defaults.data(forKey: Self.key) }
            queue.async { [weak self] in
                let raw = loader()
                let decoded = raw.flatMap { try? JSONDecoder().decode(StarReminderState.self, from: $0) }
                watchdog.cancel()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.initialLoadInFlight = false
                    self.baselineLoadState = .loaded
                    if let loaded = decoded {
                        var merged = loaded
                        if self.hasExplicitLocalStopOrReenable {
                            if let reenableAt = self.pendingReenableTimestampBeforeHydration {
                                merged.reenable(at: reenableAt)
                            }
                            if let finalStop = self.pendingFinalStopReasonBeforeHydration {
                                merged.stopReason = finalStop
                            } else if self.pendingReenableTimestampBeforeHydration == nil {
                                merged.stopReason = self.state.stopReason
                                merged.cooldownUntil = self.state.cooldownUntil
                            }
                        }
                        for d in self.localReadingDatesBeforeHydration {
                            merged.recordReading(at: d)
                        }
                        self.state = merged
                        let shouldSaveMerged = self.hasExplicitLocalStopOrReenable || !self.localReadingDatesBeforeHydration.isEmpty
                        self.hasExplicitLocalStopOrReenable = false
                        self.pendingReenableTimestampBeforeHydration = nil
                        self.pendingFinalStopReasonBeforeHydration = nil
                        self.localReadingDatesBeforeHydration.removeAll()
                        if shouldSaveMerged {
                            self.save(completingPendingBaselineMerge: true)
                        } else {
                            self.clearPendingBaselineMergeWithoutSave()
                        }
                    } else {
                        self.hasExplicitLocalStopOrReenable = false
                        self.pendingReenableTimestampBeforeHydration = nil
                        self.pendingFinalStopReasonBeforeHydration = nil
                        self.localReadingDatesBeforeHydration.removeAll()
                        self.save(completingPendingBaselineMerge: true)
                    }
                }
            }
        } else {
            self.ioQueue = nil
            self.baselineLoadState = .loaded
            state = (initialLoaderForTesting?() ?? defaults.data(forKey: Self.key))
                .flatMap { try? JSONDecoder().decode(StarReminderState.self, from: $0) }
                ?? StarReminderState(firstSeen: now)
            save()
        }
        observer = notificationCenter.addObserver(forName: GitHubStar.didOpenRepository,
            object: nil, queue: .main) { [weak self] _ in self?.stop(.supportLinkOpened) }
    }
    deinit { if let observer { notificationCenter.removeObserver(observer) } }
    private func clearPendingBaselineMergeWithoutSave() {
        var toNotify: [(Bool) -> Void] = []
        persistenceLock.lock()
        hasUnmergedReadingDatesLocked = false
        var remaining: [(id: UUID, targetSeq: UInt64, requiresMergeCompletion: Bool, completion: (Bool) -> Void)] = []
        for var waiter in flushWaiters {
            waiter.requiresMergeCompletion = false
            if completedWriteSequence >= waiter.targetSeq {
                toNotify.append(waiter.completion)
            } else {
                remaining.append(waiter)
            }
        }
        flushWaiters = remaining
        persistenceLock.unlock()
        for cb in toNotify { cb(true) }
    }

    private func save(completingPendingBaselineMerge: Bool = false) {
        guard let data = try? JSONEncoder().encode(state) else {
            if completingPendingBaselineMerge {
                clearPendingBaselineMergeWithoutSave()
            }
            return
        }
        if let ioQueue {
            persistenceLock.lock()
            latestEncodedSnapshot = data
            pendingWriteSequence &+= 1
            let seq = pendingWriteSequence
            if completingPendingBaselineMerge {
                hasUnmergedReadingDatesLocked = false
                for i in flushWaiters.indices where flushWaiters[i].requiresMergeCompletion {
                    flushWaiters[i].targetSeq = max(flushWaiters[i].targetSeq, seq)
                    flushWaiters[i].requiresMergeCompletion = false
                }
            }
            persistenceLock.unlock()
            let targetDefaults = defaults
            ioQueue.async { [weak self] in
                guard let self else {
                    targetDefaults.set(data, forKey: Self.key)
                    return
                }
                self.persistenceLock.lock()
                let latestData = self.latestEncodedSnapshot ?? data
                let latestSeq = self.pendingWriteSequence
                let writer = self.writerForTesting
                self.persistenceLock.unlock()
                if let writer {
                    writer(latestData)
                } else {
                    targetDefaults.set(latestData, forKey: Self.key)
                }
                let settledSeq = max(seq, latestSeq)
                var toNotify: [(Bool) -> Void] = []
                self.persistenceLock.lock()
                if settledSeq > self.completedWriteSequence {
                    self.completedWriteSequence = settledSeq
                }
                var remaining: [(id: UUID, targetSeq: UInt64, requiresMergeCompletion: Bool, completion: (Bool) -> Void)] = []
                for waiter in self.flushWaiters {
                    if !waiter.requiresMergeCompletion && self.completedWriteSequence >= waiter.targetSeq {
                        toNotify.append(waiter.completion)
                    } else {
                        remaining.append(waiter)
                    }
                }
                self.flushWaiters = remaining
                self.persistenceLock.unlock()
                for cb in toNotify { cb(true) }
            }
        } else {
            if let writer = writerForTesting {
                writer(data)
            } else {
                defaults.set(data, forKey: Self.key)
            }
            if completingPendingBaselineMerge {
                clearPendingBaselineMergeWithoutSave()
            }
        }
    }
    var enabled: Bool { state.stopReason == nil }
    func setEnabled(_ enabled: Bool, at now: Date = Date()) {
        guard enabled != self.enabled else { return }
        if enabled {
            if isInitialLoadPending {
                hasExplicitLocalStopOrReenable = true
                pendingReenableTimestampBeforeHydration = now
                pendingFinalStopReasonBeforeHydration = nil
            }
            state.reenable(at: now)
            save()
        } else {
            stop(.optedOut)
        }
    }
    func stop(_ reason: StarReminderState.StopReason) {
        if isInitialLoadPending {
            hasExplicitLocalStopOrReenable = true
            pendingFinalStopReasonBeforeHydration = reason
        }
        state.stopReason = reason; owner = nil; save()
    }
    func recordReading(seconds: TimeInterval, now: Date) {
        let date = Calendar.current.startOfDay(for: now)
        if readingDate != date { readingDate = date; readingSeconds = 0 }
        readingSeconds += seconds
        if readingSeconds >= 30, state.lastReadingDate.map({ date > $0 }) ?? true {
            if isInitialLoadPending {
                // R59 H-F07 & R62 H-F10: Keep automatic reading progress strictly in-memory while
                // baseline is loading or unknown after timeout so we NEVER overwrite a persisted
                // opt-out, starred state, or cooldown on disk before the authoritative baseline
                // settles, while marking the unmerged date pending for bounded quit flushing.
                localReadingDatesBeforeHydration.append(now)
                persistenceLock.lock()
                hasUnmergedReadingDatesLocked = true
                persistenceLock.unlock()
                state.recordReading(at: now)
                return
            }
            state.recordReading(at: now); save()
        }
    }
    func claim(_ id: UUID, now: Date) -> Bool {
        guard !isInitialLoadPending, owner == nil, state.isEligible(at: now) else { return false }
        state.recordDisplay(at: now); save(); owner = id
        os_log("Star invitation displayed", log: .default, type: .info)
        return true
    }
    func dismiss(_ id: UUID) { if owner == id { owner = nil } }
}

/// One opportunity per opened document; long-running reading never triggers a late invitation.
final class StarReminderSession: ObservableObject {
    let id = UUID()
    private let store: StarReminderStore
    private weak var webView: WKWebView?
    private var timer: Timer?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var stableSeconds: TimeInterval = 0
    private var attempted = false
    private var probing = false
    private var generation = 0
    private var documentURL: URL?
    private var ready = false
    var preview = true

    init(store: StarReminderStore = .shared) {
        self.store = store
    }

    func attach(_ webView: WKWebView, url: URL?, preview: Bool) {
        self.webView = webView
        self.preview = preview
        if url != documentURL {
            documentURL = url; generation += 1; ready = false; attempted = false; stableSeconds = 0
            store.dismiss(id)
        }
        if !preview {
            attempted = true
            // Release visible card ownership immediately when leaving Preview for Source mode (H6-23).
            store.dismiss(id)
        }
        if timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
    }
    func rendering() { ready = false; stableSeconds = 0; probing = false; generation += 1 }
    func pauseForRendererLoss() {
        ready = false; stableSeconds = 0; probing = false; generation += 1
        // Release visible card ownership on renderer failure/termination while preserving display counts (H6-23).
        store.dismiss(id)
    }
    func rendered() { ready = true }
    var isReadyForTesting: Bool { ready }
    var stableSecondsForTesting: TimeInterval { stableSeconds }
    func cancelOpportunity() { attempted = true; generation += 1 }
    func invalidate() { generation += 1; timer?.invalidate(); timer = nil; store.dismiss(id) }
    deinit { timer?.invalidate() }

    private func foreground() -> Bool {
        guard let window = webView?.window else { return false }
        return NSApp.isActive && window.isKeyWindow && window.isVisible && !window.isMiniaturized
            && window.occlusionState.contains(.visible) && window.attachedSheet == nil && NSApp.modalWindow == nil
    }
    /// Shared renderer-side eligibility probe excluding selections, Find, Help, Diagram Focus modal,
    /// and editable controls so Star invitations never interrupt active diagram or overlay tasks (H13-32).
    static let interactionProbeJavaScript = """
    (() => {
      const search = document.getElementById('search-container');
      const blockedByOverlay = (typeof window.isSearchBlockedByOverlay === 'function' && window.isSearchBlockedByOverlay())
        || !!document.querySelector('.help-overlay-visible')
        || !!document.querySelector('body > section#diagram-focus[role="dialog"]');
      return !window.getSelection()?.toString().length &&
        !(search && getComputedStyle(search).display !== 'none') &&
        !blockedByOverlay &&
        !document.activeElement?.matches('input, textarea, [contenteditable="true"]');
    })()
    """

    private func tick() {
        let uptime = ProcessInfo.processInfo.systemUptime
        let delta = uptime - lastTick; lastTick = uptime
        guard ready, preview, documentURL != nil, foreground(), delta > 0, delta < 2.5 else {
            stableSeconds = 0; return
        }
        store.recordReading(seconds: delta, now: Date())
        guard !attempted, !probing else { return }
        stableSeconds += delta
        guard stableSeconds >= 30, let webView else { return }
        attempted = true; probing = true
        let version = generation
        // Read only renderer-owned UI state; never store selected text or document content.
        webView.evaluateJavaScript(Self.interactionProbeJavaScript) { [weak self] result, error in
            guard let self else { return }
            self.probing = false
            guard version == self.generation, error == nil, result as? Bool == true,
                  self.ready, self.preview, self.foreground() else { return }
            _ = self.store.claim(self.id, now: Date())
        }
    }
}

private final class ReminderNativeButton: NSButton {
    var perform: (() -> Void)?
    var dismiss: (() -> Void)?
    @objc func invoke() { perform?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismiss?() } else { super.keyDown(with: event) }
    }
}

private struct ReminderButton: NSViewRepresentable {
    let title: String
    var primary = false
    var close = false
    let dismiss: () -> Void
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    func makeNSView(context: Context) -> ReminderNativeButton {
        let button = ReminderNativeButton()
        button.bezelStyle = .rounded
        button.setButtonType(.momentaryPushIn)
        button.target = button; button.action = #selector(ReminderNativeButton.invoke)
        return button
    }
    func updateNSView(_ button: ReminderNativeButton, context: Context) {
        button.title = close ? "" : title
        button.setAccessibilityLabel(title)
        button.toolTip = title
        button.image = (primary || close) ? NSImage(systemSymbolName: close ? "xmark" : "star", accessibilityDescription: nil) : nil
        button.imagePosition = close ? .imageOnly : .imageLeading
        button.isBordered = !close
        button.contentTintColor = primary ? .controlAccentColor : .labelColor
        button.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        button.perform = action; button.dismiss = dismiss
    }
}

struct StarReminderCard: View {
    let session: StarReminderSession
    var openRepository: () -> Bool = { GitHubStar.openRepository() }
    var copyLink: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
    var reportDraft: (IncidentDraft) -> Void = { ErrorFeedback.report($0) }
    var reportIncident: ((ErrorIncident) -> Void)? = nil

    @ObservedObject private var store = StarReminderStore.shared
    @State private var failureDraft: IncidentDraft?
    @State private var includeDiagnostics = true
    @State private var copyFailed = false
    private func text(_ key: String) -> String { NSLocalizedString(key, comment: "GitHub Star reminder") }
    private var columnWidth: CGFloat {
        ["Star on GitHub", "Remind Me Later", "Don't Remind Me", "I've Already Starred"].map {
            (text($0) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width + 48
        }.max() ?? 180
    }
    private func dismiss() { store.dismiss(session.id) }
    /// Records a bounded `.copy` failure step and safe operation stage on the existing browser
    /// incident when Copy Link is rejected by the pasteboard, preserving diagnostics choice (H-26).
    static func recordCopyLinkFailure(on draft: IncidentDraft) {
        if draft.incident.steps.count < 12 {
            draft.incident.steps.append(IncidentStep(kind: .copy, phase: .failed, date: Date()))
        }
        draft.incident.stage = "copy-repository-link"
    }

    var body: some View {
        if store.owner == session.id {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(text("Enjoying FluxMarkdown?")).font(.headline)
                    Spacer()
                    ReminderButton(title: text("Remind Me Later"), close: true, dismiss: dismiss, action: dismiss)
                        .frame(width: 24, height: 24)
                }
                Text(text("If FluxMarkdown makes reading easier, give it a Star on GitHub to support development."))
                    .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: columnWidth), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ReminderButton(title: text("Star on GitHub"), primary: true, dismiss: dismiss) {
                        if openRepository() {
                            failureDraft = nil
                            copyFailed = false
                        } else {
                            copyFailed = false
                            if failureDraft == nil {
                                let draft = IncidentDraft(ErrorFeedback.capture(.browser, useCachedPreferences: true))
                                draft.includeDiagnostics = includeDiagnostics
                                failureDraft = draft
                            }
                        }
                    }.frame(height: 28)
                    ReminderButton(title: text("Remind Me Later"), dismiss: dismiss, action: dismiss).frame(height: 28)
                    ReminderButton(title: text("Don't Remind Me"), dismiss: dismiss) { store.stop(.optedOut) }.frame(height: 28)
                    ReminderButton(title: text("I've Already Starred"), dismiss: dismiss) { store.stop(.selfReportedStarred) }.frame(height: 28)
                }
                if let draft = failureDraft {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(text("Could not open GitHub")).foregroundColor(.secondary)
                            ReminderButton(title: text("Copy Link"), dismiss: dismiss) {
                                let copied = copyLink(GitHubStar.repository.absoluteString)
                                copyFailed = !copied
                                if !copied {
                                    Self.recordCopyLinkFailure(on: draft)
                                }
                            }.frame(minWidth: 100, minHeight: 28, maxHeight: 28)
                            ReminderButton(title: text("Report This Problem"), dismiss: dismiss) {
                                draft.includeDiagnostics = includeDiagnostics
                                if let reportIncident {
                                    reportIncident(draft.incident)
                                } else {
                                    reportDraft(draft)
                                }
                            }.frame(minWidth: 140, minHeight: 28, maxHeight: 28)
                        }
                        Toggle(ErrorFeedback.text("Include diagnostics"), isOn: Binding(
                            get: { includeDiagnostics },
                            set: { value in
                                includeDiagnostics = value
                                draft.includeDiagnostics = value
                            }
                        ))
                        Text(ErrorFeedback.alertDisclosure(includeDiagnostics: includeDiagnostics))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if copyFailed {
                            Text(text("Could not copy the link. Copy it manually from the text below."))
                                .foregroundColor(.secondary)
                            SelectableRepositoryLink(text: GitHubStar.repository.absoluteString)
                                .frame(height: 20)
                        }
                    }.font(.caption)
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(NSColor.controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(NSColor.separatorColor).opacity(0.4)))
            .padding(10)
        }
    }
}

private struct SelectableRepositoryLink: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.isSelectable = true
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        return field
    }
    func updateNSView(_ nsView: NSTextField, context: Context) {
        nsView.stringValue = text
    }
}

struct StarReminderSetting: View {
    @ObservedObject private var store = StarReminderStore.shared
    /// Records a bounded `.copy` failure step and safe operation stage on the existing browser
    /// incident when Copy Link is rejected by the pasteboard, preserving diagnostics choice (H-26).
    static func recordCopyLinkFailure(on draft: IncidentDraft) {
        if draft.incident.steps.count < 12 {
            draft.incident.steps.append(IncidentStep(kind: .copy, phase: .failed, date: Date()))
        }
        draft.incident.stage = "copy-repository-link"
    }

    var body: some View {
        Toggle(NSLocalizedString("Invite me to support the project on GitHub", comment: "Star reminder setting"),
               isOn: Binding(get: { store.enabled }, set: { store.setEnabled($0) }))
            .toggleStyle(SwitchToggleStyle())
    }
}
