import Foundation

// The arguments of the newer bridge tools, checked before anything happens: scheduled tasks, pull request watches,
// clicking and typing in Nook's browser, and asking for a secret. Also the ledger that makes a retried call return the
// first answer. Foundation only, so the tests cover every rule here; WorkspaceBridge does the work.

/// An argument an agent got wrong, in words it can act on.
struct BridgeArgumentError: Error, Equatable, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Reading JSON values the way agents send them: a number may arrive as 5, 5.0 or "5".
enum BridgeArgs {
    static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func int(_ value: Any?) -> Int? {
        if value is Bool { return nil }
        if let number = value as? Int { return number }
        if let number = value as? Double, number.rounded() == number, abs(number) < 1e9 { return Int(number) }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let text = value as? String {
            switch text.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        return nil
    }
}

// MARK: - Retries

/// Remembers the answer to a call that carried a `client_request_id`, per caller and tool, so a retry (the agent's MCP
/// client timed out, the agent asked again) gets the same answer instead of a second task or a second run. A call that
/// is still waiting for the user's decision is in flight: a retry then gets no second approval card. Bounded.
struct BridgeRequestLedger: Sendable {
    enum Claim: Equatable, Sendable {
        /// First time: go ahead, and `finish` or `abandon` it afterwards.
        case new
        /// The same call is still waiting (for the user, say).
        case inFlight
        /// The same call already finished with this answer.
        case done(String)
    }

    private var answers: [String: String] = [:]
    private var order: [String] = []
    private var pending: Set<String> = []
    let capacity: Int

    init(capacity: Int = 200) { self.capacity = max(1, capacity) }

    /// The key of one call; nil without a client_request_id, which means "no deduplication".
    static func key(caller: String, tool: BridgeTool, requestID: Any?) -> String? {
        guard let id = BridgeArgs.string(requestID) else { return nil }
        return caller + "|" + tool.rawValue + "|" + String(id.prefix(200))
    }

    mutating func claim(_ key: String) -> Claim {
        if let answer = answers[key] { return .done(answer) }
        guard pending.insert(key).inserted else { return .inFlight }
        return .new
    }

    /// The call finished: a retry from now on gets `answer`.
    mutating func finish(_ key: String, answer: String) {
        pending.remove(key)
        if answers.updateValue(answer, forKey: key) == nil { order.append(key) }
        while order.count > capacity { answers.removeValue(forKey: order.removeFirst()) }
    }

    /// The call ended without an answer worth repeating (refused, failed): a retry may try again.
    mutating func abandon(_ key: String) { pending.remove(key) }
}

// MARK: - Scheduled tasks

/// A scheduled task as an agent proposes it, checked.
struct BridgeScheduleDraft: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        /// Each run starts a new session there; nil fields take the caller's folder and agent.
        case newSession(path: String?, agent: String?)
        /// Each run sends the prompt to the calling session.
        case thisSession
        /// Each run sends the prompt to this session (one of the user's sessions in Nook).
        case session(UUID)
    }

    var title: String
    var prompt: String
    var rule: ScheduleRule
    var target: Target
    var permission: PermissionPolicy
    var enabled: Bool
    /// With a session target: each run starts a fresh conversation there instead of continuing it.
    var fresh = false
}

/// A change to a scheduled task; nil fields stay as they are.
struct BridgeScheduleChange: Equatable, Sendable {
    var id: UUID
    var title: String?
    var prompt: String?
    var rule: ScheduleRule?
    var permission: PermissionPolicy?
    var enabled: Bool?
    /// Where runs go from now on (moving the task); nil keeps it.
    var target: BridgeScheduleDraft.Target?
    /// Fresh conversation each run (true) or continue (false), for a session target; nil keeps it.
    var fresh: Bool?

    var isEmpty: Bool {
        title == nil && prompt == nil && rule == nil && permission == nil && enabled == nil && target == nil && fresh == nil
    }

    func applied(to task: ScheduledTask) -> ScheduledTask {
        var copy = task
        if let title { copy.title = title }
        if let prompt { copy.prompt = prompt }
        if let rule { copy.rule = rule }
        if let enabled { copy.enabled = enabled }
        return copy
    }
}

