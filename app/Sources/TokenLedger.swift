import Foundation

// Token analytics ledger.
// Reads: Claude Code transcripts through ClaudeTranscriptScanner, and its own file below.
// Writes: ~/Library/Application Support/AI Usage Menu/token-ledger.json, which holds hourly token totals
//   (no message text) so lifetime numbers survive Claude Code deleting old transcripts (after 30 days by default).
// Runs: nothing. Sends: nothing.

/// Tokens for one model in one project during one clock hour.
struct TokenBucket: Codable, Equatable, Sendable {
    /// Hours since 1970 (UTC), so a bucket never depends on the time zone it was written in.
    let hour: Int
    let model: String
    /// The folder Claude Code ran in; ProjectGrouping turns it into a project and repo when shown.
    let folder: String
    var counts: TokenCounts
    var messages: Int

    var date: Date { Date(timeIntervalSince1970: Double(hour) * 3600) }
}

/// Tokens for one Claude Code session.
struct SessionTotal: Codable, Equatable, Sendable {
    var folder: String
    var start: Date
    var end: Date
    var counts: TokenCounts
    var messages: Int
}

/// What the analytics are computed from.
struct LedgerSnapshot: Sendable {
    var buckets: [TokenBucket]
    var sessions: [String: SessionTotal]
}

actor TokenLedger {
    private struct BucketKey: Hashable, Codable {
        let hour: Int
        let model: String
        let folder: String
    }

    /// A recently seen message, so a message logged on several lines (Claude Code writes one line per
    /// content block, each carrying the usage so far) is counted once, at its final size.
    private struct Recent: Codable {
        let key: BucketKey
        let session: String
        var counts: TokenCounts
    }

    private struct Stored: Codable {
        static let currentVersion = 2
        var version = currentVersion
        var buckets: [TokenBucket] = []
        var sessions: [String: SessionTotal] = [:]
        var recent: [String: Recent] = [:]
        var offsets: [String: UInt64] = [:]
    }

    /// Repeats of a message are written within seconds of each other; this keeps a wide margin.
    static let recentWindow: TimeInterval = 35 * 86_400

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AI Usage Menu/token-ledger.json")
    }

    private let url: URL?
    private let scanner: ClaudeTranscriptScanner
    private var buckets: [BucketKey: TokenBucket] = [:]
    private var sessions: [String: SessionTotal] = [:]
    private var recent: [String: Recent] = [:]
    private var offsets: [String: UInt64] = [:]
    private var loaded = false

    /// `url` nil keeps everything in memory (tests).
    init(url: URL? = TokenLedger.defaultURL, scanner: ClaudeTranscriptScanner = ClaudeTranscriptScanner(root: ClaudeTranscriptScanner.defaultRoot)) {
        self.url = url
        self.scanner = scanner
    }

    /// Reads new transcript lines, saves the ledger if anything changed and returns every bucket.
    func refresh(now: Date = Date()) -> LedgerSnapshot {
        loadIfNeeded()
        var changed = false
        var present = Set<String>()
        for file in scanner.transcripts() {
            present.insert(file.path)
            var start = offsets[file.path] ?? 0
            // A file that got shorter was rewritten; read it again. Repeated messages are skipped by id.
            if file.size < start { start = 0 }
            guard file.size > start else { continue }
            let result = scanner.read(path: file.path, from: start)
            for event in result.events { apply(event) }
            if result.offset != offsets[file.path] { offsets[file.path] = result.offset; changed = true }
            if !result.events.isEmpty { changed = true }
        }
        // Transcripts Claude Code deleted: their tokens stay in the buckets, only the bookmark goes.
        let gone = offsets.keys.filter { !present.contains($0) }
        for path in gone { offsets.removeValue(forKey: path) }
        let cutoff = Int(now.addingTimeInterval(-Self.recentWindow).timeIntervalSince1970 / 3600)
        let before = recent.count
        recent = recent.filter { $0.value.key.hour >= cutoff }
        if changed || !gone.isEmpty || recent.count != before { save() }
        return snapshot()
    }

    func snapshot() -> LedgerSnapshot {
        LedgerSnapshot(buckets: buckets.values.sorted { ($0.hour, $0.model, $0.folder) < ($1.hour, $1.model, $1.folder) }, sessions: sessions)
    }

    /// Adds one message, or the growth of a message already counted.
    func apply(_ event: TokenEvent) {
        if var prior = recent[event.messageID] {
            guard event.counts.output > prior.counts.output || event.counts.total > prior.counts.total else { return }
            let delta = event.counts - prior.counts
            buckets[prior.key]?.counts += delta
            sessions[prior.session]?.counts += delta
            prior.counts = event.counts
            recent[event.messageID] = prior
            return
        }
        let key = BucketKey(hour: Int((event.date.timeIntervalSince1970 / 3600).rounded(.down)), model: event.model, folder: event.folder)
        var bucket = buckets[key] ?? TokenBucket(hour: key.hour, model: key.model, folder: key.folder, counts: .zero, messages: 0)
        bucket.counts += event.counts
        bucket.messages += 1
        buckets[key] = bucket
        var session = sessions[event.session] ?? SessionTotal(folder: event.folder, start: event.date, end: event.date, counts: .zero, messages: 0)
        session.counts += event.counts
        session.messages += 1
        session.start = min(session.start, event.date)
        session.end = max(session.end, event.date)
        sessions[event.session] = session
        recent[event.messageID] = Recent(key: key, session: event.session, counts: event.counts)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url, let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.version == Stored.currentVersion else { return }
        for bucket in stored.buckets {
            buckets[BucketKey(hour: bucket.hour, model: bucket.model, folder: bucket.folder)] = bucket
        }
        sessions = stored.sessions
        recent = stored.recent
        offsets = stored.offsets
    }

    private func save() {
        guard let url else { return }
        let stored = Stored(buckets: snapshot().buckets, sessions: sessions, recent: recent, offsets: offsets)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
