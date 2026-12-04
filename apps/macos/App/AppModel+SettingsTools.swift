import Foundation

/// Nook's own settings from the chat: "zet het zoeken op het web uit", "praat Engels", "open de instellingen van mijn
/// koppelingen". The brain reads them with `get_settings` and proposes a change with `change_setting`; a change always
/// waits for the user's click (it is never one of the `safeTools`), is written to the audit log by the plan runner, and
/// can be undone. Which settings qualify is `SettingsCatalog`.
extension AppModel {
    // MARK: Tools

    func makeSettingsTools() -> [ToolSpec] {
        [
            ToolSpec(
                name: "get_settings",
                description: "Reads Nook's own settings (instellingen, Einstellungen, réglages, ajustes) with their current values and the options each one takes, the ones only the user changes by hand, and a map of every Settings page with what it holds. Pass query (words such as \"worktree\", \"dark\", \"notifications\") or section to narrow it down. Use it before change_setting, or when the user or an agent asks how Nook is set up or where something is.",
                schema: [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Words to look for in the settings and pages; leave out for everything."],
                        "section": ["type": "string", "enum": SettingsSection.allCases.map(\.rawValue), "description": "Only this Settings page."]
                    ],
                    "required": [String]()
                ],
                kind: .read,
                summarize: { _ in tr("settings.tool.readPlan") },
                tag: { _ in ("", .good) },
                run: { [weak self] input in
                    guard let self else { throw NookError(tr("app.unavailable")) }
                    return self.settingsOverview(query: (input["query"] as? String) ?? "",
                                                 section: (input["section"] as? String).flatMap(SettingsSection.init(rawValue:)))
                }
            ),
            ToolSpec(
                name: "change_setting",
                description: "Changes one of Nook's own settings for the user: languages, look and theme, the notch, notifications and quiet modes, the assistant, memory, autocomplete and dictation, coding agent sessions (default agent, mode, timeline, compaction, limits), worktrees, commits and pull requests, and more; get_settings lists every id with its options. Only when the user asks for it; the user approves every change with a click. One call per setting.",
                schema: SettingsCatalog.changeSchema,
                kind: .action,
                summarize: { input in Self.settingPlanLine(input) },
                tag: { _ in (tr("settings.tool.tag"), .caution) },
                run: { [weak self] input in
                    guard let self else { throw NookError(tr("app.unavailable")) }
                    return try self.applySetting(input)
                }
            ),
            ToolSpec(
                name: "open_settings",
                description: "Opens Nook's Settings window (instellingen) at a section, so the user can look or change something there themselves: brain, connections (koppelingen), agents, privacy, shortcuts, and more. With setting (an id from get_settings), the page goes to that setting and lights it up; the section then follows from it.",
                schema: [
                    "type": "object",
                    "properties": [
                        "section": ["type": "string", "enum": SettingsSection.allCases.map(\.rawValue), "description": "Which section to show."],
                        "setting": ["type": "string", "description": "Optional: a setting id from get_settings to show and light up."]
                    ],
                    "required": [String]()
                ],
                kind: .action,
                summarize: { input in tr("settings.tool.openPlan", Self.settingsTarget(input).section.title) },
                tag: { _ in ("", .good) },
                run: { [weak self] input in
                    guard let self else { throw NookError(tr("app.unavailable")) }
                    let target = Self.settingsTarget(input)
                    self.openSettings(section: target.section, highlight: target.highlight)
                    return tr("settings.tool.opened", target.section.title)
                }
            )
        ]
    }

    // MARK: Plan line

    /// "Zoek op het web als dat nodig is → uit": what the plan card shows before the user approves.
    static func settingPlanLine(_ input: [String: Any]) -> String {
        let id = (input["setting"] as? String) ?? ""
        guard let entry = SettingsCatalog.entry(id) else { return tr("settings.tool.unknown") }
        let raw = (input["value"] as? String) ?? (input["value"] as? Bool).map { SettingsCatalog.value($0) } ?? ""
        let value = SettingsCatalog.value(raw, for: entry).map { settingValueLabel($0, for: entry) } ?? raw
        return tr("settings.tool.plan", tr("settings.tool.name.\(entry.id)"), value)
    }

    /// Where `open_settings` goes: the page of the setting it names (lit up when its row has a name), else the section.
    static func settingsTarget(_ input: [String: Any]) -> (section: SettingsSection, highlight: String?) {
        let id = (input["setting"] as? String) ?? ""
        if let entry = SettingsCatalog.entry(id), let section = SettingsSection(rawValue: entry.section) {
            return (section, entry.highlight)
        }
        if let item = SettingsCatalog.lockedEntry(id), let section = SettingsSection(rawValue: item.section) {
            return (section, nil)
        }
        return (SettingsSection(rawValue: (input["section"] as? String) ?? "") ?? .start, nil)
    }

    /// A value in words: "aan", "uit", "Nederlands", "Zwevend op het scherm".
    static func settingValueLabel(_ value: String, for entry: SettingsCatalog.Entry) -> String {
        if let prefix = entry.valueKeys {
            let key = prefix + value
            let label = tr(key)
            if label != key { return label }
        }
        if case .text = entry.kind { return value.isEmpty ? "—" : value }
        if entry.id == "default_agent", let provider = RunProvider(rawValue: value) { return provider.displayName }
        if case .choice(let options) = entry.kind, options.contains("0"), value == "0" { return tr("settings.tool.off") }
        switch value {
        case "on": return tr("settings.tool.on")
        case "off": return tr("settings.tool.off")
        case "auto": return tr("settings.tool.auto")
        case "notch": return tr("settings.notch.placementNotch")
        case "floating": return tr("settings.notch.placementFloating")
        case "minimal", "classic", "playful": return SettingsView.presetTitle(value)
        case "custom": return tr("settings.tool.custom")
        case "automatic", "saver", "full": return tr("settings.energy.mode.\(value)")
        default: return AppLanguage(rawValue: value)?.displayName ?? value
        }
    }

    // MARK: Reading and writing

    /// What `get_settings` returns: the settings the chat and agents may change (id, current value, options, what it
    /// does, where), the ones only the user changes, and the Settings pages with what each holds. A query or a section
    /// narrows all three down.
    func settingsOverview(query: String = "", section: SettingsSection? = nil) -> String {
        func inSection(_ raw: String) -> Bool {
            guard let section else { return true }
            return raw == section.rawValue || SettingsSection(rawValue: raw)?.host == section
        }
        func place(_ raw: String) -> String {
            let section = SettingsSection(rawValue: raw)
            return "Settings › " + (section.map { I18n.lookup("settings.section.\($0.host.rawValue)", for: .en) } ?? raw)
        }
        let changeable = SettingsCatalog.matching(query).filter { inSection($0.section) }
        let locked = SettingsCatalog.matchingLocked(query).filter { inSection($0.section) }
        let words = SettingsCatalog.queryWords(query)
        let pages = SettingsSection.allCases.filter { page in
            guard section == nil || page == section || page.host == section else { return false }
            guard !words.isEmpty else { return true }
            let haystack = (page.rawValue + " " + Self.pageGuide(page)).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }

        var lines: [String] = []
        if !changeable.isEmpty {
            lines.append("# Settings you can change with change_setting (the user approves each change)")
            lines += changeable.map { entry in
                "\(entry.id) = \(currentSetting(entry.id)) [\(SettingsCatalog.options(entry))] — \(entry.about) (\(place(entry.section)))"
            }
        }
        if !locked.isEmpty {
            lines.append("")
            lines.append("# Only the user changes these, by hand in Settings (open_settings with setting shows the place)")
            lines += locked.map { item in "\(item.id) = \(lockedSetting(item.id)) — \(item.about) (\(place(item.section)))" }
        }
        if !pages.isEmpty {
            lines.append("")
            lines.append("# Settings pages (open_settings with section)")
            lines += pages.map { page in "\(page.rawValue): \(Self.pageGuide(page)) (\(place(page.rawValue)))" }
        }
        guard !lines.isEmpty else {
            return "No setting or Settings page matches \"\(query)\". Call get_settings without query for all of them."
        }
        return lines.joined(separator: "\n")
    }

    /// What a Settings page holds, in English for the model: its name and subtitle as Settings shows them.
    static func pageGuide(_ page: SettingsSection) -> String {
        let title = I18n.lookup("settings.section.\(page.rawValue)", for: .en)
        let subtitleKey = "settings.section.\(page.rawValue).sub"
        let subtitle = I18n.lookup(subtitleKey, for: .en)
        return subtitle == subtitleKey || subtitle.isEmpty ? title : "\(title): \(subtitle)"
    }

    /// The value of a setting only the user changes, in words for the model; long texts are cut short.
    func lockedSetting(_ id: String) -> String {
        let ws = workspace.settings
        func text(_ value: String) -> String {
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return "(empty)" }
            return "\"" + (clean.count > 300 ? String(clean.prefix(300)) + "…" : clean) + "\""
        }
        switch id {
        case "brain": return settings.useLocal ? "on this Mac (\(settings.localModel))" : "\(settings.provider.rawValue) (\(settings.model))"
        case "nook_access": return settings.nookAccess.rawValue
        case "privacy_level": return settings.privacyLevel.rawValue
        case "kept_on_this_mac":
            let kept = settings.keptFromAgents.map(SourceCatalog.title).sorted()
            return kept.isEmpty ? "(none)" : kept.joined(separator: ", ")
        case "never_read_apps": return settings.neverReadApps.isEmpty ? "(none)" : settings.neverReadApps.joined(separator: ", ")
        case "default_permission": return ws.defaultPermission.rawValue
        case "agent_tools": return SettingsCatalog.value(ws.agentTools)
        case "scheduled_tasks": return SettingsCatalog.value(ws.scheduledTasksEnabled)
        case "public_webhooks": return SettingsCatalog.value(ws.scheduledWebhooksPublic)
        case "remote_mcp": return SettingsCatalog.value(ws.remoteMCPEnabled)
        case "worktree_root": return ws.worktreeRoot
        case "agent_instructions": return text(ws.agentInstructions)
        case "commit_instructions": return text(ws.commitInstructions)
        case "title_instructions": return text(ws.titleInstructions)
        case "trusted_project_commands":
            // A count per project: the commands themselves stay in Settings › Projects.
            let projects = Dictionary(grouping: ProjectScriptTrust.shared.entries, by: \.project)
            guard !projects.isEmpty else { return "(none)" }
            return projects.keys.sorted().map { "\(URL(fileURLWithPath: $0).lastPathComponent): \(projects[$0]!.count)" }
                .joined(separator: ", ")
        default: return ""
        }
    }

    func applySetting(_ input: [String: Any]) throws -> String {
        guard let entry = SettingsCatalog.entry((input["setting"] as? String) ?? "") else {
            throw NookError(tr("settings.tool.unknown"))
        }
        let raw = (input["value"] as? String) ?? (input["value"] as? Bool).map { SettingsCatalog.value($0) } ?? ""
        guard let value = SettingsCatalog.value(raw, for: entry) else {
            throw NookError(tr("settings.tool.badValue", raw))
        }
        if entry.id == "wake_word", value == "on", !WakeWordService.supported {
            throw NookError(tr("settings.tool.noWakeWord"))
        }
        let old = currentSetting(entry.id)
        setSetting(entry.id, to: value)
        return SettingsCatalog.result(entry.id, value: value, old: old)
    }

    func currentSetting(_ id: String) -> String {
        switch id {
        case "app_language": return settings.appLanguage.rawValue
        case "answer_language": return settings.language
        case "notch_placement": return settings.placement
        case "nook_style": return NookLook.presets.first { $0.look == settings.nookLook }?.id ?? "custom"
        case "show_notch": return SettingsCatalog.value(settings.showNotch)
        case "notch_on_all_screens": return SettingsCatalog.value(settings.notchOnAllScreens)
        case "hide_when_idle": return SettingsCatalog.value(settings.hideWhenIdle)
        case "open_on_hover": return SettingsCatalog.value(viewModel.openOnHover)
        case "open_window_at_launch": return SettingsCatalog.value(settings.openWindowAtLaunch)
        case "energy_mode": return settings.energyMode.rawValue
        case "web_search": return SettingsCatalog.value(settings.webSearch)
        case "think_along": return SettingsCatalog.value(settings.autoWatch)
        case "track_screens": return SettingsCatalog.value(settings.liveScreen)
        case "screens_with_every_question": return SettingsCatalog.value(settings.screenWithEveryQuestion)
        case "speak_answers": return SettingsCatalog.value(settings.speakAnswers)
        case "wake_word": return SettingsCatalog.value(settings.wakeWord)
        case "dictation": return SettingsCatalog.value(FlowStore.shared.enabled)
        case "agent_sounds": return SettingsCatalog.value(settings.sounds)
        case "notices_agents": return settings.noticeRules.style(for: .agents).rawValue
        case "notices_chats": return settings.noticeRules.style(for: .chats).rawValue
        case "notices_nook": return settings.noticeRules.style(for: .nook).rawValue
        case "notices_suggestions": return settings.noticeRules.style(for: .suggestions).rawValue
        case "use_memory": return SettingsCatalog.value(settings.useMemory)
        case "learn_from_chats": return SettingsCatalog.value(settings.learnFromChats)
        case "online_lyrics": return SettingsCatalog.value(settings.onlineLyrics)
        default: return currentMoreSetting(id)
        }
    }

    /// The settings added after the first set: look, quiet modes, autocomplete, dictation and the workspace.
    private func currentMoreSetting(_ id: String) -> String {
        let ws = workspace.settings
        let prefs = AutocompleteStore.shared.prefs
        let flow = FlowStore.shared
        func flag(_ value: Bool) -> String { SettingsCatalog.value(value) }
        switch id {
        case "appearance_mode": return settings.appearanceMode.rawValue
        case "density": return settings.density.rawValue
        case "diff_colors": return settings.diffColors.rawValue
        case "render_math": return flag(settings.renderMath)
        case "rich_composer": return flag(settings.richComposer)
        case "buddy_moments": return flag(settings.buddyMoments)
        case "buddy_tone": return settings.buddyTone.rawValue
        case "birthday": return settings.birthday
        case "quiet_while_sharing": return settings.quietWhileSharing.rawValue
        case "quiet_in_meetings": return settings.quietInMeetings.rawValue
        case "quiet_use_calendar": return flag(settings.quietUseCalendar)
        case "hide_from_captures": return flag(settings.hideFromCaptures)
        case "show_in_screenshots": return flag(settings.showInScreenshots)
        case "quiet_while_watching": return flag(settings.quietWhileWatching)
        case "selection_ask": return flag(settings.selectionAsk)
        case "suggest_chat_reply": return flag(settings.suggestChatReply)
        case "suggest_chat_actions": return flag(settings.suggestChatActions)
        case "evidence_first": return flag(settings.evidenceFirst)
        case "check_answers": return flag(settings.checkAnswers)
        case "music_history": return flag(settings.musicHistory)
        case "autocomplete": return flag(prefs.enabled)
        case "autocomplete_max_words": return String(prefs.maxWords)
        case "autocomplete_mid_line": return flag(prefs.midLine)
        case "autocomplete_small_fields": return flag(prefs.smallFields)
        case "autocomplete_inline": return flag(prefs.inlineGhost)
        case "autocomplete_menu_bar_count": return flag(prefs.menuBarCount)
        case "composer_suggestions": return flag(prefs.composerSuggestions)
        case "autocomplete_learn": return flag(prefs.learn)
        case "autocomplete_emoji": return flag(prefs.emoji)
        case "autocomplete_typos": return flag(prefs.typos)
        case "dictation_cleanup": return flag(flow.cleanup)
        case "dictation_prompt_mode": return flag(flow.promptMode)
        case "dictation_history": return flag(flow.keepHistory)
        case "default_agent": return ws.defaultProvider.rawValue
        case "default_mode": return ws.defaultMode.rawValue
        case "default_isolation": return ws.defaultIsolation.rawValue
        case "online_model_list": return flag(ws.onlineModelList)
        case "thinking_slider": return flag(ws.thinkingSlider)
        case "steer_by_default": return flag(ws.steerByDefault)
        case "max_working_sessions": return String(ws.maxWorkingSessions)
        case "timeline_detail": return ws.timelineDetail.rawValue
        case "screen_reader_announcements": return ws.screenReaderAnnouncements.rawValue
        case "auto_titles": return flag(ws.autoTitles)
        case "suggest_next_prompt": return flag(ws.suggestNextPrompt)
        case "auto_resume_limited": return flag(ws.autoResumeLimited)
        case "continue_after_relaunch": return flag(ws.continueAfterRelaunch)
        case "keep_sessions_running": return flag(ws.keepSessionsRunning)
        case "auto_archive_days": return String(ws.autoArchiveDays)
        case "build_leftover_cleanup": return flag(ws.buildLeftoverCleanup)
        case "codex_app_server": return flag(ws.codexAppServer)
        case "opencode_server": return flag(ws.openCodeServer)
        case "skills_search_online": return flag(ws.skillsSearchOnline)
        case "show_cost": return flag(ws.showCost)
        case "idle_compaction": return flag(ws.idleCompaction)
        case "auto_compact_tokens": return String(ws.autoCompactTokens)
        case "provider_traffic_log": return flag(ws.providerTrafficLog)
        case "branch_prefix": return ws.branchPrefix
        case "fast_worktrees": return flag(ws.fastWorktrees)
        case "worktree_submodules": return ws.worktreeSubmodules.rawValue
        case "auto_pull_default_branch": return flag(ws.autoPullDefaultBranch)
        case "clone_host_layout": return flag(ws.cloneHostLayout)
        case "worktree_cleanup_on_merge": return flag(ws.worktreeCleanupOnMerge)
        case "worktree_cleanup_days": return String(ws.worktreeCleanupDays)
        case "worktree_cleanup_inactive_days": return String(ws.worktreeCleanupInactiveDays)
        case "worktree_cleanup_unchanged": return flag(ws.worktreeCleanupUnchanged)
        case "worktree_cleanup_on_delete": return flag(ws.worktreeCleanupOnDelete)
        case "worktree_keep_when": return ws.worktreeKeepWhen.rawValue
        case "commit_style": return ws.commitStyle.rawValue
        case "watch_new_pull_requests": return flag(ws.watchNewPullRequests)
        case "browser_sign_in": return ws.browserSignInPolicy.rawValue
        default: return ""
        }
    }

    func setSetting(_ id: String, to value: String) {
        let on = value == "on"
        switch id {
        case "app_language": if let language = AppLanguage(rawValue: value) { settings.appLanguage = language }
        case "answer_language": settings.language = value
        case "notch_placement": settings.placement = value
        case "nook_style": if let preset = NookLook.presets.first(where: { $0.id == value }) { settings.nookLook = preset.look }
        case "show_notch": settings.showNotch = on
        case "notch_on_all_screens": settings.notchOnAllScreens = on
        case "hide_when_idle": settings.hideWhenIdle = on
        case "open_on_hover": viewModel.openOnHover = on
        case "open_window_at_launch": settings.openWindowAtLaunch = on
        case "energy_mode": if let mode = EnergyMode(rawValue: value) { settings.energyMode = mode }
        case "web_search": settings.webSearch = on
        case "think_along": settings.autoWatch = on
        case "track_screens": settings.liveScreen = on
        case "screens_with_every_question": settings.screenWithEveryQuestion = on
        case "speak_answers": settings.speakAnswers = on
        case "wake_word": settings.wakeWord = on
        case "dictation":
            FlowStore.shared.enabled = on
            FlowDictation.shared.refresh()
        case "agent_sounds": settings.sounds = on
        case "notices_agents", "notices_chats", "notices_nook", "notices_suggestions":
            if let source = NoticeSource(rawValue: String(id.dropFirst("notices_".count))), let style = NoticeStyle(rawValue: value) {
                settings.noticeRules.setStyle(style, for: source)
                requestNotificationAccessIfNeeded()
            }
        case "use_memory": settings.useMemory = on
        case "learn_from_chats": settings.learnFromChats = on
        case "online_lyrics": settings.onlineLyrics = on
        default: setMoreSetting(id, to: value)
        }
    }

    /// Writes the settings added after the first set, with what their row in Settings does next to the write.
    private func setMoreSetting(_ id: String, to value: String) {
        let ws = workspace.settings
        let on = value == "on"
        let number = Int(value) ?? 0
        let autocomplete = AutocompleteController.shared
        let flow = FlowStore.shared
        switch id {
        case "appearance_mode": if let mode = NookAppearanceMode(rawValue: value) { settings.appearanceMode = mode }
        case "density": if let density = NookDensity(rawValue: value) { settings.density = density }
        case "diff_colors": if let colors = NookDiffColors(rawValue: value) { settings.diffColors = colors }
        case "render_math": settings.renderMath = on
        case "rich_composer": settings.richComposer = on
        case "buddy_moments": settings.buddyMoments = on
        case "buddy_tone": if let tone = BuddyTone(rawValue: value) { settings.buddyTone = tone }
        case "birthday": settings.birthday = value
        case "quiet_while_sharing": if let quiet = QuietBehavior(rawValue: value) { settings.quietWhileSharing = quiet }
        case "quiet_in_meetings": if let quiet = QuietBehavior(rawValue: value) { settings.quietInMeetings = quiet }
        case "quiet_use_calendar": settings.quietUseCalendar = on
        case "hide_from_captures": settings.hideFromCaptures = on
        case "show_in_screenshots": settings.showInScreenshots = on
        case "quiet_while_watching": settings.quietWhileWatching = on
        case "selection_ask": settings.selectionAsk = on
        case "suggest_chat_reply": settings.suggestChatReply = on
        case "suggest_chat_actions": settings.suggestChatActions = on
        case "evidence_first": settings.evidenceFirst = on
        case "check_answers": settings.checkAnswers = on
        case "music_history": settings.musicHistory = on
        case "autocomplete":
            AutocompleteStore.shared.prefs.enabled = on
            if on, !autocomplete.trusted { autocomplete.askForAccessibility() }
            autocomplete.refresh()
        case "autocomplete_max_words": AutocompleteStore.shared.prefs.maxWords = max(1, number)
        case "autocomplete_mid_line": AutocompleteStore.shared.prefs.midLine = on
        case "autocomplete_small_fields": AutocompleteStore.shared.prefs.smallFields = on
        case "autocomplete_inline": AutocompleteStore.shared.prefs.inlineGhost = on
        case "autocomplete_menu_bar_count": AutocompleteStore.shared.prefs.menuBarCount = on
        case "composer_suggestions": AutocompleteStore.shared.prefs.composerSuggestions = on
        case "autocomplete_learn":
            AutocompleteStore.shared.prefs.learn = on
            autocomplete.applyPersonalization()
        case "autocomplete_emoji": AutocompleteStore.shared.prefs.emoji = on
        case "autocomplete_typos": AutocompleteStore.shared.prefs.typos = on
        case "dictation_cleanup": flow.cleanup = on
        case "dictation_prompt_mode": flow.promptMode = on
        case "dictation_history": flow.keepHistory = on
        case "default_agent": if let provider = RunProvider(rawValue: value) { ws.defaultProvider = provider }
        case "default_mode": if let mode = ExecutionMode(rawValue: value) { ws.defaultMode = mode }
        case "default_isolation": if let isolation = IsolationMode(rawValue: value) { ws.defaultIsolation = isolation }
        case "online_model_list": ws.onlineModelList = on
        case "thinking_slider": ws.thinkingSlider = on
        case "steer_by_default": ws.steerByDefault = on
        case "max_working_sessions":
            ws.maxWorkingSessions = number
            workspace.startWaitingTurns()
        case "timeline_detail": if let detail = TimelineDetail(rawValue: value) { ws.timelineDetail = detail }
        case "screen_reader_announcements":
            if let level = ScreenReaderAnnouncements(rawValue: value) { ws.screenReaderAnnouncements = level }
        case "auto_titles": ws.autoTitles = on
        case "suggest_next_prompt": ws.suggestNextPrompt = on
        case "auto_resume_limited": ws.autoResumeLimited = on
        case "continue_after_relaunch": ws.continueAfterRelaunch = on
        case "keep_sessions_running": ws.keepSessionsRunning = on
        case "auto_archive_days": ws.autoArchiveDays = number
        case "build_leftover_cleanup": ws.buildLeftoverCleanup = on
        case "codex_app_server": ws.codexAppServer = on
        case "opencode_server": ws.openCodeServer = on
        case "skills_search_online": ws.skillsSearchOnline = on
        case "show_cost": ws.showCost = on
        case "idle_compaction":
            ws.idleCompaction = on
            workspace.idleCompactionSettingChanged()
        case "auto_compact_tokens": ws.autoCompactTokens = number
        case "provider_traffic_log": ws.providerTrafficLog = on
        case "branch_prefix": ws.branchPrefix = WorktreeNaming.normalizedBranchPrefix(value)
        case "fast_worktrees": ws.fastWorktrees = on
        case "worktree_submodules": if let mode = SubmoduleMode(rawValue: value) { ws.worktreeSubmodules = mode }
        case "auto_pull_default_branch": ws.autoPullDefaultBranch = on
        case "clone_host_layout": ws.cloneHostLayout = on
        case "worktree_cleanup_on_merge", "worktree_cleanup_days", "worktree_cleanup_inactive_days",
             "worktree_cleanup_unchanged", "worktree_cleanup_on_delete", "worktree_keep_when":
            setWorktreeCleanup(id, value)
            workspace.worktreeCleanupRulesChanged()
        case "commit_style": if let style = CommitStyle(rawValue: value) { ws.commitStyle = style }
        case "watch_new_pull_requests": ws.watchNewPullRequests = on
        case "browser_sign_in":
            if let policy = BrowserSignInPolicy(rawValue: value) {
                ws.browserSignInPolicy = policy
                BrowserProfiles.sweep()
            }
        default: break
        }
    }

    private func setWorktreeCleanup(_ id: String, _ value: String) {
        let ws = workspace.settings
        switch id {
        case "worktree_cleanup_on_merge": ws.worktreeCleanupOnMerge = value == "on"
        case "worktree_cleanup_days": ws.worktreeCleanupDays = Int(value) ?? 0
        case "worktree_cleanup_inactive_days": ws.worktreeCleanupInactiveDays = Int(value) ?? 0
        case "worktree_cleanup_unchanged": ws.worktreeCleanupUnchanged = value == "on"
        case "worktree_cleanup_on_delete": ws.worktreeCleanupOnDelete = value == "on"
        case "worktree_keep_when": if let keep = WorktreeCleanup.KeepWhen(rawValue: value) { ws.worktreeKeepWhen = keep }
        default: break
        }
    }
}
