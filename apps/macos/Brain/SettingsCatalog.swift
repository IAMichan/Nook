import Foundation

/// The settings Nook's chat may read and change, and how a value said in words ("aan", "off", "zwevend", "Engels") becomes
/// one the setting takes. Foundation-only, so it is tested on its own (SettingsCatalogTests); `AppModel+SettingsTools`
/// reads and writes the real settings.
///
/// Coding agents reach the same catalog through `nook_use` (get_settings, change_setting, open_settings), so whatever the
/// chat can set up, an agent can too, always behind the user's click.
///
/// Left out on purpose: anything that lets Nook or an agent act without asking (small things right away, permission
/// modes, the tools agents get, scheduled tasks), or that sends more out of the Mac (the brain, its provider, the
/// sources kept on this Mac, the remote relay). Those stay a click in Settings; `locked` lists them so their value and
/// place can still be read.
enum SettingsCatalog {
    enum Kind: Equatable {
        case toggle
        case choice([String])
        /// A short value without spaces that must match the regular expression (a branch prefix, a date).
        case text(pattern: String)
    }

    struct Entry: Equatable {
        let id: String
        let kind: Kind
        /// The Settings section it lives in (a `SettingsSection` raw value).
        let section: String
        /// What it does, for the model.
        let about: String
        /// The text key of the row's name in Settings, so `open_settings` can light it up; nil when the row has none.
        var highlight: String? = nil
        /// The text key prefix of a choice's name in Settings ("theme.density." + "compact"), for the approval card.
        var valueKeys: String? = nil
    }

    /// A setting the chat and agents may read but never change: the user sets it by hand in Settings.
    struct Locked: Equatable {
        let id: String
        /// The Settings section it lives in (a `SettingsSection` raw value).
        let section: String
        /// What it does, for the model.
        let about: String
        /// The text key of its row in Settings, so `open_settings` can light it up; nil when the row has none.
        var highlight: String? = nil
    }

