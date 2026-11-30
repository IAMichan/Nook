import Foundation

/// Which project folder on this Mac holds a repository (`owner/name`, the path a pull request names), for the project
/// badge on a pull request's state mark. Your favorite and recent projects are read once each, off the main thread, by
/// their remote; a project added later is read on the next ask after a minute.
///
/// A remote can keep a repository's old name: GitHub redirects it after a rename or a transfer, so git never complains.
/// When a pull request finds no folder, the GitHub remotes not asked yet are asked for their current name once
/// (`GitHubPullRequests.currentName`), and each folder is then found under both names.
@MainActor
final class RepositoryProjects: ObservableObject {
    static let shared = RepositoryProjects()

    /// Lower-cased repository path → the first project folder found for it.
    private var folders: [String: String] = [:]
    /// Folders already read, with or without a remote, so a list that redraws reads none again.
    private var read = Set<String>()
    private var lastScan: Date?
    private var scanning = false
    /// Folders with a github.com remote whose current name GitHub was not asked yet, in scan order, with that remote's
    /// path. Only asked when a pull request misses, so a list whose projects all match costs GitHub nothing.
    private var unrenamed: [(folder: String, repository: String)] = []
    private var lastRenameCheck: Date?
    private var checkingRenames = false
    /// Only a finished scan or rename check bumps it, which redraws the badges.
    @Published private var version = 0
    private static let rescanAfter: TimeInterval = 60

    /// The project folder for `repository`; nil until the first scan is done, or when it is not on this Mac.
    func folder(for repository: String) -> String? {
        scanIfDue()
        if let folder = folders[repository.lowercased()] { return folder }
        checkRenamesIfDue()
        return nil
    }

    private func scanIfDue() {
        guard !scanning else { return }
        if let lastScan, Date().timeIntervalSince(lastScan) < Self.rescanAfter { return }
        let settings = AppModel.shared.workspace.settings
        let candidates = (settings.favoriteProjects + settings.recentProjects).filter { !read.contains($0) }
        lastScan = Date()
        guard !candidates.isEmpty else { return }
        scanning = true
        Task.detached(priority: .utility) {
            var found: [(repository: String, folder: String, github: Bool)] = []
            if let git = GitService.shared {
                for folder in candidates where FileManager.default.fileExists(atPath: folder) {
                    if let remote = SourceForge.repository(remoteURL: git.remoteURL(folder)) {
                        found.append((remote.path.lowercased(), folder, remote.host == .github && remote.hostName == "github.com"))
                    }
                }
            }
            await MainActor.run {
                self.read.formUnion(candidates)
                self.scanning = false
                self.unrenamed += found.filter(\.github).map { ($0.folder, $0.repository) }
                // Favorites come first in the list, so they win over a recent clone of the same repository.
                if self.add(found.map { ($0.repository, $0.folder) }) { self.version += 1 }
            }
        }
    }

    /// Asks GitHub for the current name of every remote not asked yet, at most once a minute, after the first scan.
    private func checkRenamesIfDue() {
        guard !scanning, !checkingRenames, !unrenamed.isEmpty else { return }
        if let lastRenameCheck, Date().timeIntervalSince(lastRenameCheck) < Self.rescanAfter { return }
        let asked = unrenamed
        unrenamed = []
        lastRenameCheck = Date()
        checkingRenames = true
        Task.detached(priority: .utility) {
            var renamed: [(String, String)] = []
            var unanswered: [(folder: String, repository: String)] = []
            for entry in asked {
                // Not signed in or low on the limit: asked again on a later miss. A repository no account can see is
                // not asked again.
                guard GitHubPullRequests.isAvailable, ForgeRateBudget.shared.allowsBackground() else {
                    unanswered.append(entry)
                    continue
                }
                if let current = await GitHubPullRequests.currentName(repo: entry.repository)?.lowercased(),
                   current != entry.repository {
                    renamed.append((current, entry.folder))
                }
            }
            await MainActor.run {
                self.unrenamed = unanswered + self.unrenamed
                self.checkingRenames = false
                if self.add(renamed) { self.version += 1 }
            }
        }
    }

    /// Adds folders under repositories that have none yet; whether any was added.
    private func add(_ pairs: [(String, String)]) -> Bool {
        var changed = false
        for (repository, folder) in pairs where folders[repository] == nil {
            folders[repository] = folder
            changed = true
        }
        return changed
    }
}
