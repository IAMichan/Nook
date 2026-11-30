import XCTest

/// Every chat in one place: which notifications are chat messages, which chat they belong to, and how a chat reads as
/// bubbles.
final class ChatInboxTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func notification(_ bundle: String, title: String, subtitle: String = "", body: String,
                              record: Int64 = 1) -> CapturedNotification {
        CapturedNotification(record: record, bundleID: bundle, title: title, subtitle: subtitle, body: body, date: now)
    }

    // MARK: Which app

    /// Instagram keeps two threads with some people, under one name: answers go to the one that moved last.
    func testAnswersGoToTheNewestChatOfOneName() {
        func chat(_ id: String, _ last: TimeInterval?) -> ChatServiceData.Chat {
            ChatServiceData.Chat(id: id, app: "instagram", title: "Arjan", isGroup: false, unread: 0,
                                 last: last.map(Date.init(timeIntervalSince1970:)))
        }
        XCTAssertTrue(ChatServiceData.isNewest(chat("a", 10), than: nil))
        XCTAssertTrue(ChatServiceData.isNewest(chat("a", 20), than: chat("b", 10)))
        XCTAssertFalse(ChatServiceData.isNewest(chat("b", 10), than: chat("a", 20)), "an old thread read later takes nothing over")
        XCTAssertTrue(ChatServiceData.isNewest(chat("a", 10), than: chat("a", 20)), "the same chat stays")
        XCTAssertFalse(ChatServiceData.isNewest(chat("b", nil), than: chat("a", 20)))
    }

    func testMacAppsByTheirBundle() {
        XCTAssertEqual(MessagingApps.app(bundleID: "ru.keepcoder.Telegram")?.id, "telegram")
        XCTAssertEqual(MessagingApps.app(bundleID: "ORG.telegram.desktop")?.id, "telegram")
        XCTAssertEqual(MessagingApps.app(bundleID: "com.facebook.archon")?.id, "messenger")
        XCTAssertEqual(MessagingApps.app(bundleID: "org.whispersystems.signal-desktop")?.id, "signal")
        XCTAssertEqual(MessagingApps.app(bundleID: "com.apple.MobileSMS")?.id, "messages")
        XCTAssertEqual(MessagingApps.app(bundleID: "com.apple.mail")?.id, "mail", "mail is in the Chats tab too")
        XCTAssertNil(MessagingApps.app(bundleID: "com.apple.Notes"))
    }

    func testWebAppsInTheDockByTheirName() {
        XCTAssertTrue(MessagingApps.isWebApp("com.apple.Safari.WebApp.1234"))
        XCTAssertTrue(MessagingApps.isWebApp("com.google.Chrome.app.abcdef"))
        XCTAssertFalse(MessagingApps.isWebApp("com.google.Chrome"))
        XCTAssertEqual(MessagingApps.app(webAppName: "Instagram")?.id, "instagram")
        XCTAssertEqual(MessagingApps.app(webAppName: "Feed | LinkedIn")?.id, "linkedin")
        XCTAssertNil(MessagingApps.app(webAppName: "Notion"))
        XCTAssertEqual(MessagingApps.app(bundleID: "com.linkedin.LinkedIn")?.id, "linkedin")
        let names = ["com.apple.Safari.WebApp.1234": "LinkedIn"]
        let notice = ChatCapture.notice(notification("com.apple.Safari.WebApp.1234", title: "Anna de Vries", body: "Thanks for connecting!"),
                                        apps: MessagingApps.builtIn, webAppName: { names[$0] })
        XCTAssertEqual(notice?.app, "linkedin")
        XCTAssertEqual(notice?.chat, "Anna de Vries")
        XCTAssertNil(ChatCapture.notice(notification("com.apple.Safari.WebApp.9", title: "Anna", body: "hi"), apps: MessagingApps.builtIn,
                                        webAppName: { _ in "Notion" }))
    }

    func testBrowsersNameTheSite() {
        XCTAssertTrue(MessagingApps.isBrowser("com.google.Chrome"))
        XCTAssertTrue(MessagingApps.isBrowser("com.apple.Safari.WebApp.1234"))
        XCTAssertTrue(MessagingApps.isBrowser("company.thebrowser.Browser"))
        XCTAssertFalse(MessagingApps.isBrowser("ru.keepcoder.Telegram"))
        XCTAssertEqual(MessagingApps.app(mentionedIn: ["www.instagram.com", "anna", "hoi"])?.id, "instagram")
        XCTAssertEqual(MessagingApps.app(mentionedIn: ["", "Instagram", "anna: hoi"])?.id, "instagram")
        XCTAssertNil(MessagingApps.app(mentionedIn: ["notinstagram.com", "News", "read this"]))
        XCTAssertNil(MessagingApps.app(mentionedIn: ["github.com", "Build failed", ""]))
    }

    func testLinkedInAndXFromTheBrowser() {
        let notice = ChatCapture.notice(notification("com.google.Chrome", title: "Jan de Vries", subtitle: "www.linkedin.com",
                                                     body: "Thanks for connecting!"))
        XCTAssertEqual(notice, ChatNotice(app: "linkedin", chat: "Jan de Vries", sender: "", text: "Thanks for connecting!", date: now))
        XCTAssertEqual(MessagingApps.app(mentionedIn: ["x.com", "Anna", "hi"])?.id, "x")
        XCTAssertNil(MessagingApps.app(mentionedIn: ["box.com", "Anna", "hi"]), "x.com is no part of box.com")
    }

    // MARK: Sources

    func testASwitchedOffAppIsNotCollected() {
        var sources = ChatSources()
        sources.set("telegram", on: false)
        let telegram = notification("ru.keepcoder.Telegram", title: "Anna", body: "Hi")
        XCTAssertNil(ChatCapture.notice(telegram, apps: sources.active))
        sources.set("telegram", on: true)
        XCTAssertEqual(ChatCapture.notice(telegram, apps: sources.active)?.app, "telegram")
    }

    func testAddingAWebsite() {
        var sources = ChatSources()
        guard case .added(let app) = sources.add("https://www.example-chat.io/inbox?x=1") else { return XCTFail("not added") }
        XCTAssertEqual(app.id, "custom.example-chat.io")
        XCTAssertEqual(app.name, "Example-chat")
        XCTAssertEqual(app.domains, ["example-chat.io"])
        XCTAssertTrue(sources.isOn(app.id))
        let notice = ChatCapture.notice(notification("com.apple.Safari", title: "Bo", subtitle: "example-chat.io", body: "Hey"),
                                        apps: sources.active)
        XCTAssertEqual(notice?.app, app.id)
        XCTAssertEqual(notice?.chat, "Bo")
        XCTAssertEqual(sources.add("example-chat.io/other"), .known(app), "no second copy")
        sources.remove(app.id)
        XCTAssertTrue(sources.custom.isEmpty)
    }

    func testAddingAKnownAppSwitchesItOn() {
        var sources = ChatSources()
        sources.set("linkedin", on: false)
        XCTAssertEqual(sources.add("linkedin.com/messaging"), .known(MessagingApps.app(named: "LinkedIn")!))
        XCTAssertTrue(sources.isOn("linkedin"))
        sources.set("telegram", on: false)
        XCTAssertEqual(sources.add("Telegram").isKnown, true)
        XCTAssertTrue(sources.isOn("telegram"))
        XCTAssertEqual(sources.add("web.telegram.org").isKnown, true)
        XCTAssertTrue(sources.custom.isEmpty)
    }

    func testAddingSomethingThatIsNoSource() {
        var sources = ChatSources()
        XCTAssertEqual(sources.add("my friends"), .invalid)
        XCTAssertEqual(sources.add("localhost"), .invalid)
        XCTAssertEqual(sources.add("a..b"), .invalid)
        XCTAssertEqual(sources.add(bundleID: "com.google.Chrome", name: "Chrome"), .invalid, "a browser is no chat app")
        XCTAssertTrue(sources.custom.isEmpty)
    }

    func testAddingAMacApp() {
        var sources = ChatSources()
        guard case .added(let app) = sources.add(bundleID: "com.example.Chatter", name: "Chatter") else { return XCTFail("not added") }
        XCTAssertEqual(app.bundleIDs, ["com.example.Chatter"])
        XCTAssertEqual(ChatCapture.notice(notification("com.example.Chatter", title: "Kim", body: "Yo"), apps: sources.active)?.app, app.id)
        XCTAssertEqual(sources.add(bundleID: "ru.keepcoder.Telegram", name: "Telegram").isKnown, true)
    }

    func testHostOfWhatWasTyped() {
        XCTAssertEqual(ChatSources.host("LinkedIn.com/messaging/"), "linkedin.com")
        XCTAssertEqual(ChatSources.host("https://www.x.com"), "x.com")
        XCTAssertNil(ChatSources.host("linkedin"))
        XCTAssertNil(ChatSources.host("site.c0m"))
        XCTAssertEqual(ChatSources.title(for: "app.example.org"), "Example")
    }

    func testSourcesSurviveAnEncode() throws {
        var sources = ChatSources()
        sources.set("signal", on: false)
        _ = sources.add("example-chat.io")
        let data = try JSONEncoder().encode(sources)
        XCTAssertEqual(try JSONDecoder().decode(ChatSources.self, from: data), sources)
    }

    // MARK: Nook writes a message

    func testMenuUnderTheAt() {
        let presets = ["Say yes", "Say no, kindly", "Thank them"]
        let at = ChatDraft.choices(for: "@", presets: presets)
        XCTAssertEqual(at.first, ChatDraft.Choice(insertion: "@nook ", title: "@nook", isNook: true))
        XCTAssertEqual(at.dropFirst().map(\.insertion), ["@nook Say yes", "@nook Say no, kindly", "@nook Thank them"])
        XCTAssertEqual(ChatDraft.choices(for: "@NO", presets: presets).count, 4, "any case, on the way to @nook")
        XCTAssertEqual(ChatDraft.choices(for: "@nook ", presets: presets).map(\.title),
                       ["@nook Say yes", "@nook Say no, kindly", "@nook Thank them"], "@nook typed in full: only the requests")
        XCTAssertEqual(ChatDraft.choices(for: "@nook say", presets: presets).map(\.insertion), ["@nook Say yes", "@nook Say no, kindly"])
        XCTAssertEqual(ChatDraft.choices(for: "@nook Say yes", presets: presets), [], "typed in full: Return lets Nook write")
        XCTAssertEqual(ChatDraft.choices(for: "@nook tell him I'm late", presets: presets), [])
        XCTAssertEqual(ChatDraft.choices(for: "@lisa", presets: presets), [])
        XCTAssertEqual(ChatDraft.choices(for: "hi @", presets: presets), [], "only at the start")
        XCTAssertEqual(ChatDraft.choices(for: "", presets: presets), [])
    }

    func testSteeringADraft() {
        let request = ChatDraft.refinement(of: "  Sure, see you at 8!\n", change: " Make it shorter. ")
        XCTAssertTrue(request.contains("<<<\nSure, see you at 8!\n>>>"), "the draft as it is in the field, trimmed")
        XCTAssertTrue(request.hasSuffix("The change: Make it shorter."))
        XCTAssertTrue(ChatDraft.refinement(of: "Hi", change: "  ").hasSuffix("The change: " + ChatDraft.Tweak.again.request),
                      "no change typed: other words")
        XCTAssertEqual(Set(ChatDraft.Tweak.allCases.map(\.titleKey)).count, ChatDraft.Tweak.allCases.count)
    }

    func testNookLooksThingsUpOnlyWhenTheRequestPointsElsewhere() {
        let summary = "kijk terug naar wat Gijs zei in de mail en geef een samenvatting door aan Arjan"
        XCTAssertTrue(ChatDraft.wantsLookup(summary, smallBrain: false))
        XCTAssertTrue(ChatDraft.wantsLookup(summary, smallBrain: true), "a mail named: even a small brain looks it up")
        XCTAssertTrue(ChatDraft.wantsLookup("summarize what Lisa wrote yesterday", smallBrain: true))
        XCTAssertTrue(ChatDraft.wantsLookup("say yes", smallBrain: false), "a capable brain decides itself")
        XCTAssertFalse(ChatDraft.wantsLookup("say yes", smallBrain: true), "a plain answer stays fast on this Mac")
        XCTAssertFalse(ChatDraft.wantsLookup("", smallBrain: false), "@nook alone: the chat says enough")
        XCTAssertFalse(ChatDraft.wantsLookup(ChatDraft.refinement(of: "Check the mail", change: "shorter"), smallBrain: false),
                       "a rewrite of a draft looks nothing up")
        XCTAssertTrue(ChatDraft.wantsLookup(ChatDraft.refinement(of: "Hi Arjan", change: "add what Gijs said in the mail"),
                                            smallBrain: false), "a change that points elsewhere is looked up")
    }

    func testAnAnswerWithoutAMessageOnlyDoesSomething() {
        XCTAssertNil(ChatDraft.message(in: "NO_MESSAGE"), "only a reminder asked: nothing for the field")
        XCTAssertNil(ChatDraft.message(in: "  no_message\n"))
        XCTAssertNil(ChatDraft.message(in: "I proposed the reminder.\n\nNO_MESSAGE"))
        XCTAssertEqual(ChatDraft.message(in: "\"Top, ik mail ze maandag!\""), "Top, ik mail ze maandag!")
        XCTAssertTrue(ChatDraft.lookupSystem.contains(ChatDraft.noMessage))
    }

    func testTheRequestOfARewriteIsItsChange() {
        XCTAssertEqual(ChatDraft.request(in: " make a reminder for this "), "make a reminder for this")
        XCTAssertEqual(ChatDraft.request(in: ChatDraft.refinement(of: "Hi", change: "also make a reminder")), "also make a reminder")
    }

    func testALookupSaysWhatItLookedFor() {
        XCTAssertEqual(ChatDraft.Lookup.query(in: ["query": "  Gijs  ", "limit": 5]), "Gijs")
        XCTAssertEqual(ChatDraft.Lookup.query(in: ["chat": "Arjan"]), "Arjan")
        XCTAssertEqual(ChatDraft.Lookup.query(in: ["limit": 5]), "")
        XCTAssertEqual(ChatDraft.Lookup.query(in: ["query": String(repeating: "x", count: 90)]).count, 40)
        XCTAssertEqual(ChatDraft.Lookup(id: 1, source: "mail", query: "").symbol, "envelope")
        XCTAssertEqual(ChatDraft.Lookup(id: 2, source: nil, query: "").title, "")
    }

    func testNookInstruction() {
        XCTAssertEqual(ChatDraft.instruction(in: "@nook say yes, short"), "say yes, short")
        XCTAssertEqual(ChatDraft.instruction(in: "  @Nook: zeg dat ik later ben"), "zeg dat ik later ben")
        XCTAssertEqual(ChatDraft.instruction(in: "@nook"), "")
        XCTAssertNil(ChatDraft.instruction(in: "@nookie"))
        XCTAssertNil(ChatDraft.instruction(in: "see you @nook"))
    }

    func testDraftPromptAndCleanAnswer() {
        let prompt = ChatDraft.prompt(app: "Telegram", chat: "Anna", transcript: "[12:04] Anna: Dinner?", instruction: "")
        XCTAssertTrue(prompt.contains("Telegram chat with Anna"))
        XCTAssertTrue(prompt.contains("[12:04] Anna: Dinner?"))
        XCTAssertTrue(prompt.contains("fitting answer"))
        XCTAssertEqual(ChatDraft.clean("\"Sure, see you at 8!\""), "Sure, see you at 8!")
        XCTAssertEqual(ChatDraft.clean("Message: Sounds good"), "Sounds good")
        XCTAssertEqual(ChatDraft.clean("He said \"hi\" and \"bye\""), "He said \"hi\" and \"bye\"")
        XCTAssertNil(ChatDraft.clean("  \"\" "))
    }

    // MARK: What a notification says

    func testPrivateChat() {
        let notice = ChatCapture.notice(notification("ru.keepcoder.Telegram", title: "Anna", body: "See you at eight"))
        XCTAssertEqual(notice, ChatNotice(app: "telegram", chat: "Anna", sender: "", text: "See you at eight", date: now))
    }

    func testGroupWithTheSenderAsSubtitle() {
        let notice = ChatCapture.notice(notification("ru.keepcoder.Telegram", title: "Family", subtitle: "Jan", body: "Dinner?"))
        XCTAssertEqual(notice?.chat, "Family")
        XCTAssertEqual(notice?.sender, "Jan")
    }

    func testWhatsAppGroupAsNameAtGroup() {
        let notice = ChatCapture.notice(notification("net.whatsapp.WhatsApp", title: "Jan @ Family", body: "Dinner?"))
        XCTAssertEqual(notice?.chat, "Family")
        XCTAssertEqual(notice?.sender, "Jan")
    }

    func testWhatsAppGroupWithTheGroupAsSubtitle() {
        let notice = ChatCapture.notice(notification("net.whatsapp.WhatsApp", title: "Daan van Oosterom",
                                                     subtitle: "Regelzaken VVB9", body: "Anders morgen?"))
        XCTAssertEqual(notice?.chat, "Regelzaken VVB9", "the group's message goes to the group, not a private chat")
        XCTAssertEqual(notice?.sender, "Daan van Oosterom")
        let direct = ChatCapture.notice(notification("net.whatsapp.WhatsApp", title: "Daan van Oosterom", body: "Hoi"))
        XCTAssertEqual(direct?.chat, "Daan van Oosterom")
        XCTAssertEqual(direct?.sender, "")
    }

    func testWebNotificationTitledWithTheApp() {
        let notice = ChatCapture.notice(notification("com.google.Chrome", title: "Instagram", subtitle: "www.instagram.com",
                                                     body: "anna.b: did you see this?"))
        XCTAssertEqual(notice, ChatNotice(app: "instagram", chat: "anna.b", sender: "", text: "did you see this?", date: now))
    }

    func testWebNotificationFromTheSite() {
        let notice = ChatCapture.notice(notification("com.google.Chrome", title: "Mark", subtitle: "www.messenger.com", body: "Hey"))
        XCTAssertEqual(notice?.app, "messenger")
        XCTAssertEqual(notice?.chat, "Mark")
        XCTAssertEqual(notice?.sender, "", "the site is no sender")
    }

    func testNotChats() {
        XCTAssertNil(ChatCapture.notice(notification("com.apple.Notes", title: "Anna", body: "Invoice")))
        XCTAssertNil(ChatCapture.notice(notification("com.google.Chrome", title: "Build failed", subtitle: "github.com", body: "main")))
        XCTAssertNil(ChatCapture.notice(notification("ru.keepcoder.Telegram", title: "Anna", body: "")), "nothing said")
        XCTAssertNil(ChatCapture.notice(notification("com.google.Chrome", title: "Instagram", subtitle: "instagram.com",
                                                     body: "New login from Chrome")), "no one wrote this")
    }

    func testSpeaker() {
        XCTAssertEqual(ChatCapture.speaker("anna: hi")?.0, "anna")
        XCTAssertEqual(ChatCapture.speaker("anna: hi")?.1, "hi")
        XCTAssertNil(ChatCapture.speaker("see https://example.com"))
        XCTAssertNil(ChatCapture.speaker("no colon here"))
        XCTAssertNil(ChatCapture.speaker(String(repeating: "a", count: 41) + ": x"))
    }

    // MARK: Notification Center's database

    func testRecordFromItsPropertyList() throws {
        let plist: [String: Any] = ["app": "ru.keepcoder.Telegram", "date": 800_000_123.0,
                                    "req": ["titl": " Anna ", "subt": "", "body": "Hoi"]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let hex = data.map { String(format: "%02X", $0) }.joined()
        let notification = NotificationRecord.notification(["id": 42, "app": "ru.keepcoder.Telegram", "date": 1.0, "data": hex])
        XCTAssertEqual(notification?.record, 42)
        XCTAssertEqual(notification?.title, "Anna")
        XCTAssertEqual(notification?.body, "Hoi")
        XCTAssertEqual(notification?.date, Date(timeIntervalSinceReferenceDate: 800_000_123))
    }

    func testUnreadableRecords() {
        XCTAssertNil(NotificationRecord.notification(["id": 1, "app": "x", "data": "ZZ"]))
        XCTAssertNil(NotificationRecord.notification(["id": 1, "app": "x", "data": "ABC"]))
        XCTAssertNil(NotificationRecord.notification(["app": "x", "data": "00"]))
        XCTAssertEqual(NotificationRecord.data(hex: "00FF7f"), Data([0, 255, 127]))
    }

    func testQueryContinuesAfterTheLastRecord() {
        XCTAssertTrue(NotificationRecord.query(after: 17, since: now).contains("r.rec_id > 17"))
        XCTAssertTrue(NotificationRecord.query(after: nil, since: now).contains("r.delivered_date > 800000000"))
    }

    // MARK: The inbox

    private func notice(_ chat: String, _ text: String, app: String = "telegram", sender: String = "",
                        at offset: TimeInterval = 0) -> ChatNotice {
        ChatNotice(app: app, chat: chat, sender: sender, text: text, date: now.addingTimeInterval(offset))
    }

    func testAGroupsNotificationGoesToTheGroupWhicheverWayItNamesIt() {
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "whatsapp", name: "Regelzaken VVB9", messages: [
            InboxMessage(id: "b1", sender: "Joram", text: "is gevraagd", date: now)], unread: 0,
            members: ["Joram", "Daan van Oosterom", "Peter"]))
        // The group in the title, the person in the subtitle: the parser took the person for the chat.
        XCTAssertTrue(inbox.add(notice("Daan van Oosterom", "anders misschien", app: "whatsapp", sender: "Regelzaken VVB9", at: 60),
                                id: "n1"))
        let group = ChatInbox.key(app: "whatsapp", chat: "Regelzaken VVB9")
        XCTAssertNil(inbox.threads[ChatInbox.key(app: "whatsapp", chat: "Daan van Oosterom")], "no chat of its own")
        XCTAssertEqual(inbox.threads[group]?.messages.last?.text, "anders misschien")
        XCTAssertEqual(inbox.threads[group]?.messages.last?.sender, "Daan van Oosterom")
    }

    func testAGroupsMessagesThatLandedInSomeonesChatGoBack() {
        var inbox = ChatInbox()
        // Collected before the group was known: a chat named after the person, "written by" the group.
        inbox.add(notice("Daan van Oosterom", "anders misschien", app: "whatsapp", sender: "Regelzaken VVB9"), id: "n1")
        inbox.add(notice("Daan van Oosterom", "of morgen", app: "whatsapp", sender: "Regelzaken VVB9", at: 10), id: "n2")
        XCTAssertNotNil(inbox.threads[ChatInbox.key(app: "whatsapp", chat: "Daan van Oosterom")])
        inbox.merge(BridgedChat(app: "whatsapp", name: "Regelzaken VVB9", messages: [
            InboxMessage(id: "b1", sender: "Joram", text: "is gevraagd", date: now.addingTimeInterval(-60))], unread: 0,
            members: ["Joram", "Daan van Oosterom"]))
        let group = try! XCTUnwrap(inbox.threads[ChatInbox.key(app: "whatsapp", chat: "Regelzaken VVB9")])
        XCTAssertEqual(group.messages.map(\.text), ["is gevraagd", "anders misschien", "of morgen"])
        XCTAssertEqual(group.messages.last?.sender, "Daan van Oosterom")
        XCTAssertEqual(group.unread, 2, "what waited there waits in the group")
        XCTAssertNil(inbox.threads[ChatInbox.key(app: "whatsapp", chat: "Daan van Oosterom")])
    }

    func testAChatOnlyGroupsWroteInIsNoGroupAndGoesBack() {
        var inbox = ChatInbox()
        // Notifications of two groups landed in one person's chat: two different "senders" do not make it a group.
        inbox.add(notice("Aron", "ok", app: "teams", sender: "Dev"), id: "n1")
        inbox.add(notice("Aron", "top", app: "teams", sender: "Business", at: 10), id: "n2")
        for (name, people) in [("Dev", ["Rutger", "Thomas"]), ("Business", ["Thomas", "Sander"])] {
            inbox.merge(BridgedChat(app: "teams", name: name, messages: people.enumerated().map { index, who in
                InboxMessage(id: name + who, sender: who, text: "hi \(index)", date: now.addingTimeInterval(-60 - Double(index)))
            }, unread: 0))
        }
        inbox.trim(now: now)
        XCTAssertNil(inbox.threads[ChatInbox.key(app: "teams", chat: "Aron")])
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "teams", chat: "Dev")]?.messages.last?.text, "ok")
    }

    func testAGroupIsNeverFoldedIntoAPersonsChat() {
        var inbox = ChatInbox()
        // A group only its notifications know, where one person wrote: it stays a group.
        inbox.add(notice("Family", "dinner?", app: "telegram", sender: "Jan"), id: "n1")
        inbox.add(notice("Family", "at 7", app: "telegram", sender: "Anna", at: 10), id: "n2")
        inbox.add(notice("Jan", "hoi", app: "telegram", at: 20), id: "n3")
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "telegram", chat: "Family")]?.messages.count, 2)
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "telegram", chat: "Jan")]?.messages.count, 1)
        inbox.add(notice("Family", "ok", app: "telegram", sender: "Jan", at: 30), id: "n4")
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "telegram", chat: "Family")]?.messages.count, 3)
    }

    func testNothingToShowIsNoMessage() {
        XCTAssertTrue(ChatFormat.isBlank(" \u{200B}\u{200E}\n"))
        XCTAssertFalse(ChatFormat.isBlank("🙏"))
        XCTAssertNil(ChatCapture.notice(notification("net.whatsapp.WhatsApp", title: "Jaap", body: "\u{200B}")))
        let chat = ChatServiceData.Chat(id: "!r", app: "whatsapp", title: "Kerk", isGroup: true, unread: 0, last: nil)
        let json: [String: Any] = ["items": [
            ["id": "$1", "timestamp": "2026-10-18T21:20:00Z", "type": "TEXT", "text": "\u{200B}", "senderName": "Jaap"],
            ["id": "$2", "timestamp": "2026-10-18T21:21:00Z", "type": "TEXT", "text": "Amen", "senderName": "Jaap"],
        ]]
        XCTAssertEqual(ChatServiceData.messages(json, chat: chat).map(\.text), ["Amen"])

        var inbox = ChatInbox()
        inbox.threads["x"] = InboxThread(id: "x", app: "whatsapp", name: "Kerk", messages: [
            InboxMessage(id: "1", sender: "Jaap", text: "", date: now), InboxMessage(id: "2", sender: "Jaap", text: "Amen", date: now)])
        inbox.trim(now: now)
        XCTAssertEqual(inbox.threads["x"]?.messages.map(\.text), ["Amen"], "kept from before: it goes")
    }

    /// A poll through the chat helper is every app's poll: who chose what, you first, and whether you may vote.
    func testAHelpersPollIsEveryAppsPoll() {
        var chat = ChatServiceData.Chat(id: "!p", app: "whatsapp", title: "Team", isGroup: true, unread: 0, last: nil)
        chat.me = "@me:nook.local"
        chat.people = ["@whatsapp_eva:nook.local": "Eva", "@whatsapp_bob:nook.local": "Bob"]
        let json: [String: Any] = ["items": [
            ["id": "$poll", "timestamp": "2026-10-18T21:20:00Z", "type": "POLL", "text": "Lunch?", "senderName": "Eva",
             "poll": ["question": "Lunch?", "multiple": false, "options": [
                ["id": "a", "text": "Pizza", "voters": ["@whatsapp_eva:nook.local", "@me:nook.local", "@whatsapp_bob:nook.local"]],
                ["id": "b", "text": "Sushi", "voters": [String]()],
             ]]],
        ]]
        let message = ChatServiceData.messages(json, chat: chat).first
        XCTAssertEqual(message?.text, "Lunch?")
        XCTAssertEqual(message?.poll?.options.map(\.votes), [3, 0])
        XCTAssertEqual(message?.poll?.chosen, ["Pizza"])
        XCTAssertEqual(message?.poll?.options.first?.voters, [tr("chat.poll.you"), "Bob", "Eva"])
        XCTAssertNil(ChatServiceData.poll(["type": "TEXT", "text": "hi"], chat: chat))
        let listed = ChatServiceData.chats(["items": [["id": "!p", "network": "whatsapp", "accountID": "local-whatsapp", "title": "Team",
                                                       "type": "group", "canVote": true]]])
        XCTAssertEqual(listed.first?.canVote, true)
    }

    func testAMessagesAddressesCanBeCopiedOneByOne() {
        let text = "Mail jan@example.nl or info@x.org, see www.example.com/a and [docs](https://d.io/p)\n`https://code.example`"
        XCTAssertEqual(ChatFormat.addresses(text), [
            ChatFormat.Address(kind: .email, text: "jan@example.nl"),
            ChatFormat.Address(kind: .email, text: "info@x.org"),
            ChatFormat.Address(kind: .link, text: "www.example.com/a"),
            ChatFormat.Address(kind: .link, text: "https://d.io/p"),
        ], "each as written, a mail address without mailto:, nothing from code")
        XCTAssertEqual(ChatFormat.addresses("https://a.com and https://a.com again").count, 1, "each once")
        XCTAssertEqual(ChatFormat.addresses("no address here"), [])
    }

    func testLinksInAMessageShowWhatTheyLeadTo() {
        XCTAssertEqual(ChatFormat.firstLink("look at https://example.com/a, nice!"), URL(string: "https://example.com/a"),
                       "the sentence's comma is no part of the address")
        XCTAssertEqual(ChatFormat.firstLink("[here](https://x.com/p) and https://y.com"), URL(string: "https://x.com/p"))
        XCTAssertNil(ChatFormat.firstLink("`https://code.example`"), "an address in code is code, not a link")
        XCTAssertNil(ChatFormat.firstLink("no link at all"))
        XCTAssertEqual(ChatFormat.linkKind(URL(string: "https://a.com/cat.GIF")!), .image)
        XCTAssertEqual(ChatFormat.linkKind(URL(string: "https://a.com/clip.mp4?x=1")!), .video)
        XCTAssertEqual(ChatFormat.linkKind(URL(string: "https://a.com/song.mp3")!), .audio)
        XCTAssertEqual(ChatFormat.linkKind(URL(string: "https://a.com/news")!), .page)
        XCTAssertTrue(ChatFormat.isVideoPage(URL(string: "https://youtu.be/abc")!))
        XCTAssertTrue(ChatFormat.isVideoPage(URL(string: "https://www.instagram.com/reel/DevP29EPzQg/")!))
        XCTAssertFalse(ChatFormat.isVideoPage(URL(string: "https://www.instagram.com/p/C1/")!))
    }

    @MainActor
    func testMessagesDeletedForMeStayGone() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hidden-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ChatHiddenMessages(file: file)
        store.hide("m2", in: "instagram|anna")
        let messages = ["m1", "m2", "m3"]
        XCTAssertEqual(store.visible(messages, in: "instagram|anna") { $0 }, ["m1", "m3"])
        XCTAssertEqual(store.visible(messages, in: "telegram|jan") { $0 }, messages, "only that chat")
        XCTAssertEqual(ChatHiddenMessages(file: file).ids(in: "instagram|anna"), ["m2"], "a restart does not bring it back")
    }

    @MainActor
    func testChatsPinnedInNookStayPinnedForEveryApp() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let pins = ChatPins(file: file)
        // Apps that let no other app pin a chat are pinned in Nook all the same.
        for chat in ["messages|Anna", "mail|jan@example.com", "slack|general", "teams|Team"] { pins.setPinned(true, chat: chat) }
        pins.toggle("slack|general")
        XCTAssertTrue(pins.isPinned("messages|Anna"))
        XCTAssertFalse(pins.isPinned("slack|general"), "toggling again lets it go")
        XCTAssertFalse(pins.isPinned("telegram|Jan"), "only the chats you pinned")
        XCTAssertEqual(ChatPins(file: file).pinned, ["messages|Anna", "mail|jan@example.com", "teams|Team"],
                       "a restart keeps them")
    }

    func testChatMovedBeforeItsMessageIsReadAgain() {
        let moved = Date(timeIntervalSince1970: 1_000)
        let chat = ChatServiceData.Chat(id: "!i", app: "instagram", title: "Anna", isGroup: false, unread: 1, last: moved)
        let older = InboxMessage(id: "1", text: "hi", date: moved.addingTimeInterval(-30))
        XCTAssertTrue(ChatServiceData.isBehind([older], chat: chat), "the list moved on: the newest message is still coming")
        let newest = InboxMessage(id: "2", text: "there", date: moved.addingTimeInterval(-0.4))
        XCTAssertFalse(ChatServiceData.isBehind([older, newest], chat: chat), "within the rounding of the two times")
        XCTAssertFalse(ChatServiceData.isBehind([], chat: chat), "nothing read is no message behind")
        var undated = chat
        undated.last = nil
        XCTAssertFalse(ChatServiceData.isBehind([older], chat: undated))
    }

    /// A read that brings a known message without its file (a chat list's preview) keeps the picture Nook fetched,
    /// in every app: before, the bubble fell back to a waiting tile and then to a "Photo" file row.
    func testAReadWithoutTheFileKeepsTheFetchedPicture() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString).png")
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = "https://eu-api.asm.skype.com/v1/objects/0-x/views/imgo"
        func photo(_ path: String?) -> InboxMessage {
            InboxMessage(id: "t1", sender: "Aron", text: "The verdict", date: now,
                         media: ChatMedia(kind: .photo, name: "image.png", path: path, source: source))
        }
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "teams", name: "Dev", messages: [photo(file.path)], unread: nil))
        inbox.merge(BridgedChat(app: "teams", name: "Dev", messages: [photo(nil)], unread: nil, listed: true))
        let key = ChatInbox.key(app: "teams", chat: "Dev")
        XCTAssertEqual(inbox.threads[key]?.messages.first?.media?.path, file.path)

        // A file that went (macOS cleared the caches) is not kept: the bridge fetches it again.
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(ChatInbox.media(photo(nil).media, keeping: photo(file.path).media)?.path)
        // Another kind of file is another file.
        try Data([1]).write(to: file)
        let video = ChatMedia(kind: .video, name: "clip.mp4")
        XCTAssertNil(ChatInbox.media(video, keeping: photo(file.path).media)?.path)
    }

    func testMessagesGoToTheirChat() {
        var inbox = ChatInbox()
        XCTAssertTrue(inbox.add(notice("Anna", "one"), id: "1"))
        XCTAssertTrue(inbox.add(notice("anna", "two", at: 10), id: "2"), "the same chat, written differently")
        XCTAssertTrue(inbox.add(notice("Anna", "three", app: "signal", at: 20), id: "3"), "another app is another chat")
        XCTAssertEqual(inbox.threads.count, 2)
        let telegram = inbox.threads[ChatInbox.key(app: "telegram", chat: "Anna")]
        XCTAssertEqual(telegram?.messages.map(\.text), ["one", "two"])
        XCTAssertEqual(telegram?.unread, 2)
        XCTAssertEqual(inbox.sorted.first?.app, "signal", "newest first")
        XCTAssertEqual(inbox.totalUnread, 3)
    }

    func testFreshChatsAreTheOnesSomeoneJustWroteIn() {
        var before = ChatInbox()
        before.add(notice("Anna", "old", at: -3600), id: "1")
        before.add(notice("Ben", "seen", at: 0), id: "2")
        var after = before
        after.add(notice("Anna", "new", at: 20), id: "3")
        after.add(notice("Cas", "hello", at: 10), id: "4")
        after.add(notice("Dirk", "long ago", at: -7200), id: "5")
        let since = now.addingTimeInterval(-600)
        XCTAssertEqual(ChatInbox.fresh(before: before, after: after, since: since),
                       [ChatInbox.key(app: "telegram", chat: "Cas"), ChatInbox.key(app: "telegram", chat: "Anna")],
                       "oldest first; Ben had nothing new and Dirk's message is too old to be news")
        XCTAssertEqual(ChatInbox.fresh(before: after, after: after, since: since), [])
    }

    func testOnlyChatsWhoseMessagesChangedCanBringSomethingNew() {
        var before = ChatInbox()
        before.add(notice("Anna", "hi", at: 0), id: "1")
        before.add(notice("Ben", "yo", at: 5), id: "2")
        var after = before
        // Anna's message changes in place (edited: no new id), Ben's chat stays the very same, and Cas writes.
        after.threads[ChatInbox.key(app: "telegram", chat: "Anna")]?.messages[0].text = "hi!"
        after.add(notice("Cas", "hello", at: 10), id: "3")
        XCTAssertEqual(ChatInbox.added(before: before, after: after, apps: ["telegram"]), [now.addingTimeInterval(10)])
        XCTAssertEqual(ChatInbox.fresh(before: before, after: after, since: now.addingTimeInterval(-600)),
                       [ChatInbox.key(app: "telegram", chat: "Cas")])
        // Messages equal to the ones before, held in another array, are no news either.
        var rebuilt = before
        let anna = ChatInbox.key(app: "telegram", chat: "Anna")
        rebuilt.threads[anna]?.messages = Array(before.threads[anna]?.messages ?? [])
        XCTAssertEqual(ChatInbox.added(before: before, after: rebuilt, apps: ["telegram"]), [])
        XCTAssertEqual(ChatInbox.fresh(before: before, after: rebuilt, since: now.addingTimeInterval(-600)), [])
    }

    func testTheSameNotificationTwiceIsOneMessage() {
        var inbox = ChatInbox()
        XCTAssertTrue(inbox.add(notice("Anna", "hi"), id: "1"))
        XCTAssertFalse(inbox.add(notice("Anna", "hi", at: 5), id: "2"))
        XCTAssertFalse(inbox.add(notice("Anna", "other", at: 6), id: "1"))
        XCTAssertTrue(inbox.add(notice("Anna", "hi", at: 300), id: "3"), "said again later")
        XCTAssertEqual(inbox.threads.first?.value.messages.count, 2)
    }

    func testALateNotificationGoesInItsPlace() {
        var inbox = ChatInbox()
        inbox.add(notice("Anna", "second", at: 10), id: "2")
        inbox.add(notice("Anna", "first", at: 0), id: "1")
        XCTAssertEqual(inbox.threads.first?.value.messages.map(\.text), ["first", "second"])
    }

    func testANotificationChatKeepsItsWholeHistory() {
        // Notifications are all there is of such a chat: nothing is dropped, so it scrolls back to its first one.
        var inbox = ChatInbox()
        for index in 0..<(ChatInbox.keep + 5) { inbox.add(notice("Anna", "m\(index)", at: Double(index)), id: "\(index)") }
        let messages = inbox.threads.first!.value.messages
        XCTAssertEqual(messages.count, ChatInbox.keep + 5)
        XCTAssertEqual(messages.first?.text, "m0")
    }

    func testABridgedChatKeepsTheNewestAndGrowsWhenScrolledBack() {
        // Its app keeps the rest: the newest stay, and what you scrolled back to stays too.
        var inbox = ChatInbox()
        let all = (0..<(ChatInbox.keep + 5)).map { message("\($0)", "m\($0)", at: Double($0)) }
        inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: Array(all.suffix(ChatInbox.keep)), unread: nil))
        let key = ChatInbox.key(app: "slack", chat: "Anna")
        XCTAssertEqual(inbox.threads[key]?.messages.count, ChatInbox.keep)
        inbox.grow(key, by: 5)
        inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: Array(all.prefix(5)), unread: nil))
        XCTAssertEqual(inbox.threads[key]?.messages.count, ChatInbox.keep + 5)
        XCTAssertEqual(inbox.threads[key]?.messages.first?.text, "m0")
    }

    func testReadAndRemove() {
        var inbox = ChatInbox()
        inbox.add(notice("Anna", "hi"), id: "1")
        inbox.add(notice("Jan", "yo"), id: "2")
        let anna = ChatInbox.key(app: "telegram", chat: "Anna")
        inbox.markRead(anna)
        XCTAssertEqual(inbox.threads[anna]?.unread, 0)
        XCTAssertEqual(inbox.totalUnread, 1)
        inbox.markAllRead()
        XCTAssertEqual(inbox.totalUnread, 0)
        inbox.remove(anna)
        XCTAssertNil(inbox.threads[anna])
    }

    func testOldChatsAreDropped() {
        var inbox = ChatInbox()
        inbox.add(notice("Anna", "hi"), id: "1")
        inbox.trim(now: now.addingTimeInterval(ChatInbox.maxAge + 1))
        XCTAssertTrue(inbox.threads.isEmpty)
    }

    func testGroupsAndApps() {
        var inbox = ChatInbox()
        inbox.add(notice("Family", "dinner?", sender: "Jan"), id: "1")
        inbox.add(notice("Anna", "hi", app: "signal"), id: "2")
        inbox.add(notice("Jan", "yo", app: "signal"), id: "3")
        XCTAssertTrue(inbox.threads[ChatInbox.key(app: "telegram", chat: "Family")]!.isGroup)
        XCTAssertFalse(inbox.threads[ChatInbox.key(app: "signal", chat: "Anna")]!.isGroup)
        XCTAssertEqual(inbox.apps, ["signal", "telegram"])
    }

    func testSurvivesARelaunch() throws {
        var inbox = ChatInbox()
        inbox.add(notice("Anna", "hi"), id: "1")
        inbox.lastRecord = 9
        let decoded = try JSONDecoder().decode(ChatInbox.self, from: JSONEncoder().encode(inbox))
        XCTAssertEqual(decoded, inbox)
    }

    func testAnInboxFromBeforeBridgesStillLoads() throws {
        let json = #"{"threads":{"telegram|anna":{"id":"telegram|anna","app":"telegram","name":"Anna","unread":1,"#
            + #""messages":[{"id":"1","sender":"","text":"hi","date":800000000}]}},"lastRecord":3}"#
        let inbox = try JSONDecoder().decode(ChatInbox.self, from: Data(json.utf8))
        XCTAssertEqual(inbox.threads["telegram|anna"]?.messages.first?.isMine, false)
        XCTAssertNil(inbox.removed)
    }

    // MARK: Bridges

    private func message(_ id: String, _ text: String, at offset: TimeInterval = 0, mine: Bool = false,
                         sender: String = "") -> InboxMessage {
        InboxMessage(id: id, sender: sender, text: text, date: now.addingTimeInterval(offset), fromMe: mine)
    }

    func testABridgeBringsHistoryAsRead() {
        var inbox = ChatInbox()
        XCTAssertTrue(inbox.merge(BridgedChat(app: "slack", name: "Anna",
                                              messages: [message("a", "hi"), message("b", "hey", at: 10, mine: true)], unread: nil)))
        let thread = inbox.threads[ChatInbox.key(app: "slack", chat: "Anna")]
        XCTAssertEqual(thread?.messages.map(\.text), ["hi", "hey"])
        XCTAssertEqual(thread?.unread, 0, "the history on the first look was read in the app already")
        XCTAssertEqual(thread?.messages.last?.isMine, true)
        XCTAssertFalse(thread?.isGroup ?? true, "your own messages carry no sender")
    }

    func testNewMessagesFromOthersCountAsUnread() {
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [message("a", "hi")], unread: nil))
        inbox.merge(BridgedChat(app: "slack", name: "Anna",
                                messages: [message("a", "hi"), message("b", "mine", at: 5, mine: true), message("c", "new", at: 10)],
                                unread: nil))
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "slack", chat: "Anna")]?.unread, 1)
        XCTAssertFalse(inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [message("c", "new", at: 10)], unread: nil)),
                       "nothing new")
    }

    func testABridgeAndANotificationAreOneMessage() {
        var inbox = ChatInbox()
        inbox.add(notice("Anna", "hi", app: "messages"), id: "n1")
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: [message("imessage-9", "hi", at: 2)], unread: 1))
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "messages", chat: "Anna")]?.messages.count, 1)
        XCTAssertFalse(inbox.add(notice("Anna", "hi", app: "messages", at: 3), id: "n2"))
        // The same words from you are another message.
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: [message("imessage-10", "hi", at: 4, mine: true)], unread: 1))
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "messages", chat: "Anna")]?.messages.count, 2)
    }

    func testTheAppsUnreadCountWinsOnlyWhenItChanges() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "messages", chat: "Anna")
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: [message("1", "hi")], unread: 2))
        XCTAssertEqual(inbox.threads[key]?.unread, 2)
        inbox.markRead(key, at: now.addingTimeInterval(1))
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: [], unread: 2))
        XCTAssertEqual(inbox.threads[key]?.unread, 0, "read in Nook stays read")
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: [message("2", "again", at: 5)], unread: 3))
        XCTAssertEqual(inbox.threads[key]?.unread, 1, "only what came in after reading it in Nook is new")
        XCTAssertFalse(inbox.merge(BridgedChat(app: "messages", name: "Jan", messages: [], unread: 4)),
                       "a count alone does not make a chat")
    }

    func testReadInNookSurvivesARestart() throws {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Anna")
        inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [message("1", "hi"), message("2", "you there?", at: 2)],
                                unread: 2))
        inbox.markRead(key, at: now.addingTimeInterval(3))
        XCTAssertEqual(inbox.threads[key]?.readState, .readInNook, "Telegram itself still counts it as unread")

        // Saved and loaded again, as at the next launch, after which the app sends its unchanged count once more.
        var loaded = try JSONDecoder().decode(ChatInbox.self, from: JSONEncoder().encode(inbox))
        loaded.merge(BridgedChat(app: "telegram", name: "Anna", messages: [message("1", "hi"), message("2", "you there?", at: 2)],
                                 unread: 2))
        XCTAssertEqual(loaded.threads[key]?.unread, 0, "read in Nook stays read after a restart")
        XCTAssertEqual(loaded.threads[key]?.readState, .readInNook)

        // Read on the phone: the app's count drops, and the chat is read everywhere.
        loaded.merge(BridgedChat(app: "telegram", name: "Anna", messages: [], unread: 0))
        XCTAssertEqual(loaded.threads[key]?.readState, .read)
    }

    /// You wrote in a chat, so what came before it is read, in every app: an app that counts from an old read mark (a chat
    /// you never read there) does not make the whole chat unread once your message moves it.
    func testYourOwnMessageReadsWhatCameBefore() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let old = (0..<3).map { InboxMessage(id: "m\($0)", text: "old \($0)", date: start.addingTimeInterval(Double($0))) }
        let mine = InboxMessage(id: "mine", text: "hi", date: start.addingTimeInterval(1000), fromMe: true)
        let later = InboxMessage(id: "later", text: "new", date: start.addingTimeInterval(2000))

        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "teams", name: "Old chat", messages: old, unread: 0))
        let key = ChatInbox.key(app: "teams", chat: "Old chat")
        inbox.merge(BridgedChat(app: "teams", name: "Old chat", messages: old + [mine], unread: 3))
        XCTAssertEqual(inbox.threads[key]?.unread, 0, "the app's count from its old read mark is no news")
        inbox.merge(BridgedChat(app: "teams", name: "Old chat", messages: old + [mine, later], unread: 4))
        XCTAssertEqual(inbox.threads[key]?.unread, 1, "only what came after your message is new")

        // A clock a little behind yours: an answer dated just before your message is still new.
        var behind = ChatInbox()
        behind.merge(BridgedChat(app: "teams", name: "Clock", messages: old, unread: 0))
        let clock = ChatInbox.key(app: "teams", chat: "Clock")
        let reply = InboxMessage(id: "reply", text: "ok", date: start.addingTimeInterval(990))
        behind.merge(BridgedChat(app: "teams", name: "Clock", messages: old + [reply, mine], unread: 1))
        XCTAssertEqual(behind.threads[clock]?.unread, 1)

        // An app that gives no count: what Nook missed before your message is no news either.
        var counted = ChatInbox()
        counted.merge(BridgedChat(app: "messages", name: "Quiet", messages: [old[0]], unread: nil))
        let quiet = ChatInbox.key(app: "messages", chat: "Quiet")
        counted.merge(BridgedChat(app: "messages", name: "Quiet", messages: old + [mine], unread: nil))
        XCTAssertEqual(counted.threads[quiet]?.unread, 0)
        counted.merge(BridgedChat(app: "messages", name: "Quiet", messages: [later], unread: nil))
        XCTAssertEqual(counted.threads[quiet]?.unread, 1)

        // Marked unread by hand: it stays so, also after your own message.
        var marked = ChatInbox()
        marked.merge(BridgedChat(app: "teams", name: "Marked", messages: old + [mine], unread: 0))
        let hand = ChatInbox.key(app: "teams", chat: "Marked")
        marked.markUnread(hand)
        marked.merge(BridgedChat(app: "teams", name: "Marked", messages: old + [mine], unread: 0))
        XCTAssertEqual(marked.threads[hand]?.unread, 1)
    }

    /// Two people with one name are two rows and two addressees, in every app; the marks stay the same across reads.
    func testChatsOfOneNameAreToldApart() {
        let chats = [ChatNames.Chat(id: "a", app: "teams", name: "Jan"), ChatNames.Chat(id: "b", app: "teams", name: "jan"),
                     ChatNames.Chat(id: "c", app: "teams", name: "Lisa"), ChatNames.Chat(id: "d", app: "slack", name: "Jan"),
                     ChatNames.Chat(id: "e", app: "teams", name: "")]
        let names = ChatNames.unique(chats)
        XCTAssertNotEqual(ChatInbox.key(app: "teams", chat: names["a"]!), ChatInbox.key(app: "teams", chat: names["b"]!))
        XCTAssertEqual(ChatNames.unmarked(names["a"]!), "Jan")
        XCTAssertEqual(names["c"], "Lisa", "a name of its own stays as it is")
        XCTAssertEqual(names["d"], "Jan", "another app's chat is no clash")
        XCTAssertNil(names["e"], "a chat without a name yet is left alone")
        XCTAssertEqual(ChatNames.unique(chats.reversed()), names, "the order of a read changes nothing")
        XCTAssertNil(ChatNames.unmarked("Team · Sales"))
        XCTAssertNil(ChatNames.unmarked("Jan"))

        // Two threads with one person keep one row.
        let same = ChatNames.unique([ChatNames.Chat(id: "r1", app: "instagram", name: "Arjan", same: "p"),
                                     ChatNames.Chat(id: "r2", app: "instagram", name: "Arjan", same: "p")])
        XCTAssertEqual(Set(same.values), ["Arjan"])

        // The row that held both goes; a row of the same name from notifications only stays.
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "teams", name: "Jan", messages: [message("1", "mixed")], unread: 0))
        inbox.merge(BridgedChat(app: "teams", name: names["a"]!, messages: [message("2", "mine")], unread: 0))
        inbox.merge(BridgedChat(app: "teams", name: names["b"]!, messages: [message("3", "theirs")], unread: 0))
        XCTAssertNil(inbox.threads[ChatInbox.key(app: "teams", chat: "Jan")])
        XCTAssertEqual(inbox.threads.count, 2)
    }

    /// Instagram's two threads with one person are one chat with one name; two people with one name are not.
    func testHelperToldApartByPerson() {
        func room(_ id: String, _ other: String) -> [String: Any] {
            ["id": id, "accountID": "local-instagram", "network": "instagram", "title": "Arjan", "type": "single",
             "unreadCount": 0, "participants": ["items": [["id": "@me", "fullName": "Me", "isSelf": true],
                                                          ["id": other, "fullName": "Arjan", "isSelf": false]]]]
        }
        let same = ChatServiceData.chats(["items": [room("r1", "@p"), room("r2", "@p")]])
        XCTAssertEqual(same.map(\.title), ["Arjan", "Arjan"])
        let two = ChatServiceData.chats(["items": [room("r1", "@p"), room("r2", "@q")]])
        XCTAssertEqual(two.count, 2)
        XCTAssertNotEqual(two[0].title, two[1].title)
    }

    func testMarkReadInAppReadsItEverywhere() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Anna")
        inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [message("1", "hi")], unread: 1))
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(1))
        inbox.markReadInApp(key, at: now.addingTimeInterval(1))
        XCTAssertEqual(inbox.threads[key]?.readState, .read)
        XCTAssertEqual(inbox.threads[key]?.appUnread, 0)
        inbox.markUnread(key)
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(1), "unread again, in Nook")
        XCTAssertNil(inbox.threads[key]?.readInNook)
    }

    func testMarkedUnreadInTheAppWaitsThereOnceReadInNook() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Anna")
        inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [message("1", "hi")], unread: 1))
        inbox.markReadInApp(key, at: now.addingTimeInterval(1))
        inbox.markUnread(key)
        inbox.markUnreadInApp(key)
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(1))
        XCTAssertEqual(inbox.threads[key]?.appUnread, 1, "the app holds it unread too")
        inbox.markRead(key, at: now.addingTimeInterval(2))
        XCTAssertEqual(inbox.threads[key]?.readState, .readInNook, "opened in Nook: still unread in Telegram")
    }

    func testAChatFromNotificationsWaitsForItsAppOnceReadInNook() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "instagram", chat: "Lisa")
        inbox.add(notice("Lisa", "haha", app: "instagram"), id: "n1")
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(1))
        inbox.markRead(key, at: now.addingTimeInterval(1))
        XCTAssertEqual(inbox.threads[key]?.readState, .readInNook, "Instagram does not know yet")
        inbox.add(notice("Lisa", "again", app: "instagram", at: 10), id: "n2")
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(1))
        inbox.markReadInApp(key, at: now.addingTimeInterval(11))
        XCTAssertEqual(inbox.threads[key]?.readState, .read)
    }

    func testReadStates() {
        let newest = now
        XCTAssertEqual(ChatReadState.of(unread: 2, appUnread: 2, newestIncoming: newest, readInNook: nil, readInApp: nil), .unread(2))
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: 2, newestIncoming: newest, readInNook: newest, readInApp: nil),
                       .readInNook)
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: 0, newestIncoming: newest, readInNook: newest, readInApp: nil), .read,
                       "the app counts nothing unread: read there too")
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: nil, newestIncoming: newest, readInNook: nil, readInApp: nil), .read,
                       "history from before Nook looked counts as read")
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: nil, newestIncoming: newest, readInNook: newest, readInApp: nil),
                       .readInNook)
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: 3, newestIncoming: newest, readInNook: newest, readInApp: newest),
                       .read, "passed on from Nook, before the app's own count caught up")
        XCTAssertEqual(ChatReadState.of(unread: 0, appUnread: nil, newestIncoming: nil, readInNook: nil, readInApp: nil), .read)
    }

    func testOldReadMarksAreForgotten() {
        let marks = ["old": now.addingTimeInterval(-ChatReadMarks.maxAge - 1), "fresh": now.addingTimeInterval(-60)]
        XCTAssertEqual(Array(ChatReadMarks.pruned(marks, now: now).keys), ["fresh"])
    }

    func testARemovedChatComesBackOnlyWithNewMessages() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "slack", chat: "Anna")
        inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [message("a", "hi")], unread: nil))
        inbox.remove(key, at: now.addingTimeInterval(5))
        XCTAssertFalse(inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [message("a", "hi")], unread: nil)))
        XCTAssertTrue(inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [message("b", "later", at: 10)], unread: nil)))
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.text), ["later"])
    }

    func testAChatItsAppSaysIsGoneLeavesAndComesBackOnlyWithNewMessages() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "whatsapp", id: "group@g.us")
        inbox.merge(BridgedChat(app: "whatsapp", name: "Club", messages: [message("a", "hi")], unread: nil, listed: true, chatID: "group@g.us"))
        XCTAssertNotNil(inbox.threads[key])
        XCTAssertTrue(inbox.merge(BridgedChat(app: "whatsapp", name: "", messages: [], unread: nil, chatID: "group@g.us", gone: true), now: now),
                      "a group you left leaves Nook")
        XCTAssertNil(inbox.threads[key])
        XCTAssertFalse(inbox.merge(BridgedChat(app: "whatsapp", name: "", messages: [], unread: nil, chatID: "group@g.us", gone: true), now: now),
                       "said twice: nothing left to remove")
        XCTAssertFalse(inbox.merge(BridgedChat(app: "whatsapp", name: "Club", messages: [message("a", "hi")], unread: nil, listed: true,
                                               chatID: "group@g.us"), now: now),
                       "the phone still listing it, with what it had, does not bring it back")
        XCTAssertTrue(inbox.merge(BridgedChat(app: "whatsapp", name: "Club", messages: [message("b", "back", at: 60)], unread: nil,
                                              chatID: "group@g.us"), now: now.addingTimeInterval(60)),
                      "added again, a newer message brings it back")
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.text), ["back"])
    }

    /// A notification that came before the bridge read the chat, of a message edited since: the app's edited copy
    /// replaces it, also when the notification names the person shorter. Not someone else's message of that moment.
    func testAnEditedMessageReplacesTheNotificationsCopyOfItsOldWords() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "teams", chat: "Dev")
        XCTAssertTrue(inbox.add(ChatNotice(app: "teams", chat: "Dev", sender: "Aron", text: "geen error", date: now), id: "n1"))
        XCTAssertTrue(inbox.add(ChatNotice(app: "teams", chat: "Dev", sender: "Rutger", text: "klopt", date: now), id: "n2"))
        var edited = message("teams-1", "geen errors", sender: "Aron Zwaan | Bettr Health")
        edited.edited = true
        inbox.merge(BridgedChat(app: "teams", name: "Dev", messages: [edited], unread: nil), now: now)
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.id).sorted(), ["n2", "teams-1"])

        // Without an edit, the same words: in a chat known by its id the app's copy came in beside it, and replaces it.
        let byID = ChatInbox.key(app: "teams", id: "19:dev")
        var known = InboxThread(id: byID, app: "teams", name: "Dev 2")
        known.messages = [InboxMessage(id: "n3", sender: "Aron", text: "hoi", date: now)]
        inbox.threads[byID] = known
        inbox.merge(BridgedChat(app: "teams", name: "Dev 2", messages: [message("teams-2", "hoi", at: 2, sender: "Aron Zwaan")],
                                unread: nil, chatID: "19:dev"), now: now)
        XCTAssertEqual(inbox.threads[byID]?.messages.map(\.id), ["teams-2"])
    }

    func testAGoneChatKeepsOutTheLeaveNoticeThatCameWithIt() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Club")
        inbox.merge(BridgedChat(app: "telegram", name: "Club", messages: [message("a", "hi")], unread: nil), now: now)
        // Telegram's "You left" can be dated a moment after Nook removed the chat.
        let left = message("b", "You left", at: 30)
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Club", messages: [left], unread: nil, gone: true), now: now))
        XCTAssertNil(inbox.threads[key])
        XCTAssertFalse(inbox.merge(BridgedChat(app: "telegram", name: "Club", messages: [left], unread: nil), now: now))
        XCTAssertNil(inbox.threads[key])
    }

    func testAListedChatShowsWithoutMessages() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "teams", chat: "Launch")
        XCTAssertTrue(inbox.merge(BridgedChat(app: "teams", name: "Launch", messages: [], unread: 0, listed: true), now: now),
                      "a chat its app lists is yours, whether anyone wrote in it or not")
        XCTAssertEqual(inbox.threads[key]?.listed, now)
        XCTAssertFalse(inbox.merge(BridgedChat(app: "teams", name: "Launch", messages: [], unread: 0, listed: true),
                                   now: now.addingTimeInterval(60)), "listed again a minute later: nothing to save")
        inbox.trim(now: now.addingTimeInterval(ChatInbox.maxAge / 2))
        XCTAssertNotNil(inbox.threads[key], "a listed chat stays while its app lists it")
        inbox.trim(now: now.addingTimeInterval(ChatInbox.maxAge + 1))
        XCTAssertNil(inbox.threads[key], "no longer listed: it goes like any quiet chat")

        inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [], unread: 0, listed: true), now: now)
        inbox.remove(ChatInbox.key(app: "teams", chat: "Anna"), at: now)
        XCTAssertFalse(inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [], unread: 0, listed: true), now: now),
                       "a chat you removed does not come back empty")
    }

    func testAListedChatsPreviewIsCompletedByItsHistory() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "teams", chat: "Anna")
        inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [message("teams-1", "See you at")], unread: nil, listed: true))
        inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [message("teams-1", "See you at ten")], unread: nil, listed: true))
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.text), ["See you at ten"])
    }

    func testARemovedChatDoesNotComeBackFromOldNotifications() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Anna")
        inbox.add(notice("Anna", "hi"), id: "n1")
        inbox.remove(key, at: now.addingTimeInterval(5))
        // Looking back again reads the same notification once more.
        XCTAssertFalse(inbox.add(notice("Anna", "hi"), id: "n1"))
        XCTAssertNil(inbox.threads[key])
        XCTAssertTrue(inbox.add(notice("Anna", "later", at: 10), id: "n2"))
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.text), ["later"])
    }

    func testSlackAndTeamsNotificationsFromTheirMacApps() {
        let slack = ChatCapture.notice(notification("com.tinyspeck.slackmacgap", title: "New message in #github-updates",
                                                    body: "GitHub: [acme/app] Workflow triggered by <https://github.com/ada|ada>"))
        XCTAssertEqual(slack?.app, "slack")
        XCTAssertEqual(slack?.chat, "#github-updates", "the channel, not Slack's sentence around it")
        XCTAssertEqual(slack?.sender, "GitHub")
        XCTAssertEqual(slack?.text, "[acme/app] Workflow triggered by ada", "Slack's link markup as its label")
        let direct = ChatCapture.notice(notification("com.tinyspeck.slackmacgap", title: "New message from Anna", body: "Note: lunch?"))
        XCTAssertEqual(direct?.chat, "Anna")
        XCTAssertEqual(direct?.sender, "", "a direct message has no sender of its own")
        XCTAssertEqual(direct?.text, "Note: lunch?")
        let teams = ChatCapture.notice(notification("com.microsoft.teams2", title: "Mindlinq Business & Dev",
                                                    body: "Aron: Ter info"))
        XCTAssertEqual(teams?.app, "teams")
        XCTAssertEqual(teams?.chat, "Mindlinq Business & Dev")
        XCTAssertEqual(teams?.sender, "Aron")
        XCTAssertEqual(teams?.text, "Ter info")
    }

    func testTeamsOnItsNewerWebAddresses() {
        XCTAssertEqual(MessagingApps.app(mentionedIn: ["teams.cloud.microsoft", "Anna", "hoi"])?.id, "teams")
        XCTAssertEqual(MessagingApps.app(mentionedIn: ["teams.live.com", "Anna", "hoi"])?.id, "teams")
    }

    // MARK: Markup

    func testChatMarkup() {
        typealias Span = ChatFormat.Span
        XCTAssertEqual(ChatFormat.spans("a *bold* and _soft_ ~gone~ `x = 1`"), [
            Span(text: "a "), Span(text: "bold", bold: true), Span(text: " and "), Span(text: "soft", italic: true),
            Span(text: " "), Span(text: "gone", strike: true), Span(text: " "), Span(text: "x = 1", code: true)
        ])
        XCTAssertEqual(ChatFormat.spans("**strong** __em__"), [Span(text: "strong", bold: true), Span(text: " "), Span(text: "em", italic: true)])
        XCTAssertEqual(ChatFormat.spans("5 * 3 * 2"), [Span(text: "5 * 3 * 2")], "a marker needs a word right inside it")
        XCTAssertEqual(ChatFormat.spans("file_name_here"), [Span(text: "file_name_here")], "never inside a word")
        XCTAssertEqual(ChatFormat.spans("see https://x.com/_a_b_ now"), [Span(text: "see https://x.com/_a_b_ now")],
                       "a web address stays whole")
        XCTAssertEqual(ChatFormat.spans("*_both_*"), [Span(text: "both", bold: true, italic: true)])
        XCTAssertEqual(ChatFormat.spans("*open"), [Span(text: "*open")], "an unclosed marker stays")
        // A shared reel comes in as a Markdown link whose label is the address: it shows short, and still opens.
        let reel = "https://www.instagram.com/reel/DevP29EPzQg/?id=401249_7643&is_sponsored=false"
        XCTAssertEqual(ChatFormat.spans("[https://www.instagram.com/reel/DevP29EPzQg](\(reel))"),
                       [Span(text: "instagram.com/reel/DevP29EPzQg", link: URL(string: reel))])
        XCTAssertEqual(ChatFormat.spans("look [here](https://x.com/a) now"),
                       [Span(text: "look "), Span(text: "here", link: URL(string: "https://x.com/a")), Span(text: " now")])
        XCTAssertEqual(ChatFormat.spans("[not](a link)"), [Span(text: "[not](a link)")], "only a web address is a target")
        XCTAssertEqual(ChatFormat.plain("[https://www.instagram.com/p/C1/](https://www.instagram.com/p/C1/)"),
                       "instagram.com/p/C1", "a chat's line shows the short link, not the markup")
    }

    func testChatBlocks() {
        let text = "Release notes:\n• faster sync\n- fewer crashes\n2. done\n> quoted line\n> and more\n```\nlet x = 1\n```\nThanks"
        XCTAssertEqual(ChatFormat.blocks(text), [
            .paragraph([.init(text: "Release notes:")]),
            .item("•", [.init(text: "faster sync")]),
            .item("•", [.init(text: "fewer crashes")]),
            .item("2.", [.init(text: "done")]),
            .quote([.init(text: "quoted line\nand more")]),
            .code("let x = 1"),
            .paragraph([.init(text: "Thanks")])
        ])
        XCTAssertEqual(ChatFormat.blocks("```inline code``` after"), [.code("inline code"), .paragraph([.init(text: "after")])])
        XCTAssertEqual(ChatFormat.plain("*Hi* _there_\n• one"), "Hi there\n• one")
        XCTAssertEqual(InboxMessage(id: "a", text: "*Done*", date: now).summary, "Done", "a list line shows no markup")
    }

    func testSlackAppMessagesShowTheirAttachments() {
        let conversation = SlackData.Conversation(id: "D1", user: "U1", name: "", isGroup: false, updated: 0)
        let history: [String: Any] = ["messages": [["ts": "1700000001.000100", "bot_id": "B1", "text": "", "attachments": [
            ["pretext": "New push to <https://github.com/acme/app|acme/app>", "title": "main", "text": "Fix the build"],
            ["fallback": "Workflow passed"]
        ]]]]
        let messages = SlackData.messages(history, conversation: conversation, users: [:], me: "U2")
        XCTAssertEqual(messages.first?.text, "New push to acme/app\nmain\nFix the build\n\nWorkflow passed")
    }

    // MARK: Polls

    func testVotingOnAPoll() {
        let one = ChatPoll(question: "Lunch?", options: [.init(text: "Pizza", votes: 2), .init(text: "Sushi", votes: 1, chosen: true)])
        XCTAssertEqual(one.choice(afterTapping: "Pizza"), ["Pizza"], "one answer: a new one replaces yours")
        XCTAssertEqual(one.choice(afterTapping: "Sushi"), [], "a second click takes it back")
        let moved = one.voting(["Pizza"])
        XCTAssertEqual(moved.options.map(\.votes), [3, 0])
        XCTAssertEqual(moved.chosen, ["Pizza"])
        var many = one
        many.multiple = true
        XCTAssertEqual(many.choice(afterTapping: "Pizza"), ["Sushi", "Pizza"])
        XCTAssertEqual(InboxMessage(id: "p", text: "", date: now, poll: one).summary, "📊 Lunch?")
    }

    func testTelegramPolls() {
        let content: [String: Any] = ["@type": "messagePoll", "poll": [
            "question": ["text": "Where?"], "type": ["@type": "pollTypeRegular", "allow_multiple_answers": true],
            "options": [["text": ["text": "Here"], "voter_count": 3, "is_chosen": true], ["text": "There", "voter_count": 1]]
        ]]
        XCTAssertEqual(TelegramData.poll(content), ChatPoll(question: "Where?", options: [
            .init(text: "Here", votes: 3, chosen: true), .init(text: "There", votes: 1)
        ], multiple: true))
        let chat = TelegramData.Chat(id: -100123, title: "Club", isGroup: true, unread: 0, order: 0)
        let message = TelegramData.message(["@type": "message", "id": 45, "date": 1_700_000_000, "content": content],
                                           chat: chat, users: [:])
        XCTAssertEqual(message?.text, "")
        XCTAssertEqual(message?.poll?.question, "Where?")
        XCTAssertEqual(TelegramData.ids("telegram--100123-45")?.chat, -100123)
        XCTAssertEqual(TelegramData.ids("telegram--100123-45")?.message, 45)
        XCTAssertNil(TelegramData.ids("slack-C1-1"))
    }

    // MARK: Files in chats

    func testWhatAFileIs() {
        XCTAssertEqual(ChatMedia.kind(mimeType: "image/jpeg"), .photo)
        XCTAssertEqual(ChatMedia.kind(mimeType: "image/gif"), .gif)
        XCTAssertEqual(ChatMedia.kind(mimeType: "video/mp4", gif: true), .gif, "a GIF that came as a video is a GIF")
        XCTAssertEqual(ChatMedia.kind(mimeType: "image/webp", sticker: true), .sticker)
        XCTAssertEqual(ChatMedia.kind(mimeType: "audio/ogg", voice: true), .voice)
        XCTAssertEqual(ChatMedia.kind(mimeType: nil, name: "song.mp3"), .audio)
        XCTAssertEqual(ChatMedia.kind(mimeType: nil, name: "IMG_0001.HEIC"), .photo)
        XCTAssertEqual(ChatMedia.kind(mimeType: "application/pdf", name: "plan.pdf"), .file)
        XCTAssertEqual(ChatMedia(kind: .file, name: "plan.pdf").label, "plan.pdf")
        XCTAssertEqual(ChatMedia(kind: .sticker).label, tr("chat.media.sticker"))
    }

    func testAPhotoSentAsADocumentShowsAsAPhoto() {
        XCTAssertEqual(ChatMedia(kind: .file, name: "IMG_2041.JPG").shownKind, .photo)
        XCTAssertTrue(ChatMedia(kind: .file, name: "IMG_2041.JPG").isPictureComing, "a photo sent as a document waits as one")
        XCTAssertTrue(ChatMedia(kind: .gif).isPictureComing)
        XCTAssertFalse(ChatMedia(kind: .file, name: "plan.pdf").isPictureComing)
        XCTAssertFalse(ChatMedia(kind: .photo, outOfReach: true).isPictureComing, "out of reach is never waited for")
        XCTAssertEqual(ChatMedia(kind: .file, path: "/tmp/chat/1/screenshot.png").shownKind, .photo, "no name: by its file")
        XCTAssertEqual(ChatMedia(kind: .file, name: "party.gif").shownKind, .gif)
        XCTAssertEqual(ChatMedia(kind: .file, name: "clip.mov").shownKind, .video)
        XCTAssertEqual(ChatMedia(kind: .file, name: "plan.pdf").shownKind, .file)
        XCTAssertEqual(ChatMedia(kind: .file).shownKind, .file)
        XCTAssertEqual(ChatMedia(kind: .sticker, name: "smile.png").shownKind, .sticker, "only a document is looked at again")
        XCTAssertEqual(ChatMedia(kind: .file, name: "IMG_2041.JPG").label, "IMG_2041.JPG", "it keeps its name")
    }

    func testAFetchedFileStaysInItsFolder() {
        let url = ChatMedia.destination(key: "slack-C1-17.1", name: "../../evil/x.png")
        XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().path, ChatMedia.folder.path)
        XCTAssertFalse(url.lastPathComponent.contains("/"))
    }

    func testAChangedProfilePictureGetsItsOwnFile() {
        let first = ChatMedia.avatarDestination(key: "wa-avatar-31612345678@s.whatsapp.net", source: "pps.whatsapp.net/v/t61/1_n.jpg")
        let again = ChatMedia.avatarDestination(key: "wa-avatar-31612345678@s.whatsapp.net", source: "pps.whatsapp.net/v/t61/1_n.jpg")
        let changed = ChatMedia.avatarDestination(key: "wa-avatar-31612345678@s.whatsapp.net", source: "pps.whatsapp.net/v/t61/2_n.jpg")
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(first.path, changed.path)
        XCTAssertEqual(first.deletingLastPathComponent(), changed.deletingLastPathComponent())
        XCTAssertEqual(ChatMedia.avatarDestination(key: "slack-avatar-U1", source: "x", ext: "../png").pathExtension, "png")
    }

    func testAChangedPictureReachesAKnownChatWithoutAMessage() {
        var inbox = ChatInbox()
        let old = InboxMessage(id: "s1", text: "Hi", date: now)
        _ = inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [old], unread: nil, avatar: "/a/avatar-1.png"))
        XCTAssertTrue(inbox.merge(BridgedChat(app: "slack", name: "Anna", messages: [], unread: nil, avatar: "/a/avatar-2.png")))
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "slack", chat: "Anna")]?.avatar, "/a/avatar-2.png")
    }

    func testAFileLaterFetchedShowsInItsMessage() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Anna")
        var photo = InboxMessage(id: "t1", text: "", date: now, media: ChatMedia(kind: .photo))
        inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [photo], unread: 0))
        photo.media?.path = "/tmp/photo.jpg"
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [photo], unread: 0)))
        XCTAssertEqual(inbox.threads[key]?.messages.first?.media?.path, "/tmp/photo.jpg")
        XCTAssertEqual(inbox.threads[key]?.messages.first?.summary, tr("whatsapp.file.photo"))
    }

    func testTwoPhotosInARowAreTwoMessages() {
        var inbox = ChatInbox()
        let photos = [InboxMessage(id: "a", text: "", date: now, media: ChatMedia(kind: .photo)),
                      InboxMessage(id: "b", text: "", date: now.addingTimeInterval(2), media: ChatMedia(kind: .photo))]
        inbox.merge(BridgedChat(app: "messages", name: "Anna", messages: photos, unread: 0))
        XCTAssertEqual(inbox.threads[ChatInbox.key(app: "messages", chat: "Anna")]?.messages.count, 2)
    }

    func testAChatKeepsItsPicture() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "telegram", chat: "Family")
        inbox.merge(BridgedChat(app: "telegram", name: "Family", messages: [message("a", "hi")], unread: 0))
        XCTAssertNil(inbox.threads[key]?.avatar)
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Family", messages: [], unread: nil, avatar: "/tmp/family.jpg")),
                      "a picture alone changes the chat")
        XCTAssertEqual(inbox.threads[key]?.avatar, "/tmp/family.jpg")
        inbox.merge(BridgedChat(app: "telegram", name: "Family", messages: [message("b", "again", at: 5)], unread: 0))
        XCTAssertEqual(inbox.threads[key]?.avatar, "/tmp/family.jpg", "a read without a picture keeps the one it has")
    }

    func testTelegramFiles() {
        let sticker: [String: Any] = ["@type": "messageSticker", "sticker": [
            "emoji": "😀", "format": ["@type": "stickerFormatWebp"],
            "sticker": ["@type": "file", "id": 7, "size": 20_000, "local": ["path": "", "is_downloading_completed": false]]]]
        let file = TelegramData.file(sticker)
        XCTAssertEqual(file?.id, 7)
        XCTAssertEqual(file?.media.kind, .sticker)
        XCTAssertNil(file?.media.path)
        let voice: [String: Any] = ["@type": "messageVoiceNote", "voice_note": [
            "duration": 4, "voice": ["@type": "file", "id": 8, "size": 9_000,
                                     "local": ["path": "/tmp/v.oga", "is_downloading_completed": true]]]]
        XCTAssertEqual(TelegramData.file(voice)?.media, ChatMedia(kind: .voice, path: "/tmp/v.oga", seconds: 4))
        let gif: [String: Any] = ["@type": "messageAnimation", "caption": ["text": "lol"],
                                  "animation": ["animation": ["@type": "file", "id": 9, "size": 1]]]
        XCTAssertEqual(TelegramData.file(gif)?.media.kind, .gif)
        let chat = TelegramData.Chat(id: -5, title: "Family", isGroup: true, unread: 0, order: 0)
        let message = TelegramData.message(["@type": "message", "id": 3, "date": 1_700_000_000, "content": gif], chat: chat, users: [:])
        XCTAssertEqual(message?.text, "lol", "a file's caption is its text")
        XCTAssertEqual(message?.media?.kind, .gif)
        let group = TelegramData.chat(["@type": "chat", "id": -7, "title": "Club", "type": ["@type": "chatTypeBasicGroup"],
                                       "photo": ["small": ["@type": "file", "id": 11, "local": ["path": "/tmp/club.jpg", "is_downloading_completed": true]]]])
        XCTAssertEqual(group?.photo, 11)
        XCTAssertEqual(group?.avatar, "/tmp/club.jpg")
    }

    func testSlackWebSignIn() {
        let config = #"{"teams":{"T1":{"name":"Acme","token":"xoxc-1"},"T2":{"name":"Side","token":"xoxc-2"}},"lastActiveTeamId":"T2"}"#
        let auth = SlackData.webAuth(localConfig: config, cookie: "xoxd-abc%2F")
        XCTAssertEqual(auth, SlackData.Auth(token: "xoxc-2", cookie: "xoxd-abc%2F", team: "Side"), "the workspace used last")
        XCTAssertEqual(auth?.headers["Cookie"], "d=xoxd-abc%2F")
        XCTAssertEqual(auth?.headers["Authorization"], "Bearer xoxc-2")
        XCTAssertEqual(SlackData.webAuth(localConfig: #"{"teams":{"T1":{"name":"Acme","token":"xoxc-1"}}}"#, cookie: "xoxd-a")?.team,
                       "Acme")
        XCTAssertNil(SlackData.webAuth(localConfig: config, cookie: nil), "the token works only with its cookie")
        XCTAssertNil(SlackData.webAuth(localConfig: #"{"teams":{}}"#, cookie: "xoxd-a"), "not signed in yet")
        XCTAssertNil(SlackData.webAuth(localConfig: nil, cookie: "xoxd-a"))
        XCTAssertNil(SlackData.Auth(token: "xoxp-1").headers["Cookie"], "a pasted token goes alone")
    }

    func testSlackAndChatHelperFiles() {
        let clip = SlackData.file(["name": "clip.m4a", "mimetype": "audio/mp4", "subtype": "slack_audio", "duration_ms": 3500,
                                   "url_private_download": "https://files.slack.com/files-pri/T1-F1/download/clip.m4a"])
        XCTAssertEqual(clip?.kind, .voice)
        XCTAssertEqual(clip?.seconds, 3.5)
        XCTAssertTrue(SlackData.isSlack(URL(string: "https://files.slack.com/x")!))
        XCTAssertFalse(SlackData.isSlack(URL(string: "https://files.slack.com.evil.com/x")!), "the token never leaves Slack")
        XCTAssertFalse(SlackData.isSlack(URL(string: "http://files.slack.com/x")!))
        XCTAssertNil(SlackData.file(["name": "big.mov", "size": 900_000_000, "url_private": "https://files.slack.com/big"])?.source)
        XCTAssertEqual(SlackData.avatars(["members": [["id": "U1", "profile": ["image_72": "https://avatars.slack-edge.com/a.png"]]]]),
                       ["U1": "https://avatars.slack-edge.com/a.png"])

        let gif = ChatServiceData.file(["type": "img", "mimeType": "video/mp4", "isGif": true, "srcURL": "file:///tmp/a.mp4"])
        XCTAssertEqual(gif?.kind, .gif)
        XCTAssertEqual(gif?.path, "/tmp/a.mp4")
        let photo = ChatServiceData.file(["type": "img", "srcURL": "mxc://nook.local/abc", "fileName": "a"])
        XCTAssertEqual(photo?.kind, .photo)
        XCTAssertEqual(photo?.source, "mxc://nook.local/abc")
        XCTAssertEqual(ChatServiceData.picture(["type": "single", "participants": ["items": [
            ["isSelf": true, "imgURL": "file:///me.jpg"], ["imgURL": "file:///anna.jpg"]]]]), "file:///anna.jpg")
        XCTAssertNil(ChatServiceData.picture(["type": "group", "participants": ["items": [["imgURL": "file:///anna.jpg"]]]]))
    }

    func testTaggingSomeoneFromNookIsTheSameInEveryApp() {
        let people = [ChatTagPerson(name: "Anna", id: "31611111111@s.whatsapp.net"),
                      ChatTagPerson(name: "Anna Bakker", id: "31622222222@s.whatsapp.net"),
                      ChatTagPerson(name: "Élodie", id: "U3")]
        // Typing a tag: what follows "@" at a word's start, until a new line.
        XCTAssertEqual(ChatTags.typing(in: "hoi @"), "")
        XCTAssertEqual(ChatTags.typing(in: "hoi @An"), "An")
        XCTAssertEqual(ChatTags.typing(in: "@Anna B"), "Anna B")
        XCTAssertNil(ChatTags.typing(in: "mail anna@x"), "a mail address is no tag")
        XCTAssertNil(ChatTags.typing(in: "hoi @An\nmorgen"))
        XCTAssertNil(ChatTags.typing(in: "hoi"))
        XCTAssertEqual(ChatTags.matches("an", in: people).map(\.name), ["Anna", "Anna Bakker"])
        XCTAssertEqual(ChatTags.matches("bak", in: people).map(\.name), ["Anna Bakker"], "a later word of the name")
        XCTAssertEqual(ChatTags.matches("elo", in: people).map(\.name), ["Élodie"], "any accents")
        XCTAssertEqual(ChatTags.matches("", in: people).count, 3)
        XCTAssertEqual(ChatTags.inserting(people[1], in: "ja @an"), "ja @Anna Bakker ")

        // On its way out each app writes its own tag; the longest name that fits wins.
        let text = "@Anna Bakker en @anna, kijk even. @Annabel? mail anna@x.nl @Élodie"
        XCTAssertEqual(ChatTags.replacing(in: text, people: people) { "@" + $0.id.filter(\.isNumber) },
                       "@31622222222 en @31611111111, kijk even. @Annabel? mail anna@x.nl @3")
        XCTAssertEqual(ChatTags.replacing(in: text, people: people) { "<@" + $0.id + ">" },
                       "<@31622222222@s.whatsapp.net> en <@31611111111@s.whatsapp.net>, kijk even. @Annabel? mail anna@x.nl <@U3>")
        XCTAssertEqual(ChatTags.found(in: "no tags here", people: people).count, 0)
    }

    func testTelegramTagsAreMentionEntities() {
        let text = "😀 hoi @Anna en @Bob"
        let formatted = TelegramData.formatted(text, tags: [ChatTagPerson(name: "Anna", id: "42"), ChatTagPerson(name: "Bob", id: "x")])
        let entities = formatted["entities"] as? [[String: Any]] ?? []
        XCTAssertEqual(entities.count, 1, "a person without a Telegram id is no mention")
        XCTAssertEqual(entities.first?["offset"] as? Int, 7, "offsets count UTF-16: the emoji is two")
        XCTAssertEqual(entities.first?["length"] as? Int, 5)
        XCTAssertEqual((entities.first?["type"] as? [String: Any])?["user_id"] as? Int64, 42)
        XCTAssertEqual(formatted["text"] as? String, text)
    }

    func testTagsInLinkedChatsShowTheNameInsteadOfTheNumber() {
        let listed = ChatServiceData.chats(["items": [[
            "id": "!g", "title": "Club", "network": "WhatsApp", "accountID": "whatsapp", "type": "group",
            "participants": ["items": [
                ["id": "@me", "isSelf": true, "fullName": "Me"],
                ["id": "@whatsapp_31611111111:nook.local", "fullName": "Anna"],
                ["id": "@whatsapp_lid-45600000000001:nook.local", "fullName": "Cor"],
                ["id": "@bob", "fullName": "Bob", "phoneNumber": "+31 6 22222222"],
                ["id": "@signal_1a2b3c4d-5e6f-1234-5678-123456789012:nook.local", "fullName": "Dirk"],
                ["id": "@whatsapp_31633333333:nook.local", "fullName": "+31 6 33333333"],
            ]],
        ]]])
        let chat = try! XCTUnwrap(listed.first)
        let answer: [String: Any] = ["items": [
            ["id": "1", "text": "Geldt dat voor jullie ook @31611111111 @45600000000001 @0622222222 @31633333333?",
             "timestamp": "2026-10-23T10:00:00Z", "senderName": "Anna"],
            ["id": "2", "text": "mail anna@31611111111.nl", "timestamp": "2026-10-23T10:01:00Z", "senderName": "Anna"],
        ]]
        XCTAssertEqual(ChatServiceData.messages(answer, chat: chat).map(\.text), [
            "Geldt dat voor jullie ook @Anna @Cor @Bob @31633333333?", "mail anna@31611111111.nl",
        ], "by id, by @lid, by phone number; a name that is only the number and a mail address stay")
        XCTAssertNil(chat.tags[ChatMentions.key("123456789012")!], "a UUID's digits are no number")
    }

    func testLinkedChatStateReactionsAndReceipts() {
        let listed = ChatServiceData.chats(["items": [[
            "id": "!a", "title": "Anna", "network": "Instagram", "accountID": "instagramgo", "type": "single",
            "isPinned": true, "isMuted": false, "capabilities": ["edit": 0, "delete": 2],
            "participants": ["items": [["id": "@me", "isSelf": true], ["id": "@anna", "fullName": "Anna"]]],
        ]]])
        let chat = try! XCTUnwrap(listed.first)
        XCTAssertEqual(chat.me, "@me")
        XCTAssertTrue(chat.isPinned)
        XCTAssertFalse(chat.isMuted)
        XCTAssertFalse(chat.canEdit, "an app that cannot edit gets no Edit")
        XCTAssertTrue(chat.canDelete)
        XCTAssertTrue(chat.canReact, "a capability that is not given counts as there")

        let reactions = ChatServiceData.reactions(["reactions": [
            ["reactionKey": "👍", "participantID": "@anna"], ["reactionKey": "❤️", "participantID": "@anna"],
            ["reactionKey": "❤️", "participantID": "@me"],
        ]], me: chat.me)
        XCTAssertEqual(reactions, [InboxReaction(emoji: "❤️", count: 2, mine: true), InboxReaction(emoji: "👍", count: 1, mine: false)])

        XCTAssertEqual(ChatServiceData.receipt(["sendStatus": ["status": "PENDING"]]), .pending)
        XCTAssertEqual(ChatServiceData.receipt(["sendStatus": ["status": "FAIL_PERMANENT"], "seen": true]), .failed)
        XCTAssertEqual(ChatServiceData.receipt(["sendStatus": ["status": "SUCCESS", "deliveredToUsers": ["@anna"]]]), .delivered)
        XCTAssertEqual(ChatServiceData.receipt(["seen": "2026-10-23T10:00:00Z"]), .read)
        XCTAssertEqual(ChatServiceData.receipt(["seen": ["@anna": false, "@bob": true]]), .read)
        XCTAssertEqual(ChatServiceData.receipt([:]), .sent)

        let answer: [String: Any] = ["items": [
            ["id": "1", "text": "hoi", "timestamp": "2026-10-23T10:00:00Z", "isSender": true, "seen": true,
             "reactions": [["reactionKey": "😂", "participantID": "@anna"]]],
            ["id": "2", "text": "weg", "timestamp": "2026-10-23T10:01:00Z", "isDeleted": true],
        ]]
        let messages = ChatServiceData.messages(answer, chat: chat)
        XCTAssertEqual(messages.map(\.id), ["nook-!a-1", "nook-!a-2"], "a deleted message keeps its place")
        XCTAssertEqual(messages.last?.isDeleted, true)
        XCTAssertEqual(messages.last?.text, "", "nothing of what it said")
        XCTAssertEqual(messages.first?.receipt, .read)
        XCTAssertEqual(messages.first?.reactions, [InboxReaction(emoji: "😂", count: 1, mine: false, people: ["Anna"])], "with who put it there")
        XCTAssertEqual(ChatServiceData.deleted(answer, chat: chat), ["nook-!a-2"])
        XCTAssertEqual(ChatServiceData.networkID("nook-!a-1", chat: "!a"), "1")
        XCTAssertNil(ChatServiceData.networkID("nook-!b-1", chat: "!a"), "a message of another chat")
    }

    func testMessageIDsStoredUnderTheEarlierPrefixAreRenamed() {
        var answer = InboxMessage(id: "beeper-!a-2", text: "ja", date: now)
        answer.quote = InboxQuote(id: "beeper-!a-1", text: "kom je?")
        var thread = InboxThread(id: "whatsapp#!a", app: "whatsapp", name: "Anna", messages: [
            InboxMessage(id: "beeper-!a-1", text: "kom je?", date: now), answer,
            InboxMessage(id: "slack-C1-1.0", text: "other", date: now),
        ])
        thread.reaction = ChatReactionNote(emoji: "👍", message: "beeper-!a-1", text: "kom je?", date: now)
        var inbox = ChatInbox()
        inbox.threads[thread.id] = thread

        XCTAssertTrue(inbox.renameMessageIDs())
        let renamed = inbox.threads[thread.id]
        XCTAssertEqual(renamed?.messages.map(\.id), ["nook-!a-1", "nook-!a-2", "slack-C1-1.0"], "only the earlier prefix")
        XCTAssertEqual(renamed?.messages[1].quote?.id, "nook-!a-1", "the answered message too")
        XCTAssertEqual(renamed?.reaction?.message, "nook-!a-1", "and the message a reaction is on")
        XCTAssertEqual(renamed?.messages.first?.id, ChatServiceData.messageID("1", chat: "!a"), "matches a chat read again")
        XCTAssertFalse(inbox.renameMessageIDs(), "nothing left to rename the second time")
    }

    func testEditedAndDeletedMessagesShowAsSuch() {
        var inbox = ChatInbox()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var photo = InboxMessage(id: "m1", text: "look", date: date, fromMe: false)
        photo.media = ChatMedia(kind: .photo)
        photo.reactions = [InboxReaction(emoji: "❤️", count: 1, mine: true)]
        let plain = InboxMessage(id: "m2", text: "see you at 8", date: date.addingTimeInterval(1), fromMe: true)
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [photo, plain], unread: 0), now: date))
        var changed = plain
        changed.text = "see you at 9"
        changed.edited = true
        var gone = photo
        gone.deleted = true
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [gone, changed], unread: 0), now: date))
        var thread = try! XCTUnwrap(inbox.threads.values.first)
        XCTAssertEqual(thread.messages.map(\.id), ["m1", "m2"])
        XCTAssertEqual(thread.messages[0].isDeleted, true)
        XCTAssertEqual(thread.messages[0].text, "look", "someone else's deleted message can still be read")
        XCTAssertNotNil(thread.messages[0].media)
        XCTAssertEqual(thread.messages[0].reactions?.first?.emoji, "❤️")
        XCTAssertEqual(thread.messages[0].summary, tr("chat.message.deleted"), "the chat's line says it was deleted")
        XCTAssertEqual(thread.messages[1].text, "see you at 9")
        XCTAssertTrue(thread.messages[1].isEdited)
        // A later read that still brings the old message does not bring it back.
        XCTAssertFalse(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [photo], unread: 0), now: date))
        thread = try! XCTUnwrap(inbox.threads.values.first)
        XCTAssertTrue(thread.messages[0].isDeleted)
        // A message that comes in already deleted keeps its place, and is nothing new.
        var late = InboxMessage(id: "m3", text: "oops", date: date.addingTimeInterval(5), fromMe: false)
        late.deleted = true
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [late], unread: nil), now: date))
        thread = try! XCTUnwrap(inbox.threads.values.first)
        XCTAssertEqual(thread.messages.last?.text, "oops")
        XCTAssertEqual(thread.unread, 0)
        // Your own message deleted for everyone keeps nothing of what it said.
        var mine = changed
        mine.deleted = true
        XCTAssertTrue(inbox.merge(BridgedChat(app: "telegram", name: "Anna", messages: [mine], unread: 0), now: date))
        thread = try! XCTUnwrap(inbox.threads.values.first)
        XCTAssertTrue(thread.messages[1].isDeleted)
        XCTAssertEqual(thread.messages[1].text, "")
    }

    func testLinkedChatDeletionsAndReactionsMerge() {
        var inbox = ChatInbox()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = InboxMessage(id: "m1", text: "hoi", date: date, fromMe: true)
        let second = InboxMessage(id: "m2", text: "oeps", date: date.addingTimeInterval(1), fromMe: true)
        XCTAssertTrue(inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [first, second], unread: 0), now: date))
        var liked = first
        liked.reactions = [InboxReaction(emoji: "❤️", count: 1, mine: false)]
        XCTAssertTrue(inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [liked], unread: 0, deleted: ["m2"]), now: date))
        let thread = try! XCTUnwrap(inbox.threads.values.first)
        XCTAssertEqual(thread.messages.map(\.id), ["m1", "m2"], "a message deleted in its app keeps its place")
        XCTAssertEqual(thread.messages.last?.isDeleted, true)
        XCTAssertEqual(thread.messages.last?.text, "")
        XCTAssertEqual(thread.messages.first?.reactions?.first?.emoji, "❤️")
        XCTAssertFalse(inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [], unread: 0, deleted: ["m2"]), now: date),
                       "a deletion already shown changes nothing")
    }

    /// A new emoji on a message is the chat's line until something newer is written; one already there and one taken
    /// back are not.
    func testANewReactionIsTheChatsLineUntilANewerMessage() {
        var inbox = ChatInbox()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let mine = InboxMessage(id: "m1", text: "Ja lijkt me sluw", date: date, fromMe: true)
        var liked = mine
        liked.reactions = [InboxReaction(emoji: "👍", count: 1, mine: false, people: ["Daan"])]
        // Already on it the first time Nook sees the message: old news.
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [liked], unread: 0), now: date)
        let key = ChatInbox.key(app: "telegram", chat: "Daan")
        XCTAssertNil(inbox.threads[key]?.newestReaction)

        var hearts = liked
        hearts.reactions = [InboxReaction(emoji: "👍", count: 1, mine: false, people: ["Daan"]),
                            InboxReaction(emoji: "❤️", count: 1, mine: true)]
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [hearts], unread: 0), now: date.addingTimeInterval(10))
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.mine, true, "your own emoji is the newest change too")
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.emoji, "❤️")

        var again = hearts
        again.reactions = [InboxReaction(emoji: "❤️", count: 2, mine: true, people: ["Daan"]),
                           InboxReaction(emoji: "👍", count: 1, mine: false, people: ["Daan"])]
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [again], unread: 0), now: date.addingTimeInterval(20))
        let note = try! XCTUnwrap(inbox.threads[key]?.newestReaction)
        XCTAssertEqual(note.emoji, "❤️")
        XCTAssertEqual(note.person, "Daan")
        XCTAssertEqual(note.message, "m1")
        XCTAssertEqual(note.text, "Ja lijkt me sluw")
        XCTAssertEqual(note.date, date.addingTimeInterval(20))

        // Taken back: the line is the message again.
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [hearts], unread: 0), now: date.addingTimeInterval(30))
        XCTAssertNil(inbox.threads[key]?.reaction)

        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [again], unread: 0), now: date.addingTimeInterval(40))
        XCTAssertNotNil(inbox.threads[key]?.newestReaction)
        let answer = InboxMessage(id: "m2", text: "Haha", date: date.addingTimeInterval(50))
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [again, answer], unread: nil), now: date.addingTimeInterval(50))
        XCTAssertNil(inbox.threads[key]?.newestReaction, "a newer message is the line again")

        // A notification's reaction says the same, dated when it came.
        let notified = date.addingTimeInterval(60)
        XCTAssertTrue(inbox.add(ChatNotice(app: "telegram", chat: "Daan", sender: "",
                                           text: "Reageerde met 😂 op Ja lijkt me", date: notified), id: "n1"))
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.emoji, "😂")
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.message, "m1")
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.date, notified)
    }

    /// The chat's line is its newest change, whatever clock dated it: a message that comes in after an emoji is the
    /// line again, even when this Mac read the emoji later than the phone dated the message.
    func testTheChatsLineIsItsNewestChange() {
        var inbox = ChatInbox()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let mine = InboxMessage(id: "m1", text: "Zullen we eten?", date: date, fromMe: true)
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [mine], unread: 0), now: date)
        let key = ChatInbox.key(app: "telegram", chat: "Daan")

        // Daan's emoji, read 30 seconds late: the line says it.
        var liked = mine
        liked.reactions = [InboxReaction(emoji: "👍", count: 1, mine: false, people: ["Daan"])]
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [liked], unread: 0), now: date.addingTimeInterval(40))
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.emoji, "👍")

        // His answer, written before the Mac read the emoji: still newer news, so it is the line.
        let answer = InboxMessage(id: "m2", text: "Ja, om zes", date: date.addingTimeInterval(20))
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [liked, answer], unread: nil),
                    now: date.addingTimeInterval(50))
        XCTAssertNil(inbox.threads[key]?.newestReaction)

        // An emoji on a message dated ahead of this Mac's clock is still the newest change.
        let ahead = InboxMessage(id: "m3", text: "Top", date: date.addingTimeInterval(120), fromMe: true)
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [liked, answer, ahead], unread: nil),
                    now: date.addingTimeInterval(60))
        var hearted = ahead
        hearted.reactions = [InboxReaction(emoji: "❤️", count: 1, mine: false, people: ["Daan"])]
        inbox.merge(BridgedChat(app: "telegram", name: "Daan", messages: [liked, answer, hearted], unread: nil),
                    now: date.addingTimeInterval(70))
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.emoji, "❤️")

        // Your own emoji sent from Nook is the line, until a message comes.
        inbox.toggleReaction("😂", on: "m2", in: key, at: date.addingTimeInterval(80))
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.mine, true)
        XCTAssertEqual(inbox.threads[key]?.newestReaction?.message, "m2")
        inbox.toggleReaction("😂", on: "m2", in: key, at: date.addingTimeInterval(90))
        XCTAssertNil(inbox.threads[key]?.reaction, "taken back")
        inbox.toggleReaction("😂", on: "m2", in: key, at: date.addingTimeInterval(100))
        XCTAssertNotNil(inbox.threads[key]?.newestReaction)
        XCTAssertTrue(inbox.add(ChatNotice(app: "telegram", chat: "Daan", sender: "", text: "Tot zo",
                                           date: date.addingTimeInterval(130)), id: "n1"))
        XCTAssertNil(inbox.threads[key]?.newestReaction, "a notification's message is the line again")
    }

    func testChatJSONHelpers() {
        XCTAssertEqual(ChatJSON.object(Data(#"{"a": 1}"#.utf8))?["a"] as? Int, 1)
        XCTAssertNil(ChatJSON.object(Data("[1]".utf8)), "a list is not an object")
        XCTAssertNil(ChatJSON.object(Data("nope".utf8)))
        let plain = ChatJSON.date("2026-10-22T09:14:56Z")
        XCTAssertEqual(plain?.timeIntervalSince1970, 1_792_660_496)
        XCTAssertEqual(ChatJSON.date("2026-10-22T09:14:56.500Z")?.timeIntervalSince1970, 1_792_660_496.5)
        XCTAssertNil(ChatJSON.date(""))
        XCTAssertNil(ChatJSON.date(42))
        XCTAssertNil(ChatJSON.date("yesterday"))
        XCTAssertEqual(ChatJSON.segment("!abc:nook.local"), "!abc:nook.local")
        XCTAssertEqual(ChatJSON.segment("a/b?c#d"), "a%2Fb%3Fc%23d", "an id never leaves its segment")
        XCTAssertEqual(ChatJSON.segment("❤️"), "%E2%9D%A4%EF%B8%8F")
    }

    func testLinkingNetworksAndAccounts() {
        let networks = ChatLinkData.networks(["items": [
            ["id": "local-whatsapp", "type": "whatsapp", "provider": "local", "displayName": "WhatsApp", "status": "connected",
             "accounts": [["accountID": "local-whatsapp_ba_1", "loginID": "ba_1", "status": "connected",
                           "user": ["fullName": "Anna", "phoneNumber": "+316"]]]],
            ["id": "whatsapp", "type": "whatsapp", "provider": "cloud", "displayName": "WhatsApp", "status": "available", "accounts": []],
            ["id": "local-instagram", "type": "instagramgo", "provider": "local", "displayName": "Instagram", "status": "available",
             "accounts": [["accountID": "ig", "status": "reconnect_required", "statusText": "Reconnect required",
                           "user": ["username": "anna.ig"]]]],
            ["id": "local-telegram", "type": "telegram", "provider": "local", "displayName": "Telegram", "status": "limit_reached", "accounts": []],
            ["id": "hungryserv", "type": "matrix", "displayName": "Beeper", "status": "connected", "accounts": []],
            ["id": "odd", "type": "unknownnet", "displayName": "Unknown", "status": "available", "accounts": []],
        ]])
        XCTAssertEqual(networks.map(\.app), ["instagram", "telegram", "whatsapp"], "known apps only, one per app, by name")
        let whatsApp = try! XCTUnwrap(networks.first { $0.app == "whatsapp" })
        XCTAssertEqual(whatsApp.id, "local-whatsapp", "a link starts where the local one runs")
        XCTAssertEqual(whatsApp.accounts.map(\.name), ["Anna"])
        XCTAssertEqual(whatsApp.accounts.first?.login, "ba_1")
        let instagram = try! XCTUnwrap(networks.first { $0.app == "instagram" })
        XCTAssertEqual(instagram.accounts.first?.name, "anna.ig")
        XCTAssertFalse(instagram.accounts.first?.isConnected ?? true)
        XCTAssertEqual(instagram.accounts.first?.status, "Reconnect required")
        XCTAssertFalse(networks.first { $0.app == "telegram" }?.canLink ?? true, "a network at its limit links no more")
        XCTAssertEqual(ChatLinkData.onlyAccount(of: "instagram", in: networks), "anna.ig")
        XCTAssertNil(ChatLinkData.onlyAccount(of: "telegram", in: networks), "no account linked")
        let two = ChatLinkData.networks(["items": [
            ["id": "local-instagram", "type": "instagram", "provider": "local", "displayName": "Instagram", "status": "connected",
             "accounts": [["accountID": "a", "status": "connected", "user": ["fullName": "Anna"]],
                          ["accountID": "b", "status": "connected", "user": ["fullName": "Club"]]]],
        ]])
        XCTAssertNil(ChatLinkData.onlyAccount(of: "instagram", in: two), "with two accounts a chat is not given the first one's name")
    }

    func testLinkingSteps() {
        let input = ChatLinkData.session(["loginSessionID": "s1", "bridgeID": "local-telegram", "status": "waiting_for_input",
                                          "currentStep": ["type": "user_input", "stepID": "phone", "instructions": "Your number",
                                                          "fields": [["id": "phone", "type": "phone", "label": "Phone"],
                                                                     ["id": "pw", "type": "password", "label": "Password", "optional": true]]]])
        guard case .input(let id, let instructions, let fields) = input?.step else { return XCTFail("a step with fields") }
        XCTAssertEqual(id, "phone")
        XCTAssertEqual(instructions, "Your number")
        XCTAssertEqual(fields.map(\.isSecret), [false, true])
        XCTAssertEqual(fields.map(\.isOptional), [false, true])
        let answer = ChatLinkData.answer(input!.step!, values: ["phone": "+316"])
        XCTAssertEqual(answer["type"] as? String, "user_input")
        XCTAssertEqual(answer["fields"] as? [String: String], ["phone": "+316"])

        let qr = ChatLinkData.session(["loginSessionID": "s2", "bridgeID": "local-whatsapp", "status": "waiting_for_display",
                                       "currentStep": ["type": "display_and_wait", "stepID": "qr", "display": ["type": "qr", "data": "2@abc"]]])
        XCTAssertEqual(qr?.step, .display(id: "qr", instructions: "", show: .qr("2@abc")))
        XCTAssertFalse(qr?.isOver ?? true)

        let browser = ChatLinkData.step(["type": "cookies", "stepID": "c", "url": "https://www.instagram.com/accounts/login/",
                                         "expectedFinalURLRegex": "^https://www\\.instagram\\.com/?$",
                                         "fields": [["id": "sessionid", "type": "cookie", "name": "sessionid"],
                                                    ["id": "csrf", "type": "cookie", "name": "csrftoken"],
                                                    ["id": "app", "type": "local_storage", "name": "appID"]]])
        guard case .browser(_, _, let url, _, let collect, let done, _) = browser else { return XCTFail("a sign-in step") }
        XCTAssertEqual(url.host, "www.instagram.com")
        XCTAssertTrue(ChatLinkData.isDone("https://www.instagram.com/", pattern: done))
        XCTAssertFalse(ChatLinkData.isDone("https://www.instagram.com/accounts/login/", pattern: done))
        let some = ChatLinkData.collected(collect, cookies: ["sessionid": "1"], storage: [:])
        XCTAssertFalse(ChatLinkData.hasCookies(collect, values: some), "every cookie the step asks for")
        let all = ChatLinkData.collected(collect, cookies: ["sessionid": "1", "csrftoken": "2", "other": "x"], storage: ["appID": "9"])
        XCTAssertEqual(all, ["sessionid": "1", "csrf": "2", "app": "9"])
        XCTAssertTrue(ChatLinkData.hasCookies(collect, values: all))
        XCTAssertEqual(ChatLinkData.answer(browser!, values: all, lastURL: "https://www.instagram.com/")["source"] as? String, "webview")
        XCTAssertNil(ChatLinkData.step(["type": "cookies", "stepID": "c", "url": "http://insecure.example/", "fields": []]),
                     "a sign-in page is only opened over https")

        // Nook's own chat helper: optional cookies do not hold up the sign-in, and LinkedIn's headers count too.
        let optional = ChatLinkData.step(["type": "cookies", "stepID": "ig", "url": "https://www.instagram.com/accounts/login/",
                                          "fields": [["id": "sessionid", "type": "cookie", "name": "sessionid", "required": true],
                                                     ["id": "shbid", "type": "cookie", "name": "shbid", "required": false]]])
        guard case .browser(_, _, _, _, let some2, _, _) = optional else { return XCTFail("a sign-in step") }
        XCTAssertTrue(ChatLinkData.hasCookies(some2, values: ChatLinkData.collected(some2, cookies: ["sessionid": "1"], storage: [:])))
        let linkedIn = ChatLinkData.step(["type": "cookies", "stepID": "li", "url": "https://linkedin.com/login",
                                          "fields": [["id": "cookie", "type": "header", "name": "Cookie", "pattern": "\\bJSESSIONID=[^;]+"],
                                                     ["id": "track", "type": "header", "name": "X-LI-Track", "pattern": "clientVersion"]]])
        // Slack: the token is found by the step's own script in the page, the "d" cookie as usual.
        let slack = ChatLinkData.step(["type": "cookies", "stepID": "sl", "url": "https://slack.com/signin", "extractJS": "new Promise(r => r({}))",
                                       "fields": [["id": "auth_token", "type": "special", "name": "fi.mau.slack.auth_token", "pattern": "^xoxc-.+$"],
                                                  ["id": "cookie_token", "type": "cookie", "name": "d", "pattern": "^xoxd-.+$"]]])
        guard case .browser(_, _, _, _, let slackCollect, _, let extract) = slack else { return XCTFail("a sign-in step") }
        XCTAssertNotNil(extract)
        XCTAssertFalse(ChatLinkData.hasCookies(slackCollect, values: ChatLinkData.collected(slackCollect, cookies: ["d": "xoxd-1"], storage: [:])),
                       "the token the script finds is needed too")
        XCTAssertEqual(ChatLinkData.collected(slackCollect, cookies: ["d": "xoxd-1"], storage: [:], special: ["auth_token": "xoxc-2"]),
                       ["auth_token": "xoxc-2", "cookie_token": "xoxd-1"])
        guard case .browser(_, _, _, _, let headers, _, _) = linkedIn else { return XCTFail("a sign-in step") }
        XCTAssertEqual(ChatLinkData.pageHeaders(headers), ["x-li-track"], "the Cookie header is made from the cookies")
        let early = ChatLinkData.collected(headers, cookies: ["li_at": "a"], storage: [:], headers: ["x-li-track": "{\"clientVersion\":\"1\"}"])
        XCTAssertNil(early["cookie"], "a value that does not match the pattern does not count")
        XCTAssertFalse(ChatLinkData.hasCookies(headers, values: early))
        let signedIn = ChatLinkData.collected(headers, cookies: ["li_at": "a", "JSESSIONID": "b"], storage: [:],
                                              headers: ["x-li-track": "{\"clientVersion\":\"1\"}"])
        XCTAssertEqual(signedIn["cookie"], "JSESSIONID=b; li_at=a")
        XCTAssertTrue(ChatLinkData.hasCookies(headers, values: signedIn))

        let failed = ChatLinkData.session(["loginSessionID": "s3", "bridgeID": "x", "status": "failed",
                                           "error": ["code": "bad", "message": "Wrong code"]])
        XCTAssertEqual(failed?.problem, "Wrong code")
        XCTAssertTrue(failed?.isOver ?? false)
        XCTAssertNil(ChatLinkData.session(["loginSessionID": "s4", "bridgeID": "x", "status": "strange"]))
    }

    func testLinkedChatLiveEvents() {
        XCTAssertEqual(ChatServiceData.event(["type": "ready", "version": 1, "chatIDs": []]), .ready)
        XCTAssertEqual(ChatServiceData.event(["type": "subscriptions.updated"]), .subscribed)
        XCTAssertEqual(ChatServiceData.event(["type": "message.upserted", "seq": 3, "chatID": "!a", "ids": ["1"]]), .changed(chat: "!a"))
        XCTAssertEqual(ChatServiceData.event(["type": "chat.deleted", "chatID": "!b", "ids": []]), .changed(chat: "!b"))
        XCTAssertEqual(ChatServiceData.event(["type": "message.upserted", "ids": []]), .other, "an event without a chat")
        XCTAssertEqual(ChatServiceData.event(["type": "app.state.updated"]), .other)
        XCTAssertEqual(ChatServiceData.subscribeAll["chatIDs"] as? [String], ["*"])
    }

    /// A change to one message names it, so it is read again by its id when it is older than the newest messages a read
    /// brings, and laid beside them.
    func testALinkedChatsChangedMessageIsReadByItsID() {
        XCTAssertEqual(ChatServiceData.event(["type": "message.upserted", "chatID": "!a", "messageID": "$old"]),
                       .changedMessage(chat: "!a", message: "$old"))
        XCTAssertEqual(ChatServiceData.event(["type": "message.deleted", "chatID": "!a", "messageID": ""]), .changed(chat: "!a"))
        let newest: [String: Any] = ["items": [["id": "$new", "text": "new"]]]
        let asked: [String: Any] = ["items": [["id": "$old", "text": "old!"], ["id": "$new", "text": "dup"]]]
        let merged = ChatServiceData.adding(asked, to: newest)
        XCTAssertEqual(ChatServiceData.itemIDs(merged), ["$new", "$old"], "each message once, the newest answer's own kept")
        XCTAssertEqual((merged["items"] as? [[String: Any]])?.first?["text"] as? String, "new")
    }

    // MARK: Slack

    func testSlackMarkup() {
        let users = ["U1": "Anna"]
        XCTAssertEqual(SlackData.clean("hi <@U1>, see <#C1|general> and <https://x.com|this> &amp; <https://y.com>", users: users),
                       "hi @Anna, see #general and this & https://y.com")
        XCTAssertEqual(SlackData.clean("<!here> lunch?", users: [:]), "@here lunch?")
    }

    func testSlackConversationsAndNames() {
        let list: [String: Any] = ["ok": true, "channels": [
            ["id": "D1", "is_im": true, "user": "U1", "created": 100.0],
            ["id": "G1", "is_mpim": true, "name": "mpdm-anna--jan--me-1", "updated": 1_700_000_000_000.0],
            ["id": "C1", "is_channel": true, "name": "general"],
            ["id": "D2", "is_im": true, "user": "U9", "is_user_deleted": true]
        ]]
        let conversations = SlackData.conversations(list)
        XCTAssertEqual(conversations.map(\.id), ["D1", "G1"])
        XCTAssertEqual(conversations[1].updated, 1_700_000_000, "milliseconds to seconds")
        let users = SlackData.users(["members": [
            ["id": "U1", "name": "anna", "profile": ["display_name": "", "real_name": "Anna Smit"]],
            ["id": "U2", "name": "me", "profile": ["display_name": "me"]]
        ]])
        XCTAssertEqual(users["U1"], "Anna Smit")
        XCTAssertEqual(SlackData.chatName(conversations[0], users: users, me: "U2"), "Anna Smit")
        XCTAssertEqual(SlackData.chatName(conversations[1], users: users, me: "U2"), "anna, jan")
    }

    func testSlackHistory() {
        let group = SlackData.Conversation(id: "G1", user: nil, name: "mpdm-a--b-1", isGroup: true, updated: 0)
        let history: [String: Any] = ["ok": true, "messages": [
            ["ts": "1700000020.000200", "user": "U2", "text": "mine"],
            ["ts": "1700000010.000100", "user": "U1", "text": "hello"],
            ["ts": "1700000005.000100", "user": "U1", "subtype": "bot_add", "text": "added an integration"],
            ["ts": "1700000001.000100", "user": "U1", "text": "", "files": [["name": "plan.pdf"]]]
        ]]
        let messages = SlackData.messages(history, conversation: group, users: ["U1": "Anna"], me: "U2")
        XCTAssertEqual(messages.map(\.summary), ["plan.pdf", "hello", "mine"])
        XCTAssertEqual(messages[0].text, "", "a file without a message has no text of its own")
        XCTAssertEqual(messages[0].media?.kind, .file)
        XCTAssertEqual(messages[1].sender, "Anna")
        XCTAssertTrue(messages[2].isMine)
        XCTAssertEqual(messages[2].sender, "")
        XCTAssertEqual(messages[1].id, "slack-G1-1700000010.000100")
        XCTAssertEqual(SlackData.error(["ok": false, "error": "invalid_auth"]), "invalid_auth")
        XCTAssertNil(SlackData.error(["ok": true]))
    }

    // MARK: Telegram

    func testTelegramChatsAndLogin() {
        let group = TelegramData.chat(["@type": "chat", "id": -100123, "title": "Family", "unread_count": 2,
                                       "type": ["@type": "chatTypeSupergroup", "is_channel": false],
                                       "positions": [["@type": "chatPosition", "list": ["@type": "chatListMain"], "order": "42"]]])
        XCTAssertEqual(group, TelegramData.Chat(id: -100123, title: "Family", isGroup: true, unread: 2, order: 42))
        XCTAssertNil(TelegramData.chat(["@type": "chat", "id": 1, "title": "News",
                                        "type": ["@type": "chatTypeSupergroup", "is_channel": true]]), "a channel is no chat")
        XCTAssertEqual(TelegramData.chat(["@type": "chat", "id": 7, "title": "Anna", "type": ["@type": "chatTypePrivate"]])?.isGroup, false)
        XCTAssertEqual(TelegramData.authorization(["@type": "updateAuthorizationState",
                                                   "authorization_state": ["@type": "authorizationStateWaitCode",
                                                                           "code_info": ["phone_number": "+31612345678"]]]),
                       .code(phone: "+31612345678"))
        XCTAssertEqual(TelegramData.authorization(["@type": "authorizationStateReady"]), .ready)
        XCTAssertEqual(TelegramData.userName(["@type": "user", "first_name": "Anna", "last_name": "Smit"]), "Anna Smit")
        XCTAssertEqual(TelegramData.userName(["@type": "user", "first_name": "", "usernames": ["active_usernames": ["anna"]]]), "@anna")
    }

    func testTelegramMessages() {
        let chat = TelegramData.Chat(id: -5, title: "Family", isGroup: true, unread: 0, order: 0)
        let text: [String: Any] = ["@type": "message", "id": 10, "date": 1_700_000_000, "is_outgoing": false,
                                   "sender_id": ["@type": "messageSenderUser", "user_id": 3],
                                   "content": ["@type": "messageText", "text": ["@type": "formattedText", "text": " dinner? "]]]
        let message = TelegramData.message(text, chat: chat, users: [3: "Jan"])
        XCTAssertEqual(message?.text, "dinner?")
        XCTAssertEqual(message?.sender, "Jan")
        XCTAssertEqual(message?.id, "telegram--5-10")
        XCTAssertEqual(message?.isMine, false)
        var mine = text
        mine["is_outgoing"] = true
        XCTAssertEqual(TelegramData.message(mine, chat: chat, users: [3: "Jan"])?.sender, "", "your own message has no sender")
        XCTAssertEqual(TelegramData.text(["@type": "messagePhoto", "caption": ["text": "beach"]]), tr("whatsapp.file.photo") + ": beach")
        XCTAssertEqual(TelegramData.text(["@type": "messageDocument", "document": ["file_name": "plan.pdf"]]), "plan.pdf")
        XCTAssertNil(TelegramData.text(["@type": "messagePinMessage"]), "a service message shows nothing")
        XCTAssertEqual(TelegramData.request(["@type": "getMe"]), #"{"@type":"getMe"}"#)
    }

    // MARK: Reactions from notifications

    func testReactionNoticesGoOnTheirMessage() {
        XCTAssertEqual(ChatCapture.reaction("\u{200E}Reageerde met 👍🏼 op Komt gord")?.emoji, "👍🏼")
        XCTAssertEqual(ChatCapture.reaction("Reageerde met 👍🏼 op Komt gord")?.target, "Komt gord")
        XCTAssertEqual(ChatCapture.reaction("Reacted ❤️ to: “See you at eight”")?.target, "See you at eight")
        XCTAssertEqual(ChatCapture.reaction("Hat mit 😂 auf „Bis dann“ reagiert")?.target, "Bis dann")
        XCTAssertNil(ChatCapture.reaction("Reacted 😂 to your message")?.target)
        XCTAssertNil(ChatCapture.reaction("I reacted 😂 to that"), "a message about reacting is a message")
        XCTAssertNil(ChatCapture.reaction("Reageerde snel"), "no emoji, no reaction")
        XCTAssertEqual(ChatInbox.key(app: "whatsapp", chat: "\u{200E}Mijn Schat❤️"), ChatInbox.key(app: "whatsapp", chat: "Mijn Schat❤️"))

        let now = Date()
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "whatsapp", name: "Mijn Schat", messages: [
            InboxMessage(id: "1", text: "Komt goed", date: now.addingTimeInterval(-60), fromMe: true),
            InboxMessage(id: "2", text: "Top", date: now.addingTimeInterval(-30), fromMe: true),
        ], unread: 0))
        let key = ChatInbox.key(app: "whatsapp", chat: "Mijn Schat")
        XCTAssertTrue(inbox.add(ChatNotice(app: "whatsapp", chat: "\u{200E}Mijn Schat", sender: "",
                                           text: "\u{200E}Reageerde met 👍🏼 op Komt goed", date: now), id: "n1"))
        XCTAssertEqual(inbox.threads.count, 1, "the reaction makes no chat of its own")
        XCTAssertEqual(inbox.threads[key]?.messages.count, 2, "nor a message")
        XCTAssertEqual(inbox.threads[key]?.messages.first?.reactions,
                       [InboxReaction(emoji: "👍🏼", count: 1, mine: false, people: ["Mijn Schat"])], "with who put it there")
        XCTAssertFalse(inbox.add(ChatNotice(app: "whatsapp", chat: "Mijn Schat", sender: "",
                                            text: "Reageerde met 👍🏼 op Komt goed", date: now), id: "n2"), "shown once")
    }

    func testAChatReadInItsAppIsReadInNook() {
        let now = Date()
        var inbox = ChatInbox()
        let messages = [InboxMessage(id: "1", text: "Hoi", date: now.addingTimeInterval(-60), fromMe: false),
                        InboxMessage(id: "2", text: "Ben je er?", date: now.addingTimeInterval(-30), fromMe: false)]
        inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: messages, unread: 2))
        let key = ChatInbox.key(app: "instagram", chat: "Anna")
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(2))
        // Read on the phone: the app's count drops, nothing new comes with it.
        XCTAssertTrue(inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [], unread: 0)))
        XCTAssertEqual(inbox.threads[key]?.readState, .read)
        // The same after Nook read it first.
        inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: messages + [
            InboxMessage(id: "3", text: "Hallo?", date: now, fromMe: false)], unread: 1))
        inbox.markRead(key)
        XCTAssertEqual(inbox.threads[key]?.readState, .readInNook)
        inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [], unread: 0))
        XCTAssertEqual(inbox.threads[key]?.readState, .read)
    }

    func testReactionsSayWhoPutThemThere() {
        let info: [String: Any] = ["reactions": ["reactions": [[
            "type": ["@type": "reactionTypeEmoji", "emoji": "👍"], "total_count": 3, "is_chosen": true,
            "recent_sender_ids": [["@type": "messageSenderUser", "user_id": 7], ["@type": "messageSenderUser", "user_id": 1]],
        ]]]]
        XCTAssertEqual(TelegramData.reactions(info, users: [7: "Anna", 1: "Me"], me: 1),
                       [InboxReaction(emoji: "👍", count: 3, mine: true, people: ["Anna"])], "you are not among the names")
        let slack: [String: Any] = ["reactions": [["name": "heart", "users": ["U1", "U2"], "count": 2]]]
        XCTAssertEqual(SlackData.reactions(slack, me: "U2", users: ["U1": "Jan", "U2": "Me"]).first?.people, ["Jan"])
        let tapbacks = [AppData.Tapback(target: "A", emoji: "❤️", adds: true, sender: "+31612345678", mine: false)]
        XCTAssertEqual(AppData.Tapback.reactions(tapbacks) { _ in "Opa Henk" }["A"]?.first?.people, ["Opa Henk"])
    }

    func testAChatSplitByMarksInItsNameIsOneAgain() throws {
        let now = Date()
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "whatsapp", name: "Arjan den Hartog", messages: [
            InboxMessage(id: "1", text: "Dat sowieso", date: now.addingTimeInterval(-600), fromMe: true)], unread: 0))
        // As an earlier version stored it: the same chat under a key with the mark in it, holding a newer message.
        let data = try JSONEncoder().encode(inbox)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var threads = try XCTUnwrap(json["threads"] as? [String: Any])
        threads["whatsapp|\u{200E}arjan den hartog"] = [
            "id": "whatsapp|\u{200E}arjan den hartog", "app": "whatsapp", "name": "\u{200E}Arjan den Hartog", "unread": 1,
            "messages": [["id": "n1", "text": "nou gwn", "date": now.timeIntervalSinceReferenceDate, "sender": ""]],
        ]
        json["threads"] = threads
        var split = try JSONDecoder().decode(ChatInbox.self, from: JSONSerialization.data(withJSONObject: json))
        split.trim()
        XCTAssertEqual(split.threads.count, 1, "one chat again")
        XCTAssertEqual(split.threads[ChatInbox.key(app: "whatsapp", chat: "Arjan den Hartog")]?.messages.last?.text, "nou gwn",
                       "with the newest message last, as its row shows it")
    }

    // MARK: The list's icon

    func testSummarySymbolMarksWhatCameWithTheMessage() {
        let date = Date(timeIntervalSince1970: 1)
        XCTAssertNil(InboxMessage(id: "1", text: "dinner?", date: date).summarySymbol, "plain text has no icon")
        var photo = InboxMessage(id: "2", text: "on the beach", date: date)
        photo.media = ChatMedia(kind: .photo)
        XCTAssertEqual(photo.summarySymbol, "photo")
        var picture = InboxMessage(id: "2b", text: "", date: date)
        picture.media = ChatMedia(kind: .file, name: "IMG_2041.JPG")
        XCTAssertEqual(picture.summarySymbol, "photo", "a file that is a picture shows as one, as its bubble does")
        picture.media = ChatMedia(kind: .file, name: "plan.pdf")
        XCTAssertEqual(picture.summarySymbol, "doc")
        var voice = InboxMessage(id: "3", text: "", date: date)
        voice.media = ChatMedia(kind: .voice)
        XCTAssertEqual(voice.summarySymbol, "waveform")
        var poll = InboxMessage(id: "4", text: "", date: date)
        poll.poll = ChatPoll(question: "Lunch?", options: [.init(text: "Pizza", votes: 0)])
        XCTAssertEqual(poll.summarySymbol, "chart.bar.fill")
        XCTAssertEqual(InboxMessage(id: "5", text: "Missed voice call", date: date).summarySymbol, "phone.down.fill")
        var gone = photo
        gone.deleted = true
        XCTAssertEqual(gone.summarySymbol, "nosign", "a deleted message says so, not what it held")
        XCTAssertNil(InboxMessage.notice(id: "6", date: date, membership: ChatMembership(.joined, people: ["Jan"])).summarySymbol,
                     "a line about the group has no icon")
    }

    // MARK: Calls

    func testCallLinesReadAsCalls() {
        XCTAssertEqual(ChatFormat.call("Incoming call"), ChatCall(outgoing: false))
        XCTAssertEqual(ChatFormat.call("Missed video call"), ChatCall(video: true, missed: true))
        XCTAssertEqual(ChatFormat.call("📞 Outgoing voice call (2:13)"), ChatCall(outgoing: true, seconds: 133))
        XCTAssertEqual(ChatFormat.call("Gemiste spraakoproep"), ChatCall(missed: true))
        XCTAssertEqual(ChatFormat.call("Verpasster Videoanruf")?.video, true)
        XCTAssertEqual(ChatFormat.call("Appel vocal manqué")?.missed, true)
        XCTAssertEqual(ChatFormat.call("Videollamada")?.video, true)
        XCTAssertEqual(ChatFormat.call("Voice call · 5 min")?.seconds, 300)
        XCTAssertNil(ChatFormat.call("call me?"), "a question about calling is a message")
        XCTAssertNil(ChatFormat.call("bel me over 5 min goed"))
        XCTAssertNil(ChatFormat.call("Call"), "one word alone says too little")
        XCTAssertNil(ChatFormat.call("FaceTime"))
        // Telegram's call reads back the same way, and every line of one is a call again.
        let line = TelegramData.text(["@type": "messageCall", "is_video": true, "duration": 75,
                                      "discard_reason": ["@type": "callDiscardReasonHungUp"]])
        XCTAssertEqual(line.flatMap(ChatFormat.call), ChatCall(video: true, seconds: 75))
        let missed = TelegramData.text(["@type": "messageCall", "discard_reason": ["@type": "callDiscardReasonMissed"]])
        XCTAssertEqual(missed.flatMap(ChatFormat.call), ChatCall(missed: true))
    }

    /// Every line Nook writes for a call reads back as one. Needs the real translations: `core-tests.sh` shims `tr()` to
    /// return the key, which is no call line in any language.
    func testCallTitlesReadBackAsCalls() throws {
        guard tr("chat.call.voice") != "chat.call.voice" else { throw XCTSkip("needs the translated call titles") }
        for call in [ChatCall(), ChatCall(video: true), ChatCall(missed: true), ChatCall(video: true, missed: true)] {
            XCTAssertEqual(ChatFormat.call(call.title(mine: false))?.video, call.video)
        }
    }

    func testCallsSayWhatTheyWere() {
        let missed = ChatCall(missed: true)
        XCTAssertEqual(missed.title(mine: false), tr("chat.call.missedVoice"))
        XCTAssertEqual(missed.title(mine: true), tr("chat.call.voice"), "a call nobody picked up at the other end is no missed call of yours")
        XCTAssertEqual(missed.detail(mine: true), tr("chat.call.outgoing") + " · " + tr("chat.call.noAnswer"))
        XCTAssertEqual(ChatCall(video: true, seconds: 3725).detail(mine: false), tr("chat.call.incoming") + " · 1:02:05")
        let message = InboxMessage(id: "1", text: "Missed voice call", date: Date())
        XCTAssertEqual(message.summary, "📞 " + tr("chat.call.missedVoice"))
    }

    // MARK: Teams

    func testTeamsSignInAnswers() {
        let code = TeamsData.deviceCode(["device_code": "D", "user_code": "ABCD-EFGH", "interval": 5, "expires_in": 900,
                                         "verification_uri": "https://microsoft.com/devicelogin"], now: now)
        XCTAssertEqual(code?.userCode, "ABCD-EFGH")
        XCTAssertEqual(code?.expires, now.addingTimeInterval(900))
        XCTAssertEqual(TeamsData.token(["error": "authorization_pending"]), .pending(slowDown: false))
        XCTAssertEqual(TeamsData.token(["error": "slow_down"]), .pending(slowDown: true))
        XCTAssertEqual(TeamsData.token(["access_token": "A", "refresh_token": "R", "expires_in": 60], now: now),
                       .token(access: "A", refresh: "R", expires: now.addingTimeInterval(60)))
        XCTAssertEqual(TeamsData.token(["error": "expired_token", "error_description": "AADSTS70020: expired\r\nTrace ID: x"]),
                       .failed("AADSTS70020: expired"))
        XCTAssertEqual(String(data: TeamsData.form(["scope": "Chat.Read offline_access", "a": "b&c"]), encoding: .utf8),
                       "a=b%26c&scope=Chat.Read%20offline_access")
    }

    func testTeamsChatsAndMessages() {
        let list: [String: Any] = ["value": [
            ["id": "1", "chatType": "oneOnOne", "members": [["userId": "me", "displayName": "Me"], ["userId": "u1", "displayName": "Anna"]],
             "lastMessagePreview": ["createdDateTime": "2026-10-22T09:00:00.123Z"],
             "viewpoint": ["lastMessageReadDateTime": "2026-10-22T08:00:00Z"]],
            ["id": "2", "chatType": "group", "topic": "Launch", "members": []],
            ["id": "3", "chatType": "meeting", "topic": "", "members": [["userId": "u2", "displayName": "Jan"]]],
            ["id": "4", "chatType": "oneOnOne", "members": [["userId": "u3", "displayName": "Lisa"]], "viewpoint": ["isHidden": true]]
        ]]
        let chats = TeamsData.chats(list, me: "me")
        XCTAssertEqual(chats.map(\.name), ["Anna", "Launch"], "a meeting without a topic and a hidden chat are left out")
        XCTAssertNotNil(chats[0].last)
        let history: [String: Any] = ["value": [
            ["id": "m2", "messageType": "message", "createdDateTime": "2026-10-22T09:00:00Z",
             "from": ["user": ["id": "u1", "displayName": "Anna"]], "body": ["contentType": "html", "content": "<p>Hi &amp; welcome</p><p>to</p>"]],
            ["id": "m1", "messageType": "message", "createdDateTime": "2026-10-22T07:00:00Z",
             "from": ["user": ["id": "me"]], "body": ["contentType": "text", "content": "morning"]],
            ["id": "s1", "messageType": "systemEventMessage", "createdDateTime": "2026-10-22T07:30:00Z", "body": ["content": ""]]
        ]]
        let messages = TeamsData.messages(history, chat: chats[0], me: "me")
        XCTAssertEqual(messages.map(\.text), ["morning", "Hi & welcome\nto"])
        XCTAssertTrue(messages[0].isMine)
        XCTAssertEqual(messages[1].sender, "", "a private chat needs no sender")
        XCTAssertEqual(TeamsData.unread(messages, readUntil: chats[0].readUntil), 1)
    }

    /// Read in the Teams app (or on the phone) while the chat's newest message stays the same: Nook reads it too at the
    /// next look at the list, without waiting for a new message, and shows it read in Teams as well.
    func testTeamsChatReadInTeamsIsReadInNook() {
        let newest = message("m2", "you there?", at: 2)
        var chat = TeamsData.Chat(id: "1", name: "Anna", isGroup: false, last: newest.date,
                                  readUntil: now.addingTimeInterval(0.5), preview: newest)
        XCTAssertNil(TeamsData.readInTeams(chat), "still unread in Teams: the history's count stands")

        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "teams", chat: "Anna")
        inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [message("m1", "hi", at: 1), newest],
                                unread: TeamsData.unread([message("m1", "hi", at: 1), newest], readUntil: chat.readUntil)))
        XCTAssertEqual(inbox.threads[key]?.readState, .unread(2))

        chat.readUntil = newest.date.addingTimeInterval(0.4)
        XCTAssertEqual(TeamsData.readInTeams(chat), 0)
        inbox.merge(BridgedChat(app: "teams", name: "Anna", messages: [newest], unread: TeamsData.readInTeams(chat), listed: true))
        XCTAssertEqual(inbox.threads[key]?.readState, .read, "read in Teams: read in Nook too, and in Teams as well")
    }

    /// Teams through the website is read every 15 s in the background, so a message shows without clicking its chat.
    func testTeamsIsReadOftenInTheBackground() {
        XCTAssertEqual(TeamsData.readGap(throughWebsite: true, ticksWaiting: false), 15)
        XCTAssertEqual(TeamsData.readGap(throughWebsite: false, ticksWaiting: true), 15)
        XCTAssertEqual(TeamsData.readGap(throughWebsite: false, ticksWaiting: false), 60, "Graph alone throttles harder")
    }

    func testTeamsChatReadBeforeGraphListsItsNewestMessage() {
        let last = ChatJSON.date("2026-10-22T09:00:00.123Z")
        let early: [String: Any] = ["value": [["id": "m1", "createdDateTime": "2026-10-22T08:59:00Z"]]]
        XCTAssertFalse(TeamsData.caughtUp(early, last: last), "the announced message is not listed yet: read the chat again")
        XCTAssertFalse(TeamsData.caughtUp(["value": []], last: last))
        let listed: [String: Any] = ["value": [["id": "m2", "createdDateTime": "2026-10-22T09:00:00Z"], ["id": "m1", "createdDateTime": "2026-10-22T08:59:00Z"]]]
        XCTAssertTrue(TeamsData.caughtUp(listed, last: last), "the same moment without its milliseconds")
        let notice: [String: Any] = ["value": [["id": "s1", "messageType": "systemEventMessage", "createdDateTime": "2026-10-22T09:00:00.123Z"]]]
        XCTAssertTrue(TeamsData.caughtUp(notice, last: last), "a system notice the list announced counts too")
        XCTAssertTrue(TeamsData.caughtUp(early, last: nil))
    }

    func testTeamsListsEveryChat() {
        let list: [String: Any] = ["value": [
            ["id": "1", "chatType": "oneOnOne", "members": [["userId": "me", "displayName": "Me"], ["userId": "u1", "displayName": "", "email": "guest@fabrikam.com"]]],
            ["id": "2", "chatType": "oneOnOne", "members": [["userId": "me", "displayName": "Me"]]],
            ["id": "3", "chatType": "group", "topic": "Launch", "members": [["userId": "me"], ["userId": "u2", "displayName": "Jan"]],
             "lastMessagePreview": ["id": "p1", "messageType": "message", "createdDateTime": "2026-10-22T09:00:00Z",
                                    "from": ["user": ["id": "u2", "displayName": "Jan"]], "body": ["contentType": "text", "content": "ship it"]]],
            ["id": "4", "chatType": "group", "topic": "Old", "members": [],
             "lastMessagePreview": ["id": "p2", "isDeleted": true, "createdDateTime": "2026-10-22T09:00:00Z", "body": ["content": "gone"]]]
        ]]
        let chats = TeamsData.chats(list, me: "me", myName: "Me")
        XCTAssertEqual(chats.map(\.name), ["guest@fabrikam.com", "Me", "Launch", "Old"],
                       "a guest without a name by their address, the chat with yourself after you")
        XCTAssertEqual(chats[2].preview?.id, "teams-p1")
        XCTAssertEqual(chats[2].preview?.text, "ship it")
        XCTAssertEqual(chats[2].preview?.sender, "Jan")
        XCTAssertEqual(chats[3].preview?.isDeleted, true, "a deleted message shows as deleted")
        XCTAssertEqual(chats[3].preview?.text, "")
        XCTAssertNil(chats[0].preview)
    }

    func testTeamsAccountsKeepTheirChatsApart() {
        let work = TeamsData.Account(id: "a", name: "Anna Smit", email: "anna@contoso.com")
        let school = TeamsData.Account(id: "b", name: "Anna Smit", email: "anna@uni.edu")
        XCTAssertEqual(work.label, "contoso.com")
        XCTAssertEqual(work.refreshAccount, "chats.teams.refresh.a")
        XCTAssertEqual(TeamsData.Account(id: "").refreshAccount, "chats.teams.refresh", "the one account of an earlier version")
        let chat = { (id: String, name: String) in TeamsData.Chat(id: id, name: name, isGroup: false) }
        let named = TeamsData.distinguish([[chat("1", "Jan"), chat("2", "Lisa")], [chat("3", "jan"), chat("4", "Bo")]],
                                          labels: [work.label, school.label])
        XCTAssertEqual(named[0].map(\.name), ["Jan (contoso.com)", "Lisa"])
        XCTAssertEqual(named[1].map(\.name), ["jan (uni.edu)", "Bo"])
        XCTAssertEqual(TeamsData.distinguish([[chat("1", "Jan"), chat("2", "Jan")]], labels: ["x"])[0].map(\.name), ["Jan", "Jan"],
                       "one account alone keeps its names")
    }

    func testTeamsAccountsAreNamedForTheSidebar() {
        typealias Linked = TeamsData.LinkedAccount
        XCTAssertEqual(TeamsData.accountNames([Linked(key: "a", label: "contoso.com", email: "anna@contoso.com")]), [:],
                       "one account: its chats name none")
        XCTAssertEqual(TeamsData.accountNames([Linked(key: "a", label: "contoso.com", email: "anna@contoso.com"),
                                               Linked(key: "b", label: "uni.edu", email: "anna@uni.edu")]),
                       ["a": "contoso.com", "b": "uni.edu"])
        XCTAssertEqual(TeamsData.accountNames([Linked(key: "web:1", label: "Anna de Vries", email: "anna@contoso.com"),
                                               Linked(key: "web:2", label: "Anna de Vries", email: "anna@fabrikam.com")]),
                       ["web:1": "anna@contoso.com", "web:2": "anna@fabrikam.com"], "the same name in two organizations")
        XCTAssertEqual(TeamsData.accountNames([Linked(key: "web:1", label: "Anna de Vries", email: "Anna@contoso.com"),
                                               Linked(key: "g", label: "contoso.com", email: "anna@contoso.com")]), [:],
                       "one address through the website and Graph is one account")
    }

    // MARK: Nook's chat helper

    func testNetworksGoToTheirApps() {
        XCTAssertEqual(ChatServiceData.app(network: "Instagram", account: "instagramgo"), "instagram")
        XCTAssertEqual(ChatServiceData.app(network: "Facebook/Messenger", account: "facebookgo"), "messenger")
        XCTAssertEqual(ChatServiceData.app(network: "", account: "discordgo"), "discord")
        XCTAssertEqual(ChatServiceData.app(network: "Twitter/X", account: "twitter"), "x")
        XCTAssertEqual(ChatServiceData.app(network: "Signal", account: "signal"), "signal")
        XCTAssertNil(ChatServiceData.app(network: "Google Messages", account: "gmessages"), "a network without a source is left out")
        XCTAssertNil(ChatServiceData.app(network: "Beeper", account: "hungryserv"), "Beeper is no app of its own in Nook")
    }

    func testChatHelperChatsAndMessages() {
        let list: [String: Any] = ["items": [
            ["id": "!a:nook.local", "accountID": "instagramgo", "network": "Instagram", "title": "Anna", "type": "single",
             "unreadCount": 2, "lastActivity": "2026-10-22T09:00:00.000Z", "account": "anna.ig"],
            ["id": "!b", "accountID": "discordgo", "title": "Gamers", "type": "group", "isArchived": true],
            ["id": "!c", "accountID": "gmessages", "title": "Bank", "type": "single"]
        ]]
        let chats = ChatServiceData.chats(list)
        XCTAssertEqual(chats.map(\.app), ["instagram"])
        XCTAssertEqual(chats.first?.unread, 2)
        XCTAssertEqual(chats.first?.account, "anna.ig")
        var inbox = ChatInbox()
        let msg = InboxMessage(id: "1", text: "Hoi", date: Date(), fromMe: false)
        inbox.merge(BridgedChat(app: "instagram", name: "Anna", messages: [msg], unread: 2, account: "anna.ig"))
        let key = ChatInbox.key(app: "instagram", chat: "Anna")
        XCTAssertEqual(inbox.threads[key]?.account, "anna.ig")
        let group = ChatServiceData.Chat(id: "!g", app: "discord", title: "Gamers", isGroup: true, unread: 0, last: nil)
        let history: [String: Any] = ["items": [
            ["id": "2", "timestamp": "2026-10-22T09:00:00Z", "text": "gg", "senderName": "Jan", "isSender": false],
            ["id": "1", "timestamp": "2026-10-22T08:00:00Z", "text": "", "type": "IMAGE", "isSender": true],
            ["id": "3", "timestamp": "2026-10-22T09:01:00Z", "text": "👍", "type": "REACTION"]
        ]]
        let messages = ChatServiceData.messages(history, chat: group)
        XCTAssertEqual(messages.map(\.text), [tr("whatsapp.file.photo"), "gg"])
        XCTAssertTrue(messages[0].isMine)
        XCTAssertEqual(messages[1].sender, "Jan")
        XCTAssertEqual(messages[1].id, "nook-!g-2")
    }

    // MARK: As bubbles

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testRunsByOneAuthor() {
        let items = [
            ChatTimeline.Item(id: "a", author: "Jan", date: now),
            ChatTimeline.Item(id: "b", author: "Jan", date: now.addingTimeInterval(30)),
            ChatTimeline.Item(id: "c", author: "Anna", date: now.addingTimeInterval(40)),
            // Over an hour later, the same day: still the same run.
            ChatTimeline.Item(id: "d", author: "Anna", date: now.addingTimeInterval(40 + 90 * 60))
        ]
        XCTAssertEqual(ChatTimeline.entries(items, now: now, calendar: calendar), [
            .message(id: "a", first: true, last: false),
            .message(id: "b", first: false, last: true),
            .message(id: "c", first: true, last: false),
            .message(id: "d", first: false, last: true)
        ])
    }

    func testADayLineWhereANewDayStarts() {
        let yesterday = now.addingTimeInterval(-86_400)
        let items = [
            ChatTimeline.Item(id: "a", author: "Jan", date: yesterday),
            ChatTimeline.Item(id: "b", author: "Jan", date: now)
        ]
        XCTAssertEqual(ChatTimeline.entries(items, now: now, calendar: calendar), [
            .day(id: "day-a", label: tr("chat.day.yesterday")),
            .message(id: "a", first: true, last: true),
            .day(id: "day-b", label: tr("chat.day.today")),
            .message(id: "b", first: true, last: true)
        ])
    }

    func testNoDayLineWhenEverythingIsFromToday() {
        let items = [ChatTimeline.Item(id: "a", author: "Jan", date: now), ChatTimeline.Item(id: "b", author: "", date: nil)]
        XCTAssertEqual(ChatTimeline.entries(items, now: now, calendar: calendar), [
            .message(id: "a", first: true, last: true),
            .message(id: "b", first: true, last: true)
        ])
    }

    func testDayLabels() {
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(ChatTimeline.dayLabel(now, now: now, calendar: calendar, locale: locale), tr("chat.day.today"))
        XCTAssertEqual(ChatTimeline.dayLabel(now.addingTimeInterval(-86_400), now: now, calendar: calendar, locale: locale),
                       tr("chat.day.yesterday"))
        let threeDaysAgo = ChatTimeline.dayLabel(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar, locale: locale)
        XCTAssertFalse(threeDaysAgo.contains(where: \.isNumber), "a weekday: \(threeDaysAgo)")
        let longAgo = ChatTimeline.dayLabel(now.addingTimeInterval(-400 * 86_400), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(longAgo.contains("2025"), "another year names it: \(longAgo)")
    }

    func testEmojiOnly() {
        XCTAssertTrue(ChatTimeline.isEmojiOnly("😂"))
        XCTAssertTrue(ChatTimeline.isEmojiOnly("👍🏽 ❤️"))
        XCTAssertTrue(ChatTimeline.isEmojiOnly("👨‍👩‍👧"))
        XCTAssertFalse(ChatTimeline.isEmojiOnly("ok 👍"))
        XCTAssertFalse(ChatTimeline.isEmojiOnly("😂😂😂😂"))
        XCTAssertFalse(ChatTimeline.isEmojiOnly("1"))
        XCTAssertFalse(ChatTimeline.isEmojiOnly(""))
    }

    func testColorPerPerson() {
        XCTAssertEqual(ChatTimeline.colorIndex(for: "Jan", count: 6), ChatTimeline.colorIndex(for: "jan", count: 6))
        XCTAssertTrue((0..<6).contains(ChatTimeline.colorIndex(for: "Anna", count: 6)))
        XCTAssertEqual(ChatTimeline.colorIndex(for: "Anna", count: 0), 0)
        let spread = Set(["Anna", "Jan", "Piet", "Klaas", "Mies", "Bram", "Sara", "Tom"].map { ChatTimeline.colorIndex(for: $0, count: 6) })
        XCTAssertGreaterThan(spread.count, 2)
    }

    // MARK: For Nook's answers

    func testFindsAChatByName() {
        var inbox = ChatInbox()
        inbox.add(notice("Anna de Vries", "hi"), id: "1")
        inbox.add(notice("Annabel", "yo", at: 10), id: "2")
        inbox.add(notice("Família", "jantar", app: "signal", at: 20), id: "3")
        XCTAssertEqual(inbox.thread(named: "annabel")?.name, "Annabel", "exact first")
        XCTAssertEqual(inbox.thread(named: "Anna de")?.name, "Anna de Vries")
        XCTAssertEqual(inbox.thread(named: "familia")?.app, "signal", "without accents")
        XCTAssertNil(inbox.thread(named: "familia", app: "telegram"))
        XCTAssertNil(inbox.thread(named: "  "))
    }

    func testOverviewAndTranscript() {
        var inbox = ChatInbox()
        inbox.add(notice("Family", "dinner?", sender: "Jan"), id: "1")
        let thread = inbox.sorted[0]
        let overview = ChatInbox.overview(inbox.sorted)
        XCTAssertTrue(overview.hasPrefix("- Telegram · Family (1 unread) · "), overview)
        XCTAssertTrue(overview.hasSuffix(" · Jan: dinner?"), overview)
        XCTAssertTrue(ChatInbox.transcript(thread).hasSuffix("] Jan: dinner?"))
    }

    func testSearchFindsYourOwnMessagesInEveryApp() {
        let teams = InboxThread(id: "teams|aron", app: "teams", name: "Aron", messages: [
            InboxMessage(id: "1", text: "Zijn de stopcontacten al binnen?", date: now, fromMe: true),
            InboxMessage(id: "2", text: "Nog niet", date: now.addingTimeInterval(60))
        ])
        let whatsApp = InboxThread(id: "wa|anna", app: "whatsapp", name: "Anna", messages: [
            InboxMessage(id: "3", text: "Stopcontácten gekocht!", date: now.addingTimeInterval(120), fromMe: true)
        ])
        let found = ChatInbox.search([teams, whatsApp], query: "stopcontacten").split(separator: "\n")
        XCTAssertEqual(found.count, 2, "sent messages of every app, accents ignored")
        XCTAssertTrue(found[0].hasPrefix("- WhatsApp · Anna · "), "newest first")
        XCTAssertTrue(found[0].hasSuffix(" · You: Stopcontácten gekocht!"), String(found[0]))
        XCTAssertTrue(found[1].hasSuffix(" · You: Zijn de stopcontacten al binnen?"), String(found[1]))
        XCTAssertEqual(ChatInbox.search([teams], query: "stopcontacten binnen").split(separator: "\n").count, 1, "every word")
        XCTAssertEqual(ChatInbox.search([teams], query: "lamp"), "")
        XCTAssertEqual(ChatInbox.search([teams], query: "  "), "")
        XCTAssertTrue(ChatInbox.transcript(teams).contains("] You: Zijn de stopcontacten"), "your own message is yours")
    }

    // MARK: Sent, delivered, read

    func testReceiptsOnlyMoveForward() {
        XCTAssertEqual(ChatReceipt.sent.advanced(to: .read), .read)
        XCTAssertEqual(ChatReceipt.read.advanced(to: .delivered), .read, "a late delivery never takes the blue ticks back")
        XCTAssertEqual(ChatReceipt.read.advanced(to: .failed), .failed, "a failure always shows")
        XCTAssertEqual(ChatReceipt(status: "played"), .read)
        XCTAssertNil(ChatReceipt(status: "typing"))
        XCTAssertEqual(ChatReceipt(ack: 3), .read, "OpenWA's numeric ack, without a status word")
        XCTAssertEqual(ChatReceipt(ack: 2), .delivered)
        XCTAssertEqual(ChatReceipt(ack: -1), .failed)
        XCTAssertNil(ChatReceipt(ack: 9))
        let reader = ChatReader(name: "Anna", receipt: .delivered, date: now)
        XCTAssertEqual(reader.advanced(to: .read, at: now.addingTimeInterval(60)).date, now.addingTimeInterval(60))
        XCTAssertEqual(reader.advanced(to: .delivered, at: now.addingTimeInterval(60)), reader, "nothing new keeps the time")
    }

    func testAGroupsTicksWaitForEveryMember() {
        let anna = ChatReader(name: "Anna", receipt: .read)
        let jan = ChatReader(name: "Jan", receipt: .delivered)
        XCTAssertEqual(ChatReceipts.overall([anna], members: nil, current: .sent), .sent, "without the members nothing moves")
        XCTAssertEqual(ChatReceipts.overall([anna], members: 2, current: .sent), .sent, "one of two answered")
        XCTAssertEqual(ChatReceipts.overall([anna, jan], members: 2, current: .sent), .delivered, "both have it")
        XCTAssertEqual(ChatReceipts.overall([anna, ChatReader(name: "Jan", receipt: .read)], members: 2, current: .sent), .read)
        XCTAssertEqual(ChatReceipts.overall([anna, jan], members: 2, current: .failed), .failed)
    }

    func testAMessagesInfoListsEveryone() {
        let early = ChatReader(name: "Jan", receipt: .read, date: now)
        let late = ChatReader(name: "Anna", receipt: .read, date: now.addingTimeInterval(60))
        let has = ChatReader(name: "Bo", receipt: .delivered)
        let all = ChatReceipts.everyone([late, has, early], members: ["Anna", "Bo", "Jan", "Lisa", ""])
        XCTAssertEqual(all.map(\.name), ["Jan", "Anna", "Bo", "Lisa"], "who read it first on top, then who has it, then the rest")
        XCTAssertEqual(all.last?.receipt, .sent)
        XCTAssertEqual(ChatReceipts.everyone([ChatReader(name: "Gone", receipt: .read)], members: ["Anna"]).map(\.name),
                       ["Gone", "Anna"], "someone who left since still shows")
        let noah = ChatReceipts.everyone([ChatReader(name: "Noah", receipt: .delivered)], members: ["Noah✝️", "Émile 🙂"])
        XCTAssertEqual(noah.map(\.name), ["Noah", "Émile 🙂"], "one person with a sign in one list shows once")
        XCTAssertEqual(ChatReceipts.everyone([ChatReader(name: "emile", receipt: .read)], members: ["Émile 🙂"]).count, 1)
    }

    func testAPrivateChatsInfoNamesItsPerson() {
        XCTAssertEqual(ChatReceipts.person("Papa", receipt: .read, date: now),
                       [ChatReader(name: "Papa", receipt: .read, date: now)])
        XCTAssertEqual(ChatReceipts.person("Papa", receipt: .delivered, date: nil).map(\.receipt), [.delivered])
        XCTAssertTrue(ChatReceipts.person("Papa", receipt: .sent, date: nil).isEmpty, "only sent: nothing to tell yet")
        XCTAssertTrue(ChatReceipts.person("Papa", receipt: .failed, date: nil).isEmpty)
        XCTAssertTrue(ChatReceipts.person("Papa", receipt: nil, date: nil).isEmpty)
        XCTAssertEqual(ChatReceipts.everyone([ChatReader(name: "", receipt: .read, date: now)], members: ["Anna"]).map(\.name),
                       ["Anna"], "a group never lists a reader without a name")

        var thread = InboxThread(id: "messages|papa", app: "messages", name: "Papa")
        thread.messages = [message("1", "hoi", mine: false), message("2", "hey", mine: true)]
        XCTAssertTrue(thread.isPrivate)
        thread.members = ["Anna", "Jan"]
        XCTAssertFalse(thread.isPrivate)
    }

    func testTheChatHelperSaysWhoReadYourMessage() {
        var group = ChatServiceData.Chat(id: "!g", app: "signal", title: "Club", isGroup: true, unread: 0, last: nil)
        group.me = "me"
        group.people = ["me": "Me", "a": "Anna", "b": "Bo"]
        let message: [String: Any] = [
            "sendStatus": ["deliveredToUsers": ["a", "b", "me"]],
            "seen": ["a": "2026-10-22T09:14:56Z", "b": false, "me": true],
        ]
        let readers = ChatServiceData.readers(message, chat: group)
        XCTAssertEqual(readers?.map(\.name), ["Anna", "Bo"])
        XCTAssertEqual(readers?.map(\.receipt), [.read, .delivered])
        XCTAssertEqual(readers?.first?.date, ChatJSON.date("2026-10-22T09:14:56Z"))

        let person = ChatServiceData.Chat(id: "!p", app: "instagram", title: "Papa", isGroup: false, unread: 0, last: nil)
        let seen = ChatServiceData.readers(["seen": "2026-10-22T09:14:56Z"], chat: person)
        XCTAssertEqual(seen, [ChatReader(name: "", receipt: .read, date: ChatJSON.date("2026-10-22T09:14:56Z"))])
        XCTAssertNil(ChatServiceData.readers(["seen": false], chat: person), "nothing said, nothing listed")
    }

    func testEveryMessageOfYoursHasTicks() {
        let filled = ChatReceipts.filled([
            (true, nil), (false, nil), (true, .sent), (true, nil), (true, .read), (true, .delivered), (true, .failed), (true, nil),
        ])
        XCTAssertEqual(filled, [.read, nil, .read, .read, .read, .delivered, .failed, .sent],
                       "older ones go as far as a later one did; theirs have none; a red mark stays; the newest unknown has one tick")
        XCTAssertEqual(ChatReceipts.filled([(true, .pending), (true, nil)]), [.pending, .sent], "a clock stays a clock")
        XCTAssertEqual(ChatReceipts.filled([(true, .pending), (true, .read)]), [.read, .read],
                       "a clock before a message that went out is one its app never took back")
    }

    func testAChatListShowsTheTicksOfTheMessageItShows() {
        let receipts = ChatReceipts.filled([(true, .delivered), (true, .read), (false, nil)])
        let ids = ["mine", "hidden", "theirs"]
        XCTAssertEqual(ChatReceipts.newest(receipts, ids: ids, shown: "mine"), .read,
                       "a message you hid after yours: the list shows your message's own ticks")
        XCTAssertNil(ChatReceipts.newest(receipts, ids: ids, shown: "theirs"), "their message has none")
        XCTAssertNil(ChatReceipts.newest(receipts, ids: ids, shown: nil), "an empty chat has none")
    }

    func testAMemberWhoWroteLaterHasReadYourMessage() {
        let anna = ChatReader(name: "Anna", receipt: .sent)
        let bo = ChatReader(name: "Bo", receipt: .delivered)
        let filled = ChatReceipts.filledReaders([[anna, bo], [], []], speakers: [nil, ("anna", now), nil])
        XCTAssertEqual(filled[0].map(\.receipt), [.read, .delivered])
        XCTAssertEqual(filled[0].first?.date, now, "read no later than when they wrote")
        let before = ChatReceipts.filledReaders([[], [anna]], speakers: [("Anna", now), nil])
        XCTAssertEqual(before[1].map(\.receipt), [.sent], "a message before yours says nothing")
    }

    func testAnOlderMessageIsReadByWhoReadALaterOne() {
        let anna = { (receipt: ChatReceipt, date: Date?) in ChatReader(name: "Anna", receipt: receipt, date: date) }
        let bo = { (receipt: ChatReceipt) in ChatReader(name: "Bo", receipt: receipt) }
        let filled = ChatReceipts.filledReaders([
            [anna(.sent, nil), bo(.sent)],
            [],
            [anna(.delivered, now), bo(.sent)],
            [anna(.read, now), bo(.delivered)],
        ])
        XCTAssertEqual(filled[0], [anna(.read, nil), bo(.delivered)], "without a time of its own: when is not known")
        XCTAssertEqual(filled[1], [])
        XCTAssertEqual(filled[2], [anna(.read, nil), bo(.delivered)])
        XCTAssertEqual(filled[3], [anna(.read, now), bo(.delivered)], "the newest keeps what its app said")
        XCTAssertEqual(ChatReceipts.overall(of: filled[0]), .delivered)

        // Two members called Jan are told apart by their id: one's read is never passed on to the other.
        let jan1 = { (receipt: ChatReceipt) in ChatReader(name: "Jan", receipt: receipt, key: "j1") }
        let jan2 = { (receipt: ChatReceipt) in ChatReader(name: "Jan", receipt: receipt, key: "j2") }
        let twins = ChatReceipts.filledReaders([[jan1(.sent), jan2(.sent), ChatReader(name: "Jan", receipt: .sent)],
                                                [jan1(.read), jan2(.delivered)]])
        XCTAssertEqual(twins[0].map(\.receipt), [.read, .delivered, .sent], "a name two people share matches neither")
        XCTAssertEqual(twins[0].map(\.key), ["j1", "j2", nil])
        XCTAssertNil(ChatReceipts.overall(of: []))

        // In a private chat, their message after yours says yours reached them; in a group it says nothing of the rest.
        XCTAssertEqual(ChatReceipts.filled([(true, nil), (false, nil)], private: true), [.delivered, nil])
        XCTAssertEqual(ChatReceipts.filled([(true, nil), (false, nil)]), [.sent, nil])
        XCTAssertEqual(ChatReceipts.filled([(false, nil), (true, nil)], private: true), [nil, .sent])
    }

    func testWhoIsTyping() {
        var state = ChatTypingState()
        let soon = now.addingTimeInterval(5)
        state.typing(ChatTypist(id: "jan", name: "Jan", kind: .text, until: soon), in: "g")
        state.typing(ChatTypist(id: "jan", name: "Jan", kind: .recording, until: soon), in: "g")
        XCTAssertEqual(state.typists(in: "g", now: now).map(\.kind), [.recording], "a new word replaces their earlier one")
        state.typing(ChatTypist(id: "anna", name: "Anna", kind: .text, until: now.addingTimeInterval(20)), in: "g")
        XCTAssertEqual(state.nextExpiry, soon)
        XCTAssertTrue(state.expire(now: now.addingTimeInterval(6)))
        XCTAssertEqual(state.typists(in: "g", now: now.addingTimeInterval(6)).map(\.id), ["anna"])
        XCTAssertTrue(state.stopped("anna", in: "g"))
        XCTAssertFalse(state.stopped("anna", in: "g"))
        XCTAssertNil(state.nextExpiry, "no one types anywhere")

        // What the chats show leaves out when a word runs out: an app repeating it does not change what is shown.
        var repeated = ChatTypingState()
        repeated.typing(ChatTypist(id: "jan", name: "Jan", kind: .text, until: soon), in: "g")
        let shown = repeated.shown
        repeated.typing(ChatTypist(id: "jan", name: "Jan", kind: .text, until: now.addingTimeInterval(15)), in: "g")
        XCTAssertEqual(repeated.shown, shown, "the same person typing again shows the same")
        repeated.typing(ChatTypist(id: "jan", name: "Jan", kind: .recording, until: soon), in: "g")
        XCTAssertNotEqual(repeated.shown, shown, "recording instead of typing shows otherwise")

        XCTAssertNil(ChatTypingLine.text([]))
        XCTAssertEqual(ChatTypingLine.text([ChatTypist(id: "p", name: "", kind: .text, until: soon)]), tr("chat.typing"))
        XCTAssertEqual(ChatTypingLine.text([ChatTypist(id: "j", name: "Jan", kind: .recording, until: soon)]),
                       tr("chat.recording.named", "Jan"))
        XCTAssertEqual(ChatTypingLine.text([ChatTypist(id: "j", name: "Jan", kind: .text, until: soon),
                                            ChatTypist(id: "a", name: "Anna", kind: .text, until: soon)]),
                       tr("chat.typing.two", "Jan", "Anna"))
        XCTAssertEqual(ChatTypingLine.text((0..<3).map { ChatTypist(id: "\($0)", name: "P\($0)", kind: .text, until: soon) }),
                       tr("chat.typing.many", 3))
    }

    func testTheChatHelperAndTelegramSayWhoTypes() {
        XCTAssertEqual(ChatServiceData.event(["type": "typing", "chatID": "!r", "userID": "@signal_x", "name": "Jan",
                                              "kind": "recording", "timeoutMs": 5000]),
                       .typing(chat: "!r", person: "@signal_x", name: "Jan", kind: .recording, seconds: 5))
        XCTAssertEqual(ChatServiceData.event(["type": "typing", "chatID": "!r", "userID": "@signal_x", "timeoutMs": 0]),
                       .typing(chat: "!r", person: "@signal_x", name: "", kind: .text, seconds: 0))
        XCTAssertEqual(ChatServiceData.event(["type": "typing", "chatID": "!r"]), .other)

        let typing: [String: Any] = ["chat_id": 7, "sender_id": ["@type": "messageSenderUser", "user_id": 9],
                                     "action": ["@type": "chatActionUploadingPhoto"]]
        XCTAssertEqual(TelegramData.chatAction(typing)?.kind, .uploading)
        var cancel = typing
        cancel["action"] = ["@type": "chatActionCancel"]
        XCTAssertEqual(TelegramData.chatAction(cancel)?.user, 9)
        XCTAssertNil(TelegramData.chatAction(cancel)?.kind)
        var sticker = typing
        sticker["action"] = ["@type": "chatActionChoosingSticker"]
        XCTAssertNil(TelegramData.chatAction(sticker))
    }

    func testEachAppsStatusAsTicks() {
        XCTAssertEqual(ChatReceipts.messages(sent: true, delivered: true, read: true, failed: false), .read)
        XCTAssertEqual(ChatReceipts.messages(sent: true, delivered: true, read: false, failed: false), .delivered)
        XCTAssertEqual(ChatReceipts.messages(sent: false, delivered: false, read: false, failed: false), .pending)
        XCTAssertEqual(ChatReceipts.messages(sent: true, delivered: false, read: false, failed: true), .failed)
        XCTAssertEqual(ChatReceipts.whatsAppDesktop(status: 5), .delivered)
        XCTAssertEqual(ChatReceipts.whatsAppDesktop(status: 8), .read)
        XCTAssertNil(ChatReceipts.whatsAppDesktop(status: 0), "an unknown status shows no ticks rather than wrong ones")
        XCTAssertEqual(ChatReceipts.telegram(message: 5, readUpTo: 5, pending: false, failed: false), .read)
        XCTAssertEqual(ChatReceipts.telegram(message: 6, readUpTo: 5, pending: false, failed: false), .sent)
        XCTAssertEqual(ChatReceipts.telegram(message: 6, readUpTo: 5, pending: true, failed: false), .pending)
    }

    func testABridgeMovesTheTicksOfMessagesTheChatHas() {
        var inbox = ChatInbox()
        let key = ChatInbox.key(app: "messages", chat: "Family")
        var sent = message("imessage-1", "on my way", mine: true)
        sent.receipt = .sent
        inbox.merge(BridgedChat(app: "messages", name: "Family", messages: [sent], unread: 0, members: ["Anna", "Jan"]))
        XCTAssertEqual(inbox.threads[key]?.members, ["Anna", "Jan"])
        XCTAssertTrue(inbox.threads[key]?.isGroup ?? false, "more than one other person is a group, before anyone wrote")
        var read = sent
        read.receipt = .read
        read.readers = [ChatReader(name: "Anna", receipt: .read, date: now)]
        XCTAssertTrue(inbox.merge(BridgedChat(app: "messages", name: "Family", messages: [read], unread: 0)))
        XCTAssertEqual(inbox.threads[key]?.messages.first?.receipt, .read)
        XCTAssertEqual(inbox.threads[key]?.messages.first?.readers?.map(\.name), ["Anna"])
        XCTAssertEqual(inbox.threads[key]?.messages.count, 1)
        // A late "delivered" never takes the blue ticks back.
        var late = sent
        late.receipt = .delivered
        XCTAssertFalse(inbox.merge(BridgedChat(app: "messages", name: "Family", messages: [late], unread: 0)))
        XCTAssertEqual(inbox.threads[key]?.messages.first?.receipt, .read)
    }

    func testReceiptsSurviveARestart() throws {
        var inbox = ChatInbox()
        var sent = message("slack-1", "hi", mine: true)
        sent.receipt = .delivered
        sent.readers = [ChatReader(name: "Anna", receipt: .read, date: now)]
        inbox.merge(BridgedChat(app: "slack", name: "Team", messages: [sent], unread: nil, members: ["Anna", "Jan"]))
        let kept = try JSONDecoder().decode(ChatInbox.self, from: try JSONEncoder().encode(inbox))
        XCTAssertEqual(kept, inbox)
        // An inbox saved before receipts still loads.
        let old = #"{"threads":{"slack|team":{"id":"slack|team","app":"slack","name":"Team","unread":0,"messages":[{"id":"1","sender":"","text":"hi","date":0,"fromMe":true}]}}}"#
        let loaded = try JSONDecoder().decode(ChatInbox.self, from: Data(old.utf8))
        XCTAssertNil(loaded.threads["slack|team"]?.messages.first?.receipt)
        XCTAssertNil(loaded.threads["slack|team"]?.members)
    }

    func testTelegramReceiptsAndPeople() {
        let chat = TelegramData.chat(["@type": "chat", "id": -7, "title": "Club", "last_read_outbox_message_id": 20,
                                      "type": ["@type": "chatTypeBasicGroup", "basic_group_id": 77]])
        XCTAssertEqual(chat?.readOutbox, 20)
        XCTAssertEqual(chat?.basicGroup, 77)
        XCTAssertNil(chat?.supergroup)
        let outgoing: [String: Any] = ["@type": "message", "id": 20, "date": 1_700_000_000, "is_outgoing": true,
                                       "content": ["@type": "messageText", "text": ["@type": "formattedText", "text": "hi"]]]
        XCTAssertEqual(chat.flatMap { TelegramData.message(outgoing, chat: $0, users: [:]) }?.receipt, .read)
        var newer = outgoing
        newer["id"] = 21
        XCTAssertEqual(chat.flatMap { TelegramData.message(newer, chat: $0, users: [:]) }?.receipt, .sent)
        newer["sending_state"] = ["@type": "messageSendingStatePending"]
        XCTAssertEqual(chat.flatMap { TelegramData.message(newer, chat: $0, users: [:]) }?.receipt, .pending)
        var theirs = outgoing
        theirs["is_outgoing"] = false
        XCTAssertNil(chat.flatMap { TelegramData.message(theirs, chat: $0, users: [:]) }?.receipt, "their message has no ticks")

        XCTAssertEqual(TelegramData.members(["@type": "basicGroupFullInfo", "members": [
            ["@type": "chatMember", "member_id": ["@type": "messageSenderUser", "user_id": 3]],
            ["@type": "chatMember", "member_id": ["@type": "messageSenderChat", "chat_id": -9]]
        ]]), [3])
        let viewers = TelegramData.viewers(["@type": "messageViewers", "viewers": [["@type": "messageViewer", "user_id": 3,
                                                                                     "view_date": 1_700_000_100]]])
        XCTAssertEqual(viewers.map { $0.user }, [3])
        XCTAssertEqual(viewers.first?.date, Date(timeIntervalSince1970: 1_700_000_100))
        XCTAssertEqual(TelegramData.viewers(["@type": "users", "user_ids": [4, 5]]).map { $0.user }, [4, 5])
    }

    func testOtherAppsNameAGroupsPeopleAndSayYourMessageWasSent() {
        let beeper = ChatServiceData.chats(["items": [
            ["id": "!g", "accountID": "discordgo", "title": "Gamers", "type": "group",
             "participants": ["items": [["id": "@me", "fullName": "Me", "isSelf": true], ["id": "@jan", "fullName": "Jan"],
                                        ["id": "@bo", "username": "bo"]]]]
        ]])
        XCTAssertEqual(beeper.first?.members, ["Jan", "bo"])
        let mine = ChatServiceData.messages(["items": [["id": "1", "timestamp": "2026-10-22T08:00:00Z", "text": "gg", "isSender": true]]],
                                       chat: beeper[0])
        XCTAssertEqual(mine.first?.receipt, .sent)

        let teams = TeamsData.chats(["value": [
            ["id": "c1", "chatType": "group", "topic": "Launch", "members": [
                ["userId": "me", "displayName": "Me"], ["userId": "u2", "displayName": "Anna"]]]
        ]], me: "me")
        XCTAssertEqual(teams.first?.members, ["Anna"])

        XCTAssertEqual(SlackData.members(["members": ["U1", "U2", "U3"]], users: ["U2": "Anna"], me: "U1"), ["Anna", "U3"])
    }

    func testTelegramAnswersAndReactionsShowAsEveryAppsDo() {
        let chat = TelegramData.Chat(id: -5, title: "Family", isGroup: true, unread: 0, order: 0)
        let object: [String: Any] = [
            "@type": "message", "id": 9, "date": 1_700_000_000,
            "content": ["@type": "messageText", "text": ["text": "Yes!"]],
            "reply_to": ["@type": "messageReplyToMessage", "chat_id": -5, "message_id": 7],
            "interaction_info": ["reactions": ["reactions": [
                ["type": ["@type": "reactionTypeEmoji", "emoji": "❤️"], "total_count": 1, "is_chosen": false],
                ["type": ["@type": "reactionTypeEmoji", "emoji": "👍"], "total_count": 3, "is_chosen": true],
                ["type": ["@type": "reactionTypeCustomEmoji", "custom_emoji_id": 1], "total_count": 1, "is_chosen": false],
            ]]],
        ]
        let message = TelegramData.message(object, chat: chat, users: [:])
        XCTAssertEqual(message?.quote, InboxQuote(id: "telegram--5-7"))
        XCTAssertEqual(message?.reactions, [InboxReaction(emoji: "👍", count: 3, mine: true), InboxReaction(emoji: "❤️", count: 1, mine: false)])
        let add = TelegramData.reaction("👍", chat: -5, message: 9, add: true)
        XCTAssertEqual(add["@type"] as? String, "addMessageReaction")
        XCTAssertEqual(TelegramData.reaction("👍", chat: -5, message: 9, add: false)["@type"] as? String, "removeMessageReaction")

        // An answer shows what it answers, found in the chat; a reaction you add shows at once.
        var inbox = ChatInbox()
        let answered = InboxMessage(id: "telegram--5-7", sender: "Anna", text: "Dinner?", date: Date(timeIntervalSince1970: 1_699_999_000))
        inbox.merge(BridgedChat(app: "telegram", name: "Family", messages: [answered, message!], unread: 0))
        let id = ChatInbox.key(app: "telegram", chat: "Family")
        XCTAssertEqual(inbox.threads[id]?.messages.last?.quote?.id, answered.id)
        inbox.toggleReaction("❤️", on: message!.id, in: id)
        XCTAssertEqual(inbox.threads[id]?.messages.last?.reactions?.last, InboxReaction(emoji: "❤️", count: 2, mine: true))
        inbox.toggleReaction("👍", on: message!.id, in: id)
        XCTAssertEqual(inbox.threads[id]?.messages.last?.reactions?.first, InboxReaction(emoji: "👍", count: 2, mine: false))
    }

    // MARK: Who is in a group

    func testMembershipSaysPlainlyWhatHappened() {
        let added = ChatMembership(.added, by: "Ruben", people: ["David", "Anna", "David", " "])
        XCTAssertEqual(added.change, .added)
        XCTAssertEqual(added.people, ["David", "Anna"], "each person once, a blank name left out")
        XCTAssertEqual(ChatMembership(.added, people: ["David"]).change, .joined, "added by nobody named: they came in")
        XCTAssertEqual(ChatMembership(.added, by: "David", people: ["David"]).change, .joined, "added themselves: joined")
        XCTAssertEqual(ChatMembership(.removed, people: ["David"]).change, .gone, "removed by nobody named: gone")
        let left = ChatMembership(.removed, by: "David", people: ["David"])
        XCTAssertEqual(left.change, .left, "removed themselves: left")
        XCTAssertNil(left.by)
        XCTAssertEqual(ChatMembership(.removed, by: "Ruben", people: ["David"]).change, .removed)
    }

    func testMembershipLinesInYourLanguage() throws {
        try XCTSkipIf(tr("chat.member.added") == "chat.member.added", "needs the real translations")
        try XCTSkipIf(I18n.shared.currentLanguage != .en, "the lines below are in English")
        XCTAssertEqual(ChatMembership(.added, by: "Ruben", people: ["David"]).line, "Ruben added David")
        XCTAssertEqual(ChatMembership(.added, by: "Ruben", people: ["David", "Anna", ChatMembership.me]).line,
                       "Ruben added David, Anna and you")
        XCTAssertEqual(ChatMembership(.added, by: "Ruben", people: [ChatMembership.me]).line, "Ruben added you")
        XCTAssertEqual(ChatMembership(.removed, by: ChatMembership.me, people: ["Jan"]).line, "You removed Jan")
        XCTAssertEqual(ChatMembership(.left, people: ["Anna", "Jan"]).line, "Anna left · Jan left", "a sentence per person")
        XCTAssertEqual(ChatMembership(.joined, people: [ChatMembership.me]).line, "You joined")
        XCTAssertEqual(ChatMembership(.gone, people: []).line, "Someone is no longer in the group")
    }

    func testAChangeInWhoIsInAGroupIsNoNews() {
        var inbox = ChatInbox()
        inbox.merge(BridgedChat(app: "signal", name: "Club", messages: [
            InboxMessage(id: "m1", sender: "Anna", text: "hoi", date: now)], unread: nil, members: ["Anna", "David"]))
        var joined = InboxMessage(id: "m2", text: "", date: now.addingTimeInterval(60))
        joined.membership = ChatMembership(.added, by: "Anna", people: ["David"])
        inbox.merge(BridgedChat(app: "signal", name: "Club", messages: [joined], unread: nil, members: ["Anna", "David"]))
        let key = ChatInbox.key(app: "signal", chat: "Club")
        XCTAssertEqual(inbox.threads[key]?.unread, 0, "a line about who is in the group counts as nothing new")
        XCTAssertEqual(inbox.threads[key]?.messages.map(\.id), ["m1", "m2"], "it shows in the chat")
        XCTAssertEqual(inbox.threads[key]?.newestIncoming, now, "read is about messages")
        XCTAssertNil(inbox.threads[key]?.messages.last?.call)
        inbox.merge(BridgedChat(app: "signal", name: "Club", messages: [
            InboxMessage(id: "m3", sender: "David", text: "hallo", date: now.addingTimeInterval(120))], unread: nil))
        XCTAssertEqual(inbox.threads[key]?.unread, 1)
    }

    func testTelegramMembershipNotices() {
        let chat = TelegramData.Chat(id: -5, title: "Family", isGroup: true, unread: 0, order: 0)
        let users: [Int64: String] = [1: "Anna", 2: "David", 3: "Me"]
        func object(_ content: [String: Any], from user: Int64, mine: Bool = false) -> [String: Any] {
            ["@type": "message", "id": 10, "date": 1_700_000_000, "is_outgoing": mine,
             "sender_id": ["@type": "messageSenderUser", "user_id": user], "content": content]
        }
        let added = TelegramData.message(object(["@type": "messageChatAddMembers", "member_user_ids": [2]], from: 1),
                                         chat: chat, users: users, me: 3)
        XCTAssertEqual(added?.membership, ChatMembership(.added, by: "Anna", people: ["David"]))
        XCTAssertEqual(added?.text, "")
        XCTAssertEqual(added?.isIncoming, false)
        let addedMe = TelegramData.message(object(["@type": "messageChatAddMembers", "member_user_ids": [3]], from: 1),
                                           chat: chat, users: users, me: 3)
        XCTAssertEqual(addedMe?.membership?.people, [ChatMembership.me])
        let left = TelegramData.message(object(["@type": "messageChatDeleteMember", "user_id": 2], from: 2), chat: chat, users: users)
        XCTAssertEqual(left?.membership, ChatMembership(.left, people: ["David"]))
        let removed = TelegramData.message(object(["@type": "messageChatDeleteMember", "user_id": 2], from: 3, mine: true),
                                           chat: chat, users: users, me: 3)
        XCTAssertEqual(removed?.membership, ChatMembership(.removed, by: ChatMembership.me, people: ["David"]))
        XCTAssertEqual(removed?.isMine, true)
        let link = TelegramData.message(object(["@type": "messageChatJoinByLink"], from: 2), chat: chat, users: users)
        XCTAssertEqual(link?.membership, ChatMembership(.joined, people: ["David"]))
        XCTAssertNil(TelegramData.message(object(["@type": "messageScreenshotTaken"], from: 1), chat: chat, users: users),
                     "other notices stay out")
        let renamed = TelegramData.message(object(["@type": "messageChatChangeTitle", "title": "Club"], from: 1), chat: chat, users: users)
        XCTAssertEqual(renamed?.groupChange, ChatGroupChange(.renamed, by: "Anna", text: "Club"))
        XCTAssertEqual(renamed?.isIncoming, false, "a change to the group is no news")
        let timer = TelegramData.message(object(["@type": "messageChatSetMessageAutoDeleteTime", "message_auto_delete_time": 86400],
                                                from: 3, mine: true), chat: chat, users: users, me: 3)
        XCTAssertEqual(timer?.groupChange, ChatGroupChange(.disappearing, by: ChatMembership.me, text: "86400"))
    }

    func testSlackJoinsAndLeaves() {
        let group = SlackData.Conversation(id: "C1", user: nil, name: "general", isGroup: true, updated: 0)
        let json: [String: Any] = ["messages": [
            ["ts": "1700000002.0", "subtype": "channel_leave", "user": "U2", "text": "<@U2> has left the channel"],
            ["ts": "1700000001.0", "subtype": "channel_join", "user": "U2", "inviter": "U1", "text": "<@U2> has joined the channel"],
            ["ts": "1700000000.0", "subtype": "channel_join", "user": "U3", "text": "<@U3> has joined the channel"],
            ["ts": "1699999999.0", "subtype": "channel_topic", "user": "U1", "text": "set the topic", "topic": "Lunch plans"],
        ]]
        let messages = SlackData.messages(json, conversation: group, users: ["U1": "Anna", "U2": "David", "U3": "Jan"], me: "U9")
        XCTAssertEqual(messages.first?.groupChange, ChatGroupChange(.described, by: "Anna", text: "Lunch plans"), "a new topic is a line")
        XCTAssertEqual(messages.compactMap(\.membership), [ChatMembership(.joined, people: ["Jan"]),
                                                    ChatMembership(.added, by: "Anna", people: ["David"]),
                                                    ChatMembership(.left, people: ["David"])])
        XCTAssertEqual(messages.map(\.text), ["", "", "", ""])
    }

    func testTeamsMembershipNotices() {
        let chat = TeamsData.Chat(id: "19:g", name: "Launch", isGroup: true)
        let graph: [String: Any] = ["value": [
            ["id": "s1", "messageType": "systemEventMessage", "createdDateTime": "2026-10-22T07:30:00Z",
             "eventDetail": ["@odata.type": "#microsoft.graph.membersAddedEventMessageDetail",
                             "members": [["id": "u2", "displayName": NSNull()]],
                             "initiator": ["user": ["id": "u1", "displayName": "Anna"]]]],
            ["id": "s2", "messageType": "systemEventMessage", "createdDateTime": "2026-10-22T07:40:00Z",
             "eventDetail": ["@odata.type": "#microsoft.graph.membersDeletedEventMessageDetail",
                             "members": [["id": "u2"]], "initiator": ["user": ["id": "u2"]]]],
            ["id": "s3", "messageType": "systemEventMessage", "createdDateTime": "2026-10-22T07:50:00Z",
             "eventDetail": ["@odata.type": "#microsoft.graph.chatRenamedEventMessageDetail"]],
            ["id": "m1", "messageType": "message", "createdDateTime": "2026-10-22T08:00:00Z",
             "from": ["user": ["id": "u2", "displayName": "David"]], "body": ["contentType": "text", "content": "hi"]],
        ]]
        let messages = TeamsData.messages(graph, chat: chat, me: "me")
        XCTAssertEqual(messages.map(\.membership), [ChatMembership(.added, by: "Anna", people: ["David"]),
                                                    ChatMembership(.left, people: ["David"]), nil, nil],
                       "a name Graph leaves out comes from the chat's messages")
        XCTAssertEqual(messages[2].groupChange?.kind, .renamed, "a new name is a line too")

        let web: [String: Any] = ["messages": [
            ["id": "1", "messagetype": "ThreadActivity/AddMember", "composetime": "2026-10-22T07:30:00Z",
             "content": "<addmember><eventtime>1</eventtime><initiator>8:orgid:me</initiator><target>8:orgid:u2</target><detailedtargetinfo><id>8:orgid:u2</id><friendlyname>David</friendlyname></detailedtargetinfo></addmember>"],
            ["id": "2", "messagetype": "ThreadActivity/DeleteMember", "composetime": "2026-10-22T07:40:00Z",
             "content": "<deletemember><initiator>8:orgid:u2</initiator><target>8:orgid:u2</target></deletemember>"],
            ["id": "3", "messagetype": "ThreadActivity/TopicUpdate", "composetime": "2026-10-22T07:50:00Z", "content": "<topicupdate/>"],
        ]]
        let fromWeb = TeamsWebData.messages(web, chat: chat, me: "8:orgid:me")
        XCTAssertEqual(fromWeb.map(\.membership), [ChatMembership(.added, by: ChatMembership.me, people: ["David"]),
                                                   ChatMembership(.left, people: ["David"])])
        XCTAssertEqual(fromWeb.first?.isMine, true)
    }

    func testMessagesAndWhatsAppDesktopMembershipRows() {
        let contacts = [AppData.key("+31600000001"): "Anna", AppData.key("+31600000002"): "David"]
        let added = AppData.messagesMembership(["itemtype": 1, "groupaction": 0, "me": 0, "handle": "+31600000001",
                                                "other": "+31600000002"], contacts: contacts)
        XCTAssertEqual(added, ChatMembership(.added, by: "Anna", people: ["David"]))
        let removedMe = AppData.messagesMembership(["itemtype": 1, "groupaction": 1, "me": 0, "handle": "+31600000001",
                                                    "other": ""], contacts: contacts)
        XCTAssertEqual(removedMe, ChatMembership(.removed, by: "Anna", people: [ChatMembership.me]))
        XCTAssertEqual(AppData.messagesMembership(["itemtype": 3, "groupaction": 0, "me": 1], contacts: contacts),
                       ChatMembership(.left, people: [ChatMembership.me]))
        XCTAssertNil(AppData.messagesMembership(["itemtype": 2, "groupaction": 0], contacts: contacts), "a new name is no line")
        XCTAssertNil(AppData.messagesMembership(["itemtype": 0, "text": "hi"], contacts: contacts))

        func row(_ event: Int, member: String = "", text: String = "", kept: String = "") -> [String: Any] {
            ["type": 6, "event": event, "member": member, "me": 0, "text": text, "targetname": kept, "sender": "", "membername": ""]
        }
        XCTAssertEqual(AppData.whatsAppMembership(row(2, member: "31600000001@s.whatsapp.net", text: "123@lid", kept: "David"),
                                                  contacts: contacts),
                       ChatMembership(.added, by: "Anna", people: ["David"]), "who did it by Contacts, whom by the name they gave")
        XCTAssertEqual(AppData.whatsAppMembership(row(2, text: "31600000002@s.whatsapp.net"), contacts: contacts),
                       ChatMembership(.joined, people: ["David"]))
        XCTAssertEqual(AppData.whatsAppMembership(row(3, member: "31600000002@s.whatsapp.net"), contacts: contacts),
                       ChatMembership(.left, people: ["David"]))
        XCTAssertEqual(AppData.whatsAppMembership(row(7, member: "31600000001@s.whatsapp.net", text: "31600000002@s.whatsapp.net"),
                                                  contacts: contacts)?.change, .removed)
        XCTAssertNil(AppData.whatsAppMembership(row(1, text: "New name"), contacts: contacts), "a new name is no line")
    }

    // MARK: What an app says of a chat

    func testAProfileKeepsWhatANewerReadLeavesOut() {
        let old = ChatProfile(about: "Old", created: now, admins: ["Anna"], phone: "+31 6 1")
        let new = ChatProfile(about: "New", adminsOnly: true)
        let merged = new.merged(over: old)
        XCTAssertEqual(merged.about, "New")
        XCTAssertEqual(merged.admins, ["Anna"])
        XCTAssertEqual(merged.created, now)
        XCTAssertEqual(merged.adminsOnly, true)
        XCTAssertEqual(merged.phone, "+31 6 1")
        XCTAssertTrue(ChatProfile().isEmpty)
        XCTAssertNil(ChatProfile.text("  \n"))

        var inbox = ChatInbox()
        var chat = BridgedChat(app: "telegram", name: "Club", messages: [InboxMessage(id: "m1", sender: "Anna", text: "hoi", date: now)],
                               unread: 0, members: ["Anna", "Jan"])
        chat.profile = old
        inbox.merge(chat)
        var later = BridgedChat(app: "telegram", name: "Club", messages: [], unread: 0)
        later.profile = new
        XCTAssertTrue(inbox.merge(later), "a chat whose app says something new of it changes without a message")
        let thread = try! XCTUnwrap(inbox.threads[ChatInbox.key(app: "telegram", chat: "Club")])
        XCTAssertEqual(thread.profile, merged)
        let details = ChatInbox.details(thread)
        XCTAssertTrue(details.contains("Members (2): Anna, Jan"))
        XCTAssertTrue(details.contains("Description: New"))
        XCTAssertTrue(details.contains("Admins: Anna"))
        XCTAssertTrue(details.contains("Only admins can send messages"))
    }

    func testTelegramSaysWhoSomeoneIsAndWhatAGroupIs() {
        let user: [String: Any] = ["@type": "user", "id": 2, "first_name": "David", "phone_number": "31612345678",
                                   "usernames": ["active_usernames": ["david_b"]], "is_verified": true,
                                   "type": ["@type": "userTypeRegular"]]
        let person = TelegramData.person(user)
        XCTAssertEqual(person.username, "@david_b")
        XCTAssertEqual(person.link, "https://t.me/david_b")
        XCTAssertEqual(person.phone, "+31612345678")
        XCTAssertEqual(person.verified, true)
        XCTAssertNil(person.bot)
        XCTAssertEqual(TelegramData.bio(["bio": ["@type": "formattedText", "text": "Fietser"]]), "Fietser")
        let info: [String: Any] = ["@type": "basicGroupFullInfo", "description": "Elke vrijdag", "creator_user_id": 1,
                                   "invite_link": ["invite_link": "https://t.me/+abc"],
                                   "members": [["member_id": ["@type": "messageSenderUser", "user_id": 1],
                                                "status": ["@type": "chatMemberStatusCreator"]],
                                               ["member_id": ["@type": "messageSenderUser", "user_id": 3],
                                                "status": ["@type": "chatMemberStatusAdministrator"]],
                                               ["member_id": ["@type": "messageSenderUser", "user_id": 2],
                                                "status": ["@type": "chatMemberStatusMember"]]]]
        let group = TelegramData.groupProfile(info, users: [1: "Anna", 2: "David"], me: 3)
        XCTAssertEqual(group.about, "Elke vrijdag")
        XCTAssertEqual(group.createdBy, "Anna")
        XCTAssertEqual(group.link, "https://t.me/+abc")
        XCTAssertEqual(group.admins, ["Anna", ChatMembership.me])
        let chat = TelegramData.chat(["@type": "chat", "id": -5, "title": "Club",
                                      "type": ["@type": "chatTypeBasicGroup", "basic_group_id": 5],
                                      "permissions": ["can_send_basic_messages": false], "message_auto_delete_time": 604800])
        XCTAssertEqual(chat?.adminsOnly, true)
        XCTAssertEqual(chat?.disappearAfter, 604800)
        let privateChat = TelegramData.chat(["@type": "chat", "id": 2, "title": "David", "type": ["@type": "chatTypePrivate", "user_id": 2]])
        XCTAssertEqual(privateChat?.user, 2)
    }

    func testSlackSaysWhoSomeoneIsAndWhatAGroupIsAbout() {
        let people = SlackData.people(["members": [
            ["id": "U1", "name": "anna", "tz_label": "Central European Time", "is_bot": false,
             "profile": ["title": "Designer", "status_text": "Op vakantie", "status_emoji": ":palm_tree:", "email": "anna@x.nl"]],
            ["id": "B1", "name": "deploybot", "is_bot": true, "profile": [:]],
        ]])
        XCTAssertEqual(people["U1"]?.title, "Designer")
        XCTAssertEqual(people["U1"]?.email, "anna@x.nl")
        XCTAssertEqual(people["U1"]?.username, "@anna")
        XCTAssertEqual(people["U1"]?.timeZone, "Central European Time")
        XCTAssertTrue(people["U1"]?.about?.hasSuffix("Op vakantie") == true)
        XCTAssertEqual(people["B1"]?.bot, true)
        let list = SlackData.conversations(["channels": [
            ["id": "G1", "is_mpim": true, "name": "mpdm-a--b-1", "created": 1_700_000_000, "creator": "U1",
             "purpose": ["value": "Plannen voor de reis"]],
        ]])
        XCTAssertEqual(list.first?.about, "Plannen voor de reis")
        XCTAssertEqual(list.first?.creator, "U1")
    }

    func testTeamsSaysWhoOwnsAChatAndItsNewName() {
        let list: [String: Any] = ["value": [
            ["id": "1", "chatType": "group", "topic": "Launch", "createdDateTime": "2026-01-02T10:00:00Z", "webUrl": "https://teams.example/1",
             "members": [["userId": "me", "displayName": "Me", "roles": ["owner"]],
                         ["userId": "u1", "displayName": "Anna", "roles": ["owner"]],
                         ["userId": "u2", "displayName": "Jan", "roles": [String]()]]],
            ["id": "2", "chatType": "oneOnOne",
             "members": [["userId": "me", "displayName": "Me"], ["userId": "u3", "displayName": "Lisa", "email": "lisa@x.nl"]]],
        ]]
        let chats = TeamsData.chats(list, me: "me")
        XCTAssertEqual(chats[0].profile?.admins, [ChatMembership.me, "Anna"])
        XCTAssertEqual(chats[0].profile?.link, "https://teams.example/1")
        XCTAssertNotNil(chats[0].profile?.created)
        XCTAssertEqual(chats[1].profile?.email, "lisa@x.nl")
        XCTAssertEqual(TeamsWebData.topicUpdate("<topicupdate><initiator>8:orgid:u1</initiator><value>Nieuw</value></topicupdate>",
                                                names: ["8:orgid:u1": "Anna"], me: "8:orgid:me"),
                       ChatGroupChange(.renamed, by: "Anna", text: "Nieuw"))
    }

    func testMessagesGroupChanges() {
        let contacts = [AppData.key("+31600000001"): "Anna"]
        XCTAssertEqual(AppData.messagesGroupChange(["itemtype": 2, "groupaction": 0, "me": 0, "handle": "+31600000001",
                                                    "grouptitle": "Familie"], contacts: contacts),
                       ChatGroupChange(.renamed, by: "Anna", text: "Familie"))
        XCTAssertEqual(AppData.messagesGroupChange(["itemtype": 3, "groupaction": 1, "me": 1], contacts: contacts),
                       ChatGroupChange(.photo, by: ChatMembership.me))
        XCTAssertNil(AppData.messagesGroupChange(["itemtype": 3, "groupaction": 0, "me": 1], contacts: contacts), "leaving is a membership")
        XCTAssertEqual(AppData.whatsAppGroupChange(["type": 6, "event": 1, "text": "Club", "member": "31600000001@s.whatsapp.net",
                                                    "me": 0, "sender": "", "membername": ""], contacts: contacts),
                       ChatGroupChange(.renamed, by: "Anna", text: "Club"))
    }

    func testChatHelperSaysWhatAChatIs() {
        let group = ChatServiceData.profile(["description": "Wandelclub", "disappearAfter": 86400.0],
                                            people: [["id": "@a", "fullName": "Anna", "isAdmin": true],
                                                     ["id": "@me", "fullName": "Me", "isSelf": true, "isAdmin": true],
                                                     ["id": "@d", "fullName": "David"]], isGroup: true)
        XCTAssertEqual(group?.about, "Wandelclub")
        XCTAssertEqual(group?.admins, ["Anna", ChatMembership.me])
        XCTAssertEqual(group?.disappearAfter, 86400)
        let person = ChatServiceData.profile([:], people: [["id": "@me", "isSelf": true],
                                                           ["id": "@d", "identifiers": ["tel:+31612345678", "instagram:david.b"], "isBot": true]],
                                             isGroup: false)
        XCTAssertEqual(person?.phone, "+31612345678")
        XCTAssertEqual(person?.username, "@david.b")
        XCTAssertEqual(person?.bot, true)
        var chat = ChatServiceData.Chat(id: "!r", app: "signal", title: "Club", isGroup: true, unread: 0, last: nil)
        chat.people = ["@a": "Anna"]
        let renamed = ChatServiceData.messages(["items": [
            ["id": "$9", "type": "GROUP_CHANGE", "timestamp": "2026-10-22T08:00:00Z", "senderID": "@a", "senderName": "Anna",
             "isSender": false, "groupChange": ["kind": "renamed", "text": "Wandelclub"]],
        ]], chat: chat)
        XCTAssertEqual(renamed.first?.groupChange, ChatGroupChange(.renamed, by: "Anna", text: "Wandelclub"))
    }

    func testGroupChangeLines() throws {
        try XCTSkipIf(tr("chat.group.renamed") == "chat.group.renamed", "needs the real translations")
        try XCTSkipIf(I18n.shared.currentLanguage != .en, "the lines below are in English")
        XCTAssertEqual(ChatGroupChange(.renamed, by: "Anna", text: "Club").line, "Anna changed the group name to “Club”")
        XCTAssertEqual(ChatGroupChange(.described, by: ChatMembership.me, text: "x").line, "You changed the group description")
        XCTAssertEqual(ChatGroupChange(.described, by: "Anna", text: "").line, "Anna removed the group description")
        XCTAssertEqual(ChatGroupChange(.promoted, people: ["Jan", ChatMembership.me]).line, "Jan is now an admin · You are now an admin")
        XCTAssertEqual(ChatGroupChange(.disappearing, by: "Anna", text: "0").line, "Anna turned off disappearing messages")
    }

    func testChatHelperMembership() {
        var chat = ChatServiceData.Chat(id: "!r", app: "signal", title: "Club", isGroup: true, unread: 0, last: nil)
        chat.me = "@me"
        chat.people = ["@signal_a": "Anna", "@signal_d": "David"]
        let json: [String: Any] = ["items": [
            ["id": "$1", "type": "MEMBERSHIP", "timestamp": "2026-10-22T07:30:00Z", "senderID": "@signal_a", "senderName": "Anna",
             "isSender": false, "membership": ["membership": "join", "userID": "@signal_d", "userName": "David", "isSelf": false]],
            ["id": "$2", "type": "MEMBERSHIP", "timestamp": "2026-10-22T07:40:00Z", "senderID": "@signal_d", "isSender": false,
             "membership": ["membership": "leave", "userID": "@signal_d", "userName": "", "isSelf": false]],
            ["id": "$3", "type": "MEMBERSHIP", "timestamp": "2026-10-22T07:50:00Z", "senderID": "", "isSender": false,
             "membership": ["membership": "leave", "userID": "@me", "isSelf": true]],
        ]]
        let messages = ChatServiceData.messages(json, chat: chat)
        XCTAssertEqual(messages.map(\.membership), [ChatMembership(.added, by: "Anna", people: ["David"]),
                                                    ChatMembership(.left, people: ["David"]),
                                                    ChatMembership(.gone, people: [ChatMembership.me])])
    }
}

