import XCTest

/// The settings Nook's chat may change: words become values, and a change can be undone.
final class SettingsCatalogTests: XCTestCase {
    func testSwitchesUnderstandWordsInEveryLanguage() throws {
        let search = try XCTUnwrap(SettingsCatalog.entry("web_search"))
        for word in ["on", "aan", "Ja", " true ", "an", "oui", "sí"] {
            XCTAssertEqual(SettingsCatalog.value(word, for: search), "on", word)
        }
        for word in ["off", "uit", "nee", "aus", "non", "false"] {
            XCTAssertEqual(SettingsCatalog.value(word, for: search), "off", word)
        }
        XCTAssertNil(SettingsCatalog.value("misschien", for: search))
    }

    func testChoicesTakeOptionsAndNames() throws {
        let language = try XCTUnwrap(SettingsCatalog.entry("app_language"))
        XCTAssertEqual(SettingsCatalog.value("en", for: language), "en")
        XCTAssertEqual(SettingsCatalog.value("Engels", for: language), "en")
        XCTAssertEqual(SettingsCatalog.value("Deutsch", for: language), "de")
        XCTAssertNil(SettingsCatalog.value("auto", for: language), "only answers follow the question")
        XCTAssertNil(SettingsCatalog.value("klingon", for: language))
        let answers = try XCTUnwrap(SettingsCatalog.entry("answer_language"))
        XCTAssertEqual(SettingsCatalog.value("auto", for: answers), "auto")
        let placement = try XCTUnwrap(SettingsCatalog.entry("notch_placement"))
        XCTAssertEqual(SettingsCatalog.value("zwevend", for: placement), "floating")
        XCTAssertNil(SettingsCatalog.value("on", for: placement))
        let style = try XCTUnwrap(SettingsCatalog.entry("nook_style"))
        XCTAssertEqual(SettingsCatalog.value("Speels", for: style), "playful")
        XCTAssertEqual(SettingsCatalog.value("classic", for: style), "classic")
        XCTAssertNil(SettingsCatalog.value("custom", for: style), "only a style can be chosen, not a mix")
    }

    func testNothingThatWidensWhatNookMayDo() {
        for id in ["auto_run_safe", "provider", "use_local", "local_only_sources", "brain"] {
            XCTAssertNil(SettingsCatalog.entry(id), id)
        }
        XCTAssertEqual(Set(SettingsCatalog.ids).count, SettingsCatalog.ids.count, "ids are unique")
    }

    func testAChangeCanBeUndone() {
        let result = SettingsCatalog.result("web_search", value: "on", old: "off")
        XCTAssertEqual(SettingsCatalog.previous(in: result), "off")
        XCTAssertEqual(Undo.step(tool: "change_setting", input: ["setting": "web_search", "value": "on"], result: result),
                       Undo.Step(tool: "change_setting", input: ["setting": "web_search", "value": "off"]))
        XCTAssertNil(Undo.step(tool: "change_setting", input: ["setting": "web_search"], result: "web_search: on"))
        XCTAssertNil(Undo.step(tool: "change_setting", input: ["setting": "nook_style", "value": "playful"],
                               result: SettingsCatalog.result("nook_style", value: "playful", old: "custom")))
    }

    func testTheSchemaListsEverySetting() {
        let properties = SettingsCatalog.changeSchema["properties"] as? [String: Any]
        let setting = properties?["setting"] as? [String: Any]
        XCTAssertEqual(setting?["enum"] as? [String], SettingsCatalog.ids)
        XCTAssertEqual(SettingsCatalog.changeSchema["required"] as? [String], ["setting", "value"])
    }

    func testChoicesKeepTheirOwnCaseAndNumbersTakeNever() throws {
        let colors = try XCTUnwrap(SettingsCatalog.entry("diff_colors"))
        XCTAssertEqual(SettingsCatalog.value("blueorange", for: colors), "blueOrange")
        let archive = try XCTUnwrap(SettingsCatalog.entry("auto_archive_days"))
        XCTAssertEqual(SettingsCatalog.value("30", for: archive), "30")
        XCTAssertEqual(SettingsCatalog.value("never", for: archive), "0")
        XCTAssertEqual(SettingsCatalog.value("nooit", for: archive), "0")
        XCTAssertNil(SettingsCatalog.value("12", for: archive), "only the choices Settings offers")
        let words = try XCTUnwrap(SettingsCatalog.entry("autocomplete_max_words"))
        XCTAssertEqual(SettingsCatalog.value("20", for: words), "20")
        XCTAssertNil(SettingsCatalog.value("21", for: words))
    }

