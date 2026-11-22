import Foundation
import os

public enum Paths {
    public static let home = NSHomeDirectory()
    public static let support = URL(fileURLWithPath: home + "/Library/Application Support/ClaudeMeter")
    public static let stateFile = support.appendingPathComponent("state.json")
    public static let historyFile = support.appendingPathComponent("history.json")
    /// Working directory of every child `claude` process.
    public static let probeDir = support.appendingPathComponent("probe")
    public static let accountsRoot = home + "/.claude-accounts"
    /// The file that names the config folder `cl` without an account name opens for a session of `family`:
    /// one line, an account's `configDir`. Missing when no account is usable; removed when ClaudeMeter quits.
    public static func nextAccountFile(_ family: ModelFamily) -> URL {
        support.appendingPathComponent("next-account-" + family.rawValue)
    }
}

public struct ClaudeError: LocalizedError {
    public var errorDescription: String?
    public init(_ message: String) { errorDescription = message }
    public static let notFound = ClaudeError("Claude Code not found")
}

/// Runs the official `claude` CLI for one account. The CLI does all authentication: this code
/// never reads credentials, refreshes tokens or calls Anthropic endpoints.
public struct Claude: Sendable {
    public let path: String

    static func installDirectories(home: String) -> [String] {
        [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    /// Apps opened from Finder get a minimal PATH, so the login shell is asked once per launch.
    private static let loginShellLookup = Task {
        let output = try? await runProcess("/bin/zsh", ["-lc", "command -v claude"], env: nil, timeout: 30)
        return output?.split(whereSeparator: \.isNewline).last.map(String.init)
    }

    /// The first executable `claude` in the known install locations, else the login shell's.
    public static func locate() async -> Claude? {
        let fm = FileManager.default
        var path = installDirectories(home: Paths.home).map { $0 + "/claude" }.first(where: fm.isExecutableFile)
        if path == nil { path = await loginShellLookup.value }
        guard let path, path.hasPrefix("/"), fm.isExecutableFile(atPath: path) else { return nil }
        return Claude(path: path)
    }

    /// Every CLAUDE* variable and the API token variables removed, CLAUDE_CONFIG_DIR set to the folder
    /// (unset for ~/.claude, the CLI default), and PATH led by the folder of `claude`, so a
    /// `#!/usr/bin/env node` script finds node.
    static func environment(base: [String: String], configDir: String, claude: String,
                            home: String) -> [String: String] {
        let removed: Set = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        var env = base.filter { !$0.key.hasPrefix("CLAUDE") && !removed.contains($0.key) }
        if configDir != home + "/.claude" { env["CLAUDE_CONFIG_DIR"] = configDir }
        let claudeDir = (claude as NSString).deletingLastPathComponent
        env["PATH"] = ([claudeDir] + installDirectories(home: home) + ["/usr/bin", "/bin"]).joined(separator: ":")
        return env
    }

    /// Runs `claude -p /usage`. The snapshot's `asOf` is the time Claude Code fetched the numbers. When the
    /// report cannot be read and the account is neither signed out nor rate limited, the limits Claude Code
    /// fetched last stand in.
    public func usage(_ account: Account) async -> ProbeResult {
        let arguments = ["-p", "/usage", "--output-format", "stream-json", "--verbose",
                         "--no-session-persistence", "--strict-mcp-config"]
        do {
            let now = Date()
            var result = UsageParser.parse(try await runClaude(arguments, account), now: now)
            let config = GlobalConfig.read(account.globalConfigPath)
            if let config, result.snapshot != nil {
                if let fetched = config.usageFetchedAt { result.snapshot?.asOf = min(fetched, now) }
                config.applyAllowances(to: &result.snapshot!)
            } else if !result.signedOut, !result.rateLimited, let cached = config?.cachedSnapshot() {
                result = ProbeResult(snapshot: cached)
            }
            return result
        } catch {
            return ProbeResult(error: error.localizedDescription)
        }
    }

    /// Runs `claude auth status`, which prints JSON without secrets. Nil when signed out.
    public func identity(_ account: Account) async throws -> Identity? {
        struct Status: Decodable { var loggedIn: Bool }
        let output = try await runClaude(["auth", "status"], account)
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}") else {
            throw ClaudeError("Unexpected output from claude auth status")
        }
        let data = Data(output[start...end].utf8)
        guard try JSONDecoder().decode(Status.self, from: data).loggedIn else { return nil }
        return try JSONDecoder().decode(Identity.self, from: data)
    }

    private func runClaude(_ arguments: [String], _ account: Account) async throws -> String {
        guard AccountSetup.safeToRun(configDir: account.configDir) else {
            throw ClaudeError("Not run: its settings would delete shared conversations (cleanupPeriodDays below 36500)")
        }
        let env = Self.environment(base: ProcessInfo.processInfo.environment, configDir: account.configDir,
                                   claude: path, home: Paths.home)
        return try await Self.runProcess(path, arguments, env: env, timeout: 30)
    }

