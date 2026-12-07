import SwiftUI

// The Mac's home on the Nook tab (`HomeDigest`, `CompanionOp.home`), calm on a phone: one card with only the lines that
// have something to say right now (the next meeting, what plays, agents at work, a limit that runs full), instead of
// a grid of tiles that each speak whether or not there is news.

/// "Today": the Mac's glance (`HomeGlanceGrid`) as one quiet card of rows. A line with nothing to tell is left out, so
/// a calm day shows little or nothing. A Nook update that waits for a decision stays a card of its own above it.
struct HomeGlanceRow: View {
    @EnvironmentObject private var client: CompanionClient
    @EnvironmentObject private var router: TabRouter
    @Environment(\.horizontalSizeClass) private var sizeClass
    let home: HomeDigest
    /// A new chat that opens with this question (an event's "prepare me").
    let ask: (String) -> Void

    private enum Line: Hashable { case agenda, music, agents, limits }

    private var today: [HomeDigest.Event] {
        let end = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600).timeIntervalSince1970
        return home.events.filter { $0.start < end }
    }

    /// Today's meetings, or the next one when today has none.
    private var events: [HomeDigest.Event] { today.isEmpty ? Array(home.events.prefix(1)) : today }

    /// The meeting that is on or comes next.
    private var nextEvent: HomeDigest.Event? {
        let now = Date().timeIntervalSince1970
        return events.first { $0.start + 60 >= now } ?? events.first
    }

    /// Per account its fullest window: what you would run out of first.
    private var fullest: (UsageDigest.Account, UsageDigest.Limit)? {
        home.accounts.compactMap { account in account.limits.max { $0.percent < $1.percent }.map { (account, $0) } }
            .max { $0.1.percent < $1.1.percent }
    }

    /// Agents at work. What waits on you is in For you above, so it is not said twice.
    private var working: Int {
        client.sessions.count(where: { !SessionListView.needsYou($0) && $0.attention == "working" })
    }

    private var lines: [Line] {
        var lines: [Line] = []
        // The next meeting, unless For you above already names it.
        if let next = nextEvent, !home.lines.contains(where: { $0.title.contains(next.title) }) { lines.append(.agenda) }
        if home.track != nil { lines.append(.music) }
        if working > 0 { lines.append(.agents) }
        // A limit only speaks when it runs full; until then Settings has your usage.
        if let fullest, fullest.1.percent >= 80 { lines.append(.limits) }
        return lines
    }

    var body: some View {
        let lines = lines
        if offer != nil || !lines.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                if let offer { HomeUpdateCard(offer: offer) }
                if !lines.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.element) { index, line in
                            if index > 0 { NookDivider(inset: 56) }
                            self.line(line)
                        }
                    }
                    .padding(.vertical, Theme.Spacing.xs)
                    .panelCard()
                }
            }
        }
    }

    /// The Mac's update, when this phone may install it: what needs a decision comes first, as on the Mac.
    private var offer: UpdateOffer? { client.installsMacUpdate ? home.update : nil }

    @ViewBuilder
    private func line(_ line: Line) -> some View {
        switch line {
        case .agenda: agendaLine
        case .music: if let track = home.track { HomeMusicLine(track: track) }
        case .agents: agentsLine
        case .limits: limitsLine
        }
    }

    private var agendaLine: some View {
        let now = Date().timeIntervalSince1970
        let next = nextEvent
        let later = max(0, events.count - 1)
        return GlanceLine(symbol: "calendar", tint: next.map { $0.start <= now } == true ? Theme.mint : Theme.textSecondary,
                          action: { if let next { ask(String(localized: "Prepare me for \(next.title)")) } }) {
            Text(verbatim: next?.title ?? "")
        } detail: {
            if let next {
                let time = Date(timeIntervalSince1970: next.start).formatted(date: .omitted, time: .shortened)
                let when = next.start <= now ? String(localized: "Now")
                    : String(localized: "in \(Duration.seconds(next.start - now).formatted(.units(allowed: [.hours, .minutes], width: .narrow, maximumUnitCount: 1)))")
                Text(verbatim: later > 0 ? "\(time) · \(when) · " + String(localized: "+\(later) more") : "\(time) · \(when)")
            }
        }
        .accessibilityHint(next == nil ? "" : String(localized: "Asks Nook to prepare you for it"))
    }

    private var agentsLine: some View {
        GlanceLine(symbol: "chevron.left.forwardslash.chevron.right", tint: Theme.iris,
                   action: { withAnimation(Theme.reveal) { router.tab = .agents } }) {
            Text("\(working) working")
        } detail: {
            Text(verbatim: client.sessions.filter { !SessionListView.needsYou($0) && $0.attention == "working" }
                .prefix(2).map(\.title).joined(separator: " · "))
        }
    }

    private var limitsLine: some View {
        let (account, limit) = fullest!
        let tone = limit.percent >= 95 ? Theme.coral : Theme.amber
        return GlanceLine(symbol: "gauge.with.dots.needle.50percent", tint: tone,
                          action: { router.open(.settings, compact: sizeClass != .regular) }) {
            Text("Nearly full")
        } detail: {
            Text(verbatim: "\(account.agent) · \(limit.label) · \(Int(limit.percent.rounded()))%")
        }
        .accessibilityHint("Opens Settings with your usage")
    }
}

/// One line of the glance card, laid out as a For you row: a symbol in its tile, a title with a quiet detail under it,
/// and something at its end. With an action the whole line is one button.
private struct GlanceLine<Title: View, Detail: View, Trailing: View>: View {
    let symbol: String
    var tint: Color = Theme.textSecondary
    var action: (() -> Void)? = nil
    @ViewBuilder let title: () -> Title
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        if let action {
            Button {
                Haptics.tap()
                action()
            } label: { row }
            .buttonStyle(RowPress())
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: Theme.Spacing.md) {
            HomeLogo(content: .symbol(symbol), tint: tint, size: 32)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                title().font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                detail().font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.sm)
            trailing()
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

extension GlanceLine where Trailing == EmptyView {
    init(symbol: String, tint: Color = Theme.textSecondary, action: (() -> Void)? = nil,
         @ViewBuilder title: @escaping () -> Title, @ViewBuilder detail: @escaping () -> Detail) {
        self.init(symbol: symbol, tint: tint, action: action, title: title, detail: detail, trailing: { EmptyView() })
    }
}

/// What plays on the Mac: the track and the artist, with play or pause at the end where this phone may use it
/// (`CompanionScope.music`).
private struct HomeMusicLine: View {
    @EnvironmentObject private var client: CompanionClient
    let track: HomeDigest.Track

    var body: some View {
        GlanceLine(symbol: "music.note", tint: track.playing ? Theme.mint : Theme.textSecondary) {
            Text(verbatim: track.title)
        } detail: {
            Text(verbatim: [track.artist, track.app].filter { !$0.isEmpty }.joined(separator: " · "))
        } trailing: {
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
