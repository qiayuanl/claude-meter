import AppKit
import Observation

/// The state every view reads, and the only place that runs `claude`: one child at a time.
@MainActor @Observable
final class AppModel {
    /// What is known about an account besides `Account`. In memory only.
    struct Status {
        /// The numbers of the last 16 minutes, or the last older ones. Oldest first.
        var samples: [Usage] = []
        /// Why the last run brought no new numbers.
        var problem: String?
        var isSignedOut = false
        /// The profile before the run that found nobody signed in. A sign-in changes it.
        var signedOutProfile: ClaudeConfig.Profile?
        /// When the login changed. Numbers from before belong to the old login.
        var loginChangedAt = Date.distantPast
        /// When the last run started, also one that failed.
        var askedAt = Date.distantPast
        /// Anthropic limits usage requests: none before this time.
        var pausedUntil = Date.distantPast
        var nextResetCheck = Date.distantPast
    }

    private(set) var accounts: [Account] {
        didSet { if isLive, accounts != oldValue { JSONFile.save(AppState(accounts: accounts), to: Paths.stateFile) } }
    }
    private(set) var history: UsageHistory
    private(set) var status: [UUID: Status] = [:]
    private(set) var sessions: [LiveSession] = []
    /// Every account that is signed in and has numbers, however old. Of several with one login only the first.
    private(set) var standings: [Standing] = []
    /// At launch and after sleep, until every account with old numbers was asked. The last advice stays that long.
    private(set) var isWaiting = true
    private(set) var next: [ModelFamily: UUID] = [:]
    /// By session id.
    private(set) var hints: [String: Hint] = [:]
    /// Nil without numbers.
    private(set) var pool: Pool?
    /// Nil until the first count since launch has finished.
    private(set) var costs: CostLedger?
    private(set) var now = Date()
    /// The user asked for new numbers and the round still runs.
    private(set) var isRefreshing = false

    /// The login of ~/.claude, for sessions of plain `claude`.
    private var homeKey: String?
    private var facts: [String: TranscriptFacts] = [:]
    @ObservationIgnored private var isProbing = false
    @ObservationIgnored private var lastRound = Date.distantPast
    /// False with fixed data: no files, no `claude`.
    @ObservationIgnored private let isLive: Bool

