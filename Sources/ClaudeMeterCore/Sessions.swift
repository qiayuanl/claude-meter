import Foundation

/// A Claude Code session, from `<folder>/sessions/<pid>.json`.
public struct LiveSession: Sendable, Equatable {
    public var pid: Int32
    /// Names the transcript `<projects>/<cwd folder>/<sessionId>.jsonl`.
    public var sessionId: String?
    public var cwd: String?
    /// Milliseconds since 1970.
    public var updatedAt: Double
    /// Milliseconds since 1970.
    public var startedAt: Double?
    /// The session title, once Claude Code has one.
    public var name: String?
    /// "busy", "idle" or another Claude Code state.
    public var status: String?

    public init(pid: Int32, sessionId: String? = nil, cwd: String? = nil, updatedAt: Double, startedAt: Double? = nil,
                name: String? = nil, status: String? = nil) {
        (self.pid, self.sessionId, self.cwd, self.updatedAt, self.startedAt) = (pid, sessionId, cwd, updatedAt, startedAt)
        (self.name, self.status) = (name, status)
    }
}

/// The login a session uses.
public enum SessionOwner: Sendable, Hashable {
    case account(UUID)
    /// ~/.claude while its account is not known.
    case home
    /// A config folder that is not a tracked account: an untracked folder in ~/.claude-accounts, or a
    /// CLAUDE_CONFIG_DIR spelled differently from every account (Claude Code then uses a separate login).
    case folder(String)
    /// A sessions folder that several config folders share, and an environment that cannot be read.
    case unknown
}

public struct AttributedSession: Sendable, Equatable {
    public var session: LiveSession
    public var owner: SessionOwner
    /// The config folder the session runs in; its transcripts are in `<folder>/projects`.
    public var folder: String

    public init(session: LiveSession, owner: SessionOwner, folder: String = Account.home.configDir) {
        (self.session, self.owner, self.folder) = (session, owner, folder)
    }

    public var accountID: UUID? { if case .account(let id) = owner { id } else { nil } }
}

/// Finds the live Claude Code sessions and the account of each.
public enum SessionDetector {
    /// Reads every `<pid>.json` file in `dir`. Other files (such as `<pid>.<hash>.key`) are never opened.
    static func read(dir: String) -> [LiveSession] {
        struct File: Decodable {
            var sessionId: String?, cwd: String?, updatedAt: Double?, startedAt: Double?, name: String?, status: String?
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasSuffix(".json"), let pid = Int32(name.dropLast(5)),
                  let data = FileManager.default.contents(atPath: dir + "/" + name),
                  let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
            return LiveSession(pid: pid, sessionId: file.sessionId, cwd: file.cwd, updatedAt: file.updatedAt ?? file.startedAt ?? 0,
                               startedAt: file.startedAt, name: file.name, status: file.status)
        }
    }

    /// The live sessions in the sessions folders of ~/.claude, of every account and of every folder in
    /// `root`. A sessions folder that several config folders share (by symlink) is read once.
    ///
    /// A session belongs to the CLAUDE_CONFIG_DIR its process started with: the account whose `configDir`
    /// is that exact string, else `.folder`. Without the variable it belongs to ~/.claude, which is
    /// `homeAccount` when known. When the environment cannot be read, the folder its file is in decides,
    /// unless other config folders share that sessions folder.
    ///
    /// Skipped: dead processes, sessions in or below `probeDir` (ClaudeMeter's own probes), and files whose pid now
    /// belongs to a process that started after the session.
    public static func scan(accounts: [Account], homeAccount: UUID?, home: String = Account.home.configDir,
                            root: String = Paths.accountsRoot, probeDir: String = Paths.probeDir.path,
                            configDir: (Int32) -> ConfigDirLookup = ProcessEnv.configDir,
                            startTime: (Int32) -> Date? = ProcessEnv.startTime,
                            isAlive: (Int32) -> Bool = isAlive) -> [AttributedSession] {
        var folders = [home] + accounts.map(\.configDir)
        let others = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
            .filter { !$0.hasPrefix(".") }.map { root + "/" + $0 }
        folders += others.filter { folder in !folders.contains { standardized($0) == standardized(folder) } }

        func owner(of folder: String) -> SessionOwner {
            if folder == home { return homeAccount.map { .account($0) } ?? .home }
            return accounts.first { $0.configDir == folder }.map { .account($0.id) } ?? .folder(folder)
        }
        var sharers: [String: [String]] = [:]
        var dirs: [String] = []
        for folder in folders {
            let real = URL(fileURLWithPath: folder + "/sessions").resolvingSymlinksInPath().path
            if sharers[real] == nil { dirs.append(real) }
            sharers[real, default: []].append(folder)
        }

        let probe = standardized(probeDir)
        var seen = Set<Int32>()
        return dirs.flatMap { dir in
            read(dir: dir).compactMap { session -> AttributedSession? in
                guard seen.insert(session.pid).inserted, isAlive(session.pid),
                      !(session.cwd.map(standardized).map { $0 == probe || $0.hasPrefix(probe + "/") } ?? false)
                else { return nil }
                if let started = session.startedAt, let start = startTime(session.pid),
                   start.timeIntervalSince1970 > started / 1000 + 60 { return nil }
                switch configDir(session.pid) {
                case .set(let dir):
                    let account = accounts.first { $0.configDir == dir }
                    return AttributedSession(session: session, owner: account.map { .account($0.id) } ?? .folder(dir),
                                             folder: dir)
                case .unset:
                    return AttributedSession(session: session, owner: owner(of: home), folder: home)
                case .unreadable:
                    let sharing = sharers[dir] ?? []
                    return AttributedSession(session: session, owner: sharing.count == 1 ? owner(of: sharing[0]) : .unknown,
                                             folder: sharing.count == 1 ? sharing[0] : home)
                }
            }
        }
    }

    static func standardized(_ path: String) -> String { (path as NSString).standardizingPath }

    /// The account ~/.claude is signed in to: `matched` while it exists, else the account whose
    /// identity key is `profileKey`, from the profile in ~/.claude.json.
    public static func homeAccount(matched: UUID?, profileKey: String?, in accounts: [Account]) -> UUID? {
        accounts.first { $0.id == matched }?.id
            ?? profileKey.flatMap { key in accounts.first { $0.identity?.key == key }?.id }
    }

    /// True unless the process is gone. EPERM means it exists but belongs to another user.
    public static func isAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    /// The account of the session updated last. Without one, `last` while it exists, then the first account.
    public static func current(_ sessions: [AttributedSession], accounts: [Account], last: UUID?) -> UUID? {
        let latest = sessions.filter { $0.accountID != nil }.max { $0.session.updatedAt < $1.session.updatedAt }
        return latest?.accountID ?? accounts.first { $0.id == last }?.id ?? accounts.first?.id
    }

    /// The sessions of each account, updated last first.
    public static func byAccount(_ sessions: [AttributedSession]) -> [UUID: [LiveSession]] {
        Dictionary(grouping: sessions.filter { $0.accountID != nil }) { $0.accountID! }
            .mapValues { $0.map(\.session).sorted { $0.updatedAt > $1.updatedAt } }
    }
}
