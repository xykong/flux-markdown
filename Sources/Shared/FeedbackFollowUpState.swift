import Darwin
import Foundation

enum FeedbackAuthorIdentity {
    static let legacyUnknownLabels: Set<String> = [
        "Unknown author",
        "未知作者",
        "Unbekannter Autor",
        "Autor desconocido",
        "Auteur inconnu",
        "مؤلف غير معروف"
    ]

    static func isKnown(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !legacyUnknownLabels.contains(trimmed)
    }

    static func displayName(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isKnown(trimmed) ? trimmed : NSLocalizedString("Unknown author", comment: "Error guidance and contextual feedback")
    }

    static func isSameKnownAuthor(_ lhs: String, _ rhs: String) -> Bool {
        guard isKnown(lhs), isKnown(rhs) else { return false }
        return lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }
}

struct FeedbackIssue: Codable, Equatable {
    let number: Int
    var title: String
    var body: String
    let author: String
    let createdAt: Date
    var hasKnownAuthor: Bool { FeedbackAuthorIdentity.isKnown(author) }
    var displayAuthor: String { FeedbackAuthorIdentity.displayName(for: author) }
    static func number(from url: URL) -> Int? {
        guard url.scheme == "https", url.host == "github.com", url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 4, parts[0] == "xykong", parts[1] == "flux-markdown", parts[2] == "issues",
              let number = Int(parts[3]), number > 0 else { return nil }
        return number
    }
    var url: URL { URL(string: "https://github.com/xykong/flux-markdown/issues/\(number)")! }
}
struct FeedbackReply: Codable, Equatable {
    let id: Int64
    var author: String
    var body: String
    let createdAt: Date
    var updatedAt: Date? = nil

    var hasKnownAuthor: Bool { FeedbackAuthorIdentity.isKnown(author) }
    var displayAuthor: String { FeedbackAuthorIdentity.displayName(for: author) }

    var effectiveRevisionDate: Date {
        if let updatedAt, updatedAt > createdAt { return updatedAt }
        return createdAt
    }
}

/// Conditional conflict resolution identifying exact expected Issues and explicit chosen Issue number (Q8-10, H8-16).
struct FeedbackConflictResolution: Equatable {
    let expectedPrimaryIssueNumber: Int?
    let expectedConflictingIssueNumber: Int
    /// Explicit Issue number chosen by the user, or `nil` when dismissing a duplicate conflict on an unlinked report.
    let chosenIssueNumber: Int?
}
/// Bounded cross-batch Auto-Discovery progress persisted per unlinked report so one stale report
/// with >2,000 issues in its interval never blocks newer reports and can resume across refreshes (H9-23).
/// Stores leading page-1 head AND last scanned page boundary identity plus monotonic scan generation
/// and effective page size so page drift on `sort=updated` restarts safely without missing shifted
/// duplicates or losing updates (H10-36, H11-22, H12-03, H12-20).
struct FeedbackDiscoveryProgress: Codable, Equatable {
    var sinceISO: String
    var nextPage: Int
    var matchedIssues: [FeedbackIssue] = []
    var ambiguous: Bool = false
    var overLimit: Bool = false
    var firstIssueNumber: Int? = nil
    var firstIssueUpdatedAt: String? = nil
    var lastPageLastIssueNumber: Int? = nil
    var lastPageLastIssueUpdatedAt: String? = nil
    var scanGeneration: Int? = nil
    var perPage: Int? = nil
    /// Deferred pre-throttle boundary check persisted across cooldown so a throttled resumed
    /// Issue search checkpoints fetched pages without sacrificing drift detection (H23-21).
    var pendingBoundaryPage: Int? = nil
    var pendingBoundaryLastIssueNumber: Int? = nil
    var pendingBoundaryLastIssueUpdatedAt: String? = nil

    /// H31-09: Upper bound on persisted scan generations so incrementing on restart can never overflow `Int`.
    static let maxScanGeneration = Int.max - 1

    static func checkedNextScanGeneration(after current: Int) -> Int {
        guard current >= 1, current < maxScanGeneration else { return 1 }
        return current + 1
    }

    var effectiveScanGeneration: Int {
        guard let scanGeneration, (1...Self.maxScanGeneration).contains(scanGeneration) else { return 1 }
        return scanGeneration
    }
    var effectivePerPage: Int {
        guard let perPage, (1...100).contains(perPage) else { return 100 }
        return perPage
    }
}

/// Separate pagination progress for comment syncing so >2,000 author-only or same-timestamp
/// comments advance page-by-page instead of repeating page 1 forever (H9-24, H10-34).
/// Stores the last validated comment ID on the previous page, effective page size, monotonic scan
/// generation, and page-limit exhaustion state so deletions trigger safe rescanning, oversized
/// pages step down to smaller `per_page` values without reusing page numbers, and hitting page
/// 10,000 never writes an unreadable cursor (H11-23, H11-30, H12-02, H12-20).
struct FeedbackCommentCursor: Codable, Equatable {
    var sinceISO: String
    var nextPage: Int
    var maxScannedDate: Date? = nil
    var maxScannedID: Int64? = nil
    var lastPageLastCommentID: Int64? = nil
    var scanGeneration: Int? = nil
    var overLimit: Bool? = nil
    var perPage: Int? = nil
    /// Deferred boundary check persisted across rate-limit cooldown so a throttled resumed
    /// comment scan verifies `pendingBoundaryCheckPage` before trusting tentative progress (H23-20).
    var pendingBoundaryCheckPage: Int? = nil
    var pendingBoundaryCheckExpectedID: Int64? = nil

    /// H31-09: Upper bound on persisted scan generations so incrementing on restart can never overflow `Int`.
    static let maxScanGeneration = Int.max - 1

    static func checkedNextScanGeneration(after current: Int) -> Int {
        guard current >= 1, current < maxScanGeneration else { return 1 }
        return current + 1
    }

    var effectiveScanGeneration: Int {
        guard let scanGeneration, (1...Self.maxScanGeneration).contains(scanGeneration) else { return 1 }
        return scanGeneration
    }
    var isOverLimit: Bool { overLimit ?? false }
    var effectivePerPage: Int {
        guard let perPage, (1...100).contains(perPage) else { return 100 }
        return perPage
    }
}

struct FeedbackTrackedReport: Codable, Identifiable {
    var id: UUID { incident }
    let incident: UUID
    let date: Date
    var issue: FeedbackIssue?
    var replies: [FeedbackReply] = []
    var acknowledged: Set<Int64> = []
    var acknowledgedThroughID: Int64? = nil
    var lastReplyDate: Date? = nil
    /// Completed comment-scan watermark across ALL validated comments (including author-only pages)
    /// so author-only threads advance incrementally instead of repeating from issue creation (H10-34).
    var lastScannedCommentDate: Date? = nil
    var lastScannedCommentID: Int64? = nil
    /// Preserves a conflicting manual association discovered during history recovery instead of
    /// mixing replies or cursors across different GitHub Issues (S2-09, H6-10).
    var conflictingIssue: FeedbackIssue? = nil
    var discoveryProgress: FeedbackDiscoveryProgress? = nil
    var commentCursor: FeedbackCommentCursor? = nil
    /// Issue numbers explicitly unlinked by the user for this report so automatic discovery never
    /// relinks them until the user explicitly links the Issue manually (H25-18).
    var excludedIssueNumbers: Set<Int>? = nil
    /// Q30-24: Set when >64 distinct Issues were unlinked for one report so automatic discovery
    /// stays disabled until the user explicitly selects a link, preventing any overflowed lower-numbered
    /// exclusion from being auto-associated again.
    var excludedIssueOverflow: Bool? = nil
    /// R42 F-19: Reply IDs confirmed to belong to the issue author after an earlier unknown-author
    /// response, ensuring stale disk snapshots cannot resurrect purged self-replies on merge.
    var purgedSelfReplyIDs: Set<Int64>? = nil

    var effectiveExcludedIssueNumbers: Set<Int> { excludedIssueNumbers ?? [] }
    var isAutomaticDiscoveryDisabledByExclusionOverflow: Bool { excludedIssueOverflow == true }

    var effectiveLastReplyDate: Date? {
        let candidates = [replies.map(\.createdAt).max(), lastReplyDate, lastScannedCommentDate].compactMap { $0 }
        return candidates.max()
    }

