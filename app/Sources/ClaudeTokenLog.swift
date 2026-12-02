import Foundation

// Token analytics for Claude Code.
// Reads: Claude Code's local transcripts, ~/.claude/projects/**/*.jsonl. From each assistant line it decodes
//   only timestamp, sessionId, cwd, gitBranch, isSidechain, message.id, message.model and message.usage; from
//   "ai-title" lines the session title Claude Code generated; from compaction lines only their id and time.
//   Message text is never decoded.
// Runs: nothing. Writes: nothing here (TokenLedger keeps the totals). Sends: nothing.

/// Token counts for one message or any total of messages.
struct TokenCounts: Codable, Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    /// Every cache write, of either duration.
    var cacheWrite = 0
    /// The part of cacheWrite with the 1-hour duration, which is priced higher than the 5-minute one.
    var cacheWriteHour = 0

    static let zero = TokenCounts()

    var total: Int { input + output + cacheRead + cacheWrite }
    /// Everything except cache reads: the tokens that were new to the model on each request.
    var fresh: Int { input + output + cacheWrite }
    var isEmpty: Bool { total == 0 }

    /// Share of input that was served from the cache, from 0 to 1.
    var cacheHitRate: Double {
        let allInput = input + cacheRead + cacheWrite
        return allInput == 0 ? 0 : Double(cacheRead) / Double(allInput)
    }

    static func + (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(input: lhs.input + rhs.input, output: lhs.output + rhs.output, cacheRead: lhs.cacheRead + rhs.cacheRead,
                    cacheWrite: lhs.cacheWrite + rhs.cacheWrite, cacheWriteHour: lhs.cacheWriteHour + rhs.cacheWriteHour)
    }

    static func - (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(input: lhs.input - rhs.input, output: lhs.output - rhs.output, cacheRead: lhs.cacheRead - rhs.cacheRead,
                    cacheWrite: lhs.cacheWrite - rhs.cacheWrite, cacheWriteHour: lhs.cacheWriteHour - rhs.cacheWriteHour)
    }

    static func += (lhs: inout TokenCounts, rhs: TokenCounts) { lhs = lhs + rhs }
}

/// One assistant message's usage, as Claude Code logged it.
struct TokenEvent: Equatable, Sendable {
    let messageID: String
    let date: Date
    let model: String
    /// The folder Claude Code ran in, with the home folder as ~ (see ProjectGrouping.folder).
    let folder: String
    /// The branch Claude Code logged, or "" when it logged none or only "HEAD" (see GitBranchHistory).
    let branch: String
    /// True for a subagent's message, which runs in its own context.
    let sidechain: Bool
    let session: String
    let counts: TokenCounts
}

/// What a transcript line can add to the ledger.
enum TranscriptRecord: Equatable, Sendable {
    case usage(TokenEvent)
    /// The short title Claude Code gives a session, like "Fix lesson board rendering".
    case title(session: String, title: String)
    /// The conversation was compacted (summarized to free context).
    case compaction(session: String, id: String, date: Date)
}

/// Turns one transcript line into a TokenEvent. Pure, so it is tested without files.
enum ClaudeTokenParser {
    private struct Line: Decodable {
        let type: String?
        let subtype: String?
        let uuid: String?
        let timestamp: String?
        let sessionId: String?
        let cwd: String?
        let gitBranch: String?
        let isSidechain: Bool?
        let aiTitle: String?
        let message: Message?
    }

    private struct Message: Decodable {
        let id: String?
        let model: String?
        let usage: Usage?
    }

    private struct Usage: Decodable {
        let input_tokens: Int?
        let output_tokens: Int?
        let cache_read_input_tokens: Int?
        let cache_creation_input_tokens: Int?
        let cache_creation: CacheCreation?
    }

    private struct CacheCreation: Decodable {
        let ephemeral_1h_input_tokens: Int?
    }

