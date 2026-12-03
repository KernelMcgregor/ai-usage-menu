import AppKit

// "Input needed" alerts for Claude Code sessions.
// Reads: the hook events attention-hook.sh saves in ~/Library/Application Support/AI Usage Menu/attention
//   (see AttentionHooks), and, only when a session is about to be announced, its transcript's title and
//   background-task lines. Message text is never decoded.
// Runs: nothing. Writes: attention-state.json next to the events, and deletes each event once read.
// Sends: nothing; the banners are drawn by the app (AttentionBanners) and stay on this Mac.

/// One hook call from Claude Code, as attention-hook.sh saved it.
struct AttentionEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The user sent a message: a new turn starts.
        case prompt
        /// Claude Code is showing a permission dialog.
        case permission
        /// Claude asked a question (AskUserQuestion).
        case question
        /// Claude finished a plan and wants approval (ExitPlanMode).
        case plan
        /// A tool finished, so whatever it waited on was answered.
        case toolDone
        /// Claude ended its turn.
        case stop
        case sessionEnd
    }

    let kind: Kind
    let session: String
    let date: Date
    let cwd: String?
    let transcript: String?
    /// The tool call this event is about, when the hook says.
    let toolUseID: String?
    let toolName: String?
    /// For Stop: whether background tasks or scheduled wakeups are still pending; nil when the hook did not say.
    var backgroundPending: Bool? = nil

    private struct Envelope: Decodable {
        let ts: Double
        let payload: Payload
    }

    private struct Payload: Decodable {
        let hook_event_name: String?
        let session_id: String?
        let cwd: String?
        let transcript_path: String?
        let notification_type: String?
        let tool_name: String?
        let tool_use_id: String?
        let prompt: String?
        let background_tasks: [BackgroundTask]?
        let session_crons: [Cron]?
    }

    private struct BackgroundTask: Decodable { let status: String? }
    private struct Cron: Decodable { let id: String? }

    /// Task statuses that mean the task is over.
    static let finishedStatuses: Set<String> = ["completed", "failed", "killed", "stopped", "cancelled", "canceled", "done", "error"]

    /// UserPromptSubmit also fires when a background task reports back or another session sends a message;
    /// those continue the turn rather than start one.
    static let automaticPrompts = ["<task-notification", "<agent-message", "<system-reminder", "<scheduled"]

    /// Notification types that mean a dialog is waiting on the user.
    static let waitingNotifications: Set<String> = ["permission_prompt", "elicitation_dialog"]

    static func decode(_ data: Data) -> AttentionEvent? {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let session = envelope.payload.session_id, !session.isEmpty else { return nil }
        let payload = envelope.payload
        let kind: Kind
        switch payload.hook_event_name {
        case "UserPromptSubmit":
            let text = (payload.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            kind = automaticPrompts.contains(where: text.hasPrefix) ? .toolDone : .prompt
        case "PermissionRequest": kind = .permission
        case "Notification":
            guard let type = payload.notification_type, waitingNotifications.contains(type) else { return nil }
            kind = .permission
        case "PreToolUse":
            switch payload.tool_name {
            case "AskUserQuestion": kind = .question
            case "ExitPlanMode": kind = .plan
            default: return nil
            }
        case "PostToolUse", "PostToolUseFailure": kind = .toolDone
        case "Stop": kind = .stop
        case "SessionEnd": kind = .sessionEnd
        default: return nil
        }
        var background: Bool?
        if payload.background_tasks != nil || payload.session_crons != nil {
            background = (payload.background_tasks ?? []).contains { !finishedStatuses.contains(($0.status ?? "").lowercased()) }
                || !(payload.session_crons ?? []).isEmpty
        }
        // An automatic prompt clears a wait like a finished tool, whatever tool was waiting.
        let automatic = kind == .toolDone && payload.hook_event_name == "UserPromptSubmit"
        return AttentionEvent(kind: kind, session: session, date: Date(timeIntervalSince1970: envelope.ts), cwd: payload.cwd,
                              transcript: payload.transcript_path, toolUseID: automatic ? nil : payload.tool_use_id,
                              toolName: automatic ? nil : payload.tool_name, backgroundPending: background)
    }
}

/// A session that is waiting on the user.
struct WaitingSession: Codable, Equatable, Identifiable, Sendable {
    enum Reason: Codable, Equatable, Sendable {
        case permission, question, plan
        /// Claude finished a turn it worked on alone for this many minutes.
        case finished(minutes: Int)
    }

