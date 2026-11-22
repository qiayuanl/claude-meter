import Foundation

/// Parses the JSON lines printed by `claude -p /usage --output-format stream-json --verbose`.
/// Lines that are not JSON, and unknown keys, are ignored.
public enum UsageParser {
    /// A limit as the /usage report and Claude Code's usage cache write it.
    struct Limit: Decodable {
        struct Scope: Decodable { var model: Model? }
        struct Model: Decodable { var displayName: String? }
        var kind: String, percent: Double, resetsAt: String?, isActive: Bool?, scope: Scope?

        var usageLimit: UsageLimit {
            UsageLimit(kind: kind, percent: percent, resetsAt: resetsAt.flatMap(UsageParser.parseDate),
                       model: scope?.model?.displayName, isActive: isActive ?? false)
        }
    }

    private struct Line: Decodable {
        struct Message: Decodable { var content: [Content]? }
        struct Content: Decodable { var type: String?, text: String? }
        struct Report: Decodable { var rateLimits: RateLimits? }
        struct RateLimits: Decodable { var limits: [Limit], extraUsage: ExtraUsage? }
        var type: String?, message: Message?, usageReport: Report?, result: String?
    }

    /// The assistant line's usage_report, or an error that carries the printed text.
    public static func parse(_ output: String, now: Date = Date()) -> ProbeResult {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let lines = output.split(whereSeparator: \.isNewline)
            .compactMap { try? decoder.decode(Line.self, from: Data($0.utf8)) }
        let assistant = lines.filter { $0.type == "assistant" }
        let text = assistant.flatMap { $0.message?.content ?? [] }
            .compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n")
        let resultText = lines.last { $0.type == "result" }?.result ?? ""
        var result = ProbeResult()
        if let report = assistant.compactMap(\.usageReport?.rateLimits).last {
            let limits = report.limits.map(\.usageLimit)
            result.snapshot = UsageSnapshot(limits: limits, extraUsage: report.extraUsage, asOf: now)
        } else {
            // Raw output only when no line is JSON, e.g. "env: node: No such file or directory".
            let message = [text, resultText, lines.isEmpty ? output : ""]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "No usage data in Claude Code output"
            let lower = message.lowercased()
            result.signedOut = lower.contains("not logged in") || lower.contains("/login")
            result.rateLimited = lower.contains("rate limit")
            result.error = message
        }
        return result
    }

    /// ISO 8601 with or without fractional seconds.
    static func parseDate(_ s: String) -> Date? {
        (try? Date(s, strategy: .iso8601))
            ?? (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

/// The parts of a Claude Code global config file (`.claude.json`) the app reads.
public struct GlobalConfig: Decodable {
    /// The signed-in profile. Changes on every sign-in, even with the same email and organization,
    /// and when Claude Code refreshes the profile.
    public struct OAuthAccount: Decodable, Equatable, Sendable {
        var emailAddress: String?, organizationUuid: String?, profileFetchedAt: Double?
        /// Identity key (see `Identity.key`) of the login.
        public var key: String? { Identity(email: emailAddress, orgId: organizationUuid).key }
    }
    struct UsageCache: Decodable {
        struct Utilization: Decodable { var limits: [UsageParser.Limit]?, weeklyScopedShares: [Share]? }
        /// `limitIndex` points into the limits of the /usage report.
        struct Share: Decodable { var limitIndex: Int, allowancePercentOfWeekly: Double? }
        var fetchedAtMs: Double?, utilization: Utilization?
    }
    public var oauthAccount: OAuthAccount?
    var cachedUsageUtilization: UsageCache?

    public static func read(_ path: String) -> GlobalConfig? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(GlobalConfig.self, from: data)
    }

    /// The limits Claude Code fetched last, as of that fetch. Nil without limits.
    func cachedSnapshot() -> UsageSnapshot? {
        guard let limits = cachedUsageUtilization?.utilization?.limits, !limits.isEmpty, let asOf = usageFetchedAt
        else { return nil }
        var snapshot = UsageSnapshot(limits: limits.map(\.usageLimit), asOf: asOf)
        applyAllowances(to: &snapshot)
        return snapshot
    }

    /// Sets the allowance of each weekly_scoped limit that the cached usage names.
    func applyAllowances(to snapshot: inout UsageSnapshot) {
        for share in cachedUsageUtilization?.utilization?.weeklyScopedShares ?? []
        where snapshot.limits.indices.contains(share.limitIndex) && snapshot.limits[share.limitIndex].kind == "weekly_scoped" {
            snapshot.limits[share.limitIndex].allowance = share.allowancePercentOfWeekly
        }
    }

    /// When Claude Code last fetched the usage numbers it serves.
    var usageFetchedAt: Date? {
        cachedUsageUtilization?.fetchedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}
