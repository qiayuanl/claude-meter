import Foundation

/// Fable models have their own weekly limit (a share of the weekly limit); other models only the weekly one.
public enum ModelFamily: String, Sendable, Hashable, CaseIterable {
    case fable, opus

    public init(model: String) { self = model.lowercased().contains("fable") ? .fable : .opus }

    public var title: String { self == .fable ? "Fable" : "Opus" }
}

/// How fast a session uses its account: pp (1 % of one account's weekly limit) per hour.
public struct Burn: Sendable, Equatable {
    /// pp per hour by family: the larger of the last 30 min and the last 5 h, so a burst counts at once.
    public var rate: [ModelFamily: Double] = [:]
    /// The family of the latest reply in the main conversation.
    public var family: ModelFamily?
    /// The latest reply in the main conversation.
    public var lastReply: Date?
    /// A subagent file changed in the last 5 min: a workflow or subagent runs.
    public var subagentsActive = false
    /// The organization that owns the session, lowercased: the last `session-owner` record of Claude Code
    /// in the main transcript. Nil when none is within 64 MB of the transcript's end.
    public var organization: String?

    public init(rate: [ModelFamily: Double] = [:], family: ModelFamily? = nil, lastReply: Date? = nil,
                subagentsActive: Bool = false, organization: String? = nil) {
        (self.rate, self.family, self.lastReply, self.subagentsActive) = (rate, family, lastReply, subagentsActive)
        self.organization = organization
    }

    public var total: Double { rate.values.reduce(0, +) }
}

/// Converts the token counts of one reply into pp.
///
/// pp = k(family) × the reply's price at API list prices. The two factors come from a fit of 7 days of
/// transcripts against weekly usage increases (R² 0.92, leave-one-out RMSE about 27 % of a 6-hour bin);
/// the split between token kinds is not identified by that fit and follows the list prices.
enum BurnPrice {
    /// Dollars per million tokens: input, output, cache read. A 5-minute cache write costs 1.25× input,
    /// a 1-hour one 2× input.
    struct Price { var input, output, cacheRead: Double }

    static let k: [ModelFamily: Double] = [.opus: 0.0717, .fable: 0.176]

    static func price(_ model: String) -> Price {
        let m = model.lowercased()
        if m.contains("fable-5-1") { return Price(input: 10, output: 50, cacheRead: 1) }
        if m.contains("fable") { return Price(input: 8, output: 40, cacheRead: 0.2) }
        if m.contains("opus-5-0") || m.hasSuffix("opus-5") { return Price(input: 5, output: 25, cacheRead: 0.5) }
        if m.contains("sonnet") { return Price(input: 3, output: 15, cacheRead: 0.3) }
        if m.contains("haiku") { return Price(input: 1, output: 5, cacheRead: 0.1) }
        return Price(input: 4, output: 20, cacheRead: 0.2)
    }

    struct Usage: Decodable {
        struct Creation: Decodable { var ephemeral5mInputTokens, ephemeral1hInputTokens: Double? }
        var inputTokens, outputTokens, cacheReadInputTokens, cacheCreationInputTokens: Double?
        var cacheCreation: Creation?
    }

    static func pp(model: String, usage: Usage) -> Double {
        let p = price(model)
        let write1h = usage.cacheCreation?.ephemeral1hInputTokens ?? 0
        let write5m = usage.cacheCreation?.ephemeral5mInputTokens ?? max(0, (usage.cacheCreationInputTokens ?? 0) - write1h)
        let dollars = ((usage.inputTokens ?? 0) * p.input + (usage.outputTokens ?? 0) * p.output
                       + (usage.cacheReadInputTokens ?? 0) * p.cacheRead
                       + write5m * 1.25 * p.input + write1h * 2 * p.input) / 1_000_000
        return dollars * (k[ModelFamily(model: model)] ?? 0)
    }
}

