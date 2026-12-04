import SwiftUI

/// What a session takes from Nook's MCP servers and its skills (`SessionMCP`), in the footer of the model picker beside
/// access: a new session, a running one and a project's defaults hand it their values, so every agent shows the same
/// choices, each only where its agent takes them.
struct SessionMCPChoice {
    struct Server: Identifiable, Equatable {
        var id: String
        var name: String
        /// The logo's site (`SourceBrand.mcpDomain`).
        var site: String?
        /// Signs in with OAuth: the agent signs in itself.
        var signsIn: Bool
    }

    /// Nook's MCP servers that are on (Settings › Connections › MCP).
    var servers: [Server]
    var selection: SessionMCPSelection
    /// The agent takes servers here (not Pi, not a session on another machine).
    var serversOffered: Bool
    /// The agent can leave its own servers out (`ExclusiveMCPDelivery`).
    var exclusiveOffered: Bool
    /// A change waits for the agent's next start (a running session whose agent is open).
    var appliesLater = false
    /// Restarts the agent now, when it may (between turns); nil hides the button.
    var restart: (() -> Void)? = nil
    /// The skills the agent can use here, read when the panel opens.
    var loadSkills: () -> [String] = { [] }
    var change: (SessionMCPSelection) -> Void

    static func servers(_ configs: [MCPServerConfig]) -> [Server] {
        configs.filter(\.enabled).map {
            Server(id: $0.id, name: $0.name, site: SourceBrand.mcpDomain(name: $0.name, transport: $0.transport), signsIn: $0.signsIn)
        }
    }
}

struct SessionMCPMenu: View {
    let choice: SessionMCPChoice

    var body: some View {
        let count = choice.serversOffered ? choice.selection.servers.filter { id in choice.servers.contains { $0.id == id } }.count : 0
        let off = choice.selection.skillsOff.count
        ComposerDropdown(width: 300, scrolls: true) {
            ComposerPill(symbol: "puzzlepiece.extension",
                         text: count > 0 ? tr("sessionMCP.pill.count", count) : tr("sessionMCP.pill"),
                         detail: off > 0 ? tr("sessionMCP.pill.skillsOff", off) : nil,
                         selected: count > 0 || off > 0)
        } content: {
            SessionMCPPanel(choice: choice)
        }
        .composerTip(tr("sessionMCP.tip"))
    }
}

/// The panel: Nook's servers to hand the agent, "only these", the skills to leave out, and when a change counts.
struct SessionMCPPanel: View {
    let choice: SessionMCPChoice
    @State private var skills: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DropdownHeader(title: tr("sessionMCP.servers"))
            if !choice.serversOffered {
                DropdownNote(symbol: "info.circle", text: tr("sessionMCP.serversNotOffered"))
            } else if choice.servers.isEmpty {
                DropdownNote(symbol: "info.circle", text: tr("sessionMCP.noServers"))
            } else {
                ForEach(choice.servers) { server in
                    let on = choice.selection.servers.contains(server.id)
                    DropdownRow(symbol: "puzzlepiece.extension", site: server.site, title: server.name,
                                detail: server.signsIn ? tr("sessionMCP.signsInItself") : nil, chosen: on, staysOpen: true) {
                        choice.change(choice.selection.toggling(server: server.id, on: !on))
                    }
                }
                if choice.exclusiveOffered {
                    let exclusive = choice.selection.exclusive == true
                    DropdownRow(symbol: "line.3.horizontal.decrease", title: tr("sessionMCP.exclusive"),
                                detail: tr("sessionMCP.exclusive.detail"), chosen: exclusive, staysOpen: true) {
                        var next = choice.selection
                        next.exclusive = exclusive ? nil : true
                        choice.change(next.normalized)
                    }
                }
            }
            DropdownDivider()
            DropdownHeader(title: tr("sessionMCP.skills"))
            if skills.isEmpty {
                DropdownNote(symbol: "info.circle", text: tr("sessionMCP.noSkills"))
            } else {
                ForEach(skills, id: \.self) { name in
                    let on = !choice.selection.skillsOff.contains(name)
                    DropdownRow(symbol: "wand.and.stars", title: name, chosen: on, staysOpen: true) {
                        choice.change(choice.selection.toggling(skill: name, on: !on))
                    }
                }
            }
            if choice.appliesLater {
                DropdownDivider()
                DropdownNote(symbol: "arrow.clockwise", text: tr("sessionMCP.appliesLater"))
                if let restart = choice.restart {
                    DropdownRow(symbol: "arrow.clockwise", title: tr("sessionMCP.restartNow"), action: restart)
                }
            }
        }
        .padding(.bottom, NookTheme.Spacing.xs)
        .task { skills = choice.loadSkills() }
    }
}
