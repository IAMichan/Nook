import Foundation

// Scheduled tasks on the phone (`CompanionFeature.scheduledTasks`): the work Nook and the agents do by themselves, as the
// Mac lists it in its Nook tab and Settings. `tasks` lists them (`tasks` in the answer); `taskAct` (`item`: the task's
// id, `text`: a `ScheduledTaskAct`) runs one now, pauses or resumes it, or deletes it, and answers with the list as it
// is then. A new task, or a changed one, is asked of Nook in words ("every morning at nine, check my mail"): Nook has the
// tools to plan it, and the Mac's editor stays the place for its finer settings.

/// One scheduled task, as the Mac's list shows it.
struct ScheduledTaskDigest: Codable, Equatable, Sendable, Identifiable {
    /// Who does the work.
    enum Target: String, Codable, Sendable {
        /// Nook itself, in a conversation of its own per run.
        case nook
        /// A coding agent, in a new session or one that exists.
        case session
        /// Unknown to this side (a newer Mac).
        case other

        init(from decoder: Decoder) throws {
            self = Target(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .other
        }
    }

    var id: String
    var title: String
    /// What the task asks, clipped.
    var prompt: String
    /// When it runs, in the Mac's words ("Every day at 09:00", "When Lisa writes").
    var schedule: String
    var target: Target
    var enabled: Bool
    var running: Bool
    /// A once-task that ran: nothing more to do.
    var done: Bool
    /// The next run (seconds since 1970); nil when it waits for an event, is paused or done.
    var nextRun: Double?
    var lastRun: Double?
    /// "succeeded", "failed", "skipped" or "running".
    var lastStatus: String?
    var lastError: String?
    /// Where its latest run can be read: a Nook conversation (`conversation`) or a session (`session`).
    var conversation: String?
    var session: String?

    /// Waits to run: on, and not finished.
    var active: Bool { enabled && !done }
}

/// What `taskAct` does to a task (`CompanionRequest.text`).
enum ScheduledTaskAct: String, Codable, Sendable, CaseIterable {
    case runNow, pause, resume, delete
}

enum ScheduledTaskOrder {
    /// The list as the Mac shows it: what will run first (running ones on top), then the paused and finished ones.
    static func sorted(_ tasks: [ScheduledTaskDigest]) -> (active: [ScheduledTaskDigest], resting: [ScheduledTaskDigest]) {
        let byNext = tasks.sorted {
            ($0.running ? 0 : 1, $0.nextRun ?? .greatestFiniteMagnitude, $0.title) < ($1.running ? 0 : 1, $1.nextRun ?? .greatestFiniteMagnitude, $1.title)
        }
        return (byNext.filter(\.active), byNext.filter { !$0.active })
    }
}
