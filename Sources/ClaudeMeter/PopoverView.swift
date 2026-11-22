import AppKit
import ClaudeMeterCore
import SwiftUI

struct PopoverView: View {
    let model: AppModel
    /// Lays out every account without a scroll view, for ImageRenderer.
    var forImage = false
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var listHeight: CGFloat = 120

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Claude Usage").font(.headline)
                Spacer()
                Button { model.probeAll(atMostEvery: 60) } label: { refreshIcon(spinning: model.running != nil) }
                    .help("Refresh").accessibilityLabel("Refresh")
                Button(action: { SettingsWindow.open(openSettings) }) { Image(systemName: "gearshape") }
                    .help("Settings").accessibilityLabel("Settings")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if model.forecast.accounts > 0 {
                PoolHeader(forecast: model.forecast, now: model.now).padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
            let list = VStack(spacing: 0) {
                if model.state.accounts.isEmpty {
                    Text("No accounts. Add one in Settings.")
                        .foregroundStyle(.secondary).padding(.vertical, 10)
                }
                ForEach(Array(model.popoverAccounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 { Divider() }
                    AccountSection(model: model, account: account).padding(.vertical, 10)
                }
                if !model.otherSessions.isEmpty {
                    Divider()
                    OtherSessions(model: model, sessions: model.otherSessions).padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 14)
            if forImage {
                list
            } else {
                ScrollView {
                    list.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(listHeight, 560))
            }
            Divider()
            HStack(spacing: 14) {
                Button("Settings…", action: { SettingsWindow.open(openSettings) })
                Spacer()
                Button("Quit ClaudeMeter") { NSApp.terminate(nil) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(width: 340)
    }

    /// Spins while a probe runs; static when Reduce Motion is on.
    private func refreshIcon(spinning: Bool) -> some View {
        TimelineView(.animation(paused: !spinning || reduceMotion)) { context in
            let turns = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Image(systemName: "arrow.clockwise").rotationEffect(.degrees(spinning && !reduceMotion ? turns * 360 : 0))
        }
    }
}

/// The name `cl` takes for a folder in ~/.claude-accounts. Nil for another folder.
func clName(_ configDir: String) -> String? {
    let root = Paths.accountsRoot + "/"
    let name = String(configDir.dropFirst(root.count))
    return configDir.hasPrefix(root) && !name.isEmpty && !name.contains("/") ? name : nil
}

struct AccountSection: View {
    let model: AppModel
    let account: Account

    var body: some View {
        let result = model.results[account.id] ?? ProbeResult()
        let now = model.now
        VStack(alignment: .leading, spacing: 6) {
            header(result)
            SessionLines(items: (model.inUse[account.id] ?? []).map { model.sessionItem($0, owner: nil) })
            if !result.signedOut, let snapshot = result.snapshot {
                VStack(spacing: 3) {
                    let limits = [snapshot.session, snapshot.weekly].compactMap { $0 } + snapshot.scoped
                    ForEach(Array(limits.enumerated()), id: \.offset) { LimitRow(limit: $1, now: now) }
                }
                if let extra = snapshot.extraUsage, extra.isEnabled {
                    Text(extraUsage(extra)).font(.caption)
                }
            }
            problem(result, now: now).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func header(_ result: ProbeResult) -> some View {
        let count = model.inUse[account.id]?.count ?? 0
        let next = ModelFamily.allCases.filter { model.advice.next[$0] == account.id }
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(account.name).font(.headline).lineLimit(1)
                if count > 0 { tag(count == 1 ? "In use" : "In use · \(count)") }
                if !next.isEmpty {
                    tag(next.count == ModelFamily.allCases.count ? "Next" : "Next \(next[0].title)")
                        .help("Start the next \(next.map(\.title).joined(separator: " or ")) session here: its room lasts "
                              + "best until its weekly reset. `cl` without an account name opens it.")
                }
                Spacer()
                Text(account.identity?.plan ?? "").foregroundStyle(.secondary)
            }
            let subtitle = joined([account.identity?.orgName, account.identity?.email])
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .help([launch, result.snapshot.map { "Updated " + $0.asOf.formatted(date: .abbreviated, time: .shortened) }]
            .compactMap { $0 }.joined(separator: "\n"))
    }

    /// "Start a session: cl <folder>" for a folder in ~/.claude-accounts, else the folder path.
    private var launch: String {
        clName(account.configDir).map { "Start a session: cl \($0)" }
            ?? "Folder: " + (account.configDir as NSString).abbreviatingWithTildeInPath
    }

    private func tag(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.medium)).padding(.horizontal, 6)
            .padding(.vertical, 1).background(.quaternary, in: Capsule())
    }

    /// A caption only when something is wrong or the first probe is pending.
    @ViewBuilder
    private func problem(_ result: ProbeResult, now: Date) -> some View {
        if result.signedOut {
            HStack(spacing: 4) {
                Text("Not signed in —")
                Button("Sign In…") { model.signIn(account.id) }.buttonStyle(.link)
            }
        } else if let until = model.rateLimitedUntil[account.id], until > now {
            Text("Rate limited")
        } else if let error = result.error {
            Text(error).lineLimit(2)
        } else if result.snapshot == nil, model.isBusy(account.id) {
            Text("Checking…")
        } else if let snapshot = result.snapshot, result.fresh(at: now) == nil {
            Text("Numbers from " + snapshot.asOf.formatted(date: .omitted, time: .shortened)
                 + (Calendar.current.isDate(snapshot.asOf, inSameDayAs: now) ? "" : ", " + snapshot.asOf.formatted(.dateTime.month().day())))
                .help("Claude Code returned no newer numbers for this account. Numbers older than 30 minutes do not "
                      + "count toward the menu bar or the advice.")
        }
    }
}

/// A live session with what the popover shows about it.
struct SessionItem {
    var session: LiveSession
    /// Shown before the name in Other sessions.
    var owner: String?
    var burn: Burn?
    var advice: SessionAdvice?
    /// The account the advice moves it to.
    var target: Account?
}

extension AppModel {
    func sessionItem(_ session: LiveSession, owner: String?) -> SessionItem {
        let advice = session.sessionId.flatMap { self.advice.sessions[$0] }
        return SessionItem(session: session, owner: owner, burn: session.sessionId.flatMap { burns[$0] },
                           advice: advice, target: account(advice?.move?.target))
    }
}

/// One caption line per live session, at most 3: a dot (filled while busy), its name or folder, its
/// burn and the time until its account caps; then a line with a move hint when there is one.
struct SessionLines: View {
    let items: [SessionItem]
    private let limit = 3

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, item in
                    line(item)
                    if let move = item.advice?.move, let target = item.target { hint(item, target, move.when) }
                }
                if items.count > limit { Text("and \(items.count - limit) more") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func line(_ item: SessionItem) -> some View {
        let s = item.session
        let folder = s.cwd.map { ($0 as NSString).lastPathComponent }
        var parts = [item.owner, s.name ?? folder]
        if let burn = item.burn, burn.total >= 0.05 {
            parts.append("\((burn.family ?? .opus).title) " + String(format: "%.1f%%/h", burn.total))
        }
        if let cap = item.advice?.cap, cap.seconds < 2 * 3600 { parts.append("\(cap.limit) cap in \(duration(cap.seconds))") }
        return HStack(spacing: 5) {
            Image(systemName: s.status == "busy" ? "circle.fill" : "circle").font(.system(size: 6))
            Text(joined(parts)).lineLimit(1).truncationMode(.middle)
        }
        .help(joined([s.cwd, s.status]) + "\nBurn: percent of one account's week per hour, over the last 30 min "
              + "or 5 h, whichever is higher. Cap: when its account runs out of that limit at the current burn.")
    }

    private func hint(_ item: SessionItem, _ target: Account, _ when: SessionAdvice.When) -> some View {
        let command = clName(target.configDir).flatMap { name in
            item.session.sessionId.flatMap { sid in
                item.session.cwd.map { "cd " + AccountSetup.quote($0) + " && cl \(name) --resume \(sid)" }
            }
        }
        return HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 8))
            Text((when == .soon ? "Move at its next pause to " : "On resume, use ") + target.name).lineLimit(1)
            if let command {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                } label: { Image(systemName: "doc.on.doc").font(.system(size: 9)) }
                    .buttonStyle(.borderless).help("Copy: " + command + "\nQuit the session first.")
            }
        }
        .padding(.leading, 11)
        .foregroundStyle(when == .soon ? Color.orange : Color.secondary)
    }

    /// "25 min" or "1 h 10 min".
    private func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h" + (minutes % 60 > 0 ? " \(minutes % 60) min" : "")
    }
}