    var id: String { session }
    let session: String
    let reason: Reason
    let since: Date
    let cwd: String?
    let transcript: String?
    let toolUseID: String?
    let toolName: String?
    /// The folder to open in VS Code: the one the session started in (see AttentionTranscript.startFolder).
    var folder: String { AttentionTranscript.startFolder(transcript: transcript, cwd: cwd) ?? "" }
    /// For a finished turn: the Stop hook already said no background work is pending.
    var backgroundChecked = false
    /// The banner for this wait was shown (or deliberately skipped).
    var notified = false

    var reasonText: String {
        switch reason {
        case .permission: "needs permission"
        case .question: "has a question"
        case .plan: "has a plan ready"
        case .finished(let minutes): "finished after \(minutes) min"
        }
    }
}

/// What each session is doing, built from hook events. Pure, so it is tested without files or timers.
struct AttentionTracker: Codable, Equatable, Sendable {
    /// When each session's current turn started (its last prompt).
    var turnStarts: [String: Date] = [:]
    var waiting: [String: WaitingSession] = [:]

    /// A turn shorter than this ends quietly.
    var finishedAfter: TimeInterval = 600

    /// Waits older than this belong to sessions that were closed without saying so.
    static let forgetAfter: TimeInterval = 12 * 3600

    mutating func apply(_ event: AttentionEvent) {
        let session = event.session
        func wait(_ reason: WaitingSession.Reason) {
            if let current = waiting[session] {
                // A second event for the same dialog (PermissionRequest and then Notification) keeps the first time.
                if current.reason == reason, current.toolUseID == nil || event.toolUseID == nil || current.toolUseID == event.toolUseID { return }
                // A question or plan that also asks for permission stays a question or plan.
                if reason == .permission, current.reason == .question || current.reason == .plan,
                   event.toolName == nil || event.toolName == current.toolName { return }
            }
            waiting[session] = WaitingSession(session: session, reason: reason, since: event.date, cwd: event.cwd,
                                              transcript: event.transcript, toolUseID: event.toolUseID, toolName: event.toolName)
        }
        switch event.kind {
        case .prompt:
            turnStarts[session] = event.date
            waiting[session] = nil
        case .permission: wait(.permission)
        case .question: wait(.question)
        case .plan: wait(.plan)
        case .toolDone:
            guard let current = waiting[session] else { return }
            // With tools running side by side, only the tool that was waiting clears the wait.
            if let id = current.toolUseID, let done = event.toolUseID, id != done { return }
            if current.toolUseID == nil || event.toolUseID == nil, let name = current.toolName, let done = event.toolName, name != done { return }
            waiting[session] = nil
        case .stop:
            // Background work will wake Claude again; that later Stop is judged then.
            if event.backgroundPending != true, let start = turnStarts[session], event.date.timeIntervalSince(start) >= finishedAfter {
                let minutes = Int(event.date.timeIntervalSince(start) / 60)
                waiting[session] = WaitingSession(session: session, reason: .finished(minutes: minutes), since: event.date,
                                                  cwd: event.cwd, transcript: event.transcript, toolUseID: nil, toolName: nil,
                                                  backgroundChecked: event.backgroundPending != nil)
            } else {
                waiting[session] = nil
            }
        case .sessionEnd:
            turnStarts[session] = nil
            waiting[session] = nil
        }
    }

    /// Waits that have lasted at least `delay` and were not announced yet.
    func due(at now: Date, delay: TimeInterval) -> [WaitingSession] {
        waiting.values.filter { !$0.notified && now.timeIntervalSince($0.since) >= delay }.sorted { $0.since < $1.since }
    }

    mutating func prune(at now: Date) {
        waiting = waiting.filter { now.timeIntervalSince($0.value.since) < Self.forgetAfter }
        turnStarts = turnStarts.filter { now.timeIntervalSince($0.value) < 7 * 24 * 3600 }
    }

    private enum CodingKeys: String, CodingKey { case turnStarts, waiting }
}

/// Reads what a transcript says about background work and the session's title.
enum AttentionTranscript {
    /// A launch older than this is assumed finished even with no completion line (the session was restarted).
    static let backgroundLimit: TimeInterval = 6 * 3600

    private struct Line: Decodable {
        let timestamp: String?
        let toolUseResult: Result?
        let message: Message?
    }
    private struct Result: Decodable {
        let isAsync: Bool?
        let backgroundTaskId: String?
    }
    private struct Message: Decodable { let content: [Block]? }
    private struct Block: Decodable { let tool_use_id: String? }

