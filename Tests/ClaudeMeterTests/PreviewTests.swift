import AppKit
import SwiftUI
import Testing
@testable import ClaudeMeter

/// Thursday 2026-03-12 1:00 PM in Los Angeles.
private let now = Date(timeIntervalSince1970: 1_773_345_600)

/// Name, 5-hour %, hours left, 15 min ago %, week %, hours left, Fable %, unused reset and its hours left.
private let rows: [(String, Double, Double, Double, Double, Double, Double, LimitReset.Kind?, Double)] = [
    ("alex ACME", 88, 1.6, 72, 71, 28, 93, .fable, 33), ("alex Lab", 91, 3.8, 79, 44, 61, 20, .full, 216),
    ("sam ACME", 100, 2.1, 100, 63, 90, 70, nil, 0), ("sam Lab", 12, 4.6, 11, 18, 15, 9, .full, 216),
]

@MainActor func demoModel() -> AppModel {
    let accounts = rows.map { row in
        let org = row.0.hasSuffix("Lab") ? "Example Lab" : "Acme Robotics"
        return Account(name: row.0, configDir: Paths.accounts + "/" + AccountFolder.slug(row.0),
                       identity: Identity(email: AccountFolder.slug(row.0) + "@example.com", orgId: org, orgName: org,
                                          plan: "Team"))
    }
    var history = UsageHistory(), status: [UUID: AppModel.Status] = [:]
    history.since = now - 30 * 86400
    history.resets = [:]
    for h in 0..<168 { history.hourly[Int(now.timeIntervalSince1970 / 3600) - h] = 1.5 }
    for (account, row) in zip(accounts, rows) {
        let reset = now + row.5 * 3600
        let samples = [(900.0, row.3), (0, row.1)].map { ago, session in
            Usage(asOf: now - ago, limits: [
                .fiveHours: Limit(percent: session, resetsAt: now + row.2 * 3600),
                .week: Limit(percent: row.4, resetsAt: reset), .fable: Limit(percent: row.6, resetsAt: reset),
            ], fableShare: 50)
        }
        status[account.id] = AppModel.Status(samples: samples)
        let resets = row.7.map { [LimitReset(kind: $0, left: 1, endsAt: now + row.8 * 3600)] } ?? []
        history.resets?[account.identity!.key!] = ResetReading(asOf: now, resets: resets)
    }
    let sessions = [("Fix the sort order", 0, true), ("robot-sim", 0, false), ("Train the grasp policy", 1, true),
                    ("paper-figures", 1, false), ("Data loader rewrite", 3, true)].enumerated().map { i, s in
        LiveSession(id: "\(i)", pid: Int32(i), cwd: "/code/" + s.0, name: s.0, isBusy: s.2,
                    configDir: accounts[s.1].configDir)
    }
    let facts = Dictionary(uniqueKeysWithValues: sessions.map {
        ($0.id, TranscriptFacts(organization: $0.id < "2" ? "acme robotics" : "example lab"))
    })
    var costs = CostLedger()
    for ago in 0..<150 {
        let day = (now - Double(ago) * 86400).formatted(.iso8601.year().month().day())
        for (i, account) in accounts.enumerated() {
            costs.days[day, default: [:]][account.folder] = ["claude-opus-5-6": [
                0, 0, 0, 5e7 * Double(4 - i), 1e5 * Double((ago + i) * 7 % 31),
            ]]
        }
    }
    return AppModel(accounts: accounts, status: status, history: history, sessions: sessions, facts: facts,
                    costs: costs, now: now)
}

/// Writes popover-light.png and popover-dark.png to PREVIEW_DIR (see `make previews`), else to a temporary folder.
@MainActor @Test func rendersThePopover() throws {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["PREVIEW_DIR"] ?? NSTemporaryDirectory())
    let model = demoModel()
    for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let host = NSHostingView(rootView: PopoverView(model: model, forImage: true)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame.size = host.fittingSize
        // Text is sharp only in a window.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: look)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:]))
            .write(to: folder.appending(path: "popover-\(name).png"))
    }
}

/// The first answers of a round after sleep say nothing about the accounts that are still to be asked.
@MainActor @Test func theAdviceWaitsForEveryAccountWithOldNumbers() {
    let demo = demoModel(), full = demo.accounts[2], old = demo.accounts[3]
    func model(askedAt: Date) -> AppModel {
        var status = demo.status
        status[old.id] = AppModel.Status(samples: [Usage(asOf: now - 7200, limits: [:])], askedAt: askedAt)
        return AppModel(accounts: [full, old], status: status, history: demo.history, sessions: [], facts: [:],
                        now: now)
    }
    #expect(model(askedAt: .distantPast).isWaiting && !model(askedAt: now).isWaiting)
}

@MainActor @Test func accountsInUseComeFirstThenThoseWithTheMostRoom() {
    let demo = demoModel()
    #expect(demo.popoverAccounts.map(\.name) == ["alex ACME", "alex Lab", "sam Lab", "sam ACME"])
    var status = demo.status
    status[demo.accounts[0].id] = nil
    let idle = AppModel(accounts: demo.accounts, status: status, history: demo.history, sessions: [], facts: [:],
                        now: now)
    #expect(idle.popoverAccounts.map(\.name) == ["sam Lab", "alex Lab", "sam ACME", "alex ACME"])
}
