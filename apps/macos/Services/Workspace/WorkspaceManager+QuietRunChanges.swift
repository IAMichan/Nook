import Foundation

// What a streaming agent changes on its session many times a turn without anything to decide: the time of its last
// activity and where its conversation stands (the chain head Claude Code reports with every message). Written straight
// into `runs`, each of those republished the whole session list, and every view that observes the manager (the Agents
// list, the session panels, the inbox, the badges) was drawn again: with twenty agents at work that was dozens of full
// redraws a second. They wait here instead and reach `runs` together, in one write, at most every
// `QuietRunChanges.interval`, however many sessions stream. A real change to a session (`update`) takes its waiting
// ones along, so a turn's end, a status or a save always holds them.
extension WorkspaceManager {
    /// Session `id` was active at `date`; shown in the list within `QuietRunChanges.interval`.
    func noteQuietActivity(_ id: UUID, at date: Date) {
        // A summary Nook runs on its own is no activity of yours (see `update`).
        guard !idleCompacting.contains(id) else { return }
        quietChanges.activity[id] = max(date, quietChanges.activity[id] ?? date)
        scheduleQuietFlush()
    }

    /// The agent's conversation in session `id` now ends at chain entry `uuid`.
    func noteQuietHead(_ id: UUID, _ uuid: String) {
        quietChanges.heads[id] = uuid
        scheduleQuietFlush()
    }

    /// The conversation head of session `id`, counting one that still waits.
    func conversationHead(_ id: UUID) -> String? {
        quietChanges.heads[id] ?? run(id)?.conversation?.head
    }

    /// Folds what waits for session `id` into `run` (a copy about to be written back by `update`).
    func applyQuietChanges(_ id: UUID, to run: inout WorkspaceRun) {
        if let date = quietChanges.activity.removeValue(forKey: id), date > run.updatedAt { run.updatedAt = date }
        if let head = quietChanges.heads.removeValue(forKey: id) {
            var log = run.conversation ?? ConversationLog(session: run.providerSessionID, provider: run.provider)
            log.noteHead(head)
            run.conversation = log
        }
    }

    /// Writes everything that waits into `runs` at once: one change of the list, one redraw.
    func flushQuietChanges() {
        quietChanges.flush?.cancel()
        quietChanges.flush = nil
        guard !quietChanges.isEmpty else { return }
        // Only the sessions that wait, found by position: this runs every second while agents stream, and walking (and
        // copying) every session to find the few that changed cost more than the change itself.
        let waiting = Set(quietChanges.activity.keys).union(quietChanges.heads.keys)
        let positions = waiting.compactMap { runIndex($0) }.sorted()
        var list = runs
        var changedIndices: [Int] = []
        changedIndices.reserveCapacity(positions.count)
        for index in positions {
            let id = list[index].id
            let before = list[index]
            applyQuietChanges(id, to: &list[index])
            if list[index] != before { changedIndices.append(index) }
        }
        // Sessions no longer in the list leave nothing behind.
        quietChanges.removeAll()
        if !changedIndices.isEmpty {
            changingRunIndices = changedIndices
            runs = list
        }
    }

    private func scheduleQuietFlush() {
        guard quietChanges.flush == nil else { return }
        quietChanges.flush = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: QuietRunChanges.interval)
            guard let self, !Task.isCancelled else { return }
            self.quietChanges.flush = nil
            self.flushQuietChanges()
        }
    }
}

/// The changes `WorkspaceManager+QuietRunChanges` holds back until the next shared write of `runs`.
struct QuietRunChanges {
    /// How often waiting changes reach the session list: the list's "last active" and order may be this much behind.
    static let interval: UInt64 = 1_000_000_000

    var activity: [UUID: Date] = [:]
    var heads: [UUID: String] = [:]
    var flush: Task<Void, Never>?

    var isEmpty: Bool { activity.isEmpty && heads.isEmpty }

    func waits(_ id: UUID) -> Bool { activity[id] != nil || heads[id] != nil }

    mutating func removeAll() {
        activity.removeAll()
        heads.removeAll()
    }

    mutating func forget(_ id: UUID) {
        activity[id] = nil
        heads[id] = nil
    }
}