private extension ChatSources.Added {
    var isKnown: Bool {
        if case .known = self { return true }
        return false
    }
}

/// The faces beside a group's messages (`BridgedChat.faces`, `InboxThread.face(of:)`): each sender's picture from their
/// app, by their id, else by their name, kept across reads.
final class ChatSenderFaceTests: XCTestCase {
    private func message(_ id: String, sender: String, senderID: String? = nil, mine: Bool = false) -> InboxMessage {
        var message = InboxMessage(id: id, sender: sender, text: "hi", date: Date(timeIntervalSince1970: 1_800_000_000),
                                   fromMe: mine)
        message.senderID = senderID
        return message
    }

    func testFacesGoByIDThenByName() {
        var thread = InboxThread(id: "signal|team", app: "signal", name: "Team")
        thread.faces = ["u1": "/a.jpg", "Bob": "/b.jpg"]
        XCTAssertEqual(thread.face(of: message("1", sender: "Anna", senderID: "u1")), "/a.jpg")
        XCTAssertEqual(thread.face(of: message("2", sender: "Bob")), "/b.jpg")
        XCTAssertNil(thread.face(of: message("3", sender: "Cleo", senderID: "u3")))
        XCTAssertNil(thread.face(of: message("4", sender: "", mine: true)))
    }

