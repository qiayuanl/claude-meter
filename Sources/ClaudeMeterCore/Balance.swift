import Foundation

/// The room of one account, in pp (1 % of one account's weekly limit).
public struct Room: Sendable, Equatable {
    /// Weekly room.
    public var weekly: Double
    /// Room for Fable: its own limit's room, at most `weekly`. Equal to `weekly` without a Fable limit.
    public var fable: Double
    /// Room in the open 5-hour session window, or a full session when none is open.
    public var session: Double
    /// When the open window closes. Nil when none is open.
    public var windowEnd: Date?
    /// Hours to the weekly reset, at least 0.5.
    public var hours: Double
    /// The weekly reset falls within 24 hours: its room expires soon.
    public var resetsSoon: Bool
    /// The part of `weekly` that the 5-hour windows let you use before the weekly reset.
    public var usable: Double

    public init(_ s: UsageSnapshot, size: Double, now: Date) {
        weekly = max(0, 100 - (s.weekly?.percent(at: now) ?? 0))
        let fableLimit = s.limits.first { $0.kind == "weekly_scoped" && ModelFamily(model: $0.model ?? "") == .fable }
        if let limit = fableLimit {
            let allowance = limit.allowance ?? 100
            fable = min(weekly, max(0, allowance * (100 - limit.percent(at: now)) / 100))
        } else {
            fable = weekly
        }
        if let window = s.session, let end = window.resetsAt, end > now {
            session = max(0, size * (100 - window.percent) / 100)
            windowEnd = end
        } else {
            session = size
            windowEnd = nil
        }
        let reset = s.weekly?.resetsAt.flatMap { $0 > now ? $0 : nil } ?? now.addingTimeInterval(7 * 86400)
        hours = max(0.5, reset.timeIntervalSince(now) / 3600)
        resetsSoon = reset.timeIntervalSince(now) < 86400
        let firstEnd = windowEnd ?? now.addingTimeInterval(5 * 3600)
        let later = (max(0, reset.timeIntervalSince(firstEnd)) / (5 * 3600)).rounded(.up)
        usable = min(weekly, session + size * later)
    }

    /// The room a limit of this account has for `family`, by name.
    func limits(for family: ModelFamily) -> [(name: String, room: Double)] {
        [("session", session), ("week", weekly)] + (family == .fable ? [("Fable", fable)] : [])
    }
}

/// Where new sessions should go, and which live sessions should move.
public struct Advice: Sendable, Equatable {
    /// The account for a new session of each family.
    public var next: [ModelFamily: UUID] = [:]
    /// By session id.
    public var sessions: [String: SessionAdvice] = [:]

    public init() {}
}

public struct SessionAdvice: Sendable, Equatable {
    public enum When: Sendable, Equatable {
        /// A limit of its account runs out within 30 minutes at the account's current burn.
        case soon
        /// The session is idle and its prompt cache cold: resuming it elsewhere costs nothing extra.
        case onResume
    }
    /// Time until a limit of its account runs out at the account's current burn, and that limit's name.
    public var cap: (seconds: TimeInterval, limit: String)?
    public var move: (target: UUID, when: When)?

    public static func == (a: Self, b: Self) -> Bool {
        a.cap?.seconds == b.cap?.seconds && a.cap?.limit == b.cap?.limit
            && a.move?.target == b.move?.target && a.move?.when == b.move?.when
    }
}

/// Places sessions on accounts so that each account's room is used before its weekly reset, Fable room
/// goes to Fable sessions, and no 5-hour window caps.
///
/// For a family m and an account, with L_f and L_o the Fable and Opus burn already on it (pp/h), A the
/// hours to its weekly reset, F its Fable room (`Room.fable`) and E its usable room (`Room.usable`):
/// - Fable: score = min(F, E)/A − L_f, plus 0.01 × (E/A − L_f − L_o) to break ties.
/// - Opus: d = max(0, E − F)/A − L_o, the room that Fable cannot use; when d ≤ 0, the score is
///   −1 + 0.01 × (E/A − L_f − L_o), so Opus goes to Fable room only when no other room is left.
/// - Both lose up to 1 when the session window cannot hold the account's burn until it closes.
/// A live session moves only to an account of its organization (`Live.organization`): Claude Code stops
/// a session resumed on an account of another organization.
/// Accounts need 2 pp of weekly room and 1 pp of session room, and for Fable 2 pp of Fable room.
public enum Balancer {
    /// Burn of a session that has not started: pp/h, measured on sample transcripts.
    static let prior: [ModelFamily: Double] = [.fable: 1.3, .opus: 0.35]

