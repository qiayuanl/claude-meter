import Foundation

/// history.json: the weekly use of all accounts per hour, and the last limit resets read. Holds no secrets. Unit: pp,
/// one percent of one account's weekly limit.
struct UsageHistory: Codable, Equatable {
    /// The last numbers booked of an account.
    struct Reading: Codable, Equatable {
        var asOf: Date
        var weekly: Double
        var reset: Date?
    }

    /// Hour (seconds since 1970 / 3600) -> pp used in it.
    var hourly: [Int: Double] = [:]
    /// By `Identity.key`.
    var last: [String: Reading] = [:]
    var since: Date?
    /// By `Identity.key`.
    var resets: [String: ResetReading]?

    /// Books the weekly use since the account's last numbers. In a new week all its use counts; use between the last
    /// numbers and the reset is not known.
    mutating func book(_ usage: Usage, key: String) {
        guard let week = usage.limits[.week] else { return }
        since = since ?? usage.asOf
        let hour = Self.hour(usage.asOf)
        if let old = last[key] {
            guard usage.asOf > old.asOf else { return }
            if isSameWindow(old.reset, week.resetsAt) {
                hourly[hour, default: 0] += max(0, week.percent - old.weekly)
            } else if old.reset ?? .distantPast <= usage.asOf {
                hourly[hour, default: 0] += week.percent
            }
        }
        last[key] = Reading(asOf: usage.asOf, weekly: week.percent, reset: week.resetsAt)
        hourly = hourly.filter { $0.key > hour - 7 * 24 }
    }

    /// pp per hour over the last 7 days, or since the history began. Nil in its first 24 hours.
    func pace(at now: Date) -> Double? {
        guard let since, now.timeIntervalSince(since) >= 86400 else { return nil }
        let used = hourly.filter { $0.key > Self.hour(now) - 7 * 24 }.values.reduce(0, +)
        return used / min(7 * 24, now.timeIntervalSince(since) / 3600)
    }

    private static func hour(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 3600) }
}
