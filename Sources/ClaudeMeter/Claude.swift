import Foundation

struct ClaudeError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Runs the official `claude` CLI for one account folder. The CLI does all authentication: this code never reads
/// credentials, refreshes tokens or calls Anthropic endpoints.
struct Claude {
    let path: String
    private static let installDirs = [Paths.home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]

    /// The `claude` in a known install folder, else the login shell's: apps opened from Finder get a minimal PATH.
    static func locate() async throws -> Claude {
        let known = installDirs.map { $0 + "/claude" }.first(where: FileManager.default.isExecutableFile)
        if let known { return Claude(path: known) }
        let output = try await run("/bin/zsh", ["-lc", "command -v claude"], env: nil)
        guard let path = output.split(whereSeparator: \.isNewline).last, path.hasPrefix("/") else {
            throw ClaudeError("Claude Code not found")
        }
        return Claude(path: String(path))
    }

    /// Every CLAUDE* variable and the API token variables removed, CLAUDE_CONFIG_DIR set, and PATH led by the folder
    /// of `claude`, so a `#!/usr/bin/env node` script finds node.
    static func environment(base: [String: String], configDir: String, claude: String) -> [String: String] {
        let tokens = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        var env = base.filter { !$0.key.hasPrefix("CLAUDE") && !tokens.contains($0.key) }
        env["CLAUDE_CONFIG_DIR"] = configDir
        let dirs = [(claude as NSString).deletingLastPathComponent] + installDirs + ["/usr/bin", "/bin"]
        env["PATH"] = dirs.joined(separator: ":")
        return env
    }

    private func environment(_ configDir: String, workingIn folder: URL) throws -> [String: String] {
        guard AccountFolder.keepsConversations(configDir, workingIn: folder.path) else {
            throw ClaudeError("Not checked: cleanupPeriodDays below 36500 would delete shared conversations")
        }
        return Self.environment(base: ProcessInfo.processInfo.environment, configDir: configDir, claude: path)
    }

    /// Makes Claude Code fetch the usage numbers into the folder's `.claude.json`. Returns what it answered.
    func fetchUsage(_ configDir: String) async throws -> String {
        let arguments = ["-p", "/usage", "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                         "--strict-mcp-config"]
        let env = try environment(configDir, workingIn: Paths.probe)
        return Self.answer(try await Self.run(path, arguments, env: env))
    }

    /// The result text of the last JSON line that has one, else the raw output.
    static func answer(_ output: String) -> String {
        struct Line: Decodable { var result: String? }
        let results = output.split(whereSeparator: \.isNewline)
            .compactMap { try? JSONDecoder().decode(Line.self, from: Data($0.utf8)).result }
        return (results.last ?? output).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The name of the hidden session that `fetchResets` runs. The session list skips it.
    static let resetSessionName = "ClaudeMeter limit resets"
    static let resetCommand = """
        claude --strict-mcp-config --no-chrome --name {\(resetSessionName)} \
        --settings {{"disableAllHooks":true,"disableRemoteControl":true}}
        """
    /// Runs CLAUDEMETER_COMMAND on a terminal of 24 x 80 characters. 2 s after the first output it forgets the
    /// screen and types `/usage`. Return follows only when Claude Code's command list then shows that command, so no
    /// dialog can take the key press as its answer. Ends the command 5 s after Return, by force 5 s later.
    static let resetScript = """
        set timeout 2
        set stty_init "rows 24 cols 80"
        log_user 0
        eval spawn -noecho $env(CLAUDEMETER_COMMAND)
        expect -timeout 20 -re ".+"
        expect eof
        expect *
        send "/usage"
        expect -timeout 5 "Show session cost" {
            send "\\r"
            expect -timeout 5 eof
        }
        catch { exec kill [exp_pid] }
        expect -timeout 5 eof
        catch { exec kill -KILL [exp_pid] }
        """

    /// Opens the `/usage` screen in a hidden terminal, because only that screen fetches the limit resets into
    /// `.claude.json`. Sends no prompt to a model. Hooks and Remote Control are off, so the session has no effect
    /// outside the app. `folder` must be one that the user trusted in this account.
    func fetchResets(_ configDir: String, in folder: String) async throws {
        let folder = URL(filePath: folder)
        var env = try environment(configDir, workingIn: folder)
        env["TERM"] = "xterm-256color"
        env["CLAUDE_CODE_SKIP_PROMPT_HISTORY"] = "1"
        env["CLAUDEMETER_COMMAND"] = Self.resetCommand
        _ = try await Self.run("/usr/bin/expect", ["-c", Self.resetScript], env: env, folder: folder, timeout: 45)
    }

    /// Runs a process and returns its stdout and stderr, written to a temporary file so no pipe can block. On timeout
    /// the child gets SIGTERM, then SIGKILL 2 s later.
    static func run(_ executable: String, _ arguments: [String], env: [String: String]?, folder: URL = Paths.probe,
                    timeout: Double = 30) async throws -> String {
        let files = FileManager.default
        try files.createDirectory(at: Paths.probe, withIntermediateDirectories: true)
        let outputFile = files.temporaryDirectory.appending(path: "claudemeter-\(UUID().uuidString).log")
        files.createFile(atPath: outputFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? files.removeItem(at: outputFile) }
        let output = try FileHandle(forWritingTo: outputFile)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        if let env { process.environment = env }
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let start = Date()
        let killer = Task {
            try await Task.sleep(for: .seconds(timeout))
            process.terminate()
            try await Task.sleep(for: .seconds(2))
            kill(process.processIdentifier, SIGKILL)
        }
        defer { killer.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
        // A child can handle SIGTERM and exit normally, so its exit status does not show a timeout.
        if Date().timeIntervalSince(start) >= timeout { throw ClaudeError("Timed out waiting for claude") }
        return String(decoding: try Data(contentsOf: outputFile), as: UTF8.self)
    }
}
