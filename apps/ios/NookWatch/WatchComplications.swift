import WidgetKit

/// Keeps the complication's glance in the app group and draws the face again when what it shows changed.
enum WatchComplications {
    static func keep(_ glance: WatchGlance) {
        guard WatchGlanceStore.save(glance) else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
