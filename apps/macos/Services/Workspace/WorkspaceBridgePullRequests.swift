import Foundation

// The arguments of the bridge's pull request tools beyond creating, watching and reading one: the failed CI's logs
// (`pull_request_ci_logs`), running failed CI again (`pull_request_rerun_checks`), changing a pull request
// (`pull_request_update`), and where `pull_request_create` opens from. Foundation only, so tests can use it.

/// `pull_request_update`: one change to a pull request, mapped onto the forge actions the pull request page sends.
enum BridgePullRequestUpdate {
    enum Action: Equatable, Sendable {
        case addLabels([String])
        case removeLabels([String])
        case ready
        case draft
        case requestReviewers([String])
        case merge(PullRequestMergeMethod?)
        case close

        /// Merging or closing cannot be taken back by the agent: always the user's decision, whatever the session's rights.
        var isDestructive: Bool {
            switch self {
            case .merge, .close: return true
            case .addLabels, .removeLabels, .ready, .draft, .requestReviewers: return false
            }
        }

        /// In English, for the agent's answer and the action log; the approval card says it in the user's language
        /// (`WorkspaceBridge.approvalLine`).
        var summary: String {
            switch self {
            case .addLabels(let labels): return "add labels: " + labels.joined(separator: ", ")
            case .removeLabels(let labels): return "remove labels: " + labels.joined(separator: ", ")
            case .ready: return "mark ready for review"
            case .draft: return "convert to draft"
            case .requestReviewers(let people): return "request reviews from " + people.map { "@" + $0 }.joined(separator: ", ")
            case .merge(let method): return "merge" + (method.map { " (\($0.rawValue))" } ?? "")
            case .close: return "close"
            }
        }
    }

    static let actions = ["add_labels", "remove_labels", "ready", "draft", "request_reviewers", "merge", "close"]

    static var properties: [String: Any] {
        var properties = BridgePullRequestTarget.properties
        properties["action"] = ["type": "string", "enum": actions, "description": "merge and close always need the user's approval."]
        properties["labels"] = ["type": "array", "items": ["type": "string"], "description": "With add_labels/remove_labels."]
        properties["reviewers"] = ["type": "array", "items": ["type": "string"], "description": "With request_reviewers: logins."]
        properties["method"] = ["type": "string", "enum": PullRequestMergeMethod.allCases.map(\.rawValue),
                                "description": "With merge (default: the user's choice)."]
        return properties
    }

    static func parse(_ arguments: [String: Any]) -> Result<Action, BridgeArgumentError> {
        guard let name = BridgeArgs.string(arguments["action"]) else {
            return .failure(BridgeArgumentError("Pass action: " + actions.joined(separator: ", ") + "."))
        }
        switch name.lowercased() {
        case "add_labels", "remove_labels":
            let labels = strings(arguments["labels"])
            guard !labels.isEmpty else { return .failure(BridgeArgumentError("Pass labels: the label names.")) }
            return .success(name.lowercased() == "add_labels" ? .addLabels(labels) : .removeLabels(labels))
        case "ready": return .success(.ready)
        case "draft": return .success(.draft)
        case "request_reviewers":
            // Forge-neutral here: GitLab's "anna.b" is not a GitHub login; the forge's own action checks the names.
            let people = PullRequestAction.reviewerNames(strings(arguments["reviewers"]))
            guard !people.isEmpty else { return .failure(BridgeArgumentError("Pass reviewers: their logins.")) }
            return .success(.requestReviewers(people))
        case "merge":
            guard let raw = BridgeArgs.string(arguments["method"]) else { return .success(.merge(nil)) }
            guard let method = PullRequestMergeMethod(rawValue: raw.lowercased()) else {
                return .failure(BridgeArgumentError("method must be merge, squash or rebase."))
            }
            return .success(.merge(method))
        case "close": return .success(.close)
        default:
            return .failure(BridgeArgumentError("Unknown action \"\(name)\". Use " + actions.joined(separator: ", ") + "."))
        }
    }

    /// The forge actions for everything but a merge (which has a call of its own), or why this forge or this pull request
    /// cannot take it now. Labels it already has (or lacks) are left out, so a repeated call changes nothing.
    /// `gitHub`: the pull request is on GitHub, whose reviewer names are checked as logins before the approval card, so
    /// the card and the result never name a reviewer the request would leave out.
    static func forgeActions(_ action: Action, detail: PullRequestDetail, gitHub: Bool = false) -> Result<[PullRequestAction], BridgeArgumentError> {
        let open = detail.state == .open || detail.state == .draft
        switch action {
        case .merge(let method):
            // A method asked for by name and not allowed is refused before the approval card, not swapped for another.
            if let method, !detail.methods.contains(method) {
                return .failure(BridgeArgumentError("This pull request cannot be merged with \(method.rawValue); it allows "
                                                    + detail.methods.map(\.rawValue).joined(separator: ", ") + ". Leave method out for the user's choice."))
            }
            return .success([])
        case .close:
            guard open else { return .failure(BridgeArgumentError("The pull request is already \(detail.state.rawValue).")) }
            return .success([.close])
        case .addLabels(let labels):
            guard detail.features.labels else { return .failure(unsupported("labels")) }
            let have = Set(detail.labels.map { $0.lowercased() })
            let missing = labels.filter { !have.contains($0.lowercased()) }
            return .success(missing.isEmpty ? [] : [.addLabels(missing)])
        case .removeLabels(let labels):
            guard detail.features.labels else { return .failure(unsupported("labels")) }
            let have = Set(detail.labels.map { $0.lowercased() })
            return .success(labels.filter { have.contains($0.lowercased()) }.map { .removeLabel($0) })
        case .ready:
            guard detail.features.draft else { return .failure(unsupported("drafts")) }
            guard detail.state == .draft else { return .failure(BridgeArgumentError("The pull request is not a draft (\(detail.state.rawValue)).")) }
            return .success([.markReady(nodeID: detail.nodeID)])
        case .draft:
            guard detail.features.draft else { return .failure(unsupported("drafts")) }
            guard detail.state == .open else { return .failure(BridgeArgumentError("Only an open pull request can become a draft (it is \(detail.state.rawValue)).")) }
            return .success([.markDraft(nodeID: detail.nodeID)])
        case .requestReviewers(let people):
            guard detail.features.reviewers else { return .failure(unsupported("requesting reviewers")) }
            guard open else { return .failure(BridgeArgumentError("The pull request is \(detail.state.rawValue).")) }
            if gitHub {
                let logins = Set(PullRequestAction.logins(people).map { $0.lowercased() })
                let invalid = people.filter { !logins.contains($0.lowercased()) }
                guard invalid.isEmpty else {
                    return .failure(BridgeArgumentError("Not GitHub logins: " + invalid.joined(separator: ", ")
                                                        + ". A login has only letters, digits and \"-\" (at most 39)."))
                }
            }
            return .success([.requestReviewers(people)])
        }
    }