    /// The members in a group's info show the same pictures: by their name, else by the id their messages carry.
    func testMemberFacesGoByNameThenByTheirMessagesID() {
        var thread = InboxThread(id: "signal|team", app: "signal", name: "Team")
        thread.messages = [message("1", sender: "Anna", senderID: "u1")]
        thread.faces = ["u1": "/a.jpg", "Bob": "/b.jpg"]
        XCTAssertEqual(thread.face(ofMember: "Anna"), "/a.jpg")
        XCTAssertEqual(thread.face(ofMember: "Bob"), "/b.jpg")
        XCTAssertNil(thread.face(ofMember: "Cleo"))
    }

    func testAReadsFacesAddToWhatTheGroupHad() {
        var inbox = ChatInbox()
        var first = BridgedChat(app: "signal", name: "Team", messages: [message("1", sender: "Anna", senderID: "u1")], unread: nil)
        first.faces = ["u1": "/a.jpg"]
        inbox.merge(first)
        // A later read with only someone else's new photo: Anna's stays.
        var later = BridgedChat(app: "signal", name: "Team", messages: [], unread: nil)
        later.faces = ["u2": "/b.jpg"]
        XCTAssertTrue(inbox.merge(later), "a new face alone is a change")
        XCTAssertEqual(inbox.threads.values.first?.faces, ["u1": "/a.jpg", "u2": "/b.jpg"])
        XCTAssertFalse(inbox.merge(later), "the same faces again change nothing")
    }

