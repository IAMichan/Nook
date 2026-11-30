import Foundation

/// Two pieces of the Mac's own work on the phone: a session's git step (`CompanionFeature.gitQuick`, `CompanionGit.swift`)
/// and the scheduled tasks (`CompanionFeature.scheduledTasks`, `CompanionTasks.swift`).
extension CompanionClient {
    // MARK: Commit, push and pull request

    /// Whether this phone may take a session's git step: the Mac offers it and lets the phone act.
    var takesGitSteps: Bool { can(CompanionFeature.gitQuick) && allows(.operate) }

    /// What the session's branch needs now; nil when the Mac cannot say (an older Mac, no repository, unreachable).
    func gitQuick(_ sessionID: String) async -> GitQuickDigest? {
        #if DEBUG
        if Self.isDemo { return Self.demoGit }
        #endif
        guard takesGitSteps else { return nil }
        return await perform(CompanionRequest(op: .git, session: sessionID), quiet: true)?.gitQuick
    }

    /// Starts `step` on the Mac; `confirmed` is the yes to pushing to the default branch. The answer holds the step under
    /// way, or the state as it is now when the step no longer applies.
    func gitAct(_ sessionID: String, step: String, confirmed: Bool) async -> GitQuickDigest? {
        #if DEBUG
        if Self.isDemo {
            var digest = Self.demoGit
            digest.steps = []
            digest.progress = String(localized: "Writing the commit message…")
            return digest
        }
        #endif
        guard takesGitSteps else { return nil }
        return await perform(CompanionRequest(op: .gitAct, session: sessionID, item: step, allow: confirmed))?.gitQuick
    }

    // MARK: Scheduled tasks

    /// Whether the Mac shows its scheduled tasks to this phone.
    var showsScheduledTasks: Bool { can(CompanionFeature.scheduledTasks) && allows(.read) }

    func loadScheduledTasks() async {
        #if DEBUG
        if Self.isDemo {
            if scheduledTasks == nil { scheduledTasks = Self.demoTasks }
            return
        }
        #endif
        guard can(CompanionFeature.scheduledTasks), allows(.read) else { return }
        if let tasks = await perform(CompanionRequest(op: .tasks), quiet: true)?.tasks, tasks != scheduledTasks {
            scheduledTasks = tasks
        }
    }

    /// Runs, pauses, resumes or deletes a task on the Mac. A run now that cannot start says why.
    func taskAct(_ task: ScheduledTaskDigest, _ act: ScheduledTaskAct) async {
        #if DEBUG
        if Self.isDemo {
            var tasks = scheduledTasks ?? []
            switch act {
            case .delete: tasks.removeAll { $0.id == task.id }
            case .pause, .resume:
                if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index].enabled = act == .resume }
            case .runNow:
                if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index].running = true }
            }
            scheduledTasks = tasks
            return
        }
        #endif
        guard can(CompanionFeature.scheduledTasks), allows(.operate) else { return }
        guard let response = await perform(CompanionRequest(op: .taskAct, item: task.id, text: act.rawValue)) else { return }
        if let tasks = response.tasks, tasks != scheduledTasks { scheduledTasks = tasks }
        switch response.message {
        case "busy": notice = String(localized: "\(task.title) is already running.")
        case "off": notice = String(localized: "Scheduled tasks are switched off in Nook › Settings on your Mac.")
        default: break
        }
    }
}

#if DEBUG
extension CompanionClient {
    /// The demo's branch (`-NookDemo`): changes on a branch with an open pull request.
    static var demoGit: GitQuickDigest {
        GitQuickDigest(steps: [.init(id: "commitPush", label: String(localized: "Commit & push"), pushes: true, startsBranch: false),
                               .init(id: "branchCommitPushPR", label: String(localized: "New branch & PR"), pushes: true, startsBranch: true)],
                       branch: "fix/relay", defaultBranch: false,
                       note: String(localized: "Adds to the open pull request of this branch."), changed: 3)
    }

    static var demoTasks: [ScheduledTaskDigest] {
        let now = Date().timeIntervalSince1970
        return [
            ScheduledTaskDigest(id: "t1", title: "Morning mail", prompt: "Check my mail and draft the replies.",
                                schedule: "Every weekday at 08:30", target: .nook, enabled: true, running: false, done: false,
                                nextRun: now + 9 * 3600, lastRun: now - 15 * 3600, lastStatus: "succeeded"),
            ScheduledTaskDigest(id: "t2", title: "Nightly dependency check", prompt: "Look for outdated packages and open a PR.",
                                schedule: "Every day at 02:00", target: .session, enabled: true, running: false, done: false,
                                nextRun: now + 3 * 3600, lastRun: now - 21 * 3600, lastStatus: "failed",
                                lastError: "The build failed after the update."),
            ScheduledTaskDigest(id: "t3", title: "Weekly report", prompt: "Summarize what my agents finished this week.",
                                schedule: "Fridays at 17:00", target: .nook, enabled: false, running: false, done: false),
        ]
    }
}
#endif