enum BridgeScheduleArguments {
    static let maxTitle = 80
    static let maxPrompt = 20_000
    /// A week: anything rarer is a fixed time.
    static let maxIntervalMinutes = 7 * 24 * 60
    static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// The schedule and rights fields that schedule_task and update_scheduled_task share.
    static var scheduleProperties: [String: Any] {
        [
            "every_minutes": ["type": "integer", "description": "Interval in minutes after the previous run finishes (1...\(maxIntervalMinutes))."],
            "at": ["type": "string", "description": "Local 24-hour time, \"HH:MM\"."],
            "weekdays": ["type": "array", "items": ["type": "string", "enum": weekdayNames],
                         "description": "With at: days to run (default all)."],
            "rights": ["type": "string", "enum": [PermissionPolicy.ask.rawValue, PermissionPolicy.acceptEdits.rawValue],
                       "description": "ask (default) or acceptEdits; never above yours."],
            "once_at": ["type": "string", "description": "Run once at local time \"YYYY-MM-DD HH:MM\"."],
            "enabled": ["type": "boolean", "description": "Default true for new tasks."],
            "target": ["type": "string", "enum": ["new_session", "this_session", "session"],
                       "description": "new_session (in project_path), this_session, or session (session_id)."],
            "session_id": ["type": "string", "description": "With target session: id from session_list."],
            "conversation": ["type": "string", "enum": ["continue", "fresh"],
                             "description": "With session target: continue (default) or fresh each run."]
        ]
    }

