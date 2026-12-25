import Darwin
import Foundation

/// A live Claude Code session, from `<folder>/sessions/<pid>.json`.
struct LiveSession: Equatable, Identifiable {
    var id: String
    var pid: Int32
    var cwd: String
    var name: String?
    var isBusy: Bool
    /// The CLAUDE_CONFIG_DIR its process started with, or ~/.claude.
    var configDir: String

    var title: String { name ?? (cwd as NSString).lastPathComponent }

    private struct File: Decodable {
        var sessionId: String, cwd: String, startedAt: Double?, name: String?, status: String?
    }

    /// The sessions in the sessions folders of `configDirs`; a folder that several share by symlink is read once. Only
    /// `<pid>.json` files are opened, never `<pid>.<hash>.key`. Skipped: dead processes, files whose pid now belongs
    /// to a later process, and ClaudeMeter's own sessions.
    static func scan(_ configDirs: [String], process: (Int32) -> ProcessFacts? = ProcessFacts.read) -> [LiveSession] {
        let files = FileManager.default
        let folders = Set(configDirs.map { URL(filePath: $0 + "/sessions").resolvingSymlinksInPath().path })
        return folders.sorted().flatMap { folder in
            ((try? files.contentsOfDirectory(atPath: folder)) ?? []).compactMap { name -> LiveSession? in
                guard name.hasSuffix(".json"), let pid = Int32(name.dropLast(5)),
                      let data = files.contents(atPath: folder + "/" + name),
                      let file = try? JSONDecoder().decode(File.self, from: data),
                      file.name != Claude.resetSessionName, !file.cwd.hasPrefix(Paths.probe.path),
                      let facts = process(pid),
                      facts.startedAt.timeIntervalSince1970 < (file.startedAt ?? .infinity) / 1000 + 60
                else { return nil }
                return LiveSession(id: file.sessionId, pid: pid, cwd: file.cwd, name: file.name,
                                   isBusy: file.status == "busy", configDir: facts.configDir ?? "Unknown folder")
            }
        }
    }

    /// The command that continues this session on another account.
    func resumeCommand(on account: Account) -> String {
        let words = [cwd, account.folder, id].map(AccountFolder.quote)
        return "cd \(words[0]) && cl \(words[1]) --resume \(words[2])"
    }
}

/// Facts about another process of the same user, through sysctl.
struct ProcessFacts: Equatable {
    var startedAt: Date
    /// CLAUDE_CONFIG_DIR, or ~/.claude without it. Nil when the environment cannot be read.
    var configDir: String?

    /// Nil when the process is gone.
    static func read(pid: Int32) -> ProcessFacts? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        var facts = ProcessFacts(startedAt: Date(timeIntervalSince1970: Double(info.kp_proc.p_un.__p_starttime.tv_sec)))
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return facts }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return facts }
        facts.configDir = configDir(processArguments: bytes.prefix(size))
        return facts
    }

    /// No variable but CLAUDE_CONFIG_DIR leaves this function. The layout is argc (Int32), the executable path, NUL
    /// padding, argc arguments, then the environment up to an empty string. Every string ends with NUL.
    static func configDir(processArguments bytes: ArraySlice<UInt8>) -> String? {
        guard bytes.count > 4 else { return nil }
        let argc = Int(Array(bytes.prefix(4)).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let afterPath = bytes.dropFirst(4).drop { $0 != 0 }.drop { $0 == 0 }
        guard argc >= 0 else { return nil }
        let strings = afterPath.split(separator: 0, omittingEmptySubsequences: false).dropFirst(argc)
        let environment = strings.prefix { !$0.isEmpty }
        guard !environment.isEmpty else { return nil }
        let key = Array("CLAUDE_CONFIG_DIR=".utf8)
        let value = environment.first { $0.starts(with: key) }?.dropFirst(key.count)
        return value.map { String(decoding: $0, as: UTF8.self) } ?? Paths.shared
    }
}

/// What the end of a session's transcript says about it.
struct TranscriptFacts: Equatable, Sendable {
    /// The organization that owns the session, lowercased. Claude Code stops a session that is resumed on an account
    /// of another organization.
    var organization: String?
    var family = ModelFamily.opus
    var readAt = Date()

    /// Finds `<configDir>/projects/*/<id>.jsonl` and searches its last 64 MB.
    static func read(_ session: LiveSession) -> TranscriptFacts {
        let projects = URL(filePath: session.configDir + "/projects").resolvingSymlinksInPath()
        let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)
        let transcript = folders?.lazy.map { $0.appending(path: session.id + ".jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        guard let transcript, let data = try? Data(contentsOf: transcript, options: .alwaysMapped) else {
            return TranscriptFacts()
        }
        return find(in: data.suffix(64 << 20))
    }

    /// The last `session-owner` record and the model of the last reply. Decodes nothing else. The unescaped keys
    /// cannot be part of message text.
    static func find(in data: Data) -> TranscriptFacts {
        /// The text between `key` and the next quote.
        func value(after key: String, from start: Data.Index, options: Data.SearchOptions = []) -> String? {
            data.range(of: Data(key.utf8), options: options, in: start..<data.endIndex).map { found in
                String(decoding: data[found.upperBound...].prefix { $0 != UInt8(ascii: "\"") }, as: UTF8.self)
            }
        }
        let owner = data.range(of: Data(#"{"type":"session-owner""#.utf8), options: .backwards)
        let model = value(after: #""message":{"model":"claude-"#, from: data.startIndex, options: .backwards)
        return TranscriptFacts(
            organization: owner.flatMap { value(after: #""organizationUuid":""#, from: $0.lowerBound) }?.lowercased(),
            family: model?.contains("fable") == true ? .fable : .opus)
    }
}
