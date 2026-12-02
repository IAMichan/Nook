import SwiftUI
import WidgetKit

struct GlanceEntry: WidgetKit.TimelineEntry {
    var date: Date
    var glance: WatchGlance
}

/// How the complication draws a glance in each family of the watch face (`NookComplication`).
struct ComplicationView: View {
    let entry: GlanceEntry
    /// Drawn as this family instead of the face's own, for the watch app's demo (`-NookDemoShow complications`).
    var drawnAs: WidgetFamily? = nil
    @Environment(\.widgetFamily) private var faceFamily

    private var family: WidgetFamily { drawnAs ?? faceFamily }

    private var glance: WatchGlance { entry.glance }
    private var stale: Bool { glance.isStale(now: entry.date) }
    private var waiting: Bool { glance.waiting > 0 }
    private var symbol: String {
        if stale { return "clock.arrow.circlepath" }
        if waiting { return "hand.raised.fill" }
        return glance.working > 0 ? "circle.dotted" : "checkmark"
    }
    private var tint: Color { waiting && !stale ? Theme.amber : Theme.textSecondary }

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryCorner: corner
        case .accessoryInline: inline
        default: rectangular
        }
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: symbol)
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(tint)
                    .widgetAccentable()
                Text(waiting ? "\(glance.waiting)" : "Nook")
                    .font(waiting ? Theme.TextStyle.heading : Theme.TextStyle.caption)
                    .minimumScaleFactor(0.6)
            }
        }
        .opacity(stale ? 0.6 : 1)
    }

    private var corner: some View {
        Image(systemName: symbol)
            .font(Theme.TextStyle.heading)
            .foregroundStyle(tint)
            .widgetAccentable()
            .widgetLabel {
                Text(waiting ? String(localized: "Waiting on you: \(glance.waiting)") : String(localized: "Nothing needs you."))
            }
            .opacity(stale ? 0.6 : 1)
    }

    private var inline: some View {
        Label {
            Text(waiting ? String(localized: "Waiting on you: \(glance.waiting)") : String(localized: "Nothing needs you."))
        } icon: {
            Image(systemName: symbol)
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .widgetAccentable()
                Text(waiting ? String(localized: "Waiting on you: \(glance.waiting)") : "Nook")
                    .font(Theme.TextStyle.strong)
                    .foregroundStyle(tint)
                    .widgetAccentable()
            }
            Text(line)
                .font(Theme.TextStyle.detail)
                .lineLimit(2)
            if glance.working > 0 {
                Text(String(localized: "Working: \(glance.working)"))
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(stale ? 0.6 : 1)
    }

    /// The second line: what waits first, else that nothing does, or how old the count is.
    private var line: String {
        if stale {
            let time = Date(timeIntervalSince1970: glance.updated).formatted(date: .omitted, time: .shortened)
            return String(localized: "Last updated \(time) · not connected")
        }
        return glance.first ?? String(localized: "Nothing needs you.")
    }
}