    /// Runs a process in the probe directory and returns its stdout and stderr, written to a temporary
    /// file so no pipe can block. On timeout the child gets SIGTERM, then SIGKILL 2 s later.
    static func runProcess(_ executable: String, _ arguments: [String], env: [String: String]?,
                           timeout: TimeInterval) async throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.probeDir, withIntermediateDirectories: true)
        let outURL = fm.temporaryDirectory.appendingPathComponent("claudemeter-\(UUID().uuidString).log")
        fm.createFile(atPath: outURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? fm.removeItem(at: outURL) }
        let out = try FileHandle(forWritingTo: outURL)
        defer { try? out.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let env { process.environment = env }
        process.currentDirectoryURL = Paths.probeDir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = out
        let exited = OSAllocatedUnfairLock(initialState: false)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in
                exited.withLock { $0 = true }
                continuation.resume()
            }
            do { try process.run() } catch {
                continuation.resume(throwing: error)
                return
            }
            let pid = process.processIdentifier
            for (delay, signal) in [(timeout, SIGTERM), (timeout + 2, SIGKILL)] {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    guard !exited.withLock({ $0 }) else { return }
                    timedOut.withLock { $0 = true }
                    kill(pid, signal)
                }
            }
        }
        if timedOut.withLock({ $0 }) { throw ClaudeError("Timed out waiting for claude") }
        return String(decoding: try Data(contentsOf: outURL), as: UTF8.self)
    }
}

/// Creates account folders and the Terminal script that signs one in.
public enum AccountSetup {
    /// "My Work Team" -> "my-work-team", at most 40 characters.
    static func slug(_ name: String) -> String {
        let words = name.lowercased().split { !($0.isLetter || $0.isNumber) }
        return words.isEmpty ? "account" : String(words.joined(separator: "-").prefix(40))
    }

    /// The entries of ~/.claude that every account folder links to, in this order: `settings.json` and
    /// `plugins` give every account the same settings and plugins; `sessions` lets sessions of all accounts
    /// find and message each other; `projects` holds conversations and auto-memory, so any account resumes
    /// any conversation; `CLAUDE.md` and `skills` give them the same instructions.
    static let sharedEntries = ["settings.json", "plugins", "sessions", "projects", "CLAUDE.md", "skills"]

    /// True when the settings file sets cleanupPeriodDays to at least 36500 (100 years). Every Claude Code
    /// session deletes conversations older than that (default 30 days) from its projects folder, so a folder
    /// that shares `projects` must use settings that keep them.
    public static func keepsConversations(settings path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let days = (json["cleanupPeriodDays"] as? NSNumber)?.doubleValue else { return false }
        return days >= 36500
    }

    /// True unless a Claude Code run in the folder could delete shared conversations: its projects is a link
    /// and its settings do not keep conversations (see `keepsConversations`).
    public static func safeToRun(configDir: String) -> Bool {
        let projects = configDir + "/projects"
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: projects)) != nil
        return !isLink || keepsConversations(settings: configDir + "/settings.json")
    }

    /// Creates `<root>/<slug>` with mode 0700, adding a number when taken, and links it to the entries
    /// of `shared` (see `sharedEntries`) that exist; `projects` only when the shared settings set
    /// cleanupPeriodDays to at least 36500 (`keepsConversations`). `sessions` is created in `shared` when missing. Returns its path.
    public static func createFolder(name: String, root: String = Paths.accountsRoot,
                                    shared: String = Account.home.configDir) throws -> String {
        let fm = FileManager.default
        let privateMode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: privateMode)
        var path = root + "/" + slug(name)
        var n = 1
        while fm.fileExists(atPath: path) {
            n += 1
            path = root + "/" + slug(name) + "-\(n)"
        }
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: privateMode)
        try? fm.createDirectory(atPath: shared + "/sessions", withIntermediateDirectories: true, attributes: privateMode)
        // Each link names the real location: a link through ~/.claude would make Claude Code treat a write
        // as an edit of another config folder.
        let keeps = keepsConversations(settings: shared + "/settings.json")
        for entry in sharedEntries where fm.fileExists(atPath: shared + "/" + entry) && (entry != "projects" || keeps) {
            let target = URL(fileURLWithPath: shared + "/" + entry).resolvingSymlinksInPath().path
            try fm.createSymbolicLink(atPath: path + "/" + entry, withDestinationPath: target)
        }
        return path
    }

    public static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A zsh script that runs `claude auth login` with the environment rules of `Claude.environment`.
    static func loginScript(configDir: String, claude: String) -> String {
        """
        #!/bin/zsh
        unset -m 'CLAUDE*'
        unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
        export CLAUDE_CONFIG_DIR=\(quote(configDir))
        exec \(quote(claude)) auth login --claudeai

        """
    }

    /// Writes `login-<account id>.command`; opening it runs the sign-in in Terminal.
    public static func writeLoginScript(for account: Account, claude: String) throws -> URL {
        try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        let url = Paths.support.appendingPathComponent("login-\(account.id.uuidString).command")
        let script = loginScript(configDir: account.configDir, claude: claude)
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Deletes every login script. No sign-in is in progress at launch.
    public static func removeLoginScripts() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Paths.support, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.lastPathComponent.hasPrefix("login-") && url.pathExtension == "command" {
            try? fm.removeItem(at: url)
        }
    }
}