    public struct Live: Sendable {
        public var sessionId: String
        public var account: UUID
        public var burn: Burn
        /// The session or its subagents work now: it gets no "on resume" hint, because quitting it would
        /// stop that work.
        public var busy: Bool
        /// The organization that owns the session, lowercased. Nil: moves go to any account.
        public var organization: String?
        public init(sessionId: String, account: UUID, burn: Burn, busy: Bool = false, organization: String? = nil) {
            (self.sessionId, self.account, self.burn, self.busy) = (sessionId, account, burn, busy)
            self.organization = organization
        }
    }

    /// `organizations`: the organization of each account, lowercased.
    public static func advise(rooms: [UUID: Room], order: [UUID], live: [Live], size: Double, now: Date,
                              organizations: [UUID: String] = [:], previous: Advice = Advice()) -> Advice {
        var load: [UUID: [ModelFamily: Double]] = [:]
        var count: [UUID: Int] = [:]
        for s in live {
            count[s.account, default: 0] += 1
            for (family, rate) in s.burn.rate { load[s.account, default: [:]][family, default: 0] += rate }
        }
        func score(_ id: UUID, _ family: ModelFamily, burn: Double, without: Live? = nil) -> Double? {
            guard let r = rooms[id], r.weekly >= 2, r.session >= 1, family == .opus || r.fable >= 2 else { return nil }
            var l = load[id] ?? [:]
            if let without, without.account == id {
                for (f, rate) in without.burn.rate { l[f, default: 0] -= rate }
            }
            let (lf, lo) = (max(0, l[.fable] ?? 0), max(0, l[.opus] ?? 0))
            let windowHours = min(5, r.windowEnd.map { max(0, $0.timeIntervalSince(now)) / 3600 } ?? 5)
            let head = r.session - (lf + lo + burn) * windowHours
            let penalty = min(1, max(0, 1 - head / size))
            let all = r.usable / r.hours - lf - lo
            switch family {
            case .fable:
                return min(r.fable, r.usable) / r.hours - lf + 0.01 * all - penalty
            case .opus:
                let d = max(0, r.usable - r.fable) / r.hours - lo
                return (d > 0 ? d : -1 + 0.01 * all) - penalty
            }
        }
        func best(_ family: ModelFamily, burn: Double, excluding: UUID? = nil,
                  organization: String? = nil) -> (id: UUID, score: Double)? {
            order.filter { $0 != excluding && (organization == nil || organizations[$0] == organization) }
                .compactMap { id in score(id, family, burn: burn).map { (id, $0) } }
                .max { a, b in
                    let ka = (a.1, rooms[a.0]?.resetsSoon == true ? 1 : 0, -(count[a.0] ?? 0))
                    let kb = (b.1, rooms[b.0]?.resetsSoon == true ? 1 : 0, -(count[b.0] ?? 0))
                    return ka < kb
                }
        }

        var advice = Advice()
        for family in ModelFamily.allCases {
            advice.next[family] = best(family, burn: prior[family] ?? 0)?.id
        }
        for s in live {
            guard let room = rooms[s.account] else { continue }
            var a = SessionAdvice()
            let accountLoad = load[s.account] ?? [:]
            let family = s.burn.family ?? .opus
            let total = accountLoad.values.reduce(0, +)
            // A limit that resets before it would run out does not cap the session.
            a.cap = room.limits(for: family).compactMap { limit -> (TimeInterval, String)? in
                let rate = limit.name == "Fable" ? accountLoad[.fable] ?? 0 : total
                guard rate > 0 else { return nil }
                let seconds = limit.room / rate * 3600
                let reset = limit.name == "session" ? room.windowEnd?.timeIntervalSince(now) : room.hours * 3600
                return reset.map { $0 < seconds } == true ? nil : (seconds, limit.name)
            }.min { $0.0 < $1.0 }

            let burn = s.burn.total
            let idle = s.burn.lastReply.map { now.timeIntervalSince($0) } ?? .infinity
            let target = best(family, burn: burn, excluding: s.account, organization: s.organization)
            if let cap = a.cap, cap.seconds < 1800, let target {
                a.move = (target.id, .soon)
            } else if !s.busy, idle >= 3600, burn >= 0.25, let target {
                let here = score(s.account, family, burn: burn, without: s) ?? -.infinity
                // Once given, a hint stays while it still gains half of its threshold.
                let shown = previous.sessions[s.sessionId]?.move?.target == target.id
                if target.score - here > (shown ? 0.15 : 0.3) { a.move = (target.id, .onResume) }
            }
            advice.sessions[s.sessionId] = a
        }
        return advice
    }
}
