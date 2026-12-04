import Foundation

// Typed turn results in a session: a caller (session_start, delegate_task, a workflow step) gave an output schema; when a
// turn ends well, its last message is checked against it (`OutputContract.evaluate`). A reply that does not match goes
// back to the agent once with the problems, queued for right after the turn, so the session reads as still working and
// a delegating parent hears of it only after the corrected answer.

extension WorkspaceManager {
    /// Checks the turn that just ended; true when the agent was asked once more for a matching result.
    func retryTypedResult(_ id: UUID) -> Bool {
        guard var contract = run(id)?.outputContract, !contract.isSettled else { return false }
        let retry = contract.evaluate(reply: lastAssistantText(id))
        update(id) { $0.outputContract = contract }
        guard let retry else {
            if let error = contract.error, !error.isEmpty {
                append(id, RunEvent(kind: .system, text: tr("ws.event.typedResultMismatch")))
            }
            return false
        }
        append(id, RunEvent(kind: .system, text: tr("ws.event.typedResultRetry")))
        enqueue(id, text: retry, origin: .notice)
        return true
    }

    /// The last thing the agent said in this session, whole (not clipped like a task's summary).
    func lastAssistantText(_ id: UUID) -> String {
        loadTimeline(id)
        return timeline(id).last { $0.kind == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .text ?? ""
    }

    /// A new typed result for the session's next turn (a workflow step that goes on in an earlier step's session); nil
    /// asks for none.
    func setOutputContract(_ id: UUID, schema: String?) {
        guard run(id) != nil else { return }
        update(id) { $0.outputContract = schema.map(OutputContract.init(schema:)) }
    }
}
