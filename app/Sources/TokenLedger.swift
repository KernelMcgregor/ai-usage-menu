import Foundation

// Token analytics ledger.
// Reads: Claude Code transcripts through ClaudeTranscriptScanner, git reflogs through GitBranchHistory,
//   and its own file below.
// Writes: ~/Library/Application Support/AI Usage Menu/token-ledger.json, which holds hourly token totals and
//   per-session totals, titles and context sizes (no message text), so lifetime numbers survive Claude Code
//   deleting old transcripts (after 30 days by default).
// Runs: nothing. Sends: nothing.

/// Tokens for one model in one folder and branch during one clock hour.
struct TokenBucket: Codable, Equatable, Sendable {
    /// Hours since 1970 (UTC), so a bucket never depends on the time zone it was written in.
    let hour: Int
    let model: String
    /// The folder Claude Code ran in; ProjectGrouping turns it into a project and repo when shown.
    let folder: String
    /// The git branch, or "" outside a repo.
    let branch: String
    var counts: TokenCounts
    var messages: Int

    var date: Date { Date(timeIntervalSince1970: Double(hour) * 3600) }
}

/// How much context one main-conversation request carried (everything re-read or written to the cache).
struct ContextPoint: Codable, Equatable, Sendable {
    let time: Date
    let context: Int
}

/// Tokens for one Claude Code session, subagents included.
struct SessionTotal: Codable, Equatable, Sendable {
    var folder = ""
    var branch = ""
    var model = ""
    var title: String?
    var start = Date.distantFuture
    var end = Date.distantPast
    var counts = TokenCounts.zero
    var messages = 0
    /// Tokens per folder and branch this session worked on, keyed "folder\nbranch".
    var branchTokens: [String: Int] = [:]
    /// Ids of the compactions in this session.
    var compactions: [String] = []
    /// One point per main-conversation request, in order.
    var points: [ContextPoint] = []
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
        let branch: String
    }

    /// A recently seen message, so a message logged on several lines (Claude Code writes one line per
    /// content block, each carrying the usage so far) is counted once, at its final size.
    private struct Recent: Codable {
        let key: BucketKey
        let session: String
        var counts: TokenCounts
    }

    private struct Stored: Codable {
        static let currentVersion = 3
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
    private var branches = GitBranchHistory()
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
        branches.reset()
        var changed = false
        var present = Set<String>()
        for file in scanner.transcripts() {
            present.insert(file.path)
            var start = offsets[file.path] ?? 0
            // A file that got shorter was rewritten; read it again. Repeated messages are skipped by id.
            if file.size < start { start = 0 }
            guard file.size > start else { continue }
            let result = scanner.read(path: file.path, from: start)
            for record in result.records { apply(record) }
            if result.offset != offsets[file.path] { offsets[file.path] = result.offset; changed = true }
            if !result.records.isEmpty { changed = true }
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
        let sorted = buckets.values.sorted { ($0.hour, $0.model, $0.folder, $0.branch) < ($1.hour, $1.model, $1.folder, $1.branch) }
        return LedgerSnapshot(buckets: sorted, sessions: sessions.filter { $0.value.messages > 0 })
    }

    func apply(_ record: TranscriptRecord) {
        switch record {
        case .usage(let event):
            apply(event)
        case .title(let session, let title):
            sessions[session, default: SessionTotal()].title = title
        case .compaction(let session, let id, _):
            if sessions[session]?.compactions.contains(id) != true { sessions[session, default: SessionTotal()].compactions.append(id) }
        }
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
        let branch = event.branch.isEmpty ? branches.branch(folder: event.folder, at: event.date) : event.branch
        let key = BucketKey(hour: Int((event.date.timeIntervalSince1970 / 3600).rounded(.down)), model: event.model,
                            folder: event.folder, branch: branch)
        var bucket = buckets[key] ?? TokenBucket(hour: key.hour, model: key.model, folder: key.folder, branch: branch, counts: .zero, messages: 0)
        bucket.counts += event.counts
        bucket.messages += 1
        buckets[key] = bucket

        var session = sessions[event.session] ?? SessionTotal()
        session.counts += event.counts
        session.messages += 1
        session.start = min(session.start, event.date)
        session.end = max(session.end, event.date)
        if !branch.isEmpty { session.branchTokens[event.folder + "\n" + branch, default: 0] += event.counts.total }
        if !event.sidechain {
            // The main conversation decides where a session belongs; subagents can wander.
            session.folder = event.folder
            session.model = event.model
            if !branch.isEmpty { session.branch = branch }
            let context = event.counts.input + event.counts.cacheRead + event.counts.cacheWrite
            session.points.append(ContextPoint(time: event.date, context: context))
        } else if session.folder.isEmpty {
            session.folder = event.folder
            session.model = event.model
        }
        sessions[event.session] = session
        recent[event.messageID] = Recent(key: key, session: event.session, counts: event.counts)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url, let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.version == Stored.currentVersion else { return }
        for bucket in stored.buckets {
            buckets[BucketKey(hour: bucket.hour, model: bucket.model, folder: bucket.folder, branch: bucket.branch)] = bucket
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
