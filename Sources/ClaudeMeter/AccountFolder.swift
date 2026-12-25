import Foundation

/// Creates account folders that share ~/.claude, signs them in, and guards the shared conversations.
enum AccountFolder {
    /// What every account folder links to in ~/.claude: settings with the status line, and plugins; live sessions, so
    /// they can message each other; instructions and skills.
    static let sharedEntries = ["settings.json", "plugins", "sessions", "CLAUDE.md", "skills"]
    /// Conversations with their memory, and rewind checkpoints. Claude Code deletes old ones from these.
    static let conversationEntries = ["projects", "file-history"]
    /// 100 years.
    static let minimumCleanupDays = 36500.0

    /// False when a Claude Code run in `folder` could delete shared conversations: every run deletes conversations
    /// older than cleanupPeriodDays (default 30). So a config folder that links to the shared ones needs a value of
    /// at least 36500 in its settings, and no project settings from `folder` up to / may set less.
    static func keepsConversations(_ configDir: String, workingIn folder: String) -> Bool {
        let shares = conversationEntries.contains {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: configDir + "/" + $0)) != nil
        }
        guard shares else { return true }
        guard cleanupDays(configDir + "/settings.json") ?? 30 >= minimumCleanupDays else { return false }
        var path = folder as NSString
        while true {
            for name in ["settings.json", "settings.local.json"] {
                let days = cleanupDays(path.appendingPathComponent(".claude/" + name)) ?? .infinity
                if days < minimumCleanupDays { return false }
            }
            if path.length <= 1 { return true }
            path = path.deletingLastPathComponent as NSString
        }
    }

    /// cleanupPeriodDays of a settings file: nil when the file or the key is missing, 0 when it is no number.
    private static func cleanupDays(_ settings: String) -> Double? {
        guard let data = FileManager.default.contents(atPath: settings),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let days = json["cleanupPeriodDays"] else { return nil }
        return (days as? NSNumber)?.doubleValue ?? 0
    }

    /// "My Work Team" -> "my-work-team".
    static func slug(_ name: String) -> String {
        name.lowercased().split { !($0.isLetter || $0.isNumber) }.joined(separator: "-")
    }

    /// Creates `<root>/<slug>` with mode 0700 and links the shared entries that exist; the conversations only when the
    /// shared settings keep them. Fails when the folder exists. Returns its path.
    static func create(name: String, root: String = Paths.accounts, shared: String = Paths.shared) throws -> String {
        let files = FileManager.default, folder = root + "/" + slug(name)
        guard !slug(name).isEmpty else { throw ClaudeError("Use letters or digits in the name.") }
        guard !files.fileExists(atPath: folder) else { throw ClaudeError("The folder \(folder) exists already.") }
        for path in [folder, shared + "/sessions"] {
            try files.createDirectory(atPath: path, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        let keeps = cleanupDays(shared + "/settings.json") ?? 30 >= minimumCleanupDays
        for entry in sharedEntries + (keeps ? conversationEntries : [])
        where files.fileExists(atPath: shared + "/" + entry) {
            // The real location: Claude Code asks before each write that leads through another config folder.
            let target = URL(filePath: shared + "/" + entry).resolvingSymlinksInPath().path
            try files.createSymbolicLink(atPath: folder + "/" + entry, withDestinationPath: target)
        }
        return folder
    }

    /// Writes a script that runs `claude auth login` for the account, with the rules of `Claude.environment`. Opening
    /// it runs it in Terminal.
    static func writeLoginScript(_ configDir: String, claude: String, in folder: URL = Paths.support) throws -> URL {
        let url = folder.appending(path: "login-\((configDir as NSString).lastPathComponent).command")
        let script = """
            #!/bin/zsh
            unset -m 'CLAUDE*'
            unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
            export CLAUDE_CONFIG_DIR=\(quote(configDir))
            exec \(quote(claude)) auth login --claudeai

            """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// `s` as one shell word.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