/// Live sessions of no tracked account.
struct OtherSessions: View {
    let model: AppModel
    let sessions: [AttributedSession]

    private func owner(_ owner: SessionOwner) -> String {
        switch owner {
        case .account: ""
        case .home: "~/.claude"
        case .folder(let path): (path as NSString).abbreviatingWithTildeInPath
        case .unknown: "Unknown account"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Other sessions").font(.headline)
            SessionLines(items: sessions.map { model.sessionItem($0.session, owner: owner($0.owner)) })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Sessions whose config folder is no tracked account. A CLAUDE_CONFIG_DIR spelled differently "
              + "from an account's folder is a separate login.")
    }
}

/// One limit: name, bar, percent and reset. Fixed column widths align rows across accounts.
struct LimitRow: View {
    let limit: UsageLimit
    let now: Date

    private var title: String {
        switch limit.kind {
        case "session": "Session"
        case "weekly_all": "Week"
        default: limit.model ?? "Model"
        }
    }

    /// Time left, e.g. "in 46 min", "in 3 h 46 min" or "in 2 days 5 h"; "Not started" for an idle session.
    private var reset: String {
        guard let date = limit.resetsAt, date > now else { return limit.kind == "session" ? "Not started" : "" }
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded(.up))
        let (days, hours) = (minutes / 1440, minutes % 1440 / 60)
        if days > 0 { return "in \(days) \(days == 1 ? "day" : "days")" + (hours > 0 ? " \(hours) h" : "") }
        return hours > 0 ? "in \(hours) h \(minutes % 60) min" : "in \(minutes) min"
    }

    var body: some View {
        let percent = limit.percent(at: now)
        HStack(spacing: 8) {
            Text(title).lineLimit(1).frame(width: 52, alignment: .leading).help(title)
            Capsule().fill(.quaternary).frame(height: 5).overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(warningColor(percent) ?? .accentColor)
                        .frame(width: bar.size.width * min(max(percent, 0), 100) / 100)
                }
            }
            Text("\(Int(percent.rounded()))%").monospacedDigit().frame(width: 38, alignment: .trailing)
            Text(reset).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(width: 84, alignment: .leading)
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(Int(percent.rounded())) percent used" + (reset.isEmpty ? "" : ", \(reset)"))
    }
}

