import Foundation

/// A command from a project's `nook.json` that you allowed to run by itself in that project.
struct TrustedProjectCommand: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// The project it is allowed in (`ProjectScriptTrust.projectKey`).
    var project: String
    /// The exact command text, as `nook.json` has it (trimmed, as `ProjectScripts.parse` reads it).
    var command: String
    var approvedAt: Date

    var id: String { project + "\u{0}" + command }
}

/// Which `nook.json` commands may run by themselves (the setup scripts of a new worktree, `runOnSettle`): only the exact
/// commands you allowed before in that same project. A cloned repository can put anything in its `nook.json`, so a
/// command Nook has not seen you allow waits for you (`ProjectScriptApprovals`); one that changed by a single character
/// is a new command and asks again. A command you typed yourself (the session panel's "Add script") counts as allowed.
///
/// Kept in the user defaults, outside every repository: a repository cannot allow its own commands.
@MainActor
final class ProjectScriptTrust: ObservableObject {
    static let shared = ProjectScriptTrust()

    /// Every allowed command, oldest first.
    @Published private(set) var entries: [TrustedProjectCommand]
    private let defaults: UserDefaults
    private static let defaultsKey = "workspace.trustedProjectCommands"
    /// Enough for every project you work in; the oldest go first.
    private static let limit = 2000

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode([TrustedProjectCommand].self, from: data) {
            entries = stored
        } else {
            entries = []
        }
    }

    /// Whether `command` may run by itself in `project` (a key from `projectKey`).
    func isTrusted(_ command: String, project: String) -> Bool {
        let command = Self.normalized(command)
        guard !command.isEmpty, !project.isEmpty else { return false }
        return entries.contains { $0.project == project && $0.command == command }
    }

    /// The scripts of `scripts` that still need your yes in `project`.
    func untrusted(_ scripts: [ProjectScript], project: String) -> [ProjectScript] {
        scripts.filter { !isTrusted($0.command, project: project) }
    }

    /// Allows these exact commands in `project` from now on.
    func approve(_ commands: [String], project: String, now: Date = Date()) {
        guard !project.isEmpty else { return }
        var next = entries
        for command in commands.map(Self.normalized) where !command.isEmpty {
            guard !next.contains(where: { $0.project == project && $0.command == command }) else { continue }
            next.append(TrustedProjectCommand(project: project, command: command, approvedAt: now))
        }
        if next.count > Self.limit { next.removeFirst(next.count - Self.limit) }
        save(next)
    }

    /// The commands allowed in `project`, newest first.
    func entries(project: String) -> [TrustedProjectCommand] {
        entries.filter { $0.project == project }.sorted { $0.approvedAt > $1.approvedAt }
    }

    func revoke(_ entry: TrustedProjectCommand) {
        save(entries.filter { $0.id != entry.id })
    }

    func revokeAll(project: String) {
        save(entries.filter { $0.project != project })
    }

    private func save(_ next: [TrustedProjectCommand]) {
        guard next != entries else { return }
        entries = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// The text compared: the command as `nook.json` gives it, without the whitespace around it. Nothing else is
    /// folded, so any change inside the command makes it a new one.
    nonisolated static func normalized(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The project a folder belongs to, for the trust list: the repository's own checkout, also from one of its worktrees
    /// (a worktree's `.git` is a file naming `<checkout>/.git/worktrees/<name>`), so a command you allowed once counts in
    /// every worktree of that project. Outside a repository, the folder itself. Symlinks are resolved, so one project
    /// has one key. Reads only `.git`; never runs git.
    nonisolated static func projectKey(folder: String) -> String {
        guard !folder.isEmpty else { return "" }
        let fm = FileManager.default
        let start = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        var url = start
        for _ in 0..<32 {
            let git = url.appendingPathComponent(".git")
            var isFolder: ObjCBool = false
            if fm.fileExists(atPath: git.path, isDirectory: &isFolder) {
                if !isFolder.boolValue, let checkout = checkout(gitFile: git, in: url) { return checkout }
                return clean(url.path)
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return clean(start.path)
    }

    /// The checkout a worktree's `.git` file points into; nil for anything else (a submodule's `.git/modules`).
    private nonisolated static func checkout(gitFile: URL, in folder: URL) -> String? {
        guard let text = try? String(contentsOf: gitFile, encoding: .utf8) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return nil }
        var target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !target.hasPrefix("/") { target = folder.appendingPathComponent(target).path }
        let resolved = URL(fileURLWithPath: target).standardizedFileURL.resolvingSymlinksInPath().path
        guard let range = resolved.range(of: "/.git/worktrees/") else { return nil }
        return clean(String(resolved[..<range.lowerBound]))
    }

    private nonisolated static func clean(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
