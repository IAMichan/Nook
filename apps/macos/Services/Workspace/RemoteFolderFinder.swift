import Foundation

/// Finds this Mac's project on another machine, at whatever path it has there: picking a machine while a project is
/// open then lands in that project's folder over there, without typing it. One login asks the machine for the folder at
/// the same place under its home and for the folders with the project's name (a few levels deep, hidden folders and
/// Library skipped), each with its git remote; `pick` chooses among them. Not there at all: `clone` puts a clone of the
/// project's repository at the same place under that home.
enum RemoteFolderFinder {
    /// What is known about the project on this Mac.
    struct Project: Equatable, Sendable {
        /// The folder's own name ("nook").
        var name: String
        /// Its place under this Mac's home ("Code/nook"), nil when it is outside the home folder.
        var relativePath: String?
        /// Its origin repository ("github.com/owner/nook", lower case), nil without one.
        var repository: String?
        /// The origin URL as git has it, to clone from; nil without one.
        var remoteURL: String? = nil
    }

    /// What the machine said.
    enum Outcome: Equatable, Sendable {
        /// The project's folder there ("~/code/nook").
        case found(String)
        /// It answered, and none of its folders is clearly the project. `home`: $HOME there.
        case missing(home: String?)
        /// It did not answer.
        case unreachable
    }

    /// A folder the machine reported, with its origin repository key when it is a clone.
    struct Candidate: Equatable, Sendable {
        var path: String
        var repository: String?
    }

    /// The project at `path` on this Mac; nil for a folder that can not be looked for (the home folder or the root).
    static func project(at path: String, home: String = NSHomeDirectory(), remoteURL: String?) -> Project? {
        let folder = (path as NSString).standardizingPath
        let name = (folder as NSString).lastPathComponent
        let homeFolder = (home as NSString).standardizingPath
        guard !name.isEmpty, name != "/", folder != homeFolder else { return nil }
        var relative: String?
        if folder.hasPrefix(homeFolder + "/") { relative = String(folder.dropFirst(homeFolder.count + 1)) }
        let url = remoteURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Project(name: name, relativePath: relative, repository: repositoryKey(url),
                       remoteURL: (url?.isEmpty ?? true) ? nil : url)
    }

    /// "host/owner/repo" in lower case for a remote URL, so an https and an ssh clone of one repository are the same.
    static func repositoryKey(_ remoteURL: String?) -> String? {
        guard let url = remoteURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else { return nil }
        if let repo = RemoteRepository.detect(remoteURL: url) { return repo.key }
        return nil
    }