    /// `once_at`: "2026-11-12 09:30", "2026-11-12T09:30", or ISO 8601 with a zone. Local time when no zone is given.
    static func onceDate(_ text: String, timeZone: TimeZone = .current) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: trimmed) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    /// The target fields; nil when none is given. `defaultTarget` is what a missing `target` means.
    static func target(_ arguments: [String: Any], defaultTarget: String?) -> Result<(BridgeScheduleDraft.Target, Bool?)?, BridgeArgumentError> {
        let conversation = BridgeArgs.string(arguments["conversation"])?.lowercased()
        var fresh: Bool?
        switch conversation {
        case nil: fresh = nil
        case "continue": fresh = false
        case "fresh": fresh = true
        default: return .failure(BridgeArgumentError("conversation must be continue or fresh."))
        }
        let path = BridgeArgs.string(arguments["project_path"])
        let agent = BridgeArgs.string(arguments["agent"])?.lowercased()
        let sessionID = BridgeArgs.string(arguments["session_id"])
        let inferred: String? = sessionID != nil ? "session" : (path != nil || agent != nil ? "new_session" : nil)
        guard let name = BridgeArgs.string(arguments["target"]) ?? inferred ?? defaultTarget else {
            return .success(nil)
        }
        switch name {
        case "new_session":
            guard sessionID == nil else { return .failure(BridgeArgumentError("session_id only goes with target session.")) }
            guard fresh == nil else { return .failure(BridgeArgumentError("conversation only goes with this_session or session.")) }
            return .success((.newSession(path: path, agent: agent), nil))
        case "this_session":
            guard path == nil, agent == nil, sessionID == nil else {
                return .failure(BridgeArgumentError("project_path and agent only go with target new_session, session_id with session."))
            }
            return .success((.thisSession, fresh))
        case "session":
            guard path == nil, agent == nil else {
                return .failure(BridgeArgumentError("project_path and agent only go with target new_session."))
            }
            guard let raw = sessionID, let id = UUID(uuidString: raw.hasPrefix("run:") ? String(raw.dropFirst(4)) : raw) else {
                return .failure(BridgeArgumentError("target session needs session_id, a session id from session_list."))
            }
            return .success((.session(id), fresh))
        default:
            return .failure(BridgeArgumentError("target must be new_session, this_session or session."))
        }
    }

    /// The schedule in the arguments; nil when none is given.
    static func rule(_ arguments: [String: Any]) -> Result<ScheduleRule?, BridgeArgumentError> {
        // JSON null counts as not given.
        let every = arguments["every_minutes"].flatMap { $0 is NSNull ? nil : $0 }
        let at = BridgeArgs.string(arguments["at"])
        let days = arguments["weekdays"].flatMap { $0 is NSNull ? nil : $0 }
        if let once = BridgeArgs.string(arguments["once_at"]) {
            guard every == nil, at == nil, days == nil else {
                return .failure(BridgeArgumentError("once_at goes alone: not with every_minutes, at or weekdays."))
            }
            guard let date = onceDate(once) else {
                return .failure(BridgeArgumentError("once_at must be a local date and time as \"YYYY-MM-DD HH:MM\", for example \"2026-11-12 09:30\"."))
            }
            return .success(.once(at: date))
        }
        if every != nil, at != nil {
            return .failure(BridgeArgumentError("Give either every_minutes or at, not both."))
        }
        if let every {
            guard let minutes = BridgeArgs.int(every), (1...maxIntervalMinutes).contains(minutes) else {
                return .failure(BridgeArgumentError("every_minutes must be a whole number from 1 to \(maxIntervalMinutes)."))
            }
            if days != nil { return .failure(BridgeArgumentError("weekdays only go with at.")) }
            return .success(.interval(seconds: minutes * 60))
        }
        guard let at else {
            if days != nil { return .failure(BridgeArgumentError("weekdays only go with at.")) }
            return .success(nil)
        }
        let parts = at.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count <= 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else {
            return .failure(BridgeArgumentError("at must be a time as \"HH:MM\", for example \"09:30\"."))
        }
        var weekdays = Set<Int>()
        if let days {
            guard let list = days as? [Any] else { return .failure(BridgeArgumentError("weekdays must be a list such as [\"mon\", \"fri\"].")) }
            for day in list {
                guard let name = (day as? String)?.lowercased().prefix(3), let index = weekdayNames.firstIndex(of: String(name)) else {
                    return .failure(BridgeArgumentError("Unknown weekday \"\(day)\"; use sun, mon, tue, wed, thu, fri or sat."))
                }
                weekdays.insert(index + 1)
            }
        }
        return .success(.fixedTime(hour: hour, minute: minute, weekdays: weekdays))
    }

    /// The rights a task asks for: never full rights, and never more than the caller has (when Nook knows that).
    static func permission(_ value: Any?, caller: PermissionPolicy?) -> Result<PermissionPolicy?, BridgeArgumentError> {
        guard let value, !(value is NSNull) else { return .success(nil) }
        guard let raw = BridgeArgs.string(value), let policy = PermissionPolicy(rawValue: raw) else {
            return .failure(BridgeArgumentError("rights must be ask or acceptEdits."))
        }
        if !policy.isUnattendedSafe {
            return .failure(BridgeArgumentError("A scheduled task never runs with \(policy.rawValue) rights; use ask or acceptEdits."))
        }
        if let caller, rank(policy) > rank(caller) {
            return .failure(BridgeArgumentError("A scheduled task cannot have more rights than you (\(caller.rawValue))."))
        }
        return .success(policy)
    }

    private static func rank(_ policy: PermissionPolicy) -> Int { policy.rank }

    private static func text(_ value: Any?, field: String, limit: Int) -> Result<String?, BridgeArgumentError> {
        guard let value, !(value is NSNull) else { return .success(nil) }
        guard let text = BridgeArgs.string(value) else { return .failure(BridgeArgumentError("\(field) must not be empty.")) }
        guard text.count <= limit else { return .failure(BridgeArgumentError("\(field) is too long (at most \(limit) characters).")) }
        return .success(text)
    }

    static func create(_ arguments: [String: Any], caller: PermissionPolicy?) -> Result<BridgeScheduleDraft, BridgeArgumentError> {
        do {
            guard let title = try text(arguments["title"], field: "title", limit: maxTitle).get() else {
                return .failure(BridgeArgumentError("Give the task a title."))
            }
            guard let prompt = try text(arguments["prompt"], field: "prompt", limit: maxPrompt).get() else {
                return .failure(BridgeArgumentError("Give the prompt the task runs."))
            }
            guard let rule = try rule(arguments).get() else {
                return .failure(BridgeArgumentError("Give a schedule: every_minutes, at with optional weekdays, or once_at."))
            }
            let (target, fresh) = try self.target(arguments, defaultTarget: "new_session").get() ?? (.newSession(path: nil, agent: nil), nil)
            let permission = try permission(arguments["rights"], caller: caller).get() ?? .ask
            let enabled = arguments["enabled"].flatMap(BridgeArgs.bool) ?? true
            return .success(BridgeScheduleDraft(title: title, prompt: prompt, rule: rule, target: target,
                                                permission: permission, enabled: enabled, fresh: fresh ?? false))
        } catch {
            // `Result.get()` throws its own error type, so this is always a BridgeArgumentError.
            return .failure(error)
        }
    }

    static func update(_ arguments: [String: Any], caller: PermissionPolicy?) -> Result<BridgeScheduleChange, BridgeArgumentError> {
        guard let raw = BridgeArgs.string(arguments["task_id"]), let id = UUID(uuidString: raw) else {
            return .failure(BridgeArgumentError("Give the task_id from list_scheduled_tasks."))
        }
        do {
            var change = BridgeScheduleChange(id: id)
            change.title = try text(arguments["title"], field: "title", limit: maxTitle).get()
            change.prompt = try text(arguments["prompt"], field: "prompt", limit: maxPrompt).get()
            change.rule = try rule(arguments).get()
            change.permission = try permission(arguments["rights"], caller: caller).get()
            if let value = arguments["enabled"], !(value is NSNull) {
                guard let flag = BridgeArgs.bool(value) else { return .failure(BridgeArgumentError("enabled must be true or false.")) }
                change.enabled = flag
            }
            if let (target, fresh) = try self.target(arguments, defaultTarget: nil).get() {
                change.target = target
                change.fresh = fresh
            } else if let conversation = BridgeArgs.string(arguments["conversation"])?.lowercased() {
                guard conversation == "continue" || conversation == "fresh" else {
                    return .failure(BridgeArgumentError("conversation must be continue or fresh."))
                }
                change.fresh = conversation == "fresh"
            }
            guard !change.isEmpty else {
                return .failure(BridgeArgumentError("Nothing to change: give a title, prompt, schedule, rights, enabled or target."))
            }
            return .success(change)
        } catch {
            // `Result.get()` throws its own error type, so this is always a BridgeArgumentError.
            return .failure(error)
        }
    }

    /// "every 30 min", "at 09:00 every day", "at 09:00 on mon, fri", "when its webhook is called".
    static func describe(_ rule: ScheduleRule) -> String {
        switch rule {
        case .interval(let seconds):
            let minutes = max(1, seconds / 60)
            return minutes % 60 == 0 ? "every \(minutes / 60) h" : "every \(minutes) min"
        case .fixedTime(let hour, let minute, let weekdays):
            let time = String(format: "%02d:%02d", hour, minute)
            let days = weekdays.sorted().compactMap { (1...7).contains($0) ? weekdayNames[$0 - 1] : nil }
            return days.isEmpty || days.count == 7 ? "at \(time) every day" : "at \(time) on " + days.joined(separator: ", ")
        case .webhook:
            return "when its webhook is called"
        case .once(let at):
            return "once at " + ISO8601DateFormatter().string(from: at)
        case .message:
            return NookSchedule.describe(rule)
        }
    }

    /// One task for list_scheduled_tasks. The prompt is cut short: the list is for finding a task, not reading it.
    static func render(_ task: ScheduledTask, permission: PermissionPolicy, running: Bool, autonomy: NookAutonomy? = nil) -> String {
        let iso = ISO8601DateFormatter()
        var line = "- \(task.id.uuidString) · \(task.title) · \(describe(task.rule)) · " + (task.enabled ? "on" : "off")
        switch task.target {
        case .newSession(let path, let provider, _): line += " · new \(provider) session in \(path)"
        case .existingSession(let id, let fresh):
            line += " · message to session \(id.uuidString)" + (fresh ? " (fresh conversation each run)" : " (continues the conversation)")
        case .nook: line += " · answered by Nook Chat in a conversation of its own"
        case .workflow(let name, let path): line += " · starts the workflow \"\(name)\" in \(path) (prompt as its input)"
        }
        // What a run of Nook's carries out by itself is the user's own choice (Nook Chat or the editor), not an agent's.
        if let autonomy, task.target.isNook { line += " · after a run \(autonomy.describe)" }
        line += " · rights \(permission.rawValue)"
        if running { line += " · running now" }
        if let next = task.nextRun { line += " · next \(iso.string(from: next))" }
        if task.isDone { line += " · done" }
        if let last = task.lastRun {
            line += " · last \(iso.string(from: last))" + (task.lastStatus.map { " (\($0.rawValue))" } ?? "")
        }
        let prompt = task.prompt.replacingOccurrences(of: "\n", with: " ")
        line += "\n  prompt: " + (prompt.count > 160 ? String(prompt.prefix(160)) + "…" : prompt)
        return line
    }
}