    // MARK: Suggested reply

    func testSuggestedReplyAnswersOnlySomeoneElsesNewestMessage() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let theirs = ChatReplySuggestion.turn(chat: "t1", messages: [("a", true, now), ("b", false, now)])
        XCTAssertEqual(theirs, ChatReplySuggestion.Turn(chat: "t1", message: "b", date: now))
        XCTAssertNil(ChatReplySuggestion.turn(chat: "t1", messages: [("a", false, now), ("b", true, now)]),
                     "you already answered")
        XCTAssertNil(ChatReplySuggestion.turn(chat: "t1", messages: []), "nothing to answer")
        XCTAssertNil(ChatReplySuggestion.turn(chat: "", messages: [("a", false, now)]), "no chat to key it on")
    }

    func testSuggestedReplyGate() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let open = ChatReplySuggestion.Gate(enabled: true, brainReady: true, fieldEmpty: true, busy: false,
                                            alreadyTried: false, stale: false)
        XCTAssertTrue(open.allows)
        for blocked in [\ChatReplySuggestion.Gate.enabled, \.brainReady, \.fieldEmpty] {
            var gate = open
            gate[keyPath: blocked] = false
            XCTAssertFalse(gate.allows)
        }
        for blocked in [\ChatReplySuggestion.Gate.busy, \.alreadyTried, \.stale] {
            var gate = open
            gate[keyPath: blocked] = true
            XCTAssertFalse(gate.allows)
        }
        XCTAssertTrue(ChatReplySuggestion.Gate.isStale(now.addingTimeInterval(-2 * 24 * 3600), now: now))
        XCTAssertFalse(ChatReplySuggestion.Gate.isStale(now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(ChatReplySuggestion.Gate.isStale(nil, now: now), "a message without a date still gets one")
    }

    func testSuggestedReplyShowsOnlyForItsOwnMessage() {
        let turn = ChatReplySuggestion.Turn(chat: "t1", message: "b", date: nil)
        let state = ChatReplySuggestionState(turn: turn, phase: .ready("Sounds good!"))
        XCTAssertEqual(state.shown(for: turn), "Sounds good!")
        XCTAssertNil(state.shown(for: ChatReplySuggestion.Turn(chat: "t1", message: "c", date: nil)), "a newer message came")
        XCTAssertNil(ChatReplySuggestionState(turn: turn, phase: .done).shown(for: turn))
        XCTAssertEqual(ChatReplySuggestion.clean("\"See you at eight\""), "See you at eight")
        XCTAssertNil(ChatReplySuggestion.clean(String(repeating: "a", count: 500)), "too long to be a reply")
        XCTAssertNil(ChatReplySuggestion.clean(nil))
    }
}
