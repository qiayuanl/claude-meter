import Foundation

/// USD per million tokens at Anthropic's API list prices of December 24, 2026: input, cache writes for 5 minutes, cache
/// writes for 1 hour, cache reads, output. https://platform.claude.com/docs/en/about-claude/pricing
let listPrices = [
    "claude-fable-5-2": [8, 10, 16, 0.2, 40], "claude-mythos-5-2": [8, 10, 16, 0.2, 40],
    "claude-fable-5-1": [10, 12.5, 20, 0.25, 50], "claude-mythos-5-1": [10, 12.5, 20, 0.25, 50],
    "claude-fable-5": [10, 12.5, 20, 1, 50], "claude-mythos-5": [10, 12.5, 20, 1, 50],
    "claude-opus-5-6": [4, 5, 8, 0.2, 20], "claude-opus-5-5": [4, 5, 8, 0.2, 20],
    "claude-opus-5": [5, 6.25, 10, 0.5, 25], "claude-opus-4-8": [5, 6.25, 10, 0.5, 25],
    "claude-opus-4-7": [5, 6.25, 10, 0.5, 25], "claude-opus-4-6": [5, 6.25, 10, 0.5, 25],
    "claude-opus-4-5-20251101": [5, 6.25, 10, 0.5, 25],
    "claude-sonnet-5-6": [2, 2.5, 4, 0.1, 10], "claude-sonnet-5-5": [2, 2.5, 4, 0.1, 10],
    "claude-sonnet-5": [2, 2.5, 4, 0.2, 10], "claude-sonnet-4-6": [3, 3.75, 6, 0.3, 15],
    "claude-sonnet-4-5-20250929": [3, 3.75, 6, 0.3, 15],
    "claude-haiku-5-5": [0.1, 0.125, 0.2, 0.01, 0.5], "claude-haiku-4-5-20251001": [1, 1.25, 2, 0.1, 5],
]

/// costs.json: the tokens of every reply on this Mac, also of deleted transcripts. Holds no text.
struct CostLedger: Codable {
    struct Counted: Codable { var time: Date, output: Double }
    /// The prompts of each session.
    private typealias Prompts = [String: [(time: Date, account: String)]]

    /// Local day, like "2026-12-24" -> account folder, "" if unknown -> model -> tokens in the order of `listPrices`.
    var days: [String: [String: [String: [Double]]]] = [:]
    /// The replies since one hour before the last scan, by message id.
    var recent: [String: Counted] = [:]
    /// Bytes read of the transcripts that changed in that time, by path.
    var offsets: [String: Int] = [:]
    var scannedAt = Date.distantPast

    var unpriced: Set<String> { Set(days.values.flatMap(\.values).flatMap(\.keys)).subtracting(listPrices.keys) }

    /// The cost in the week (Monday to Sunday) or month of `date`, for one account or all, without `unpriced` models.
    func usd(_ unit: Calendar.Component, of date: Date, account: String? = nil) -> Double {
        let range = Calendar(identifier: .iso8601).dateInterval(of: unit, for: date)!
        let period = Self.day(range.start)..<Self.day(range.end)
        return days.filter { period.contains($0.key) }.values.joined()
            .filter { account == nil || account == $0.key }.flatMap(\.value)
            .reduce(0) { $0 + zip(listPrices[$1.key] ?? [], $1.value).map(*).reduce(0, +) / 1e6 }
    }

