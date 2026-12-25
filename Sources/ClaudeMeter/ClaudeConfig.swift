import Foundation

/// The parts of Claude Code's `.claude.json` that the app reads: login, usage cache and trusted folders. The file
/// holds no credentials. Its format is not documented, so every part is optional.
struct ClaudeConfig: Decodable {
    /// Changes on every sign-in.
    struct Profile: Decodable, Equatable {
        var accountUuid, emailAddress, organizationUuid, organizationName, organizationType: String?
        var profileFetchedAt: Double?
    }
    struct Project: Decodable { var hasTrustDialogAccepted: Bool? }
    struct Cache: Decodable { var accountUuid: String?, fetchedAtMs: Double?, utilization: Utilization? }
    struct Utilization: Decodable { var limits: [RawLimit]?, weeklyScopedShares: [Share]?, cedarEmber: Offer? }
    /// `limitIndex` points into `limits`.
    struct Share: Decodable { var limitIndex: Int, allowancePercentOfWeekly: Double? }
    struct RawLimit: Decodable {
        struct Scope: Decodable { var model: Model? }
        struct Model: Decodable { var displayName: String? }
        var kind: String, percent: Double, percentPrecise: Double?, resetsAt: String?, scope: Scope?

        var limit: Limit { Limit(percent: percentPrecise ?? percent, resetsAt: resetsAt.flatMap(parseDate)) }
    }
    /// The account's limit resets. Null unless the `/usage` screen made the last fetch. An unexpected shape decodes
    /// as nil and leaves the rest of the file readable.
    struct Offer: Decodable {
        struct Grant: Decodable {
            var resetsLeft: Int, label, startsAt, endsAt: String?, clears: [String]?, paused: Bool?
        }
        private enum Key: CodingKey { case grants }
        var grants: [Grant]?

        init(from decoder: Decoder) {
            grants = try? decoder.container(keyedBy: Key.self).decode([Grant].self, forKey: .grants)
        }
    }
    var oauthAccount: Profile?
    var projects: [String: Project]?
    var cachedUsageUtilization: Cache?

    /// The config file of a folder: inside it, or ~/.claude.json for ~/.claude.
    static func read(_ configDir: String) -> ClaudeConfig? {
        let folder = configDir == Paths.shared ? Paths.home : configDir
        return FileManager.default.contents(atPath: folder + "/.claude.json").flatMap(decode)
    }

    static func decode(_ data: Data) -> ClaudeConfig? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(ClaudeConfig.self, from: data)
    }

    var identity: Identity? {
        oauthAccount.map {
            Identity(email: $0.emailAddress, orgId: $0.organizationUuid, orgName: $0.organizationName,
                     plan: $0.organizationType?.replacing("claude_", with: "").capitalized)
        }
    }

    /// The numbers Claude Code fetched last, unless they belong to another account than the signed-in one.
    private var fetched: (asOf: Date, data: Utilization)? {
        guard let cache = cachedUsageUtilization, let ms = cache.fetchedAtMs, let data = cache.utilization,
              let account = oauthAccount?.accountUuid, cache.accountUuid == account else { return nil }
        return (Date(timeIntervalSince1970: ms / 1000), data)
    }

    var usage: Usage? {
        guard let (asOf, data) = fetched, let raw = data.limits, !raw.isEmpty else { return nil }
        var usage = Usage(asOf: asOf, limits: [:])
        usage.limits[.fiveHours] = raw.first { $0.kind == "session" }?.limit
        usage.limits[.week] = raw.first { $0.kind == "weekly_all" }?.limit
        if let i = raw.firstIndex(where: { $0.scope?.model?.displayName?.lowercased().contains("fable") == true }) {
            usage.limits[.fable] = raw[i].limit
            usage.fableShare = data.weeklyScopedShares?.first { $0.limitIndex == i }?.allowancePercentOfWeekly ?? 100
        }
        return usage
    }

    /// The limit resets. Nil when the last fetch did not ask for them.
    var resets: ResetReading? {
        guard let (asOf, data) = fetched, let grants = data.cedarEmber?.grants else { return nil }
        return ResetReading(asOf: asOf, resets: grants.map { grant in
            let clears = Set(grant.clears ?? [])
            let kind: LimitReset.Kind = clears.contains("seven_day") ? .full
                : clears.contains("seven_day_overage_included") ? .fable
                : clears == ["five_hour"] ? .session : .other
            return LimitReset(kind: kind, label: grant.label, left: grant.paused == true ? 0 : grant.resetsLeft,
                              startsAt: grant.startsAt.flatMap(parseDate), endsAt: grant.endsAt.flatMap(parseDate))
        })
    }

    /// The shortest path among the folders that the user trusted in this account and that satisfy `allowed`. Folders
    /// that macOS guards with a permission prompt are left out.
    func trustedFolder(home: String = Paths.home, where allowed: (String) -> Bool) -> String? {
        let guarded = ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures"]
        return (projects ?? [:]).filter { $0.value.hasTrustDialogAccepted == true }.keys
            .filter { path in
                path.hasPrefix(home + "/") && !guarded.contains { (path + "/").hasPrefix(home + "/\($0)/") }
            }
            .sorted { ($0.count, $0) < ($1.count, $1) }.first(where: allowed)
    }
}

/// ISO 8601 with or without fractional seconds.
func parseDate(_ s: String) -> Date? {
    (try? Date(s, strategy: .iso8601))
        ?? (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
}
