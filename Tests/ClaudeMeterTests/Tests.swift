import Foundation
import Testing
@testable import ClaudeMeter

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func usage(_ fiveHours: Double, week: Double, weekHours: Double = 100, fable: Double = 0,
                   windowHours: Double = 2, minutesAgo: Double = 0) -> Usage {
    let reset = now + weekHours * 3600
    return Usage(asOf: now - minutesAgo * 60, limits: [
        .fiveHours: Limit(percent: fiveHours, resetsAt: now + windowHours * 3600),
        .week: Limit(percent: week, resetsAt: reset), .fable: Limit(percent: fable, resetsAt: reset),
    ], fableShare: 50)
}

private func standing(_ samples: Usage..., organization: String? = "a", sessions: Int = 0,
                      resets: [LimitReset] = []) -> Standing {
    Standing(id: UUID(), organization: organization, samples: samples, sessions: sessions, resets: resets, now: now)
}

private func withFolder(_ body: (String) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder.path)
}

private func write(_ text: String, _ path: String) throws {
    let folder = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

@Suite struct NextAccount {
    @Test func theRoomThatExpiresFirstPerSessionWins() {
        let soon = standing(usage(0, week: 50, weekHours: 20)), late = standing(usage(0, week: 40))
        // 50 / 20 = 2.5 and 60 / 100 = 0.6 pp per hour.
        #expect(soon.score(for: .opus) == 2.5 && late.score(for: .opus) == 0.6)
        #expect(Advisor.next(.opus, in: [late, soon]) == soon.id)
        var busy = soon
        busy.sessions = 4
        #expect(busy.score(for: .opus) == 0.5 && Advisor.next(.opus, in: [late, busy]) == late.id)
        // A 5-hour window allows no more than 3 pp per hour.
        #expect(standing(usage(0, week: 10, weekHours: 6)).score(for: .opus) == 3)
    }

    @Test func fableCountsItsOwnRoom() {
        // Half of the week for Fable, 80 % of it used: 10 pp in 100 h.
        let spent = standing(usage(0, week: 20, fable: 80)), free = standing(usage(0, week: 60, fable: 0))
        #expect(abs(spent.score(for: .fable) - 0.1) < 1e-9 && free.score(for: .fable) == 0.4)
        #expect(Advisor.next(.fable, in: [spent, free]) == free.id)
        #expect(Advisor.next(.opus, in: [spent, free]) == spent.id)
    }

    @Test func fullAccountsAreSkippedAndNearlyFullWindowsComeLast() {
        let full = standing(usage(0, week: 95, weekHours: 2)), late = standing(usage(80, week: 0, weekHours: 20))
        let calm = standing(usage(79, week: 90))
        #expect(!full.hasRoom(for: .opus))
        #expect(Advisor.next(.opus, in: [full, late, calm]) == calm.id)
        #expect(Advisor.next(.opus, in: [full, late]) == late.id)
        let fableOnly = standing(usage(0, week: 10, fable: 96))
        #expect(fableOnly.hasRoom(for: .opus) && !fableOnly.hasRoom(for: .fable))
        #expect(Advisor.next(.opus, in: [full]) == nil)
    }
}

@Suite struct Hints {
    let filling = [usage(70, week: 50, minutesAgo: 10), usage(85, week: 52)]

    func hint(_ here: Standing, _ others: Standing...,
              facts: TranscriptFacts = TranscriptFacts(organization: "a")) -> Hint? {
        Advisor.hints([("s", here.id)], facts: ["s": facts], in: [here] + others)["s"]
    }

    @Test func aLimitFillsAtItsMeasuredRate() {
        // 15 points in 10 min leave 15 points for 10 min.
        #expect(standing(filling[0], filling[1]).fillsIn(.fiveHours) == 600)
        // Too slow, resets first, no second sample, and full with a reset in 6 min.
        #expect(standing(usage(70, week: 50, minutesAgo: 10), usage(74, week: 50)).fillsIn(.fiveHours) == nil)
        #expect(standing(usage(70, week: 50, windowHours: 0.3, minutesAgo: 10), usage(85, week: 50, windowHours: 0.3))
            .fillsIn(.fiveHours) == nil)
        #expect(standing(filling[1]).fillsIn(.fiveHours) == nil)
        #expect(standing(usage(100, week: 50, windowHours: 0.1)).fillsIn(.fiveHours) == nil)
        #expect(standing(usage(100, week: 50)).fillsIn(.fiveHours) == 0)
    }

    @Test func aSessionMovesOnlyWithinItsOrganization() {
        let here = standing(filling[0], filling[1])
        let same = standing(usage(0, week: 60)), other = standing(usage(0, week: 10), organization: "b")
        #expect(hint(here, other, same) == Hint(limit: .fiveHours, seconds: 600, target: same.id))
        #expect(hint(here, other, same, facts: TranscriptFacts(organization: "b"))?.target == other.id)
        #expect(hint(here, other) == Hint(limit: .fiveHours, seconds: 600))
        // The owner is not known: no target, also when an account has no known organization.
        let unknown = standing(usage(0, week: 0), organization: nil)
        #expect(hint(here, unknown, facts: TranscriptFacts()) == Hint(limit: .fiveHours, seconds: 600))
    }

    @Test func severalMovesSpread() {
        let here = standing(filling[0], filling[1])
        let a = standing(usage(0, week: 0)), b = standing(usage(0, week: 40))
        let facts = TranscriptFacts(organization: "a")
        let hints = Advisor.hints([("1", here.id), ("2", here.id)], facts: ["1": facts, "2": facts], in: [here, a, b])
        // a scores 1.0, then 0.5; b scores 0.6.
        #expect(hints["1"]?.target == a.id && hints["2"]?.target == b.id)
    }

    @Test func aFullFableLimitStopsOnlyFableSessions() {
        let here = standing(usage(0, week: 50, fable: 100)), other = standing(usage(0, week: 50))
        #expect(hint(here, other) == nil)
        #expect(hint(here, other, facts: TranscriptFacts(organization: "a", family: .fable))?.limit == .fable)
    }

    @Test func aResetBeatsAMoveWhenTheLimitStaysFull() {
        let full = LimitReset(kind: .full, left: 1, endsAt: now + 9 * 86400), target = standing(usage(0, week: 0))
        // The week is full for 100 h.
        #expect(hint(standing(usage(0, week: 100), resets: [full]), target)?.reset == full)
        // The 5-hour limit is full for 2 h: move, except when the reset expires soon or nobody can take the session.
        #expect(hint(standing(usage(100, week: 50), resets: [full]), target)?.target == target.id)
        #expect(hint(standing(usage(100, week: 50), resets: [full]))?.reset == full)
        let expiring = LimitReset(kind: .session, left: 1, endsAt: now + 86400)
        #expect(hint(standing(usage(100, week: 50), resets: [expiring]), target)?.reset == expiring)
        // A Fable reset does not clear the week.
        let fable = LimitReset(kind: .fable, left: 1, endsAt: now + 86400)
        #expect(hint(standing(usage(0, week: 100), resets: [fable]), target)?.reset == nil)
    }
}