    /// True when a background agent or command launched in this transcript has not reported back yet.
    static func hasPendingBackgroundWork(_ text: String, now: Date = .now) -> Bool {
        var launched: Set<String> = []
        var finished: Set<String> = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.contains("task-notification") {
                var rest = line[...]
                while let open = rest.range(of: "<tool-use-id>"), let close = rest.range(of: "</tool-use-id>", range: open.upperBound..<rest.endIndex) {
                    finished.insert(String(rest[open.upperBound..<close.lowerBound]))
                    rest = rest[close.upperBound...]
                }
            }
            guard line.contains("\"toolUseResult\""), line.contains("\"isAsync\":true") || line.contains("\"backgroundTaskId\"") else { continue }
            guard let decoded = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)),
                  decoded.toolUseResult?.isAsync == true || decoded.toolUseResult?.backgroundTaskId != nil else { continue }
            if let stamp = decoded.timestamp.flatMap(ClaudeTokenParser.parseDate), now.timeIntervalSince(stamp) > backgroundLimit { continue }
            for block in decoded.message?.content ?? [] { if let id = block.tool_use_id { launched.insert(id) } }
        }
        return !launched.subtracting(finished).isEmpty
    }

    /// The folder the session was started in, which is the folder its VS Code window has open. The session's
    /// cwd can be a subfolder it moved into, and opening that would make VS Code open a new window. Claude Code
    /// files the transcript under the start folder, with every character other than a letter or digit written as -,
    /// so the start folder is the cwd, or the parent of it, whose encoding matches.
    static func startFolder(transcript: String?, cwd: String?) -> String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        guard let transcript else { return cwd }
        let encoded = URL(fileURLWithPath: transcript).deletingLastPathComponent().lastPathComponent
        func encode(_ path: String) -> String {
            String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        }
        var candidate = cwd
        while candidate.count > 1 {
            if encode(candidate) == encoded { return candidate }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return cwd
    }

    /// The title Claude Code gave the session, if it gave one.
    static func title(_ text: String) -> String? {
        var title: String?
        for line in text.split(separator: "\n") where line.contains("\"ai-title\"") {
            if case .title(_, let found)? = ClaudeTokenParser.record(from: Data(line.utf8)) { title = found }
        }
        return title
    }

    static func read(_ path: String?) -> String? {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Watches the hook events, keeps the list of waiting sessions and shows "Input needed" banners.
@MainActor
final class AttentionMonitor: ObservableObject {
    /// Sessions waiting on the user, oldest first.
    @Published private(set) var waiting: [WaitingSession] = []

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AI Usage Menu/attention")
    private var stateURL: URL { Self.directory.deletingLastPathComponent().appendingPathComponent("attention-state.json") }

    // Settings, with their defaults.
    nonisolated static let enabledKey = "attentionAlerts"
    nonisolated static let permissionKey = "attentionPermission"
    nonisolated static let questionKey = "attentionQuestions"
    nonisolated static let finishedKey = "attentionFinished"
    nonisolated static let delayKey = "attentionDelay"
    nonisolated static let finishedMinutesKey = "attentionFinishedMinutes"
    nonisolated static let defaultDelay = 20
    nonisolated static let defaultFinishedMinutes = 10
    /// The macOS sound played with each alert, or "None".
    nonisolated static let soundKey = "attentionSound"
    nonisolated static let defaultSound = "Note"
    nonisolated static let sounds = ["None", "Note", "Messages", "Tri-Tone", "Ping", "Glass", "Hero", "Pop", "Submarine", "Funk", "Tink", "Purr", "Sosumi"]

    private let defaults: UserDefaults
    private var tracker = AttentionTracker()
    private var stream: FSEventStreamRef?
    private var timer: Timer?
    /// Session titles, so the popover does not re-read transcripts on every redraw.
    private var titles: [String: String] = [:]
    private let banners = AttentionBanners()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
    private var delay: TimeInterval { TimeInterval(defaults.object(forKey: Self.delayKey) as? Int ?? Self.defaultDelay) }
    private var finishedAfter: TimeInterval { TimeInterval((defaults.object(forKey: Self.finishedMinutesKey) as? Int ?? Self.defaultFinishedMinutes) * 60) }

    func start() {
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode(AttentionTracker.self, from: data) { tracker = saved }
        watch()
        ingest()
        // Waits saved by the last run show in the list right away.
        publish()
        let tick = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        tick.tolerance = 2
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    func stop() {
        timer?.invalidate()
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
        stream = nil
    }

    private func watch() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            MainActor.assumeIsolated { Unmanaged<AttentionMonitor>.fromOpaque(info).takeUnretainedValue().ingest() }
        }
        guard let created = FSEventStreamCreate(nil, callback, &context, [Self.directory.path] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, UInt32(kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(created, .main)
        if FSEventStreamStart(created) { stream = created } else { FSEventStreamInvalidate(created); FSEventStreamRelease(created) }
    }

    /// Applies every saved event in the order it was written, then deletes it.
    func ingest() {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.creationDateKey]
        guard let files = try? manager.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
        let events = files.filter { $0.pathExtension == "json" }.compactMap { url -> (Date, AttentionEvent?)? in
            let created = (try? url.resourceValues(forKeys: Set(keys)))?.creationDate ?? .distantPast
            let event = (try? Data(contentsOf: url)).flatMap(AttentionEvent.decode)
            try? manager.removeItem(at: url)
            return (created, event)
        }
        guard !events.isEmpty else { return }
        tracker.finishedAfter = finishedAfter
        for case let (_, event?) in events.sorted(by: { $0.0 < $1.0 }) { tracker.apply(event) }
        check()
    }

    /// Posts the waits that have lasted past the delay.
    func check(now: Date = .now) {
        tracker.prune(at: now)
        for var wait in tracker.due(at: now, delay: delay) {
            wait.notified = true
            tracker.waiting[wait.session] = wait
            let transcript = AttentionTranscript.read(wait.transcript)
            if case .finished = wait.reason, !wait.backgroundChecked, transcript.map({ AttentionTranscript.hasPendingBackgroundWork($0, now: now) }) == true {
                // Background work will wake Claude again; its next Stop is judged then.
                tracker.waiting[wait.session] = nil
                continue
            }
            guard flag(Self.enabledKey), wanted(wait.reason) else { continue }
            if let title = transcript.flatMap(AttentionTranscript.title) { titles[wait.session] = title }
            post(wait, title: titles[wait.session])
        }
        publish()
    }

    /// Hides the session's banner and list entry until it waits again (for example, after it was answered
    /// somewhere the hooks cannot see).
    func dismiss(_ session: String) {
        tracker.waiting[session] = nil
        publish()
    }

    private func publish() {
        // Banners for waits that ended are withdrawn.
        banners.dismissAll(except: Set(tracker.waiting.values.map(Self.identifier)))
        let sorted = tracker.waiting.values.sorted { $0.since < $1.since }
        if sorted != waiting { waiting = sorted }
        save()
    }

    private func wanted(_ reason: WaitingSession.Reason) -> Bool {
        switch reason {
        case .permission: flag(Self.permissionKey)
        case .question, .plan: flag(Self.questionKey)
        case .finished: flag(Self.finishedKey)
        }
    }

    /// The project and session a wait belongs to, for display.
    func describe(_ wait: WaitingSession) -> (project: String, title: String) {
        let folder = ProjectGrouping.folder(fromCwd: wait.cwd)
        let project = ProjectGrouping(rules: rules).place(folder).project
        if titles[wait.session] == nil { titles[wait.session] = AttentionTranscript.read(wait.transcript).flatMap(AttentionTranscript.title) }
        return (project, titles[wait.session] ?? (folder as NSString).lastPathComponent)
    }

    private var rules: [ProjectRule] {
        defaults.data(forKey: TokenStats.rulesKey).flatMap { try? JSONDecoder().decode([ProjectRule].self, from: $0) } ?? []
    }

    private static func identifier(_ wait: WaitingSession) -> String {
        "attention-\(wait.session)-\(Int(wait.since.timeIntervalSince1970))"
    }

    private func post(_ wait: WaitingSession, title: String?) {
        let folder = ProjectGrouping.folder(fromCwd: wait.cwd)
        let project = ProjectGrouping(rules: rules).place(folder).project
        let reason = wait.reasonText.prefix(1).uppercased() + wait.reasonText.dropFirst()
        let session = wait.session, cwd = wait.folder
        banners.show(id: Self.identifier(wait), title: "Input needed · \(project)",
                     body: reason + ": " + (title ?? (folder as NSString).lastPathComponent),
                     open: { Self.open(cwd: cwd) }, close: { [weak self] in self?.dismiss(session) })
        Self.playSound(defaults.string(forKey: Self.soundKey) ?? Self.defaultSound)
    }

    static func playSound(_ name: String) { AlertSound.play(name) }

    /// Brings forward the VS Code window that has this folder open (VS Code reuses it rather than opening a new one).
    static func open(cwd: String) {
        guard !cwd.isEmpty else { return }
        let folder = URL(fileURLWithPath: cwd)
        let workspace = NSWorkspace.shared
        guard let editor = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92"]
            .lazy.compactMap(workspace.urlForApplication(withBundleIdentifier:)).first else { workspace.open(folder); return }
        workspace.open([folder], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(tracker) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}