    /// Placeholder messages Claude Code writes itself (for example after an interrupted request).
    static let ignoredModels: Set<String> = ["<synthetic>"]

    static func record(from line: Data) -> TranscriptRecord? {
        guard let decoded = try? JSONDecoder().decode(Line.self, from: line) else { return nil }
        switch decoded.type {
        case "assistant":
            return event(decoded).map(TranscriptRecord.usage)
        case "ai-title":
            guard let session = decoded.sessionId, let title = decoded.aiTitle, !title.isEmpty else { return nil }
            return .title(session: session, title: title)
        case "system":
            guard decoded.subtype == "compact_boundary", let session = decoded.sessionId, let id = decoded.uuid,
                  let date = decoded.timestamp.flatMap(parseDate) else { return nil }
            return .compaction(session: session, id: id, date: date)
        default:
            return nil
        }
    }

    static func event(from line: Data) -> TokenEvent? {
        guard case .usage(let event)? = record(from: line) else { return nil }
        return event
    }

    private static func event(_ decoded: Line) -> TokenEvent? {
        guard decoded.type == "assistant",
              let message = decoded.message,
              let id = message.id,
              let usage = message.usage,
              let stamp = decoded.timestamp,
              let date = parseDate(stamp) else { return nil }
        let model = message.model ?? "unknown"
        guard !ignoredModels.contains(model) else { return nil }
        let counts = TokenCounts(input: usage.input_tokens ?? 0,
                                 output: usage.output_tokens ?? 0,
                                 cacheRead: usage.cache_read_input_tokens ?? 0,
                                 cacheWrite: usage.cache_creation_input_tokens ?? 0,
                                 cacheWriteHour: usage.cache_creation?.ephemeral_1h_input_tokens ?? 0)
        let branch = decoded.gitBranch.flatMap { $0 == "HEAD" ? nil : $0 } ?? ""
        return TokenEvent(messageID: id, date: date, model: model, folder: ProjectGrouping.folder(fromCwd: decoded.cwd),
                          branch: branch, sidechain: decoded.isSidechain ?? false, session: decoded.sessionId ?? "", counts: counts)
    }

    static func parseDate(_ text: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
        return try? Date.ISO8601FormatStyle().parse(text)
    }
}

/// Finds transcripts and reads only the lines added since the last read.
struct ClaudeTranscriptScanner {
    let root: URL

    static var defaultRoot: URL {
        if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath).appendingPathComponent("projects")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    }

    /// Only lines with one of these are decoded; the rest (most of the file) are skipped unread.
    private static let markers = [Data("\"usage\"".utf8), Data("\"ai-title\"".utf8), Data("compact_boundary".utf8)]
    private static let newline = UInt8(ascii: "\n")
    private static let chunkSize = 4 << 20

    /// Every transcript under the root, with its size.
    func transcripts() -> [(path: String, size: UInt64)] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
        var found: [(String, UInt64)] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            found.append((url.path, UInt64(values?.fileSize ?? 0)))
        }
        return found
    }

    /// Reads complete lines from `offset` to the end of the file and returns what they add and the new offset.
    /// A partly written last line is left for the next read.
    func read(path: String, from offset: UInt64) -> (records: [TranscriptRecord], offset: UInt64) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ([], offset) }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil else { return ([], offset) }
        var records: [TranscriptRecord] = []
        var position = offset
        var pending = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: Self.chunkSize), !chunk.isEmpty else { break }
            pending.append(chunk)
            guard let lastNewline = pending.lastIndex(of: Self.newline) else { continue }
            let complete = pending[pending.startIndex...lastNewline]
            for line in complete.split(separator: Self.newline, omittingEmptySubsequences: true)
            where Self.markers.contains(where: { line.range(of: $0) != nil }) {
                if let record = ClaudeTokenParser.record(from: Data(line)) { records.append(record) }
            }
            position += UInt64(complete.count)
            pending = Data(pending[pending.index(after: lastNewline)...])
        }
        return (records, position)
    }
}