    func isAcknowledged(_ replyID: Int64) -> Bool {
        if let watermark = acknowledgedThroughID, replyID <= watermark { return true }
        return acknowledged.contains(replyID)
    }
}
struct FeedbackUnreadReply: Identifiable {
    let incident: UUID
    let issue: FeedbackIssue
    let reply: FeedbackReply
    var id: String { "\(issue.number):\(reply.id)" }
    var url: URL { URL(string: "https://github.com/xykong/flux-markdown/issues/\(issue.number)#issuecomment-\(reply.id)")! }
}
enum FeedbackStateError: Error {
    case association
    case invalidData
    case conflictChanged(incidentID: UUID, latestDiskState: FeedbackFollowUpState)
}
/// Conditional cursor-clear marker binding a completed scan's clear request to BOTH the
/// `sinceISO` cutoff and the observed `scanGeneration` so a stale session finishing generation 1
/// can never delete a newer generation 2 restart checkpoint written concurrently (Q13-20).
struct FeedbackClearedCursorMarker: Equatable {
    let sinceISO: String
    let observedScanGeneration: Int

    func matches(sinceISO: String, scanGeneration: Int) -> Bool {
        self.sinceISO == sinceISO && scanGeneration <= observedScanGeneration
    }
}

struct FeedbackFollowUpState: Codable {
    static let maxEncodedBytes = 8 * 1024 * 1024
    static let compactTargetBytes = 7 * 1024 * 1024
    private static let encodeCounterLock = NSLock()
    private static var _compactEncodeCountForTesting: Int = 0
    static var compactEncodeCountForTesting: Int {
        get {
            encodeCounterLock.lock()
            defer { encodeCounterLock.unlock() }
            return _compactEncodeCountForTesting
        }
        set {
            encodeCounterLock.lock()
            _compactEncodeCountForTesting = newValue
            encodeCounterLock.unlock()
        }
    }
    private static func recordCompactEncodeForTesting() {
        encodeCounterLock.lock()
        _compactEncodeCountForTesting += 1
        encodeCounterLock.unlock()
    }

    private(set) var reports: [FeedbackTrackedReport] = []
    mutating func register(incident: UUID, date: Date) {
        guard !reports.contains(where: { $0.incident == incident }) else { return }
        reports.append(FeedbackTrackedReport(incident: incident, date: date))
    }
    /// Removes an unlinked draft from automatic discovery without affecting linked Issues.
    mutating func untrack(incident: UUID) {
        reports.removeAll { $0.incident == incident && $0.issue == nil }
    }
    /// Explicitly unlinks a confirmed primary Issue from a tracked report so users can reassign
    /// a conflicting Issue or link a different Issue later (H20-09).
    @discardableResult
    mutating func unlinkIssue(incident: UUID, expectedIssueNumber: Int) -> Bool {
        guard let index = reports.firstIndex(where: { $0.incident == incident && $0.issue?.number == expectedIssueNumber }) else {
            return false
        }
        reports[index].issue = nil
        var excluded = reports[index].excludedIssueNumbers ?? []
        excluded.insert(expectedIssueNumber)
        if excluded.count > 64 {
            // Q30-24: Always preserve the newly unlinked Issue in the bounded set AND mark overflow
            // so automatic discovery cannot auto-relink any evicted exclusion either.
            var trimmed = Set(excluded.sorted().suffix(64))
            if !trimmed.contains(expectedIssueNumber) {
                if let minKept = trimmed.min() {
                    trimmed.remove(minKept)
                }
                trimmed.insert(expectedIssueNumber)
            }
            excluded = trimmed
            reports[index].excludedIssueOverflow = true
        }
        reports[index].excludedIssueNumbers = excluded
        resetPerIssueScanState(at: index)
        return true
    }
    /// Merges recovered on-disk history with in-memory reports/associations collected during a temporary outage (H5-18, S2-09, H6-10).
    /// Only merges replies, read marks, watermarks, and reply cursors when BOTH incident ID AND Issue number match!
    /// `clearedUnlinkedConflicts` carries obsolete conflicts superseded by manually linking a fresh Issue (Q8-11).
    private mutating func resetPerIssueScanState(at index: Int) {
        reports[index].replies = []
        reports[index].acknowledged = []
        reports[index].acknowledgedThroughID = nil
        reports[index].lastReplyDate = nil
        reports[index].lastScannedCommentDate = nil
        reports[index].lastScannedCommentID = nil
        reports[index].discoveryProgress = nil
        reports[index].commentCursor = nil
    }