/// All accounts as one pool: the weekly room left (the bar), the room that even use of each account would
/// leave (the tick), the daily budget until the tightest refill, and the forecast at your pace. 1 account is one
/// account's weekly limit.
struct PoolHeader: View {
    let forecast: Forecast
    let now: Date

    private func accounts(_ pp: Double) -> String { String(format: "%.1f", pp / 100) }

    /// "now", "5 PM" or "4:20 PM" today, "Wed 5 PM" within 6 days, else "Nov 8, 2 PM". Rounded to the
    /// minute, because resets can arrive a fraction of a second before the hour.
    private func when(_ exact: Date?) -> String {
        guard let exact, exact > now else { return "now" }
        let date = Date(timeIntervalSince1970: (exact.timeIntervalSince1970 / 60).rounded() * 60)
        let calendar = Calendar.current
        let time: Date.FormatStyle = calendar.component(.minute, from: date) == 0 ? .dateTime.hour() : .dateTime.hour().minute()
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(time) }
        let sixDays = calendar.date(byAdding: .day, value: 6, to: calendar.startOfDay(for: now)) ?? now
        return date.formatted(date < sixDays ? time.weekday(.abbreviated) : time.month(.abbreviated).day())
    }

    /// "Up to 1.3 a day until the Wed 5 PM refill", plus ", with 2 refills before it" when earlier resets
    /// count. Nil when no weekly reset is known.
    private var refill: String? {
        guard let refill = forecast.refill else { return nil }
        let room = refill.room < 1 ? "No room" : "Up to \(accounts(refill.perDay)) a day"
        let earlier = refill.refills == 0 ? "" : ", with \(refill.refills) refill\(refill.refills == 1 ? "" : "s") before it"
        return "\(room) until the \(when(refill.date)) refill" + earlier
    }

    /// Red: runs out at your pace (by that time when only a lower bound of the pace is known). Orange: room
    /// expires unused at your measured pace. Green: lasts at your measured pace.
    private var verdict: (text: String, color: Color)? {
        guard let o = forecast.outcome else { return nil }
        let bound = forecast.paceIsLowerBound
        if o.runsOut, let start = o.runOut { return ("Runs out \(bound ? "by " : "")\(when(start)) at your pace", .red) }
        guard !bound else { return nil }
        return o.unused > 10 ? ("~\(accounts(o.unused)) expires unused by \(when(o.unusedBy))", .orange)
            : ("Lasts the week at your pace", .green)
    }

    var body: some View {
        let total = Double(forecast.accounts) * 100
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("All accounts").font(.headline)
                Spacer()
                Text("\(accounts(forecast.left)) of \(forecast.accounts) left").monospacedDigit()
            }
            Capsule().fill(.quaternary).frame(height: 6).overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(Color.accentColor).frame(width: bar.size.width * min(1, forecast.left / total))
                    Rectangle().fill(.primary).frame(width: 2, height: 12)
                        .offset(x: bar.size.width * min(1, forecast.steadyLeft / total) - 1, y: -3)
                }
            }
            .padding(.vertical, 3)
            if let refill { Text(refill).font(.caption).foregroundStyle(.secondary) }
            if let verdict {
                HStack(spacing: 6) {
                    Circle().fill(verdict.color).frame(width: 6, height: 6)
                    Text(verdict.text).foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("The bar is the weekly room left in all accounts. The tick is the room left if every account "
              + "had been used at an even rate that reaches 100 % at its weekly reset. The line below is the "
              + "most you can use per day, on average, without running out before a weekly reset.")
    }
}

func joined(_ parts: [String?]) -> String {
    parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
}

private func extraUsage(_ extra: ExtraUsage) -> String {
    let format = FloatingPointFormatStyle<Double>.Currency(code: extra.currency ?? "USD")
    let used = ((extra.usedCredits ?? 0) / 100).formatted(format)
    let limit = extra.monthlyLimit.map { " of " + ($0 / 100).formatted(format) } ?? ""
    return "Extra usage \(used)\(limit)"
}
