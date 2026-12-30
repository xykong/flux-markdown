import Foundation

struct FeedbackIssue: Codable, Equatable {
    let number: Int
    let title: String
    let body: String
    let author: String
    let createdAt: Date

    static func number(from url: URL) -> Int? {
        guard url.scheme == "https",
              url.host == "github.com",
              url.user == nil,
              url.password == nil,
              url.port == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 4,
              parts[0] == "xykong",
              parts[1] == "flux-markdown",
              parts[2] == "issues",
              let number = Int(parts[3]),
              number > 0 else { return nil }
        return number
    }

    var url: URL { URL(string: "https://github.com/xykong/flux-markdown/issues/\(number)")! }
}

struct FeedbackReply: Codable, Equatable {
    let id: Int64
    let author: String
    let body: String
    let createdAt: Date
}

struct FeedbackTrackedReport: Codable, Identifiable {
    var id: UUID { incident }
    let incident: UUID
    let date: Date
    var issue: FeedbackIssue?
    var replies: [FeedbackReply] = []
    var acknowledged: Set<Int64> = []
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
}

struct FeedbackFollowUpState: Codable {
    static let maxEncodedBytes = 8 * 1024 * 1024
    private(set) var reports: [FeedbackTrackedReport] = []

    mutating func register(incident: UUID, date: Date) {
        guard !reports.contains(where: { $0.incident == incident }) else { return }
        reports.append(FeedbackTrackedReport(incident: incident, date: date))
    }

    mutating func remove(incident: UUID) {
        reports.removeAll { $0.incident == incident }
    }

    private static func incidentMarkers(in body: String) -> Set<UUID> {
        var ids = Set<UUID>()
        for line in body.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("Incident: ") else { continue }
            let raw = String(trimmed.dropFirst("Incident: ".count)).trimmingCharacters(in: .whitespaces)
            if let uuid = UUID(uuidString: raw) { ids.insert(uuid) }
        }
        return ids
    }

    mutating func associate(incident: UUID, candidates: [FeedbackIssue], manual: Bool = false) throws {
        let matches = candidates.filter { issue in
            guard issue.number > 0 else { return false }
            if manual { return true }
            let markers = Self.incidentMarkers(in: issue.body)
            return markers.count == 1 && markers.contains(incident)
        }
        guard matches.count == 1,
              let index = reports.firstIndex(where: { $0.incident == incident }),
              !reports.contains(where: { $0.incident != incident && $0.issue?.number == matches[0].number }) else {
            throw FeedbackStateError.association
        }
        if let existing = reports[index].issue, existing.number != matches[0].number {
            throw FeedbackStateError.association
        }
        reports[index].issue = matches[0]
    }

    mutating func merge(number: Int, replies: [FeedbackReply]) {
        guard let index = reports.firstIndex(where: { $0.issue?.number == number }),
              let issue = reports[index].issue else { return }
        var known = Dictionary(uniqueKeysWithValues: reports[index].replies.map { ($0.id, $0) })
        let acked = reports[index].acknowledged
        for reply in replies where reply.id > 0
            && reply.author.caseInsensitiveCompare(issue.author) != .orderedSame
            && reply.createdAt >= issue.createdAt {
            if acked.contains(reply.id) { continue }
            if known[reply.id] == nil {
                known[reply.id] = reply
            }
        }
        reports[index].replies = known.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    var unread: [FeedbackUnreadReply] {
        reports.flatMap { report -> [FeedbackUnreadReply] in
            guard let issue = report.issue else { return [] }
            return report.replies
                .filter { !report.acknowledged.contains($0.id) }
                .map { FeedbackUnreadReply(incident: report.incident, issue: issue, reply: $0) }
        }.sorted { ($0.reply.createdAt, $0.reply.id) < ($1.reply.createdAt, $1.reply.id) }
    }

    @discardableResult
    mutating func activate(_ item: FeedbackUnreadReply, open: (URL) -> Bool) -> Bool {
        guard let index = reports.firstIndex(where: { $0.incident == item.incident && $0.issue?.number == item.issue.number }),
              reports[index].replies.contains(where: { $0.id == item.reply.id }),
              open(item.url) else { return false }
        reports[index].acknowledged.insert(item.reply.id)
        return true
    }

    private func compactedIfNeeded() throws -> Data {
        let encoder = JSONEncoder()
        let raw = try encoder.encode(self)
        if raw.count <= Self.maxEncodedBytes { return raw }

        // Drop large issue bodies and already-acknowledged reply bodies while preserving
        // acknowledged IDs so re-merging older comments never resurfaces acknowledged replies.
        var copy = self
        for idx in copy.reports.indices {
            if let issue = copy.reports[idx].issue, issue.body.utf8.count > 256 {
                copy.reports[idx].issue = FeedbackIssue(
                    number: issue.number,
                    title: issue.title,
                    body: "",
                    author: issue.author,
                    createdAt: issue.createdAt
                )
            }
            let acked = copy.reports[idx].acknowledged
            copy.reports[idx].replies.removeAll { acked.contains($0.id) }
        }
        let compact = try encoder.encode(copy)
        if compact.count <= Self.maxEncodedBytes { return compact }

        // If still over budget, trim unread reply body previews (preserving IDs & links).
        for idx in copy.reports.indices {
            copy.reports[idx].replies = copy.reports[idx].replies.map { r in
                FeedbackReply(id: r.id, author: r.author, body: String(r.body.prefix(240)), createdAt: r.createdAt)
            }
        }
        let trimmed = try encoder.encode(copy)
        guard trimmed.count <= Self.maxEncodedBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        return trimmed
    }

    func save(to url: URL) throws {
        let data = try compactedIfNeeded()
        try PrivateFileWriter.writeAtomic(data, to: url)
    }

    static func load(from url: URL) throws -> Self {
        let data = try BoundedFileReader.read(url, maxBytes: maxEncodedBytes, rejectSymlink: true)
        let state = try JSONDecoder().decode(Self.self, from: data)
        guard Set(state.reports.map(\.incident)).count == state.reports.count,
              state.reports.allSatisfy({ report in
                  (report.issue == nil || report.issue!.number > 0)
                      && Set(report.replies.map(\.id)).count == report.replies.count
                      && report.replies.allSatisfy { $0.id > 0 }
              }) else {
            throw FeedbackStateError.invalidData
        }
        return state
    }
}
