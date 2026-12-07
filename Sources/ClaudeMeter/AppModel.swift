import AppKit
import ClaudeMeterCore
import Observation

/// App state and the serial queue of `claude` children. All views read this model.
/// A usage probe runs `claude -p /usage`; an identity check runs `claude auth status`.
@MainActor @Observable
final class AppModel {
    private(set) var state: AppState { didSet { try? state.save() } }
    /// Latest result per account. A result without a snapshot keeps the previous snapshot.
    private(set) var results: [UUID: ProbeResult] = [:]
    /// Accounts that get no usage probes before the given time. In memory only.
    private(set) var rateLimitedUntil: [UUID: Date] = [:]
    /// The job whose `claude` child runs.
    private(set) var running: Job?
    /// The account of the session updated last, else the last such account. Shown in the menu bar while
    /// no session is live.
    private(set) var currentID: UUID?
    /// Live Claude Code sessions with their accounts.
    private(set) var sessions: [AttributedSession] = [] { didSet { updateAdvice() } }
    /// Burn of each live session, by session id. Measured every 60 s.
    private(set) var burns: [String: Burn] = [:] { didSet { updateAdvice() } }
    /// The account for each new session, and hints to move live ones.
    private(set) var advice = Advice()
    private(set) var history: UsageHistory { didSet { try? history.save() } }
    private(set) var forecast = Forecast()
    /// Advances every 30 s so time-dependent views refresh.
    private(set) var now = Date() { didSet { updateForecast() } }
    var showAddAccount = false

    private var queue: [Job] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var waitingForSignIn: Set<UUID> = []
    @ObservationIgnored private var lastProbeAll = Date.distantPast
    /// The tracked account ~/.claude is signed in to, matched by reset times (see `probeHome`).
    @ObservationIgnored private var homeAccountID: UUID?
    /// The profile in ~/.claude.json, read when the file's modification date changes.
    @ObservationIgnored private var homeProfile: GlobalConfig.OAuthAccount?
    @ObservationIgnored private var homeConfigModified: Date?
    /// False for preview images: no files are written.
    @ObservationIgnored private var live = true
    @ObservationIgnored private var nextWritten: [ModelFamily: String?] = [:]
    @ObservationIgnored private let burnMeter = BurnMeter()
    @ObservationIgnored private var lastBurnUpdate = Date.distantPast

    /// `home` probes ~/.claude, the plain `claude` login.
    enum Job: Equatable {
        case usage(UUID), identity(UUID), home
        var id: UUID? {
            switch self {
            case .usage(let id), .identity(let id): id
            case .home: nil
            }
        }
    }

