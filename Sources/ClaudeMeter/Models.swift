import Foundation

enum Paths {
    static let home = NSHomeDirectory()
    /// The config folder of plain `claude`, whose entries every account folder shares.
    static let shared = home + "/.claude"
    static let accounts = home + "/.claude-accounts"
    static let support = URL(filePath: home + "/Library/Application Support/ClaudeMeter")
    static let stateFile = support.appending(path: "state.json")
    static let historyFile = support.appending(path: "history.json")
    static let costsFile = support.appending(path: "costs.json")
    /// Working directory of every `claude -p /usage` run.
    static let probe = support.appending(path: "probe")
}

/// Fable models have their own weekly limit; every other model counts as Opus.
enum ModelFamily: String, CaseIterable {
    case opus, fable

    /// The limits that stop a session of this family.
    var limits: [LimitKind] { self == .fable ? [.fiveHours, .week, .fable] : [.fiveHours, .week] }
}

enum LimitKind: String, CaseIterable {
    case fiveHours = "5-hour limit", week = "Weekly limit", fable = "Fable limit"
}

/// Who a folder is signed in as. Holds no secrets.
struct Identity: Codable, Equatable {
    var email, orgId, orgName: String?
    /// "Team", "Max" or "Pro".
    var plan: String?

    /// One login: an email in one organization.
    var key: String? { email.map { $0.lowercased() + "|" + (orgId ?? "") } }
}

/// One Claude Code config folder in ~/.claude-accounts. `configDir` is passed verbatim as CLAUDE_CONFIG_DIR,
/// because Claude Code keys its Keychain item on that exact string.
struct Account: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var configDir: String
    var identity: Identity?

    /// The name `cl` takes.
    var folder: String { (configDir as NSString).lastPathComponent }
}

/// Percent used of one limit, and when it resets.
struct Limit: Equatable {
    var percent = 0.0
    var resetsAt: Date?
}

/// The limits of one account when Claude Code fetched them.
struct Usage: Equatable {
    var asOf: Date
    var limits: [LimitKind: Limit]
    /// The part of the weekly limit that Fable may use, in percent.
    var fableShare = 100.0

    /// The limit at `now`: unused once its reset time has passed.
    func limit(_ kind: LimitKind, at now: Date) -> Limit {
        let limit = limits[kind] ?? Limit()
        return limit.resetsAt.map { $0 <= now } == true ? Limit() : limit
    }
}

/// True when two reset times name the same window. Reported times vary by seconds.
func isSameWindow(_ a: Date?, _ b: Date?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return abs(a.timeIntervalSince(b)) < 120
}

/// An unused limit reset that Anthropic granted to an account. `/limit-reset` spends it.
struct LimitReset: Codable, Equatable {
    enum Kind: String, Codable { case full, fable, session, other }

    var kind: Kind
    /// Anthropic's text, e.g. "One full limit reset (December 2026)".
    var label: String?
    var left: Int
    var startsAt, endsAt: Date?

    var title: String {
        switch kind {
        case .session: "5-hour reset"
        case .other: "Limit reset"
        default: kind.rawValue.capitalized + " reset"
        }
    }

    func clears(_ limit: LimitKind) -> Bool {
        switch kind {
        case .full: true
        case .fable: limit != .week
        case .session: limit == .fiveHours
        case .other: false
        }
    }
}

/// The limit resets of one account at one time.
struct ResetReading: Codable, Equatable {
    var asOf: Date
    var resets: [LimitReset]

    /// The resets that can be spent at `now`, first to expire first.
    func usable(at now: Date) -> [LimitReset] {
        resets.filter { $0.left > 0 && $0.startsAt ?? .distantPast <= now && $0.endsAt ?? .distantFuture > now }
            .sorted { $0.endsAt ?? .distantFuture < $1.endsAt ?? .distantFuture }
    }
}

/// state.json: the accounts in the user's order. Unknown keys are ignored.
struct AppState: Codable, Equatable {
    var accounts: [Account] = []
}

enum JSONFile {
    /// Nil when the file is missing. A file that fails to decode is renamed to <name>.bad.
    static func load<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let value = try? JSONDecoder().decode(T.self, from: data) { return value }
        let bad = url.appendingPathExtension("bad")
        try? FileManager.default.removeItem(at: bad)
        try? FileManager.default.moveItem(at: url, to: bad)
        return nil
    }

    static func save(_ value: some Encodable, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(value).write(to: url, options: .atomic)
    }
}