    mutating func mergeRecoveredDiskHistory(
        _ disk: FeedbackFollowUpState,
        untrackedIncidents: Set<UUID> = [],
        unlinkedIssues: [UUID: Int] = [:],
        relinkedIssues: [UUID: Int] = [:],
        loadedPrimariesFromDisk: [UUID: Int] = [:],
        loadedConflictsFromDisk: [UUID: Int] = [:],
        loadedCommentCursorsFromDisk: [UUID: FeedbackCommentCursor] = [:],
        loadedDiscoveryProgressFromDisk: [UUID: FeedbackDiscoveryProgress] = [:],
        clearedUnlinkedConflicts: [UUID: Int] = [:],
        clearedCommentCursors: [UUID: FeedbackClearedCursorMarker] = [:],
        clearedDiscoveryProgress: [UUID: FeedbackClearedCursorMarker] = [:],
        compact: Bool = true
    ) {
        var merged = disk
        for (unlinkedID, expectedNum) in unlinkedIssues {
            _ = merged.unlinkIssue(incident: unlinkedID, expectedIssueNumber: expectedNum)
        }
        for removedID in untrackedIncidents {
            merged.untrack(incident: removedID)
        }
        for sessionReport in reports {
            if let existingIdx = merged.reports.firstIndex(where: { $0.incident == sessionReport.incident }) {
                var mergedExcluded = merged.reports[existingIdx].effectiveExcludedIssueNumbers
                    .union(sessionReport.effectiveExcludedIssueNumbers)
                // Q33-16: Preserve `excludedIssueOverflow` from BOTH disk and local state across
                // recovery merges, and apply the same 64-entry bounded exclusion policy after
                // honoring explicit relinks so dropped exclusions always retain overflow protection.
                var mergedOverflow = merged.reports[existingIdx].isAutomaticDiscoveryDisabledByExclusionOverflow
                    || sessionReport.isAutomaticDiscoveryDisabledByExclusionOverflow
                if let relinkedNum = relinkedIssues[sessionReport.incident] {
                    mergedExcluded.remove(relinkedNum)
                }
                if mergedExcluded.count > 64 {
                    var trimmed = Set(mergedExcluded.sorted().suffix(64))
                    if let justUnlinked = unlinkedIssues[sessionReport.incident],
                       mergedExcluded.contains(justUnlinked),
                       !trimmed.contains(justUnlinked) {
                        if let minKept = trimmed.min() {
                            trimmed.remove(minKept)
                        }
                        trimmed.insert(justUnlinked)
                    }
                    mergedExcluded = trimmed
                    mergedOverflow = true
                }
                merged.reports[existingIdx].excludedIssueNumbers = mergedExcluded.isEmpty ? nil : mergedExcluded
                merged.reports[existingIdx].excludedIssueOverflow = mergedOverflow ? true : nil
                let diskIssue = merged.reports[existingIdx].issue
                let sessionIssue = sessionReport.issue
                if diskIssue == nil, let sessionIssue {
                    // Q21-01: When disk currently has no linked Issue, compare the session's Issue to
                    // the loaded baseline. If the local association is unchanged (not explicitly
                    // relinked in this session), preserve the disk unlink instead of restoring stale
                    // Issue ownership, replies, read markers, and cursors.
                    let isExplicitRelink = relinkedIssues[sessionReport.incident] == sessionIssue.number
                    let isUnchangedLoadedPrimary = loadedPrimariesFromDisk[sessionReport.incident] == sessionIssue.number
                        && !isExplicitRelink
                    if isUnchangedLoadedPrimary {
                        continue
                    }
                    // Q27-07 & Q33-16: Never adopt an excluded issue (or any unverified automatic
                    // association when overflow is set) unless this session explicitly authorized relinking it.
                    if mergedExcluded.contains(sessionIssue.number) || (mergedOverflow && !isExplicitRelink) {
                        continue
                    }
                    if !merged.reports.contains(where: { $0.incident != sessionReport.incident && $0.issue?.number == sessionIssue.number }) {
                        merged.reports[existingIdx].issue = sessionIssue
                        merged.reports[existingIdx].discoveryProgress = nil
                        merged.reports[existingIdx].commentCursor = sessionReport.commentCursor
                        // Clear obsolete unlinked conflict superseded by linking a new Issue, AND always
                        // normalize when the adopted primary matches the existing conflict number so a
                        // report can never become its own unresolvable self-conflict (Q8-11, Q22-45).
                        if merged.reports[existingIdx].conflictingIssue?.number == sessionIssue.number {
                            merged.reports[existingIdx].conflictingIssue = nil
                        } else if let superseded = clearedUnlinkedConflicts[sessionReport.incident],
                                  merged.reports[existingIdx].conflictingIssue?.number == superseded {
                            merged.reports[existingIdx].conflictingIssue = nil
                        }
                        merged.reports[existingIdx].acknowledged.formUnion(sessionReport.acknowledged)
                        if let sw = sessionReport.acknowledgedThroughID {
                            merged.reports[existingIdx].acknowledgedThroughID = max(merged.reports[existingIdx].acknowledgedThroughID ?? sw, sw)
                        }
                        if let sd = sessionReport.lastReplyDate {
                            if let dd = merged.reports[existingIdx].lastReplyDate {
                                merged.reports[existingIdx].lastReplyDate = max(dd, sd)
                            } else {
                                merged.reports[existingIdx].lastReplyDate = sd
                            }
                        }
                        if let ssd = sessionReport.lastScannedCommentDate {
                            if let dsd = merged.reports[existingIdx].lastScannedCommentDate {
                                if ssd > dsd {
                                    merged.reports[existingIdx].lastScannedCommentDate = ssd
                                    merged.reports[existingIdx].lastScannedCommentID = sessionReport.lastScannedCommentID
                                } else if ssd == dsd, let sid = sessionReport.lastScannedCommentID {
                                    merged.reports[existingIdx].lastScannedCommentID = max(merged.reports[existingIdx].lastScannedCommentID ?? sid, sid)
                                }
                            } else {
                                merged.reports[existingIdx].lastScannedCommentDate = ssd
                                merged.reports[existingIdx].lastScannedCommentID = sessionReport.lastScannedCommentID
                            }
                        }
                        merged.merge(number: sessionIssue.number, replies: sessionReport.replies, preferIncomingOnTie: false, compact: false)
                    } else {
                        // R43 F-02: Never overwrite an unresolved unlinked conflict candidate with a
                        // different occupied issue unless this session explicitly cleared that conflict.
                        if let existingConflict = merged.reports[existingIdx].conflictingIssue,
                           existingConflict.number != sessionIssue.number,
                           clearedUnlinkedConflicts[sessionReport.incident] != existingConflict.number {
                            // Preserve existing unresolved unlinked conflict on disk.
                        } else {
                            merged.reports[existingIdx].conflictingIssue = sessionIssue
                        }
                    }
                } else if let diskIssue, let sessionIssue {
                    if diskIssue.number == sessionIssue.number {
                        merged.reports[existingIdx].discoveryProgress = nil
                        if let sc = sessionReport.commentCursor {
                            if let dc = merged.reports[existingIdx].commentCursor {
                                let sessionCursorUnchanged = (loadedCommentCursorsFromDisk[sessionReport.incident] == sc)
                                if clearedCommentCursors[sessionReport.incident]?.matches(sinceISO: dc.sinceISO, scanGeneration: dc.effectiveScanGeneration) == true {
                                    merged.reports[existingIdx].commentCursor = sc
                                } else if sessionCursorUnchanged {
                                    // QS-10: Never let an untouched baseline cursor roll back newer
                                    // same-page disk progress (such as `overLimit` or pending boundary check).
                                } else if sc.effectiveScanGeneration > dc.effectiveScanGeneration {
                                    merged.reports[existingIdx].commentCursor = sc
                                } else if sc.effectiveScanGeneration == dc.effectiveScanGeneration, dc.sinceISO == sc.sinceISO {
                                    if sc.nextPage > dc.nextPage {
                                        merged.reports[existingIdx].commentCursor = sc
                                    } else if sc.nextPage == dc.nextPage {
                                        var resolved = dc
                                        if sc.isOverLimit && !dc.isOverLimit {
                                            resolved.overLimit = true
                                        }
                                        if resolved.pendingBoundaryCheckPage == nil, let spPage = sc.pendingBoundaryCheckPage {
                                            resolved.pendingBoundaryCheckPage = spPage
                                            resolved.pendingBoundaryCheckExpectedID = sc.pendingBoundaryCheckExpectedID
                                        }
                                        if let sDate = sc.maxScannedDate {
                                            if let dDate = resolved.maxScannedDate {
                                                if sDate > dDate {
                                                    resolved.maxScannedDate = sDate
                                                    resolved.maxScannedID = sc.maxScannedID
                                                } else if sDate == dDate, let sID = sc.maxScannedID {
                                                    resolved.maxScannedID = max(resolved.maxScannedID ?? sID, sID)
                                                }
                                            } else {
                                                resolved.maxScannedDate = sDate
                                                resolved.maxScannedID = sc.maxScannedID
                                            }
                                        }
                                        merged.reports[existingIdx].commentCursor = resolved
                                    }
                                }
                            } else if loadedCommentCursorsFromDisk[sessionReport.incident] != sc {
                                // Only write a non-nil session cursor onto a cleared disk slot when
                                // THIS session actually advanced or restarted that scan; never
                                // resurrect an untouched baseline cursor cleared by another session (Q26-18).
                                merged.reports[existingIdx].commentCursor = sc
                            }
                        } else if let clearedMarker = clearedCommentCursors[sessionReport.incident],
                                  let dc = merged.reports[existingIdx].commentCursor,
                                  clearedMarker.matches(sinceISO: dc.sinceISO, scanGeneration: dc.effectiveScanGeneration) {
                            merged.reports[existingIdx].commentCursor = nil
                        }
                        merged.reports[existingIdx].acknowledged.formUnion(sessionReport.acknowledged)
                        if let sw = sessionReport.acknowledgedThroughID {
                            merged.reports[existingIdx].acknowledgedThroughID = max(merged.reports[existingIdx].acknowledgedThroughID ?? sw, sw)
                        }
                        if let sd = sessionReport.lastReplyDate {
                            if let dd = merged.reports[existingIdx].lastReplyDate {
                                merged.reports[existingIdx].lastReplyDate = max(dd, sd)
                            } else {
                                merged.reports[existingIdx].lastReplyDate = sd
                            }
                        }
                        if let ssd = sessionReport.lastScannedCommentDate {
                            if let dsd = merged.reports[existingIdx].lastScannedCommentDate {
                                if ssd > dsd {
                                    merged.reports[existingIdx].lastScannedCommentDate = ssd
                                    merged.reports[existingIdx].lastScannedCommentID = sessionReport.lastScannedCommentID
                                } else if ssd == dsd, let sid = sessionReport.lastScannedCommentID {
                                    merged.reports[existingIdx].lastScannedCommentID = max(merged.reports[existingIdx].lastScannedCommentID ?? sid, sid)
                                }
                            } else {
                                merged.reports[existingIdx].lastScannedCommentDate = ssd
                                merged.reports[existingIdx].lastScannedCommentID = sessionReport.lastScannedCommentID
                            }
                        }
                        // Preserve an unresolved conflict newly discovered in this session across equal-primary
                        // recovery saves, without resurrecting a stale disk-loaded conflict already resolved by
                        // another session (Q7-24, Q11-13).
                        if merged.reports[existingIdx].conflictingIssue == nil,
                           let sessionConflict = sessionReport.conflictingIssue,
                           sessionConflict.number != diskIssue.number,
                           loadedConflictsFromDisk[sessionReport.incident] != sessionConflict.number {
                            merged.reports[existingIdx].conflictingIssue = sessionConflict
                        }
                        if let sessionPurged = sessionReport.purgedSelfReplyIDs, !sessionPurged.isEmpty {
                            var combined = merged.reports[existingIdx].purgedSelfReplyIDs ?? []
                            combined.formUnion(sessionPurged)
                            merged.reports[existingIdx].purgedSelfReplyIDs = combined
                            merged.reports[existingIdx].replies.removeAll { combined.contains($0.id) }
                        }
                        merged.merge(number: diskIssue.number, replies: sessionReport.replies, preferIncomingOnTie: false, compact: false)
                        if let diskPurged = merged.reports[existingIdx].purgedSelfReplyIDs, !diskPurged.isEmpty {
                            merged.reports[existingIdx].replies.removeAll { diskPurged.contains($0.id) }
                        }
                    } else if loadedPrimariesFromDisk[sessionReport.incident] != sessionIssue.number {
                        // Conflicting NEW local Issue association for the same incident: keep diskIssue intact
                        // and record the conflict ONLY when no distinct unresolved conflict already occupies the
                        // slot so a third session never silently overwrites an unresolved second candidate (S2-09, H6-10, Q12-03, R42 F-18).
                        if let existingConflict = merged.reports[existingIdx].conflictingIssue,
                           existingConflict.number != sessionIssue.number {
                            // Preserve existing unresolved conflict pair (diskIssue, existingConflict).
                        } else {
                            merged.reports[existingIdx].conflictingIssue = sessionIssue
                        }
                    }
                } else if diskIssue == nil, sessionIssue == nil {
                    if merged.reports[existingIdx].conflictingIssue == nil,
                       let sessionConflict = sessionReport.conflictingIssue,
                       loadedConflictsFromDisk[sessionReport.incident] != sessionConflict.number {
                        merged.reports[existingIdx].conflictingIssue = sessionConflict
                    }
                    if let sp = sessionReport.discoveryProgress {
                        if let dp = merged.reports[existingIdx].discoveryProgress {
                            let sessionProgressUnchanged = (loadedDiscoveryProgressFromDisk[sessionReport.incident] == sp)
                            if clearedDiscoveryProgress[sessionReport.incident]?.matches(sinceISO: dp.sinceISO, scanGeneration: dp.effectiveScanGeneration) == true {
                                merged.reports[existingIdx].discoveryProgress = sp
                            } else if sessionProgressUnchanged {
                                // QS-10: Preserve newer same-page disk progress when this session
                                // never modified its discovery cursor.
                            } else if sp.effectiveScanGeneration > dp.effectiveScanGeneration {
                                // Restarted scan with a newer generation replaces obsolete disk page/boundary (H11-22).
                                merged.reports[existingIdx].discoveryProgress = sp
                            } else if sp.effectiveScanGeneration == dp.effectiveScanGeneration,
                                      dp.sinceISO == sp.sinceISO,
                                      dp.firstIssueNumber == sp.firstIssueNumber,
                                      dp.firstIssueUpdatedAt == sp.firstIssueUpdatedAt {
                                let reconcileMatches: ([FeedbackIssue], [FeedbackIssue]) -> (issues: [FeedbackIssue], ambiguous: Bool) = { a, b in
                                    var byNumber: [Int: FeedbackIssue] = [:]
                                    for issue in a + b {
                                        if byNumber[issue.number] == nil {
                                            byNumber[issue.number] = issue
                                        }
                                    }
                                    let sorted = byNumber.values.sorted { $0.number < $1.number }
                                    return (Array(sorted.prefix(2)), sorted.count > 1)
                                }
                                if dp.effectivePerPage != sp.effectivePerPage {
                                    // Incompatible page sizes within the same scan generation: restart cleanly.
                                    merged.reports[existingIdx].discoveryProgress = nil
                                } else if sp.nextPage == dp.nextPage {
                                    // F-09: Reconcile distinct matched candidates at the same page
                                    // deterministically (symmetric in A+B vs B+A), cap at 2 and mark
                                    // multiple distinct issue numbers ambiguous; invalidate the
                                    // checkpoint if same-page boundary evidence conflicts.
                                    let boundariesMatch = (dp.lastPageLastIssueNumber == sp.lastPageLastIssueNumber)
                                        && (dp.lastPageLastIssueUpdatedAt == sp.lastPageLastIssueUpdatedAt)
                                    if !boundariesMatch {
                                        merged.reports[existingIdx].discoveryProgress = nil
                                    } else {
                                        var resolved = dp
                                        let combined = reconcileMatches(dp.matchedIssues, sp.matchedIssues)
                                        resolved.matchedIssues = combined.issues
                                        if combined.ambiguous || sp.ambiguous {
                                            resolved.ambiguous = true
                                        }
                                        if sp.overLimit && !dp.overLimit {
                                            resolved.overLimit = true
                                        }
                                        if resolved.pendingBoundaryPage == nil, let spPage = sp.pendingBoundaryPage {
                                            resolved.pendingBoundaryPage = spPage
                                            resolved.pendingBoundaryLastIssueNumber = sp.pendingBoundaryLastIssueNumber
                                            resolved.pendingBoundaryLastIssueUpdatedAt = sp.pendingBoundaryLastIssueUpdatedAt
                                        }
                                        merged.reports[existingIdx].discoveryProgress = resolved
                                    }
                                } else {
                                    // R40 F-08: Reconcile candidates, ambiguity, and over-limit
                                    // evidence symmetrically in BOTH orders (whether local is ahead
                                    // of disk OR behind disk) before keeping the farther checkpoint.
                                    var resolved = sp.nextPage > dp.nextPage ? sp : dp
                                    let combined = reconcileMatches(dp.matchedIssues, sp.matchedIssues)
                                    resolved.matchedIssues = combined.issues
                                    if combined.ambiguous || dp.ambiguous || sp.ambiguous {
                                        resolved.ambiguous = true
                                    }
                                    if dp.overLimit || sp.overLimit {
                                        resolved.overLimit = true
                                    }
                                    merged.reports[existingIdx].discoveryProgress = resolved
                                }
                            } else if sp.effectiveScanGeneration == dp.effectiveScanGeneration {
                                // Incompatible scan anchors within the same generation: restart cleanly.
                                merged.reports[existingIdx].discoveryProgress = nil
                            }
                        } else if loadedDiscoveryProgressFromDisk[sessionReport.incident] != sp {
                            // Never resurrect an untouched loaded discovery cursor already cleared on disk (Q26-18).
                            merged.reports[existingIdx].discoveryProgress = sp
                        }
                    } else if let clearedMarker = clearedDiscoveryProgress[sessionReport.incident],
                              let dp = merged.reports[existingIdx].discoveryProgress,
                              clearedMarker.matches(sinceISO: dp.sinceISO, scanGeneration: dp.effectiveScanGeneration) {
                        merged.reports[existingIdx].discoveryProgress = nil
                    }
                }
            } else {
                var candidate = sessionReport
                if let issue = candidate.issue,
                   merged.reports.contains(where: { $0.issue?.number == issue.number }) {
                    // Duplicate Issue binding across distinct incidents: unlink AND reset all per-issue
                    // replies, read marks, watermarks, and reply cursors while preserving the conflict.
                    candidate.conflictingIssue = issue
                    candidate.issue = nil
                    candidate.replies = []
                    candidate.acknowledged = []
                    candidate.acknowledgedThroughID = nil
                    candidate.lastReplyDate = nil
                    candidate.lastScannedCommentDate = nil
                    candidate.lastScannedCommentID = nil
                    candidate.commentCursor = nil
                }
                merged.reports.append(candidate)
            }
        }
        if compact {
            merged.compactForStorage()
        }
        self = merged
    }

