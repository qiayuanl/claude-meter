import Foundation

/// One account's numbers for the advice. Unit: pp, one percent of one account's weekly limit.
struct Standing {
    /// The most pp per hour that the 5-hour windows allow: a full window uses about 15 pp (measured: 14.6).
    static let fastest = 3.0

    var id: UUID
    /// Lowercased.
    var organization: String?
    /// The numbers of the last 16 minutes, oldest first. Never empty.
    var samples: [Usage]
    /// Live sessions on this account.
    var sessions = 0
    /// The resets that can be spent now, first to expire first.
    var resets: [LimitReset] = []
    var now: Date

    var usage: Usage { samples[samples.count - 1] }
    /// Older numbers do not count for the advice.
    var isFresh: Bool { now.timeIntervalSince(usage.asOf) <= 1800 }

    func limit(_ kind: LimitKind) -> Limit { usage.limit(kind, at: now) }

    /// Seconds until the limit is full at its rate over the samples; 0 when it is full. Nil when that takes more than
    /// 30 minutes, or when the limit resets before that or within 10 minutes after.
    func fillsIn(_ kind: LimitKind) -> Double? {
        let current = limit(kind)
        guard let reset = current.resetsAt else { return nil }
        var seconds = 0.0
        if current.percent < 99.5 {
            let first = samples.first { isSameWindow($0.limits[kind]?.resetsAt, reset) } ?? usage
            let rise = current.percent - (first.limits[kind]?.percent ?? 0)
            let elapsed = usage.asOf.timeIntervalSince(first.asOf)
            guard elapsed >= 240, rise > 0 else { return nil }
            seconds = max(0, (100 - current.percent) / (rise / elapsed) - now.timeIntervalSince(usage.asOf))
        }
        return seconds <= 1800 && now + seconds + 600 < reset ? seconds : nil
    }

    /// False when a limit of `family` is at 95 % or fills within 30 minutes.
    func hasRoom(for family: ModelFamily) -> Bool {
        family.limits.allSatisfy { limit($0).percent < 95 && fillsIn($0) == nil }
    }

    var hoursToReset: Double {
        max(1, (limit(.week).resetsAt?.timeIntervalSince(now) ?? 7 * 86400) / 3600)
    }

    /// The room that the weekly reset takes if nobody uses it, per hour until then and per session that shares it.
    func score(for family: ModelFamily) -> Double {
        var room = 100 - limit(.week).percent
        if family == .fable { room = min(room, (100 - limit(.fable).percent) / 100 * usage.fableShare) }
        return min(room / hoursToReset, Self.fastest) / Double(sessions + 1)
    }

    /// The pp this account can give in the next `hours`, its weekly refill included.
    func supply(hours: Double) -> Double {
        let left = min(100 - limit(.week).percent, Self.fastest * min(hours, hoursToReset))
        return left + min(100, Self.fastest * max(0, hours - hoursToReset))
    }
}

/// What to do about a session whose account stops it within 30 minutes.
struct Hint: Equatable {
    var limit: LimitKind
    /// 0 when the limit is full.
    var seconds: Double
    /// The account to continue on.
    var target: UUID?
    /// An unused reset that is worth more than a move. Without one and without a target, the session has to wait.
    var reset: LimitReset?
}

enum Advisor {
    /// The account for a new session of `family`: the highest score among the accounts that have room, those below
    /// 80 % of their 5-hour window first.
    static func next(_ family: ModelFamily, in standings: [Standing]) -> UUID? {
        standings.filter { $0.hasRoom(for: family) }.max { a, b in
            let (aIsCalm, bIsCalm) = (a.limit(.fiveHours).percent < 80, b.limit(.fiveHours).percent < 80)
            return aIsCalm == bIsCalm ? a.score(for: family) < b.score(for: family) : bIsCalm
        }?.id
    }

    /// Hints by session id. Each planned move counts as a session of its target, so several moves spread. A reset frees
    /// the whole account, so only the first of its sessions gets that hint. `sessions`: id and account, in the order
    /// of the popover.
    static func hints(_ sessions: [(id: String, account: UUID)], facts: [String: TranscriptFacts],
                      in standings: [Standing]) -> [String: Hint] {
        var standings = standings, hints: [String: Hint] = [:], freed: Set<UUID> = []
        for (id, account) in sessions where !freed.contains(account) {
            guard let facts = facts[id], let here = standings.first(where: { $0.id == account }) else { continue }
            let full = facts.family.limits.filter { here.fillsIn($0) != nil }
            guard let first = full.min(by: { here.fillsIn($0)! < here.fillsIn($1)! }) else { continue }
            let others = standings.filter {
                $0.id != account && facts.organization != nil && $0.organization == facts.organization
            }
            var hint = Hint(limit: first, seconds: here.fillsIn(first)!, target: next(facts.family, in: others))
            // A reset beats a move when a limit stays full for more than a day, when the reset expires within 48 hours,
            // or when no other account can take the session.
            let staysFull = full.contains { here.limit($0).resetsAt! > here.now + 86400 }
            hint.reset = here.resets.first { reset in
                let expiresSoon = reset.endsAt ?? .distantFuture < here.now + 48 * 3600
                return full.allSatisfy(reset.clears) && (staysFull || expiresSoon || hint.target == nil)
            }
            if hint.reset != nil {
                hint.target = nil
                freed.insert(account)
            } else if let i = standings.firstIndex(where: { $0.id == hint.target }) {
                standings[i].sessions += 1
            }
            hints[id] = hint
        }
        return hints
    }
}

/// All accounts as one pool.
struct Pool: Equatable {
    var accounts: Int
    /// The weekly room left. 1 is the weekly limit of one account.
    var left: Double
    /// The room left if every account had been used evenly over its week.
    var steady: Double
    /// The use of all accounts together, in pp per hour. Nil until it is known.
    var pace: Double?
    /// Seconds until the pool is empty at this pace. Nil when it lasts the next 7 days.
    var runsOut: Double?

    /// The pool runs out before a weekly reset when the accounts can give
    /// less until then than the pace needs. Between two resets the gap is widest at an end, so the ends are enough.
    init?(_ standings: [Standing], pace: Double?, now: Date) {
        guard !standings.isEmpty else { return nil }
        self.pace = pace
        accounts = standings.count
        left = standings.reduce(0) { $0 + 1 - $1.limit(.week).percent / 100 }
        steady = standings.reduce(0) { $0 + min(1, $1.hoursToReset / 168) }
        guard let pace else { return }
        let resets: [Double] = standings.compactMap { $0.limit(.week).resetsAt?.timeIntervalSince(now) }.sorted()
        for hours in (resets + [7 * 86400]).map({ $0 / 3600 }) where runsOut == nil {
            let supply = standings.reduce(0) { $0 + $1.supply(hours: hours) }
            if supply < pace * hours { runsOut = supply / pace * 3600 }
        }
    }
}
