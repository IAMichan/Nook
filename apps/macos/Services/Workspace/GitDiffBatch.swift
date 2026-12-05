import Foundation

/// Diffs read in one git process where Nook used to start one per question: the files of a change list with their lines
/// (`--raw --numstat` together), and the diff of every file of a turn at once.
extension GitService {
    /// `git diff --raw --numstat -z`: the changed files (as `--name-status` lists them) with the lines added and removed,
    /// from a single run. Git writes the raw records first (":modes objects status", then one path, or two for a rename
    /// or copy), then the numstat records.
    static func parseRawNumstat(_ text: String) -> [GitFileChange] {
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        var files: [GitFileChange] = []
        while index < fields.count, fields[index].hasPrefix(":") {
            let code = fields[index].split(separator: " ").last?.first ?? "M"
            index += 1
            var oldPath: String?
            if code == "R" || code == "C" {
                guard index < fields.count else { break }
                oldPath = fields[index]
                index += 1
            }
            guard index < fields.count else { break }
            let path = fields[index]
            index += 1
            let kind: GitChangeKind
            switch code {
            case "A": kind = .added
            case "D": kind = .deleted
            case "R": kind = .renamed
            case "C": kind = .copied
            case "T": kind = .typeChanged
            case "U": kind = .conflicted
            default: kind = .modified
            }
            files.append(GitFileChange(path: path, oldPath: oldPath, kind: kind, staged: false, unstaged: false))
        }
        let counts = parseNumstat(fields[min(index, fields.count)...].joined(separator: "\0"))
        for position in files.indices {
            if let count = counts[files[position].path] {
                files[position].added = count.added
                files[position].removed = count.removed
            }
        }
        return files
    }

    /// Each of `paths` between two snapshots, exactly as `diff(_:path:from:to:ignoreWhitespace:)` gives it for that file
    /// alone, in two git processes instead of one per file. A diff limited to one path never pairs it with another file as
    /// a rename, so the batch runs with `--no-renames`, and with `--no-relative` so its headers name repository paths
    /// whatever `diff.relative` says; each file's sections are then found by their header. A path the
    /// batch cannot place for certain (a quoted name, a folder, a path outside the repository) is read on its own.
    func diffs(_ directory: String, paths: [String], from: String, to: String?, ignoreWhitespace: Bool = false) throws -> [String] {
        guard paths.count > 1 else {
            return try paths.map { try diff(directory, path: $0, from: from, to: to, ignoreWhitespace: ignoreWhitespace) }
        }
        let single = { (path: String) in try self.diff(directory, path: path, from: from, to: to, ignoreWhitespace: ignoreWhitespace) }
        // Git's own patch, as the single read gives it: an external diff helper's text has no sections to place.
        var arguments = ["diff", "--no-color", "--no-ext-diff", "--no-renames", "--no-relative"] + (ignoreWhitespace ? ["-w"] : []) + [from]
        if let to { arguments.append(to) }
        arguments += ["--"] + paths
        guard let location = try? run(["rev-parse", "--show-toplevel", "--show-prefix"], in: directory),
              let batch = try? run(arguments, in: directory) else {
            return try paths.map(single)
        }
        let lines = location.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let toplevel = lines.first ?? ""
        let prefix = lines.count > 1 ? lines[1] : ""
        let placed = Self.placeDiffSections(batch, paths: paths.map {
            Self.repositoryPath($0, directory: directory, toplevel: toplevel, prefix: prefix)
        })
        return try paths.indices.map { try placed[$0] ?? single(paths[$0]) }
    }

    /// Splits a diff into its files' sections, each starting at a "diff --git " line (a line of a hunk always starts with
    /// a space, "+", "-" or "\"), keeping every byte.
    static func diffSections(_ text: String) -> [(header: String, body: String)] {
        var sections: [(header: String, body: String)] = []
        var start = text.startIndex
        var lineStart = text.startIndex
        var header: String?
        while lineStart < text.endIndex {
            // "\r\n" is one Character in Swift, so a CRLF line ends there too.
            let lineEnd = text[lineStart...].firstIndex { $0 == "\n" || $0 == "\r\n" } ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            if line.hasPrefix("diff --git ") {
                if let header { sections.append((header, String(text[start..<lineStart]))) }
                header = String(line)
                start = lineStart
            }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        if let header { sections.append((header, String(text[start...]))) }
        return sections
    }

    /// Each path's part of a batch diff (`diffs`): its sections in order, "" when it did not change, nil when the batch
    /// cannot say for certain. `paths` are relative to the repository root (nil: unknown).
    static func placeDiffSections(_ batch: String, paths: [String?]) -> [String?] {
        let sections = diffSections(batch)
        // Text before the first section is not git's patch (a helper's output): nothing can be placed for certain.
        let preamble = batch.prefix(batch.count - sections.reduce(0) { $0 + $1.body.count })
        guard preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return paths.map { _ in nil } }
        var claimed = Set<Int>()
        var result: [String?] = paths.map { path in
            guard let path else { return nil }
            let header = "diff --git a/\(path) b/\(path)"
            let mine = sections.indices.filter { sections[$0].header == header }
            claimed.formUnion(mine)
            return mine.isEmpty ? nil : mine.map { sections[$0].body }.joined()
        }
        // A path without a section did not change, if every section of the batch belongs to another path, its name is
        // one git writes as it is, and it can only name itself: a folder with a changed file inside, a wildcard or a
        // pathspec with magic also selects the sections other paths claimed, so it is read on its own.
        let complete = claimed.count == sections.count
        for index in paths.indices where result[index] == nil {
            guard complete, let path = paths[index], !needsQuoting(path), isExactFile(path) else { continue }
            let folder = path + "/"
            if !sections.contains(where: { $0.header.hasPrefix("diff --git a/" + folder) }) { result[index] = "" }
        }
        return result
    }

    /// Whether a pathspec can only be one file's own name: not the whole repository, no wildcard (`*`, `?`, `[`) and no
    /// magic (`:(…)`, `:!…`).
    static func isExactFile(_ path: String) -> Bool {
        !path.isEmpty && path != "." && !path.hasPrefix(":") && !path.contains(where: { "*?[".contains($0) })
    }

    /// Whether git writes `path` quoted in a diff header (core.quotePath): control characters, quotes, backslashes and
    /// anything outside ASCII.
    static func needsQuoting(_ path: String) -> Bool {
        path.unicodeScalars.contains { $0.value < 0x20 || $0.value >= 0x7f || $0 == "\"" || $0 == "\\" }
    }

    /// `path` (absolute, or relative to `directory`) relative to the repository root, as a diff header names it; nil when
    /// it is not inside the repository or cannot be placed.
    static func repositoryPath(_ path: String, directory: String, toplevel: String, prefix: String) -> String? {
        let relative: String
        let root = toplevel.hasSuffix("/") ? toplevel : toplevel + "/"
        let folder = directory.hasSuffix("/") ? directory : directory + "/"
        if path.hasPrefix("/") {
            if !toplevel.isEmpty, path.hasPrefix(root) {
                relative = String(path.dropFirst(root.count))
            } else if path.hasPrefix(folder) {
                relative = prefix + path.dropFirst(folder.count)
            } else {
                return nil
            }
        } else {
            relative = prefix + path
        }
        var parts: [Substring] = []
        for part in relative.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(part)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }
}