    /// The shell script the machine runs. `$1`: the name, `$2`: the place under the home folder (may be empty). Prints
    /// `H<tab>$HOME` first, then `D<tab>folder<tab>origin URL` per folder found. It runs in `sh` on macOS and Linux alike.
    static let script = #"""
    h=$HOME; printf 'H\t%s\n' "$h"
    emit() { u=$(git -C "$1" config --get remote.origin.url 2>/dev/null); printf 'D\t%s\t%s\n' "$1" "$u"; }
    if [ -n "$2" ] && [ -d "$h/$2" ]; then emit "$h/$2"; fi
    find "$h" -maxdepth 5 \( -name '.*' -o -name Library -o -name node_modules -o -name Applications -o -name snap \) -prune -o -type d -iname "$1" -print 2>/dev/null | head -n 40 | while IFS= read -r d; do emit "$d"; done
    true
    """#

    /// The arguments for `script`: the name with its wildcard characters escaped, so `find` matches it literally.
    static func arguments(for project: Project) -> [String] {
        var name = ""
        for character in project.name {
            if "*?[]\\".contains(character) { name.append("\\") }
            name.append(character)
        }
        return [name, project.relativePath ?? ""]
    }

    /// The home folder and the candidates from `script`'s output, each folder once.
    static func parse(_ output: String) -> (home: String?, candidates: [Candidate]) {
        var home: String?
        var candidates: [Candidate] = []
        var seen = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.first == "H", fields.count >= 2 {
                home = fields[1]
            } else if fields.first == "D", fields.count >= 2 {
                let path = (fields[1] as NSString).standardizingPath
                guard path.hasPrefix("/"), seen.insert(path).inserted else { continue }
                candidates.append(Candidate(path: path, repository: repositoryKey(fields.count >= 3 ? fields[2] : nil)))
            }
        }
        return (home, candidates)
    }

    /// The folder to use there, as "~/…" when it is under that home, or nil when none is clearly the project:
    /// 1. a clone of the same repository (the one at the same place under the home first, then the shortest path);
    /// 2. the folder at the same place under the home, unless it is a clone of another repository;
    /// 3. the one folder with the project's name that is not a clone of another repository.
    /// A project without a remote only matches folders without one: which repository a clone holds can not be checked.
    static func pick(_ candidates: [Candidate], for project: Project, home: String?) -> String? {
        let samePlace = home.flatMap { home in project.relativePath.map { ((home as NSString).appendingPathComponent($0) as NSString).standardizingPath } }
        // A clone of another repository is never the project, nor is any clone when the project has no remote to tell
        // which one it is; a folder without a remote may be, when the project has one.
        let possible = candidates.filter { candidate in
            guard let found = candidate.repository else { return true }
            return project.repository == found
        }
        let chosen: Candidate?
        if let wanted = project.repository, case let clones = possible.filter({ $0.repository == wanted }), !clones.isEmpty {
            chosen = clones.first { $0.path == samePlace } ?? clones.min { $0.path.count < $1.path.count }
        } else if let place = possible.first(where: { $0.path == samePlace }) {
            chosen = place
        } else {
            let named = possible.filter { ($0.path as NSString).lastPathComponent.lowercased() == project.name.lowercased() }
            chosen = named.count == 1 ? named[0] : nil
        }
        guard let path = chosen?.path else { return nil }
        return shortened(path, home: home)
    }

    /// "/home/me/code/app" as "~/code/app" on a machine whose home is /home/me.
    static func shortened(_ path: String, home: String?) -> String {
        guard let home = home.map({ ($0 as NSString).standardizingPath }), home.hasPrefix("/"), home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
        return path
    }

    /// Asks `machine` for the project's folder there. Synchronous: call off the main thread.
    static func find(_ project: Project, on machine: RemoteMachine, password: String?) -> Outcome {
        let target = RemoteTarget(machine: machine, directory: "~")
        let arguments = RemoteLaunch.run("sh", ["-c", script, "nook-find"] + self.arguments(for: project), target: target,
                                         directory: nil, password: password)
        guard let output = try? ProcessRunner.run(RemoteLaunch.ssh, arguments,
                                                  environment: RemoteLaunch.environment(for: target, password: password), timeout: 25),
              output.status == 0, !output.timedOut else { return .unreachable }
        let parsed = parse(output.stdout)
        if let folder = pick(parsed.candidates, for: project, home: parsed.home) { return .found(folder) }
        return .missing(home: parsed.home)
    }

    // MARK: Cloning

    /// Where a clone goes on a machine whose home is `home`: the same place under it as on this Mac, else straight
    /// under it by the project's name.
    static func cloneDestination(for project: Project, home: String) -> String {
        let place = project.relativePath ?? project.name
        return ((home as NSString).appendingPathComponent(place) as NSString).standardizingPath
    }

    /// The URLs to clone from, in order: the project's own, then the https address of the same repository, because a
    /// machine often has no SSH key for the forge while a public repository clones over https without one.
    static func cloneURLs(_ remoteURL: String) -> [String] {
        var urls = [remoteURL]
        if let repo = RemoteRepository.detect(remoteURL: remoteURL) {
            let https = repo.webOrigin + "/" + repo.path + ".git"
            if https.hasPrefix("https://"), !urls.contains(https), !remoteURL.hasPrefix("https://") { urls.append(https) }
        }
        return urls
    }

    /// Clones the project's repository on `machine` into `cloneDestination`; the folder there ("~/…") or git's error.
    /// Synchronous and possibly long (at most ten minutes): call off the main thread.
    static func clone(_ project: Project, on machine: RemoteMachine, home: String, password: String?) -> Result<String, CloneError> {
        guard let remoteURL = project.remoteURL, !home.isEmpty, home != "/" else { return .failure(CloneError(message: "")) }
        let destination = cloneDestination(for: project, home: home)
        let target = RemoteTarget(machine: machine, directory: "~")
        var message = ""
        for url in cloneURLs(remoteURL) {
            let arguments = RemoteLaunch.git(["clone", "--quiet", url, destination], target: target, directory: nil)
            guard let output = try? ProcessRunner.run(RemoteLaunch.ssh, arguments,
                                                      environment: RemoteLaunch.environment(for: target, password: password), timeout: 600) else { continue }
            if output.status == 0, !output.timedOut { return .success(shortened(destination, home: home)) }
            message = String(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
            // A folder already in the way: another URL would fail the same way.
            if message.contains("already exists") { break }
        }
        return .failure(CloneError(message: message))
    }

    struct CloneError: Error, Equatable {
        /// What git said, shortened; may be empty.
        var message: String
    }
}
