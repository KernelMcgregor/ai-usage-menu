import XCTest
@testable import AI_Usage_Menu

final class TokenAnalyticsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("token-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("projects/-code-alpha"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var transcript: URL { folder.appendingPathComponent("projects/-code-alpha/session-a.jsonl") }

    private func installFixture() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "claude-transcript", withExtension: "jsonl"))
        try FileManager.default.copyItem(at: url, to: transcript)
    }

    private func ledger(saving: URL? = nil) -> TokenLedger {
        TokenLedger(url: saving, scanner: ClaudeTranscriptScanner(root: folder.appendingPathComponent("projects")))
    }

    private func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 1
        return calendar
    }

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    func testParserReadsOnlyUsageFields() throws {
        let line = #"{"type":"assistant","timestamp":"2026-11-30T14:00:07.480Z","sessionId":"s","cwd":"/Users/me/code/alpha","message":{"id":"m","model":"claude-opus-5-5","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":3,"cache_creation_input_tokens":1000,"cache_read_input_tokens":20000,"output_tokens":250,"cache_creation":{"ephemeral_1h_input_tokens":1000}}}}"#
        let event = try XCTUnwrap(ClaudeTokenParser.event(from: Data(line.utf8)))
        XCTAssertEqual(event.messageID, "m")
        XCTAssertEqual(event.model, "claude-opus-5-5")
        XCTAssertEqual(event.folder, "/Users/me/code/alpha")
        XCTAssertEqual(event.session, "s")
        XCTAssertEqual(event.counts, TokenCounts(input: 3, output: 250, cacheRead: 20000, cacheWrite: 1000, cacheWriteHour: 1000))
        XCTAssertEqual(event.date.timeIntervalSince1970, date("2026-11-30T14:00:07Z").timeIntervalSince1970 + 0.48, accuracy: 0.001)
        XCTAssertNil(ClaudeTokenParser.event(from: Data(#"{"type":"user","message":{"usage":{}}}"#.utf8)))
        XCTAssertNil(ClaudeTokenParser.event(from: Data("not json".utf8)))
    }

    func testStreamedMessageCountsOnceAtItsFinalSize() async throws {
        try installFixture()
        let snapshot = await ledger().refresh()
        let report = TokenReport(snapshot: snapshot, now: date("2026-12-02T12:00:00Z"), calendar: utc())
        XCTAssertEqual(report.messages, 2, "the repeated msg_1 lines and the synthetic message are not extra messages")
        XCTAssertEqual(report.lifetime, TokenCounts(input: 103, output: 290, cacheRead: 24000, cacheWrite: 1500, cacheWriteHour: 1000))
        XCTAssertEqual(report.projects.map(\.name), ["alpha", "beta"])
        XCTAssertEqual(report.models.map(\.name), ["claude-opus-5-5", "claude-opus-4-8"])
        XCTAssertEqual(snapshot.sessions["session-a"]?.counts.total, 21253)
    }

    func testRefreshReadsOnlyNewCompleteLines() async throws {
        try installFixture()
        let ledger = ledger()
        _ = await ledger.refresh()
        let again = await ledger.refresh()
        XCTAssertEqual(TokenReport(snapshot: again).lifetime.total, 25893, "a second read adds nothing")

        // A line still being written is left for the next read, then counted once.
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        let line = #"{"type":"assistant","timestamp":"2026-12-02T10:00:00Z","sessionId":"session-a","cwd":"~/code/alpha","message":{"id":"msg_3","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":9}}}"#
        try handle.write(contentsOf: Data(line.utf8))
        let partial = await ledger.refresh()
        XCTAssertEqual(TokenReport(snapshot: partial).lifetime.total, 25893)
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        let complete = await ledger.refresh()
        XCTAssertEqual(TokenReport(snapshot: complete).lifetime.total, 25903)
    }

    func testLifetimeOutlastsDeletedTranscripts() async throws {
        try installFixture()
        let saved = folder.appendingPathComponent("token-ledger.json")
        _ = await ledger(saving: saved).refresh()
        try FileManager.default.removeItem(at: transcript)
        let reopened = await ledger(saving: saved).refresh()
        XCTAssertEqual(TokenReport(snapshot: reopened).lifetime.total, 25893)
    }

    func testDaysStreaksAndComparisons() {
        let calendar = utc()
        func bucket(_ day: String, _ tokens: Int) -> TokenBucket {
            TokenBucket(hour: Int(date(day + "T15:00:00Z").timeIntervalSince1970 / 3600), model: "claude-opus-5-5", folder: "~/code/alpha",
                        counts: TokenCounts(output: tokens), messages: 1)
        }
        // Wednesday 2026-12-02. Active: Nov 20, Nov 25 (last Wednesday), Nov 29, Nov 30, Dec 1.
        let snapshot = LedgerSnapshot(buckets: [bucket("2026-11-20", 50), bucket("2026-11-25", 400), bucket("2026-11-29", 100),
                                                bucket("2026-11-30", 200), bucket("2026-12-01", 300)], sessions: [:])
        let report = TokenReport(snapshot: snapshot, now: date("2026-12-02T12:00:00Z"), calendar: calendar)
        XCTAssertEqual(report.days.count, 13, "every day from the first through today")
        XCTAssertEqual(report.currentStreak, 3, "no tokens yet today doesn't end the streak")
        XCTAssertEqual(report.longestStreak, 3)
        XCTAssertEqual(report.activeDays, 5)
        XCTAssertEqual(report.today.total, 0)
        XCTAssertEqual(report.yesterday.total, 300)
        XCTAssertEqual(report.thisWeek.total, 600, "the week starts Sunday Nov 29")
        XCTAssertEqual(report.lastWeekToDate.total, 0, "last Wednesday 15:00 is after the same point last week")
        XCTAssertEqual(report.thisMonth.total, 300)
        XCTAssertEqual(report.biggestDay(.all)?.date, date("2026-11-25T00:00:00Z"))
        XCTAssertEqual(report.peakHour(.all), 15)
        XCTAssertEqual(report.grid[3][15].total, 400, "Wednesday at 15:00")
    }

    func testFoldersGroupIntoProjectsAndRepos() {
        let grouping = ProjectGrouping()
        XCTAssertEqual(grouping.place("~/Downloads/ethyra/ethyra-intelligence-backend/app/services"),
                       .init(project: "ethyra", repo: "ethyra-intelligence-backend"))
        XCTAssertEqual(grouping.place("~/Downloads/ethyra"), .init(project: "ethyra", repo: nil))
        XCTAssertEqual(grouping.place("~/Downloads/newsroom/apps/web"), .init(project: "newsroom", repo: nil), "apps is part of the top level")
        XCTAssertEqual(grouping.place("~/code/learnharness"), .init(project: "learnharness", repo: nil))
        XCTAssertEqual(grouping.place("/opt/work/tool"), .init(project: "tool", repo: nil))
        XCTAssertEqual(grouping.place("~"), .init(project: "Home folder", repo: nil))
    }

    func testWorktreesAndScratchFoldersCountForTheirProject() {
        let home = "/Users/me"
        let folders: Set<String> = ["/Users", "/Users/me", "/Users/me/Downloads", "/Users/me/Downloads/ethyra"]
        func folder(_ cwd: String) -> String { ProjectGrouping.folder(fromCwd: cwd, home: home) { folders.contains($0) } }
        XCTAssertEqual(folder("/Users/me/Downloads/newsroom/.claude/worktrees/agent-a37122077c13d33fc"), "~/Downloads/newsroom")
        XCTAssertEqual(folder("/private/tmp/claude-501/-Users-me-Downloads-ethyra/8eae0cd8/scratchpad/learnharness"), "~/Downloads/ethyra")
        XCTAssertEqual(folder("/private/tmp"), ProjectGrouping.scratch)
        XCTAssertEqual(folder("/Users/me"), "~")
        XCTAssertEqual(folder(""), "Unknown")
        XCTAssertEqual(ProjectGrouping.decode("-Users-me-Downloads-my-app", isDirectory: { ["/Users", "/Users/me", "/Users/me/Downloads", "/Users/me/Downloads/my-app"].contains($0) }),
                       "/Users/me/Downloads/my-app", "a dash inside a folder name stays a dash")
    }

    func testRulesRenameAndMergeProjects() {
        let grouping = ProjectGrouping(rules: [ProjectRule(pattern: "ALOCKS", project: "ALocks"),
                                               ProjectRule(pattern: "newsroom", project: "Open Newsroom"),
                                               ProjectRule(pattern: "ethyra-*", project: "Ethyra")])
        XCTAssertEqual(grouping.place("~/Downloads/newsroom/apps/web"), .init(project: "Open Newsroom", repo: nil))
        XCTAssertEqual(grouping.place("~/Downloads/ALocks/alocks-backend"), .init(project: "ALocks", repo: "alocks-backend"), "case doesn't matter")
        XCTAssertEqual(grouping.place("~/code/ethyra-demo"), .init(project: "Ethyra", repo: nil), "a pattern merges a separate folder in")
        XCTAssertEqual(grouping.place("~/code/other"), .init(project: "other", repo: nil))
    }

    func testReportLimitedToOneProject() {
        func bucket(_ folder: String, _ tokens: Int, hour: Int = 495_000) -> TokenBucket {
            TokenBucket(hour: hour, model: "claude-opus-5-5", folder: folder, counts: TokenCounts(output: tokens), messages: 1)
        }
        let snapshot = LedgerSnapshot(buckets: [bucket("~/Downloads/ethyra/ethyra-intelligence-backend", 300),
                                                bucket("~/Downloads/ethyra/ethyra-intelligence-frontend", 200),
                                                bucket("~/Downloads/ethyra", 50),
                                                bucket("~/Downloads/newsroom", 1000, hour: 495_001)], sessions: [:])
        let all = TokenReport(snapshot: snapshot, now: Date(timeIntervalSince1970: 495_002 * 3600))
        XCTAssertEqual(all.projects.map(\.name), ["newsroom", "ethyra"])
        XCTAssertEqual(all.projects[1].repos.map(\.name), ["ethyra-intelligence-backend", "ethyra-intelligence-frontend", ProjectUsage.topFolder])
        XCTAssertEqual(all.projects[1].cost, 550 * 20 / 1_000_000, accuracy: 1e-12)
        let ethyra = TokenReport(snapshot: snapshot, project: "ethyra", now: Date(timeIntervalSince1970: 495_002 * 3600))
        XCTAssertEqual(ethyra.lifetime.total, 550, "every chart counts only that project")
        XCTAssertEqual(ethyra.projects.map(\.name), ["ethyra"])
    }

    func testEstimatedCost() throws {
        let opus = try XCTUnwrap(ModelPricing.forModel("claude-opus-5-5"))
        XCTAssertEqual(opus.cost(TokenCounts(input: 3, output: 250, cacheRead: 20000, cacheWrite: 1000, cacheWriteHour: 1000)), 0.017012, accuracy: 1e-9)
        XCTAssertEqual(ModelPricing.forModel("claude-opus-4-8")?.cost(TokenCounts(input: 100, output: 40, cacheRead: 4000, cacheWrite: 500)) ?? 0, 0.006625, accuracy: 1e-9)
        XCTAssertEqual(ModelPricing.forModel("claude-opus-4-1-20250805")?.input, 15)
        XCTAssertEqual(ModelPricing.forModel("claude-opus-5")?.input, 5)
        XCTAssertNil(ModelPricing.forModel("some-other-model"))
    }

    func testCompactNumbers() {
        XCTAssertEqual(950.compactTokens, "950")
        XCTAssertEqual(1_200.compactTokens, "1.2K")
        XCTAssertEqual(10_000_000.compactTokens, "10M")
        XCTAssertEqual(513_111_815.compactTokens, "513M")
        XCTAssertEqual(7_703_727_940.compactTokens, "7.7B")
        XCTAssertEqual(TokenReport.movingAverage([2, 4, 6, 8], window: 2), [2, 3, 5, 7])
    }
}
