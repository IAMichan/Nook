import XCTest

/// What every chat app promises in the Chats tab (`ChatContract.swift`): an action goes only where the chat's abilities
/// say it can, with the same checks for every app, logged under one name; a failing read waits longer each time; and
/// each app's own sign-in loss is told apart from a passing refusal.
final class ChatContractTests: XCTestCase {
    private let everything = ChatAbilities(send: true, sends: ChatOutgoing.Kind.everything, reply: true, react: true, edit: true,
                                           delete: true, markRead: true, markUnread: true, pin: true, mute: true, archive: true,
                                           deleteChat: true, vote: true)

    func testAnActionGoesOnlyWhereTheAbilitiesSaySo() {
        let actions: [ChatAction] = [.send, .sendItem(.photo), .react, .edit, .delete, .markRead, .markUnread, .pin, .mute, .archive,
                                     .deleteChat, .vote]
        for action in actions {
            XCTAssertTrue(everything.allows(action), "\(action)")
            XCTAssertEqual(action.refusal(ChatAbilities(), text: "hi"), .unsupported, "a chat Nook only reads takes nothing: \(action)")
        }
        let textOnly = ChatAbilities(send: true)
        XCTAssertNil(ChatAction.send.refusal(textOnly, text: "hi"))
        XCTAssertEqual(ChatAction.sendItem(.photo).refusal(textOnly), .unsupported, "a chat that takes text only takes no photo")
        let noPolls = ChatAbilities(send: true, sends: ChatOutgoing.Kind.everything.subtracting([.poll]))
        XCTAssertNil(ChatAction.sendItem(.file).refusal(noPolls))
        XCTAssertEqual(ChatAction.sendItem(.poll).refusal(noPolls), .unsupported)
        XCTAssertEqual(ChatAction.sendItem(.photo).refusal(ChatAbilities(sends: [.photo])), .unsupported,
                       "nothing goes to a chat that takes no text either")
    }

    func testTextAndOwnershipAreCheckedTheSameForEveryApp() {
        XCTAssertEqual(ChatAction.send.refusal(everything, text: "  \n "), .empty)
        XCTAssertEqual(ChatAction.send.refusal(everything), .empty)
        XCTAssertEqual(ChatAction.edit.refusal(everything, text: "", fromMe: true), .empty)
        XCTAssertEqual(ChatAction.edit.refusal(everything, text: "fixed", fromMe: false), .notMine)
        XCTAssertEqual(ChatAction.delete.refusal(everything, fromMe: false), .notMine)
        XCTAssertNil(ChatAction.edit.refusal(everything, text: "fixed", fromMe: true))
        XCTAssertNil(ChatAction.delete.refusal(everything, fromMe: true))
        XCTAssertNil(ChatAction.react.refusal(everything, fromMe: false), "anyone's message takes your emoji")
        XCTAssertNil(ChatAction.vote.refusal(everything, fromMe: false), "anyone's poll takes your vote")
    }

    func testEveryAppLogsAnActionUnderOneName() {
        XCTAssertEqual(ChatAction.send.auditTool, "chat_send")
        XCTAssertEqual(ChatAction.sendItem(.voice).auditTool, "chat_send")
        XCTAssertEqual(ChatAction.react.auditTool, "chat_react")
        XCTAssertEqual(ChatAction.markRead.auditTool, "chat_mark_read")
        XCTAssertEqual(ChatAction.markUnread.auditTool, "chat_mark_unread")
        XCTAssertEqual(ChatAction.vote.auditTool, "chat_vote")
    }

    func testTheRefusalsAreTranslatedKeys() {
        XCTAssertEqual(ChatAction.Refusal.unsupported.rawValue, "chat.compose.unsupported")
        XCTAssertEqual(ChatAction.Refusal.empty.rawValue, "whatsapp.reply.empty")
        XCTAssertEqual(ChatAction.Refusal.notMine.rawValue, "chat.action.notMine")
    }

