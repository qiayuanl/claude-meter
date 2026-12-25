import ServiceManagement
import SwiftUI

/// All accounts as one pool, their cost, then one section per account.
struct PopoverView: View {
    let model: AppModel
    /// Lays out every account without a scroll view, for images.
    var forImage = false
    @State private var listHeight = 120.0
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Claude Usage").font(.headline)
                Spacer()
                Button(action: model.refresh) {
                    if model.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.isRefreshing)
                .help("Fetch new numbers, one account after the other").accessibilityLabel("Refresh")
                SettingsMenu(model: model, opensAtLogin: $opensAtLogin).labelStyle(.iconOnly)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if let pool = model.pool {
                PoolHeader(pool: pool, hasRoom: model.isWaiting || !model.next.isEmpty, now: model.now)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
            CostBlock(costs: model.costs, now: model.now).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if forImage {
                list
            } else {
                ScrollView {
                    list.onGeometryChange(for: Double.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(listHeight, 480))
            }
            Divider()
            HStack {
                SettingsMenu(model: model, opensAtLogin: $opensAtLogin).labelStyle(.titleOnly)
                Spacer()
                Button("Quit ClaudeMeter") { NSApp.terminate(nil) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .buttonStyle(.borderless).frame(width: 340)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty { Button("Add Account…", action: model.addAccount) }
            ForEach(model.popoverAccounts) { account in
                if account.id != model.popoverAccounts.first?.id { Divider() }
                AccountSection(model: model, account: account)
            }
            ForEach(model.otherSessions, id: \.folder) { folder, sessions in
                Divider()
                Text((folder as NSString).abbreviatingWithTildeInPath + " (no account)").font(.headline)
                    .lineLimit(1).truncationMode(.middle)
                    .help("These sessions use a config folder that is not in ~/.claude-accounts. "
                          + "Another spelling of an account's folder is a separate login.")
                SessionLines(model: model, sessions: sessions)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// The weekly room left in all accounts (the bar), the room that even use would leave (the tick), and whether it lasts.
struct PoolHeader: View {
    let pool: Pool
    let hasRoom: Bool
    let now: Date

    var body: some View {
        let (color, text): (Color, String?) = !hasRoom ? (.red, "No account has room now")
            : pool.runsOut.map { (.red, "Runs out \(when(now + $0, now: now)) at your pace") }
            ?? (.green, pool.pace.map { _ in "Lasts the week at your pace" })
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("All accounts").font(.headline)
                Spacer()
                Text(String(format: "%.1f of %d left", pool.left, pool.accounts)).monospacedDigit()
            }
            let size = Double(pool.accounts)
            Bar(share: pool.left / size, color: .accentColor, tick: pool.steady / size)
                .frame(height: 6).padding(.vertical, 3)
            if let text {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(text).foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .help("The bar is the weekly room left in all accounts. The tick is the room left if every account had been "
              + "used evenly over its week. Your pace is the use of all accounts over the last 7 days.")
    }
}

/// What all replies on this Mac would cost at Anthropic's list prices. A click shows earlier weeks and months.
struct CostBlock: View {
    let costs: CostLedger?
    let now: Date
    @State private var isOpen = false

    var body: some View {
        let unpriced = costs?.unpriced.sorted().joined(separator: ", ") ?? ""
        Button { isOpen.toggle() } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Cost at API prices").font(.headline)
                    Spacer()
                    if costs == nil {
                        Text("Counting…").foregroundStyle(.secondary)
                    } else {
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.caption)
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                if let costs {
                    HStack(alignment: .top, spacing: 24) {
                        column(costs, .weekOfYear, ["This week", "Last week"], .dateTime.month(.abbreviated).day())
                        column(costs, .month, ["This month", "Last month"], .dateTime.month(.wide))
                    }
                    .font(.callout)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityHint(isOpen ? "Shows less" : "Shows earlier weeks and months")
        .help("What all replies on this Mac would cost at Anthropic's API list prices. This is no bill. Weeks start on "
              + "Monday. Conversations deleted before the first count are missing."
              + (unpriced.isEmpty ? "" : "\nNo known price, so not counted: " + unpriced))
    }

    /// The current week or month, then earlier ones that cost something. `recent` names the first two.
    private func column(_ costs: CostLedger, _ unit: Calendar.Component, _ recent: [String],
                        _ name: Date.FormatStyle) -> some View {
        let calendar = Calendar(identifier: .iso8601)
        return VStack(spacing: 3) {
            ForEach(0..<(isOpen ? 8 : 2), id: \.self) { ago in
                let date = calendar.date(byAdding: unit, value: -ago, to: now)!, usd = costs.usd(unit, of: date)
                if ago == 0 || usd > 0 {
                    HStack {
                        Text(ago < 2 ? recent[ago] : calendar.dateInterval(of: unit, for: date)!.start.formatted(name))
                        Spacer()
                        Text(dollars(usd)).monospacedDigit()
                    }
                }
            }
        }
    }
}

struct Bar: View {
    let share: Double
    let color: Color
    var tick: Double?

    var body: some View {
        GeometryReader { bar in
            Capsule().fill(.quaternary)
            Capsule().fill(color).frame(width: bar.size.width * min(max(share, 0), 1))
            if let tick {
                Rectangle().fill(.primary).frame(width: 2, height: bar.size.height + 6)
                    .offset(x: bar.size.width * tick - 1, y: -3)
            }
        }
    }
}

struct AccountSection: View {
    let model: AppModel
    let account: Account

    var body: some View {
        let standing = model.standings.first { $0.id == account.id }
        let usd = [Calendar.Component.weekOfYear, .month].map {
            model.costs?.usd($0, of: model.now, account: account.folder) ?? 0
        }
        VStack(alignment: .leading, spacing: 6) {
            header
            SessionLines(model: model, sessions: model.sessions(of: account))
            if let standing {
                VStack(spacing: 3) {
                    LimitRow(title: "Session", limit: standing.limit(.fiveHours), now: model.now, idle: "Not started")
                    LimitRow(title: "Week", limit: standing.limit(.week), now: model.now)
                    if standing.limit(.fable).percent > 0 {
                        LimitRow(title: "Fable", limit: standing.limit(.fable), now: model.now)
                    }
                }
                if !standing.resets.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(standing.resets.enumerated()), id: \.offset) { resetLine($1) }
                    }
                }
            }
            problem(standing).font(.caption).foregroundStyle(.secondary)
            if usd[0] + usd[1] > 0 {
                Text("API price: \(dollars(usd[0])) this week · \(dollars(usd[1])) this month")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle()).contextMenu { AccountActions(model: model, account: account) }
    }

    private var header: some View {
        let count = model.sessions(of: account).count
        let next = ModelFamily.allCases.filter { model.next[$0] == account.id }.map(\.rawValue.capitalized)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(account.name).font(.headline)
                if count > 0 { tag(count == 1 ? "In use" : "In use · \(count)") }
                if !next.isEmpty {
                    tag(next.count == 1 ? "Next " + next[0] : "Next")
                        .help("Start the next \(next.joined(separator: " or ")) session here. It has the most unused "
                              + "weekly room for the time left until its reset. “cl” without a name opens it.")
                }
                Spacer()
                Text(account.identity?.plan ?? "").foregroundStyle(.secondary)
            }
            if let identity = account.identity {
                Text([identity.orgName, identity.email].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
            }
        }
        .lineLimit(1).help(details)
    }

    private var details: String {
        let status = model.status[account.id], asOf = status?.samples.last?.asOf
        let numbers = asOf.map { "Numbers from " + $0.formatted(date: .abbreviated, time: .shortened) }
        return ["Start a session: cl " + account.folder, numbers, status?.problem].compactMap { $0 }
            .joined(separator: "\n")
    }

    private func tag(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
    }

    /// "Full reset · use by Thu 11:59 PM", with "2 ×" for several; orange in the last 48 hours.
    private func resetLine(_ reset: LimitReset) -> some View {
        let isUrgent = reset.endsAt ?? .distantFuture < model.now + 48 * 3600
        let title = (reset.left > 1 ? "\(reset.left) × " : "") + reset.title
        return Label(title + (reset.endsAt.map { " · use by " + when($0, now: model.now) } ?? ""),
                     systemImage: "arrow.counterclockwise.circle")
            .font(.caption).foregroundStyle(isUrgent ? actionColor : .secondary)
            .help((reset.label ?? reset.title) + "\nType /limit-reset in a session of this account to use it.")
    }

    /// A caption when the account has no numbers or old ones.
    @ViewBuilder private func problem(_ standing: Standing?) -> some View {
        let status = model.status[account.id] ?? AppModel.Status()
        if status.isSignedOut {
            signIn("Not signed in —")
        } else if let twin = model.twin(of: account) {
            signIn("Same login as \(twin.name) —").help("Choose the other organization in the browser.")
        } else if standing == nil {
            Text(status.problem ?? "Checking…").lineLimit(2)
        } else if let standing, !standing.isFresh {
            let asOf = standing.usage.asOf, isToday = Calendar.current.isDate(asOf, inSameDayAs: model.now)
            Text("Numbers from " + asOf.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened))
                .help(details + "\nNumbers older than 30 minutes do not count for the advice.")
        }
    }

    private func signIn(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text)
            Button("Sign In…") { model.signIn(account) }.buttonStyle(.link)
        }
    }
}

/// One limit: name, bar, percent and time to the reset. Fixed widths align the rows of all accounts.
struct LimitRow: View {
    let title: String
    let limit: Limit
    let now: Date
    /// Shown without a reset time.
    var idle = ""

