import XCTest

/// WhatsApp through a local gateway: conversations in memory, what the gateways send, the webhook's signature, and who a
/// recipient means. Partly after open-source code (MIT, © 2026 Louis Raillé; see THIRD-PARTY-NOTICES.md).
final class WhatsAppTests: XCTestCase {
    private func message(_ id: String, chat: String, from: String? = nil, text: String = "hoi", at: Double = 0,
                         fromMe: Bool = false, mention: Bool = false, name: String = "Lisa") -> WAMessage {
        WAMessage(id: id, chat: chat, sender: from ?? chat, senderName: name, text: text,
                  date: Date(timeIntervalSince1970: 1_800_000_000 + at), fromMe: fromMe, mentionsMe: mention)
    }

    func testAChatTheListMovedPastItsNewestMessageIsFetched() {
        var inbox = WAInbox()
        let group = "120363000000000001@g.us"
        let friend = "31600000001@s.whatsapp.net"
        inbox.add(message("1", chat: group, at: 0), filters: WAFilters())
        inbox.add(message("2", chat: friend, at: 0), filters: WAFilters())
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 3600)
        let moved = WAChatInfo(jid: group, name: "Life Crafters", last: Date(timeIntervalSince1970: 1_800_000_000 + 1800))
        let rounded = WAChatInfo(jid: friend, name: "Lisa", last: Date(timeIntervalSince1970: 1_800_000_000 + 0.5))
        let unknown = WAChatInfo(jid: "31600000002@s.whatsapp.net", name: "Jan", last: moved.last)
        XCTAssertEqual(inbox.behind([moved, rounded, unknown], asked: [:], now: now).map(\.jid), [group],
                       "only a chat Nook holds whose list time is past its newest message, beyond the rounding")
        XCTAssertTrue(inbox.behind([moved], asked: [group: moved.last], now: now).isEmpty,
                      "the same move is asked for once, even when its newest message shows nothing")
        XCTAssertTrue(inbox.behind([moved], asked: [:], now: now.addingTimeInterval(WAInbox.catchUpWindow)).isEmpty,
                      "an old move is left alone")
        inbox.add(message("3", chat: group, at: 1800), filters: WAFilters())
        XCTAssertTrue(inbox.behind([moved], asked: [:], now: now).isEmpty, "caught up once the message is in")
    }

    func testAQuietChatThatMovedWhileListeningIsFetched() {
        // A group nobody wrote in for days: Nook holds nothing of it. You write there from the phone and the webhook and
        // poll miss it: the chat list moving it on is the only word, and the message is fetched instead of waiting until
        // someone else writes.
        let inbox = WAInbox()
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 3600)
        let linked = Date(timeIntervalSince1970: 1_800_000_000)
        let group = WAChatInfo(jid: "120363000000000009@g.us", name: "Media team", last: linked.addingTimeInterval(1800))
        let before = WAChatInfo(jid: "120363000000000010@g.us", name: "Old", last: linked.addingTimeInterval(-60))
        let status = WAChatInfo(jid: "status@broadcast", name: "Status", last: group.last)
        XCTAssertEqual(inbox.behind([group, before, status], asked: [:], liveSince: linked, now: now).map(\.jid), [group.jid],
                       "only a chat that moved after the link began listening")
        XCTAssertTrue(inbox.behind([group], asked: [:], now: now).isEmpty, "without a listening start nothing unknown is fetched")
        XCTAssertTrue(inbox.behind([group], asked: [group.jid: group.last], liveSince: linked, now: now).isEmpty,
                      "the same move is asked for once")
    }

    func testAMessageWithNothingToShowIsNoBubble() {
        var inbox = WAInbox()
        let group = "120363000000000001@g.us"
        XCTAssertEqual(inbox.add(message("1", chat: group, text: "\u{200B}"), filters: WAFilters()), .ignored)
        XCTAssertNil(inbox.conversations[group], "a reaction passed on as a message makes no chat and no bubble")
        var photo = message("2", chat: group, text: "")
        photo.media = .image
        XCTAssertNotEqual(inbox.add(photo, filters: WAFilters()), .ignored, "a photo without a caption is a message")
        XCTAssertEqual(inbox.conversations[group]?.messages.map(\.id), ["2"])
    }

    func testGatewaysTellWhoCameIntoAGroupOrWent() throws {
        let group = "120363000000000001@g.us"
        let gowa = Data(#"{"event":"group.participants","device_id":"31600000009@s.whatsapp.net","timestamp":"2026-11-10T10:00:00Z","payload":{"chat_id":"120363000000000001@g.us","type":"join","jids":["31600000002@s.whatsapp.net"]}}"#.utf8)
        guard case .message(let joined)? = WAWebhook.parse(kind: .gowa, body: gowa) else { return XCTFail("a line in the group") }
        XCTAssertEqual(joined.chat, group)
        XCTAssertEqual(joined.membership, ChatMembership(.joined, people: ["31600000002@s.whatsapp.net"]),
                       "GOWA does not say who added them")
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: gowa), WAWebhook.parse(kind: .gowa, body: gowa), "the same id twice")
        let mine = Data(#"{"event":"group.participants","device_id":"31600000009@s.whatsapp.net","timestamp":"2026-11-10T10:00:00Z","payload":{"chat_id":"120363000000000001@g.us","type":"leave","jids":["31600000009@s.whatsapp.net"]}}"#.utf8)
        guard case .message(let gone)? = WAWebhook.parse(kind: .gowa, body: mine) else { return XCTFail("a line in the group") }
        XCTAssertEqual(gone.membership, ChatMembership(.gone, people: [ChatMembership.me]))
        let promote = Data(#"{"event":"group.participants","payload":{"chat_id":"120363000000000001@g.us","type":"promote","jids":["31600000002@s.whatsapp.net"]}}"#.utf8)
        guard case .message(let admin)? = WAWebhook.parse(kind: .gowa, body: promote) else { return XCTFail("a new admin is a line") }
        XCTAssertEqual(admin.groupChange, ChatGroupChange(.promoted, people: ["31600000002@s.whatsapp.net"]))
        XCTAssertNil(admin.membership)

        let openwa = Data(#"{"event":"group.join","data":{"groupId":"120363000000000001@g.us","actorId":"31600000001@s.whatsapp.net","participantIds":["31600000002@s.whatsapp.net"],"timestamp":1800000000}}"#.utf8)
        guard case .message(let added)? = WAWebhook.parse(kind: .openwa, body: openwa, me: "31600000009") else { return XCTFail("a line") }
        XCTAssertEqual(added.membership, ChatMembership(.added, by: "31600000001@s.whatsapp.net", people: ["31600000002@s.whatsapp.net"]))
        let left = Data(#"{"event":"group.leave","data":{"groupId":"120363000000000001@g.us","actorId":"31600000002@s.whatsapp.net","participantIds":["31600000002@s.whatsapp.net"],"timestamp":1800000060}}"#.utf8)
        guard case .message(let leaving)? = WAWebhook.parse(kind: .openwa, body: left) else { return XCTFail("a line") }
        XCTAssertEqual(leaving.membership?.change, .left)

        // In the chat: no new message, no card, and everyone by their name.
        var inbox = WAInbox()
        inbox.add(message("1", chat: group, from: "31600000001@s.whatsapp.net", name: "Anna"), filters: WAFilters())
        XCTAssertEqual(inbox.add(added, filters: WAFilters()), .quiet)
        let conversation = try XCTUnwrap(inbox.conversations[group])
        XCTAssertEqual(conversation.unread, 1, "only the message counts")
        var names = WAMemberIndex(conversation)
        let shown = WhatsAppExport.message(try XCTUnwrap(conversation.messages.last), in: conversation, kind: .group,
                                           names: &names, files: [:])
        XCTAssertEqual(shown.membership?.change, .added)
        XCTAssertEqual(shown.membership?.by, "Anna", "by the name they wrote under")
        XCTAssertEqual(shown.membership?.people, [WAJID.displayNumber("31600000002@s.whatsapp.net")])
        XCTAssertEqual(shown.sender, "")
    }

    func testGatewaysSayWhatAGroupAndAPersonAre() throws {
        let group = "120363000000000001@g.us"
        let info = Data(#"{"code":"SUCCESS","results":{"JID":"120363000000000001@g.us","Name":"Club","Topic":"Elke vrijdag","TopicSetBy":"31600000001@s.whatsapp.net","TopicSetAt":"2026-01-02T10:00:00Z","GroupCreated":"2025-05-01T09:00:00Z","OwnerJID":"31600000001@s.whatsapp.net","IsAnnounce":true,"IsLocked":false,"Participants":[{"JID":"31600000001@s.whatsapp.net","IsAdmin":true,"IsSuperAdmin":true,"DisplayName":"Anna"},{"JID":"31600000002@s.whatsapp.net","IsAdmin":false,"DisplayName":"David"}]}}"#.utf8)
        let profile = WAGOWA.groupProfile(info)
        XCTAssertEqual(profile.about, "Elke vrijdag")
        XCTAssertEqual(profile.aboutBy, "31600000001@s.whatsapp.net")
        XCTAssertEqual(profile.adminsOnly, true)
        XCTAssertEqual(profile.locked, false)
        XCTAssertNotNil(profile.created)
        let members = WAGOWA.members(info)
        XCTAssertEqual(members.map(\.admin), [true, false])
        let openwa = WAOpenWA.groupProfile(["description": "Intern", "owner": "31600000001@c.us", "createdAt": 1_718_900_000,
                                            "isAnnounce": false, "isReadOnly": true])
        XCTAssertEqual(openwa.about, "Intern")
        XCTAssertEqual(openwa.locked, true)
        XCTAssertEqual(WAMembers.list([["id": "1@c.us", "isAdmin": true], ["id": "2@c.us", "admin": "superadmin"], ["id": "3@c.us"]]).map(\.admin),
                       [true, true, false])

        // Named in the chat as everyone else is.
        var inbox = WAInbox()
        inbox.add(message("1", chat: group, from: "31600000002@s.whatsapp.net", name: "David"), filters: WAFilters())
        XCTAssertTrue(inbox.setMembers(members, profile: profile, chat: group))
        let conversation = try XCTUnwrap(inbox.conversations[group])
        let chat = WhatsAppExport.chat(conversation, facts: WhatsAppExport.Facts(key: group), names: WANameBook())
        XCTAssertEqual(chat.profile?.about, "Elke vrijdag")
        XCTAssertEqual(chat.profile?.aboutBy, "Anna")
        XCTAssertEqual(chat.profile?.createdBy, "Anna")
        XCTAssertEqual(chat.profile?.admins, ["Anna"])

        // A person: their "about" line, and a business's details.
        let user = Data(#"{"code":"SUCCESS","results":{"verified_name":"Bakkerij Jansen","status":"Vers brood elke dag"}}"#.utf8)
        let person = WAGOWA.person(user)
        XCTAssertEqual(person.about, "Vers brood elke dag")
        XCTAssertEqual(person.business, "Bakkerij Jansen")
        let business = Data(#"{"code":"SUCCESS","results":{"email":"info@jansen.nl","address":"Dorpsstraat 1","categories":[{"id":"1","name":"Bakery"}]}}"#.utf8)
        let full = WAGOWA.business(business, over: person)
        XCTAssertEqual(full.email, "info@jansen.nl")
        XCTAssertEqual(full.address, "Dorpsstraat 1")
        XCTAssertEqual(full.category, "Bakery")

        // A new name and a new admin on the webhook.
        let renamed = Data(#"{"event":"group.info","timestamp":"2026-11-10T10:00:00Z","payload":{"chat_id":"120363000000000001@g.us","name":"Club 2","name_set_by":"31600000001@s.whatsapp.net"}}"#.utf8)
        guard case .message(let line)? = WAWebhook.parse(kind: .gowa, body: renamed) else { return XCTFail("a line") }
        XCTAssertEqual(line.groupChange, ChatGroupChange(.renamed, by: "31600000001@s.whatsapp.net", text: "Club 2"))
        let promoted = Data(#"{"event":"group.participants","payload":{"chat_id":"120363000000000001@g.us","type":"promote","jids":["31600000002@s.whatsapp.net"]}}"#.utf8)
        guard case .message(let admin)? = WAWebhook.parse(kind: .gowa, body: promoted) else { return XCTFail("a line") }
        XCTAssertEqual(admin.groupChange?.kind, .promoted)
        let update = Data(#"{"event":"group.update","data":{"groupId":"120363000000000001@g.us","actorId":"31600000001@s.whatsapp.net","changes":{"description":"Nieuw"},"timestamp":1800000000}}"#.utf8)
        guard case .message(let described)? = WAWebhook.parse(kind: .openwa, body: update) else { return XCTFail("a line") }
        XCTAssertEqual(described.groupChange?.kind, .described)
        XCTAssertEqual(described.groupChange?.text, "Nieuw")
    }

    func testAGOWAReactionSentAsAMessageGoesOnItsMessage() {
        let nested = Data(#"{"event":"message","payload":{"id":"R1","chat_id":"120363000000000001@g.us","from":"31633333333@s.whatsapp.net","is_from_me":false,"body":"","reaction":{"message":"🙏","id":"POST1"}}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: nested),
                       .reaction(chat: "120363000000000001@g.us", message: "POST1", emoji: "🙏",
                                 sender: "31633333333@s.whatsapp.net", fromMe: false))
        let flat = Data(#"{"event":"message","payload":{"id":"R2","chat_id":"120363000000000001@g.us","from":"31633333333@s.whatsapp.net","reaction":"❤️","reacted_message_id":"POST1"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: flat),
                       .reaction(chat: "120363000000000001@g.us", message: "POST1", emoji: "❤️",
                                 sender: "31633333333@s.whatsapp.net", fromMe: false))
        let openwa = Data(#"{"event":"message.received","data":{"id":"R3","chatId":"120363000000000001@g.us","type":"reaction","body":""}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: openwa), .ignored)
    }

    func testInboxGroupsByChatAndCountsUnread() {
        var inbox = WAInbox()
        let filters = WAFilters()
        XCTAssertEqual(inbox.add(message("1", chat: "31600000001@s.whatsapp.net"), filters: filters), .notify)
        inbox.add(message("2", chat: "31600000001@s.whatsapp.net", at: 5), filters: filters)
        inbox.add(message("3", chat: "31600000002@s.whatsapp.net", at: 3), filters: filters)
        XCTAssertEqual(inbox.conversations.count, 2)
        XCTAssertEqual(inbox.conversations["31600000001@s.whatsapp.net"]?.unread, 2)
        XCTAssertEqual(inbox.sorted.first?.id, "31600000001@s.whatsapp.net")
        XCTAssertEqual(inbox.add(message("2", chat: "31600000001@s.whatsapp.net"), filters: filters), .duplicate)
        // The same person under another form is the same chat.
        XCTAssertEqual(inbox.add(message("4", chat: "31600000001:7@c.us", at: 9), filters: filters), .notify)
        XCTAssertEqual(inbox.conversations.count, 2)
        // Answering from the phone reads the chat.
        XCTAssertEqual(inbox.add(message("5", chat: "31600000002@s.whatsapp.net", at: 10, fromMe: true), filters: filters), .quiet)
        XCTAssertEqual(inbox.conversations["31600000002@s.whatsapp.net"]?.unread, 0)
    }

    /// A restart loads history that counts nothing as new: what was unread when Nook quit is carried over until read.
    func testUnreadIsCarriedAcrossARestartUntilRead() {
        let chat = "31600000001@s.whatsapp.net"
        let now = Date(timeIntervalSince1970: 1_800_000_100)
        var before = WAInbox()
        before.add(message("1", chat: chat, at: 1), filters: WAFilters())
        before.add(message("2", chat: chat, at: 2), filters: WAFilters())
        let saved = WAUnreadCarry.kept(carried: [:], inbox: before, readSince: { _ in nil }, now: now)
        XCTAssertEqual(saved[chat], WAUnreadCarry(count: 2, last: Date(timeIntervalSince1970: 1_800_000_002)))

        // Next launch: the same messages come back as history, one new message arrives live.
        var after = WAInbox()
        after.add(message("1", chat: chat, at: 1), filters: WAFilters(), history: true)
        after.add(message("2", chat: chat, at: 2), filters: WAFilters(), history: true)
        after.add(message("3", chat: chat, at: 3), filters: WAFilters())
        let next = WAUnreadCarry.kept(carried: saved, inbox: after, readSince: { _ in nil }, now: now)
        XCTAssertEqual(next[chat]?.count, 3)
        XCTAssertEqual(next[chat]?.last, Date(timeIntervalSince1970: 1_800_000_003))

        // Read (or answered in) after the newest counted message: the carry ends; read before it, it holds.
        XCTAssertFalse(saved[chat]!.holds(readSince: Date(timeIntervalSince1970: 1_800_000_002)))
        XCTAssertTrue(saved[chat]!.holds(readSince: Date(timeIntervalSince1970: 1_800_000_001)))
        let read = WAUnreadCarry.kept(carried: saved, inbox: WAInbox(), readSince: { _ in now }, now: now)
        XCTAssertNil(read[chat])
        // A carry left alone for months is forgotten.
        let stale = WAUnreadCarry.kept(carried: saved, inbox: WAInbox(), readSince: { _ in nil },
                                       now: now.addingTimeInterval(ChatReadMarks.maxAge))
        XCTAssertNil(stale[chat])
    }

    /// OpenWA says a chat was read on the phone only through its count: a chat it lists as read, as of Nook's newest
    /// message there or later, is read; one the list is behind on, or one with nothing new in Nook, is left alone.
    func testAChatReadOnThePhoneIsReadWhenTheGatewayCountsNothing() {
        let read = "31600000001@s.whatsapp.net"
        let behind = "31600000002@s.whatsapp.net"
        let quiet = "31600000003@s.whatsapp.net"
        let carried = "31600000004@s.whatsapp.net"
        var inbox = WAInbox()
        inbox.add(message("1", chat: read, at: 5), filters: WAFilters())
        inbox.add(message("2", chat: behind, at: 9), filters: WAFilters())
        inbox.add(message("3", chat: quiet, at: 5), filters: WAFilters(), history: true)
        let at = { (seconds: TimeInterval) in Date(timeIntervalSince1970: 1_800_000_000 + seconds) }
        let list = [
            WAChatInfo(jid: read, name: "Anna", last: at(5), unread: 0),
            WAChatInfo(jid: behind, name: "Bob", last: at(8), unread: 0),
            WAChatInfo(jid: quiet, name: "Cas", last: at(5), unread: 0),
            WAChatInfo(jid: carried, name: "Dirk", last: at(7), unread: 0),
            WAChatInfo(jid: "31600000005@s.whatsapp.net", name: "Eva", last: at(7), unread: 2),
        ]
        let carry = [carried: WAUnreadCarry(count: 1, last: at(6))]
        XCTAssertEqual(Set(inbox.readInGateway(list) { carry[$0] }), [read, carried])
    }

    /// "@open chat Jan" in the Mac app: a person's chat opens by their number; a group or a hidden id has no such link.
    func testAppLinkOpensAPersonsChatByNumber() {
        XCTAssertEqual(WAJID.appLink("31600000001@s.whatsapp.net")?.absoluteString, "whatsapp://send?phone=31600000001")
        XCTAssertEqual(WAJID.appLink("31600000001:12@s.whatsapp.net")?.absoluteString, "whatsapp://send?phone=31600000001")
        XCTAssertEqual(WAJID.appLink("31600000001@c.us")?.absoluteString, "whatsapp://send?phone=31600000001")
        XCTAssertNil(WAJID.appLink("120363001@g.us"))
        XCTAssertNil(WAJID.appLink("120363001@newsletter"))
        XCTAssertNil(WAJID.appLink("123456789@lid"))
        XCTAssertNil(WAJID.appLink("status@broadcast"))
        XCTAssertNil(WAJID.appLink("jan@s.whatsapp.net"))
    }

    func testStatusUpdatesAndChannelsStayQuietUntilAsked() {
        var inbox = WAInbox()
        XCTAssertEqual(WAJID.kind("status@broadcast"), .status)
        XCTAssertEqual(WAJID.kind("120363001@newsletter"), .channel)
        XCTAssertEqual(WAJID.kind("31600000001@s.whatsapp.net"), .person)
        XCTAssertEqual(inbox.add(message("s1", chat: "status@broadcast"), filters: WAFilters()), .quiet)
        XCTAssertEqual(inbox.add(message("c1", chat: "120363001@newsletter"), filters: WAFilters()), .quiet)
        XCTAssertTrue(inbox.visible(filters: WAFilters()).isEmpty)
        var loud = WAFilters()
        loud.muteStatus = false
        loud.muteChannels = false
        XCTAssertEqual(inbox.add(message("s2", chat: "status@broadcast", at: 1), filters: loud), .notify)
        XCTAssertEqual(inbox.add(message("c2", chat: "120363001@newsletter", at: 1), filters: loud), .notify)
        XCTAssertEqual(inbox.visible(filters: loud).count, 2)
    }

    func testEachChatCanBeLouderOrQuieterThanItsKind() {
        var inbox = WAInbox()
        var filters = WAFilters()
        // A group you care about reaches you without a mention; a person you muted never does, even with a mention.
        filters.setMode(.loud, for: "1@g.us")
        filters.setMode(.muted, for: "31600000002:3@c.us")
        XCTAssertEqual(filters.mode(for: "31600000002@s.whatsapp.net"), .muted)
        XCTAssertEqual(inbox.add(message("g1", chat: "1@g.us", from: "316@s.whatsapp.net"), filters: filters), .notify)
        XCTAssertEqual(inbox.add(message("p1", chat: "31600000002@s.whatsapp.net", mention: true), filters: filters), .quiet)
        XCTAssertEqual(inbox.visible(filters: filters).map(\.id), ["1@g.us"])
        // Back to automatic: the kind's rule applies again, and the choice leaves the table.
        filters.setMode(.automatic, for: "1@g.us")
        XCTAssertNil(filters.modes["1@g.us"])
        XCTAssertEqual(inbox.add(message("g2", chat: "1@g.us", from: "316@s.whatsapp.net", at: 2), filters: filters), .quiet)
    }

    func testAChatMutedOnThePhoneStaysQuietWhileAutomatic() {
        var inbox = WAInbox()
        var filters = WAFilters()
        filters.mutedInApp = ["31600000002@s.whatsapp.net"]
        XCTAssertEqual(inbox.add(message("p1", chat: "31600000002@s.whatsapp.net"), filters: filters), .quiet)
        XCTAssertTrue(inbox.visible(filters: filters).isEmpty, "the shared rules decide WhatsApp's own list too")
        filters.setMode(.loud, for: "31600000002@s.whatsapp.net")
        XCTAssertEqual(inbox.add(message("p2", chat: "31600000002@s.whatsapp.net", at: 1), filters: filters), .notify)
        XCTAssertEqual(filters.rules.mode(for: "31600000002@s.whatsapp.net"), .loud, "kept in the shared rules")
    }

    func testGroupsStayQuietUnlessTheyMentionYou() {
        var inbox = WAInbox()
        let group = "120363000000000001@g.us"
        XCTAssertEqual(inbox.add(message("g1", chat: group, from: "316@s.whatsapp.net"), filters: WAFilters()), .quiet)
        XCTAssertTrue(inbox.visible(filters: WAFilters()).isEmpty)
        XCTAssertEqual(inbox.add(message("g2", chat: group, from: "316@s.whatsapp.net", mention: true), filters: WAFilters()), .notify)
        var filters = WAFilters()
        filters.ignored = ["31600000009@s.whatsapp.net"]
        XCTAssertEqual(inbox.add(message("i1", chat: "31600000009@s.whatsapp.net"), filters: filters), .ignored)
    }

    func testHistoryIsKeptButNeverNew() {
        var inbox = WAInbox()
        XCTAssertEqual(inbox.add(message("h1", chat: "1@s.whatsapp.net"), filters: WAFilters(), history: true), .quiet)
        XCTAssertEqual(inbox.conversations["1@s.whatsapp.net"]?.unread, 0)
        // More than a chat keeps: the oldest go, the newest stay.
        let count = WAInbox.keep + 5
        for index in 0..<count { inbox.add(message("m\(index)", chat: "1@s.whatsapp.net", at: Double(index + 1)), filters: WAFilters()) }
        XCTAssertEqual(inbox.conversations["1@s.whatsapp.net"]?.messages.count, WAInbox.keep)
        XCTAssertEqual(inbox.conversations["1@s.whatsapp.net"]?.messages.last?.id, "m\(count - 1)")
    }

    func testLoadingOlderMessagesBringsBackWhatAChatLetGo() {
        var inbox = WAInbox()
        let chat = "1@s.whatsapp.net"
        let count = WAInbox.keep + 5
        for index in 0..<count { inbox.add(message("m\(index)", chat: chat, at: Double(index + 1)), filters: WAFilters()) }
        XCTAssertEqual(inbox.conversations[chat]?.canLoadOlder, true, "full: older ones may exist")
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.id, "m5")

        XCTAssertEqual(inbox.growCapacity(chat), WAInbox.keep + WAInbox.olderStep)
        for index in 0..<count { inbox.add(message("m\(index)", chat: chat, at: Double(index + 1)), filters: WAFilters(), history: true) }
        XCTAssertEqual(inbox.conversations[chat]?.messages.count, count, "the five it let go are back")
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.id, "m0")
        XCTAssertEqual(inbox.conversations[chat]?.unread, count, "history never changes the unread count")

        inbox.markOldestReached(chat)
        XCTAssertEqual(inbox.conversations[chat]?.canLoadOlder, false)
    }

    func testAChatShortOfItsCapacityCanStillLoadOlder() {
        var inbox = WAInbox()
        let chat = "1@s.whatsapp.net"
        for index in 0..<WAInbox.keep { inbox.add(message("m\(index)", chat: chat, at: Double(index + 1)), filters: WAFilters()) }
        // A load that brought fewer than it made room for (blanks and votes show nothing) is not the chat's start.
        XCTAssertEqual(inbox.growCapacity(chat), WAInbox.keep + WAInbox.olderStep)
        XCTAssertEqual(inbox.conversations[chat]?.canLoadOlder, true)
    }

    func testGOWAMessagePagesCountEveryEntry() {
        let page = Data(#"{"results":{"data":[{"id":"a","chat_jid":"1@s.whatsapp.net","content":"hi"},{"id":"b"}]}}"#.utf8)
        XCTAssertEqual(WAGOWA.messageCount(page), 2, "the offset moves by what the page held, not by what Nook keeps")
        XCTAssertEqual(WAGOWA.messageCount(Data("{}".utf8)), 0)
    }

    func testAGroupKnownOnlyByItsIdIsAskedItsName() {
        let old = "31622360496-1542111077@g.us"
        XCTAssertTrue(WAJID.isPlaceholderName("Group 31622360496-1542111077", for: old), "the gateway's stand-in")
        XCTAssertTrue(WAJID.isPlaceholderName("", for: old))
        XCTAssertTrue(WAJID.isPlaceholderName(WAJID.displayNumber(old), for: old))
        XCTAssertTrue(WAJID.isPlaceholderName("120363000000000001@g.us", for: "120363000000000001@g.us"))
        XCTAssertFalse(WAJID.isPlaceholderName("Familie", for: old))
        XCTAssertTrue(WAJID.isPlaceholderName("+31 6 12345678, +31 6 87654321", for: old), "only the members' numbers")
        XCTAssertFalse(WAJID.isPlaceholderName("2024", for: old), "a short number is a name")
        XCTAssertFalse(WAJID.isPlaceholderName("🎉", for: old))
    }

    func testAReloadedChatListKeepsTheGroupNamesItLearned() {
        let group = "120363413281278207@g.us"
        let other = "31683192007-1552852894@g.us"
        let person = "31612345678@s.whatsapp.net"
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = [WAChatInfo(jid: group, name: "Hongarije 2027", last: at),
                        WAChatInfo(jid: other, name: "Group 31683192007-1552852894", last: at),
                        WAChatInfo(jid: person, name: "Anna", last: at)]
        // GOWA lists every group as "Group <id>" again on each reload.
        let reloaded = [WAChatInfo(jid: group, name: "Group 120363413281278207", last: at.addingTimeInterval(60), muted: true),
                        WAChatInfo(jid: other, name: "Group 31683192007-1552852894", last: at),
                        WAChatInfo(jid: person, name: "Anna B.", last: at),
                        WAChatInfo(jid: "120363000000000009@g.us", name: "Nieuw", last: at)]
        let kept = WAChatInfo.keepingNames(reloaded, from: previous)
        XCTAssertEqual(kept.map(\.name), ["Hongarije 2027", "Group 31683192007-1552852894", "Anna B.", "Nieuw"],
                       "a learned name stays, a new real name wins, an unnamed group stays unnamed")
        XCTAssertEqual(kept[0].last, at.addingTimeInterval(60), "only the name is carried over")
        XCTAssertEqual(kept[0].muted, true)
    }

    func testAnUnnamedGroupKeepsTheNameTheInboxShows() {
        let group = "120363402647779979@g.us"
        XCTAssertEqual(WAJID.keepingGroupName("Group 120363402647779979", for: group, shown: "JV reis"), "JV reis")
        XCTAssertEqual(WAJID.keepingGroupName("JV reis 2026", for: group, shown: "JV reis"), "JV reis 2026", "a renamed group")
        XCTAssertEqual(WAJID.keepingGroupName("Group 120363402647779979", for: group, shown: "Group 120363402647779979"),
                       "Group 120363402647779979")
        XCTAssertEqual(WAJID.keepingGroupName("Group 120363402647779979", for: group, shown: nil), "Group 120363402647779979")
        XCTAssertEqual(WAJID.keepingGroupName("+31612345678", for: "31612345678@s.whatsapp.net", shown: "Anna"), "+31612345678",
                       "only groups: a person's number is the gateway's own word")
    }

    func testOpeningAGroupKeepsItsRealName() {
        let group = "31622360496-1542111077@g.us"
        var inbox = WAInbox()
        inbox.add(message("a", chat: group, from: "2@s.whatsapp.net"), filters: WAFilters(), name: "Familie")
        var history = message("b", chat: group, from: "3@s.whatsapp.net", at: 1)
        history.chatName = "Group 31622360496-1542111077"
        inbox.add(history, filters: WAFilters(), history: true)
        XCTAssertEqual(inbox.conversations[group]?.name, "Familie", "the gateway's stand-in never replaces the real name")
        var renamed = message("c", chat: group, from: "3@s.whatsapp.net", at: 2)
        renamed.chatName = "Familie 2026"
        inbox.add(renamed, filters: WAFilters())
        XCTAssertEqual(inbox.conversations[group]?.name, "Familie 2026", "a real new name still comes through")
    }

    func testTheListOfYourGroupsNamesEveryGroupAtOnce() {
        let json = """
        {"code":"SUCCESS","results":{"data":[
          {"JID":"120363000000000001@g.us","Name":"Familie"},
          {"JID":"120363000000000002@g.us","Name":"","LinkedParentJID":"120363000000000003@g.us"},
          {"JID":"120363000000000003@g.us","Name":"Buurt","IsParent":true},
          {"JID":"120363000000000004@g.us","Name":""}
        ]}}
        """
        let names = WAGOWA.groupNames(Data(json.utf8))
        XCTAssertEqual(names["120363000000000001@g.us"], "Familie")
        XCTAssertEqual(names["120363000000000002@g.us"], "Buurt", "a community's announcement group takes its community's name")
        XCTAssertNil(names["120363000000000004@g.us"])
        XCTAssertTrue(WAGOWA.groupNames(Data("{}".utf8)).isEmpty)
    }

    func testAGroupYouLeftIsMissingFromYourGroups() {
        let json = #"{"code":"SUCCESS","results":{"data":[{"JID":"1@g.us","Name":"Familie"},{"jid":"2@g.us"}]}}"#
        let joined = WAGOWA.joinedGroups(Data(json.utf8))
        XCTAssertEqual(joined, ["1@g.us", "2@g.us"])
        XCTAssertNil(WAGOWA.joinedGroups(Data("{}".utf8)), "an answer without a list says nothing")

        let known = ["1@g.us", "2@g.us", "3@g.us", "31612345678@s.whatsapp.net"]
        XCTAssertEqual(WhatsAppLeftGroups.left(known: known, joined: joined ?? []), ["3@g.us"], "people's chats are never left")
        XCTAssertNil(WhatsAppLeftGroups.left(known: known, joined: []), "a list without any group you have is no answer")
        XCTAssertNil(WhatsAppLeftGroups.left(known: known, joined: ["9@g.us"]))
        XCTAssertEqual(WhatsAppLeftGroups.left(known: ["31612345678@s.whatsapp.net"], joined: []), [])
    }

    func testGOWAFindsHomebrewsFFmpeg() {
        XCTAssertEqual(WAGOWA.searchPath("/usr/bin:/bin:/usr/sbin:/sbin"),
                       "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
        XCTAssertEqual(WAGOWA.searchPath("/opt/homebrew/bin:/usr/bin"), "/opt/homebrew/bin:/usr/bin:/usr/local/bin")
        XCTAssertEqual(WAGOWA.searchPath(nil), "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
    }

    func testARefusedSendSaysWhyNotOnlyItsCode() {
        let refused = #"{"status":500,"code":"INTERNAL_SERVER_ERROR","message":"failed to create thumbnail exit status 1","results":null}"#
        XCTAssertEqual(WAGOWA.errorReason(Data(refused.utf8)), "failed to create thumbnail exit status 1")
        let noFFmpeg = #"{"status":500,"code":"INTERNAL_SERVER_ERROR","message":"ffmpeg not installed","results":null}"#
        XCTAssertEqual(WAGOWA.errorReason(Data(noFFmpeg.utf8)), tr("whatsapp.gowa.needsFFmpeg"), "says how to get ffmpeg")
        XCTAssertEqual(WAGOWA.errorReason(Data(#"{"code":"DEVICE_ID_REQUIRED","message":" "}"#.utf8)), "DEVICE_ID_REQUIRED")
        XCTAssertNil(WAGOWA.errorReason(Data("<html>".utf8)))
    }

    func testOneGroupsInfoNamesItOrItsCommunity() {
        let flat = #"{"results":{"JID":"120363000000000001@g.us","Name":"Familie"}}"#
        XCTAssertEqual(WAGOWA.groupInfo(Data(flat.utf8)).name, "Familie")
        let wrapped = #"{"results":{"data":{"JID":"120363000000000002@g.us","Name":"","LinkedParentJID":"120363000000000003@g.us"}}}"#
        let info = WAGOWA.groupInfo(Data(wrapped.utf8))
        XCTAssertNil(info.name)
        XCTAssertEqual(info.parent, "120363000000000003@g.us", "an announcement group points at its community")
        XCTAssertNil(WAGOWA.groupInfo(Data("{}".utf8)).name)
    }

    func testVotesMoveTheirPollInsteadOfShowingAsMessages() {
        let group = "120363000000000001@g.us"
        let creation = WAPollData.gowa(["type": "creation", "poll_id": "P1", "question": "Lunch?",
                                        "options": [["name": "Pizza"], ["name": "Sushi"]], "selectable_options_count": 1])
        XCTAssertEqual(creation.poll, WAPoll(question: "Lunch?", options: ["Pizza", "Sushi"]))
        var inbox = WAInbox()
        var poll = message("P1", chat: group, text: "")
        poll.poll = creation.poll
        inbox.add(poll, filters: WAFilters(), history: true)
        var vote = message("V1", chat: group, from: "316@s.whatsapp.net", text: "")
        vote.pollVote = WAPollData.gowa(["type": "vote", "poll_id": "P1", "selected_options": ["Sushi"]]).vote
        XCTAssertEqual(inbox.add(vote, filters: WAFilters()), .quiet)
        var mine = message("V2", chat: group, text: "", fromMe: true)
        mine.pollVote = WAPollVote(poll: "P1", choice: ["Sushi"])
        inbox.add(mine, filters: WAFilters())
        let shown = inbox.conversations[group]?.messages
        XCTAssertEqual(shown?.map(\.id), ["P1"], "a vote is no message of its own")
        XCTAssertEqual(shown?.first?.poll?.chatPoll.options, [
            ChatPoll.Option(text: "Pizza", votes: 0, chosen: false, voters: []),
            ChatPoll.Option(text: "Sushi", votes: 2, chosen: true, voters: [tr("chat.poll.you"), WAJID.displayNumber("316@s.whatsapp.net")])
        ])
        var cleared = message("V3", chat: group, from: "316@s.whatsapp.net", text: "")
        cleared.pollVote = WAPollVote(poll: "P1", choice: [])
        inbox.add(cleared, filters: WAFilters())
        XCTAssertEqual(inbox.conversations[group]?.messages.first?.poll?.chatPoll.total, 1, "a cleared vote takes theirs back")
        XCTAssertTrue(WAPollData.isVoteText("Poll vote cleared"))
        XCTAssertTrue(WAPollData.isVoteText("Poll vote: Nee"))
        XCTAssertFalse(WAPollData.isVoteText("Poll: Lunch?"))
        XCTAssertEqual(WAPollData.openwa(["name": "Q", "options": ["a", "b"], "allowMultipleAnswers": true]),
                       WAPoll(question: "Q", options: ["a", "b"], multiple: true))
    }

    func testPollVotesAreKeptAcrossARestart() throws {
        let group = "120363000000000001@g.us"
        let lunch = WAPoll(question: "Lunch?", options: ["Pizza", "Sushi"])
        var poll = message("P1", chat: group, text: "")
        poll.poll = lunch
        var before = WAInbox()
        // Seen live: every vote from here on passes through Nook.
        before.add(poll, filters: WAFilters())
        var vote = message("V1", chat: group, from: "316@s.whatsapp.net", text: "")
        vote.pollVote = WAPollVote(poll: "P1", choice: ["Pizza"])
        before.add(vote, filters: WAFilters())
        before.applyVote(WAPollVote(poll: "P1", choice: ["Sushi"]), chat: group, voter: WAPoll.me)
        XCTAssertEqual(before.pollLedger["P1"]?.complete, true)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("nook-poll-votes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        WAPollStore.save(before.pollLedger, to: file)
        let loaded = WAPollStore.load(from: file)
        XCTAssertEqual(loaded, before.pollLedger.pruned())

        // After the restart the poll comes back from GOWA's own database, which keeps no votes.
        var after = WAInbox(polls: loaded)
        var stored = poll
        stored.poll?.counted = false
        after.add(stored, filters: WAFilters(), history: true)
        let shown = try XCTUnwrap(after.conversations[group]?.messages.first?.poll?.chatPoll)
        XCTAssertTrue(shown.counted, "seen live before the restart: its counts are complete")
        XCTAssertEqual(shown.options.map(\.votes), [1, 1])
        XCTAssertEqual(shown.chosen, ["Sushi"])

        // An empty ledger leaves no file behind (WhatsApp turned off).
        after.clear()
        XCTAssertTrue(after.pollLedger.isEmpty)
        WAPollStore.save(after.pollLedger, to: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAVoteOnAPollNookDoesNotShowYetIsKeptForIt() throws {
        let group = "120363000000000001@g.us"
        var inbox = WAInbox()
        XCTAssertNil(inbox.applyVote(WAPollVote(poll: "P2", choice: ["Ja"]), chat: group, voter: "316@s.whatsapp.net"))
        var poll = message("P2", chat: group, text: "")
        poll.poll = WAPoll(question: "Mee?", options: ["Ja", "Nee"])
        inbox.add(poll, filters: WAFilters(), history: true)
        let shown = try XCTUnwrap(inbox.conversations[group]?.messages.first?.poll?.chatPoll)
        XCTAssertFalse(shown.counted, "from history: votes from before may be missing")
        XCTAssertTrue(shown.partial, "the vote Nook saw still shows")
        XCTAssertEqual(shown.options.map(\.votes), [1, 0])

        // Without any known vote such a poll shows no counts, as before.
        var empty = message("P3", chat: group, text: "")
        empty.poll = WAPoll(question: "Waar?", options: ["Hier"])
        inbox.add(empty, filters: WAFilters(), history: true)
        let quiet = try XCTUnwrap(inbox.conversations[group]?.messages.first { $0.id == "P3" }?.poll?.chatPoll)
        XCTAssertFalse(quiet.counted)
        XCTAssertFalse(quiet.partial)
    }

    func testOldPollVotesAreForgotten() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = WAPollLedger()
        ledger.record(WAPollVote(poll: "old", choice: ["a"]), voter: "1", at: now.addingTimeInterval(-WAPollLedger.maxAge - 1))
        for index in 0..<(WAPollLedger.limit + 5) {
            ledger.record(WAPollVote(poll: "P\(index)", choice: ["a"]), voter: "1", at: now.addingTimeInterval(-Double(index)))
        }
        let pruned = ledger.pruned(now: now)
        XCTAssertNil(pruned["old"])
        XCTAssertEqual(pruned.polls.count, WAPollLedger.limit)
        XCTAssertNotNil(pruned["P0"], "the most recently touched stay")
        XCTAssertNil(pruned["P\(WAPollLedger.limit)"])
    }

    func testPollVotersAreNamedAsTheGroupKnowsThem() {
        let group = "120363000000000001@g.us"
        var conversation = WAConversation(id: group, name: "Club", isGroup: true, lastActivity: Date())
        conversation.members = [WAMember(ids: ["123@lid", "31600000001@s.whatsapp.net"], name: "Anna")]
        var written = message("M1", chat: group, from: "31600000002@s.whatsapp.net", name: "Bram")
        written.chat = group
        conversation.messages = [written]
        var poll = WAPoll(question: "Lunch?", options: ["Pizza", "Sushi"])
        poll.votes = ["123@lid": ["Pizza"], "31600000002@s.whatsapp.net": ["Pizza", "Sushi"], WAPoll.me: ["Sushi"],
                      "31699999999@s.whatsapp.net": ["Sushi"]]
        var names = WAMemberIndex(conversation)
        let shown = poll.chatPoll { names.name($0) }
        XCTAssertEqual(shown.options[0].voters, ["Anna", "Bram"], "by the name the gateway gives, else the one they wrote under")
        XCTAssertEqual(shown.options[1].voters, [tr("chat.poll.you"), "Bram", WAJID.displayNumber("31699999999@s.whatsapp.net")],
                       "you first, someone unknown by their number")
        XCTAssertEqual(shown.options.map(\.votes), [2, 3])
        XCTAssertTrue(shown.namesVoters)
    }

    func testContactsNameMembersReadersAndChats() {
        let book = WANameBook(contacts: ["600000001": "Mama"],
                              gateway: [WAContact(jid: "31600000001@s.whatsapp.net", name: "Ans"),
                                        WAContact(jid: "31600000002@s.whatsapp.net", name: "Bram de Vries"),
                                        WAContact(jid: "45600000000001@lid", name: "Cor"),
                                        WAContact(jid: "31600000009@s.whatsapp.net", name: "+31600000009")])
        XCTAssertEqual(book.name("31600000001@c.us"), "Mama", "your own Contacts win over the phone's")
        XCTAssertEqual(book.name("+31 6 0000 0002"), "Bram de Vries", "found by the last nine digits")
        XCTAssertEqual(book.name("45600000000001@lid"), "Cor")
        XCTAssertNil(book.name("45600000000001@s.whatsapp.net"), "an @lid is not a number")
        XCTAssertNil(book.name("31600000009@s.whatsapp.net"), "a name that is only the number is none")
        XCTAssertNil(book.name("120363000000000001@g.us"))

        // A member known by their @lid is named by the contact saved under their number.
        let group = "120363000000000001@g.us"
        var conversation = WAConversation(id: group, name: "Club", isGroup: true, lastActivity: Date())
        conversation.members = [WAMember(ids: ["123@lid", "31600000001@s.whatsapp.net"], name: "Annie"),
                                WAMember(ids: ["31600000002@s.whatsapp.net"], name: "")]
        var names = WAMemberIndex(conversation, book: book)
        XCTAssertEqual(names.name("123@lid"), "Mama")
        XCTAssertEqual(names.name("31600000002@s.whatsapp.net"), "Bram de Vries")
        XCTAssertEqual(names.name("45600000000001@lid"), "Cor", "someone who is no member yet is still named")
        XCTAssertEqual(names.all, ["Mama", "Bram de Vries"])

        // A private chat is called by the saved name, also when a message brings their own.
        var inbox = WAInbox()
        inbox.add(message("M1", chat: "31600000002@s.whatsapp.net", name: "~bram"), filters: WAFilters())
        XCTAssertEqual(inbox.conversations["31600000002@s.whatsapp.net"]?.name, "~bram")
        inbox.setNames(book)
        XCTAssertEqual(inbox.conversations["31600000002@s.whatsapp.net"]?.name, "Bram de Vries")
        inbox.add(message("M2", chat: "31600000002@s.whatsapp.net", at: 1, name: "~bram"), filters: WAFilters())
        inbox.rename("31600000002@s.whatsapp.net", to: "Other")
        XCTAssertEqual(inbox.conversations["31600000002@s.whatsapp.net"]?.name, "Bram de Vries")
    }

    func testBothGatewaysListContacts() {
        let gowa = Data(#"{"code":"SUCCESS","results":{"data":[{"jid":"31600000001@s.whatsapp.net","name":"Ans"},{"jid":"x@s.whatsapp.net","name":""}]}}"#.utf8)
        XCTAssertEqual(WAGOWA.contacts(gowa), [WAContact(jid: "31600000001@s.whatsapp.net", name: "Ans")])
        let openwa = Data(#"[{"id":"31600000001@c.us","name":"Ans","pushName":"A"},{"id":"31600000002@c.us","name":"","pushName":"Bram"},{"id":"31600000003@c.us"}]"#.utf8)
        XCTAssertEqual(WAOpenWA.contacts(openwa), [WAContact(jid: "31600000001@c.us", name: "Ans"),
                                                   WAContact(jid: "31600000002@c.us", name: "Bram")])
    }

    func testTicksThatCameInLiveOutlastARestart() throws {
        let chat = "31611111111@s.whatsapp.net"
        let group = "120363000000000001@g.us"
        var inbox = WAInbox()
        inbox.add(message("M1", chat: chat, fromMe: true), filters: WAFilters())
        inbox.add(message("G1", chat: group, fromMe: true), filters: WAFilters())
        let read = Date(timeIntervalSince1970: 1_800_000_100)
        inbox.applyReceipt(.read, ids: ["M1"], chat: chat, at: read)
        inbox.applyMemberReceipt(.read, ids: ["G1"], chat: group, member: "31600000001@s.whatsapp.net", at: read)
        // A receipt for a message the chat no longer keeps waits for it too.
        inbox.applyMemberReceipt(.delivered, ids: ["G0"], chat: group, member: "31600000002@s.whatsapp.net", at: read)

        // Written and read back, as across a restart.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("receipts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        WAReceiptStore.save(inbox.receiptLedger, to: file)
        var restarted = WAInbox(receipts: WAReceiptStore.load(from: file))
        // The gateway's history brings the messages back without ticks.
        restarted.add(message("M1", chat: chat, fromMe: true), filters: WAFilters(), history: true)
        restarted.add(message("G1", chat: group, fromMe: true), filters: WAFilters(), history: true)
        restarted.add(message("G0", chat: group, at: -1, fromMe: true), filters: WAFilters(), history: true)
        let m1 = restarted.conversations[chat]?.messages.first
        XCTAssertEqual(m1?.receipt, .read)
        XCTAssertEqual(m1?.readers[chat]?.date, read)
        let g1 = restarted.conversations[group]?.messages.first { $0.id == "G1" }
        XCTAssertEqual(g1?.readers["31600000001@s.whatsapp.net"]?.receipt, .read)
        XCTAssertEqual(g1?.readers["31600000001@s.whatsapp.net"]?.date, read)
        let g0 = restarted.conversations[group]?.messages.first { $0.id == "G0" }
        XCTAssertEqual(g0?.readers["31600000002@s.whatsapp.net"]?.receipt, .delivered)
        XCTAssertEqual(WAReceiptStore.load(from: file).entries.count, 3)
    }

    func testAnOpenedChatFetchesItsMessagesAgainNotOnlyOnce() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(WAInbox.historyDue(last: nil, now: now))
        XCTAssertFalse(WAInbox.historyDue(last: now.addingTimeInterval(-5), now: now), "opened twice in a row: fetched once")
        XCTAssertTrue(WAInbox.historyDue(last: now.addingTimeInterval(-86_400), now: now), "opened yesterday: fetched again")
        XCTAssertTrue(WAInbox.historyDue(last: now.addingTimeInterval(3_600), now: now), "the clock was set back")

        // Yesterday's history is kept; today's poll the live feed missed comes in with the next fetch.
        let group = "120363000000000001@g.us"
        var inbox = WAInbox()
        inbox.add(message("Y1", chat: group, at: -86_400), filters: WAFilters(), history: true)
        var poll = message("P1", chat: group, text: "")
        poll.poll = WAPoll(question: "Lunch?", options: ["Pizza", "Sushi"])
        let fetched = [message("Y1", chat: group, at: -86_400), poll]
        for message in fetched { inbox.add(message, filters: WAFilters(), history: true) }
        let kept = inbox.conversations[group]?.messages ?? []
        XCTAssertEqual(WAInbox.newest(fetched, kept, limit: 20).map(\.id), ["Y1", "P1"])
        XCTAssertEqual(inbox.conversations[group]?.unread, 0, "fetched history counts as read")
    }

    func testPollsGOWAKeepsOutOfTheHistoryComeFromItsOwnDatabase() {
        let group = "120363000000000001@g.us"
        XCTAssertTrue(WAGOWAStoredPolls.pollsSQL(chats: [group], limit: 20).contains("chat_jid IN ('\(group)')"))
        XCTAssertTrue(WAGOWAStoredPolls.sendersSQL(ids: ["it's"]).contains("'it''s'"), "quotes are escaped")

        let rows: [[String: Any]] = [
            ["id": "P1", "chat": group, "question": "Lunch?", "options": #"[{"name":"Pizza","hash":"a"},{"name":"Sushi","hash":"b"}]"#,
             "selectable": 1, "created": "2027-01-15 09:00:00.5+01:00"],
            ["id": "P2", "chat": group, "question": "Wanneer?", "options": #"[{"name":"Ma"},{"name":"Di"}]"#,
             "selectable": 0, "created": "2027-01-15 10:00:00 +0000 UTC"],
            ["id": "", "chat": group, "question": "No id", "options": "[]", "selectable": 1, "created": "2027-01-15 09:00:00"],
        ]
        let polls = WAGOWAStoredPolls.polls(rows)
        XCTAssertEqual(polls.map(\.id), ["P1", "P2"])
        XCTAssertEqual(polls.first?.poll, WAPoll(question: "Lunch?", options: ["Pizza", "Sushi"], counted: false))
        XCTAssertEqual(polls.last?.poll.multiple, true, "0 is any number of answers")
        XCTAssertEqual(polls.first?.date, Date(timeIntervalSince1970: 1_800_000_000 + 0.5), "09:00 at +01:00 is 08:00 UTC")
        XCTAssertEqual(polls.last?.date, Date(timeIntervalSince1970: 1_800_000_000 + 7_200))
        XCTAssertEqual(WAGOWAStoredPolls.date("2027-01-15T08:00:00Z"), Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(WAGOWAStoredPolls.date("gisteren"))

        // Who sent it: yours by your number or your @lid, else the member with the name WhatsApp has for them.
        let senders: [[String: Any]] = [
            ["id": "P1", "sender": "31600000000@s.whatsapp.net", "name": ""],
            ["id": "P2", "sender": "4242@lid", "name": "Anna"],
        ]
        let device: [String: Any] = ["jid": "31600000000:12@s.whatsapp.net", "lid": "999:12@lid"]
        let messages = WAGOWAStoredPolls.messages(polls, senders: senders, device: device)
        XCTAssertEqual(messages.map(\.fromMe), [true, false])
        XCTAssertEqual(messages.last?.senderName, "Anna")
        XCTAssertEqual(messages.last?.sender, "4242@lid")
        XCTAssertEqual(messages.first?.poll?.chatPoll.counted, false, "the votes before are not known: no counts")
        XCTAssertEqual(WAGOWAStoredPolls.messages(polls, senders: [], device: nil).first?.sender, group,
                       "without a sender the chat sent it")

        // Kept by Nook as any message, so it shows in the chat.
        var inbox = WAInbox()
        for message in messages { inbox.add(message, filters: WAFilters(), history: true) }
        XCTAssertEqual(inbox.conversations[group]?.messages.compactMap(\.poll?.question), ["Lunch?", "Wanneer?"])
    }

    func testGOWAVersionsCompareByNumber() {
        XCTAssertTrue(WAGOWARelease.isOlder("9.2.2", than: "9.3.0"))
        XCTAssertFalse(WAGOWARelease.isOlder("9.3.0", than: "9.3.0"))
        XCTAssertFalse(WAGOWARelease.isOlder("v9.10.1", than: "9.9.0"), "by number, not by text")
        XCTAssertTrue(WAGOWARelease.isOlder("9.6", than: "9.6.1"))
    }

    func testGOWASaysWhoIsTyping() {
        let typing = Data(#"{"event":"chat_presence","payload":{"from":"31611111111@s.whatsapp.net","sender_display_name":"Jan","chat_id":"120363000000000001@g.us","state":"composing","media":"audio","is_group":true}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: typing),
                       .typing(chat: "120363000000000001@g.us", people: [
                           WATyping(from: "31611111111@s.whatsapp.net", name: "Jan", active: true, recording: true)]))
        let paused = Data(#"{"event":"chat_presence","payload":{"from":"31611111111@s.whatsapp.net","chat_id":"31611111111@s.whatsapp.net","state":"paused","media":""}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: paused),
                       .typing(chat: "31611111111@s.whatsapp.net", people: [
                           WATyping(from: "31611111111@s.whatsapp.net", active: false)]))
        // A private chat as WhatsApp sends it now: the chat by the person's @lid, `from` by their number, which is how
        // every other event (and Nook) names that chat.
        let lid = Data(#"{"event":"chat_presence","payload":{"from":"31611111111@s.whatsapp.net","from_lid":"98765432109876@lid","chat_id":"98765432109876@lid","state":"composing","media":"","is_group":false}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: lid),
                       .typing(chat: "31611111111@s.whatsapp.net", people: [
                           WATyping(from: "31611111111@s.whatsapp.net", active: true)]))
    }

    func testOpenWASaysWhoIsTypingAndWhoReadIt() {
        let presence = Data(#"{"event":"presence.update","data":{"sessionId":"s","chatId":"120363000000000001@g.us","participants":[{"id":"31611111111@c.us","state":"recording"},{"id":"31622222222@c.us","state":"available"}]}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: presence),
                       .typing(chat: "120363000000000001@g.us", people: [
                           WATyping(from: "31611111111@c.us", active: true, recording: true),
                           WATyping(from: "31622222222@c.us", active: false)]))
        let receipt = Data(#"{"event":"message.receipt","data":{"id":"r1","messageId":"M1","chatId":"120363000000000001@g.us","participant":"31611111111@c.us","status":"read","timestamp":1786000000}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: receipt),
                       .memberReceipt(ids: ["M1"], chat: "120363000000000001@g.us", member: "31611111111@c.us", status: .read))
    }

    func testAPrivateChatsReceiptKeepsWhenItWasRead() {
        var inbox = WAInbox()
        let chat = "31611111111@s.whatsapp.net"
        let read = Date(timeIntervalSince1970: 1_000)
        inbox.add(WAMessage(id: "M1", chat: chat, sender: "me", senderName: "", text: "hoi", date: Date(timeIntervalSince1970: 900),
                            fromMe: true), filters: WAFilters())
        XCTAssertEqual(inbox.applyReceipt(.read, ids: ["M1"], chat: chat, at: read), chat)
        let message = inbox.conversations[chat]?.messages.first
        XCTAssertEqual(message?.receipt, .read)
        XCTAssertEqual(message?.readers[chat]?.date, read)
    }

    /// A read receipt that names only your newest message reads the ones you sent before it too, in a private chat,
    /// as WhatsApp shows it; a group's receipt is per message, and a message still going out stays as it is.
    func testReadingYourNewestMessageReadsTheEarlierOnes() {
        var inbox = WAInbox()
        let chat = "31611111111@s.whatsapp.net"
        let read = Date(timeIntervalSince1970: 1_000)
        for (id, second) in [("M1", 900.0), ("M2", 910.0), ("M3", 920.0)] {
            inbox.add(WAMessage(id: id, chat: chat, sender: "me", senderName: "", text: id, date: Date(timeIntervalSince1970: second),
                                fromMe: true), filters: WAFilters())
        }
        inbox.add(WAMessage(id: "T1", chat: chat, sender: chat, senderName: "Anna", text: "hi", date: Date(timeIntervalSince1970: 905)),
                  filters: WAFilters())
        XCTAssertEqual(inbox.applyReceipt(.read, ids: ["M2"], chat: chat, at: read), chat)
        let messages = inbox.conversations[chat]?.messages ?? []
        XCTAssertEqual(messages.first { $0.id == "M1" }?.receipt, .read, "sent before the one they read")
        XCTAssertEqual(messages.first { $0.id == "M1" }?.readers[chat]?.date, read)
        XCTAssertEqual(messages.first { $0.id == "M2" }?.receipt, .read)
        XCTAssertNotEqual(messages.first { $0.id == "M3" }?.receipt, .read, "sent after it: not read yet")
        XCTAssertNil(messages.first { $0.id == "T1" }?.receipt, "theirs gets no ticks")
    }

    func testAnEditedPollIsNoNewPoll() {
        let body = Data(#"{"event":"message","payload":{"id":"E1","chat_id":"120363000000000001@g.us","body":"Poll edited: Lunch?","poll":{"type":"edit","poll_id":"P1","question":"Lunch?","options":[{"name":"Pizza"}]}}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: body), .ignored)
        let creation = Data(#"{"event":"message","payload":{"id":"P1","chat_id":"120363000000000001@g.us","body":"Poll: Lunch?","poll":{"type":"creation","poll_id":"P1","question":"Lunch?","options":[{"name":"Pizza"}]}}}"#.utf8)
        guard case .message(let parsed)? = WAWebhook.parse(kind: .gowa, body: creation) else { return XCTFail("no poll") }
        XCTAssertEqual(parsed.poll?.question, "Lunch?")
        XCTAssertEqual(parsed.text, "")
    }

    func testChannelsGetTheirNameAndPicture() {
        let channel = "120363173134535056@newsletter"
        XCTAssertTrue(WAJID.isPlaceholderName(WAJID.displayNumber(channel), for: channel), "a channel known only by its number")
        let gowa = Data(#"{"results":{"data":[{"id":"120363173134535056@newsletter","thread_metadata":{"name":{"text":"Tech News"},"preview":{"url":"","direct_path":"/v/t61/abc.jpg?x=1"}}}]}}"#.utf8)
        XCTAssertEqual(WAAvatar.gowaChannels(gowa), [WAChannel(jid: channel, name: "Tech News",
                                                                 picture: URL(string: "https://mmg.whatsapp.net/v/t61/abc.jpg?x=1"))])
        XCTAssertEqual(WAAvatar.openwaChannels(Data(#"[{"id":"1@newsletter","name":"Updates"}]"#.utf8)),
                       [WAChannel(jid: "1@newsletter", name: "Updates", picture: nil)])
    }

    func testChatPicturesOnlyFromWhatsApp() {
        let gowa = Data(#"{"code":"SUCCESS","results":{"url":"https://pps.whatsapp.net/v/t61/abc.jpg?oh=1","type":"preview"}}"#.utf8)
        XCTAssertEqual(WAAvatar.url(gowa)?.host, "pps.whatsapp.net")
        let openwa = Data(#"{"url":"https://pps.whatsapp.net/v/x.jpg"}"#.utf8)
        XCTAssertNotNil(WAAvatar.url(openwa))
        XCTAssertNil(WAAvatar.url(Data(#"{"url":null}"#.utf8)), "no picture, or hidden")
        XCTAssertNil(WAAvatar.url(Data(#"{"url":"https://evil.example/x.jpg"}"#.utf8)), "never another host")
        XCTAssertNil(WAAvatar.url(Data(#"{"url":"https://pps.whatsapp.net.evil.example/x.jpg"}"#.utf8)))
        XCTAssertNil(WAAvatar.url(Data(#"{"url":"http://pps.whatsapp.net/x.jpg"}"#.utf8)))
    }

    func testCatchUpAfterSleepIsKeptButNeverNew() {
        var inbox = WAInbox()
        let chat = "1@s.whatsapp.net"
        let woke = Date(timeIntervalSince1970: 1_800_000_000 + 100)
        // Written while the Mac slept (likely read on the phone): kept, not unread, not announced.
        XCTAssertEqual(inbox.add(message("old", chat: chat, at: 10), filters: WAFilters(), quietBefore: woke), .quiet)
        XCTAssertEqual(inbox.conversations[chat]?.unread, 0)
        XCTAssertEqual(inbox.conversations[chat]?.messages.count, 1)
        // A message written now still reaches you.
        XCTAssertEqual(inbox.add(message("new", chat: chat, at: 200), filters: WAFilters(), quietBefore: woke), .notify)
        XCTAssertEqual(inbox.conversations[chat]?.unread, 1)
    }

    func testABlankFirstCopyOfAGroupMessageLeavesItNew() {
        var inbox = WAInbox()
        let group = "120363000000000001@g.us"
        // WhatsApp hands a group's sender key over under the message's own id, before the text: GOWA passes it on as a
        // blank message.
        XCTAssertEqual(inbox.add(message("M1", chat: group, from: "31611111111@s.whatsapp.net", text: ""), filters: WAFilters()),
                       .ignored)
        XCTAssertNil(inbox.conversations[group])
        // The message itself, under the same id, is new.
        XCTAssertNotEqual(inbox.add(message("M1", chat: group, from: "31611111111@s.whatsapp.net"), filters: WAFilters()),
                          .duplicate)
        XCTAssertEqual(inbox.conversations[group]?.unread, 1)
        XCTAssertEqual(inbox.conversations[group]?.messages.map(\.id), ["M1"])
    }

    // MARK: Webhook

    func testOnlyASignedDeliveryCounts() {
        let body = Data(#"{"event":"message","device_id":"31611111111@s.whatsapp.net","payload":{"id":"ABC","chat_id":"31622222222@s.whatsapp.net","from":"31622222222@s.whatsapp.net","from_name":"Jan","timestamp":"2026-10-18T12:00:00Z","is_from_me":false,"body":"Kom je vanavond?"}}"#.utf8)
        let signature = WAWebhook.signature(body: body, secret: "geheim")
        XCTAssertTrue(signature.hasPrefix("sha256="))
        XCTAssertTrue(WAWebhook.verify(kind: .gowa, headers: ["x-hub-signature-256": signature], body: body, secret: "geheim"))
        XCTAssertFalse(WAWebhook.verify(kind: .gowa, headers: ["x-hub-signature-256": signature], body: body, secret: "anders"))
        XCTAssertFalse(WAWebhook.verify(kind: .gowa, headers: [:], body: body, secret: "geheim"))
        XCTAssertFalse(WAWebhook.verify(kind: .openwa, headers: ["x-hub-signature-256": signature], body: body, secret: "geheim"))

        guard case .message(let parsed)? = WAWebhook.parse(kind: .gowa, body: body) else { return XCTFail("no message") }
        XCTAssertEqual(parsed.id, "ABC")
        XCTAssertEqual(parsed.senderName, "Jan")
        XCTAssertEqual(parsed.text, "Kom je vanavond?")
        XCTAssertFalse(parsed.fromMe)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: Data(#"{"event":"receipt"}"#.utf8)), .ignored)
        XCTAssertNil(WAWebhook.parse(kind: .gowa, body: Data("geen json".utf8)))
    }

    func testOpenWADelivery() {
        let body = Data(#"{"event":"message.received","sessionId":"s","data":{"id":"X1","from":"31633333333@c.us","chatId":"31633333333@c.us","body":"","type":"voice","timestamp":1800000000,"fromMe":false,"contact":{"pushName":"Sanne"}}}"#.utf8)
        guard case .message(let parsed)? = WAWebhook.parse(kind: .openwa, body: body) else { return XCTFail("no message") }
        XCTAssertEqual(parsed.media, .voice(seconds: nil))
        XCTAssertEqual(parsed.senderName, "Sanne")
    }

    func testTheWebhookRequestIsReadWhole() {
        let raw = "POST /whatsapp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\nX-Hub-Signature-256: sha256=ab\r\n\r\n"
        XCTAssertEqual(WAHTTPRequest.parse(Data((raw + "ab").utf8)), .incomplete)
        guard case .done(let request) = WAHTTPRequest.parse(Data((raw + "abcd").utf8)) else { return XCTFail("not parsed") }
        XCTAssertEqual(request.path, "/whatsapp")
        XCTAssertEqual(request.headers["x-hub-signature-256"], "sha256=ab")
        XCTAssertEqual(request.body, Data("abcd".utf8))
    }

    // MARK: Recipients and text

    private let chats: [(jid: String, name: String)] = [
        ("31611111111@s.whatsapp.net", "Lisa de Vries"),
        ("31622222222@s.whatsapp.net", "Jan Bakker"),
        ("31633333333@s.whatsapp.net", "Jan Jansen"),
        ("120363000000000001@g.us", "Familie")
    ]

    func testRecipientByNameNumberOrId() {
        XCTAssertEqual(WhatsAppRecipients.match("Lisa", in: chats)?.jid, "31611111111@s.whatsapp.net")
        XCTAssertEqual(WhatsAppRecipients.match("lisa de vries", in: chats)?.jid, "31611111111@s.whatsapp.net")
        XCTAssertEqual(WhatsAppRecipients.match("familie", in: chats)?.jid, "120363000000000001@g.us")
        XCTAssertEqual(WhatsAppRecipients.match("06-11111111", in: chats)?.jid, "31611111111@s.whatsapp.net")
        XCTAssertEqual(WhatsAppRecipients.match("31622222222@c.us", in: chats)?.name, "Jan Bakker")
        XCTAssertNil(WhatsAppRecipients.match("Jan", in: chats), "two Jans: ask which one")
        XCTAssertEqual(WhatsAppRecipients.match("Bakker", in: chats)?.name, "Jan Bakker")
        XCTAssertNil(WhatsAppRecipients.match("0698765432", in: chats), "a number that is not a chat is never sent to")
        XCTAssertNil(WhatsAppRecipients.match("Pieter", in: chats))
    }

    func testMessagesAsText() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let messages = [
            message("2", chat: "c", text: "Top, tot dan", at: 120, fromMe: true, name: ""),
            message("1", chat: "c", text: "Ben om 8 uur bij je", at: 0)
        ]
        let text = WhatsAppRecipients.lines(messages, chatName: "Lisa", calendar: calendar)
        XCTAssertEqual(text, "2027-01-15 08:00 Lisa: Ben om 8 uur bij je\n2027-01-15 08:02 Me: Top, tot dan")
        var voice = message("3", chat: "c", text: "")
        voice.media = .voice(seconds: 12)
        XCTAssertTrue(WhatsAppRecipients.lines([voice], chatName: "Lisa", calendar: calendar).hasSuffix("Lisa: [voice message]"))
        // Every file is named as every app's (`ChatMedia.placeholder`); what is no file keeps WhatsApp's own word.
        XCTAssertEqual(WhatsAppRecipients.label(.document(name: "plan.pdf")), ChatMedia(kind: .file, name: "plan.pdf").placeholder)
        XCTAssertEqual(WhatsAppRecipients.label(.audio(seconds: nil)), "[audio]")
        XCTAssertEqual(WhatsAppRecipients.label(.location), "[location]")
        XCTAssertNil(WhatsAppRecipients.label(.none))
        XCTAssertEqual(WAMedia.voice(seconds: 3).chatMedia(path: "/x.ogg"), ChatMedia(kind: .voice, path: "/x.ogg", seconds: 3))
        XCTAssertNil(WAMedia.contact.chatMedia())
    }

    /// A GIF WhatsApp loops is a GIF in its bubble (it plays by itself), not a video to click, from every gateway.
    func testAGatewayGIFIsAGIF() {
        XCTAssertEqual(WAWebhook.gowaMedia(["video": ["gif_playback": true]]), .gif)
        XCTAssertEqual(WAWebhook.gowaMedia(["video": ["url": "x"]]), .video)
        XCTAssertEqual(WAWebhook.openwaMedia("video", gif: true), .gif)
        XCTAssertEqual(WAWebhook.openwaMedia("video"), .video)
        XCTAssertEqual(WAMedia.gif.chatMedia(path: "/x.mp4"), ChatMedia(kind: .gif, path: "/x.mp4"))
        XCTAssertEqual(WhatsAppRecipients.label(.gif), "[GIF]")
    }

    func testAChatReadsTheGatewayHistoryTogetherWithWhatCameInLive() {
        let old = message("1", chat: "c", text: "Kun je de taak oppakken?", at: 0)
        let stored = message("2", chat: "c", text: "Bedankt!", at: 60, fromMe: true, name: "")
        var live = message("3", chat: "c", text: "Is Guard productie al klaar?", at: 30 * 86_400)
        live.reactions = [WAReaction(emoji: "👍", sender: "me", fromMe: true)]
        var keptStored = stored
        keptStored.receipt = .read
        let chat = WAInbox.newest([stored, old], [keptStored, live], limit: 20)
        XCTAssertEqual(chat.map(\.id), ["1", "2", "3"], "the live message the gateway's history lacks is the newest")
        XCTAssertEqual(chat[1].receipt, .read, "the kept copy, with its ticks, wins")
        XCTAssertEqual(WAInbox.newest([stored, old], [live], limit: 2).map(\.id), ["2", "3"])
    }

    func testGOWADownloadIsFetchedFromTheGatewayItself() {
        let answer = #"{"code":"SUCCESS","results":{"filename":"offerte.pdf","file_path":"statics/media/31612345678/2026-10-20/offerte.pdf","file_url":"http://localhost:3000/statics/media/31612345678/2026-10-20/offerte.pdf"}}"#
        let saved = WAGOWA.download(Data(answer.utf8))
        XCTAssertEqual(saved?.path, "/statics/media/31612345678/2026-10-20/offerte.pdf")
        XCTAssertEqual(saved?.name, "offerte.pdf")
        // Without a link, only a path under /statics counts.
        let pathOnly = #"{"results":{"file_path":"statics/media/a b.pdf"}}"#
        XCTAssertEqual(WAGOWA.download(Data(pathOnly.utf8))?.path, "/statics/media/a%20b.pdf")
        XCTAssertNil(WAGOWA.download(Data(#"{"results":{"file_path":"/etc/passwd"}}"#.utf8)))
    }

    func testOpenedFilesGetASafeName() {
        XCTAssertEqual(WAMedia.document(name: "Guard-meting (1).pdf").safeFileName(given: nil, mimeType: nil),
                       "Guard-meting (1).pdf")
        XCTAssertEqual(WAMedia.document(name: "../../evil/x.pdf").safeFileName(given: nil, mimeType: nil), "-..-evil-x.pdf")
        XCTAssertEqual(WAMedia.image.safeFileName(given: nil, mimeType: "image/jpeg"), "photo.jpeg")
        XCTAssertTrue(WAMedia.document(name: nil).isOpenable)
        XCTAssertFalse(WAMedia.location.isOpenable)
    }

    /// A message only Nook's archive still holds is fetched by the kind of file the archive kept for it: every kind a
    /// chat shows can be fetched again, a document with its own name.
    func testArchivedFileKindsCanBeFetchedAgain() {
        XCTAssertEqual(WAMedia(ChatMedia(kind: .photo)), .image)
        XCTAssertEqual(WAMedia(ChatMedia(kind: .video)), .video)
        XCTAssertEqual(WAMedia(ChatMedia(kind: .gif)), .gif)
        XCTAssertEqual(WAMedia(ChatMedia(kind: .voice, seconds: 12.6)), .voice(seconds: 12))
        XCTAssertEqual(WAMedia(ChatMedia(kind: .file, name: "plan.pdf")), .document(name: "plan.pdf"))
        for kind in [ChatMedia.Kind.photo, .video, .gif, .sticker, .audio, .voice, .file] {
            XCTAssertTrue(WAMedia(ChatMedia(kind: kind)).isOpenable, "\(kind)")
        }
    }

    func testReceiptsMoveYourTicksForwardOnly() {
        var inbox = WAInbox()
        let filters = WAFilters()
        let chat = "31600000001@s.whatsapp.net"
        inbox.add(message("in", chat: chat), filters: filters)
        inbox.add(message("out", chat: chat, at: 5, fromMe: true), filters: filters)
        func ticks(_ id: String) -> WAReceipt? { inbox.conversations[chat]?.messages.first { $0.id == id }?.receipt }
        // A message you just sent is on the server: one tick. Theirs have none.
        XCTAssertEqual(ticks("out"), .sent)
        XCTAssertNil(ticks("in"))

        XCTAssertEqual(inbox.applyReceipt(.delivered, ids: ["out"], chat: "31600000001@c.us"), chat)
        XCTAssertEqual(ticks("out"), .delivered)
        XCTAssertEqual(inbox.applyReceipt(.read, ids: ["out"], chat: chat), chat)
        XCTAssertEqual(ticks("out"), .read)
        // A late "delivered" never takes the blue ticks back, and a receipt for their message changes nothing.
        XCTAssertNil(inbox.applyReceipt(.delivered, ids: ["out"], chat: chat))
        XCTAssertEqual(ticks("out"), .read)
        XCTAssertNil(inbox.applyReceipt(.read, ids: ["in"], chat: chat))
        XCTAssertNil(ticks("in"))
        // A chat named another way (no chat at all) is still found by the message's id.
        inbox.add(message("out2", chat: chat, at: 6, fromMe: true), filters: filters)
        XCTAssertEqual(inbox.applyReceipt(.delivered, ids: ["out2"], chat: ""), chat)

        // A receipt that beats its own message is kept for it.
        XCTAssertNil(inbox.applyReceipt(.delivered, ids: ["early"], chat: chat))
        inbox.add(message("early", chat: chat, at: 7, fromMe: true), filters: filters)
        XCTAssertEqual(ticks("early"), .delivered)
        // History without a status shows no ticks.
        inbox.add(message("old", chat: chat, at: 1, fromMe: true), filters: filters, history: true)
        XCTAssertNil(ticks("old"))
    }

    func testHistoryCatchesUpOnTicksMissedWhileTheWebhookWasDown() {
        var inbox = WAInbox()
        let chat = "31600000001@s.whatsapp.net"
        inbox.add(message("out", chat: chat, fromMe: true), filters: WAFilters())
        var again = message("out", chat: chat, fromMe: true)
        again.receipt = .read
        inbox.add(again, filters: WAFilters(), history: true)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.receipt, .read)
        XCTAssertEqual(inbox.receiptLedger.entries["out"]?.receipt, .read, "kept across a restart too")
        // History that says less never takes ticks back.
        again.receipt = .sent
        inbox.add(again, filters: WAFilters(), history: true)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.receipt, .read)
    }

    func testAReceiptFindsItsMessageUnderThePersonsOtherID() {
        var inbox = WAInbox()
        let number = "31600000001@s.whatsapp.net"
        let lid = "123456789012345@lid"
        inbox.add(message("out", chat: number, fromMe: true), filters: WAFilters())
        inbox.add(message("in", chat: lid, at: 1), filters: WAFilters())
        // The gateway names the person by their @lid, while your message is in the chat under their number.
        XCTAssertEqual(inbox.applyReceipt(.read, ids: ["out"], chat: lid), number)
        XCTAssertEqual(inbox.conversations[number]?.messages.first?.receipt, .read)
    }

    func testAGroupsTicksWaitForEveryMember() {
        var inbox = WAInbox()
        let group = "1203630@g.us"
        inbox.add(message("out", chat: group, at: 5, fromMe: true, name: ""), filters: WAFilters())
        inbox.add(message("in", chat: group, from: "31600000002@s.whatsapp.net", at: 6, name: "Jan"), filters: WAFilters())
        func sent() -> WAMessage? { inbox.conversations[group]?.messages.first { $0.id == "out" } }

        // Anna read it: she is listed, but the group's ticks wait while the members are not known.
        XCTAssertEqual(inbox.applyMemberReceipt(.read, ids: ["out"], chat: group, member: "31600000001@s.whatsapp.net"), group)
        XCTAssertEqual(sent()?.receipt, .sent)
        XCTAssertEqual(sent()?.readers.values.map(\.receipt), [.read])
        XCTAssertNil(inbox.applyMemberReceipt(.read, ids: ["in"], chat: group, member: "31600000001@s.whatsapp.net"),
                     "their message has no ticks")

        let anna = WAMember(ids: ["31600000001@s.whatsapp.net", "123@lid"], name: "Anna")
        let jan = WAMember(ids: ["31600000002@s.whatsapp.net"], name: "")
        XCTAssertTrue(inbox.setMembers([anna, jan], chat: group))
        XCTAssertEqual(sent()?.receipt, .sent, "Jan has not got it yet")
        XCTAssertEqual(inbox.applyMemberReceipt(.delivered, ids: ["out"], chat: group, member: "31600000002@c.us"), group)
        XCTAssertEqual(sent()?.receipt, .delivered, "everyone has it: two grey ticks")
        inbox.applyMemberReceipt(.read, ids: ["out"], chat: group, member: "31600000002@s.whatsapp.net")
        XCTAssertEqual(sent()?.receipt, .read, "everyone read it: two blue ticks")
        XCTAssertEqual(sent()?.readers.count, 2, "one person under two ways of writing their id stays one")

        let conversation = inbox.conversations[group]!
        XCTAssertEqual(conversation.memberName("123@lid"), "Anna")
        XCTAssertEqual(conversation.memberName("31600000002@s.whatsapp.net"), "Jan", "the name they wrote under")
        XCTAssertEqual(conversation.memberNames, ["Anna", "Jan"])
    }

    /// The member index gives the same names as matching every id one by one, which it replaced for speed.
    func testMemberIndexNamesLikeMatchingEveryId() {
        func written(_ sender: String, _ name: String, fromMe: Bool = false) -> WAMessage {
            WAMessage(id: UUID().uuidString, chat: "1@g.us", sender: sender, senderName: name, text: "hi",
                      media: .none, date: Date(), fromMe: fromMe)
        }
        var conversation = WAConversation(id: "1@g.us", name: "Groep", isGroup: true, lastActivity: Date())
        conversation.members = [
            WAMember(ids: ["31600000001@s.whatsapp.net", "123@lid"], name: "Anna"),
            WAMember(ids: ["31600000002@s.whatsapp.net"], name: ""),
            // Matches Jan's number too, but comes second: Jan's own (empty) entry wins and his written name is used.
            WAMember(ids: ["31600000002@c.us"], name: "Not Jan"),
            WAMember(ids: ["@me:nook.local"], name: ""),
            WAMember(ids: ["31600000004:12@s.whatsapp.net"], name: ""),
        ]
        conversation.messages = [
            written("31600000002@s.whatsapp.net", "Jan old"),
            written("31600000002@c.us", "Jan"),
            written("@me:nook.local", "Bee"),
            written("31600000004@s.whatsapp.net", ""),
            written("31600000005@s.whatsapp.net", "Mine", fromMe: true),
        ]
        // The rules as they were: the first member that matches, else the newest name written under the id, else the number.
        func expected(_ id: String) -> String {
            if let member = conversation.members?.first(where: { $0.matches(id) }), !member.name.isEmpty { return member.name }
            if let message = conversation.messages.last(where: {
                !$0.fromMe && WAJID.sameReactor($0.sender, id) && !$0.senderName.isEmpty
            }) { return message.senderName }
            return WAJID.displayNumber(id)
        }
        let ids = ["123@lid", "31600000001@c.us", "31600000002@s.whatsapp.net", "31600000002", "@me:nook.local",
                   "31600000004@s.whatsapp.net", "31600000005@s.whatsapp.net", "999@lid", ""]
        var index = WAMemberIndex(conversation)
        for id in ids {
            XCTAssertEqual(index.name(id), expected(id), id)
        }
        XCTAssertEqual(conversation.memberNames, conversation.members!.map { $0.name.isEmpty ? expected($0.ids[0]) : $0.name })
        XCTAssertEqual(conversation.memberName("31600000002@s.whatsapp.net"), "Jan", "the newest name they wrote under")
    }

    func testGatewaysListAGroupsMembers() {
        let gowa = Data(#"{"code":"SUCCESS","results":{"JID":"1203630@g.us","Name":"Club","Participants":[{"JID":"123@lid","PhoneNumber":"31600000001@s.whatsapp.net","DisplayName":"Anna"},{"JID":"31699999999@s.whatsapp.net","DisplayName":""}]}}"#.utf8)
        let members = WAGOWA.members(gowa)
        XCTAssertEqual(members.map(\.name), ["Anna", ""])
        XCTAssertTrue(members[0].matches("31600000001@c.us"))
        XCTAssertEqual(WAMembers.others(members, me: "31699999999@s.whatsapp.net").map(\.name), ["Anna"], "you are left out")
        let openwa = WAMembers.list([["id": ["_serialized": "31600000001@c.us"], "isAdmin": true], "31600000002@c.us"])
        XCTAssertEqual(openwa.map(\.ids), [["31600000001@c.us"], ["31600000002@c.us"]])
        let listed = WAMembers.list(["items": [["id": "@me", "isSelf": true], ["id": "@jan", "fullName": "Jan"]]])
        XCTAssertEqual(listed.map(\.name), ["Jan"])
    }

    func testGatewayReceipts() {
        let gowa = Data(#"{"event":"message.ack","device_id":"31699999999@s.whatsapp.net","payload":{"ids":["A1","A2"],"chat_id":"31600000001@s.whatsapp.net","from":"31600000001@s.whatsapp.net","receipt_type":"read"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: gowa),
                       .receipt(ids: ["A1", "A2"], chat: "31600000001@s.whatsapp.net", status: .read))
        // Your own phone reading their messages moves no ticks: the chat is read, in a group too.
        let own = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"31600000001@s.whatsapp.net","receipt_type":"read-self"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: own), .readElsewhere(chat: "31600000001@s.whatsapp.net"))
        let ownGroup = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"1203630@g.us","receipt_type":"read-self"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: ownGroup), .readElsewhere(chat: "1203630@g.us"))
        // With your read receipts on, your own read on another device (WhatsApp on this Mac) is a `read` from yourself.
        let ownRead = Data(#"{"event":"message.ack","device_id":"31699999999@s.whatsapp.net","payload":{"ids":["A1"],"chat_id":"31600000001@s.whatsapp.net","from":"31699999999@s.whatsapp.net","receipt_type":"read"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: ownRead), .readElsewhere(chat: "31600000001@s.whatsapp.net"))
        let ownGroupRead = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"1203630@g.us","from":"31699999999@s.whatsapp.net","receipt_type":"read"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: ownGroupRead, me: "31699999999:3@s.whatsapp.net"), .readElsewhere(chat: "1203630@g.us"))
        // A group's receipt without a member says nothing; one with a member moves that member only.
        let group = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"1203630@g.us","receipt_type":"delivered"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: group), .ignored)
        let member = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"1203630@g.us","from":"31600000001@s.whatsapp.net in 1203630@g.us","receipt_type":"read"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: member),
                       .memberReceipt(ids: ["A1"], chat: "1203630@g.us", member: "31600000001@s.whatsapp.net", status: .read))
        let sender = Data(#"{"event":"message.ack","payload":{"ids":["A1"],"chat_id":"1203630@g.us","sender_id":"123@lid","receipt_type":"delivered"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: sender),
                       .memberReceipt(ids: ["A1"], chat: "1203630@g.us", member: "123@lid", status: .delivered))

        let openwa = Data(#"{"event":"message.ack","sessionId":"s","data":{"id":"uuid-1","messageId":"B1","status":"delivered","ack":2,"chatId":"31600000001@c.us"}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: openwa),
                       .receipt(ids: ["B1"], chat: "31600000001@c.us", status: .delivered))
        let failed = Data(#"{"event":"message.failed","data":{"messageId":"B2","status":"failed","ack":-1}}"#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: failed), .receipt(ids: ["B2"], chat: "", status: .failed))

        XCTAssertEqual(WAReceipt.read.advanced(to: .delivered), .read)
        XCTAssertEqual(WAReceipt.read.advanced(to: .failed), .failed)
        XCTAssertNil(WAReceipt(status: "retry"))
    }

    /// An answer to a message carries what it answers, from the webhook and from the history of every gateway.
    func testRepliesKnowWhatTheyAnswer() {
        let gowa = Data(#"""
        {"event":"message","payload":{"id":"R1","chat_id":"316@s.whatsapp.net","from":"316@s.whatsapp.net","timestamp":"2026-10-20T09:00:00Z","body":"Ja!","replied_to_id":"Q1","quoted_body":"Eten om zes?"}}
        """#.utf8)
        guard case .message(let reply)? = WAWebhook.parse(kind: .gowa, body: gowa) else { return XCTFail("no message") }
        XCTAssertEqual(reply.replyTo, "Q1")
        XCTAssertEqual(reply.quotedText, "Eten om zes?")

        let openwa = Data(#"""
        {"event":"message.received","data":{"id":"R2","chatId":"316@c.us","from":"316@c.us","body":"Ja","type":"text","timestamp":1800000000,"quotedMessage":{"id":"Q2","body":"Kom je?"}}}
        """#.utf8)
        guard case .message(let other)? = WAWebhook.parse(kind: .openwa, body: openwa) else { return XCTFail("no message") }
        XCTAssertEqual(other.replyTo, "Q2")
        XCTAssertEqual(other.quotedText, "Kom je?")

        let history = WAGOWA.messages(Data(#"""
        {"results":{"data":[{"id":"R3","chat_jid":"316@s.whatsapp.net","sender_jid":"316@s.whatsapp.net","content":"Top","timestamp":"2026-10-20T09:00:00Z","context_metadata":"{\"replied_to_id\":\"Q3\"}","reactions":[{"emoji":"👍","sender_jid":"317@s.whatsapp.net","is_from_me":true}]}]}}
        """#.utf8), me: nil)
        XCTAssertEqual(history.first?.replyTo, "Q3")
        XCTAssertEqual(history.first?.reactions, [WAReaction(emoji: "👍", sender: "317@s.whatsapp.net", fromMe: true)])
    }

    /// One emoji per person: a new one replaces theirs, an empty one takes it back, and history brings them up to date.
    func testReactionsReplaceTakeBackAndRefresh() {
        let chat = "31600000001@s.whatsapp.net"
        let gowa = Data(#"""
        {"event":"message.reaction","payload":{"id":"X","chat_id":"31600000001@s.whatsapp.net","from":"31600000001@s.whatsapp.net","is_from_me":false,"reaction":"😂","reacted_message_id":"1"}}
        """#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .gowa, body: gowa),
                       .reaction(chat: chat, message: "1", emoji: "😂", sender: chat, fromMe: false))
        let openwa = Data(#"""
        {"event":"message.reaction","data":{"messageId":"1","chatId":"31600000001@c.us","reaction":"","senderId":"31600000001@c.us"}}
        """#.utf8)
        XCTAssertEqual(WAWebhook.parse(kind: .openwa, body: openwa, me: "31699999999@s.whatsapp.net"),
                       .reaction(chat: "31600000001@c.us", message: "1", emoji: "", sender: "31600000001@c.us", fromMe: false))

        var inbox = WAInbox()
        inbox.add(message("1", chat: chat), filters: WAFilters())
        XCTAssertEqual(inbox.applyReaction("😂", message: "1", chat: chat, sender: chat, fromMe: false), chat)
        XCTAssertEqual(inbox.applyReaction("👍", message: "1", chat: chat, sender: "", fromMe: true), chat)
        // Their new emoji replaces their old one; yours stays.
        inbox.applyReaction("❤️", message: "1", chat: "31600000001@c.us", sender: "31600000001@c.us", fromMe: false)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.reactions.map(\.emoji), ["👍", "❤️"])
        // An empty emoji takes yours back.
        inbox.applyReaction("", message: "1", chat: chat, sender: "", fromMe: true)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.reactions.map(\.emoji), ["❤️"])
        XCTAssertNil(inbox.applyReaction("👍", message: "unknown", chat: chat, sender: chat, fromMe: false))

        // The same message from history again: still one message, with the reactions and the answer it carries now.
        var again = message("1", chat: chat)
        again.reactions = [WAReaction(emoji: "🙏", sender: chat)]
        again.replyTo = "0"
        XCTAssertEqual(inbox.add(again, filters: WAFilters(), history: true), .duplicate)
        XCTAssertEqual(inbox.conversations[chat]?.messages.count, 1)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.reactions.map(\.emoji), ["🙏"])
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.replyTo, "0")
    }

    /// Your emoji sent from Nook stays when a later history shows only other people's: the gateway never stored it.
    func testHistoryWithoutYourReactionKeepsIt() {
        let chat = "120363000000000001@g.us"
        var inbox = WAInbox()
        inbox.add(message("1", chat: chat), filters: WAFilters())
        inbox.applyReaction("❤️", message: "1", chat: chat, sender: "31699999999@s.whatsapp.net", fromMe: true)

        var again = message("1", chat: chat)
        again.reactions = [WAReaction(emoji: "❤️", sender: "31600000002@s.whatsapp.net")]
        XCTAssertEqual(inbox.add(again, filters: WAFilters(), history: true), .duplicate)
        let reactions = inbox.conversations[chat]?.messages.first?.reactions ?? []
        XCTAssertEqual(reactions.map(\.emoji), ["❤️", "❤️"])
        XCTAssertEqual(reactions.filter(\.fromMe).count, 1)

        // A history that does name your emoji (sent from the phone, changed since) has the last word on it.
        again.reactions = [WAReaction(emoji: "❤️", sender: "31600000002@s.whatsapp.net"),
                           WAReaction(emoji: "😂", sender: "31699999999@s.whatsapp.net", fromMe: true)]
        inbox.add(again, filters: WAFilters(), history: true)
        XCTAssertEqual(inbox.conversations[chat]?.messages.first?.reactions.filter(\.fromMe).map(\.emoji), ["😂"])
    }

    /// Their emoji on your message is the chat's line until something newer comes; yours, or one on theirs, is not.
    func testTheirReactionOnYourMessageIsTheChatsLine() {
        let chat = "31600000001@s.whatsapp.net"
        var inbox = WAInbox()
        inbox.add(message("1", chat: chat, text: "Ja lijkt me sluw", fromMe: true), filters: WAFilters())
        inbox.add(message("2", chat: chat, at: 1), filters: WAFilters())
        let reacted = Date(timeIntervalSince1970: 1_800_000_010)
        inbox.applyReaction("👍", message: "2", chat: chat, sender: "", fromMe: true, now: reacted)
        inbox.applyReaction("😂", message: "2", chat: chat, sender: chat, fromMe: false, now: reacted)
        XCTAssertNil(inbox.conversations[chat]?.newestReaction, "only an emoji on your own message")

        inbox.applyReaction("👍", message: "1", chat: chat, sender: chat, fromMe: false, now: reacted)
        let note = try! XCTUnwrap(inbox.conversations[chat]?.newestReaction)
        XCTAssertEqual(note.emoji, "👍")
        XCTAssertEqual(note.person, chat)
        XCTAssertEqual(note.text, "Ja lijkt me sluw")

        inbox.applyReaction("", message: "1", chat: chat, sender: chat, fromMe: false, now: reacted)
        XCTAssertNil(inbox.conversations[chat]?.reaction, "taken back")

        inbox.applyReaction("👍", message: "1", chat: chat, sender: chat, fromMe: false, now: reacted)
        inbox.add(message("3", chat: chat, at: 20), filters: WAFilters())
        XCTAssertNil(inbox.conversations[chat]?.newestReaction, "a newer message is the line again")
    }

    // MARK: More than one account

    func testChatKeyLeavesTheFirstAccountsJIDAlone() {
        let jid = "31612345678@s.whatsapp.net"
        XCTAssertEqual(WAChatKey.make(jid, account: ""), jid, "what Nook kept of the first account still holds")
        XCTAssertEqual(WAChatKey.split(jid).account, "")
        XCTAssertEqual(WAChatKey.split(jid).jid, jid)
    }

    func testChatKeyTellsTheSameChatInTwoAccountsApart() {
        let jid = "120363000000000000@g.us"
        let key = WAChatKey.make(jid, account: "nook-ab12cd")
        XCTAssertNotEqual(key, WAChatKey.make(jid, account: ""))
        XCTAssertEqual(WAChatKey.split(key).account, "nook-ab12cd")
        XCTAssertEqual(WAChatKey.split(key).jid, jid)
    }

    func testNewAccountIDIsFreshAndSafeForTheGateway() {
        let taken: Set<String> = ["nook", "nook-aaaaaa"]
        let id = WAAccount.newID(taken: taken)
        XCTAssertFalse(taken.contains(id))
        XCTAssertTrue(id.hasPrefix("nook-"))
        XCTAssertFalse(id.contains(WAChatKey.separator))
        XCTAssertEqual(WAAccount.cleanName("  Zakelijk  "), "Zakelijk")
        XCTAssertEqual(WAAccount.cleanName(String(repeating: "x", count: 80)).count, 40)
    }

    func testGOWADeviceOfEachAccount() {
        let data = Data("""
        {"code":"SUCCESS","results":[
          {"id":"nook","state":"logged_in","jid":"31600000001@s.whatsapp.net"},
          {"id":"nook-biz123","state":"logged_in","jid":"31600000002@s.whatsapp.net"},
          {"id":"nook-new456","state":"disconnected"}
        ]}
        """.utf8)
        // The first account leaves the others' devices alone, also when one of them was linked first.
        XCTAssertEqual(WAGOWA.device(data, excluding: ["nook-biz123", "nook-new456"])?.id, "nook")
        XCTAssertEqual(WAGOWA.device(data, id: "nook-biz123")?.status.me, "31600000002@s.whatsapp.net")
        XCTAssertEqual(WAGOWA.device(data, id: "nook-new456")?.status.link, .needsQR)
        XCTAssertNil(WAGOWA.device(data, id: "nook-gone00"), "an account's device that is missing is made, not borrowed")
        XCTAssertNil(WAGOWA.device(data, excluding: ["nook", "nook-biz123", "nook-new456"]))
    }

    /// After a restart GOWA lists a device it kept the session of as disconnected with its JID: Nook wakes it instead of
    /// waiting for you to log in again. A device without a JID has no session, and a QR code is the only way.
    func testGOWADeviceWithAKeptSessionIsWokenAfterARestart() throws {
        let data = Data("""
        {"code":"SUCCESS","results":[
          {"id":"nook","state":"disconnected","jid":"31600000001@s.whatsapp.net"},
          {"id":"nook-biz123","state":"logged_in","jid":"31600000002@s.whatsapp.net"},
          {"id":"nook-new456","state":"disconnected"},
          {"id":"nook-dial78","state":"connected","jid":"31600000003@s.whatsapp.net"}
        ]}
        """.utf8)
        let kept = try XCTUnwrap(WAGOWA.device(data, id: "nook"))
        XCTAssertTrue(kept.asleep)
        XCTAssertEqual(kept.status.link, .connecting, "a kept session shows as connecting, not as a QR code to scan")
        XCTAssertFalse(try XCTUnwrap(WAGOWA.device(data, id: "nook-biz123")).asleep)
        XCTAssertFalse(try XCTUnwrap(WAGOWA.device(data, id: "nook-new456")).asleep, "no session: nothing to wake")
        XCTAssertFalse(try XCTUnwrap(WAGOWA.device(data, id: "nook-dial78")).asleep, "already dialing: left alone")

        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(WAGOWA.wakesNow(asleepSince: start, lastWake: .distantPast, now: start),
                       "GOWA's own dial at its start gets its chance first")
        XCTAssertTrue(WAGOWA.wakesNow(asleepSince: start, lastWake: .distantPast, now: start + 10))
        XCTAssertFalse(WAGOWA.wakesNow(asleepSince: start, lastWake: start + 10, now: start + 20), "once every 30 s at most")
        XCTAssertTrue(WAGOWA.wakesNow(asleepSince: start, lastWake: start + 10, now: start + 41))

        XCTAssertTrue(WAGOWA.sessionGone(Data(#"{"code":"INTERNAL_SERVER_ERROR","message":"device nook is not logged in (session deleted)"}"#.utf8)))
        XCTAssertFalse(WAGOWA.sessionGone(Data(#"{"code":"INTERNAL_SERVER_ERROR","message":"dial tcp: lookup web.whatsapp.com: no such host"}"#.utf8)),
                       "no network yet: tried again, no QR code")
    }

    func testOldGOWAFilesGoAndRecentOnesStay() throws {
        let fm = FileManager.default
        let statics = fm.temporaryDirectory.appendingPathComponent("gowa-statics-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: statics) }
        let old = statics.appendingPathComponent("media/31612345678/2026-10-20/offerte.pdf")
        let recent = statics.appendingPathComponent("media/31612345678/2026-11-11/foto.jpg")
        let sending = statics.appendingPathComponent("senditems/upload.jpg")
        for file in [old, recent, sending] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        let now = Date()
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: old.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: sending.path)

        XCTAssertEqual(WAGOWA.pruneStatics(statics, olderThan: 86_400, now: now), 2)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertFalse(fm.fileExists(atPath: old.deletingLastPathComponent().path), "the emptied date folder goes too")
        XCTAssertFalse(fm.fileExists(atPath: sending.path))
        XCTAssertTrue(fm.fileExists(atPath: recent.path))
    }

    /// The webhook asks the gateway by name for what the parser reads: a message edited or deleted for everyone comes in
    /// live, also from a GOWA or OpenWA version that only sends those when asked; an older one gets what it always had.
    func testTheWebhookAsksForEditsAndDeletions() {
        let gowa = Set(WAGOWA.webhookEvents.split(separator: ",").map(String.init))
        XCTAssertTrue(gowa.isSuperset(of: ["message.edited", "message.revoked", "message.deleted", "group.participants"]))
        XCTAssertTrue(gowa.isSuperset(of: WAGOWA.webhookEventsBefore.split(separator: ",").map(String.init)),
                      "nothing that was asked before is left out")
        XCTAssertTrue(Set(WAOpenWA.webhookEvents).isSuperset(of: ["message.edited", "message.revoked", "message.failed"]))
        XCTAssertTrue(Set(WAOpenWA.webhookEvents).isSuperset(of: WAOpenWA.webhookEventsBefore))
    }
}