    /// Resolves a recorded issue-association conflict using explicit expected/chosen Issue numbers so
    /// concurrent saves that swap primary and conflicting slots never select the opposite Issue (Q8-10, H8-16, Q9-01).
    mutating func resolveIssueConflict(incident: UUID, resolution: FeedbackConflictResolution) throws {
        let untouched = self
        guard let index = reports.firstIndex(where: { $0.incident == incident }) else {
            if resolution.chosenIssueNumber != nil {
                throw FeedbackStateError.conflictChanged(incidentID: incident, latestDiskState: untouched)
            }
            return
        }
        let currentPrimary = reports[index].issue
        let currentConflict = reports[index].conflictingIssue

        guard let chosenNumber = resolution.chosenIssueNumber else {
            // Dismissing a duplicate conflict on an unlinked report.
            if currentConflict == nil { return }
            guard currentPrimary == nil, currentConflict?.number == resolution.expectedConflictingIssueNumber else {
                throw FeedbackStateError.conflictChanged(incidentID: incident, latestDiskState: untouched)
            }
            reports[index].conflictingIssue = nil
            compactForStorage()
            return
        }

        // Idempotent success when another writer already applied the exact same chosen Issue.
        if currentPrimary?.number == chosenNumber && currentConflict == nil {
            return
        }

        // Verify the live pair still consists of the exact expected pair (in either order if swapped concurrently).
        guard let currentPrimary, let currentConflict else {
            throw FeedbackStateError.conflictChanged(incidentID: incident, latestDiskState: untouched)
        }
        let expectedSet = Set([resolution.expectedPrimaryIssueNumber, resolution.expectedConflictingIssueNumber].compactMap { $0 })
        let liveSet = Set([currentPrimary.number, currentConflict.number])
        guard expectedSet.count == 2, liveSet == expectedSet else {
            throw FeedbackStateError.conflictChanged(incidentID: incident, latestDiskState: untouched)
        }

        if currentPrimary.number == chosenNumber {
            reports[index].conflictingIssue = nil
            if var updatedExcluded = reports[index].excludedIssueNumbers {
                updatedExcluded.remove(currentPrimary.number)
                reports[index].excludedIssueNumbers = updatedExcluded.isEmpty ? nil : updatedExcluded
            }
            compactForStorage()
            return
        }
        guard currentConflict.number == chosenNumber else {
            throw FeedbackStateError.conflictChanged(incidentID: incident, latestDiskState: untouched)
        }
        guard !reports.contains(where: { $0.incident != incident && $0.issue?.number == currentConflict.number }) else {
            throw FeedbackStateError.association
        }
        var stored = currentConflict
        stored.body = ""
        reports[index].issue = stored
        if var updatedExcluded = reports[index].excludedIssueNumbers {
            updatedExcluded.remove(stored.number)
            reports[index].excludedIssueNumbers = updatedExcluded.isEmpty ? nil : updatedExcluded
        }
        // Reset ALL per-Issue scan watermarks (including lastScannedCommentDate/ID) when switching
        // to a different Issue so older replies on the newly adopted Issue are never skipped (Q11-12, H11-21).
        resetPerIssueScanState(at: index)
        reports[index].conflictingIssue = nil
        compactForStorage()
    }