@Suite struct PoolAndHistory {
    @Test func thePoolRunsOutBeforeTheResetItCannotReach() throws {
        // 20 pp each until resets in 50 h and 100 h. At 0.7 pp/h: 35 of 40 pp by 50 h, 70 of 140 pp by 100 h, and
        // 117.6 of 240 pp by 168 h.
        let pool = [standing(usage(0, week: 80, weekHours: 50)), standing(usage(0, week: 80))]
        let lasts = try #require(Pool(pool, pace: 0.7, now: now))
        #expect(abs(lasts.left - 0.4) < 1e-9 && abs(lasts.steady - 150 / 168) < 1e-9 && lasts.runsOut == nil)
        // At 1 pp/h the 40 pp end after 40 h.
        #expect(try #require(Pool(pool, pace: 1, now: now)?.runsOut) == 40 * 3600)
        // One account gives at most 3 pp per hour.
        #expect(try #require(Pool([standing(usage(0, week: 0))], pace: 4, now: now)?.runsOut) == 25 * 3600)
        #expect(Pool([], pace: 1, now: now) == nil)
    }

    @Test func booksTheIncreaseAndAWholeNewWeek() {
        var history = UsageHistory()
        func book(_ week: Double, at hours: Double, reset: Double) {
            let limit = Limit(percent: week, resetsAt: now + reset * 3600)
            history.book(Usage(asOf: now + hours * 3600, limits: [.week: limit]), key: "k")
        }
        book(50, at: 0, reset: 30)
        book(53, at: 10, reset: 30)
        book(52, at: 9, reset: 30)
        #expect(history.pace(at: now + 23 * 3600) == nil && history.pace(at: now + 24 * 3600) == 3.0 / 24)
        book(4, at: 32, reset: 198)
        #expect(history.hourly.values.reduce(0, +) == 7)
        // The reset moved before it passed: a new baseline.
        book(9, at: 33, reset: 190)
        #expect(history.hourly.values.reduce(0, +) == 7)
    }

