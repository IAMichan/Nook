import SwiftUI
import AppKit

/// Multi-select project list shown inside a `ComposerDropdown` to attach or detach extra project folders
/// on a session before starting or while it runs.
struct SessionProjectPickerContent: View {
    let primaryPath: String
    let selected: [String]
    let favorites: [String]
    let recent: [String]
    var showPrimaryRow = false
    let onToggle: (String) -> Void
    let onAddMultiple: ([String]) -> Void

    @ObservedObject private var settings = WorkspaceSettings.shared

    private var atLimit: Bool { selected.count >= SessionProjects.limit }

    private func isPrimary(_ path: String) -> Bool {
        !primaryPath.isEmpty && SessionProjects.isSameProject(path, as: primaryPath)
    }

    private func isSelected(_ path: String) -> Bool {
        selected.contains { SessionProjects.isSameProject($0, as: path) }
    }

    private var filteredFavorites: [String] {
        favorites.filter { !isPrimary($0) && !ScratchProjects.isScratch($0) }
    }

    private var filteredRecent: [String] {
        recent.filter { !isPrimary($0) && !ScratchProjects.isScratch($0) }
    }

    /// Attached projects that are not already listed under Favorites or Recent (for example, picked via Finder).
    private var unlistedSelected: [String] {
        let listed = filteredFavorites + filteredRecent
        return selected.filter { path in
            !isPrimary(path) && !listed.contains { SessionProjects.isSameProject($0, as: path) }
        }
    }

    var body: some View {
        if showPrimaryRow, !primaryPath.isEmpty {
            DropdownRow(
                symbol: "folder",
                projectIcon: settings.projectIcon(primaryPath),
                projectFolder: primaryPath,
                title: settings.projectDisplayName(primaryPath),
                detail: AgentPathFormat.tilde(primaryPath),
                trailing: tr("ws.projects.primary"),
                chosen: true,
                staysOpen: true
            ) {}
            DropdownDivider()
        }
        if !unlistedSelected.isEmpty {
            DropdownHeader(title: tr("ws.projects.attached"))
            ForEach(unlistedSelected, id: \.self) { path in
                row(path)
            }
        }
        if !filteredFavorites.isEmpty {
            DropdownHeader(title: tr("ws.new.favorites"))
            ForEach(filteredFavorites, id: \.self) { path in
                row(path)
            }
        }
        if !filteredRecent.isEmpty {
            DropdownHeader(title: tr("ws.new.recent"))
            ForEach(filteredRecent, id: \.self) { path in
                row(path)
            }
        }
        if !unlistedSelected.isEmpty || !filteredFavorites.isEmpty || !filteredRecent.isEmpty {
            DropdownDivider()
        }
        DropdownRow(
            symbol: "folder.badge.plus",
            title: tr("ws.projects.choose"),
            disabledReason: atLimit ? tr("ws.projects.limit", SessionProjects.limit) : nil
        ) {
            chooseFolders()
        }
    }

    private func row(_ path: String) -> some View {
        let chosen = isSelected(path)
        return DropdownRow(
            symbol: "folder",
            projectIcon: settings.projectIcon(path),
            projectFolder: path,
            title: settings.projectDisplayName(path),
            detail: AgentPathFormat.tilde(path),
            chosen: chosen,
            disabledReason: !chosen && atLimit ? tr("ws.projects.limit", SessionProjects.limit) : nil,
            staysOpen: true
        ) {
            onToggle(path)
        }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.prompt = tr("ws.projects.choosePrompt")
        panel.message = tr("ws.new.chooseMessage")
        if !primaryPath.isEmpty, FileManager.default.fileExists(atPath: primaryPath) {
            panel.directoryURL = URL(fileURLWithPath: primaryPath).deletingLastPathComponent()
        }
        guard panel.runAboveNotch() == .OK else { return }
        let paths = panel.urls.map(\.path)
        if !paths.isEmpty { onAddMultiple(paths) }
    }
}

/// Compact removable chip representing an attached extra project in the new-session heading.
struct SessionProjectChip: View {
    let path: String
    let onRemove: () -> Void
    @ObservedObject private var settings = WorkspaceSettings.shared
    @State private var hovering = false

    private var name: String { settings.projectDisplayName(path) }

    var body: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            ProjectIconView(icon: settings.projectIcon(path), size: 13, folder: path)
            Text(name)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.paper)
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onRemove) {
                Image(icon: "xmark")
                    .font(NookTheme.font(9, .semibold))
                    .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textTertiary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .nookTip(tr("ws.projects.removeHelp", name))
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.vertical, NookTheme.Spacing.xs)
        .roundedBackground(hovering ? NookTheme.smoke : NookTheme.surface, radius: NookTheme.Radius.chip)
        .roundedStroke(NookTheme.line, radius: NookTheme.Radius.chip)
        .onHover { hovering = $0 }
        .nookTip(AgentPathFormat.tilde(path))
    }
}

/// Shared helpers for building the project picker menu and compact labels across new and running sessions.
enum SessionProjectPicker {
    @MainActor
    static func menu(settings: WorkspaceSettings, history: [String]) -> (favorites: [String], recent: [String]) {
        ProjectSettings.projectMenu(
            favorites: ProjectSettings.withoutArchived(settings.favoriteProjects, overrides: settings.projectOverrides),
            recent: ProjectSettings.withoutArchived(
                [settings.lastProject] + settings.recentProjects + history,
                overrides: settings.projectOverrides
            )
            .filter { !ScratchProjects.isScratch($0) }
        )
    }

    @MainActor
    static func summaryLabel(for extraProjects: [String], settings: WorkspaceSettings) -> String {
        guard let first = extraProjects.first else { return tr("ws.projects.add") }
        let name = settings.projectDisplayName(first)
        let extra = extraProjects.count - 1
        return extra > 0 ? "+ \(name) +\(extra)" : "+ \(name)"
    }

    @MainActor
    static func tooltip(primary: String, extraProjects: [String], settings: WorkspaceSettings) -> String {
        guard !extraProjects.isEmpty else { return tr("ws.projects.addTooltip") }
        let names = ([primary] + extraProjects).filter { !$0.isEmpty }.map { settings.projectDisplayName($0) }
        return tr("ws.projects.tooltip", names.joined(separator: ", "))
    }
}

/// Centered wrapping row for extra project chips in the new-session heading.
struct WrappingProjectLayout: Layout {
    var spacing: CGFloat = NookTheme.Spacing.sm
    var rowSpacing: CGFloat = NookTheme.Spacing.xs

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = layoutRows(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * rowSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = layoutRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            for item in row.items {
                let offsetY = y + (row.height - item.size.height) / 2
                subviews[item.index].place(at: CGPoint(x: x, y: offsetY),
                                           proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + rowSpacing
        }
    }

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func layoutRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty, needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.items.append((index, size))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