    /// At launch: identities, then usage of every account and of ~/.claude. Every 5 s: the session
    /// files, sign-in checks while the Add Account sheet is open, and a probe of all 5 min after the last one.
    init() {
        history = UsageHistory.load()
        state = AppState.load()
        AccountSetup.removeLoginScripts()
        currentID = state.lastCurrentAccountID
        // Without the app, nothing keeps the advice current: `cl` then asks for an account name.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { _ in
            ModelFamily.allCases.forEach { try? FileManager.default.removeItem(at: Paths.nextAccountFile($0)) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.waitingForSignIn.forEach { self?.enqueue(.identity($0)) } }
        }
        state.accounts.forEach { enqueue(.identity($0.id)) }
        probeAll()
        pollSessions()
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                pollSessions()
                if showAddAccount { waitingForSignIn.forEach { enqueue(.identity($0)) } }
                probeAll(atMostEvery: 300)
            }
        }
    }

    /// Fixed data for preview images: no files, timers or `claude` children.
    init(demo state: AppState, results: [UUID: ProbeResult], sessions: [AttributedSession], burns: [String: Burn],
         now: Date) {
        live = false
        history = UsageHistory()
        self.state = state
        self.results = results
        self.sessions = sessions
        self.currentID = SessionDetector.current(sessions, accounts: state.accounts, last: nil)
        self.now = now
        self.burns = burns
        updateForecast()
    }

    /// True while the account has a job queued or running.
    func isBusy(_ id: UUID) -> Bool { running?.id == id || queue.contains { $0.id == id } }

    /// The sessions of each account, updated last first.
    var inUse: [UUID: [LiveSession]] { SessionDetector.byAccount(sessions) }

    /// Sessions of no tracked account: ~/.claude while its account is unknown, other folders, unknown.
    var otherSessions: [AttributedSession] { sessions.filter { $0.accountID == nil } }

    var popoverAccounts: [Account] {
        state.accounts.popoverOrder(inUse: inUse.mapValues { $0.first?.updatedAt ?? 0 }, now: now) {
            results[$0]?.fresh(at: now)
        }
    }

    func account(_ id: UUID?) -> Account? { state.accounts.first { $0.id == id } }

    /// Another account signed in as the same email and organization.
    func duplicate(of account: Account) -> Account? {
        guard let key = account.identity?.key else { return nil }
        return state.accounts.first { $0.id != account.id && $0.identity?.key == key }
    }

    /// Queues a usage probe of every account, then of ~/.claude, unless the last round was less than
    /// `interval` ago. The account matched to ~/.claude is skipped and gets the ~/.claude result.
    func probeAll(atMostEvery interval: TimeInterval = 0) {
        guard Date().timeIntervalSince(lastProbeAll) >= interval else { return }
        lastProbeAll = Date()
        state.accounts.filter { $0.id != homeAccountID }.forEach { enqueue(.usage($0.id)) }
        enqueue(.home)
    }

    private func enqueue(_ job: Job) {
        guard !queue.contains(job) else { return }
        queue.append(job)
        guard worker == nil else { return }
        worker = Task {
            while !queue.isEmpty {
                let job = queue.removeFirst()
                running = job
                guard let claude = await Claude.locate() else {
                    job.id.map { record($0, ProbeResult(error: ClaudeError.notFound.localizedDescription)) }
                    continue
                }
                switch job {
                case .usage(let id): if let account = account(id) { await probe(account, with: claude) }
                case .identity(let id): if let account = account(id) { await checkIdentity(account, with: claude) }
                case .home: await probeHome(with: claude)
                }
            }
            running = nil
            worker = nil
        }
    }

    /// Stores a result for an existing account and books its weekly use. A result without a snapshot
    /// keeps the previous one.
    private func record(_ id: UUID, _ result: ProbeResult) {
        guard let account = account(id) else { return }
        if let snapshot = result.snapshot { history.add(snapshot, key: account.identity?.key ?? id.uuidString) }
        var result = result
        result.snapshot = result.snapshot ?? results[id]?.snapshot
        results[id] = result
        updateForecast()
    }

    private func updateForecast() {
        forecast = Forecast.make(accounts: state.accounts, results: results, history: history, now: now)
        updateAdvice()
    }

    /// Room of every account with fresh numbers, burn of every session of a tracked account.
    private func updateAdvice() {
        let size = history.sessionSize
        var rooms: [UUID: Room] = [:]
        for account in state.accounts {
            guard let result = results[account.id], !result.signedOut, let s = result.fresh(at: now) else { continue }
            rooms[account.id] = Room(s, size: size, now: now)
        }
        let organizations = state.accounts.reduce(into: [UUID: String]()) { map, account in
            map[account.id] = account.identity?.orgId?.lowercased()
        }
        let liveSessions = sessions.compactMap { s -> Balancer.Live? in
            guard let id = s.accountID, let sid = s.session.sessionId else { return nil }
            let burn = burns[sid] ?? Burn()
            return Balancer.Live(sessionId: sid, account: id, burn: burn,
                                 busy: s.session.status == "busy" || burn.subagentsActive,
                                 organization: burn.organization ?? organizations[id])
        }
        let new = Balancer.advise(rooms: rooms, order: state.accounts.map(\.id), live: liveSessions, size: size,
                                  now: now, organizations: organizations, previous: advice)
        if new != advice { advice = new }
        writeNextAccounts(haveNumbers: !rooms.isEmpty)
    }

    /// Keeps each `Paths.nextAccountFile` equal to the advised account's folder; removes it when accounts
    /// have fresh numbers but none is usable. Without fresh numbers (at launch, after sleep) the files stay.
    private func writeNextAccounts(haveNumbers: Bool) {
        guard live, haveNumbers else { return }
        for family in ModelFamily.allCases {
            let dir = account(advice.next[family])?.configDir
            guard nextWritten[family] != .some(dir) else { continue }
            let url = Paths.nextAccountFile(family)
            if let dir {
                guard (try? Data((dir + "\n").utf8).write(to: url, options: .atomic)) != nil else { continue }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            nextWritten[family] = .some(dir)
        }
    }

    /// Reads the transcripts of the live sessions off the main thread; at most every 60 s, and when the
    /// set of sessions changes.
    private func measureBurn(force: Bool) {
        guard live, force || Date().timeIntervalSince(lastBurnUpdate) >= 60 else { return }
        lastBurnUpdate = Date()
        let input = burnInput(sessions)
        let meter = burnMeter
        Task {
            let measured = await meter.update(input, now: Date())
            if measured != burns { burns = measured }
        }
    }

    /// Runs `/usage` for the account. Nil inside its 15 min rate-limit pause.
    private func usage(_ account: Account, with claude: Claude) async -> ProbeResult? {
        if let until = rateLimitedUntil[account.id], until > Date() { return nil }
        let result = await claude.usage(account)
        rateLimitedUntil[account.id] = result.rateLimited ? Date().addingTimeInterval(15 * 60) : nil
        return result
    }

    /// Usage data for an account without an identity, or waiting for sign-in, also queues an identity check.
    private func probe(_ account: Account, with claude: Claude) async {
        guard let result = await usage(account, with: claude) else { return }
        record(account.id, result)
        if result.snapshot != nil, account.identity == nil || waitingForSignIn.contains(account.id) {
            enqueue(.identity(account.id))
        }
    }

    /// Probes ~/.claude and matches it to the one tracked account whose numbers reset at the same
    /// times, which gets the result. Matching ignores the profile in ~/.claude.json: it can keep an
    /// old organization after `claude auth login`. The matched account's folder is skipped each
    /// round, so its numbers can predate a reset; without a match that folder is probed and matching
    /// runs again. A failed probe keeps the match.
    private func probeHome(with claude: Claude) async {
        guard let home = await usage(.home, with: claude)?.snapshot else { return }
        func match() -> UUID? {
            let matches = state.accounts.filter { results[$0.id]?.snapshot?.sameAccount(as: home) == true }
            return matches.count == 1 ? matches[0].id : nil
        }
        if match() == nil, let previous = account(homeAccountID) { await probe(previous, with: claude) }
        homeAccountID = match()
        if let homeAccountID { record(homeAccountID, ProbeResult(snapshot: home)) }
    }

    private func checkIdentity(_ account: Account, with claude: Claude) async {
        let id = account.id
        let identity: Identity?
        do { identity = try await claude.identity(account) } catch { return }
        if identity == nil { record(id, ProbeResult(error: "Not signed in", signedOut: true)) }
        guard let identity, let i = state.accounts.firstIndex(where: { $0.id == id }) else { return }
        state.accounts[i].identity = identity
        if waitingForSignIn.remove(id) != nil || results[id]?.signedOut == true { enqueue(.usage(id)) }
    }

    /// A changed ~/.claude.json profile (a sign-in there) queues a probe of ~/.claude.
    private func pollSessions() {
        let config = Account.home.globalConfigPath
        let modified = (try? FileManager.default.attributesOfItem(atPath: config))?[.modificationDate] as? Date
        if modified != homeConfigModified {
            homeConfigModified = modified
            let profile = GlobalConfig.read(config)?.oauthAccount
            if profile != homeProfile { homeProfile = profile; enqueue(.home) }
        }
        let home = SessionDetector.homeAccount(matched: homeAccountID, profileKey: homeProfile?.key, in: state.accounts)
        let scanned = SessionDetector.scan(accounts: state.accounts, homeAccount: home)
        let changed = Set(scanned.compactMap(\.session.sessionId)) != Set(sessions.compactMap(\.session.sessionId))
        if scanned != sessions { sessions = scanned }
        measureBurn(force: changed)
        currentID = SessionDetector.current(sessions, accounts: state.accounts, last: currentID)
        if let currentID, currentID != state.lastCurrentAccountID { state.lastCurrentAccountID = currentID }
        if Date().timeIntervalSince(now) >= 30 { now = Date() }
    }

    func addAccount(named rawName: String) -> UUID? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        do {
            let account = Account(name: name, configDir: try AccountSetup.createFolder(name: name))
            state.accounts.append(account)
            enqueue(.identity(account.id))
            signIn(account.id)
            return account.id
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    /// Opens Terminal with `claude auth login` for the account's folder.
    func signIn(_ id: UUID) {
        guard let account = account(id) else { return }
        Task {
            do {
                guard let claude = await Claude.locate() else { throw ClaudeError.notFound }
                let script = try AccountSetup.writeLoginScript(for: account, claude: claude.path)
                guard NSWorkspace.shared.open(script) else { throw ClaudeError("Could not open Terminal") }
                waitingForSignIn.insert(id)
            } catch {
                NSApp.activate()
                NSAlert(error: error).runModal()
            }
        }
    }

    func rename(_ id: UUID, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = state.accounts.firstIndex(where: { $0.id == id }) else { return }
        state.accounts[i].name = name
    }

    func move(from source: IndexSet, to destination: Int) {
        state.accounts.move(fromOffsets: source, toOffset: destination)
    }

    /// Forgets the account. Its folder stays. Queued jobs skip accounts that are gone.
    func remove(_ id: UUID) {
        state.accounts.removeAll { $0.id == id }
    }
}

/// The `BurnMeter.update` input: each session with an id and a working directory, with its projects folder.
func burnInput(_ sessions: [AttributedSession]) -> [(sessionId: String, cwd: String, projects: String)] {
    sessions.compactMap { s -> (sessionId: String, cwd: String, projects: String)? in
        guard let sid = s.session.sessionId, let cwd = s.session.cwd else { return nil }
        return (sid, cwd, s.folder + "/projects")
    }
}
