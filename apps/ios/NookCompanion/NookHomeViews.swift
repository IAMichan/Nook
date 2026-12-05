import SwiftUI

// The Mac's home on the Nook tab (`HomeDigest`, `CompanionOp.home`): "At a glance" as the Mac's cards two by two (the
// agents, the agenda, the plan limits and what plays), and "Start with", the Mac's own starters two per row.

/// "At a glance", the Mac's `HomeGlanceGrid`: a card each for the agents, the agenda, the plan limits and what plays,
/// two per row and both as tall as the taller one; a card with nothing to say leaves its place to the next. A Nook
/// update that waits for a decision stays a card of its own above them.
struct HomeGlanceRow: View {
    @EnvironmentObject private var client: CompanionClient
    @EnvironmentObject private var router: TabRouter
    @Environment(\.horizontalSizeClass) private var sizeClass
    let home: HomeDigest
    /// A new chat that opens with this question (an event's "prepare me").
    let ask: (String) -> Void

    private enum Card: Hashable { case agents, agenda, limits, music }

    private var today: [HomeDigest.Event] {
        let end = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600).timeIntervalSince1970
        return home.events.filter { $0.start < end }
    }

    /// Today's meetings, or the next two when today has none.
    private var events: [HomeDigest.Event] { today.isEmpty ? Array(home.events.prefix(2)) : today }

    /// Per account its fullest window, as the Mac's limits card: what you would run out of first.
    private var limits: [(UsageDigest.Account, UsageDigest.Limit)] {
        home.accounts.compactMap { account in account.limits.max { $0.percent < $1.percent }.map { (account, $0) } }
    }

    /// What waits on you, then what works, as the Mac's agents card lists them.
    private var agents: [SessionDigest] {
        let waiting = client.sessions.filter(SessionListView.needsYou)
        let working = client.sessions.filter { !SessionListView.needsYou($0) && $0.attention == "working" }
        return waiting + working
    }

    private var cards: [Card] {
        var cards: [Card] = [.agents, .agenda]
        if !limits.isEmpty { cards.append(.limits) }
        if home.track != nil { cards.append(.music) }
        return cards
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let offer {
                HomeUpdateCard(offer: offer)
                    .padding(.bottom, Theme.Spacing.xxl)
            }
            NookSectionLabel(String(localized: "At a glance"), inset: Theme.Spacing.xxs)
                .padding(.bottom, Theme.Spacing.md)
            let cards = cards
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                ForEach(Array(stride(from: 0, to: cards.count, by: 2)), id: \.self) { start in
                    HStack(alignment: .top, spacing: Theme.Spacing.md) {
                        card(cards[start])
                        if start + 1 < cards.count {
                            card(cards[start + 1])
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The Mac's update, when this phone may install it: what needs a decision comes first, as on the Mac.
    private var offer: UpdateOffer? { client.installsMacUpdate ? home.update : nil }

    @ViewBuilder
    private func card(_ card: Card) -> some View {
        switch card {
        case .agents: agentsCard
        case .agenda: agendaCard
        case .limits: limitsCard
        case .music: if let track = home.track { HomeMusicCard(track: track) }
        }
    }

    private var agentsCard: some View {
        let waiting = agents.count(where: SessionListView.needsYou)
        let working = agents.count - waiting
        var parts: [String] = []
        if waiting > 0 { parts.append(String(localized: "\(waiting) need you")) }
        if working > 0 { parts.append(String(localized: "\(working) working")) }
        return GlanceCard(symbol: "chevron.left.forwardslash.chevron.right", title: String(localized: "Agents"),
                          status: parts.joined(separator: " · "), statusColor: waiting > 0 ? Theme.amber : Theme.textTertiary,
                          action: { withAnimation(Theme.reveal) { router.tab = .agents } }) {
            if agents.isEmpty {
                GlanceEmptyLine(text: String(localized: "No agent at work"))
            } else {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    ForEach(agents.prefix(3)) { session in
                        HStack(spacing: Theme.Spacing.sm) {
                            AgentMark(agent: session.agent, size: 14)
                            Text(verbatim: session.title)
                                .font(Theme.TextStyle.detail)
                                .foregroundStyle(Theme.textStrong)
                                .lineLimit(1)
                            Spacer(minLength: Theme.Spacing.xs)
                            Circle()
                                .fill(SessionListView.needsYou(session) ? Theme.amber : Theme.iris)
                                .frame(width: 6, height: 6)
                        }
                    }
                    if agents.count > 3 { GlanceMoreLine(count: agents.count - 3) }
                }
            }
        }
    }

    private var agendaCard: some View {
        let now = Date().timeIntervalSince1970
        let next = events.first
        let status: String = next.map { event in
            event.start <= now ? String(localized: "Now")
                : String(localized: "in \(Duration.seconds(event.start - now).formatted(.units(allowed: [.hours, .minutes], width: .narrow, maximumUnitCount: 1)))")
        } ?? ""
        return GlanceCard(symbol: "calendar", title: String(localized: "Agenda"), status: status,
                          statusColor: next.map { $0.start <= now } == true ? Theme.mint : Theme.textTertiary,
                          action: { if let next { ask(String(localized: "Prepare me for \(next.title)")) } }) {
            if events.isEmpty {
                GlanceEmptyLine(text: String(localized: "Nothing else planned today"))
            } else {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    ForEach(Array(events.prefix(3).enumerated()), id: \.element.id) { index, event in
                        HStack(spacing: Theme.Spacing.sm) {
                            Capsule()
                                .fill(index == 0 ? Theme.iris : Theme.line2)
                                .frame(width: 3, height: 14)
                            Text(Date(timeIntervalSince1970: event.start), format: .dateTime.hour().minute())
                                .font(Theme.textFont(11, .medium, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary)
                            Text(verbatim: event.title)
                                .font(Theme.TextStyle.detail)
                                .foregroundStyle(Theme.textStrong)
                                .lineLimit(1)
                        }
                    }
                    if events.count > 3 { GlanceMoreLine(count: events.count - 3) }
                }
            }
        }
        .accessibilityHint(next == nil ? "" : String(localized: "Asks Nook to prepare you for it"))
    }

    /// Each account's fullest window with a bar, amber from 80%, as the Mac's limits card.
    private var limitsCard: some View {
        let several = Set(Dictionary(grouping: home.accounts, by: \.agent).filter { $0.value.count > 1 }.keys)
        let fullest = limits.map(\.1.percent).max() ?? 0
        return GlanceCard(symbol: "gauge.with.dots.needle.50percent", title: String(localized: "Limits"),
                          status: fullest >= 80 ? String(localized: "Nearly full") : "",
                          statusColor: Self.tone(fullest),
                          action: { router.open(.settings, compact: sizeClass != .regular) }) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                ForEach(limits.prefix(3), id: \.0.id) { account, limit in
                    let used = Int(limit.percent.rounded())
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(verbatim: several.contains(account.agent) ? "\(account.agent) · \(account.account)"
                                 : "\(account.agent) · \(limit.label)")
                                .font(Theme.TextStyle.detail)
                                .foregroundStyle(Theme.textStrong)
                                .lineLimit(1)
                            Spacer(minLength: Theme.Spacing.xs)
                            Text(verbatim: "\(used)%")
                                .font(Theme.textFont(11, .medium, design: .monospaced))
                                .foregroundStyle(Self.tone(limit.percent))
                        }
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.line)
                                Capsule()
                                    .fill(limit.percent >= 80 ? Self.tone(limit.percent) : Theme.textSecondary)
                                    .frame(width: proxy.size.width * min(1, max(0, limit.percent / 100)))
                            }
                        }
                        .frame(height: 3)
                    }
                }
            }
        }
        .accessibilityHint("Opens Settings with your usage")
    }

    /// The color of a limit's number: grey while calm, amber from 80%, coral from 95%, as the Mac's `UsageTone`.
    private static func tone(_ percent: Double) -> Color {
        percent >= 95 ? Theme.coral : percent >= 80 ? Theme.amber : Theme.textTertiary
    }
}

