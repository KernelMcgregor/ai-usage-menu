import Darwin
import Foundation

/// A user rule that renames or merges projects, like "ethyra-*" → "Ethyra" or "newsroom" → "Open Newsroom".
struct ProjectRule: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// A folder name or path pattern; * and ? work as wildcards and case is ignored.
    var pattern: String
    var project: String
}

/// Turns the folder Claude Code ran in into a project and a repo.
/// ~/Downloads/ethyra/ethyra-intelligence-backend/app → project "ethyra", repo "ethyra-intelligence-backend".
struct ProjectGrouping: Equatable, Sendable {
    var rules: [ProjectRule] = []

    /// Folders that hold projects rather than being one.
    static let containers: Set<String> = ["Downloads", "code", "Code", "Developer", "Projects", "projects", "Documents", "Desktop",
                                          "src", "dev", "GitHub", "github", "repos", "workspace", "Sites"]
    /// Folders inside a project that are part of its top level, not a separate repo.
    static let notRepos: Set<String> = ["src", "apps", "app", "packages", "lib", "libs", "services", "scripts", "docs"]
    static let scratch = "Scratch"

    struct Place: Equatable, Sendable {
        let project: String
        /// nil for work in the project's own top folder.
        let repo: String?
    }

    func place(_ folder: String) -> Place {
        let automatic = Self.automatic(folder)
        for rule in rules where !rule.pattern.isEmpty && !rule.project.isEmpty {
            if Self.matches(rule.pattern, automatic.project) || Self.matches(rule.pattern, folder)
                || automatic.repo.map({ Self.matches(rule.pattern, $0) }) == true {
                return Place(project: rule.project, repo: automatic.repo)
            }
        }
        return automatic
    }

    static func automatic(_ folder: String) -> Place {
        if folder == "~" { return Place(project: "Home folder", repo: nil) }
        if folder == scratch || folder == "Unknown" { return Place(project: folder, repo: nil) }
        let parts = folder.split(separator: "/").map(String.init).filter { $0 != "~" }
        if let index = parts.firstIndex(where: { containers.contains($0) }), index + 1 < parts.count {
            let project = parts[index + 1]
            let next = index + 2 < parts.count ? parts[index + 2] : nil
            let repo = next.flatMap { $0.hasPrefix(".") || notRepos.contains($0) ? nil : $0 }
            return Place(project: project, repo: repo)
        }
        return Place(project: parts.last ?? folder, repo: nil)
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        fnmatch(pattern, text, FNM_CASEFOLD) == 0
    }

    // MARK: Folder from a transcript's working directory

    /// The folder a message belongs to, with the home folder shown as ~. Claude Code's own worktrees and
    /// scratch folders count toward the project they were made for.
    static func folder(fromCwd cwd: String?, home: String = NSHomeDirectory(),
                       isDirectory: (String) -> Bool = { path in
                           var directory: ObjCBool = false
                           return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
                       }) -> String {
        guard var path = cwd, !path.isEmpty else { return "Unknown" }
        if let worktree = path.range(of: "/.claude/worktrees/") { path = String(path[..<worktree.lowerBound]) }
        // A scratch folder like /private/tmp/claude-501/-Users-me-Downloads-ethyra/<session>/scratchpad
        // names the project it was made for, with / written as -.
        if path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/") || path == "/private/tmp" || path == "/tmp" {
            guard let encoded = path.split(separator: "/").first(where: { $0.hasPrefix("-") }),
                  let decoded = decode(String(encoded), isDirectory: isDirectory) else { return scratch }
            path = decoded
        }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// Turns "-Users-me-Downloads-ethyra" back into a path, using the folders that exist to tell a / from a -.
    static func decode(_ encoded: String, isDirectory: (String) -> Bool) -> String? {
        let pieces = encoded.split(separator: "-", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard var current = pieces.first, !current.isEmpty else { return nil }
        var path = ""
        for piece in pieces.dropFirst() {
            if isDirectory(path + "/" + current) {
                path += "/" + current
                current = piece
            } else {
                current += "-" + piece
            }
        }
        path += "/" + current
        return isDirectory(path) ? path : nil
    }
}
