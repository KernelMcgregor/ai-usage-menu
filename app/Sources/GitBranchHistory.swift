import Foundation

// Which git branch a repo was on at a given time, for cost per branch.
// Reads: the repo's HEAD reflog (.git/logs/HEAD) and .git/HEAD, found by walking up from the folder
//   Claude Code ran in. Only checkout lines and timestamps are used.
// Runs: nothing (no git process). Writes: nothing. Sends: nothing.
//
// Claude Code records the branch of the folder a session started in, so a session started in a
// parent folder that isn't a repo logs "HEAD" for every repo it works in. The reflog fills that in.

struct GitBranchHistory {
    /// One branch switch: from this time on the repo was on `branch`.
    struct Switch: Equatable {
        let date: Date
        let from: String
        let branch: String
    }

    static let detached = "detached HEAD"

    private var repos: [String: (switches: [Switch], current: String?)] = [:]
    private var roots: [String: String?] = [:]
    private let home: String
    private let read: (String) -> String?

    init(home: String = NSHomeDirectory(), read: @escaping (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) {
        self.home = home
        self.read = read
    }

    /// Forget what was read, so the next lookups see new checkouts.
    mutating func reset() {
        repos.removeAll()
    }

    /// The branch the repo containing `folder` (a path, ~ for home) was on at `date`, or "" outside a repo.
    mutating func branch(folder: String, at date: Date) -> String {
        let path = folder.hasPrefix("~") ? home + folder.dropFirst() : folder
        guard let gitDir = gitDirectory(for: path) else { return "" }
        let history = repos[gitDir] ?? (read(gitDir + "/logs/HEAD").map(Self.switches) ?? [], read(gitDir + "/HEAD").flatMap(Self.currentBranch))
        repos[gitDir] = history
        return Self.branch(at: date, switches: history.switches, current: history.current)
    }

    static func branch(at date: Date, switches: [Switch], current: String?) -> String {
        if let last = switches.last(where: { $0.date <= date }) { return name(last.branch) }
        if let first = switches.first { return name(first.from) }
        return current ?? detached
    }

    /// "checkout: moving from main to feat/x" lines of a reflog, oldest first.
    static func switches(_ reflog: String) -> [Switch] {
        reflog.split(separator: "\n").compactMap { line in
            guard let tab = line.firstIndex(of: "\t") else { return nil }
            let message = line[line.index(after: tab)...]
            guard message.hasPrefix("checkout: moving from ") else { return nil }
            let names = message.dropFirst("checkout: moving from ".count).components(separatedBy: " to ")
            guard names.count == 2 else { return nil }
            // "<old> <new> Name <email> 1764000000 -0500" — the time is the second-to-last field.
            let fields = line[..<tab].split(separator: " ")
            guard fields.count >= 2, let seconds = Double(fields[fields.count - 2]) else { return nil }
            return Switch(date: Date(timeIntervalSince1970: seconds), from: names[0], branch: names[1])
        }
    }

    /// "ref: refs/heads/main" → "main"; a bare commit → detached.
    static func currentBranch(_ head: String) -> String? {
        let text = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("ref: refs/heads/") else { return text.isEmpty ? nil : detached }
        return String(text.dropFirst("ref: refs/heads/".count))
    }

    /// A commit id in a checkout line means a detached HEAD.
    private static func name(_ branch: String) -> String {
        let isCommit = branch.count >= 7 && branch.count <= 40 && branch.allSatisfy(\.isHexDigit)
        return isCommit ? detached : branch
    }

    /// The .git directory for a folder: a .git folder, or the one a worktree's .git file points to.
    private mutating func gitDirectory(for path: String) -> String? {
        if let known = roots[path] { return known }
        var found: String?
        var current = path
        while current.count > 1 && current != home {
            let dotGit = current + "/.git"
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isFolder) {
                if isFolder.boolValue {
                    found = dotGit
                } else if let pointer = read(dotGit), let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") {
                    let target = String(line.dropFirst("gitdir: ".count))
                    found = target.hasPrefix("/") ? target : current + "/" + target
                }
                break
            }
            current = (current as NSString).deletingLastPathComponent
        }
        roots[path] = found
        return found
    }
}
