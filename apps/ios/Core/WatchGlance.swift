import Foundation

/// What the watch face's complication shows (docs/COMPANION.md › Apple Watch): how many sessions wait on you, the first of
/// them, and how many work. The watch app keeps it in the app group (`WatchGlanceStore`) whenever its list changes, and
/// the iPhone sends it as complication user info while a complication is on the face, which wakes the watch app even
/// when it is not open. Foundation only: the complication compiles it without the protocol.
struct WatchGlance: Codable, Equatable, Sendable {
    /// Sessions with an approval, a question, a failure or a limit.
    var waiting: Int
    /// What the first of them asks ("Run swift test"), or its title; nil when nothing waits.
    var first: String?
    var working: Int
    /// The computer answered the last time the iPhone asked.
    var connected: Bool
    /// When the iPhone last knew this (seconds since 1970).
    var updated: Double

    static let empty = WatchGlance(waiting: 0, first: nil, working: 0, connected: false, updated: 0)

    /// The key of the glance in the complication user info and in the app group.
    static let key = "watch.glance"

    /// Older than this, the complication shows the count dimmed: the iPhone has not said anything for a while.
    static let staleAfter: TimeInterval = 2 * 60 * 60

    func isStale(now: Date = Date()) -> Bool {
        updated > 0 && now.timeIntervalSince1970 - updated > Self.staleAfter
    }

    /// The same glance, apart from when it was made: a newer time alone is no reason to wake the watch.
    func sameAs(_ other: WatchGlance) -> Bool {
        waiting == other.waiting && first == other.first && working == other.working && connected == other.connected
    }
}

/// The glance in the app group the watch app and its complication share.
enum WatchGlanceStore {
    static let suite = "group.nl.imdigital.nook.companion"

    static func load(_ defaults: UserDefaults? = UserDefaults(suiteName: suite)) -> WatchGlance {
        guard let data = defaults?.data(forKey: WatchGlance.key),
              let glance = try? JSONDecoder().decode(WatchGlance.self, from: data) else { return .empty }
        return glance
    }

    /// Saves it; true when it differs from what was kept, so the complication is only reloaded for a change.
    @discardableResult
    static func save(_ glance: WatchGlance, _ defaults: UserDefaults? = UserDefaults(suiteName: suite)) -> Bool {
        let kept = load(defaults)
        guard kept != glance, let data = try? JSONEncoder().encode(glance) else { return false }
        defaults?.set(data, forKey: WatchGlance.key)
        return !kept.sameAs(glance) || kept.isStale() != glance.isStale()
    }
}