    var body: some View {
        let reset = limit.resetsAt.map { "in " + duration($0.timeIntervalSince(now)) } ?? idle
        HStack(spacing: 8) {
            Text(title).frame(width: 52, alignment: .leading)
            Bar(share: limit.percent / 100, color: warningColor(limit.percent) ?? .accentColor).frame(height: 5)
            Text(percentText(limit.percent)).monospacedDigit().frame(width: 38, alignment: .trailing)
            Text(reset).font(.caption).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
        }
        .font(.callout).lineLimit(1).accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(percentText(limit.percent)) used, \(reset)")
    }
}

/// The live sessions with a hint, then others up to 3 in all: a dot, filled while the session works, and its title. The
/// hint says what to do when the session's account is about to stop it.
struct SessionLines: View {
    let model: AppModel
    let sessions: [LiveSession]
    /// The command on the clipboard, if it was copied here.
    @State private var copied: String?

    var body: some View {
        let hinted = sessions.filter { model.hints[$0.id] != nil }, shown = max(3, hinted.count)
        let sorted = hinted + sessions.filter { model.hints[$0.id] == nil }
        if !sessions.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(sorted.prefix(shown), id: \.pid) { session in
                    HStack(spacing: 5) {
                        Image(systemName: session.isBusy ? "circle.fill" : "circle").font(.system(size: 6))
                            .accessibilityLabel(session.isBusy ? "Working" : "Idle")
                        Text(session.title).truncationMode(.middle).help(session.cwd)
                    }
                    if let hint = model.hints[session.id] { view(of: hint, session).padding(.leading, 11) }
                }
                if sorted.count > shown {
                    Text("and \(sorted.count - shown) more")
                        .help(sorted.dropFirst(shown).map(\.title).joined(separator: "\n"))
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder private func view(of hint: Hint, _ session: LiveSession) -> some View {
        let reason = hint.limit.rawValue + (hint.seconds == 0 ? " full" : " full in " + duration(hint.seconds))
        if let target = model.account(hint.target) {
            let command = session.resumeCommand(on: target)
            Button {
                copy(command)
                copied = command
            } label: {
                let icon = copied == command ? "checkmark" : "doc.on.doc"
                (Text("\(reason) → \(target.name) ") + Text(Image(systemName: icon))).lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(actionColor)
            .help("Click to copy. Quit the session at its next pause, then paste in a terminal:\n" + command)
        } else if let reset = hint.reset {
            Text("\(reason): type /limit-reset").foregroundStyle(actionColor)
                .help("An unused reset of this account clears the limit: " + (reset.label ?? reset.title))
        } else {
            Text(reason).help("No other account of the session's organization has room.")
        }
    }
}

/// Orange text for what needs an action, dark enough to read on a light background.
let actionColor = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        ? NSColor(red: 0.7, green: 0.35, blue: 0, alpha: 1) : .systemOrange
})

func warningColor(_ percent: Double) -> Color? { percent >= 95 ? .red : percent >= 80 ? .orange : nil }

/// Rounded up like Claude Code's own numbers; 100 % only when the limit is full.
func percentText(_ percent: Double) -> String { "\(percent >= 100 ? 100 : min(99, Int(percent.rounded(.up))))%" }

/// "$1,234".
func dollars(_ usd: Double) -> String { "$" + usd.formatted(.number.precision(.fractionLength(0))) }

/// "25 min", "3 h 46 min" or "2 days 5 h".
func duration(_ seconds: Double) -> String {
    let minutes = max(1, Int((seconds / 60).rounded(.up))), hours = minutes / 60, days = hours / 24
    if hours == 0 { return "\(minutes) min" }
    if days == 0 { return "\(hours) h" + (minutes % 60 > 0 ? " \(minutes % 60) min" : "") }
    return (days == 1 ? "1 day" : "\(days) days") + (hours % 24 > 0 ? " \(hours % 24) h" : "")
}

/// "4:20 PM" today, "Wed 5 PM" within 6 days, else "Nov 8 at 2 PM". Rounded to the minute, because reported times can
/// be a fraction of a second before the hour.
func when(_ exact: Date, now: Date) -> String {
    let date = Date(timeIntervalSince1970: (exact.timeIntervalSince1970 / 60).rounded() * 60)
    let calendar = Calendar.current
    let isWholeHour = calendar.component(.minute, from: date) == 0
    let time = isWholeHour ? Date.FormatStyle.dateTime.hour() : .dateTime.hour().minute()
    if calendar.isDate(date, inSameDayAs: now) { return date.formatted(time) }
    let isNear = date < calendar.startOfDay(for: now) + 6 * 86400
    return date.formatted(isNear ? time.weekday(.abbreviated) : time.month(.abbreviated).day())
}