/// A quiet line for a card with nothing to list, the Mac's `GlanceEmptyLine`.
private struct GlanceEmptyLine: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(Theme.TextStyle.detail)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "+2 more" under a card's lines.
private struct GlanceMoreLine: View {
    let count: Int

    var body: some View {
        Text("+\(count) more")
            .font(Theme.TextStyle.caption)
            .foregroundStyle(Theme.textTertiary)
    }
}

/// What plays on the Mac, the Mac's music card: the track and the artist with play or pause beside them where this
/// phone may use it (`CompanionScope.music`).
private struct HomeMusicCard: View {
    @EnvironmentObject private var client: CompanionClient
    let track: HomeDigest.Track

    var body: some View {
        GlanceCard(symbol: "music.note", title: String(localized: "Music"),
                   status: track.playing ? String(localized: "Playing") : String(localized: "Paused"),
                   statusColor: track.playing ? Theme.mint : Theme.textTertiary, action: nil) {
            HStack(spacing: Theme.Spacing.md) {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(verbatim: track.title)
                        .font(Theme.TextStyle.detail.weight(.medium))
                        .foregroundStyle(Theme.textStrong)
                        .lineLimit(1)
                    Text(verbatim: [track.artist, track.app].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(Theme.TextStyle.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.xs)
                if client.controlsMusic {
                    NookIconButton(systemName: track.playing ? "pause.fill" : "play.fill",
                                   label: track.playing ? String(localized: "Pause") : String(localized: "Play")) {
                        Haptics.tap()
                        Task { await client.music("playpause") }
                    }
                }
            }
        }
    }
}

/// A new Nook for the Mac: its version and how much it brings, with Install (or Restart now when it waits for agents).
private struct HomeUpdateCard: View {
    @EnvironmentObject private var client: CompanionClient
    let offer: UpdateOffer

