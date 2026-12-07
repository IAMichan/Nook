import XCTest

/// What a paired phone may do (`CompanionScope`, `CompanionScopes`).
final class CompanionScopesTests: XCTestCase {
    /// A new op must say which scope it needs: without an entry it would be refused to every phone.
    func testEveryOpHasAnEntryInTheTable() {
        let missing = CompanionOp.allCases.filter { CompanionScopes.table[$0] == nil }
        XCTAssertEqual(missing, [], "add these ops to CompanionScopes.table")
    }

    func testEveryFeatureWithAScopeIsAKnownFeature() {
        for feature in CompanionScopes.featureScopes.keys { XCTAssertTrue(CompanionFeature.all.contains(feature), feature) }
    }

    func testTheConnectionAlwaysWorks() {
        for op in [CompanionOp.hello, .list, .subscribe, .ping, .register, .unregister, .liveActivity] {
            XCTAssertTrue(CompanionScopes.allows(op, granted: []), "\(op)")
        }
    }

    func testScopesGateTheirOps() {
        XCTAssertFalse(CompanionScopes.allows(.decide, granted: [.read]))
        XCTAssertTrue(CompanionScopes.allows(.decide, granted: [.approve]))
        XCTAssertFalse(CompanionScopes.allows(.start, granted: [.read, .approve]))
        XCTAssertTrue(CompanionScopes.allows(.send, granted: [.operate]))
        XCTAssertFalse(CompanionScopes.allows(.inboxSend, granted: [.nookChat]))
        XCTAssertTrue(CompanionScopes.allows(.ask, granted: [.nookChat]))
        XCTAssertFalse(CompanionScopes.allows(.music, granted: Set(CompanionScope.allCases).subtracting([.music])))
    }

    func testOldDevicesMayDoEverythingAndUnknownNamesAreIgnored() throws {
        let old = try JSONDecoder().decode(PairedDevice.self, from: Data(#"{"id":"d","name":"iPhone","pairedAt":0}"#.utf8))
        XCTAssertNil(old.scopes)
        XCTAssertEqual(old.grantedScopes, CompanionScope.standard)
        XCTAssertFalse(old.grantedScopes.contains(.fullControl), "fullControl must remain opt-in")
        XCTAssertEqual(CompanionScopes.parse(["read", "teleport", "music"]), [.read, .music])
        XCTAssertEqual(CompanionScopes.parse(["read", "fullControl"]), [.read, .fullControl])
        XCTAssertEqual(CompanionScopes.parse([]), [])
        XCTAssertEqual(CompanionScopes.names([.music, .read]), ["read", "music"], "stable order")
    }

    func testAnswersLeaveOutWhatThePhoneMayNotSee() {
        let session = SessionDigest(id: "s", title: "T", agent: "Claude", attention: "working", folder: "f", branch: nil,
                                    updated: 0, excerpt: "", items: [])
        var response = CompanionResponse(id: "r", ok: true, sessions: [session], features: CompanionFeature.all)
        response.inbox = []
        response.conversations = []
        let redacted = CompanionScopes.redact(response, granted: [.approve])
        XCTAssertEqual(redacted.sessions, [], "no read: an empty list, not a missing one")
        XCTAssertNil(redacted.inbox)
        XCTAssertNil(redacted.conversations)
        XCTAssertEqual(redacted.scopes, ["approve"])
        let features = Set(redacted.features ?? [])
        XCTAssertFalse(features.contains(CompanionFeature.start))
        XCTAssertFalse(features.contains(CompanionFeature.inbox))
        XCTAssertTrue(features.contains(CompanionFeature.stream), "connection features stay")
        XCTAssertTrue(features.contains(CompanionFeature.retry))
    }

    /// Live chats and the chats' pictures are the Chats tab's: a phone without it gets neither, nor learns of them.
    func testLiveChatsAndPicturesNeedTheChatsScope() {
        XCTAssertTrue(CompanionScopes.allows(.watchChat, granted: [.chats]))
        XCTAssertTrue(CompanionScopes.allows(.avatars, granted: [.chats]))
        XCTAssertFalse(CompanionScopes.allows(.avatars, granted: [.read, .nookChat]))
        var response = CompanionResponse(id: "r", ok: true, features: CompanionFeature.all)
        response.inboxChat = "c"
        response.avatars = [ChatAvatar(chat: "c", version: "v", jpeg: "")]
        let redacted = CompanionScopes.redact(response, granted: [.read])
        XCTAssertNil(redacted.inboxChat)
        XCTAssertNil(redacted.avatars)
        let features = Set(redacted.features ?? [])
        XCTAssertFalse(features.contains(CompanionFeature.liveChats))
        XCTAssertFalse(features.contains(CompanionFeature.avatars))
    }

    /// The open Nook conversation follows live only for a phone that may see Nook's chats.
    func testALiveConversationNeedsTheNookChatScope() {
        XCTAssertTrue(CompanionScopes.allows(.watchConversation, granted: [.nookChat]))
        XCTAssertFalse(CompanionScopes.allows(.watchConversation, granted: [.read, .chats]))
        XCTAssertFalse(CommandReceipts.keeps(.watchConversation), "watching is read afresh every time")
        var response = CompanionResponse(id: "r", ok: true, features: CompanionFeature.all)
        response.messages = [ChatLine(id: "m", fromNook: true, text: "Hi", date: 0, streaming: true, status: "", failed: false, onMac: false)]
        response.messagesConversation = "c"
        let redacted = CompanionScopes.redact(response, granted: [.read, .chats])
        XCTAssertNil(redacted.messages)
        XCTAssertNil(redacted.messagesConversation)
        XCTAssertFalse((redacted.features ?? []).contains(CompanionFeature.liveConversation))
        let kept = CompanionScopes.redact(response, granted: [.nookChat])
        XCTAssertEqual(kept.messagesConversation, "c")
        XCTAssertTrue((kept.features ?? []).contains(CompanionFeature.liveConversation))
    }

    /// A full batch of pictures, at their largest and in base64, still fits one frame with room for the rest.
    func testABatchOfPicturesFitsOneFrame() {
        let base64 = (ChatAvatar.maxBytes * 4 + 2) / 3
        XCTAssertLessThan(ChatAvatar.batch * base64, CompanionConstants.maxFrame * 3 / 4)
    }

    func testEverythingGrantedChangesNothingButTheScopes() {
        let response = CompanionResponse(id: "r", ok: true, sessions: [], features: CompanionFeature.all)
        var expected = response
        expected.scopes = CompanionScope.allCases.map(\.rawValue)
        XCTAssertEqual(CompanionScopes.redact(response, granted: Set(CompanionScope.allCases)), expected)
        let plain = CompanionResponse(id: "p", ok: true)
        XCTAssertNil(CompanionScopes.redact(plain, granted: []).scopes, "only answers that list features carry scopes")
    }
}
