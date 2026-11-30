import SwiftUI
import AppKit

// The web pages an agent looked at (`WebSources`), one set of views for every agent and both conversation views (a
// session Nook runs and an agent's own transcript): the pages under a web step that is opened, and a turn's sources
// under its answer. A page opens in the session's side panel, as a link in the answer does (⌘-click: your browser).

/// Opens a web page from an agent's conversation: in the session's side panel when there is one (`beside`) and the link
/// setting says so, else in your browser.
@MainActor
enum WebSourceOpener {
    static func open(_ url: URL, beside: Bool) {
        let app = AppModel.shared
        if app.openPullRequestLink(url, beside: beside) { return }
        if beside, app.openLinkBeside(url) { return }
        DefaultBrowser.openOutside(url)
    }

    static func menu(_ url: URL, beside: Bool) -> [NookMenuEntry] {
        var entries: [NookMenuEntry] = []
        if beside {
            entries.append(NookMenuEntry(title: tr("agents.web.openBeside"), symbol: "sidebar.right") {
                if !AppModel.shared.openLinkBeside(url, forced: true) { DefaultBrowser.openOutside(url) }
            })
        }
        entries.append(NookMenuEntry(title: tr("agents.web.openBrowser"), symbol: "safari") { DefaultBrowser.openOutside(url) })
        entries.append(NookMenuEntry(title: tr("agents.web.copyLink"), symbol: "link", separated: true) {
            Pasteboard.copy(url.absoluteString, toast: tr("button.copied"))
        })
        return entries
    }
}

/// One page: its site's icon, its title, and the site and what the agent did with it. A click opens it; under the
/// pointer, copy its link or open it in your browser.
struct WebSourceRow: View {
    let source: WebSource
    /// The role shows after the site ("Read", "Cited"): in a turn's sources, where pages of every role are listed.
    var showsRole = false
    @Environment(\.pullRequestLinksBeside) private var beside
    @State private var hovering = false