// MARK: - Pull requests

enum BridgePullRequestTarget {
    enum Parsed: Equatable, Sendable {
        /// The pull request of the caller's branch.
        case current
        case ref(PullRequestRef)
    }

    static var properties: [String: Any] {
        [
            "url": ["type": "string", "description": "PR/MR URL."],
            "number": ["type": "integer", "description": "PR/MR number in repository (default: your folder's remote)."],
            "repository": ["type": "string", "description": "With number: owner/repo."]
        ]
    }

    static func parse(_ arguments: [String: Any]) -> Result<Parsed, BridgeArgumentError> {
        if let url = BridgeArgs.string(arguments["url"]) {
            guard let ref = PullRequestRef.parse(url), ref.repository != nil else {
                return .failure(BridgeArgumentError("Nook does not recognise \"\(url)\" as a pull request address."))
            }
            return .success(.ref(ref))
        }
        let repository = BridgeArgs.string(arguments["repository"])
        if let value = arguments["number"], !(value is NSNull) {
            guard let number = BridgeArgs.int(value), number > 0 else {
                return .failure(BridgeArgumentError("number must be a positive whole number."))
            }
            if let repository {
                guard let ref = PullRequestRef.parse(repository + "#\(number)") else {
                    return .failure(BridgeArgumentError("repository must look like owner/repo."))
                }
                return .success(.ref(ref))
            }
            return .success(.ref(PullRequestRef(host: nil, hostName: nil, repository: nil, number: number, url: nil)))
        }
        if repository != nil { return .failure(BridgeArgumentError("repository goes with number.")) }
        return .success(.current)
    }
}