    func testTextsMustMatchTheirPattern() throws {
        let prefix = try XCTUnwrap(SettingsCatalog.entry("branch_prefix"))
        XCTAssertEqual(SettingsCatalog.value(" feature ", for: prefix), "feature")
        XCTAssertEqual(SettingsCatalog.value("Team", for: prefix), "Team", "a text keeps its case")
        XCTAssertNil(SettingsCatalog.value("two words", for: prefix))
        XCTAssertNil(SettingsCatalog.value("a;rm -rf", for: prefix))
        let birthday = try XCTUnwrap(SettingsCatalog.entry("birthday"))
        XCTAssertEqual(SettingsCatalog.value("04-23", for: birthday), "04-23")
        XCTAssertEqual(SettingsCatalog.value("none", for: birthday), "")
        XCTAssertNil(SettingsCatalog.value("13-01", for: birthday))
        XCTAssertNil(SettingsCatalog.value("tomorrow", for: birthday))
    }

    /// What lets Nook or an agent do more without asking, or send more out of the Mac, can be read but never changed.
    func testWhatWidensAccessIsReadOnly() {
        for id in ["nook_access", "privacy_level", "brain", "kept_on_this_mac", "default_permission", "agent_tools",
                   "scheduled_tasks", "public_webhooks", "remote_mcp", "never_read_apps", "trusted_project_commands",
                   "auto_resume_limited", "continue_after_relaunch"] {
            XCTAssertNil(SettingsCatalog.entry(id), id)
            XCTAssertNotNil(SettingsCatalog.lockedEntry(id), id)
        }
        let locked = Set(SettingsCatalog.locked.map(\.id))
        XCTAssertTrue(locked.isDisjoint(with: SettingsCatalog.ids), "a setting is either changeable or read-only")
        XCTAssertEqual(locked.count, SettingsCatalog.locked.count, "locked ids are unique")
    }

    func testAQueryFindsSettingsByWords() {
        let worktrees = SettingsCatalog.matching("worktree").map(\.id)
        XCTAssertTrue(worktrees.contains("fast_worktrees"))
        XCTAssertTrue(worktrees.contains("default_isolation"), "found by its description")
        XCTAssertFalse(worktrees.contains("web_search"))
        XCTAssertEqual(SettingsCatalog.matching("").count, SettingsCatalog.entries.count)
        XCTAssertTrue(SettingsCatalog.matching("dark").map(\.id).contains("appearance_mode"))
        XCTAssertTrue(SettingsCatalog.matchingLocked("permission").map(\.id).contains("default_permission"))
        XCTAssertTrue(SettingsCatalog.matching("klingon spaceship").isEmpty)
    }

    /// Every setting lives on a page of Settings (`SettingsSection`, which the app target holds). Its name for the
    /// approval card in every language is checked in `I18nCoverageTests`, which runs in the app.
    func testEverySettingHasAPage() {
        let sections: Set<String> = [
            "start", "general", "appearance", "notch", "notifications", "notificationApps", "sound", "shortcuts",
            "brain", "assistant", "memory", "instructions",
            "autocomplete", "autocompleteApps", "autocompleteStyle", "autocompletePlayground", "autocompleteStats", "dictation",
            "agents", "skills", "sessions", "automation", "usage", "archive",
            "projects", "worktrees", "openIn", "pullRequests",
            "chats", "connections", "iphone", "machines",
            "privacy", "permissions", "onDevice", "activityLog",
            "maintenance", "about"
        ]
        for entry in SettingsCatalog.entries {
            XCTAssertTrue(sections.contains(entry.section), "\(entry.id): \(entry.section)")
        }
        for item in SettingsCatalog.locked {
            XCTAssertTrue(sections.contains(item.section), "\(item.id): \(item.section)")
        }
    }
}
