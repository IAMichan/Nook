import Foundation

/// Scheduled tasks on the phone (`CompanionFeature.scheduledTasks`, `CompanionTasks.swift`): the list the Mac's Nook tab
/// and Settings show, with run now, pause, resume and delete, through the same store and with the same results.
extension CompanionServer {
    func scheduledTasks(_ request: CompanionRequest, app: AppModel) -> CompanionResponse {
        CompanionResponse(id: request.id, ok: true, tasks: taskDigests(app))
    }

    /// Runs, pauses, resumes or deletes one task; the answer holds the list as it is then, and `message` what a run now
    /// did ("started", "busy" or "off": scheduled tasks are switched off in Settings).
    func taskAct(_ request: CompanionRequest, app: AppModel) -> CompanionResponse {
        let store = ScheduledTaskStore.shared
        guard let id = request.item.flatMap(UUID.init(uuidString:)), let act = request.text.flatMap(ScheduledTaskAct.init(rawValue:))
        else { return .failure(request.id, .badRequest) }
        guard let task = store.task(id) else { return .failure(request.id, .unknownItem) }
        var message: String?
        switch act {
        case .runNow:
            switch store.runNow(id) {
            case .started: message = "started"
            case .busy: message = "busy"
            case .notAvailable: message = "off"
            }
        case .pause: store.setEnabled(id, false)
        case .resume: store.setEnabled(id, true)
        case .delete: store.delete(id)
        }
        audit("task_" + act.rawValue, task.title)
        return CompanionResponse(id: request.id, ok: true, message: message, tasks: taskDigests(app))
    }

    private func taskDigests(_ app: AppModel) -> [ScheduledTaskDigest] {
        let store = ScheduledTaskStore.shared
        return store.tasks.map { task in
            let target: ScheduledTaskDigest.Target
            var session: String?
            switch task.target {
            case .nook: target = .nook
            case .existingSession(let id, _):
                target = .session
                session = id.uuidString
            // A workflow runs agent sessions too; the companion shows it with the session tasks.
            case .newSession, .workflow: target = .session
            }
            let running = store.isRunning(task.id)
            return ScheduledTaskDigest(
                id: task.id.uuidString, title: CompanionPolicy.clip(task.title, limit: 120),
                prompt: CompanionPolicy.clip(task.prompt, limit: 600), schedule: ScheduledTaskText.summary(task.rule),
                target: target, enabled: task.enabled, running: running, done: task.isDone,
                nextRun: task.enabled ? task.nextRun?.timeIntervalSince1970 : nil,
                lastRun: task.lastRun?.timeIntervalSince1970, lastStatus: task.lastStatus?.rawValue,
                lastError: task.lastError.map { CompanionPolicy.clip($0, limit: 300) },
                conversation: task.target.isNook ? app.chat.conversation(forTask: task.id)?.id.uuidString : nil,
                session: session)
        }
    }
}