/// A pull request's status for get_pull_request_status, from the snapshot Nook's own watches use. Reviews and comments
/// come from other people: only who gave which verdict, and how many comments, never their text.
enum BridgePullRequestStatus {
    static func render(_ snapshot: PullRequestSnapshot, url: String) -> String {
        var lines = ["# Pull request \(url)", "State: \(snapshot.state)"]
        switch snapshot.checks {
        case "": lines.append("Checks: none")
        case "failure":
            lines.append("Checks: failure" + (snapshot.failedChecks.isEmpty ? "" : " (" + snapshot.failedChecks.prefix(12).joined(separator: ", ") + ")"))
        default: lines.append("Checks: \(snapshot.checks)")
        }
        // Each author's latest verdict; a plain comment does not undo an approval or a change request.
        var verdicts: [String: String] = [:]
        var order: [String] = []
        for review in snapshot.reviews where !review.verdict.isEmpty {
            if verdicts[review.author] == nil { order.append(review.author) }
            if review.verdict == "COMMENTED", let previous = verdicts[review.author], previous != "COMMENTED" { continue }
            verdicts[review.author] = review.verdict
        }
        lines.append("Reviews: " + (order.isEmpty ? "none"
            : order.map { "@\($0) " + (verdicts[$0] ?? "").lowercased().replacingOccurrences(of: "_", with: " ") }.joined(separator: ", ")))
        lines.append("Comments: \(snapshot.comments.count)")
        if snapshot.state == "open" {
            lines.append("Merge conflicts: " + (!snapshot.mergeabilityKnown ? "not known yet" : snapshot.conflicted ? "yes" : "no"))
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Browser interaction

/// The JavaScript behind browser_snapshot, browser_click, browser_type and browser_wait_for. Everything the agent sends
/// goes in as one JSON value, never pasted into the code, so a selector or text cannot break out of its string.
enum BridgeBrowserScript {
    /// How an element is found; one of these is needed.
    struct Target: Equatable, Sendable {
        var ref: String?
        var selector: String?
        var text: String?

        var json: [String: String] {
            var object: [String: String] = [:]
            if let ref { object["ref"] = ref }
            if let selector { object["selector"] = selector }
            if let text { object["text"] = text }
            return object
        }

        var summary: String { ref.map { "ref " + $0 } ?? selector.map { "selector " + $0 } ?? text.map { "text \"\($0)\"" } ?? "" }
    }

    static var targetProperties: [String: Any] {
        [
            "ref": ["type": "string", "description": "Element ref from browser_snapshot (e.g. \"e7\"; preferred)."],
            "selector": ["type": "string", "description": "Or CSS selector."],
            "text": ["type": "string", "description": "Or visible text of a link, button or label."]
        ]
    }

    static func target(_ arguments: [String: Any]) -> Result<Target, BridgeArgumentError> {
        let target = Target(ref: BridgeArgs.string(arguments["ref"]), selector: BridgeArgs.string(arguments["selector"]),
                            text: BridgeArgs.string(arguments["text"]))
        let given = [target.ref, target.selector, target.text].compactMap { $0 }.count
        guard given == 1 else {
            return .failure(BridgeArgumentError(given == 0 ? "Say which element: ref (from browser_snapshot), selector or text."
                                                           : "Give only one of ref, selector and text."))
        }
        if let ref = target.ref, !ref.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return .failure(BridgeArgumentError("A ref looks like \"e7\"; take it from browser_snapshot."))
        }
        return .success(target)
    }

    /// A value as a JavaScript literal (JSON is valid JavaScript).
    static func literal(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]) else { return "null" }
        let array = String(decoding: data, as: UTF8.self)
        // "[x]" → "x"; U+2028/2029 are valid JSON but end a line in older JavaScript.
        return String(array.dropFirst().dropLast())
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Finds the element for a target, shared by click and type. Visible text matches exactly first, then as a part.
    private static let finder = """
    function __nookFind(t) {
      if (t.ref) return document.querySelector('[data-nook-ref="' + t.ref + '"]');
      if (t.selector) { try { return document.querySelector(t.selector); } catch (e) { throw new Error('Invalid CSS selector.'); } }
      var want = (t.text || '').trim().toLowerCase();
      var all = Array.prototype.slice.call(document.querySelectorAll('a,button,input[type=button],input[type=submit],[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],label,summary,option'));
      var shown = function (e) { return e.getClientRects().length > 0; };
      var name = function (e) { return ((e.innerText || e.value || e.getAttribute('aria-label') || '') + '').trim().toLowerCase(); };
      return all.find(function (e) { return shown(e) && name(e) === want; }) || all.find(function (e) { return shown(e) && name(e).indexOf(want) >= 0; }) || null;
    }
    function __nookDescribe(e) {
      var label = ((e.innerText || e.value || e.getAttribute('aria-label') || e.getAttribute('placeholder') || '') + '').trim().replace(/\\s+/g, ' ');
      return e.tagName.toLowerCase() + (label ? ' "' + label.slice(0, 80) + '"' : '');
    }
    """

    /// Gives every visible element you can use a ref and lists them with the headings, as JSON text.
    static func snapshot(limit: Int) -> String {
        """
        (function () {
          var limit = \(max(1, min(limit, 400)));
          var nodes = document.querySelectorAll('a[href],button,input,textarea,select,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=textbox],[contenteditable=true],h1,h2,h3');
          var lines = [], n = 0, more = false;
          document.querySelectorAll('[data-nook-ref]').forEach(function (e) { e.removeAttribute('data-nook-ref'); });
          for (var i = 0; i < nodes.length; i++) {
            var e = nodes[i];
            if (lines.length >= limit) { more = true; break; }
            if (e.getClientRects().length === 0 || e.type === 'hidden') continue;
            var tag = e.tagName.toLowerCase();
            var text = ((e.innerText || e.getAttribute('aria-label') || e.getAttribute('title') || '') + '').trim().replace(/\\s+/g, ' ').slice(0, 100);
            if (/^h[1-3]$/.test(tag)) { if (text) lines.push(tag + ' ' + JSON.stringify(text)); continue; }
            n += 1;
            var ref = 'e' + n;
            e.setAttribute('data-nook-ref', ref);
            var role = e.getAttribute('role') || (tag === 'input' ? 'input[' + (e.type || 'text') + ']' : tag);
            var line = '[' + ref + '] ' + role;
            if (text) line += ' ' + JSON.stringify(text);
            if (tag === 'input' || tag === 'textarea' || tag === 'select') {
              var label = e.labels && e.labels[0] ? e.labels[0].innerText.trim() : '';
              if (label) line += ' label=' + JSON.stringify(label.slice(0, 60));
              if (e.name) line += ' name=' + JSON.stringify(e.name);
              if (e.placeholder) line += ' placeholder=' + JSON.stringify(e.placeholder.slice(0, 60));
              if (e.type === 'password') line += e.value ? ' value=(hidden)' : '';
              else if (e.type === 'checkbox' || e.type === 'radio') line += e.checked ? ' checked' : ' unchecked';
              else if (e.value) line += ' value=' + JSON.stringify(String(e.value).slice(0, 80));
              if (e.disabled) line += ' disabled';
            }
            if (tag === 'a' && e.getAttribute('href')) line += ' href=' + JSON.stringify(e.getAttribute('href').slice(0, 120));
            lines.push(line);
          }
          return JSON.stringify({ title: document.title, url: location.href, lines: lines, more: more });
        })()
        """
    }

    /// A ring where the agent acts, so you see where it clicks or types: in Nook's soft white accent with a dark edge, so it
    /// shows on any page (the extension's cursor wears the same). Only drawn, never in the way of the page.
    static let agentMark = """
    (function (t) { var r = t.getBoundingClientRect(), m = document.createElement('div');
      m.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;width:22px;height:22px;border-radius:50%;' +
        'border:2px solid #f4f3f7;background:rgba(244,243,247,.22);box-shadow:0 0 0 1px rgba(23,23,23,.55),0 2px 8px rgba(0,0,0,.3);transition:transform .5s ease-out,opacity .5s ease-out;' +
        'left:' + (r.left + r.width / 2 - 11) + 'px;top:' + (r.top + r.height / 2 - 11) + 'px';
      document.documentElement.appendChild(m);
      requestAnimationFrame(function () { m.style.transform = 'scale(1.8)'; m.style.opacity = '0'; });
      setTimeout(function () { m.remove(); }, 700); })(e);
    """

    static func click(_ target: Target) -> String {
        """
        (function () {
        \(finder)
          var e = __nookFind(\(literal(target.json)));
          if (!e) return JSON.stringify({ ok: false, error: 'No such element on the page. Take a new browser_snapshot.' });
          if (e.disabled) return JSON.stringify({ ok: false, error: 'That element is disabled.' });
          e.scrollIntoView({ block: 'center' });
          \(agentMark)
          if (e.focus) e.focus();
          e.click();
          return JSON.stringify({ ok: true, element: __nookDescribe(e) });
        })()
        """
    }

    /// Types through the field's own value setter and fires input and change, so frameworks such as React see it.
    static func type(_ target: Target, value: String, append: Bool, submit: Bool) -> String {
        """
        (function () {
        \(finder)
          var e = __nookFind(\(literal(target.json)));
          if (!e) return JSON.stringify({ ok: false, error: 'No such element on the page. Take a new browser_snapshot.' });
          if (e.tagName === 'LABEL' && e.control) e = e.control;
          if (e.disabled || e.readOnly) return JSON.stringify({ ok: false, error: 'That field cannot be edited.' });
          var value = \(literal(value)), append = \(append ? "true" : "false");
          e.scrollIntoView({ block: 'center' });
          \(agentMark)
          if (e.focus) e.focus();
          if (e.isContentEditable) {
            if (!append) { document.execCommand('selectAll', false, null); }
            document.execCommand('insertText', false, value);
          } else if ('value' in e) {
            var next = append ? String(e.value || '') + value : value;
            var proto = Object.getPrototypeOf(e);
            var setter = Object.getOwnPropertyDescriptor(proto, 'value');
            if (setter && setter.set) setter.set.call(e, next); else e.value = next;
            e.dispatchEvent(new Event('input', { bubbles: true }));
            e.dispatchEvent(new Event('change', { bubbles: true }));
          } else {
            return JSON.stringify({ ok: false, error: 'That element is not a field you can type in.' });
          }
          var submitted = false;
          if (\(submit ? "true" : "false")) {
            var form = e.form || (e.closest ? e.closest('form') : null);
            if (form && form.requestSubmit) { form.requestSubmit(); submitted = true; }
            else {
              ['keydown', 'keypress', 'keyup'].forEach(function (kind) {
                e.dispatchEvent(new KeyboardEvent(kind, { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
              });
              submitted = true;
            }
          }
          return JSON.stringify({ ok: true, element: __nookDescribe(e), submitted: submitted });
        })()
        """
    }

    /// True (as JSON text) when the condition holds now; called repeatedly until it does.
    static func condition(text: String?, selector: String?, gone: Bool) -> String {
        """
        (function () {
          var text = \(literal(text ?? "")), selector = \(literal(selector ?? ""));
          var found = true;
          if (text) found = !!(document.body && document.body.innerText.indexOf(text) >= 0);
          if (found && selector) { try { found = !!document.querySelector(selector); } catch (e) { return JSON.stringify({ error: 'Invalid CSS selector.' }); } }
          return JSON.stringify({ met: \(gone ? "!found" : "found") });
        })()
        """
    }

    /// The `{ok, error, …}` object a script returned.
    static func result(_ value: Any?) -> [String: Any] {
        guard let text = value as? String, let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }
}

// MARK: - Secrets

/// A secret an agent asks for by name. The value lives in Nook's keychain (SecretStore) under its own prefix, so an
/// agent can only ever reach secrets kept for agents, never Nook's own keys and tokens. It is handed to the agent between
/// markers, which Nook's timeline replaces before it stores or shows a tool's output.
enum BridgeSecret {
    static let accountPrefix = "agent-secret."
    static let open = "<nook-secret>"
    static let close = "</nook-secret>"
    static let hidden = "<nook-secret>(hidden by Nook)</nook-secret>"