    var body: some View {
        HStack(spacing: NookTheme.Spacing.md) {
            Button { WebSourceOpener.open(source.url, beside: beside) } label: {
                HStack(spacing: NookTheme.Spacing.md) {
                    SiteIcon(domain: source.host, fallback: "globe", tint: NookTheme.textTertiary, size: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(source.label)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textStrong)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let subtitle {
                            Text(subtitle)
                                .font(NookTheme.TextStyle.detail)
                                .foregroundStyle(NookTheme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .nookTip(source.url.absoluteString)
            HStack(spacing: 0) {
                CopyIconButton(tr("agents.web.copyLink"), symbol: "link", height: 22, width: 22) { source.url.absoluteString }
                ToolbarIconButton("safari", tr("agents.web.openBrowser"), height: 22, width: 22) {
                    DefaultBrowser.openOutside(source.url)
                }
            }
            .revealOnHover(hovering)
        }
        .padding(.horizontal, NookTheme.Spacing.sm)
        .padding(.vertical, NookTheme.Spacing.xs)
        .hoverRowFill($hovering)
        .onRightClickMenu(enabled: true) { WebSourceOpener.menu(source.url, beside: beside) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(source.label + ", " + source.host)
        .accessibilityAddTraits(.isLink)
    }

    /// The address under the title, after the role when shown; a page without a title already shows its address.
    private var subtitle: String? {
        let address: String? = source.title == nil ? nil : WebSources.display(source.url)
        guard showsRole else { return address }
        return [Self.role(source.role), address].compactMap { $0 }.joined(separator: " · ")
    }

    static func role(_ role: WebSource.Role) -> String {
        switch role {
        case .read: return tr("agents.web.read")
        case .cited: return tr("agents.web.cited")
        case .found: return tr("agents.web.found")
        }
    }
}

/// Pages under each other, the first few at once and the rest a click away.
struct WebSourceList: View {
    let sources: [WebSource]
    var showsRole = false
    var limit = 6
    @State private var all = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let shown = all ? sources : Array(sources.prefix(limit))
            ForEach(shown) { WebSourceRow(source: $0, showsRole: showsRole) }
            if sources.count > limit {
                Button { withAnimation(NookTheme.reveal) { all.toggle() } } label: {
                    HStack(spacing: NookTheme.Spacing.xs) {
                        Text(all ? tr("agents.web.less") : tr("agents.web.more", sources.count - limit))
                        DisclosureChevron(open: all, size: 8, style: .vertical)
                    }
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                    .padding(.horizontal, NookTheme.Spacing.sm)
                    .padding(.vertical, NookTheme.Spacing.xs)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
            }
        }
    }
}

/// A web step opened (its line already names the query): what it asked, the pages, and what came back in words (Markdown, its links live).
struct WebStepDetail: View {
    let step: WebStep

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            if let prompt = step.prompt {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(tr("agents.web.asked")).font(NookTheme.TextStyle.caption).foregroundStyle(NookTheme.textTertiary)
                    Text(prompt)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if step.sources.isEmpty {
                if step.kind == .search {
                    Text(tr("agents.web.noPages")).font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary)
                }
            } else {
                WebSourceList(sources: step.sources, limit: step.kind == .fetch ? 3 : 6)
                    .padding(.horizontal, -NookTheme.Spacing.sm)
            }
            if let answer = step.answer {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                    HStack {
                        Text(tr("agents.web.answer")).font(NookTheme.TextStyle.caption).foregroundStyle(NookTheme.textTertiary)
                        Spacer()
                        CopyIconButton(tr("button.copy"), height: 18, width: 18) { answer }
                    }
                    MarkdownView(text: answer, size: TranscriptStyle.textSize - 1)
                        .equatable()
                }
            }
        }
        .padding(NookTheme.Spacing.md + NookTheme.Spacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(NookTheme.field, radius: NookTheme.Radius.card)
    }
}

/// Under a turn's answer when the agent went on the web: "12 web sources" with the first sites' icons; open, every page,
/// the ones it read first, then the ones the answer cites, then what its searches found.
struct TurnWebSources: View, Equatable {
    let sources: [WebSource]
    @State private var open = false

    static func == (lhs: TurnWebSources, rhs: TurnWebSources) -> Bool { lhs.sources == rhs.sources }

    var body: some View {
        if !sources.isEmpty {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                Button { withAnimation(NookTheme.reveal) { open.toggle() } } label: {
                    HStack(spacing: NookTheme.Spacing.sm) {
                        icons
                        Text(sources.count == 1 ? tr("agents.web.sourcesOne") : tr("agents.web.sources", sources.count))
                            .font(NookTheme.TextStyle.label)
                            .foregroundStyle(NookTheme.textSecondary)
                        Text(hosts)
                            .font(NookTheme.TextStyle.detail)
                            .foregroundStyle(NookTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        DisclosureChevron(open: open, size: 8, style: .vertical)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
                .accessibilityLabel(sources.count == 1 ? tr("agents.web.sourcesOne") : tr("agents.web.sources", sources.count))
                .accessibilityAddTraits(open ? .isSelected : [])
                if open {
                    WebSourceList(sources: sources, showsRole: true, limit: 8)
                        .padding(.vertical, NookTheme.Spacing.xs)
                        .roundedBackground(NookTheme.field, radius: NookTheme.Radius.card)
                }
            }
        }
    }

    /// The first sites, overlapping.
    private var icons: some View {
        HStack(spacing: -4) {
            ForEach(Array(Self.sites(sources).prefix(4)), id: \.self) { host in
                SiteIcon(domain: host, fallback: "globe", tint: NookTheme.textTertiary, size: 12)
                    .padding(1.5)
                    .background(Circle().fill(NookTheme.graphite))
                    .overlay(Circle().stroke(NookTheme.canvas, lineWidth: 1))
            }
        }
        .accessibilityHidden(true)
    }

    /// "github.com, docs.rs, swift.org".
    private var hosts: String { Self.sites(sources).prefix(3).joined(separator: ", ") }

    /// Each site once, in the order of the pages.
    static func sites(_ sources: [WebSource]) -> [String] {
        var seen: Set<String> = []
        return sources.map(\.host).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
