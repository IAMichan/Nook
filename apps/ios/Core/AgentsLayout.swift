import Foundation

// The Agents list as the Mac's list reads with "Group by project" on (docs/COMPANION.md, "Agents tab"): the sessions
// under their project's folder, and the folder a new session for that project starts in. Foundation only, so it is
// tested on the Mac (NookTests).

/// The sessions of one project, in the order the list gave them (newest first).
struct ProjectGroup<Item>: Identifiable {
    /// The folder the sessions work in, as the Mac names it; empty for sessions without one.
    let folder: String
    var items: [Item]
    var id: String { folder }
}

enum ProjectGroups {
    /// `items` under their folder: a project comes where its first (newest) session is, and each keeps its own order.
    static func group<Item>(_ items: [Item], folder: (Item) -> String) -> [ProjectGroup<Item>] {
        var order: [String] = []
        var byFolder: [String: [Item]] = [:]
        for item in items {
            let key = folder(item).trimmingCharacters(in: .whitespacesAndNewlines)
            if byFolder[key] == nil { order.append(key) }
            byFolder[key, default: []].append(item)
        }
        return order.map { ProjectGroup(folder: $0, items: byFolder[$0] ?? []) }
    }

    /// The project folder on the Mac a new session for `folder` starts in: the project the Mac offers by that name, else
    /// the one whose folder has that name. Nil when the Mac offers none (a folder you never started a session in).
    static func path(forFolder folder: String, in projects: [(name: String, path: String)]) -> String? {
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let named = projects.first(where: { $0.name == name }) { return named.path }
        return projects.first { ($0.path as NSString).lastPathComponent == name }?.path
    }

    /// The folded projects as one stored line each, so the choice is remembered (`@AppStorage` keeps a string).
    static func encode(_ folded: Set<String>) -> String { folded.sorted().joined(separator: "\n") }
    static func decode(_ stored: String) -> Set<String> {
        Set(stored.split(separator: "\n", omittingEmptySubsequences: true).map(String.init))
    }
}

/// The Agents list as the Mac's sidebar holds it, from the place the Mac gives each session (`SessionDigest.place`),
/// laid out so the phone reads at a glance what works and what is done: *Working* (every session at work that needs
/// nothing from you, also a pinned one and one the Mac keeps in Active because its "Show working" is off), *Waiting on
/// you* (what needs you, as the Mac sorts it), Pinned, *Done* (the rest of the Mac's Active: finished and not settled
/// yet, under their projects when the Mac groups by project), then Snoozed and Settled, each in the Mac's order,
/// sub-threads under the session they came from. A session the Mac's list does not hold (an approval of an agent it
/// only sees) waits on top when it needs you, else goes at the end of Done.
struct MacListLanes {
    var working: [SessionDigest] = []
    var waiting: [SessionDigest] = []
    var pinned: [SessionDigest] = []
    /// The Mac's Active without what works or waits: finished sessions you have not settled yet.
    var active: [SessionDigest] = []
    var snoozed: [SessionDigest] = []
    var settled: [SessionDigest] = []
    /// The Mac groups its Active sessions by project.
    var grouped = false

    /// Nil when the Mac sent no places (an older Mac): the phone then shelves the sessions itself.
    static func place(_ sessions: [SessionDigest], needsYou: (SessionDigest) -> Bool) -> MacListLanes? {
        guard sessions.contains(where: { $0.place != nil }) else { return nil }
        var lanes = MacListLanes()
        var unplaced: [SessionDigest] = []
        let ranked = sessions.sorted { ($0.place?.rank ?? .max, -$0.updated) < ($1.place?.rank ?? .max, -$1.updated) }
        for session in ranked {
            guard let place = session.place else {
                if needsYou(session) { lanes.waiting.append(session) } else { unplaced.append(session) }
                continue
            }
            if place.grouped == true { lanes.grouped = true }
            switch place.shelf {
            case "pinned":
                // At work it shows with the rest of what works; the pin brings it back on top once it is done.
                if !needsYou(session), session.attention == "working" { lanes.working.append(session) } else { lanes.pinned.append(session) }
            case "working": lanes.working.append(session)
            case "snoozed": lanes.snoozed.append(session)
            case "settled": lanes.settled.append(session)
            default:
                if needsYou(session) {
                    lanes.waiting.append(session)
                } else if session.attention == "working" {
                    lanes.working.append(session)
                } else {
                    lanes.active.append(session)
                }
            }
        }
        lanes.active += unplaced
        return lanes
    }
}