    /// The name as given, or nil when it is not one: 1–64 letters, digits, dot, dash or underscore.
    static func name(_ value: Any?) -> String? {
        guard let name = BridgeArgs.string(value), (1...64).contains(name.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }),
              name.first != ".", !name.contains("..") else { return nil }
        return name
    }

    /// The keychain account: names are not case-sensitive.
    static func account(_ name: String) -> String { accountPrefix + name.lowercased() }

    /// How the value reaches the agent. `file` (the default) puts it in a private file and gives the agent only the path,
    /// so the value never enters its transcript; `value` returns it in the tool's output, and the user is told so first.
    enum Delivery: String, Equatable, Sendable {
        case file, value
    }

    /// The delivery asked for: `file` when none is given, nil for anything else.
    static func delivery(_ value: Any?) -> Delivery? {
        guard let raw = BridgeArgs.string(value) else { return value == nil || value is NSNull || value is String ? .file : nil }
        return Delivery(rawValue: raw.lowercased())
    }

    /// A page where the user can find or make the secret (a dashboard's API keys page), shown as a button on the card.
    /// Only a plain web address: http or https, a host, no user name or password in it, at most 2,000 characters.
    static func signInURL(_ value: Any?) -> URL? {
        guard let raw = BridgeArgs.string(value), raw.count <= 2_000, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    static func envelope(name: String, value: String) -> String {
        "The value of \(name) is between the markers (the markers are not part of it): \(open)\(value)\(close)"
    }

    /// The text with every secret value replaced; unchanged when it holds none.
    static func redact(_ text: String) -> String {
        guard text.contains(open) else { return text }
        var result = ""
        var rest = Substring(text)
        while let start = rest.range(of: open) {
            result += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].range(of: close) else {
                // An unfinished marker (clipped output): hide everything after it.
                return result + hidden
            }
            result += hidden
            rest = rest[end.upperBound...]
        }
        return result + rest
    }
}