    private var status: String {
        switch offer.state {
        case "installing":
            if let progress = offer.progress { return String(localized: "Downloading \(Int(progress * 100))%") }
            return String(localized: "Installing…")
        case "readyToRestart": return String(localized: "Waiting for agents")
        case "failed": return String(localized: "Failed")
        default: return String(localized: "Ready")
        }
    }

    private var action: String? {
        switch offer.state {
        case "installing": return nil
        case "readyToRestart": return String(localized: "Restart now")
        case "failed": return String(localized: "Try again")
        default: return String(localized: "Install")
        }
    }

    var body: some View {
        GlanceCard(symbol: "arrow.down", title: String(localized: "Nook update"), status: status) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text("Nook \(offer.version)").font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                if offer.changes > 0 {
                    Text("\(offer.changes) changes").font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            if let action {
                Button {
                    Haptics.tap()
                    Task { await client.installMacUpdate() }
                } label: {
                    Text(verbatim: action)
                        .font(Theme.TextStyle.strong)
                        .foregroundStyle(Theme.paper)
                        .frame(minWidth: 96, minHeight: 44)
                        .padding(.horizontal, Theme.Spacing.md)
                        .roundedBackground(Theme.smoke, radius: Theme.Radius.control)
                }
                .buttonStyle(PressFade())
                .accessibilityHint("Installs the update on your Mac. Nook there restarts by itself.")
            }
        }
    }
}

/// A glance card, the Mac's `GlanceCard`: a symbol and a title with a short status on the right, then its lines. With an
/// action the whole card is one button, as on the Mac.
private struct GlanceCard<Content: View>: View {
    let symbol: String
    let title: String
    var status: String = ""
    var statusColor: Color = Theme.textTertiary
    var action: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let action {
            Button {
                Haptics.tap()
                action()
            } label: {
                card
            }
            .buttonStyle(RowPress(radius: Theme.Radius.panel))
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(icon: symbol)
                    .font(Theme.font(11, .medium))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 14)
                Text(verbatim: title)
                    .font(Theme.TextStyle.label)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.sm)
                if !status.isEmpty {
                    Text(verbatim: status).font(Theme.TextStyle.caption).foregroundStyle(statusColor).lineLimit(1)
                }
            }
            content()
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .roundedBackground(Theme.field, radius: Theme.Radius.panel)
        .roundedHitShape(Theme.Radius.panel)
    }
}

/// "Start with": the Mac's starters (`HomeDigest.suggestions`) two per row, as the Mac's `SuggestionGrid`. A chat with
/// Nook that has no conversations yet shows them with Nook himself instead (`AskNook`).
struct HomeStarters: View {
    let suggestions: [String]
    let ask: (String) -> Void

    var body: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                NookSectionLabel(String(localized: "Start with"), inset: Theme.Spacing.xxs)
                    .padding(.bottom, Theme.Spacing.md)
                SuggestionGrid(suggestions: suggestions) { suggestion in
                    Haptics.tap()
                    ask(suggestion)
                }
            }
        }
    }
}
