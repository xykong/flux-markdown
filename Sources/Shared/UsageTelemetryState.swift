import Foundation

struct UsageSnapshot: Codable {
    var bucket_id: String
    var day: String
    var app_version: String
    var os_version: String
    var source: String
    var sequence: Int = 0
    var active_seconds: Int = 0
    var documents_viewed: Int = 0
    var acknowledged: Int = 0
    enum CodingKeys: String, CodingKey {
        case bucket_id, day, app_version, os_version, source, sequence, active_seconds, documents_viewed, acknowledged
    }
}
struct UsageLifecycle: Codable {
    let event_id: String
    let first_effective_at: Int64
    let first_effective_source: String
    let identity_origin: String
}
struct UsageUpload: Encodable {
    let schema_version: Int
    let timestamp: Int64
    let timezone_id: String?
    let installation_id: String
    let architecture: String
    let channel: String
    let snapshots: [UsageSnapshot]
    let lifecycle: UsageLifecycle?
    enum CodingKeys: String, CodingKey { case schema_version, timestamp, timezone_id, installation_id, architecture, channel, snapshots, lifecycle }
    func encode(to encoder: Encoder) throws {
        struct Counter: Encodable {
            let bucket_id: String, app_version: String, os_version: String, source: String
            let day_start_timestamp: Int64
            let sequence: Int, active_seconds: Int, documents_viewed: Int
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema_version, forKey: .schema_version)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(timezone_id, forKey: .timezone_id)
        try c.encode(installation_id, forKey: .installation_id)
        try c.encode(architecture, forKey: .architecture)
        try c.encode(channel, forKey: .channel)
        if schema_version == 4 { try c.encodeIfPresent(lifecycle, forKey: .lifecycle) }
        let counters = try snapshots.map { snapshot -> Counter in
            guard let start = UsageTelemetryState.dayStartTimestamp(snapshot.day) else {
                throw EncodingError.invalidValue(snapshot.day, .init(codingPath: encoder.codingPath, debugDescription: "Invalid UTC counter date"))
            }
            return Counter(bucket_id: snapshot.bucket_id, app_version: snapshot.app_version,
                os_version: snapshot.os_version, source: snapshot.source, day_start_timestamp: start,
                sequence: snapshot.sequence, active_seconds: snapshot.active_seconds, documents_viewed: snapshot.documents_viewed)
        }
        try c.encode(counters, forKey: .snapshots)
    }
}
struct UsageTelemetryState: Codable {
    struct ActivitySpan: Codable, Equatable {
        var start: Int64
        var end: Int64
    }
    var enabled = true
    var disclosed = false
    var installationID = UUID().uuidString.lowercased()
    var buckets: [UsageSnapshot] = []
    var activityEnd: [String: Date] = [:]
    /// Bounded recent half-open second intervals `[start, end)` per source so overlapping
    /// windows closing in any order record the exact union of active seconds without losing
    /// earlier non-overlapping seconds (S5-35).
    var activitySpans: [String: [ActivitySpan]] = [:]
    var nextAttempt = Date.distantPast
    var lifecycle: UsageLifecycle?
    var identityOrigin = "fresh_state"
    var lifecycleAcknowledged = false
    var lifecycleRejection: String?
    var v4RetryAfter = Date.distantPast
    init() {}
    enum CodingKeys: String, CodingKey {
        case enabled, disclosed, installationID, buckets, activityEnd, activitySpans, nextAttempt
        case lifecycle, identityOrigin, lifecycleAcknowledged, lifecycleRejection, v4RetryAfter
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        disclosed = try c.decode(Bool.self, forKey: .disclosed)
        let rawID = try c.decode(String.self, forKey: .installationID)
        guard !rawID.isEmpty, rawID.utf8.count <= 128 else {
            throw DecodingError.dataCorruptedError(forKey: .installationID, in: c, debugDescription: "Invalid installationID")
        }
        installationID = rawID
        let rawBuckets = try c.decode([UsageSnapshot].self, forKey: .buckets)
        guard rawBuckets.count <= 2000 else {
            throw DecodingError.dataCorruptedError(forKey: .buckets, in: c, debugDescription: "Too many buckets")
        }
        var seenBucketIDs = Set<String>()
        for bucket in rawBuckets {
            guard !bucket.bucket_id.isEmpty,
                  seenBucketIDs.insert(bucket.bucket_id).inserted,
                  Self.dayStartTimestamp(bucket.day) != nil,
                  bucket.sequence >= 0,
                  bucket.acknowledged >= 0,
                  bucket.acknowledged <= bucket.sequence,
                  bucket.active_seconds >= 0,
                  bucket.documents_viewed >= 0 else {
                throw DecodingError.dataCorruptedError(forKey: .buckets, in: c, debugDescription: "Invalid bucket counters")
            }
        }
        buckets = rawBuckets
        let rawActivity = try c.decode([String: Date].self, forKey: .activityEnd)
        for (_, ts) in rawActivity {
            guard ts.timeIntervalSince1970.isFinite else {
                throw DecodingError.dataCorruptedError(forKey: .activityEnd, in: c, debugDescription: "Non-finite activityEnd")
            }
        }
        activityEnd = rawActivity
        let rawSpans = try c.decodeIfPresent([String: [ActivitySpan]].self, forKey: .activitySpans) ?? [:]
        var sanitizedSpans: [String: [ActivitySpan]] = [:]
        for (src, spans) in rawSpans {
            let valid = spans.filter { $0.end > $0.start }.prefix(64)
            if !valid.isEmpty { sanitizedSpans[src] = Array(valid) }
        }
        activitySpans = sanitizedSpans
        let rawNext = try c.decode(Date.self, forKey: .nextAttempt)
        guard rawNext.timeIntervalSince1970.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: .nextAttempt, in: c, debugDescription: "Non-finite nextAttempt")
        }
        nextAttempt = rawNext
        lifecycle = try c.decodeIfPresent(UsageLifecycle.self, forKey: .lifecycle)
        identityOrigin = try c.decodeIfPresent(String.self, forKey: .identityOrigin) ?? "upgraded_state"
        lifecycleAcknowledged = try c.decodeIfPresent(Bool.self, forKey: .lifecycleAcknowledged) ?? false
        lifecycleRejection = try c.decodeIfPresent(String.self, forKey: .lifecycleRejection)
        let rawRetry = try c.decodeIfPresent(Date.self, forKey: .v4RetryAfter) ?? .distantPast
        guard rawRetry.timeIntervalSince1970.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: .v4RetryAfter, in: c, debugDescription: "Non-finite v4RetryAfter")
        }
        v4RetryAfter = rawRetry
    }
    var hasPendingLifecycle: Bool { lifecycle != nil && !lifecycleAcknowledged }
    static let retentionWindowSeconds: Int64 = 90 * 86400
    static let maxAttemptInterval: TimeInterval = 3600
    static let maxV4RetryInterval: TimeInterval = 86400

    /// R44 F-09: Rebase impossible future retry deadlines (written when the wall clock was ahead
    /// and later corrected) to at most one normal interval from `now`. Invoked under the shared
    /// file lock so the correction persists once and repeated checks never slide it forward.
    mutating func clampFutureDeadlines(at now: Date) {
        let maxNextAttempt = now.addingTimeInterval(Self.maxAttemptInterval)
        if nextAttempt > maxNextAttempt {
            nextAttempt = maxNextAttempt
        }
        let maxV4Retry = now.addingTimeInterval(Self.maxV4RetryInterval)
        if v4RetryAfter > maxV4Retry {
            v4RetryAfter = maxV4Retry
        }
    }

    /// Strict 90-day local retention predicate: a UTC day bucket is eligible only while its
    /// UTC day start is within `now - 90 days` (never admitting an extra partial UTC day).
    static func isDayWithinRetention(_ day: String, at now: Date) -> Bool {
        guard let start = dayStartTimestamp(day) else { return false }
        let cutoff = Int64(now.timeIntervalSince1970.rounded(.down)) - retentionWindowSeconds
        return start >= cutoff
    }

    func hasPendingUpload(at now: Date) -> Bool {
        let activeBuckets = buckets.filter { Self.isDayWithinRetention($0.day, at: now) }
        if activeBuckets.contains(where: { $0.sequence > $0.acknowledged }) { return true }
        let cutoff = Int64(now.timeIntervalSince1970.rounded(.down)) - Self.retentionWindowSeconds
        let lifecycleActive = lifecycle.map {
            !lifecycleAcknowledged && $0.first_effective_at >= cutoff
        } ?? false
        return lifecycleActive && now >= v4RetryAfter && !activeBuckets.isEmpty
    }
    static func day(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
    static func dayStartTimestamp(_ day: String) -> Int64? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
        guard let date = f.date(from: day), f.string(from: date) == day else { return nil }
        return Int64(date.timeIntervalSince1970)
    }
    /// Removes buckets, per-source activity timestamps, and lifecycle event metadata older than the
    /// strict 90-day local retention window. Preserves `lifecycleAcknowledged = true` so scrubbing
    /// expired lifecycle data never creates a second first-use event.
    mutating func pruneExpired(at now: Date) {
        let cutoff = Int64(now.timeIntervalSince1970.rounded(.down)) - Self.retentionWindowSeconds
        buckets.removeAll { !Self.isDayWithinRetention($0.day, at: now) }
        let cutoffDate = Date(timeIntervalSince1970: TimeInterval(cutoff))
        activityEnd = activityEnd.filter { $0.value >= cutoffDate }
        let spanCutoff = Int64(now.timeIntervalSince1970.rounded(.down)) - 3600
        for key in Array(activitySpans.keys) {
            let kept = (activitySpans[key] ?? []).filter { $0.end > spanCutoff }
            if kept.isEmpty { activitySpans.removeValue(forKey: key) }
            else { activitySpans[key] = Array(kept.suffix(64)) }
        }
        if let existing = lifecycle, existing.first_effective_at < cutoff {
            lifecycle = nil
            lifecycleAcknowledged = true
            lifecycleRejection = "expired_local"
        }
        clampFutureDeadlines(at: now)
    }
    mutating func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        self = UsageTelemetryState(); enabled = value; identityOrigin = "opt_in_reset"
    }
    private static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
        guard b > 0 else { return a }
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }
    /// Merges one or more half-open second intervals `[start, end)` for `source` into the
    /// bounded recent dedup window and returns ONLY the newly covered seconds (union semantics, S5-35).
    mutating func consumeNewlyCoveredSeconds(source: String, spans incoming: [ActivitySpan], at now: Date) -> Int {
        guard enabled else { return 0 }
        let nowSec = Int64(now.timeIntervalSince1970.rounded(.down))
        let spanCutoff = nowSec - 3600
        var existing = (activitySpans[source] ?? []).filter { $0.end > spanCutoff && $0.end > $0.start }
        existing.sort { $0.start < $1.start }

        var newlyCovered: Int64 = 0
        for raw in incoming where raw.end > raw.start {
            // Subtract overlap against existing sorted disjoint intervals.
            var cursor = raw.start
            for seg in existing {
                if seg.end <= cursor { continue }
                if seg.start >= raw.end { break }
                if seg.start > cursor {
                    newlyCovered += (seg.start - cursor)
                }
                cursor = max(cursor, seg.end)
                if cursor >= raw.end { break }
            }
            if cursor < raw.end {
                newlyCovered += (raw.end - cursor)
            }
            // Insert and coalesce overlapping/adjacent spans.
            existing.append(raw)
            existing.sort { $0.start < $1.start }
            var merged: [ActivitySpan] = []
            merged.reserveCapacity(existing.count)
            for seg in existing {
                if let last = merged.last, seg.start <= last.end {
                    merged[merged.count - 1].end = max(last.end, seg.end)
                } else {
                    merged.append(seg)
                }
            }
            existing = Array(merged.suffix(64))
        }
        if existing.isEmpty {
            activitySpans.removeValue(forKey: source)
        } else {
            activitySpans[source] = existing
            if let maxEnd = existing.last?.end {
                let endDate = Date(timeIntervalSince1970: TimeInterval(maxEnd))
                if let prev = activityEnd[source] {
                    activityEnd[source] = max(prev, endDate)
                } else {
                    activityEnd[source] = endDate
                }
            }
        }
        return Int(min(Int64(Int.max), max(0, newlyCovered)))
    }

    mutating func record(
        source: String,
        version: String,
        os: String,
        at date: Date,
        transactionNow: Date? = nil,
        seconds: Int,
        views: Int
    ) {
        guard enabled, seconds > 0 || views > 0 else { return }
        // R46 F-15: Attribute the activity bucket and lifecycle start to `date`, while pruning
        // expired records and clamping shared retry deadlines (`nextAttempt`, `v4RetryAfter`)
        // against the current transaction clock so flushing an older suspended session never
        // shortens a newer session's upload backoff or 24-hour v4 fallback delay.
        let pruneDate = max(date, transactionNow ?? date)
        pruneExpired(at: pruneDate)
        let day = Self.day(date)
        guard Self.isDayWithinRetention(day, at: pruneDate) else { return }
        if let index = buckets.firstIndex(where: { $0.day == day && $0.source == source && $0.app_version == version && $0.os_version == os }) {
            buckets[index].active_seconds = Self.saturatingAdd(buckets[index].active_seconds, seconds)
            buckets[index].documents_viewed = Self.saturatingAdd(buckets[index].documents_viewed, views)
            if buckets[index].sequence < Int.max {
                buckets[index].sequence += 1
            }
        } else {
            guard buckets.count < 720 else { return }
            buckets.append(UsageSnapshot(bucket_id: UUID().uuidString.lowercased(), day: day,
                app_version: version, os_version: os, source: source, sequence: 1,
                active_seconds: max(0, seconds), documents_viewed: max(0, views)))
        }
        if lifecycle == nil && !lifecycleAcknowledged && ["fresh_state", "opt_in_reset"].contains(identityOrigin) {
            lifecycle = UsageLifecycle(event_id: UUID().uuidString.lowercased(), first_effective_at: Int64(date.timeIntervalSince1970.rounded(.down)), first_effective_source: source, identity_origin: identityOrigin)
        }
    }
    mutating func prepare(at now: Date, timeZone: TimeZone = .autoupdatingCurrent) -> UsageUpload? {
        guard enabled else { return nil }
        pruneExpired(at: now)
        guard now >= nextAttempt else { return nil }
        let version = now >= v4RetryAfter ? 4 : 3
        var dirty = Array(buckets.filter { $0.sequence > $0.acknowledged }.prefix(50))
        if dirty.isEmpty, hasPendingLifecycle, version == 4, let anchor = buckets.last { dirty = [anchor] }
        guard !dirty.isEmpty else { return nil }
        nextAttempt = now.addingTimeInterval(Self.maxAttemptInterval)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let zone = timeZone.identifier
        let knownZone = TimeZone.knownTimeZoneIdentifiers.contains(zone) || ["UTC", "GMT"].contains(zone)
        return UsageUpload(schema_version: version, timestamp: Int64(now.timeIntervalSince1970.rounded(.down)), timezone_id: knownZone ? zone : nil, installation_id: installationID,
            architecture: architecture, channel: "unknown", snapshots: dirty, lifecycle: version == 4 && hasPendingLifecycle ? lifecycle : nil)
    }
    mutating func acknowledge(_ upload: UsageUpload) {
        guard enabled, upload.installation_id == installationID else { return }
        for snapshot in upload.snapshots {
            let matchingIndices = buckets.indices.filter { buckets[$0].bucket_id == snapshot.bucket_id }
            // R41 F-14: Require an unambiguous matching bucket with sequence >= snapshot.sequence
            // so `acknowledged` can never exceed `sequence` and corrupt subsequent decodes.
            guard matchingIndices.count == 1 else { continue }
            let index = matchingIndices[0]
            guard buckets[index].sequence >= snapshot.sequence else { continue }
            buckets[index].acknowledged = max(buckets[index].acknowledged, snapshot.sequence)
        }
    }
    mutating func acknowledgeLifecycle(_ upload: UsageUpload, acknowledgement: [String: Any]?) {
        guard enabled, upload.installation_id == installationID,
              let sent = upload.lifecycle, let current = lifecycle,
              sent.event_id == current.event_id, let ack = acknowledgement,
              ack["event_id"] as? String == current.event_id,
              let status = ack["status"] as? String else { return }
        if status == "accepted" { lifecycleAcknowledged = true; lifecycleRejection = nil }
        else if status == "rejected" { lifecycleAcknowledged = true; lifecycleRejection = "server_rejected" }
    }
    mutating func markV4Unsupported(_ upload: UsageUpload, at now: Date) {
        guard enabled, upload.installation_id == installationID, upload.schema_version == 4 else { return }
        v4RetryAfter = now.addingTimeInterval(Self.maxV4RetryInterval)
    }

}