/// The `browser_*` tools with `in: "user"`: the same call in the user's own browser (Chrome, Brave, Edge, Arc…) through
/// Nook's extension instead of in Nook's browser. The call becomes `nook_use` with the matching `chrome_*` tool
/// (`BrowserExtensionTools`), so it takes every rule of that path: the extension must be connected, the privacy level
/// must let agents have the source, an agent on another machine never gets it, and opening, clicking and typing always
/// wait for the user's approval, whatever the session's rights.
enum BridgeUserBrowser {
    /// The argument that picks the browser.
    static let key = "in"
    static let user = "user"

    /// The property every `browser_*` tool takes. `tab` and `browser` go along as `chrome_*` takes them.
    static let property: [String: Any] = [
        "type": "string", "enum": ["nook", user],
        "description": "user: the user's own Chrome/Arc/Brave/Edge via Nook's extension, signed in (tab, browser as in chrome_* via nook_tools); actions always need approval."
    ]

    /// Whether the call is meant for the user's own browser.
    static func wanted(_ arguments: [String: Any]) -> Bool {
        BridgeArgs.string(arguments[key])?.lowercased() == user
    }

    /// The `chrome_*` tool a `browser_*` tool becomes.
    static func chromeTool(for tool: BridgeTool) -> String? {
        switch tool {
        case .browserOpen: return "chrome_open"
        case .browserRead: return "chrome_read"
        case .browserScreenshot: return "chrome_screenshot"
        case .browserSnapshot: return "chrome_find"
        case .browserClick: return "chrome_click"
        case .browserType: return "chrome_type"
        case .browserWaitFor: return "chrome_wait"
        default: return nil
        }
    }