    init() {
        isLive = true
        accounts = (JSONFile.load(Paths.stateFile) ?? AppState()).accounts
        history = JSONFile.load(Paths.historyFile) ?? UsageHistory()
        syncFolders()
        accounts.forEach(readConfig)
        Task {
            while true {
                poll()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        Task { await countCosts() }
    }

    /// Fixed data, for tests and the README images.
    init(accounts: [Account], status: [UUID: Status], history: UsageHistory, sessions: [LiveSession],
         facts: [String: TranscriptFacts], costs: CostLedger? = nil, now: Date) {
        isLive = false
        self.accounts = accounts
        self.status = status
        self.history = history
        self.sessions = sessions
        self.facts = facts
        self.costs = costs
        self.now = now
        advise()
    }

    // MARK: Lookups

    func account(_ id: UUID?) -> Account? { accounts.first { $0.id == id } }

    /// A session belongs to the account whose folder is exactly its CLAUDE_CONFIG_DIR; a session in ~/.claude to the
    /// account with the same login.
    func sessions(of account: Account) -> [LiveSession] {
        sessions.filter { $0.configDir == account.configDir || $0.configDir == Paths.shared && account.id == home?.id }
    }

    /// Sessions of no account, by config folder.
    var otherSessions: [(folder: String, sessions: [LiveSession])] {
        let known = accounts.map(\.configDir) + (home == nil ? [] : [Paths.shared])
        return Dictionary(grouping: sessions.filter { !known.contains($0.configDir) }, by: \.configDir)
            .sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// The first account with the login of ~/.claude.
    private var home: Account? { homeKey.flatMap { key in accounts.first { $0.identity?.key == key } } }

    /// An earlier account with the same login: both have the same limits.
    func twin(of account: Account) -> Account? {
        guard let key = account.identity?.key else { return nil }
        return accounts.prefix { $0.id != account.id }.first { $0.identity?.key == key }
    }

    func resets(of account: Account) -> ResetReading? { account.identity?.key.flatMap { history.resets?[$0] } }

    /// Accounts with live sessions, then those with the most room, then those without fresh numbers. Ties keep the
    /// user's order.
    var popoverAccounts: [Account] {
        func rank(_ account: Account) -> Double {
            if !sessions(of: account).isEmpty { return -1 }
            guard let s = standings.first(where: { $0.id == account.id && $0.isFresh }) else { return 101 }
            return max(s.limit(.fiveHours).percent, s.limit(.week).percent)
        }
        return accounts.sorted { rank($0) < rank($1) }
    }

    // MARK: Reading

    /// Every 5 s: folders, finished sign-ins, sessions, advice. Every 5 min: a round of usage runs.
    private func poll() {
        now = Date()
        syncFolders()
        // A folder that appeared while the app runs.
        if accounts.contains(where: { status[$0.id] == nil }) { lastRound = .distantPast }
        sessions = LiveSession.scan([Paths.shared] + accounts.map(\.configDir)).sorted { $0.pid < $1.pid }
        for (id, status) in status where status.isSignedOut {
            guard let account = account(id),
                  ClaudeConfig.read(account.configDir)?.oauthAccount != status.signedOutProfile else { continue }
            self.status[id]?.isSignedOut = false
            self.status[id]?.askedAt = .distantPast
            lastRound = .distantPast
        }
        advise()
        if now.timeIntervalSince(lastRound) >= 300 { startRound() }
    }

    /// Every folder in ~/.claude-accounts is an account, except `<account>.lock`: Claude Code's lock, there for a
    /// moment. An account whose folder is gone is forgotten.
    private func syncFolders() {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: Paths.accounts) else { return }
        let folders = names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }.sorted()
            .map { Paths.accounts + "/" + $0 }
            .filter { (try? files.contentsOfDirectory(atPath: $0)) != nil }
        let known = accounts.filter { folders.contains($0.configDir) }
        let new = folders.filter { folder in !known.contains { $0.configDir == folder } }
        accounts = known + new.map { Account(name: ($0 as NSString).lastPathComponent, configDir: $0) }
    }

    /// Takes the login, numbers and limit resets that Claude Code stored last.
    private func readConfig(_ account: Account) {
        guard let config = ClaudeConfig.read(account.configDir), let identity = config.identity, let key = identity.key,
              let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        var status = status[account.id] ?? Status()
        if let old = accounts[i].identity?.key, old != key { status = Status(loginChangedAt: Date()) }
        accounts[i].identity = identity
        let old = status.samples.last
        if let usage = config.usage, usage.asOf > old?.asOf ?? status.loginChangedAt {
            status.samples = status.samples.filter { usage.asOf.timeIntervalSince($0.asOf) <= 960 } + [usage]
            status.problem = nil
            history.book(usage, key: key)
            // A percent that falls inside its window shows that a limit reset was spent: check the resets again.
            let wasReset = LimitKind.allCases.contains { kind in
                guard let before = old?.limits[kind], let after = usage.limits[kind] else { return false }
                return isSameWindow(before.resetsAt, after.resetsAt) && before.percent - after.percent >= 3
            }
            if wasReset { history.resets?[key] = nil }
        }
        if let resets = config.resets, resets.asOf > status.loginChangedAt {
            history.resets = (history.resets ?? [:]).merging([key: resets]) { $1 }
        }
        self.status[account.id] = status
        JSONFile.save(history, to: Paths.historyFile)
    }

    /// Counts the new replies every 5 min, in the background. Without costs.json it reads every transcript, which takes
    /// minutes.
    private func countCosts() async {
        while true {
            let old = costs, folders = [Paths.shared] + accounts.map(\.configDir)
            costs = await Task.detached {
                var ledger = old ?? JSONFile.load(Paths.costsFile) ?? CostLedger()
                ledger.scan(folders)
                JSONFile.save(ledger, to: Paths.costsFile)
                return ledger
            }.value
            try? await Task.sleep(for: .seconds(300))
        }
    }

    // MARK: Running claude

    /// Fetches the numbers of every account that are more than 2 minutes old, so at most 30 times an hour.
    func refresh() {
        isRefreshing = true
        startRound()
    }

    private func startRound() {
        guard isLive, !isProbing else { return }
        isProbing = true
        lastRound = Date()
        homeKey = ClaudeConfig.read(Paths.shared)?.identity?.key
        Task {
            // Accounts without numbers first, then the oldest numbers.
            let times = status.compactMapValues { $0.samples.last?.asOf }
            // A run for a folder that is gone would create it again.
            for account in accounts.sorted(by: { times[$0.id] ?? .distantPast < times[$1.id] ?? .distantPast })
            where FileManager.default.fileExists(atPath: account.configDir) {
                readConfig(account)
                await probe(account)
                readConfig(account)
                advise()
            }
            isProbing = false
            isRefreshing = false
        }
    }

    /// Makes Claude Code fetch new numbers, unless its last ones are recent or another folder with the same login gets
    /// them. A check of the limit resets brings the numbers too. Success means that Claude Code stored numbers fetched
    /// after the start.
    private func probe(_ account: Account) async {
        let start = Date()
        var status = status[account.id] ?? Status()
        let last = max(status.askedAt, status.samples.last?.asOf ?? .distantPast)
        guard twin(of: account) == nil, status.pausedUntil <= start,
              start.timeIntervalSince(last) > (isRefreshing ? 120 : 240) else { return }
        status.askedAt = start
        do {
            let claude = try await Claude.locate()
            // Every 6 hours, and when the last run brought no new numbers. At most every 30 minutes.
            let checkedAt = resets(of: account)?.asOf ?? .distantPast
            if start >= status.nextResetCheck, status.problem != nil || start >= checkedAt + 6 * 3600 {
                status.nextResetCheck = start + 1800
                let folder = ClaudeConfig.read(account.configDir)?.trustedFolder {
                    FileManager.default.fileExists(atPath: $0)
                        && AccountFolder.keepsConversations(account.configDir, workingIn: $0)
                }
                if let folder { try await claude.fetchResets(account.configDir, in: folder) }
            }
            func hasNewNumbers() -> Bool {
                ClaudeConfig.read(account.configDir)?.usage?.asOf ?? .distantPast >= start
            }
            // Before the run: the user can finish the sign-in while it runs.
            status.signedOutProfile = ClaudeConfig.read(account.configDir)?.oauthAccount
            let answer = hasNewNumbers() ? "" : try await claude.fetchUsage(account.configDir)
            let failed = !hasNewNumbers(), text = failed ? answer.lowercased() : ""
            status.isSignedOut = text.contains("not logged in") || text.contains("/login")
            if text.contains("rate limit") { status.pausedUntil = Date() + 900 }
            status.problem = failed ? "Claude Code gave no new numbers: " + answer.prefix(120) : nil
        } catch {
            status.problem = error.localizedDescription
        }
        self.status[account.id] = status
    }

    // MARK: Advice

    private func advise() {
        standings = accounts.compactMap { account in
            guard let status = status[account.id], !status.isSignedOut, !status.samples.isEmpty,
                  twin(of: account) == nil else { return nil }
            return Standing(id: account.id, organization: account.identity?.orgId?.lowercased(),
                            samples: status.samples, sessions: sessions(of: account).count,
                            resets: resets(of: account)?.usable(at: now) ?? [], now: now)
        }
        pool = Pool(standings, pace: history.pace(at: now), now: now)
        let fresh = standings.filter(\.isFresh)
        isWaiting = fresh.isEmpty || standings.contains { s in
            !s.isFresh && now.timeIntervalSince(status[s.id]?.askedAt ?? now) > 1800
        }
        let atRisk = fresh.filter { s in LimitKind.allCases.contains { s.fillsIn($0) != nil } }
        let affected = atRisk.compactMap { account($0.id) }.flatMap { account in
            sessions(of: account).map { (session: $0, account: account.id) }
        }
        affected.forEach { readFacts($0.session) }
        hints = isWaiting ? [:] : Advisor.hints(affected.map { ($0.session.id, $0.account) }, facts: facts, in: fresh)
        guard !isWaiting else { return }
        for family in ModelFamily.allCases {
            next[family] = Advisor.next(family, in: fresh)
            if isLive { writeNext(family) }
        }
    }

    /// Reads the end of the session's transcript in the background, at most every 5 minutes.
    private func readFacts(_ session: LiveSession) {
        guard isLive, now.timeIntervalSince(facts[session.id]?.readAt ?? .distantPast) >= 300 else { return }
        Task { facts[session.id] = await Task.detached { TranscriptFacts.read(session) }.value }
    }

    /// Keeps the file that `cl` reads equal to the advice: the account's folder, or no file when none has room.
    private func writeNext(_ family: ModelFamily) {
        let file = Paths.support.appending(path: "next-account-" + family.rawValue)
        let text = account(next[family]).map { $0.configDir + "\n" }
        if text == (try? String(contentsOf: file, encoding: .utf8)) { return }
        if let text {
            try? text.write(to: file, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Actions

    func addAccount() {
        guard let name = ask("Add Account", "Terminal opens for the sign-in.", button: "Sign In…") else { return }
        do {
            let account = Account(name: name, configDir: try AccountFolder.create(name: name))
            accounts.append(account)
            status[account.id] = Status(isSignedOut: true)
            signIn(account)
        } catch { show(error) }
    }

    /// Opens Terminal with `claude auth login` for the account.
    func signIn(_ account: Account) {
        Task {
            do {
                let claude = try await Claude.locate()
                let script = try AccountFolder.writeLoginScript(account.configDir, claude: claude.path)
                guard NSWorkspace.shared.open(script) else { throw ClaudeError("Could not open Terminal.") }
            } catch { show(error) }
        }
    }

    func rename(_ account: Account) {
        guard let name = ask("Rename Account", "The folder keeps its name.", button: "Rename", text: account.name),
              let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[i].name = name
    }

    func moveToTop(_ account: Account) {
        accounts = accounts.filter { $0.id == account.id } + accounts.filter { $0.id != account.id }
    }

    func show(_ error: Error) {
        NSApp.activate()
        NSAlert(error: error).runModal()
    }

    /// Asks for one line of text. Nil when cancelled or empty.
    private func ask(_ title: String, _ detail: String, button: String, text: String = "") -> String? {
        let alert = NSAlert(), field = NSTextField(string: text)
        alert.messageText = title
        alert.informativeText = detail
        field.frame.size.width = 230
        field.placeholderString = "Name, for example Work"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
