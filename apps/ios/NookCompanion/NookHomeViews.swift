import SwiftUI

// The Mac's home on the Nook tab (`HomeDigest`, `CompanionOp.home`): the glance with the next meeting, the plan limits
// and what plays as one quiet card of lines, and "Start with", the Mac's own starters. The agents card of the Mac is the
// overview's pills above it.

/// The glance, in the Mac's order (`HomeGlanceGrid`), as one quiet card with a line each: the next meeting, the plan
/// limits and what plays. A line with nothing to say leaves out, and a meeting "For you" already names is not said twice.
/// A Nook update that waits for a decision stays a card of its own above it.
struct HomeGlanceRow: View {
    @Environment(CompanionClient.self) private var client
    @EnvironmentObject private var router: TabRouter
    @Environment(\.horizontalSizeClass) private var sizeClass
    let home: HomeDigest
    /// A new chat that opens with this question (an event's "prepare me").
    let ask: (String) -> Void

    private var today: [HomeDigest.Event] {
        let end = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600).timeIntervalSince1970
        return home.events.filter { $0.start < end }
    }

    /// The next meetings, without the ones "For you" already shows.
    private var events: [HomeDigest.Event] {
        let named = home.lines.map { $0.title.lowercased() }
        let source = today.isEmpty ? Array(home.events.prefix(2)) : today
        return source.filter { event in !named.contains { $0.contains(event.title.lowercased()) } }
    }

    /// Per account its fullest window, as the Mac's limits card: what you would run out of first.
    private var limits: [(UsageDigest.Account, UsageDigest.Limit)] {
        home.accounts.compactMap { account in account.limits.max { $0.percent < $1.percent }.map { (account, $0) } }
    }

    var body: some View {
        // Worked out once per redraw: each filters the home's lists, and the card reads them several times.
        let events = self.events
        let limits = self.limits
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if let offer { HomeUpdateCard(offer: offer) }
            if !events.isEmpty || !limits.isEmpty || home.track != nil {
                VStack(alignment: .leading, spacing: 0) {
                    if let event = events.first { agenda(event, more: events.count - 1) }
                    if !limits.isEmpty {
                        if !events.isEmpty { NookRowSeparator() }
                        limitsLine(limits)
                    }
                    if let track = home.track {
                        if !events.isEmpty || !limits.isEmpty { NookRowSeparator() }
                        HomeMusicLine(track: track)
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .roundedBackground(Theme.field, radius: Theme.Radius.panel)
            }
        }
    }

    /// The Mac's update, when this phone may install it: what needs a decision comes first, as on the Mac.
    private var offer: UpdateOffer? { client.installsMacUpdate ? home.update : nil }

    private func agenda(_ event: HomeDigest.Event, more: Int) -> some View {
        Button {
            Haptics.tap()
            ask(String(localized: "Prepare me for \(event.title)"))
        } label: {
            GlanceLine(symbol: "calendar") {
                Text(Date(timeIntervalSince1970: event.start), format: .dateTime.hour().minute())
                    .font(Theme.TextStyle.detail).monospacedDigit().foregroundStyle(Theme.textSecondary)
                Text(verbatim: event.title)
                    .font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                Spacer(minLength: Theme.Spacing.sm)
                if more > 0 {
                    Text(verbatim: "+\(more)").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .buttonStyle(PressFade())
        .accessibilityHint("Asks Nook to prepare you for it")
    }

    /// Each account's fullest window on one line ("Claude 42%  Codex 71%"), amber from 80%.
    private func limitsLine(_ limits: [(UsageDigest.Account, UsageDigest.Limit)]) -> some View {
        let several = Set(Dictionary(grouping: home.accounts, by: \.agent).filter { $0.value.count > 1 }.keys)
        return Button {
            Haptics.tap()
            router.open(.settings, compact: sizeClass != .regular)
        } label: {
            GlanceLine(symbol: "gauge.with.dots.needle.50percent") {
                // Up to three accounts; on a narrow phone as many as fit whole, so no name is cut short.
                ViewThatFits(in: .horizontal) {
                    limitEntries(limits.prefix(3), several: several)
                    limitEntries(limits.prefix(2), several: several)
                    limitEntries(limits.prefix(1), several: several)
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(PressFade())
        .accessibilityHint("Opens Settings with your usage")
    }

    private func limitEntries(_ limits: ArraySlice<(UsageDigest.Account, UsageDigest.Limit)>, several: Set<String>) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            ForEach(limits, id: \.0.id) { account, limit in
                HStack(spacing: Theme.Spacing.xs) {
                    Text(verbatim: several.contains(account.agent) ? "\(account.agent) · \(account.account)" : account.agent)
                        .font(Theme.TextStyle.detail).foregroundStyle(Theme.textStrong).lineLimit(1)
                    Text(verbatim: "\(Int(limit.percent.rounded()))%")
                        .font(Theme.TextStyle.detail).monospacedDigit()
                        .foregroundStyle(limit.percent >= 80 ? Theme.amber : Theme.textTertiary)
                }
            }
        }
    }
}

/// One line of the glance: its symbol, then what it says.
private struct GlanceLine<Content: View>: View {
    let symbol: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            Image(icon: symbol)
                .font(Theme.font(12, .medium))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 16)
            content()
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// What plays on the Mac on one line, with play or pause where this phone may use it (`CompanionScope.music`); the
/// previous and next track are a touch and hold away.
private struct HomeMusicLine: View {
    @Environment(CompanionClient.self) private var client
    let track: HomeDigest.Track

    var body: some View {
        GlanceLine(symbol: "music.note") {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: track.title).font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                if !track.artist.isEmpty {
                    Text(verbatim: track.artist).font(Theme.TextStyle.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if client.controlsMusic {
                Button {
                    Haptics.tap()
                    Task { await client.music("playpause") }
                } label: {
                    Image(icon: track.playing ? "pause.fill" : "play.fill")
                        .font(Theme.font(13, .semibold))
                        .foregroundStyle(Theme.paper)
                        .frame(width: 36, height: 32)
                        .roundedBackground(Theme.smoke, radius: Theme.Radius.control)
                        // The same small key, with a full 44-point target around it.
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFade())
                .accessibilityLabel(track.playing ? Text("Pause") : Text("Play"))
            }
        }
        .padding(.vertical, Theme.Spacing.xxs)
        .contextMenu {
            if client.controlsMusic {
                Button { Task { await client.music("previous") } } label: { Label("Previous track", systemImage: "backward.fill") }
                Button { Task { await client.music("next") } } label: { Label("Next track", systemImage: "forward.fill") }
            }
        }
    }
}

/// A new Nook for the Mac: its version and how much it brings, with Install (or Restart now when it waits for agents).
private struct HomeUpdateCard: View {
    @Environment(CompanionClient.self) private var client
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

/// A glance card, the Mac's `GlanceCard`: a symbol and a title with a short status on the right, then its lines.
private struct GlanceCard<Content: View>: View {
    let symbol: String
    let title: String
    var status: String = ""
    @ViewBuilder let content: () -> Content

    var body: some View {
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
                    Text(verbatim: status).font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
            content()
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .roundedBackground(Theme.field, radius: Theme.Radius.panel)
        .roundedHitShape(Theme.Radius.panel)
    }
}

/// "Start with": the Mac's starters (`HomeDigest.suggestions`) as one row of small chips that scrolls sideways, so they
/// offer a start without taking the screen from what needs you. A chat with Nook that has no conversations yet shows
/// them large instead (`AskNook`).
struct HomeStarters: View {
    let suggestions: [String]
    let ask: (String) -> Void

    var body: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                Text("Start with")
                    .font(Theme.TextStyle.label)
                    .foregroundStyle(Theme.textTertiary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.md) {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Button {
                                Haptics.tap()
                                ask(suggestion)
                            } label: {
                                Label {
                                    Text(verbatim: suggestion).lineLimit(1)
                                } icon: {
                                    Image(icon: "sparkles").foregroundStyle(Theme.textTertiary)
                                }
                                .font(Theme.TextStyle.detail)
                                .foregroundStyle(Theme.textStrong)
                                .padding(.horizontal, Theme.Spacing.lg)
                                .frame(minHeight: SharedMetrics.chipHeight)
                                .roundedBackground(Theme.field, radius: Theme.Radius.control)
                                .roundedHitShape(Theme.Radius.control)
                            }
                            .buttonStyle(PressFade())
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.xl)
                }
                .padding(.horizontal, -Theme.Spacing.xl)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
    }
}
