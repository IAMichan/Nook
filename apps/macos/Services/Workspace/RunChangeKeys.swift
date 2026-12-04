import Foundation

// What the subscribers to the session list compare to tell whether a change concerns them. `runs` changes many times a
// second while agents work, and each subscriber runs its comparison for every change: these keep it to plain values,
// without formatting text or building arrays per session. Foundation only, tested in `RunChangeKeysTests`.

/// What a session asks of you, as Nook's task ring reads it (`AppModel`'s subscription to the sessions).
struct RunAskKey: Equatable {
    var id: UUID
    var status: RunStatus
    var archived: Bool
    var approvals: Int
    var questions: Int
}

extension WorkspaceRun {
    /// The same sessions in the same order with the same statuses; the rest may differ.
    static func sameStatuses(_ lhs: [WorkspaceRun], _ rhs: [WorkspaceRun]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices where lhs[index].id != rhs[index].id || lhs[index].status != rhs[index].status {
            return false
        }
        return true
    }
}
