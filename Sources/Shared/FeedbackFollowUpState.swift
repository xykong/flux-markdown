import Foundation

struct FeedbackIssue: Codable, Equatable {
    let number: Int
    var title: String
    var body: String
    let author: String
    let createdAt: Date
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
    let author: String
    var body: String
    let createdAt: Date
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

    var effectiveLastReplyDate: Date? {
        let maxStored = replies.map(\.createdAt).max()
        switch (maxStored, lastReplyDate) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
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
enum FeedbackStateError: Error { case association, invalidData }
struct FeedbackFollowUpState: Codable {
    static let maxEncodedBytes = 8 * 1024 * 1024
    static let compactTargetBytes = 7 * 1024 * 1024

    private(set) var reports: [FeedbackTrackedReport] = []
    mutating func register(incident: UUID, date: Date) {
        guard !reports.contains(where: { $0.incident == incident }) else { return }
        reports.append(FeedbackTrackedReport(incident: incident, date: date))
    }
    /// Removes an unlinked draft from automatic discovery without affecting linked Issues.
    mutating func untrack(incident: UUID) {
        reports.removeAll { $0.incident == incident && $0.issue == nil }
    }
    /// Merges recovered on-disk history with in-memory reports/associations collected during a temporary outage (H5-18).
    mutating func mergeRecoveredDiskHistory(_ disk: FeedbackFollowUpState) {
        var merged = disk
        for sessionReport in reports {
            if let existingIdx = merged.reports.firstIndex(where: { $0.incident == sessionReport.incident }) {
                if merged.reports[existingIdx].issue == nil, let sessionIssue = sessionReport.issue,
                   !merged.reports.contains(where: { $0.incident != sessionReport.incident && $0.issue?.number == sessionIssue.number }) {
                    merged.reports[existingIdx].issue = sessionIssue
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
                if let issue = merged.reports[existingIdx].issue {
                    merged.merge(number: issue.number, replies: sessionReport.replies)
                }
            } else {
                var candidate = sessionReport
                if let issue = candidate.issue,
                   merged.reports.contains(where: { $0.issue?.number == issue.number }) {
                    candidate.issue = nil
                    candidate.replies = []
                }
                merged.reports.append(candidate)
            }
        }
        merged.compactForStorage()
        self = merged
    }
    mutating func associate(incident: UUID, candidates: [FeedbackIssue], manual: Bool = false) throws {
        let matches = candidates.filter { issue in
            guard issue.number > 0 else { return false }
            return manual || issue.body.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "Incident: \(incident.uuidString)" }
        }
        guard matches.count == 1, let index = reports.firstIndex(where: { $0.incident == incident }),
              !reports.contains(where: { $0.incident != incident && $0.issue?.number == matches[0].number }) else { throw FeedbackStateError.association }
        if let existing = reports[index].issue, existing.number != matches[0].number { throw FeedbackStateError.association }
        // Discard full GitHub Issue body after matching so linked reports never bloat local storage.
        var stored = matches[0]
        stored.body = ""
        reports[index].issue = stored
        compactForStorage()
    }
    mutating func merge(number: Int, replies: [FeedbackReply]) {
        guard let index = reports.firstIndex(where: { $0.issue?.number == number }), let issue = reports[index].issue else { return }
        var known = Dictionary(uniqueKeysWithValues: reports[index].replies.map { ($0.id, $0) })
        var latestDate = reports[index].lastReplyDate
        for reply in replies where reply.id > 0 && reply.author != issue.author && reply.createdAt >= issue.createdAt {
            if let existing = latestDate { latestDate = max(existing, reply.createdAt) } else { latestDate = reply.createdAt }
            // Already-compacted acknowledged replies never resurface as unread.
            if reports[index].isAcknowledged(reply.id) { continue }
            // Existing comment edits do not create another reminder.
            if known[reply.id] == nil { known[reply.id] = reply }
        }
        reports[index].lastReplyDate = latestDate
        reports[index].replies = known.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        compactForStorage()
    }
    var unread: [FeedbackUnreadReply] {
        reports.flatMap { report -> [FeedbackUnreadReply] in
            guard let issue = report.issue else { return [] }
            return report.replies.filter { !report.isAcknowledged($0.id) }.map { FeedbackUnreadReply(incident: report.incident, issue: issue, reply: $0) }
        }.sorted { ($0.reply.createdAt, $0.reply.id) < ($1.reply.createdAt, $1.reply.id) }
    }
    @discardableResult mutating func activate(_ item: FeedbackUnreadReply, open: (URL) -> Bool) -> Bool {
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
        compactForStorage()
        return true
    }

    /// Bounds stored reply and legacy issue bodies independently of unread identity and compacts
    /// acknowledged replies into a per-report high-water mark so persistence never gets trapped above 8 MiB.
    mutating func compactForStorage(maxBytes: Int = FeedbackFollowUpState.compactTargetBytes) {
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
        if let size = try? encoder.encode(self).count, size <= maxBytes { return }

        // Phase 2: drop acknowledged reply structs and fold contiguous acknowledged IDs below the oldest unread ID.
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
            let minUnreadID = remaining.map(\.id).min() ?? Int64.max
            var watermark = reports[i].acknowledgedThroughID ?? 0
            var keptExceptions: Set<Int64> = []
            for ackID in reports[i].acknowledged {
                if ackID < minUnreadID {
                    watermark = max(watermark, ackID)
                } else {
                    keptExceptions.insert(ackID)
                }
            }
            if watermark > 0 { reports[i].acknowledgedThroughID = watermark }
            reports[i].acknowledged = keptExceptions
        }
        if let size = try? encoder.encode(self).count, size <= maxBytes { return }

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
            if let size = try? encoder.encode(self).count, size <= maxBytes { return }
        }

        // Phase 4: if stored titles across many linked reports still exceed budget, shorten cached titles.
        for titleLimit in [120, 48, 16] {
            for i in reports.indices {
                if let title = reports[i].issue?.title, title.count > titleLimit {
                    reports[i].issue?.title = String(title.prefix(titleLimit))
                }
            }
            if let size = try? encoder.encode(self).count, size <= maxBytes { return }
        }
    }

    func save(to url: URL) throws {
        var copy = self
        copy.compactForStorage()
        let data = try JSONEncoder().encode(copy)
        guard data.count <= Self.maxEncodedBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try PrivateFileWriter.writeAtomic(data, to: url)
    }
    static func load(from url: URL) throws -> Self {
        let data = try BoundedFileReader.read(url, maxBytes: Self.maxEncodedBytes)
        let state = try JSONDecoder().decode(Self.self, from: data)
        guard Set(state.reports.map(\.incident)).count == state.reports.count,
              state.reports.allSatisfy({ report in
                  (report.issue == nil || report.issue!.number > 0) && Set(report.replies.map(\.id)).count == report.replies.count && report.replies.allSatisfy { $0.id > 0 }
              }) else { throw FeedbackStateError.invalidData }
        return state
    }
}
