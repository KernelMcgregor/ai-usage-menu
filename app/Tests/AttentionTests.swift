import XCTest
@testable import AI_Usage_Menu

final class AttentionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// A hook event as attention-hook.sh saves it, `seconds` after `start`.
    private func event(_ seconds: Double, _ payload: [String: Any]) -> AttentionEvent? {
        var full = payload
        full["session_id"] = full["session_id"] ?? "s1"
        full["cwd"] = full["cwd"] ?? "/Users/me/code/alpha"
        let envelope: [String: Any] = ["ts": start.timeIntervalSince1970 + seconds, "payload": full]
        return AttentionEvent.decode(try! JSONSerialization.data(withJSONObject: envelope))
    }

    private func tracker(_ events: [AttentionEvent?]) -> AttentionTracker {
        var tracker = AttentionTracker()
        for case let event? in events { tracker.apply(event) }
        return tracker
    }

    private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testDecodesOnlyWaitingNotifications() {
        XCTAssertEqual(event(0, ["hook_event_name": "Notification", "notification_type": "permission_prompt"])?.kind, .permission)
        XCTAssertNil(event(0, ["hook_event_name": "Notification", "notification_type": "idle_prompt"]))
        XCTAssertNil(event(0, ["hook_event_name": "PreToolUse", "tool_name": "Bash"]))
        XCTAssertEqual(event(0, ["hook_event_name": "PreToolUse", "tool_name": "ExitPlanMode"])?.kind, .plan)
        XCTAssertNil(AttentionEvent.decode(Data("not json".utf8)))
    }

    func testPermissionAnsweredInTimeIsNotAnnounced() {
        let t = tracker([
            event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "fix it"]),
            event(30, ["hook_event_name": "PermissionRequest", "tool_name": "Bash"]),
            event(40, ["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_use_id": "t1"]),
        ])
        XCTAssertTrue(t.waiting.isEmpty)
    }

    func testUnansweredPermissionIsDueAfterDelay() {
        let t = tracker([event(30, ["hook_event_name": "PermissionRequest", "tool_name": "Bash"]),
                         event(36, ["hook_event_name": "Notification", "notification_type": "permission_prompt"])])
        XCTAssertEqual(t.due(at: at(45), delay: 20), [])
        let due = t.due(at: at(51), delay: 20)
        XCTAssertEqual(due.map(\.reason), [.permission])
        // The later Notification for the same dialog keeps the first time.
        XCTAssertEqual(due.first?.since, at(30))
    }

    func testOtherToolFinishingDoesNotClearWait() {
        let t = tracker([event(0, ["hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "q"]),
                         event(1, ["hook_event_name": "PostToolUse", "tool_name": "Read", "tool_use_id": "r"])])
        XCTAssertEqual(t.waiting["s1"]?.reason, .question)
        let answered = tracker([event(0, ["hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "q"]),
                                event(9, ["hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "q"])])
        XCTAssertTrue(answered.waiting.isEmpty)
    }

    func testPlanThatAlsoAsksPermissionStaysAPlan() {
        let t = tracker([event(0, ["hook_event_name": "PreToolUse", "tool_name": "ExitPlanMode", "tool_use_id": "p"]),
                         event(1, ["hook_event_name": "PermissionRequest", "tool_name": "ExitPlanMode"])])
        XCTAssertEqual(t.waiting["s1"]?.reason, .plan)
        XCTAssertEqual(t.waiting["s1"]?.since, at(0))
    }

    func testShortTurnEndsQuietly() {
        let t = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "hi"]),
                         event(180, ["hook_event_name": "Stop", "background_tasks": []])])
        XCTAssertTrue(t.waiting.isEmpty)
    }

    func testLongTurnIsAnnounced() {
        let t = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "build it"]),
                         event(720, ["hook_event_name": "Stop", "background_tasks": []])])
        XCTAssertEqual(t.waiting["s1"]?.reason, .finished(minutes: 12))
        XCTAssertEqual(t.waiting["s1"]?.backgroundChecked, true)
    }

    func testStopWithRunningBackgroundWorkIsQuiet() {
        let running = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "build it"]),
                               event(720, ["hook_event_name": "Stop", "background_tasks": [["id": "a", "type": "subagent", "status": "running"]]])])
        XCTAssertTrue(running.waiting.isEmpty)
        let scheduled = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "build it"]),
                                 event(720, ["hook_event_name": "Stop", "session_crons": [["id": "c"]]])])
        XCTAssertTrue(scheduled.waiting.isEmpty)
        let done = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "build it"]),
                            event(720, ["hook_event_name": "Stop", "background_tasks": [["id": "a", "status": "completed"]]])])
        XCTAssertNotNil(done.waiting["s1"])
    }

    func testBackgroundReportDoesNotRestartTheTurn() {
        let t = tracker([event(0, ["hook_event_name": "UserPromptSubmit", "prompt": "build it"]),
                         event(300, ["hook_event_name": "UserPromptSubmit", "prompt": "<task-notification>\n<task-id>a</task-id>"]),
                         event(660, ["hook_event_name": "Stop", "background_tasks": []])])
        XCTAssertEqual(t.waiting["s1"]?.reason, .finished(minutes: 11))
    }

    func testNewPromptClearsWaitAndSessionsAreSeparate() {
        let t = tracker([event(0, ["hook_event_name": "PermissionRequest", "tool_name": "Bash"]),
                         event(0, ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "session_id": "s2"]),
                         event(5, ["hook_event_name": "UserPromptSubmit", "prompt": "no, do this"])])
        XCTAssertNil(t.waiting["s1"])
        XCTAssertNotNil(t.waiting["s2"])
    }

    func testTranscriptBackgroundWork() {
        let launch = #"{"type":"user","timestamp":"2026-12-03T16:48:22.007Z","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_A"}]},"toolUseResult":{"isAsync":true,"status":"async_launched"}}"#
        let report = #"{"type":"user","message":{"content":"<task-notification>\n<task-id>x</task-id>\n<tool-use-id>toolu_A</tool-use-id>"}}"#
        let now = ISO8601DateFormatter().date(from: "2026-12-03T17:00:00Z")!
        XCTAssertTrue(AttentionTranscript.hasPendingBackgroundWork(launch, now: now))
        XCTAssertFalse(AttentionTranscript.hasPendingBackgroundWork(launch + "\n" + report, now: now))
        // A launch from long ago with no report is not still running.
        XCTAssertFalse(AttentionTranscript.hasPendingBackgroundWork(launch, now: now.addingTimeInterval(7 * 3600)))
    }

    func testInstallKeepsOtherHooksAndUninstallRestoresThem() throws {
        let guardHook: [String: Any] = ["matcher": "Bash", "hooks": [["type": "command", "command": "jq . | grep 'git push'"]]]
        let original: [String: Any] = ["model": "opus", "hooks": ["PreToolUse": [guardHook]]]
        let command = "\"/tmp/attention-hook.sh\""
        let added = AttentionHooks.adding(to: original, command: command)
        XCTAssertTrue(AttentionHooks.installed(in: added, command: command))
        let pre = try XCTUnwrap((added["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(pre.count, 2)
        XCTAssertEqual(pre.first?["matcher"] as? String, "Bash")
        // Installing twice does not add a second copy.
        let twice = AttentionHooks.adding(to: added, command: command)
        XCTAssertEqual(((twice["hooks"] as? [String: Any])?["PreToolUse"] as? [Any])?.count, 2)
        let removed = AttentionHooks.removing(from: twice, command: command)
        XCTAssertFalse(AttentionHooks.installed(in: removed, command: command))
        XCTAssertEqual(NSDictionary(dictionary: removed), NSDictionary(dictionary: original))
    }

    func testOpensTheFolderTheSessionStartedIn() {
        let transcript = "/Users/me/.claude/projects/-Users-me/abc.jsonl"
        XCTAssertEqual(AttentionTranscript.startFolder(transcript: transcript, cwd: "/Users/me/Downloads/ai-usage-menu/app"), "/Users/me")
        let dotted = "/Users/me/.claude/projects/-Users-me-code-my-app/abc.jsonl"
        XCTAssertEqual(AttentionTranscript.startFolder(transcript: dotted, cwd: "/Users/me/code/my.app/src"), "/Users/me/code/my.app")
        // A transcript that matches no parent falls back to the cwd.
        XCTAssertEqual(AttentionTranscript.startFolder(transcript: "/x/-other/abc.jsonl", cwd: "/Users/me/code"), "/Users/me/code")
    }
}
