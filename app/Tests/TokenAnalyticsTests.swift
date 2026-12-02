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
        XCTAssertEqual(snapshot.sessions["session-a"]?.title, "Fix the alpha build")
        XCTAssertEqual(snapshot.sessions["session-a"]?.compactions, ["compact-1"], "a compaction logged twice counts once")
        XCTAssertEqual(snapshot.sessions["session-a"]?.points.map(\.context), [21003], "one point per message, at its context size")
    }

    func testParserReadsBranchSubagentTitleAndCompaction() throws {
        let line = #"{"type":"assistant","timestamp":"2026-11-30T14:00:00Z","sessionId":"s","cwd":"/x","gitBranch":"feat/a","isSidechain":true,"message":{"id":"m","model":"claude-opus-5-5","usage":{"output_tokens":1}}}"#
        let event = try XCTUnwrap(ClaudeTokenParser.event(from: Data(line.utf8)))
        XCTAssertEqual(event.branch, "feat/a")
        XCTAssertTrue(event.sidechain)
        let head = line.replacingOccurrences(of: "feat/a", with: "HEAD")
        XCTAssertEqual(ClaudeTokenParser.event(from: Data(head.utf8))?.branch, "", "HEAD isn't a branch name")
        XCTAssertEqual(ClaudeTokenParser.record(from: Data(#"{"type":"ai-title","aiTitle":"Plan","sessionId":"s"}"#.utf8)), .title(session: "s", title: "Plan"))
    }

    func testBranchAtATimeFromTheReflog() {
        let reflog = """
        0000000 aaaaaaa Me <me@example.com> 1764000000 -0500\tclone: from github.com:me/app.git
        aaaaaaa bbbbbbb Me <me@example.com> 1764100000 -0500\tcheckout: moving from main to feat/lessons
        bbbbbbb ccccccc Me <me@example.com> 1764150000 -0500\tcommit: Add lessons
        ccccccc ddddddd Me <me@example.com> 1764200000 -0500\tcheckout: moving from feat/lessons to 3fa2c1d9
        """
        let switches = GitBranchHistory.switches(reflog)
        XCTAssertEqual(switches.count, 2)
        func at(_ seconds: Double) -> String {
            GitBranchHistory.branch(at: Date(timeIntervalSince1970: seconds), switches: switches, current: "main")
        }
        XCTAssertEqual(at(1764050000), "main", "before the first switch, the branch it switched from")
        XCTAssertEqual(at(1764150000), "feat/lessons")
        XCTAssertEqual(at(1764300000), GitBranchHistory.detached)
        XCTAssertEqual(GitBranchHistory.branch(at: Date(), switches: [], current: "main"), "main")
        XCTAssertEqual(GitBranchHistory.currentBranch("ref: refs/heads/feat/x\n"), "feat/x")
    }

    func testBranchFromARepoOnDisk() throws {
        let repo = folder.appendingPathComponent("work/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/logs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "ref: refs/heads/feat/b\n".write(to: repo.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        try "a b Me <m> 1764100000 +0000\tcheckout: moving from main to feat/b\n".write(to: repo.appendingPathComponent(".git/logs/HEAD"), atomically: true, encoding: .utf8)
        var history = GitBranchHistory()
        XCTAssertEqual(history.branch(folder: repo.appendingPathComponent("src").path, at: Date(timeIntervalSince1970: 1764000000)), "main")
        XCTAssertEqual(history.branch(folder: repo.path, at: Date(timeIntervalSince1970: 1764200000)), "feat/b")
        XCTAssertEqual(history.branch(folder: folder.path, at: Date()), "", "no repo, no branch")
    }

    func testSessionsBranchesBloatAndTimeline() {
        let hour = 495_000
        let start = Date(timeIntervalSince1970: Double(hour) * 3600)
        var session = SessionTotal(folder: "~/Downloads/ethyra/ethyra-intelligence-backend", branch: "feat/x", model: "claude-opus-5-5",
                                   title: "Voice work", start: start, end: start.addingTimeInterval(600), counts: TokenCounts(cacheRead: 600_000), messages: 3)
        session.branchTokens = ["~/Downloads/ethyra/ethyra-intelligence-backend\nfeat/x": 600_000]
        session.points = [100_000, 200_000, 300_000].enumerated().map { ContextPoint(time: start.addingTimeInterval(Double($0.offset)), context: $0.element) }
        let snapshot = LedgerSnapshot(buckets: [TokenBucket(hour: hour, model: "claude-opus-5-5", folder: "~/Downloads/ethyra/ethyra-intelligence-backend",
                                                            branch: "feat/x", counts: TokenCounts(cacheRead: 600_000), messages: 3),
                                                TokenBucket(hour: hour, model: "claude-opus-5-5", folder: "~/Downloads/newsroom",
                                                            branch: "", counts: TokenCounts(output: 10), messages: 1)],
                                      sessions: ["s1": session])
        let report = TokenReport(snapshot: snapshot, now: start.addingTimeInterval(1200), calendar: utc())
        let summary = report.sessionList[0]
        XCTAssertEqual(summary.title, "Voice work")
        XCTAssertEqual(summary.peakContext, 300_000)
        XCTAssertEqual(summary.bloatTurns, 2)
        XCTAssertEqual(summary.bloatTokens, 200_000, "50K + 150K above the 150K line")
        XCTAssertEqual(summary.bloatCost, 200_000 * 0.20 / 1_000_000, accuracy: 1e-9)
        XCTAssertEqual(report.liveBloat()?.id, "s1", "active 10 minutes ago at 300K context")
        XCTAssertEqual(report.branches.map(\.branch), ["feat/x"], "work outside a repo has no branch")
        XCTAssertEqual(report.branches.first?.repo, "ethyra-intelligence-backend")
        XCTAssertEqual(report.branches.first?.sessions, 1)
        XCTAssertEqual(report.timeline.count, TokenReport.timelineDays)
        XCTAssertEqual(report.timelineCategories, ["ethyra", "newsroom"])
        let hourOfDay = utc().component(.hour, from: start)
        XCTAssertEqual(report.timeline.last?.hours[hourOfDay]["ethyra"], 600_000)
        let ethyra = TokenReport(snapshot: snapshot, project: "ethyra", now: start.addingTimeInterval(1200), calendar: utc())
        XCTAssertEqual(ethyra.timelineCategories, ["ethyra-intelligence-backend"], "within a project the timeline shows repos")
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
            TokenBucket(hour: Int(date(day + "T15:00:00Z").timeIntervalSince1970 / 3600), model: "claude-opus-5-5", folder: "~/code/alpha", branch: "",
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
            TokenBucket(hour: hour, model: "claude-opus-5-5", folder: folder, branch: "", counts: TokenCounts(output: tokens), messages: 1)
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