    private static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }

    /// Counts what Claude Code wrote since the last scan. A projects folder that several config folders share by
    /// symlink is read once.
    mutating func scan(_ configDirs: [String]) {
        let start = Date(), prompts = Self.prompts(configDirs), key = URLResourceKey.contentModificationDateKey
        for folder in Set(configDirs.map { URL(filePath: $0 + "/projects").resolvingSymlinksInPath() }) {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [key])!
            for case let file as URL in files where file.pathExtension == "jsonl" {
                guard let changed = try? file.resourceValues(forKeys: [key]).contentModificationDate else { continue }
                if changed > scannedAt { read(file.path, prompts) }
                if changed < start - 3600 { offsets[file.path] = nil }
            }
        }
        recent = recent.filter { $0.value.time > start - 3600 }
        scannedAt = start
    }

    private static func prompts(_ configDirs: [String]) -> Prompts {
        struct Prompt: Decodable { var sessionId: String, timestamp: Double }
        var prompts: Prompts = [:]
        for dir in configDirs {
            for line in FileManager.default.contents(atPath: dir + "/history.jsonl")?.split(separator: 10) ?? [] {
                guard let prompt = try? JSONDecoder().decode(Prompt.self, from: line) else { continue }
                prompts[prompt.sessionId, default: []]
                    .append((Date(timeIntervalSince1970: prompt.timestamp / 1000), (dir as NSString).lastPathComponent))
            }
        }
        return prompts
    }

    /// Counts the replies in the complete lines behind the offset. Claude Code can shorten a transcript: when no line
    /// ends at the offset, all lines are read.
    private mutating func read(_ path: String, _ prompts: Prompts) {
        guard let file = fopen(path, "r") else { return }
        setvbuf(file, nil, _IOFBF, 1 << 20)
        var offset = offsets[path] ?? 0, line: UnsafeMutablePointer<CChar>?, capacity = 0
        defer { fclose(file); free(line) }
        if fseek(file, offset - 1, SEEK_SET) != 0 || getc(file) != 10 { rewind(file); offset = 0 }
        while case let length = getline(&line, &capacity, file), length > 0, let line, line[length - 1] == 10 {
            offset += length
            // The line of a reply names the model near its start.
            if strnstr(line, #""message":{"model":""#, min(length, 1000)) != nil,
               let reply = try? JSONDecoder().decode(Reply.self, from: Data(bytes: line, count: length)) {
                count(reply, prompts)
            }
        }
        offsets[path] = offset
    }

    /// A reply is several lines with one id, of which only the output grows: a later line adds its new output. A forked
    /// session starts with copies of old replies, some with zero usage. Replies from more than one hour before the last
    /// scan are already counted.
    private mutating func count(_ reply: Reply, _ prompts: Prompts) {
        let id = reply.message.id, model = reply.message.model, tokens = reply.tokens, known = recent[id]
        guard id.hasPrefix("msg_"), tokens[4] > known?.output ?? 0, let time = parseDate(reply.timestamp),
              time > scannedAt - 3600 else { return }
        let new = known.map { [0, 0, 0, 0, tokens[4] - $0.output] } ?? tokens
        let prompt = prompts[reply.sessionId]?.filter { $0.time <= time }.max { $0.time < $1.time }
        let day = Self.day(time), account = prompt?.account ?? ""
        let old = days[day]?[account]?[model] ?? [0, 0, 0, 0, 0]
        days[day, default: [:]][account, default: [:]][model] = zip(old, new).map(+)
        recent[id] = Counted(time: time, output: tokens[4])
    }
}

/// The parts of a transcript line that are read. Lines of other kinds do not decode.
private struct Reply: Decodable {
    struct Message: Decodable { var id, model: String, usage: Usage }
    struct Usage: Decodable {
        var input_tokens, cache_read_input_tokens, output_tokens: Double, cache_creation: CacheWrites, speed: String?
    }
    struct CacheWrites: Decodable { var ephemeral_5m_input_tokens, ephemeral_1h_input_tokens: Double }

    var sessionId, timestamp: String, message: Message

    /// In the order of `listPrices`. Fast mode costs twice the list price, so its tokens count twice.
    var tokens: [Double] {
        let usage = message.usage, writes = usage.cache_creation
        return [usage.input_tokens, writes.ephemeral_5m_input_tokens, writes.ephemeral_1h_input_tokens,
                usage.cache_read_input_tokens, usage.output_tokens].map { usage.speed == "fast" ? 2 * $0 : $0 }
    }
}