    static let entries: [Entry] = [
        Entry(id: "app_language", kind: .choice(["en", "nl", "de", "fr", "es"]), section: "general",
              about: "Language of Nook's own screens and buttons."),
        Entry(id: "answer_language", kind: .choice(["en", "nl", "de", "fr", "es", "auto"]), section: "general",
              about: "Language Nook answers in; auto is the language of the question."),
        Entry(id: "nook_style", kind: .choice(["minimal", "classic", "playful"]), section: "appearance",
              about: "How Nook's face looks: minimal (dots, no mouth), classic (the usual look) or playful (round eyes, a talking mouth)."),
        Entry(id: "notch_placement", kind: .choice(["notch", "floating"]), section: "notch",
              about: "Nook in the notch, or floating anywhere on screen."),
        Entry(id: "show_notch", kind: .toggle, section: "notch",
              about: "Show Nook in the notch; off keeps him out of sight until opened with a shortcut or from the menu bar."),
        Entry(id: "notch_on_all_screens", kind: .toggle, section: "notch", about: "A notch on every connected screen."),
        Entry(id: "hide_when_idle", kind: .toggle, section: "notch", about: "Hide Nook when there is nothing to show."),
        Entry(id: "open_on_hover", kind: .toggle, section: "notch", about: "Open the panel when pointing at the notch."),
        Entry(id: "open_window_at_launch", kind: .toggle, section: "notch", about: "Open the main window every time Nook starts."),
        Entry(id: "energy_mode", kind: .choice(["automatic", "saver", "full"]), section: "general",
              about: "How much Nook does by himself on battery or a busy Mac: automatic (steps back when needed), saver (always light) or full (never slows down)."),
        Entry(id: "web_search", kind: .toggle, section: "assistant", about: "Search the web when a question needs it."),
        Entry(id: "think_along", kind: .toggle, section: "assistant",
              about: "Proactive suggestions next to the notch while the user works."),
        Entry(id: "track_screens", kind: .toggle, section: "assistant",
              about: "Read the text of all windows on all screens, on the Mac, so answers are ready at once."),
        Entry(id: "screens_with_every_question", kind: .toggle, section: "assistant",
              about: "Use the screens with every question, not only when the user points at something."),
        Entry(id: "speak_answers", kind: .toggle, section: "sound", about: "Read answers aloud after a spoken question."),
        Entry(id: "wake_word", kind: .toggle, section: "sound", about: "Listen for \"Hey Nook\"."),
        Entry(id: "dictation", kind: .toggle, section: "dictation", about: "Dictate anywhere by holding a key."),
        Entry(id: "agent_sounds", kind: .toggle, section: "sound", about: "A sound when an agent waits or is done."),
        Entry(id: "notices_agents", kind: .choice(["card", "strip", "system", "off"]), section: "notifications",
              about: "How a coding agent that is done, failed or waits shows: a card, one line, a macOS notification, or only in the list. Permission requests always reach the user.", valueKeys: "notices.style."),
        Entry(id: "notices_chats", kind: .choice(["card", "strip", "system", "off"]), section: "notifications",
              about: "How a new chat message shows: a card with an answer field, one line, a macOS notification, or only in the list.", valueKeys: "notices.style."),
        Entry(id: "notices_nook", kind: .choice(["card", "strip", "system", "off"]), section: "notifications",
              about: "How Nook's own notices show (an answer that finished in the background, call notes that are ready).", valueKeys: "notices.style."),
        Entry(id: "notices_suggestions", kind: .choice(["card", "strip", "system", "off"]), section: "notifications",
              about: "How a Think Along suggestion shows: its card, one line that opens it, a macOS notification, or only in the list.", valueKeys: "notices.style."),
        Entry(id: "use_memory", kind: .toggle, section: "memory", about: "Use what Nook remembers with every question."),
        Entry(id: "learn_from_chats", kind: .toggle, section: "memory", about: "Let Nook learn from conversations by itself."),
        Entry(id: "online_lyrics", kind: .toggle, section: "connections", about: "Look up song lyrics online."),

        // Appearance
        Entry(id: "appearance_mode", kind: .choice(["system", "light", "dark"]), section: "appearance",
              about: "Light or dark windows, or follow macOS.", highlight: "theme.appearance", valueKeys: "theme.mode."),
        Entry(id: "density", kind: .choice(["compact", "comfortable", "spacious"]), section: "appearance",
              about: "How much room text and rows get: compact fits more, spacious reads easier.", highlight: "theme.density",
              valueKeys: "theme.density."),
        Entry(id: "diff_colors", kind: .choice(["redGreen", "blueOrange"]), section: "appearance",
              about: "Colors of added and removed lines in diffs; blueOrange suits red-green color blindness.",
              highlight: "theme.diffColors", valueKeys: "theme.diffColors."),
        Entry(id: "render_math", kind: .toggle, section: "appearance", about: "Typeset TeX math in answers and Markdown previews.",
              highlight: "theme.renderMath"),
        Entry(id: "rich_composer", kind: .toggle, section: "appearance",
              about: "Show Markdown styled in the session composer while typing.", highlight: "theme.richComposer"),
        Entry(id: "buddy_moments", kind: .toggle, section: "appearance",
              about: "Nook shares small moments by himself: good morning, welcome back, time for a break.", highlight: "settings.buddy.title"),
        Entry(id: "buddy_tone", kind: .choice(["calm", "warm", "playful"]), section: "appearance",
              about: "How playful Nook's words are in those moments.", valueKeys: "settings.buddy.tone."),
        Entry(id: "birthday", kind: .text(pattern: #"^((0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]))?$"#), section: "appearance",
              about: "The user's birthday as MM-dd (empty for none): Nook wears a party hat and congratulates.",
              highlight: "settings.buddy.birthday"),

        // Meetings and screen sharing
        Entry(id: "quiet_while_sharing", kind: .choice(["normal", "quiet", "hideFromShare", "hide"]), section: "notch",
              about: "What Nook does while the screen is shared: nothing changes, quiet (no pop-ups), quiet and left out of the share, or hidden.",
              highlight: "quiet.sharing", valueKeys: "quiet.behavior."),
        Entry(id: "quiet_in_meetings", kind: .choice(["normal", "quiet", "hide"]), section: "notch",
              about: "What Nook does during a meeting or call: nothing changes, quiet (no pop-ups), or hidden.",
              highlight: "quiet.meeting", valueKeys: "quiet.behavior."),
        Entry(id: "quiet_use_calendar", kind: .toggle, section: "notch",
              about: "An event going on in the calendar counts as a meeting, not only a call."),
        Entry(id: "hide_from_captures", kind: .toggle, section: "notch",
              about: "Always leave the notch out of screen sharing, screenshots and recordings.", highlight: "quiet.hideFromCaptures"),
        Entry(id: "show_in_screenshots", kind: .toggle, section: "notch",
              about: "macOS screenshots do not count as sharing, so Nook appears in them.", highlight: "quiet.showInScreenshots"),
        Entry(id: "quiet_while_watching", kind: .toggle, section: "notifications",
              about: "No notices about the agent session the user is looking at; its requests stay in its own window.",
              highlight: "agentNotice.watching"),

        // Assistant
        Entry(id: "selection_ask", kind: .toggle, section: "assistant",
              about: "A bar above words selected anywhere asks Nook about them.", highlight: "settings.assistant.selectionAsk"),
        Entry(id: "suggest_chat_reply", kind: .toggle, section: "autocomplete",
              about: "Opening a chat whose newest message is someone else's shows a fitting answer as grey text in its field."),
        Entry(id: "suggest_chat_actions", kind: .toggle, section: "autocomplete",
              about: "Nook reads the newest messages of an open conversation and offers what it can do for them above the field."),
        Entry(id: "evidence_first", kind: .toggle, section: "brain",
              about: "Local quality: copy the evidence out of each document first and answer from those quotes (slower, more accurate)."),
        Entry(id: "check_answers", kind: .toggle, section: "brain",
              about: "Local quality: check numbers, times, addresses and links in an answer against its sources."),
        Entry(id: "music_history", kind: .toggle, section: "connections",
              about: "Keep what the user listens to on this Mac, for Recent and the Music statistics."),

        // Autocomplete and dictation
        Entry(id: "autocomplete", kind: .toggle, section: "autocomplete",
              about: "Suggest the next words while typing in any app (on this Mac).", highlight: "autocomplete.enable"),
        Entry(id: "autocomplete_max_words", kind: .choice((1...20).map(String.init)), section: "autocomplete",
              about: "The most words one suggestion holds."),
        Entry(id: "autocomplete_mid_line", kind: .toggle, section: "autocomplete",
              about: "Also suggest while editing a sentence, with words after the cursor."),
        Entry(id: "autocomplete_small_fields", kind: .toggle, section: "autocomplete",
              about: "Also suggest in narrow fields such as search boxes and address bars."),
        Entry(id: "autocomplete_inline", kind: .toggle, section: "autocomplete",
              about: "Show a suggestion as grey text in the line; off shows it in a small card below."),
        Entry(id: "autocomplete_menu_bar_count", kind: .toggle, section: "autocomplete",
              about: "The words taken today next to Nook's icon in the menu bar."),
        Entry(id: "composer_suggestions", kind: .toggle, section: "autocomplete",
              about: "Suggestions while writing to an agent or to Nook, also with autocomplete off elsewhere."),
        Entry(id: "autocomplete_learn", kind: .toggle, section: "autocompleteStyle",
              about: "Learn the user's way of writing from what they type (kept encrypted on this Mac)."),
        Entry(id: "autocomplete_emoji", kind: .toggle, section: "autocompleteStyle", about: "Offer emoji for the word just typed.",
              highlight: "autocomplete.emoji"),
        Entry(id: "autocomplete_typos", kind: .toggle, section: "autocompleteStyle", about: "Offer a fix for a word that looks misspelled."),
        Entry(id: "dictation_cleanup", kind: .toggle, section: "dictation",
              about: "Clean dictated words up with Nook's brain before pasting them."),
        Entry(id: "dictation_prompt_mode", kind: .toggle, section: "dictation",
              about: "What the user says becomes a structured prompt for an agent (goal, context, steps, done when)."),
        Entry(id: "dictation_history", kind: .toggle, section: "dictation",
              about: "Keep a history of what was dictated, to paste again and for Nook to search."),

        // Coding agents and sessions
        Entry(id: "default_agent", kind: .choice(["claude", "codex", "gemini", "opencode", "cursor", "grok", "antigravity", "pi"]),
              section: "sessions", about: "The coding agent a new session starts with.", highlight: "settings.ws.provider"),
        Entry(id: "default_mode", kind: .choice(["agent", "plan"]), section: "sessions",
              about: "A new session starts working (agent) or first makes a plan (plan).", valueKeys: "ws.mode."),
        Entry(id: "default_isolation", kind: .choice(["folder", "worktree"]), section: "sessions",
              about: "A new session works in the project folder itself or in its own git worktree.", valueKeys: "ws.isolation."),
        Entry(id: "online_model_list", kind: .toggle, section: "sessions",
              about: "Fetch a fresh list of agent models from Nook's repository; off uses the list that came with the app."),
        Entry(id: "thinking_slider", kind: .toggle, section: "sessions",
              about: "A thinking-power slider above the models in the model picker."),
        Entry(id: "steer_by_default", kind: .toggle, section: "sessions",
              about: "A message typed while an agent works steers the turn (Cmd+Return queues); off: it waits in line.",
              highlight: "settings.ws.steerByDefault"),
        Entry(id: "max_working_sessions", kind: .choice(["0", "2", "3", "4", "6", "8"]), section: "sessions",
              about: "At most this many sessions work at once; a turn past it waits. 0: no limit.", highlight: "settings.ws.maxWorking"),
        Entry(id: "timeline_detail", kind: .choice(["everything", "hideSucceeded", "noTools", "zen"]), section: "sessions",
              about: "How much of an agent's work a session's timeline shows: everything, without succeeded tools, without tools, or only the conversation (zen).",
              highlight: "settings.ws.timelineDetail", valueKeys: "ws.detail."),
        Entry(id: "screen_reader_announcements", kind: .choice(["off", "replies", "everything"]), section: "sessions",
              about: "What VoiceOver hears from the session on screen.", highlight: "settings.ws.screenReader",
              valueKeys: "settings.ws.screenReader."),
        Entry(id: "auto_titles", kind: .toggle, section: "sessions",
              about: "A new session gets a short title written by a small model.", highlight: "settings.ws.autoTitles"),
        Entry(id: "suggest_next_prompt", kind: .toggle, section: "sessions",
              about: "After an agent's turn the empty composer shows the message the user will likely send next.",
              highlight: "textgen.next.setting"),
        Entry(id: "keep_sessions_running", kind: .toggle, section: "sessions",
              about: "Agents go on working while Nook is closed."),
        Entry(id: "auto_archive_days", kind: .choice(["0", "7", "30", "90"]), section: "sessions",
              about: "Sessions unused for this many days are archived by themselves. 0: never.", highlight: "settings.ws.autoArchive"),
        Entry(id: "build_leftover_cleanup", kind: .toggle, section: "sessions",
              about: "Remove builds agents left in temporary folders and the DerivedData of removed worktrees.",
              highlight: "settings.ws.buildLeftovers"),
        Entry(id: "codex_app_server", kind: .toggle, section: "agents",
              about: "Run Codex over codex app-server (approvals, questions, steering, live reasoning); off: one codex exec per turn.",
              highlight: "settings.ws.codexAppServer"),
        Entry(id: "opencode_server", kind: .toggle, section: "agents",
              about: "Run OpenCode over its own server (questions, deny with a reason); off: over ACP.", highlight: "settings.ws.openCodeServer"),
        Entry(id: "skills_search_online", kind: .toggle, section: "skills",
              about: "Search skills.sh for agent skills (only the search words go there)."),
        Entry(id: "show_cost", kind: .toggle, section: "usage", about: "Show the costs agents report themselves.",
              highlight: "settings.ws.showCost"),
        Entry(id: "idle_compaction", kind: .toggle, section: "usage",
              about: "Summarize a long idle session shortly before its prompt cache expires, so the next message costs less.",
              highlight: "settings.ws.idleCompaction"),
        Entry(id: "auto_compact_tokens", kind: .choice(["0", "150000", "250000", "350000", "500000"]), section: "usage",
              about: "Summarize (/compact) a session whose context grows past this many tokens when its turn ends. 0: off.",
              highlight: "settings.ws.autoCompact"),
        Entry(id: "provider_traffic_log", kind: .toggle, section: "maintenance",
              about: "Keep what agents and Nook say to each other, per session, for diagnosing problems.", highlight: "settings.ws.trafficLog"),

        // Projects, worktrees and pull requests
        Entry(id: "branch_prefix", kind: .text(pattern: #"^[A-Za-z0-9._-]{0,40}$"#), section: "worktrees",
              about: "Prefix of the branches Nook creates (nook gives nook/fix-login-3fa2); empty for the default.",
              highlight: "settings.ws.branchPrefix"),
        Entry(id: "fast_worktrees", kind: .toggle, section: "worktrees",
              about: "Clone new worktrees from a cached checkout (APFS copy-on-write); off deletes the cache."),
        Entry(id: "worktree_submodules", kind: .choice(["recursive", "topLevel", "skip"]), section: "worktrees",
              about: "How new worktrees check out submodules, unless a project sets its own.", valueKeys: "sc.submodules."),
        Entry(id: "auto_pull_default_branch", kind: .toggle, section: "worktrees",
              about: "Fast-forward each project's default branch in its main checkout when it is clean."),
        Entry(id: "clone_host_layout", kind: .toggle, section: "worktrees",
              about: "Clones go into <host>/<owner>/<repo> under the folder cloned into."),
        Entry(id: "worktree_cleanup_on_merge", kind: .toggle, section: "worktrees",
              about: "Remove a session's worktree once its pull request is merged (never one in use or with uncommitted changes)."),
        Entry(id: "worktree_cleanup_days", kind: .choice(["0", "3", "7", "30"]), section: "worktrees",
              about: "Remove a worktree this many days after its session settled. 0: never."),
        Entry(id: "worktree_cleanup_inactive_days", kind: .choice(["0", "3", "7", "30"]), section: "worktrees",
              about: "Remove a worktree nobody touched for this many days. 0: never."),
        Entry(id: "worktree_cleanup_unchanged", kind: .toggle, section: "worktrees",
              about: "Remove a worktree whose session changed nothing."),
        Entry(id: "worktree_cleanup_on_delete", kind: .toggle, section: "worktrees",
              about: "Remove a session's worktree when the session is deleted."),
        Entry(id: "worktree_keep_when", kind: .choice(["uncommittedChanges", "anyLocalFiles", "editedTrackedFiles"]),
              section: "worktrees", about: "Which local changes keep a worktree from being removed.", highlight: "settings.ws.worktreeKeepWhen",
              valueKeys: "settings.ws.keepWhen."),
        Entry(id: "commit_style", kind: .choice(["standard", "conventional", "repository", "custom"]), section: "pullRequests",
              about: "How commit messages and pull requests are written: standard, Conventional Commits, the repository's own style, or the user's instructions.",
              highlight: "settings.ws.commitStyle", valueKeys: "settings.ws.commitStyle."),
        Entry(id: "watch_new_pull_requests", kind: .toggle, section: "pullRequests",
              about: "Watch every pull request a session opens: CI, reviews and comments become news and wake the agent.",
              highlight: "settings.ws.watchNewPullRequests"),
        Entry(id: "browser_sign_in", kind: .choice(["ask", "keep", "forget"]), section: "openIn",
              about: "What browsers do with sign-ins in projects that do not set their own, and in Nook's own browser.",
              valueKeys: "settings.browser.signIns.")
    ]

    /// Settings anyone may read but only the user changes, by hand in Settings: they let Nook or agents do more without
    /// asking, or send more out of the Mac.
    static let locked: [Locked] = [
        Locked(id: "brain", section: "brain", about: "The AI Nook thinks with: on this Mac or a provider, and its model."),
        Locked(id: "nook_access", section: "assistant", about: "What Nook may do without asking: ask for everything, small things right away, or more by itself."),
        Locked(id: "privacy_level", section: "privacy", about: "How tightly Nook guards what an external brain sees: open, balanced or strict."),
        Locked(id: "kept_on_this_mac", section: "onDevice", about: "Sources only a brain on this Mac may read; agents never get them."),
        Locked(id: "never_read_apps", section: "permissions", about: "Apps Nook never reads, on top of the password managers."),
        Locked(id: "default_permission", section: "sessions", about: "What a new agent session may do without asking: ask, accept edits, auto or bypass."),
        Locked(id: "agent_tools", section: "automation", about: "Whether coding agents may use Nook's terminal, browser, pull requests and other bridge tools."),
        Locked(id: "scheduled_tasks", section: "automation", about: "Whether scheduled tasks (interval, fixed time, webhook) may start sessions by themselves."),
        Locked(id: "public_webhooks", section: "automation", about: "Whether webhooks reach this Mac from the internet through the relay."),
        Locked(id: "remote_mcp", section: "automation", about: "Whether cloud assistants reach Nook's tools through the relay."),
        Locked(id: "worktree_root", section: "worktrees", about: "The folder new worktrees are created in."),
        Locked(id: "agent_instructions", section: "instructions", about: "Instructions every agent gets in every project, unless a project sets its own."),
        Locked(id: "commit_instructions", section: "pullRequests", about: "The user's own instructions for commit messages and pull requests (commit_style custom)."),
        Locked(id: "title_instructions", section: "sessions", about: "The user's own rules for written session titles."),
        Locked(id: "auto_resume_limited", section: "sessions",
               about: "A session stopped by a usage limit goes on by itself, without a click, once the limit resets.",
               highlight: "settings.ws.autoResumeLimited"),
        Locked(id: "continue_after_relaunch", section: "sessions",
               about: "A session that quitting or restarting Nook cut off goes on by itself, without a click, at the next launch.",
               highlight: "settings.ws.continueAfterRelaunch"),
        Locked(id: "trusted_project_commands", section: "projects",
               about: "nook.json commands the user allowed to run by themselves (worktree setup, runOnSettle), per project.")
    ]

    static var ids: [String] { entries.map(\.id) }

    /// The text key that names an option of a choice on the approval card, nil for one that names itself (a text, a
    /// language, an agent, a number). `I18nCoverageTests` checks every option of the catalog has one in each language.
    static func valueKey(_ value: String, for entry: Entry) -> String? {
        if case .text = entry.kind { return nil }
        if entry.id == "default_agent" || AppLanguage(rawValue: value) != nil { return nil }
        if case .choice(let options) = entry.kind, options.contains("0"), value == "0" { return "settings.tool.off" }
        if let prefix = entry.valueKeys { return prefix + value }
        switch value {
        case "on": return "settings.tool.on"
        case "off": return "settings.tool.off"
        case "auto": return "settings.tool.auto"
        case "notch": return "settings.notch.placementNotch"
        case "floating": return "settings.notch.placementFloating"
        case "minimal", "classic", "playful": return "settings.display.lookPreset.\(value)"
        case "custom": return "settings.tool.custom"
        case "automatic", "saver", "full": return "settings.energy.mode.\(value)"
        default: return Int(value) == nil ? "settings.tool.value.\(value)" : nil
        }
    }

    static func entry(_ id: String) -> Entry? {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.first { $0.id == key }
    }

    /// The value a setting takes for what was asked: "on"/"off" for a switch, one of the options for a choice. Nil when it
    /// does not fit.
    static func value(_ raw: String, for entry: Entry) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.lowercased()
        switch entry.kind {
        case .toggle:
            if onWords.contains(text) { return "on" }
            if offWords.contains(text) { return "off" }
            return nil
        case .choice(let options):
            // Options keep their own case ("redGreen"); what was asked may not.
            if let option = options.first(where: { $0.lowercased() == text }) { return option }
            // "never", "off" or "none" for a number of days or sessions is its 0.
            if options.contains("0"), offWords.contains(text) || noneWords.contains(text) { return "0" }
            guard let alias = aliases[text], options.contains(alias) else { return nil }
            return alias
        case .text(let pattern):
            let value = noneWords.contains(text) ? "" : trimmed
            guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return value
        }
    }

    /// The options in words for the model: "on/off", "a/b/c", or what the text looks like.
    static func options(_ entry: Entry) -> String {
        switch entry.kind {
        case .toggle: return "on/off"
        case .choice(let values): return values.joined(separator: "/")
        case .text(let pattern): return "text matching \(pattern)"
        }
    }

    /// The settings a question is about: every word of it in the id, the description or the section. Empty: all of them.
    static func matching(_ query: String) -> [Entry] {
        let words = queryWords(query)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let haystack = "\(entry.id.replacingOccurrences(of: "_", with: " ")) \(entry.about) \(entry.section)".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    /// The read-only settings a question is about, matched as `matching` does.
    static func matchingLocked(_ query: String) -> [Locked] {
        let words = queryWords(query)
        guard !words.isEmpty else { return locked }
        return locked.filter { item in
            let haystack = "\(item.id.replacingOccurrences(of: "_", with: " ")) \(item.about) \(item.section)".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    static func queryWords(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: { $0 == " " || $0 == "_" || $0 == "," }).map(String.init)
    }

    static func lockedEntry(_ id: String) -> Locked? {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return locked.first { $0.id == key }
    }

    static func value(_ flag: Bool) -> String { flag ? "on" : "off" }

    static let onWords: Set<String> = ["on", "true", "yes", "1", "enable", "enabled", "aan", "ja", "an", "ein", "oui", "activé", "sí", "si"]
    static let offWords: Set<String> = ["off", "false", "no", "0", "disable", "disabled", "uit", "nee", "aus", "nein", "non", "désactivé", "apagado"]
    /// "Nothing" for a number (never, no limit) or a text (empty).
    static let noneWords: Set<String> = ["none", "never", "empty", "nooit", "geen", "leeg", "nie", "keine", "jamais", "aucun", "nunca", "ninguno", "\"\""]

    /// Language names in the five languages, the two placements and the three styles.
    static let aliases: [String: String] = [
        "english": "en", "engels": "en", "englisch": "en", "anglais": "en", "inglés": "en", "ingles": "en",
        "dutch": "nl", "nederlands": "nl", "niederländisch": "nl", "néerlandais": "nl", "neerlandés": "nl",
        "german": "de", "duits": "de", "deutsch": "de", "allemand": "de", "alemán": "de", "aleman": "de",
        "french": "fr", "frans": "fr", "französisch": "fr", "français": "fr", "francais": "fr", "francés": "fr",
        "spanish": "es", "spaans": "es", "spanisch": "es", "espagnol": "es", "español": "es", "espanol": "es",
        "floating": "floating", "zwevend": "floating", "schwebend": "floating", "flottant": "floating", "flotante": "floating",
        "in the notch": "notch", "in de notch": "notch", "in der notch": "notch",
        "minimaal": "minimal", "minimaliste": "minimal", "minimalista": "minimal", "minimalistisch": "minimal",
        "klassiek": "classic", "klassisch": "classic", "classique": "classic", "clásico": "classic", "clasico": "classic",
        "speels": "playful", "verspielt": "playful", "ludique": "playful", "divertido": "playful", "fun": "playful",
        "auto": "automatic", "automatisch": "automatic", "automatique": "automatic", "automático": "automatic", "automatico": "automatic",
        "zuinig": "saver", "spaarstand": "saver", "battery saver": "saver", "sparsam": "saver", "économe": "saver", "econome": "saver",
        "ahorro": "saver", "eco": "saver",
        "full power": "full", "volle kracht": "full", "volle kraft": "full", "pleine puissance": "full", "máxima potencia": "full",
        "maxima potencia": "full", "performance": "full"
    ]

    /// The arguments of `change_setting`.
    static var changeSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "setting": ["type": "string", "enum": ids, "description": "Which setting."],
                "value": ["type": "string", "description": "on or off for a switch; for a choice one of its options; for a text a value matching its pattern (see get_settings)."]
            ],
            "required": ["setting", "value"]
        ]
    }

    /// The result of a change, with the old value so it can be undone: "web_search: on (was off)".
    static func result(_ id: String, value: String, old: String) -> String {
        "\(id): \(value) (was \(old))"
    }

    /// The old value in a result made by `result`.
    static func previous(in result: String) -> String? {
        guard let range = result.range(of: #"\(was ([^)\s]+)\)"#, options: .regularExpression) else { return nil }
        let old = result[range].dropFirst(5).dropLast()
        return old.isEmpty ? nil : String(old)
    }
}