/// Measures each live session's burn from its transcript files. Each update reads only the bytes appended
/// since the last one; a file read for the first time is read back from its end to 5 hours ago, and a main
/// transcript also back to its last `session-owner` record. Of each line it decodes only the type,
/// timestamp, message id, model and token counts, and of a `session-owner` record the organization, never
/// the content.
public actor BurnMeter {
    static let window: TimeInterval = 5 * 3600
    static let bucket: TimeInterval = 600

    private struct FileState { var inode: UInt64, offset: UInt64 }
    private struct SessionState {
        var buckets: [Int: [ModelFamily: Double]] = [:]
        var seen: [String: Date] = [:]
        var family: ModelFamily?
        var lastReply: Date?
        var organization: String?
        /// The transcript files read for this session.
        var files: Set<String> = []
    }
    private var files: [String: FileState] = [:]
    private var sessions: [String: SessionState] = [:]

    public init() {}

    /// Folder name of a working directory under `projects/`: every character other than a letter or
    /// digit becomes "-".
    static func projectFolder(_ cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// The burn of each session, keyed by session id. `projects` is the session's projects folder.
    public func update(_ live: [(sessionId: String, cwd: String, projects: String)], now: Date) -> [String: Burn] {
        var result: [String: Burn] = [:]
        for s in live {
            let dir = s.projects + "/" + Self.projectFolder(s.cwd)
            let main = dir + "/" + s.sessionId + ".jsonl"
            let subagents = Self.jsonlFiles(under: dir + "/" + s.sessionId + "/subagents")
            var state = sessions[s.sessionId] ?? SessionState(organization: Self.lastOwner(in: main))
            read(main, into: &state, main: true, now: now)
            state.files.insert(main)
            var active = false
            for file in subagents {
                read(file.path, into: &state, main: false, now: now)
                state.files.insert(file.path)
                if now.timeIntervalSince(file.modified) < 300 { active = true }
            }
            let cutoff = Int((now.timeIntervalSince1970 - Self.window) / Self.bucket)
            state.buckets = state.buckets.filter { $0.key >= cutoff }
            state.seen = state.seen.filter { now.timeIntervalSince($0.value) < Self.window + 3600 }
            sessions[s.sessionId] = state
            result[s.sessionId] = Burn(rate: Self.rate(state.buckets, now: now), family: state.family,
                                       lastReply: state.lastReply, subagentsActive: active,
                                       organization: state.organization)
        }
        // A session that leaves is read again from 5 hours back if it returns.
        let ids = Set(live.map(\.sessionId))
        for (id, state) in sessions where !ids.contains(id) {
            for file in state.files { files[file] = nil }
        }
        sessions = sessions.filter { ids.contains($0.key) }
        return result
    }

    /// pp per hour by family: max(last 30 min × 2, last 5 h ÷ 5).
    static func rate(_ buckets: [Int: [ModelFamily: Double]], now: Date) -> [ModelFamily: Double] {
        let current = Int(now.timeIntervalSince1970 / bucket)
        var rate: [ModelFamily: Double] = [:]
        for family in ModelFamily.allCases {
            let recent = (current - 2...current).compactMap { buckets[$0]?[family] }.reduce(0, +)
            let all = buckets.values.compactMap { $0[family] }.reduce(0, +)
            let value = max(recent * 2, all / 5)
            if value > 0 { rate[family] = value }
        }
        return rate
    }

    static func jsonlFiles(under dir: String) -> [(path: String, modified: Date)] {
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: dir),
                                                          includingPropertiesForKeys: [.contentModificationDateKey])
        else { return [] }
        return walker.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "jsonl" else { return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (url.path, modified ?? .distantPast)
        }
    }

    /// Reads the complete lines appended to `path` since the last read.
    private func read(_ path: String, into state: inout SessionState, main: Bool, now: Date) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else { return }
        var known = files[path]
        if known?.inode != inode || (known?.offset ?? 0) > size { known = nil }
        // A file unchanged for 5 hours holds no line in the window.
        if known == nil, let modified = attributes[.modificationDate] as? Date, now.timeIntervalSince(modified) > Self.window {
            files[path] = FileState(inode: inode, offset: size)
            return
        }
        guard size > (known?.offset ?? 0), let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let start = known?.offset ?? Self.start(of: handle, size: size, since: now.addingTimeInterval(-Self.window))
        guard size > start else { files[path] = FileState(inode: inode, offset: start); return }
        try? handle.seek(toOffset: start)
        guard let data = try? handle.read(upToCount: Int(size - start)),
              let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
            files[path] = FileState(inode: inode, offset: start)
            return
        }
        let complete = data[data.startIndex...lastNewline]
        files[path] = FileState(inode: inode, offset: start + UInt64(complete.count))
        for line in complete.split(separator: UInt8(ascii: "\n")) { Self.add(line, to: &state, main: main, now: now) }
    }

    /// The offset of the first line at or after `since`, searched back from the end in 1 MB steps (at
    /// most 64 MB).
    static func start(of handle: FileHandle, size: UInt64, since: Date) -> UInt64 {
        let step: UInt64 = 1 << 20
        var offset = size
        while offset > 0, size - offset < 64 * step {
            offset = offset > step ? offset - step : 0
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.read(upToCount: Int(min(step, size - offset))) else { break }
            // The first line of a chunk that does not start the file can be cut.
            let lines = data.split(separator: UInt8(ascii: "\n")).dropFirst(offset == 0 ? 0 : 1)
            if let first = lines.lazy.compactMap(timestamp).first, first < since { return offset }
        }
        return offset
    }

    /// The organization of the last `session-owner` record in `path`, searched back from the end in 1 MB
    /// steps (at most 64 MB).
    static func lastOwner(in path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path), let size = try? handle.seekToEnd() else { return nil }
        defer { try? handle.close() }
        let step: UInt64 = 1 << 20
        var end = size
        while end > 0, size - end < 64 * step {
            // Chunks overlap by 4 KB, so a record cut at a chunk start is whole in the next chunk back.
            let start = end > step ? end - step : 0
            try? handle.seek(toOffset: start)
            guard let data = try? handle.read(upToCount: Int(min(end + 4096, size) - start)) else { break }
            let lines = data.split(separator: UInt8(ascii: "\n")).dropFirst(start == 0 ? 0 : 1)
            if let owner = lines.reversed().lazy.compactMap(organization).first { return owner }
            end = start
        }
        return nil
    }

    private static let ownerKey = Data(#""session-owner""#.utf8)

    /// The organization of a `session-owner` record, lowercased.
    static func organization(_ raw: Data.SubSequence) -> String? {
        struct Owner: Decodable { var type: String?, organizationUuid: String? }
        guard raw.range(of: ownerKey) != nil, let owner = try? JSONDecoder().decode(Owner.self, from: Data(raw)),
              owner.type == "session-owner" else { return nil }
        return owner.organizationUuid?.lowercased()
    }

    private struct Line: Decodable {
        struct Message: Decodable { var id: String?, model: String?, usage: BurnPrice.Usage? }
        var type: String?, timestamp: String?, message: Message?
    }

    private static func timestamp(_ line: Data.SubSequence) -> Date? {
        guard let range = line.range(of: Data(#""timestamp":""#.utf8)) else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        return UsageParser.parseDate(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
    }

    private static let usageKey = Data(#""usage""#.utf8), assistantKey = Data(#""assistant""#.utf8)

    private static func add(_ raw: Data.SubSequence, to state: inout SessionState, main: Bool, now: Date) {
        if main, let owner = organization(raw) {
            state.organization = owner
            return
        }
        guard raw.range(of: usageKey) != nil, raw.range(of: assistantKey) != nil,
              let stamp = timestamp(raw), now.timeIntervalSince(stamp) < window else { return }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let line = try? decoder.decode(Line.self, from: Data(raw)), line.type == "assistant",
              let message = line.message, let model = message.model, !model.hasPrefix("<"), let usage = message.usage,
              let date = line.timestamp.flatMap(UsageParser.parseDate),
              now.timeIntervalSince(date) < window else { return }
        if main, date > state.lastReply ?? .distantPast {
            state.lastReply = date
            state.family = ModelFamily(model: model)
        }
        // One reply is written as several lines with the same message id.
        if let id = message.id {
            guard state.seen[id] == nil else { return }
            state.seen[id] = date
        }
        let family = ModelFamily(model: model)
        state.buckets[Int(date.timeIntervalSince1970 / bucket), default: [:]][family, default: 0]
            += BurnPrice.pp(model: model, usage: usage)
    }
}
