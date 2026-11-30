import Foundation

/// Which project folder on this Mac holds a repository (`owner/name`, the path a pull request names), for the project
/// badge on a pull request's state mark. Your favorite and recent projects are read once each, off the main thread, by
/// their remote; a project added later is read on the next ask after a minute.
@MainActor
final class RepositoryProjects: ObservableObject {
    static let shared = RepositoryProjects()

    /// Lower-cased repository path → the first project folder found for it.
    private var folders: [String: String] = [:]
    /// Folders already read, with or without a remote, so a list that redraws reads none again.
    private var read = Set<String>()
    private var lastScan: Date?
    private var scanning = false
    /// Only a finished scan bumps it, which redraws the badges.
    @Published private var version = 0
    private static let rescanAfter: TimeInterval = 60

    /// The project folder for `repository`; nil until the first scan is done, or when it is not on this Mac.
    func folder(for repository: String) -> String? {
        scanIfDue()
        return folders[repository.lowercased()]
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
            var found: [(String, String)] = []
            if let git = GitService.shared {
                for folder in candidates where FileManager.default.fileExists(atPath: folder) {
                    if let path = SourceForge.repository(remoteURL: git.remoteURL(folder))?.path {
                        found.append((path.lowercased(), folder))
                    }
                }
            }
            await MainActor.run {
                self.read.formUnion(candidates)
                var changed = false
                // Favorites come first in the list, so they win over a recent clone of the same repository.
                for (repository, folder) in found where self.folders[repository] == nil {
                    self.folders[repository] = folder
                    changed = true
                }
                self.scanning = false
                if changed { self.version += 1 }
            }
        }
    }
}