    func testOnlyTelegramDeletesForYouInTheAppItself() {
        XCTAssertFalse(ChatAbilities().deleteForMe, "elsewhere \"delete for me\" hides the message in Nook only")
        XCTAssertTrue(ChatAbilities(deleteForMe: true).deleteForMe)
    }

    func testEveryLinkedAccountStandsByOneRule() {
        XCTAssertEqual(ChatAccountHealth.of(collecting: true, shown: true, problem: nil, signedOut: false), .working)
        XCTAssertEqual(ChatAccountHealth.of(collecting: false, shown: true, problem: nil, signedOut: false), .off)
        XCTAssertEqual(ChatAccountHealth.of(collecting: true, shown: false, problem: nil, signedOut: false), .off)
        XCTAssertEqual(ChatAccountHealth.of(collecting: true, shown: true, problem: "HTTP 503", signedOut: false), .failing("HTTP 503"))
        XCTAssertEqual(ChatAccountHealth.of(collecting: false, shown: true, problem: "Sign in again", signedOut: true),
                       .signedOut("Sign in again"), "a problem shows also while the app is off")
        XCTAssertEqual(ChatAccountHealth.working.detail(working: "Reads", off: "Off"), "Reads")
        XCTAssertEqual(ChatAccountHealth.off.detail(working: "Reads", off: "Off"), "Off")
        XCTAssertEqual(ChatAccountHealth.failing("busy").detail(working: "Reads", off: "Off"), "busy")
        XCTAssertTrue(ChatAccountHealth.signedOut("x").isProblem)
        XCTAssertFalse(ChatAccountHealth.off.isProblem)
    }