    @Test func loadsTheInstalledFiles() async throws {
        let state = #"""
        {"accounts":[{"configDir":"/a/work","id":"22DC015A-9C30-40EA-83A2-66CB26D30915","name":"Work","identity":
        {"email":"Me@x.edu","orgId":"o1","orgName":"Org","subscriptionType":"team"}}],
        "lastCurrentAccountID":"22DC015A-9C30-40EA-83A2-66CB26D30915"}
        """#
        let account = try JSONDecoder().decode(AppState.self, from: Data(state.utf8)).accounts[0]
        #expect(account.name == "Work" && account.folder == "work" && account.identity?.key == "me@x.edu|o1")
        let history = #"""
        {"gapAt":1,"hourly":{"498000":2.5},"sessionPercent":1,"sessionWeekly":2,"since":700000000,
        "last":{"me@x.edu|o1":{"asOf":1,"reset":2,"session":3,"weekly":4}},"resets":{"me@x.edu|o1":{"asOf":1,"resets":
        [{"endsAt":2,"kind":"full","label":"One","left":1,"startsAt":1}]}}}
        """#
        let loaded = try JSONDecoder().decode(UsageHistory.self, from: Data(history.utf8))
        #expect(loaded.hourly == [498000: 2.5] && loaded.last["me@x.edu|o1"]?.weekly == 4)
        #expect(loaded.resets?["me@x.edu|o1"]?.resets.first?.kind == .full)
        try await withFolder { folder in
            let file = URL(filePath: folder + "/state.json")
            JSONFile.save(AppState(accounts: [account]), to: file)
            #expect(JSONFile.load(file) == AppState(accounts: [account]))
            try write("{", file.path)
            #expect(JSONFile.load(file) as AppState? == nil)
            #expect(FileManager.default.fileExists(atPath: file.path + ".bad"))
        }
    }
}

@Suite struct Config {
    let grants = #"""
        [{"label":"Launch","resets_left":1,"ends_at":"2027-03-09T07:59:00+00:00",
          "clears":["five_hour","seven_day_overage_included"]},
         {"label":"One full","resets_left":2,"ends_at":"2027-01-16T07:59:00+00:00",
          "clears":["five_hour","seven_day","seven_day_overage_included"]},
         {"resets_left":0},{"resets_left":1,"paused":true},{"resets_left":1,"starts_at":"2028-01-01T00:00:00Z"}]
        """#

    func config(grants: String, account: String = "u", projects: String = "{}") throws -> ClaudeConfig {
        try #require(ClaudeConfig.decode(Data(#"""
            {"oauthAccount":{"accountUuid":"u","emailAddress":"m","organizationUuid":"o","organizationName":"Org",
            "organizationType":"claude_team"},
             "projects":\#(projects),
             "cachedUsageUtilization":{"accountUuid":"\#(account)","fetchedAtMs":1800000000000,"utilization":{"limits":[
               {"kind":"session","percent":43,"percent_precise":42.4,"resets_at":null},
               {"kind":"weekly_all","percent":9,"resets_at":"2027-01-15T10:00:00.5+00:00"},
               {"kind":"weekly_scoped","percent":96,"scope":{"model":{"display_name":"Fable"}}}],
             "weekly_scoped_shares":[{"limit_index":2,"allowance_percent_of_weekly":50}],
             "cedar_ember":{"grants":\#(grants)}}}}
            """#.utf8)))
    }

    @Test func readsLimitsLoginAndResets() throws {
        let config = try config(grants: grants), usage = try #require(config.usage)
        #expect(usage.asOf == now && usage.limits[.fiveHours]?.percent == 42.4 && usage.limits[.week]?.percent == 9)
        #expect(usage.limits[.fable]?.percent == 96 && usage.fableShare == 50)
        #expect(config.identity == Identity(email: "m", orgId: "o", orgName: "Org", plan: "Team"))
        let usable = try #require(config.resets).usable(at: now)
        #expect(usable.map(\.kind) == [.full, .fable] && usable.map(\.left) == [2, 1])
    }

    @Test func aForeignCacheOrAnUnexpectedShapeIsNoReading() throws {
        let foreign = try config(grants: grants, account: "v")
        #expect(foreign.usage == nil && foreign.resets == nil)
        #expect(try config(grants: #"[{"resets_left":"x"}]"#).resets == nil)
        #expect(try config(grants: "7").usage != nil)
    }

    @Test func picksTheShortestAllowedTrustedFolder() throws {
        let yes = #"{"hasTrustDialogAccepted":true}"#
        let projects = ["/h/long/repo", "/h/repo", "/h/Documents", "/tmp", "/h/c"].map { #""\#($0)":\#(yes)"# }
        let config = try config(grants: "[]", projects: #"{"/h/a":{},"# + projects.joined(separator: ",") + "}")
        #expect(config.trustedFolder(home: "/h") { $0 != "/h/c" } == "/h/repo")
    }
}

@Suite struct Sessions {
    @Test func scansOnlySessionFilesOfLiveProcesses() async throws {
        try await withFolder { folder in
            func session(_ pid: Int, _ extra: String = "") throws {
                try write(#"{"sessionId":"s\#(pid)","cwd":"/w","startedAt":1000000,"status":"busy"\#(extra)}"#,
                          folder + "/home/sessions/\(pid).json")
            }
            for pid in 1...3 { try session(pid) }
            try session(4, #","name":"ClaudeMeter limit resets""#)
            try write("secret", folder + "/home/sessions/5.abc.key")
            try write("{}", folder + "/home/sessions/notes.json")
            try FileManager.default.createDirectory(atPath: folder + "/a", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: folder + "/a/sessions",
                                                       withDestinationPath: folder + "/home/sessions")
            let found = LiveSession.scan([folder + "/home", folder + "/a"]) { pid in
                // 2 is gone; the process of 3 started after the session.
                let startedAt = Date(timeIntervalSince1970: pid == 3 ? 1100 : 990)
                return pid == 2 ? nil : ProcessFacts(startedAt: startedAt, configDir: "/a")
            }
            #expect(found == [LiveSession(id: "s1", pid: 1, cwd: "/w", isBusy: true, configDir: "/a")])
        }
        let session = LiveSession(id: "s", pid: 1, cwd: "/it's", isBusy: false, configDir: "/a")
        #expect(session.resumeCommand(on: Account(name: "W", configDir: "/r/work"))
            == #"cd '/it'\''s' && cl 'work' --resume 's'"#)
    }

    @Test func readsOnlyTheConfigDirOfAProcess() {
        func configDir(_ argc: UInt8, _ rest: String) -> String? {
            ProcessFacts.configDir(processArguments: ([argc, 0, 0, 0] + Array(rest.utf8))[...])
        }
        #expect(configDir(2, "/bin/claude\0\0\0claude\0-c\0HOME=/u\0CLAUDE_CONFIG_DIR=/u/x y\0\0") == "/u/x y")
        #expect(configDir(3, "/bin/claude\0\0claude\0\0x\0HOME=/u\0\0") == Paths.shared)
        #expect(configDir(1, "/bin/claude\0CLAUDE_CONFIG_DIR=/argument\0") == nil)
        let own = ProcessFacts.read(pid: getpid())
        #expect(own?.configDir != nil && own!.startedAt < Date() && ProcessFacts.read(pid: 0) == nil)
    }

    @Test func findsTheLastOwnerAndModel() {
        let text = #"""
        {"type":"session-owner","accountUuid":"u","organizationUuid":"OLD"}
        {"type":"assistant","message":{"model":"claude-opus-5-5"}}
        {"type":"session-owner","accountUuid":"u","organizationUuid":"NEW"}
        {"type":"assistant","message":{"model":"claude-fable-5-2","content":"\"message\":{\"model\":\"claude-opus"}}
        """#
        let facts = TranscriptFacts.find(in: Data(text.utf8))
        #expect(facts.organization == "new" && facts.family == .fable)
        #expect(TranscriptFacts.find(in: Data()).organization == nil)
    }
}

@Suite struct Children {
    @Test func runsOnlyWhereSharedConversationsAreKept() async throws {
        try await withFolder { folder in
            let account = folder + "/account", work = folder + "/work/deep"
            func safe() -> Bool { AccountFolder.keepsConversations(account, workingIn: work) }
            try write("{}", account + "/settings.json")
            #expect(safe())
            try FileManager.default.createSymbolicLink(atPath: account + "/projects", withDestinationPath: folder)
            #expect(!safe())
            try write(#"{"cleanupPeriodDays":100000000}"#, account + "/settings.json")
            #expect(safe())
            try write(#"{"cleanupPeriodDays":30}"#, folder + "/work/.claude/settings.local.json")
            #expect(!safe())
        }
    }

    /// `claude` and `cl` of scripts/cl.zsh, with a stand-in for Claude Code that prints "ran".
    @Test func theShellRunsOnlyWhereSharedConversationsAreKept() async throws {
        let script = URL(filePath: #filePath).appending(path: "../../../scripts/cl.zsh").standardized.path
        try await withFolder { home in
            func runs(_ command: String) async throws -> Bool {
                let shell = "compdef() :; source '\(script)'; chmod +x bin/claude; \(command)"
                let env = ["HOME": home, "PATH": "bin:/usr/bin:/bin"]
                return try await Claude.run("/bin/zsh", ["-fc", shell], env: env, folder: URL(filePath: home))
                    .contains("ran")
            }
            try write("#!/bin/sh\necho ran", home + "/bin/claude")
            try write("", home + "/.claude/projects/p")
            for (days, isSafe) in [("36500", true), ("30", false), (#""36500""#, false)] {
                try write(#"{"cleanupPeriodDays":36500}"#, home + "/.claude/settings.json")
                let account = try AccountFolder.create(name: "a" + days, root: home + "/.claude-accounts",
                                                       shared: home + "/.claude")
                try write(#"{"cleanupPeriodDays":\#(days)}"#, home + "/.claude/settings.json")
                #expect(try await runs("cl " + (account as NSString).lastPathComponent) == isSafe)
                // ~/.claude has no link itself, but the account links to its conversations.
                #expect(try await runs("claude") == isSafe)
            }
        }
    }

    @Test func newFoldersShareTheEntriesThatExist() async throws {
        try await withFolder { folder in
            let shared = folder + "/shared", root = folder + "/accounts", files = FileManager.default
            try write("", shared + "/projects/p")
            try write("{}", shared + "/settings.json")
            let first = try AccountFolder.create(name: "My Lab!", root: root, shared: shared)
            #expect(first == root + "/my-lab" && !files.fileExists(atPath: first + "/projects"))
            #expect(try files.destinationOfSymbolicLink(atPath: first + "/sessions") == shared + "/sessions")
            #expect(!files.fileExists(atPath: first + "/skills"))
            try write(#"{"cleanupPeriodDays":36500}"#, shared + "/settings.json")
            let second = try AccountFolder.create(name: "Two", root: root, shared: shared)
            #expect(try files.destinationOfSymbolicLink(atPath: second + "/projects") == shared + "/projects")
            #expect(throws: ClaudeError.self) { try AccountFolder.create(name: "two", root: root, shared: shared) }
            #expect(throws: ClaudeError.self) { try AccountFolder.create(name: " !", root: root, shared: shared) }
            let script = try AccountFolder.writeLoginScript("/a/o'neil", claude: "/c/claude", in: URL(filePath: folder))
            let text = try String(contentsOf: script, encoding: .utf8)
            #expect(text.contains("unset -m 'CLAUDE*'\nunset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN\n"))
            #expect(text.contains(#"export CLAUDE_CONFIG_DIR='/a/o'\''neil'"#))
        }
    }

    @Test func theEnvironmentHasNoOverrides() {
        let base = ["PATH": "/x", "HOME": "/u", "CLAUDECODE": "1", "CLAUDE_CODE_OAUTH_TOKEN": "o",
                    "ANTHROPIC_API_KEY": "k", "ANTHROPIC_AUTH_TOKEN": "t"]
        let env = Claude.environment(base: base, configDir: "/u/a", claude: "/nvm/claude")
        #expect(Set(env.keys) == ["PATH", "HOME", "CLAUDE_CONFIG_DIR"] && env["CLAUDE_CONFIG_DIR"] == "/u/a")
        #expect(env["PATH"]?.hasPrefix("/nvm:") == true)
    }

    @Test func readsTheAnswer() {
        let json = #"""
        {"type":"system"}
        {"type":"result","result":"Not logged in · Please run /login"}
        """#
        #expect(Claude.answer(json) == "Not logged in · Please run /login")
        #expect(Claude.answer("env: node: No such file\n") == "env: node: No such file")
    }

    @Test func aChildTimesOutEvenWhenItHandlesTheSignal() async throws {
        #expect(try await Claude.run("/bin/sh", ["-c", "printf out; printf err >&2; sleep 5 &"], env: [:]) == "outerr")
        await #expect(throws: ClaudeError.self) {
            try await Claude.run("/bin/sh", ["-c", "trap 'exit 0' TERM; while :; do sleep 0.1; done"], env: [:],
                                 timeout: 0.5)
        }
    }

    /// Runs `Claude.resetScript` against a shell script that stands in for Claude Code. Returns what the script wrote
    /// to `typed`, and whether it still runs.
    private func typed(_ script: String) async throws -> (text: String?, runs: Bool) {
        var result: (String?, Bool) = (nil, false)
        try await withFolder { folder in
            try write("echo $$ > pid\n" + script, folder + "/fake")
            let env = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "CLAUDEMETER_COMMAND": "/bin/sh fake"]
            _ = try await Claude.run("/usr/bin/expect", ["-c", Claude.resetScript], env: env,
                                     folder: URL(filePath: folder), timeout: 45)
            let pid = try String(contentsOfFile: folder + "/pid", encoding: .utf8).trimmingCharacters(in: .newlines)
            try await Task.sleep(for: .seconds(1))
            result = (try? String(contentsOfFile: folder + "/typed", encoding: .utf8), kill(Int32(pid)!, 0) == 0)
        }
        return result
    }

    @Test func opensTheUsageScreen() async throws {
        // 200 KB after Return, more than a terminal buffer holds, on a terminal of 24 x 80.
        let result = try await typed("""
            stty -echo -icanon; printf ready; t=$(dd bs=1 count=6 2>/dev/null); printf 'Show session cost'
            dd bs=1 count=1 >/dev/null 2>&1; head -c 200000 /dev/zero | tr '\\0' x
            printf '%s %s' "$t" "$(stty size)" > typed; exec sleep 30
            """)
        #expect(result.text == "/usage 24 80" && !result.runs)
    }

    @Test func neverAnswersADialog() async throws {
        // The dialog names the command, and its process ignores the polite signals.
        let result = try await typed("""
            trap '' TERM HUP; stty -echo; printf 'Trust?'; sleep 0.5; printf 'Show session cost'
            read a; echo "$a" > typed; exec sleep 30
            """)
        #expect(result.text == nil && !result.runs)
    }
}

@Suite struct Costs {
    /// A transcript line of a reply with 1M tokens of every kind but output.
    private func reply(_ id: String, output: Int, at time: Date = Date(), model: String = "claude-opus-5-6",
                       speed: String = "standard") -> String {
        let time = time.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return #"{"message":{"model":"\#(model)","id":"\#(id)","usage":{"input_tokens":1000000,"cache_creation":{"#
            + #""ephemeral_5m_input_tokens":1000000,"ephemeral_1h_input_tokens":1000000},"cache_read_input_tokens":"#
            + #"1000000,"output_tokens":\#(output),"speed":"\#(speed)"}},"type":"assistant","timestamp":"\#(time)","#
            + #""sessionId":"s"}"# + "\n"
    }

    /// Input and output tokens by account.
    private func tokens(_ ledger: CostLedger) -> [String: [Double]] {
        ledger.days.values.joined().reduce(into: [:]) { sum, account in
            for t in account.value.values { sum[account.key] = zip(sum[account.key] ?? [0, 0], [t[0], t[4]]).map(+) }
        }
    }

    @Test func everyReplyCountsOnce() async throws {
        try await withFolder { folder in
            let file = folder + "/projects/p/s.jsonl", old = reply("msg_1", output: 5, at: Date() - 86400)
            let last = reply("msg_2", output: 500)
            let start = old + reply("msg_2", output: 10) + "{}\n" + reply("msg_2", output: 20)
            try write(start + last.prefix(90), file)
            try write(reply("msg_1", output: 0, at: Date() - 86400) + old, folder + "/projects/p/fork.jsonl")
            var ledger = CostLedger()
            ledger.scan([folder])
            #expect(tokens(ledger) == ["": [2e6, 25]])
            // The line is complete, a second fork copies the replies, and a subagent answers.
            try write(start + last, file)
            try write(old + last, folder + "/projects/p/fork2.jsonl")
            try write(reply("msg_3", output: 7), folder + "/projects/p/s/subagents/a.jsonl")
            ledger.scan([folder])
            #expect(tokens(ledger) == ["": [3e6, 512]])
            // Claude Code drops lines at the end and goes on behind the old offset.
            try write(old + last + reply("msg_4", output: 8) + start, file)
            ledger.scan([folder])
            #expect(tokens(ledger) == ["": [4e6, 520]])
            // Deleted transcripts stay counted.
            try FileManager.default.removeItem(atPath: folder + "/projects/p")
            ledger.scan([folder])
            #expect(tokens(ledger) == ["": [4e6, 520]])
        }
    }

    @Test func theLatestPromptNamesTheAccount() async throws {
        try await withFolder { home in
            let work = home + "/work", play = home + "/play"
            try write(#"{"sessionId":"s","timestamp":1800000000000}"# + "\n", work + "/history.jsonl")
            try write(#"{"sessionId":"s","timestamp":1800007200000}"# + "\n", play + "/history.jsonl")
            try write(reply("msg_1", output: 1, at: now - 60) + reply("msg_2", output: 2, at: now + 60)
                + reply("msg_3", output: 3, at: now + 7260), work + "/projects/p/s.jsonl")
            try FileManager.default.createSymbolicLink(atPath: play + "/projects",
                                                       withDestinationPath: work + "/projects")
            var ledger = CostLedger()
            ledger.scan([work, play])
            #expect(tokens(ledger) == ["": [1e6, 1], "work": [1e6, 2], "play": [1e6, 3]])
        }
    }

    @Test func weeksAndMonthsBeginAtLocalMidnight() async throws {
        try await withFolder { folder in
            func date(_ month: Int, _ day: Int) -> Date {
                Calendar.current.date(from: DateComponents(year: 2026, month: month, day: day))!
            }
            // November 30 is a Monday.
            let lines = reply("msg_1", output: 1_000_000, at: date(11, 30) - 1)
                + reply("msg_2", output: 1_000_000, at: date(11, 30), speed: "fast")
                + reply("msg_3", output: 1_000_000, at: date(12, 1))
                + reply("msg_4", output: 1_000_000, at: date(12, 1), model: "claude-next")
            try write(lines, folder + "/projects/p/s.jsonl")
            var ledger = CostLedger()
            ledger.scan([folder])
            // 4 + 5 + 8 + 0.2 + 20 USD, and twice that in fast mode.
            #expect(abs(ledger.usd(.weekOfYear, of: date(12, 6)) - 3 * 37.2) < 1e-6)
            #expect(abs(ledger.usd(.month, of: date(12, 6)) - 37.2) < 1e-6)
            #expect(abs(ledger.usd(.month, of: date(11, 6)) - 3 * 37.2) < 1e-6)
            #expect(ledger.usd(.month, of: date(12, 6), account: "work") == 0 && ledger.unpriced == ["claude-next"])
        }
    }
}

@Suite struct Texts {
    @Test func timesAndPercents() {
        #expect([30, 1500, 7200, 13_560, 100_800, 172_800].map(duration)
            == ["1 min", "25 min", "2 h", "3 h 46 min", "1 day 4 h", "2 days"])
        #expect([0, 0.4, 28.2, 99.3, 100].map(percentText) == ["0%", "1%", "29%", "99%", "100%"])
    }

    @Test func datesNameNoMoreThanNeeded() throws {
        let calendar = Calendar.current
        let noon = try #require(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now))
        func text(days: Int, seconds: Double = 0) throws -> String {
            when(try #require(calendar.date(byAdding: .day, value: days, to: noon)) + seconds, now: noon)
                .replacing("\u{202F}", with: " ")
        }
        #expect(try text(days: 0, seconds: 15_600) == "4:20 PM" && text(days: 0, seconds: 3599.6) == "1 PM")
        #expect(try text(days: 5) == "Wed 12 PM" && text(days: 6) == "Jan 21 at 12 PM")
    }
}
