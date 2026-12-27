import Foundation

/// Local usage summary only: no document names, contents or GitHub identity.
struct StarReminderState: Codable {
    enum StopReason: String, Codable { case supportLinkOpened, selfReportedStarred, optedOut }
    var firstSeen: Date
    var activeDays = 0
    var lastReadingDate: Date?
    var lastDisplay: Date?
    var displayCount = 0
    var cooldownUntil: Date?
    var stopReason: StopReason?

    init(
        firstSeen: Date,
        activeDays: Int = 0,
        lastReadingDate: Date? = nil,
        lastDisplay: Date? = nil,
        displayCount: Int = 0,
        cooldownUntil: Date? = nil,
        stopReason: StopReason? = nil
    ) {
        self.firstSeen = firstSeen
        self.activeDays = max(0, activeDays)
        self.lastReadingDate = lastReadingDate
        self.lastDisplay = lastDisplay
        self.displayCount = max(0, displayCount)
        self.cooldownUntil = cooldownUntil
        self.stopReason = stopReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.firstSeen = try c.decode(Date.self, forKey: .firstSeen)
        let rawActiveDays = try c.decodeIfPresent(Int.self, forKey: .activeDays) ?? 0
        self.activeDays = max(0, rawActiveDays)
        self.lastReadingDate = try c.decodeIfPresent(Date.self, forKey: .lastReadingDate)
        self.lastDisplay = try c.decodeIfPresent(Date.self, forKey: .lastDisplay)
        let rawDisplayCount = try c.decodeIfPresent(Int.self, forKey: .displayCount) ?? 0
        self.displayCount = max(0, rawDisplayCount)
        self.cooldownUntil = try c.decodeIfPresent(Date.self, forKey: .cooldownUntil)
        self.stopReason = try c.decodeIfPresent(StopReason.self, forKey: .stopReason)
    }

    mutating func recordReading(at now: Date, calendar: Calendar = .current) {
        let date = calendar.startOfDay(for: now)
        guard lastReadingDate.map({ date > $0 }) ?? true else { return }
        lastReadingDate = date
        if activeDays < Int.max {
            activeDays += 1
        }
    }

    func isEligible(at now: Date, calendar: Calendar = .current) -> Bool {
        guard stopReason == nil, activeDays >= 3, now.timeIntervalSince(firstSeen) >= 7 * 86400,
              cooldownUntil.map({ now >= $0 }) ?? true else { return false }
        if let lastDisplay {
            let interval: TimeInterval = displayCount == 1 ? 14 * 86400 : 30 * 86400
            guard now.timeIntervalSince(lastDisplay) >= interval,
                  let lastReadingDate, lastReadingDate > calendar.startOfDay(for: lastDisplay) else { return false }
        }
        return true
    }

    mutating func recordDisplay(at now: Date) {
        lastDisplay = now
        if displayCount < Int.max {
            displayCount += 1
        }
    }

    mutating func reenable(at now: Date) {
        stopReason = nil
        displayCount = 0
        lastDisplay = nil
        cooldownUntil = now.addingTimeInterval(14 * 86400)
    }
}