    /// Convenience wrapper that captures the exact expected pair & chosen Issue number from the current
    /// record and returns the conditional `FeedbackConflictResolution` for atomic cross-instance persistence.
    @discardableResult
    mutating func resolveIssueConflict(incident: UUID, adoptConflicting: Bool) throws -> FeedbackConflictResolution? {
        guard let index = reports.firstIndex(where: { $0.incident == incident }),
              let conflicting = reports[index].conflictingIssue else { return nil }
        let primaryNumber = reports[index].issue?.number
        let chosen: Int?
        if adoptConflicting {
            chosen = conflicting.number
        } else {
            chosen = primaryNumber
        }
        let resolution = FeedbackConflictResolution(
            expectedPrimaryIssueNumber: primaryNumber,
            expectedConflictingIssueNumber: conflicting.number,
            chosenIssueNumber: chosen
        )
        try resolveIssueConflict(incident: incident, resolution: resolution)
        return resolution
    }

    /// Merges an instance's local session mutations into the freshly locked on-disk state (`self`)
    /// without clobbering concurrent writes or resurrecting reports untracked by another instance (H6-09).
    /// Validates and applies every pending conflict resolution against the UNTOUCHED locked disk state
    /// BEFORE merging local state so a stale local choice can never recreate a resolved conflict or
    /// overwrite another instance's accepted primary Issue and unread replies (Q9-01, H9-03).
    mutating func mergeAtomicDelta(
        from local: FeedbackFollowUpState,
        loadedFromDisk: Set<UUID>,
        untracked: Set<UUID>,
        unlinkedIssues: [UUID: Int] = [:],
        relinkedIssues: [UUID: Int] = [:],
        loadedPrimariesFromDisk: [UUID: Int] = [:],
        loadedConflictsFromDisk: [UUID: Int] = [:],
        loadedCommentCursorsFromDisk: [UUID: FeedbackCommentCursor] = [:],
        loadedDiscoveryProgressFromDisk: [UUID: FeedbackDiscoveryProgress] = [:],
        conflictResolutions: [UUID: FeedbackConflictResolution] = [:],
        clearedUnlinkedConflicts: [UUID: Int] = [:],
        clearedCommentCursors: [UUID: FeedbackClearedCursorMarker] = [:],
        clearedDiscoveryProgress: [UUID: FeedbackClearedCursorMarker] = [:],
        compact: Bool = true
    ) throws {
        let untouchedDisk = self
        var resolvedDisk = self
        for (unlinkedID, expectedNum) in unlinkedIssues {
            _ = resolvedDisk.unlinkIssue(incident: unlinkedID, expectedIssueNumber: expectedNum)
        }
        for conflictID in conflictResolutions.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let resolution = conflictResolutions[conflictID] else { continue }
            do {
                try resolvedDisk.resolveIssueConflict(incident: conflictID, resolution: resolution)
            } catch FeedbackStateError.conflictChanged(let failedID, _) {
                throw FeedbackStateError.conflictChanged(incidentID: failedID, latestDiskState: untouchedDisk)
            }
        }

