import SwiftUI
import WidgetKit

/// Nook on the watch face (docs/COMPANION.md › Apple Watch): how many sessions wait on you, at a glance, and a tap opens
/// Nook on the watch. It reads the glance the watch app keeps in the app group (`WatchGlanceStore`); the watch app draws
/// it again when that changes (`WatchComplications`).
@main
struct NookComplicationBundle: WidgetBundle {
    var body: some Widget {
        NookComplication()
    }
}

struct NookComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NookComplication", provider: GlanceProvider()) { entry in
            ComplicationView(entry: entry)
                .containerBackground(for: .widget) { Color.clear }
        }
        .configurationDisplayName("Nook")
        .description(String(localized: "What waits on you in Nook."))
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct GlanceProvider: TimelineProvider {
    func placeholder(in context: Context) -> GlanceEntry {
        GlanceEntry(date: Date(), glance: WatchGlance(waiting: 1, first: "Run swift test", working: 2, connected: true,
                                                      updated: Date().timeIntervalSince1970))
    }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : GlanceEntry(date: Date(), glance: WatchGlanceStore.load()))
    }

    /// The glance as kept now, and again once it would turn stale, so an old count dims by itself.
    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let glance = WatchGlanceStore.load()
        let now = Date()
        var entries = [GlanceEntry(date: now, glance: glance)]
        if glance.updated > 0, !glance.isStale(now: now) {
            entries.append(GlanceEntry(date: Date(timeIntervalSince1970: glance.updated + WatchGlance.staleAfter + 1), glance: glance))
        }
        completion(Timeline(entries: entries, policy: .never))
    }
}