    /// The `nook_use` arguments for the call: the `chrome_*` tool and the arguments it knows, named as it names them.
    static func nookUseArguments(for tool: BridgeTool, _ arguments: [String: Any]) -> [String: Any]? {
        guard let name = chromeTool(for: tool) else { return nil }
        var input = arguments
        input.removeValue(forKey: key)
        // browser_wait_for counts in timeout_seconds, chrome_wait in timeout.
        if let seconds = input.removeValue(forKey: "timeout_seconds"), input["timeout"] == nil { input["timeout"] = seconds }
        // browser_screenshot sizes its picture itself; the extension takes the tab as it is.
        input.removeValue(forKey: "max_width")
        return ["tool": name, "arguments": input]
    }

    /// What an agent hears when no browser has the extension connected.
    static let notConnected = "Nook's extension is not connected in any of the user's browsers. Ask the user to connect it "
        + "(Nook › Settings › Editor & browser › Nook in your browser), or leave out in: \"user\" to use Nook's own browser."
}

/// The user's chat apps as bridge tools (`chat_list`, `chat_read`, `chat_send`): the same Nook tools Nook Chat uses
/// (`chat_inbox`, `chat_send` in `ChatInboxConnector`), named for agents, so a message from an agent goes the same route,
/// through the same checks and the same approval as one from Nook Chat or the Chats tab, whichever app it is for.
enum BridgeChats {
    /// The chat apps (by id) whose chats this call may not see or send in: the sources the user keeps on this Mac, set by
    /// the workspace bridge around an agent's call. Empty for Nook itself, so the Chats tab and Nook Chat are unaffected.
    @TaskLocal static var withheldApps: Set<String> = []

    /// Whether this call must leave out the chats of an app.
    static func withholds(app: String) -> Bool { withheldApps.contains(app) }

    /// The Nook tool behind a chat tool.
    static func nookTool(for tool: BridgeTool) -> String? {
        switch tool {
        case .chatList, .chatRead: return "chat_inbox"
        case .chatSend: return "chat_send"
        default: return nil
        }
    }

    /// The `nook_use` arguments for the call: only the arguments the Nook tool knows, trimmed, empty ones left out.
    static func nookUseArguments(for tool: BridgeTool, _ arguments: [String: Any]) -> [String: Any]? {
        guard let name = nookTool(for: tool) else { return nil }
        let keys: [String]
        switch tool {
        case .chatList: keys = ["app", "query"]
        case .chatRead: keys = ["chat", "app", "limit"]
        default: keys = ["to", "app", "message"]
        }
        var input: [String: Any] = [:]
        for key in keys {
            if let text = arguments[key] as? String {
                // The message goes as written; names and apps are trimmed.
                let value = key == "message" ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { input[key] = value }
            } else if let number = arguments[key] as? Int {
                input[key] = number
            }
        }
        return ["tool": name, "arguments": input]
    }

    /// What an agent hears when a call misses what it needs, before anything reaches Nook's tools.
    static func problem(for tool: BridgeTool, _ arguments: [String: Any]) -> String? {
        let input = (nookUseArguments(for: tool, arguments)?["arguments"] as? [String: Any]) ?? [:]
        switch tool {
        case .chatRead where input["chat"] == nil:
            return "Give the chat's name (a person or group) as chat_list shows it."
        case .chatSend where input["to"] == nil:
            return "Give the chat to send to (to), as chat_list shows it."
        case .chatSend where input["message"] == nil:
            return "Give the message to send."
        default:
            return nil
        }
    }

    /// What an agent hears when Nook has no chats to offer: none collected and no WhatsApp linked.
    static let unavailable = "Nook has no chats for agents yet. Ask the user to turn on Chats (Settings › Connections › On your Mac) "
        + "or link WhatsApp in Nook."

    /// What an agent hears when the user keeps their chats on this Mac.
    static let keptOnMac = "The user keeps their chats on this Mac (Settings › Privacy): agents cannot read or send them."
}