    private static func unsupported(_ what: String) -> BridgeArgumentError {
        BridgeArgumentError("This forge's API does not offer \(what), so Nook cannot do it here.")
    }

    /// Strings as agents send a list: an array, or one comma-separated string.
    static func strings(_ value: Any?) -> [String] {
        let items: [String]
        if let array = value as? [Any] {
            items = array.compactMap { $0 as? String }
        } else if let text = value as? String {
            items = text.components(separatedBy: ",")
        } else {
            items = []
        }
        var seen = Set<String>()
        return items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 100 && seen.insert($0.lowercased()).inserted }
    }
}

/// Whose pull request it is: one of the repository the agent's folder pushes to (its remote, on the same forge host),
/// whose head branch lives in that same repository (not a fork) and is the branch that folder is on, is its own. The
/// approval card for a change to any other pull request is shown in red; every change still asks the user. A branch of the same name in another repository, or a head whose repository the forge does not name (a deleted
/// fork, an Azure fork), is someone else's.
enum BridgePullRequestOwnership {
    /// `callerRepository` and `pullRequestRepository` are `RemoteRepository.key`s ("host/path", lower case);
    /// `headRepository` is the path of the repository the head branch lives in, as the forge reports it.
    static func isOwn(headBranch: String, headOwner: String?, headRepository: String?, callerBranch: String?,
                      callerRepository: String?, pullRequestRepository: String?) -> Bool {
        guard let callerBranch, !callerBranch.isEmpty, headOwner == nil,
              let callerRepository, !callerRepository.isEmpty, let pullRequestRepository,
              callerRepository.lowercased() == pullRequestRepository.lowercased(),
              let headRepository, !headRepository.isEmpty,
              let host = pullRequestRepository.split(separator: "/", maxSplits: 1).first,
              (host + "/" + headRepository).lowercased() == pullRequestRepository.lowercased() else { return false }
        return headBranch == callerBranch
    }

    /// Whether the caller's folder is one to read with git on this Mac: not a session on another machine (its folder is
    /// there) and not an assistant outside Nook (no folder, which would read whatever folder Nook itself runs in).
    static func readsLocalFolder(directory: String, remote: Bool) -> Bool {
        !remote && !directory.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A pull request link's repository as a `RemoteRepository.key`; nil when it is not one Nook reads.
    static func repositoryKey(of url: URL) -> String? {
        guard let ref = PullRequestRef.parse(url.absoluteString), let host = ref.hostName, let path = ref.repository else { return nil }
        return (host + "/" + path).lowercased()
    }
}

/// `pull_request_create` from another worktree of the same project than the caller's folder: a path or a branch,
/// accepted only when `git worktree list` of the caller's repository lists it.
enum BridgePullRequestSource {
    static let property: [String: Any] = ["type": "string", "description": "Open from another worktree of this repository: its path or branch (default: your folder)."]

    /// The worktree to open from, nil for the caller's own folder; an error for one that is not of this repository.
    static func resolve(_ requested: String?, worktrees: [GitWorktree], callerDirectory: String) -> Result<GitWorktree?, BridgeArgumentError> {
        guard let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty else { return .success(nil) }
        let wanted = normalize(requested)
        let usable = worktrees.filter { !$0.prunable }
        if let found = usable.first(where: { normalize($0.path) == wanted }) ?? usable.first(where: { $0.branch == requested }) {
            if normalize(found.path) == normalize(callerDirectory) { return .success(nil) }
            guard found.branch != nil else {
                return .failure(BridgeArgumentError("The worktree at \(found.path) is not on a branch (detached HEAD)."))
            }
            return .success(found)
        }
        let known = usable.map { tree in tree.branch.map { "\($0) (\(tree.path))" } ?? tree.path }
        return .failure(BridgeArgumentError("\"\(requested)\" is not a worktree of this repository. Its worktrees: " + known.joined(separator: ", ") + "."))
    }

    private static func normalize(_ path: String) -> String {
        guard path.hasPrefix("/") || path.hasPrefix("~") else { return path }
        var clean = (NSString(string: path).expandingTildeInPath as NSString).standardizingPath
        while clean.count > 1, clean.hasSuffix("/") { clean.removeLast() }
        return clean
    }
}
