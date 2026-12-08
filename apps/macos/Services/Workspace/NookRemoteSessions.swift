import Foundation

// The sessions that run in Nook on another computer (a machine added with its code, `NookMachines`), as rows of this
// Mac's Agents list. They come over that computer's live connection (`NookMachineLinks`) as the phone gets them
// (`SessionDigest`), and the Mac drives them over it: as t3code's clients drive the agents its server runs, nothing
// runs here and nothing goes over SSH. Foundation only, so the tests use it as it is.

/// A remote session's id in the list: "nook:<machine pairing id>:<session id there>".
enum NookRemoteSessionID {
    static let prefix = "nook:"

    static func make(machine: String, session: String) -> String { prefix + machine + ":" + session }

    /// The machine and the session of a list id; nil for any other kind of row. The pairing id has no colon, the
    /// session id may ("run:<uuid>" on a Mac).
    static func parse(_ id: String) -> (machine: String, session: String)? {
        guard id.hasPrefix(prefix) else { return nil }
        let rest = id.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let machine = String(rest[..<colon])
        let session = String(rest[rest.index(after: colon)...])
        guard !machine.isEmpty, !session.isEmpty else { return nil }
        return (machine, session)
    }
}

/// One remote session as the list and its page need it.
struct NookRemoteSession: Equatable, Identifiable, Sendable {
    /// Where the list puts it, as for a session on this Mac.
    enum Status: Equatable, Sendable { case waiting, input, failed, limited, working, idle, finished }

    /// The list id (`NookRemoteSessionID`).
    let id: String
    let machineID: String
    let machineName: String
    let digest: SessionDigest

    var status: Status { Self.status(digest) }

    /// What `attention` and the open items say: an approval before a question, then the agent's own state.
    static func status(_ digest: SessionDigest) -> Status {
        if digest.items.contains(where: { $0.kind == .approval }) || digest.attention == "approval" { return .waiting }
        if digest.items.contains(where: { $0.kind == .question }) || digest.attention == "input" { return .input }
        switch digest.attention {
        case "failed": return .failed
        case "limited": return .limited
        case "working": return .working
        case "ready", "finished": return .finished
        default: return .idle
        }
    }

    /// Its folder's name, as the row shows the project.
    var folderName: String {
        if let project = digest.project, !project.isEmpty { return project }
        // A Windows computer sends its own paths, with backslashes.
        let name = digest.folder.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return name.isEmpty ? digest.folder : name
    }

    var title: String { digest.title.isEmpty ? folderName : digest.title }

    var updated: Date { Date(timeIntervalSince1970: digest.updated) }

    /// The first approval or question that waits, the one the page shows on top.
    var pending: SessionDigest.Item? { digest.items.first }

    /// Every session on every machine that is not offline, newest first per machine; the machines in name order.
    static func all(states: [String: NookMachineLinkState], names: [String: String]) -> [NookRemoteSession] {
        // An offline machine's sessions are left out: what it last said may no longer be true, and nothing reaches them.
        states.keys.filter { states[$0]?.phase != .offline }.sorted { (names[$0] ?? $0) < (names[$1] ?? $1) }
            .flatMap { machine -> [NookRemoteSession] in
            let name = names[machine] ?? machine
            return (states[machine]?.sessions ?? []).sorted { $0.updated > $1.updated }.map {
                NookRemoteSession(id: NookRemoteSessionID.make(machine: machine, session: $0.id),
                                  machineID: machine, machineName: name, digest: $0)
            }
        }
    }
}

/// A new session on another computer from what the composer chose here: that computer offers its own agents and the
/// folders it works in (`LaunchOptions`, `options`), so each choice is matched to one of those, or left to its default.
enum NookRemoteLaunch {
    /// The choices that matter there; the rest (accounts, MCP servers, worktree roots) belong to this Mac.
    struct Choice: Equatable, Sendable {
        var agent: String
        var model: String = ""
        var plan = false
        var worktree = false
        var permission: String? = nil
        var effort: String? = nil
        /// The folder typed or found for that computer, its path there.
        var folder = ""
        /// This Mac's project, whose name may match a folder there.
        var localProject = ""
        var task: String
    }

    /// The project there: the folder chosen for it (its path, or its name), else one named as this Mac's project, else
    /// that computer's default. Nil when it offers none.
    static func project(_ choice: Choice, in options: LaunchOptions) -> LaunchOptions.Project? {
        func key(_ path: String) -> String {
            var text = path.replacingOccurrences(of: "\\", with: "/").lowercased()
            while text.hasSuffix("/") { text.removeLast() }
            return text
        }
        func name(_ path: String) -> String { key(path).split(separator: "/").last.map(String.init) ?? "" }
        let folder = choice.folder.trimmingCharacters(in: .whitespaces)
        if !folder.isEmpty, folder != "~" {
            if let exact = options.projects.first(where: { key($0.path) == key(folder) }) { return exact }
            if let named = options.projects.first(where: { $0.name.lowercased() == name(folder) || name($0.path) == name(folder) }) {
                return named
            }
        }
        let local = name(choice.localProject)
        if !local.isEmpty,
           let named = options.projects.first(where: { $0.name.lowercased() == local || name($0.path) == local }) {
            return named
        }
        return options.projects.first { $0.path == options.defaultProject } ?? options.projects.first
    }

    /// What `start` sends; nil when that computer offers no agent or no folder. A choice it does not offer is left out,
    /// so it keeps its own default.
    static func request(_ choice: Choice, options: LaunchOptions) -> LaunchRequest? {
        guard let agent = options.agents.first(where: { $0.id == choice.agent })
                ?? options.agents.first(where: { $0.id == options.defaultAgent }) ?? options.agents.first,
              let project = project(choice, in: options) else { return nil }
        let model = agent.models?.contains(where: { $0.id == choice.model }) == true ? choice.model : nil
        var request = LaunchRequest(agent: agent.id, project: project.path, task: choice.task, title: nil,
                                    plan: choice.plan && agent.canPlan, worktree: choice.worktree && project.canWorktree,
                                    model: model)
        if let permission = choice.permission, agent.permissions?.contains(where: { $0.id == permission }) == true {
            request.permission = permission
        }
        if let effort = choice.effort, agent.efforts?.contains(where: { $0.id == effort }) == true { request.effort = effort }
        return request
    }
}