        let onDiskIDs = Set(resolvedDisk.reports.map(\.incident))
        var filteredLocal = local
        filteredLocal.reports.removeAll { report in
            loadedFromDisk.contains(report.incident) && !onDiskIDs.contains(report.incident)
        }
        // For incidents whose conflict was just validated and resolved on `resolvedDisk`, ensure
        // local state only contributes replies/acks for the exact accepted Issue and never reintroduces
        // a divergent primary or stale conflict.
        for (conflictID, resolution) in conflictResolutions {
            if let localIdx = filteredLocal.reports.firstIndex(where: { $0.incident == conflictID }) {
                if filteredLocal.reports[localIdx].issue?.number != resolution.chosenIssueNumber {
                    filteredLocal.reports.remove(at: localIdx)
                } else {
                    filteredLocal.reports[localIdx].conflictingIssue = nil
                }
            }
        }
        // R42 F-18 & R43 F-02: Refuse silently overwriting an existing unresolved conflict pair
        // (diskPrimary, diskConflict) OR an unresolved unlinked conflict candidate (nil, diskConflict)
        // when a stale writer attempts to record a different conflicting/occupied issue without an
        // explicit clear marker for that exact disk conflict.
        var projectedPrimaryOwnerByIssue: [Int: UUID] = [:]
        for diskReport in resolvedDisk.reports {
            if let num = diskReport.issue?.number {
                projectedPrimaryOwnerByIssue[num] = diskReport.incident
            }
        }
        for localReport in filteredLocal.reports {
            guard let sessionIssue = localReport.issue,
                  let diskReport = resolvedDisk.reports.first(where: { $0.incident == localReport.incident }) else { continue }
            if let diskIssue = diskReport.issue {
                if let diskConflict = diskReport.conflictingIssue,
                   sessionIssue.number != diskIssue.number,
                   sessionIssue.number != diskConflict.number,
                   loadedPrimariesFromDisk[localReport.incident] != sessionIssue.number {
                    throw FeedbackStateError.conflictChanged(incidentID: localReport.incident, latestDiskState: untouchedDisk)
                }
                continue
            }
            // Disk report is unlinked (`diskReport.issue == nil`): determine whether
            // `mergeRecoveredDiskHistory` will act on `sessionIssue`.
            let isExplicitRelink = relinkedIssues[localReport.incident] == sessionIssue.number
            let isUnchangedLoadedPrimary = loadedPrimariesFromDisk[localReport.incident] == sessionIssue.number && !isExplicitRelink
            if isUnchangedLoadedPrimary { continue }
            var effectiveExcluded = diskReport.effectiveExcludedIssueNumbers
                .union(localReport.effectiveExcludedIssueNumbers)
            var effectiveOverflow = diskReport.isAutomaticDiscoveryDisabledByExclusionOverflow
                || localReport.isAutomaticDiscoveryDisabledByExclusionOverflow
            if let relinkedNum = relinkedIssues[localReport.incident] {
                effectiveExcluded.remove(relinkedNum)
            }
            if effectiveExcluded.count > 64 {
                var trimmed = Set(effectiveExcluded.sorted().suffix(64))
                if let justUnlinked = unlinkedIssues[localReport.incident],
                   effectiveExcluded.contains(justUnlinked),
                   !trimmed.contains(justUnlinked) {
                    if let minKept = trimmed.min() {
                        trimmed.remove(minKept)
                    }
                    trimmed.insert(justUnlinked)
                }
                effectiveExcluded = trimmed
                effectiveOverflow = true
            }
            if effectiveExcluded.contains(sessionIssue.number) || (effectiveOverflow && !isExplicitRelink) {
                continue
            }
            if let existingOwner = projectedPrimaryOwnerByIssue[sessionIssue.number], existingOwner != localReport.incident {
                if let diskConflict = diskReport.conflictingIssue,
                   sessionIssue.number != diskConflict.number,
                   clearedUnlinkedConflicts[localReport.incident] != diskConflict.number {
                    throw FeedbackStateError.conflictChanged(incidentID: localReport.incident, latestDiskState: untouchedDisk)
                }
            } else {
                projectedPrimaryOwnerByIssue[sessionIssue.number] = localReport.incident
            }
        }
        filteredLocal.mergeRecoveredDiskHistory(
            resolvedDisk,
            unlinkedIssues: unlinkedIssues,
            relinkedIssues: relinkedIssues,
            loadedPrimariesFromDisk: loadedPrimariesFromDisk,
            loadedConflictsFromDisk: loadedConflictsFromDisk,
            loadedCommentCursorsFromDisk: loadedCommentCursorsFromDisk,
            loadedDiscoveryProgressFromDisk: loadedDiscoveryProgressFromDisk,
            clearedUnlinkedConflicts: clearedUnlinkedConflicts,
            clearedCommentCursors: clearedCommentCursors,
            clearedDiscoveryProgress: clearedDiscoveryProgress,
            compact: false
        )
        for removedID in untracked {
            filteredLocal.untrack(incident: removedID)
        }
        self = filteredLocal
        if compact {
            compactForStorage()
        }
    }
    mutating func updateDiscoveryProgress(incident: UUID, progress: FeedbackDiscoveryProgress?) {
        guard let index = reports.firstIndex(where: { $0.incident == incident && $0.issue == nil }) else { return }
        if var sanitized = progress {
            sanitized.matchedIssues = sanitized.matchedIssues.prefix(2).map { item in
                var copy = item
                copy.body = ""
                return copy
            }
            reports[index].discoveryProgress = sanitized
        } else {
            reports[index].discoveryProgress = nil
        }
    }
    mutating func updateCommentCursor(incident: UUID, issueNumber: Int, cursor: FeedbackCommentCursor?) {
        guard let index = reports.firstIndex(where: { $0.incident == incident && $0.issue?.number == issueNumber }) else { return }
        reports[index].commentCursor = cursor
    }
    mutating func removeReportForRebase(incident: UUID) {
        reports.removeAll { $0.incident == incident }
    }
    mutating func associate(incident: UUID, candidates: [FeedbackIssue], manual: Bool = false, bodyAlreadyVerified: Bool = false, allowExcluded: Bool = false, compact: Bool = true) throws {
        guard let index = reports.firstIndex(where: { $0.incident == incident }) else { throw FeedbackStateError.association }
        let excluded = reports[index].effectiveExcludedIssueNumbers
        // H31-08: Separate verified body-marker proof (`bodyAlreadyVerified`) from explicit user
        // relink authority (`manual` / `allowExcluded`) so automatic discovery never bypasses
        // `excludedIssueOverflow` after >64 unlinks.
        if !manual && !allowExcluded && reports[index].isAutomaticDiscoveryDisabledByExclusionOverflow {
            throw FeedbackStateError.association
        }
        let matches = candidates.filter { issue in
            guard issue.number > 0 else { return false }
            if !allowExcluded && excluded.contains(issue.number) { return false }
            return manual || bodyAlreadyVerified || issue.body.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "Incident: \(incident.uuidString)" }
        }
        guard matches.count == 1,
              !reports.contains(where: { $0.incident != incident && $0.issue?.number == matches[0].number }) else { throw FeedbackStateError.association }
        if let existing = reports[index].issue, existing.number != matches[0].number { throw FeedbackStateError.association }
        // Discard full GitHub Issue body after matching so linked reports never bloat local storage,
        // clear any obsolete association conflict, and clear an explicit unlink exclusion on manual relink (H7-24, H25-18).
        var stored = matches[0]
        stored.body = ""
        reports[index].issue = stored
        reports[index].conflictingIssue = nil
        reports[index].discoveryProgress = nil
        if allowExcluded, var updatedExcluded = reports[index].excludedIssueNumbers {
            updatedExcluded.remove(stored.number)
            reports[index].excludedIssueNumbers = updatedExcluded.isEmpty ? nil : updatedExcluded
        }
        if compact {
            compactForStorage()
        }
    }
    /// Advances the completed comment-scan watermark across ALL validated comments (including author-only
    /// comments filtered out from unread reminders) so incremental sync never restarts from Issue creation (H10-34).
    mutating func advanceCommentScanWatermark(number: Int, maxDate: Date, maxID: Int64) {
        guard let index = reports.firstIndex(where: { $0.issue?.number == number }) else { return }
        if let existing = reports[index].lastScannedCommentDate {
            if maxDate > existing {
                reports[index].lastScannedCommentDate = maxDate
                reports[index].lastScannedCommentID = maxID
            } else if maxDate == existing {
                reports[index].lastScannedCommentID = max(reports[index].lastScannedCommentID ?? maxID, maxID)
            }
        } else {
            reports[index].lastScannedCommentDate = maxDate
            reports[index].lastScannedCommentID = maxID
        }
    }

    mutating func merge(number: Int, replies: [FeedbackReply], preferIncomingOnTie: Bool = true, compact: Bool = true) {
        guard let index = reports.firstIndex(where: { $0.issue?.number == number }), let issue = reports[index].issue else { return }
        var known = Dictionary(uniqueKeysWithValues: reports[index].replies.map { ($0.id, $0) })
        var purgedSelf = reports[index].purgedSelfReplyIDs ?? []
        var latestDate = reports[index].lastReplyDate
        // R42 F-19: Reconcile existing reply IDs with newer known authors BEFORE applying the
        // self-reply filter so correcting a previously unknown author to the issue author removes
        // the stale self-reply, and correcting it to a known third party updates attribution!
        for reply in replies where reply.id > 0 && reply.createdAt >= issue.createdAt {
            let incomingAuthorTrimmed = reply.author.trimmingCharacters(in: .whitespacesAndNewlines)
            if FeedbackAuthorIdentity.isSameKnownAuthor(reply.author, issue.author) {
                known.removeValue(forKey: reply.id)
                purgedSelf.insert(reply.id)
                continue
            }
            if purgedSelf.contains(reply.id) {
                // Only un-purge if a verified non-self known author arrives; an unknown-author
                // stale snapshot must not resurrect a confirmed self-reply.
                guard FeedbackAuthorIdentity.isKnown(incomingAuthorTrimmed) else { continue }
                purgedSelf.remove(reply.id)
            }
            if let existing = latestDate { latestDate = max(existing, reply.createdAt) } else { latestDate = reply.createdAt }
            // Already-compacted acknowledged replies never resurface as unread.
            if reports[index].isAcknowledged(reply.id) { continue }
            if let existing = known[reply.id] {
                let existingAuthorTrimmed = existing.author.trimmingCharacters(in: .whitespacesAndNewlines)
                let incomingRev = reply.effectiveRevisionDate
                let existingRev = existing.effectiveRevisionDate
                var updatedExisting = existing
                var changed = false
                if FeedbackAuthorIdentity.isKnown(incomingAuthorTrimmed)
                    && (!FeedbackAuthorIdentity.isKnown(existingAuthorTrimmed)
                        || incomingRev > existingRev
                        || (incomingRev == existingRev && preferIncomingOnTie && incomingAuthorTrimmed != existingAuthorTrimmed)) {
                    updatedExisting.author = reply.author
                    changed = true
                }
                // Separate notification deduplication from reply text updates: preserve createdAt and
                // unread identity while displaying newer edited bodies (Q8-12).
                if incomingRev > existingRev || (incomingRev == existingRev && preferIncomingOnTie && reply.body != existing.body) {
                    updatedExisting.body = reply.body
                    if let updated = reply.updatedAt {
                        updatedExisting.updatedAt = max(updatedExisting.updatedAt ?? updated, updated)
                    }
                    changed = true
                }
                if changed {
                    known[reply.id] = updatedExisting
                }
            } else {
                known[reply.id] = reply
            }
        }
        // Also prune any pre-existing self-replies whose stored author now matches the issue author.
        for (rid, rec) in known where FeedbackAuthorIdentity.isSameKnownAuthor(rec.author, issue.author) {
            known.removeValue(forKey: rid)
            purgedSelf.insert(rid)
        }
        if purgedSelf.count > 256 {
            purgedSelf = Set(purgedSelf.sorted().suffix(256))
        }
        reports[index].purgedSelfReplyIDs = purgedSelf.isEmpty ? nil : purgedSelf
        reports[index].lastReplyDate = latestDate
        reports[index].replies = known.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        if compact {
            compactForStorage()
        }
    }
    var unread: [FeedbackUnreadReply] {
        reports.flatMap { report -> [FeedbackUnreadReply] in
            guard let issue = report.issue else { return [] }
            return report.replies.filter { !report.isAcknowledged($0.id) }.map { FeedbackUnreadReply(incident: report.incident, issue: issue, reply: $0) }
        }.sorted { ($0.reply.createdAt, $0.reply.id) < ($1.reply.createdAt, $1.reply.id) }
    }
    @discardableResult mutating func activate(_ item: FeedbackUnreadReply, open: (URL) -> Bool, compact: Bool = true) -> Bool {
        guard let index = reports.firstIndex(where: { $0.incident == item.incident && $0.issue?.number == item.issue.number }),
              let replyIndex = reports[index].replies.firstIndex(where: { $0.id == item.reply.id }),
              open(item.url) else { return false }
        let reply = reports[index].replies[replyIndex]
        reports[index].acknowledged.insert(reply.id)
        if let latest = reports[index].lastReplyDate {
            reports[index].lastReplyDate = max(latest, reply.createdAt)
        } else {
            reports[index].lastReplyDate = reply.createdAt
        }
        // Clear acknowledged reply body immediately so history does not grow unboundedly.
        reports[index].replies[replyIndex].body = ""
        if compact {
            compactForStorage()
        }
        return true
    }

    /// Compacts and encodes once when already within budget so saving does not serialize the entire
    /// history multiple times (H9-54).
    mutating func compactForStorageAndEncode(maxBytes: Int = FeedbackFollowUpState.compactTargetBytes) throws -> Data {
        // Phase 0: strip any persisted full GitHub Issue bodies (never needed after association).
        for i in reports.indices {
            if let existing = reports[i].issue, !existing.body.isEmpty {
                reports[i].issue?.body = ""
            }
        }
        // Phase 1: strip bodies from all acknowledged replies.
        for i in reports.indices {
            for j in reports[i].replies.indices where reports[i].isAcknowledged(reports[i].replies[j].id) {
                if !reports[i].replies[j].body.isEmpty {
                    reports[i].replies[j].body = ""
                }
            }
        }
        let encoder = JSONEncoder()
        Self.recordCompactEncodeForTesting()
        let initialData = try encoder.encode(self)
        if initialData.count <= maxBytes { return initialData }

        // Phase 2: drop heavy acknowledged reply structs while keeping exact acknowledged reply IDs
        // across gaps so compaction never fabricates a range watermark that silently acknowledges
        // an unobserved older unread reply in another session (Q20-02). Only prune individual IDs
        // already covered by an existing verified `acknowledgedThroughID` watermark.
        for i in reports.indices {
            var latestDate = reports[i].lastReplyDate
            var remaining: [FeedbackReply] = []
            remaining.reserveCapacity(reports[i].replies.count)
            for reply in reports[i].replies {
                if let current = latestDate { latestDate = max(current, reply.createdAt) } else { latestDate = reply.createdAt }
                if !reports[i].isAcknowledged(reply.id) {
                    remaining.append(reply)
                }
            }
            reports[i].lastReplyDate = latestDate
            reports[i].replies = remaining
            if let existingWatermark = reports[i].acknowledgedThroughID {
                reports[i].acknowledged = reports[i].acknowledged.filter { $0 > existingWatermark }
            }
        }
        Self.recordCompactEncodeForTesting()
        let phase2Data = try encoder.encode(self)
        if phase2Data.count <= maxBytes { return phase2Data }

        // Phase 3: if strictly unread bodies still exceed budget, progressively shorten stored preview bodies
        // while preserving every unread reply ID and chronological order.
        for limit in [512, 128, 32, 0] {
            for i in reports.indices {
                for j in reports[i].replies.indices {
                    if reports[i].replies[j].body.count > limit {
                        reports[i].replies[j].body = limit == 0 ? "" : String(reports[i].replies[j].body.prefix(limit))
                    }
                }
            }
            Self.recordCompactEncodeForTesting()
            let phase3Data = try encoder.encode(self)
            if phase3Data.count <= maxBytes { return phase3Data }
        }

        // Phase 4: if stored titles across many linked reports still exceed budget, shorten cached titles.
        var lastEncoded = phase2Data
        for titleLimit in [120, 48, 16] {
            for i in reports.indices {
                if let title = reports[i].issue?.title, title.count > titleLimit {
                    reports[i].issue?.title = String(title.prefix(titleLimit))
                }
            }
            Self.recordCompactEncodeForTesting()
            lastEncoded = try encoder.encode(self)
            if lastEncoded.count <= maxBytes { return lastEncoded }
        }
        return lastEncoded
    }

    /// Bounds stored reply and legacy issue bodies independently of unread identity and compacts
    /// acknowledged replies into a per-report high-water mark so persistence never gets trapped above 8 MiB.
    mutating func compactForStorage(maxBytes: Int = FeedbackFollowUpState.compactTargetBytes) {
        _ = try? compactForStorageAndEncode(maxBytes: maxBytes)
    }

    func save(to url: URL) throws {
        var copy = self
        try copy.validateForStorage()
        let data = try copy.compactForStorageAndEncode()
        guard data.count <= Self.maxEncodedBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try PrivateFileWriter.writeAtomic(data, to: url)
    }
        static func isFileNotFoundError(_ error: Error) -> Bool {
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
            if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) { return true }
            return false
        }

    /// Loads persisted history if the file exists, returning `nil` ONLY for genuine ENOENT while
    /// re-throwing EACCES/EPERM/corrupt-JSON so temporary permission outages never overwrite history (H6-08).
    static func loadIfPresent(from url: URL) throws -> Self? {
        do {
            return try load(from: url)
        } catch {
            if isFileNotFoundError(error) { return nil }
            throw error
        }
    }

    /// Acquires an exclusive advisory cross-process file lock beside `url` so multiple app instances
    /// never silently clobber each other's feedback history updates (H6-09).
    static func withFileLock<T>(for url: URL, _ body: () throws -> T) throws -> T {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".\(url.lastPathComponent).lock")
        let fd: Int32 = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Cross-process locked read-modify-write transaction so concurrent app instances merge instead of overwriting (H6-09).
    /// Validates every persisted invariant before atomic replacement so an invalid cursor can never corrupt disk state (H11-30).
    @discardableResult
    static func updateAtomically(
        at url: URL,
        mutate: (inout FeedbackFollowUpState) throws -> Void
    ) throws -> FeedbackFollowUpState {
        try withFileLock(for: url) {
            var current = try loadIfPresent(from: url) ?? FeedbackFollowUpState()
            try mutate(&current)
            try current.validateForStorage()
            let data = try current.compactForStorageAndEncode()
            guard data.count <= Self.maxEncodedBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try PrivateFileWriter.writeAtomic(data, to: url)
            return current
        }
    }

    static let maxPersistedPaginationPage = 10_000

    /// Normalizes redundant self-conflicts where `issue.number == conflictingIssue.number` (Q22-45).
    mutating func normalizeEqualPrimaryAndConflict() {
        for i in reports.indices {
            if let primary = reports[i].issue,
               let conflict = reports[i].conflictingIssue,
               primary.number == conflict.number {
                reports[i].conflictingIssue = nil
            }
        }
    }

    private static func isValidISO8601Timestamp(
        _ raw: String,
        standardFormatter: ISO8601DateFormatter,
        fractionalFormatter: ISO8601DateFormatter
    ) -> Bool {
        guard !raw.isEmpty else { return false }
        return standardFormatter.date(from: raw) != nil || fractionalFormatter.date(from: raw) != nil
    }

    private static func isValidDeferredDiscoveryBoundaryTuple(
        _ dp: FeedbackDiscoveryProgress,
        standardFormatter: ISO8601DateFormatter,
        fractionalFormatter: ISO8601DateFormatter
    ) -> Bool {
        switch (dp.pendingBoundaryPage, dp.pendingBoundaryLastIssueNumber, dp.pendingBoundaryLastIssueUpdatedAt) {
        case (nil, nil, nil):
            return true
        case (let page?, let issueNumber?, let updatedAt?):
            return (1...Self.maxPersistedPaginationPage).contains(page)
                && issueNumber > 0
                && isValidISO8601Timestamp(updatedAt, standardFormatter: standardFormatter, fractionalFormatter: fractionalFormatter)
        default:
            return false
        }
    }

    func validateForStorage() throws {
        let iso = ISO8601DateFormatter()
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Enforce unique incident IDs AND unique primary Issue ownership across all reports so
        // persisted duplicates can never silently route replies to only the first report (Q22-46).
        let primaryIssueNumbers = reports.compactMap { $0.issue?.number }
        guard Set(reports.map(\.incident)).count == reports.count,
              Set(primaryIssueNumbers).count == primaryIssueNumbers.count,
              reports.allSatisfy({ report in
                  guard (report.issue == nil || report.issue!.number > 0),
                        (report.conflictingIssue == nil || report.conflictingIssue!.number > 0),
                        (report.issue == nil || report.conflictingIssue == nil || report.issue!.number != report.conflictingIssue!.number),
                        Set(report.replies.map(\.id)).count == report.replies.count,
                        report.replies.allSatisfy({ $0.id > 0 }) else { return false }
                  // Reject malformed pagination cursors / duplicate matched Issues so automatic
                  // refresh can never trap in Dictionary(uniqueKeysWithValues:) or Int overflow (H10-35, H11-30, R47 F-02).
                  if let dp = report.discoveryProgress {
                      guard dp.nextPage >= 1,
                            dp.nextPage <= Self.maxPersistedPaginationPage,
                            !dp.sinceISO.isEmpty,
                            iso.date(from: dp.sinceISO) != nil,
                            (dp.firstIssueNumber == nil || dp.firstIssueNumber! > 0),
                            (dp.lastPageLastIssueNumber == nil || dp.lastPageLastIssueNumber! > 0),
                            (dp.scanGeneration == nil || (1...FeedbackDiscoveryProgress.maxScanGeneration).contains(dp.scanGeneration!)),
                            (dp.perPage == nil || (1...100).contains(dp.perPage!)),
                            dp.matchedIssues.allSatisfy({ $0.number > 0 }),
                            Set(dp.matchedIssues.map(\.number)).count == dp.matchedIssues.count,
                            Self.isValidDeferredDiscoveryBoundaryTuple(dp, standardFormatter: iso, fractionalFormatter: isoFractional) else {
                          return false
                      }
                  }
                  if let cc = report.commentCursor {
                      let validDeferredPair: Bool
                      switch (cc.pendingBoundaryCheckPage, cc.pendingBoundaryCheckExpectedID) {
                      case (nil, nil):
                          validDeferredPair = true
                      case (let page?, let expectedID?):
                          validDeferredPair = (1...Self.maxPersistedPaginationPage).contains(page) && expectedID > 0
                      default:
                          validDeferredPair = false
                      }
                      guard cc.nextPage >= 1,
                            cc.nextPage <= Self.maxPersistedPaginationPage,
                            !cc.sinceISO.isEmpty,
                            iso.date(from: cc.sinceISO) != nil,
                            (cc.maxScannedID == nil || cc.maxScannedID! > 0),
                            (cc.lastPageLastCommentID == nil || cc.lastPageLastCommentID! > 0),
                            (cc.scanGeneration == nil || (1...FeedbackCommentCursor.maxScanGeneration).contains(cc.scanGeneration!)),
                            (cc.perPage == nil || (1...100).contains(cc.perPage!)),
                            validDeferredPair else {
                          return false
                      }
                  }
                  return true
              }) else { throw FeedbackStateError.invalidData }
    }

    /// H31-09, R41 F-10 & R47 F-02: Reset unusable overflowing cursor generations and malformed
    /// deferred boundary-check tuples/pairs during load by restarting that scan from its original
    /// `sinceISO` without losing reports, replies, or read flags.
    private mutating func normalizeOverflowingCursorGenerations() {
        let iso = ISO8601DateFormatter()
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for idx in reports.indices {
            if var cc = reports[idx].commentCursor {
                if let gen = cc.scanGeneration, gen > FeedbackCommentCursor.maxScanGeneration {
                    reports[idx].commentCursor = nil
                } else if cc.pendingBoundaryCheckPage != nil || cc.pendingBoundaryCheckExpectedID != nil {
                    let isValidPair: Bool
                    if let page = cc.pendingBoundaryCheckPage,
                       let expectedID = cc.pendingBoundaryCheckExpectedID,
                       (1...Self.maxPersistedPaginationPage).contains(page),
                       expectedID > 0 {
                        isValidPair = true
                    } else {
                        isValidPair = false
                    }
                    if !isValidPair {
                        cc.nextPage = 1
                        cc.maxScannedDate = nil
                        cc.maxScannedID = nil
                        cc.lastPageLastCommentID = nil
                        cc.pendingBoundaryCheckPage = nil
                        cc.pendingBoundaryCheckExpectedID = nil
                        cc.scanGeneration = FeedbackCommentCursor.checkedNextScanGeneration(after: cc.effectiveScanGeneration)
                        reports[idx].commentCursor = cc
                    }
                }
            }
            if var dp = reports[idx].discoveryProgress {
                if let gen = dp.scanGeneration, gen > FeedbackDiscoveryProgress.maxScanGeneration {
                    reports[idx].discoveryProgress = nil
                } else if dp.pendingBoundaryPage != nil
                    || dp.pendingBoundaryLastIssueNumber != nil
                    || dp.pendingBoundaryLastIssueUpdatedAt != nil,
                    !Self.isValidDeferredDiscoveryBoundaryTuple(dp, standardFormatter: iso, fractionalFormatter: isoFractional) {
                    dp.nextPage = 1
                    dp.matchedIssues = []
                    dp.ambiguous = false
                    dp.overLimit = false
                    dp.firstIssueNumber = nil
                    dp.firstIssueUpdatedAt = nil
                    dp.lastPageLastIssueNumber = nil
                    dp.lastPageLastIssueUpdatedAt = nil
                    dp.pendingBoundaryPage = nil
                    dp.pendingBoundaryLastIssueNumber = nil
                    dp.pendingBoundaryLastIssueUpdatedAt = nil
                    dp.scanGeneration = FeedbackDiscoveryProgress.checkedNextScanGeneration(after: dp.effectiveScanGeneration)
                    reports[idx].discoveryProgress = dp
                }
            }
        }
    }

    static func load(from url: URL) throws -> Self {
        let data = try BoundedFileReader.read(url, maxBytes: Self.maxEncodedBytes)
        var state = try JSONDecoder().decode(Self.self, from: data)
        // Normalize equal primary/conflict pairs and unusable overflowing cursor generations on load
        // before enforcing storage invariants (Q22-45, H31-09).
        state.normalizeEqualPrimaryAndConflict()
        state.normalizeOverflowingCursorGenerations()
        try state.validateForStorage()
        return state
    }
}