    func testAFailingReadWaitsLongerEachTimeUpToAQuarterOfAnHour() {
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 1), 60, "a quick bridge waits a minute at first")
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 2), 120)
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 3), 240)
        XCTAssertEqual(ChatBackoff.delay(interval: 60, failures: 4), 480, "Slack and Teams back off too, not only wait their interval")
        XCTAssertEqual(ChatBackoff.delay(interval: 60, failures: 5), 900)
        XCTAssertEqual(ChatBackoff.delay(interval: 60, failures: 50), 900)
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 0), 60)
        XCTAssertEqual(ChatBackoff.delay(interval: 3600, failures: 3), 3600, "never shorter than the bridge's own interval")
    }

    func testADatabaseOnThisMacTriesAgainWithinSeconds() {
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 1, local: true), 5, "a locked database is read again soon")
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 2, local: true), 10)
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 3, local: true), 20)
        XCTAssertEqual(ChatBackoff.delay(interval: 2, failures: 30, local: true), 900, "one that keeps failing still waits up to a quarter of an hour")
        XCTAssertEqual(ChatBackoff.delay(interval: 10, failures: 1, local: true), 10, "never shorter than the bridge's own interval")
    }

    func testANotificationKeepsItsBridgeReadingUntilTheMessageIsThere() {
        var catchUp = ChatCatchUp()
        let told = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(catchUp.next("slack"), "without a notification a bridge waits its own interval")
        catchUp.expect("slack", at: told)
        XCTAssertEqual(catchUp.next("slack"), 2)
        XCTAssertEqual(catchUp.next("slack"), 3)
        catchUp.read("slack", brought: [told.addingTimeInterval(-3600)])
        XCTAssertTrue(catchUp.isOwed("slack"), "an old message (history) is not the one the notification told of")
        catchUp.read("slack", brought: [told.addingTimeInterval(-20)])
        XCTAssertFalse(catchUp.isOwed("slack"), "the message is there: back to its own interval")
        XCTAssertNil(catchUp.next("slack"))
    }

    func testQuickReadsEndAfterAboutTwoMinutes() {
        var catchUp = ChatCatchUp()
        catchUp.expect("teams", at: Date())
        var waited: TimeInterval = 0
        while let gap = catchUp.next("teams") { waited += gap }
        XCTAssertEqual(waited, 120)
        XCTAssertFalse(catchUp.isOwed("teams"))
    }

    func testANewNotificationStartsTheQuickReadsOver() {
        var catchUp = ChatCatchUp()
        let first = Date(timeIntervalSince1970: 1_000_000)
        catchUp.expect("mail", at: first)
        for _ in 0..<5 { _ = catchUp.next("mail") }
        catchUp.expect("mail", at: first.addingTimeInterval(60))
        XCTAssertEqual(catchUp.next("mail"), 2)
        catchUp.read("mail", brought: [first.addingTimeInterval(-10)])
        XCTAssertFalse(catchUp.isOwed("mail"), "the first notification's message also counts")
    }

    func testANewMessageIsWhatOneReadBrought() {
        var before = ChatInbox()
        before.add(ChatNotice(app: "slack", chat: "Anna", sender: "", text: "hi", date: Date(timeIntervalSince1970: 10)), id: "a")
        var after = before
        after.add(ChatNotice(app: "slack", chat: "Anna", sender: "", text: "there?", date: Date(timeIntervalSince1970: 20)), id: "b")
        after.add(ChatNotice(app: "teams", chat: "Bo", sender: "", text: "yo", date: Date(timeIntervalSince1970: 30)), id: "c")
        XCTAssertEqual(ChatInbox.added(before: before, after: after, apps: ["slack"]), [Date(timeIntervalSince1970: 20)])
    }

    func testSlackTellsALostSignInFromOtherRefusals() {
        for reason in ["invalid_auth", "not_authed", "token_revoked", "token_expired", "account_inactive"] {
            XCTAssertTrue(SlackData.signedOut(["ok": false, "error": reason]), reason)
        }
        XCTAssertFalse(SlackData.signedOut(["ok": false, "error": "missing_scope", "needed": "chat:write"]))
        XCTAssertFalse(SlackData.signedOut(["ok": false, "error": "ratelimited"]))
        XCTAssertFalse(SlackData.signedOut(["ok": true, "error": "invalid_auth"]))
    }

    func testTeamsKeepsItsSignInAfterAPassingRefusal() {
        XCTAssertTrue(TeamsData.signInGone(["error": "invalid_grant", "error_description": "AADSTS70008: expired"]))
        XCTAssertTrue(TeamsData.signInGone(["error": "interaction_required"]))
        XCTAssertFalse(TeamsData.signInGone(["error": "temporarily_unavailable"]), "Microsoft busy: ask again later")
        XCTAssertFalse(TeamsData.signInGone(["error": "server_error"]))
        XCTAssertFalse(TeamsData.signInGone([:]), "no reason at all is not a revoked sign-in")
    }

    // MARK: Room features (what each chat's network says it takes, as Beeper reads them)

    func testEditsAndDeletionsStopAtTheAppsTime() {
        let now = Date(timeIntervalSince1970: 100_000)
        let whatsApp = ChatAbilities(send: true, edit: true, delete: true, editFor: 15 * 60, deleteFor: 2 * 24 * 3600)
        let fresh = now.addingTimeInterval(-60), hourOld = now.addingTimeInterval(-3600), weekOld = now.addingTimeInterval(-7 * 24 * 3600)
        XCTAssertNil(ChatAction.edit.refusal(whatsApp, text: "fixed", sentAt: fresh, now: now))
        XCTAssertEqual(ChatAction.edit.refusal(whatsApp, text: "fixed", sentAt: hourOld, now: now), .tooOld)
        XCTAssertNil(ChatAction.delete.refusal(whatsApp, sentAt: hourOld, now: now))
        XCTAssertEqual(ChatAction.delete.refusal(whatsApp, sentAt: weekOld, now: now), .tooOld)
        // Not yours is said first; a message without a known time is left to the app.
        XCTAssertEqual(ChatAction.edit.refusal(whatsApp, text: "x", fromMe: false, sentAt: weekOld, now: now), .notMine)
        XCTAssertNil(ChatAction.edit.refusal(whatsApp, text: "fixed", sentAt: nil, now: now))
        // An app without a time takes it any time.
        XCTAssertNil(ChatAction.edit.refusal(ChatAbilities(send: true, edit: true), text: "fixed", sentAt: weekOld, now: now))
    }

    func testTextLongerThanTheAppTakesIsRefused() {
        let telegram = ChatAbilities(send: true, edit: true, maxText: 10)
        XCTAssertNil(ChatAction.send.refusal(telegram, text: "  0123456789  "), "the spaces around it do not count")
        XCTAssertEqual(ChatAction.send.refusal(telegram, text: "01234567890"), .tooLong)
        XCTAssertEqual(ChatAction.edit.refusal(telegram, text: "01234567890"), .tooLong)
    }

    func testHelperChatSaysWhatItsNetworkTakes() throws {
        let chat: [String: Any] = [
            "id": "!a:nook.local", "network": "signal", "accountID": "local-signal", "title": "Anna", "type": "single",
            "capabilities": ["edit": 2, "delete": 2, "reaction": 2, "reply": 0, "archive": false, "markAsUnread": true,
                             "editMaxAge": 86400, "deleteMaxAge": 86400, "maxTextLength": 65536,
                             "files": ["image": 2, "video": 2, "gif": 0, "sticker": 1, "audio": 2, "voice": 2, "file": -2]],
        ]
        let found = try XCTUnwrap(ChatServiceData.chats(["items": [chat]]).first)
        XCTAssertTrue(found.canEdit)
        XCTAssertFalse(found.canReply)
        XCTAssertFalse(found.canArchive)
        XCTAssertTrue(found.canMarkUnread)
        XCTAssertEqual(found.editFor, 86400)
        XCTAssertEqual(found.deleteFor, 86400)
        XCTAssertEqual(found.maxText, 65536)
        XCTAssertEqual(found.files, [.photo, .video, .sticker, .audio, .voice])
    }

    func testChatWithoutFeaturesKeepsWhatTheBridgeSends() throws {
        let chat: [String: Any] = ["id": "!b:nook.local", "network": "instagram", "accountID": "local-instagram",
                                   "title": "Bo", "type": "single"]
        let found = try XCTUnwrap(ChatServiceData.chats(["items": [chat]]).first)
        XCTAssertNil(found.files)
        XCTAssertNil(found.editFor)
        XCTAssertTrue(found.canReply && found.canArchive && found.canMarkUnread)
    }

    func testOnlyALostSignInAsksToLinkAgain() throws {
        let blip = try XCTUnwrap(ChatLinkData.account(["accountID": "local-signal:1", "status": "transient_disconnect",
                                                       "needsLogin": false, "user": ["fullName": "Me"]]))
        XCTAssertFalse(blip.isConnected)
        XCTAssertFalse(blip.needsLogin)
        XCTAssertNotNil(blip.status)
        let gone = try XCTUnwrap(ChatLinkData.account(["accountID": "local-signal:1", "status": "bad_credentials",
                                                       "statusText": "Logged out from phone", "needsLogin": true]))
        XCTAssertTrue(gone.needsLogin)
        XCTAssertEqual(gone.status, "Logged out from phone")
        // A service that does not say (Beeper Desktop) keeps asking for a new link, as before.
        let beeper = try XCTUnwrap(ChatLinkData.account(["accountID": "x", "status": "bad_credentials"]))
        XCTAssertTrue(beeper.needsLogin)
        let fine = try XCTUnwrap(ChatLinkData.account(["accountID": "x", "status": "connected", "needsLogin": false]))
        XCTAssertTrue(fine.isConnected)
        XCTAssertNil(fine.status)
    }

    func testLiveLineSaysWhenAccountsChange() {
        XCTAssertEqual(ChatServiceData.event(["type": "accounts.changed", "bridgeID": "local-signal"]), .accounts)
    }
}
