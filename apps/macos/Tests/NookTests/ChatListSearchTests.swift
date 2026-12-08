import XCTest

/// Incremental Chats list search (`ChatListSearch`, `ChatListSearchIndex`) and the zero-allocation fast paths in
/// `ChatFormat.plain` / `ChatFormat.call` that keep typing responsive across large message histories.
final class ChatListSearchTests: XCTestCase {
    private func message(_ id: String, _ text: String, _ seconds: TimeInterval, sender: String = "",
                         fromMe: Bool = false) -> InboxMessage {
        InboxMessage(id: id, sender: sender, text: text, date: Date(timeIntervalSince1970: seconds), fromMe: fromMe)
    }

    private func thread(_ id: String, name: String, messages: [InboxMessage], app: String = "whatsapp",
                        members: [String]? = nil) -> InboxThread {
        var thread = InboxThread(id: id, app: app, name: name)
        thread.messages = messages
        thread.members = members
        return thread
    }

    // MARK: Name ranking

    func testNameRankOrdersExactWordPrefixSubstringAndMembers() {
        XCTAssertEqual(ChatListSearch.nameRank(name: "Anna", members: nil, needle: "anna"), 0)
        XCTAssertEqual(ChatListSearch.nameRank(name: "Café", members: nil, needle: "cafe"), 0)
        XCTAssertEqual(ChatListSearch.nameRank(name: "Anna Bakker", members: nil, needle: "ann"), 1)
        XCTAssertEqual(ChatListSearch.nameRank(name: "Anna Bakker", members: nil, needle: "bak"), 1)
        XCTAssertEqual(ChatListSearch.nameRank(name: "Anna Bakker", members: nil, needle: "kker"), 2)
        XCTAssertEqual(ChatListSearch.nameRank(name: "Project Team", members: ["Michan", "Sanne"], needle: "san"), 3)
        XCTAssertNil(ChatListSearch.nameRank(name: "Project Team", members: ["Michan", "Sanne"], needle: "ns"))
        XCTAssertNil(ChatListSearch.nameRank(name: "Project Team", members: ["Michan", "Sanne"], needle: "michan sanne"))
        XCTAssertNil(ChatListSearch.nameRank(name: "Anna", members: nil, needle: "   "))
    }

    // MARK: Incremental index

    func testIndexMatchesNamePreviewMessageAndSenderWithNewestHit() {
        let m1 = message("1", "Old invoice from January", 100, sender: "Boekhouder")
        let m2 = message("2", "Nothing special here", 200, sender: "Anna")
        let m3 = message("3", "Updated INVOICE for March", 300, sender: "Boekhouder")
        let m4 = message("4", "Just checking in", 400, sender: "Karel")

        let threads: [String: InboxThread] = [
            "t1": thread("t1", name: "Invoice Desk", messages: [m2]),
            "t2": thread("t2", name: "Finance", messages: [m1, m2, m3]),
            "t3": thread("t3", name: "Random", messages: [m4]),
            "t4": thread("t4", name: "Preview Hit", messages: [m2]),
        ]
        let items = [
            ChatListSearchIndex.Item(id: "t1", name: "Invoice Desk", preview: "Nothing special here", members: nil),
            ChatListSearchIndex.Item(id: "t2", name: "Finance", preview: "Latest update", members: nil),
            ChatListSearchIndex.Item(id: "t3", name: "Random", preview: "Just checking in", members: nil),
            ChatListSearchIndex.Item(id: "t4", name: "Preview Hit", preview: "See invoice attached", members: nil),
        ]

        var index = ChatListSearchIndex()
        let invoiceHits = index.search("invoice", items: items, threads: threads, language: .en)
        XCTAssertEqual(invoiceHits.map(\.id), ["t1", "t2", "t4"])
        XCTAssertEqual(invoiceHits[0].nameRank, 1)
        XCTAssertNil(invoiceHits[0].message)
        XCTAssertNil(invoiceHits[1].nameRank)
        XCTAssertEqual(invoiceHits[1].message?.id, "3", "returns the newest matching message")
        XCTAssertNil(invoiceHits[2].nameRank)
        XCTAssertNil(invoiceHits[2].message, "preview hit does not need to replace the preview line")

        let senderHits = index.search("karel", items: items, threads: threads, language: .en)
        XCTAssertEqual(senderHits.map(\.id), ["t3"])
        XCTAssertEqual(senderHits[0].message?.id, "4")
    }

    func testIndexUpdatesWhenThreadGainsMessageOrClearsCache() {
        let initial = thread("t1", name: "Team", messages: [message("1", "Morning standup", 100, sender: "Anna")])
        let items = [ChatListSearchIndex.Item(id: "t1", name: "Team", preview: "Morning standup", members: nil)]
        var index = ChatListSearchIndex()

        XCTAssertTrue(index.search("deployment", items: items, threads: ["t1": initial], language: .en).isEmpty)

        var updated = initial
        updated.messages.append(message("2", "Ready for *deployment* now", 200, sender: "Noah"))
        let hits = index.search("deployment", items: items, threads: ["t1": updated], language: .en)
        XCTAssertEqual(hits.map(\.id), ["t1"])
        XCTAssertEqual(hits[0].message?.id, "2")

        index.removeAll()
        let afterRelease = index.search("deployment", items: items, threads: ["t1": updated], language: .en)
        XCTAssertEqual(afterRelease.map(\.id), ["t1"])
        XCTAssertEqual(afterRelease[0].message?.id, "2")
    }

    func testIndexMatchesDiacriticsAndStripsMessageMarkup() {
        let t = thread("t1", name: "Team", messages: [
            message("1", "Laten we bij *Café* afspreken", 100, sender: "Zoë"),
        ])
        let items = [ChatListSearchIndex.Item(id: "t1", name: "Team", preview: "Ok", members: nil)]
        var index = ChatListSearchIndex()

        XCTAssertEqual(index.search("cafe", items: items, threads: ["t1": t], language: .nl).map(\.id), ["t1"])
        XCTAssertEqual(index.search("zoe", items: items, threads: ["t1": t], language: .nl).map(\.id), ["t1"])
    }

    // MARK: ChatFormat fast paths

    func testChatFormatPlainFastPathMatchesMarkupStripping() {
        XCTAssertEqual(ChatFormat.plain("Plain message 123 with spaces"), "Plain message 123 with spaces")
        XCTAssertEqual(ChatFormat.plain("  Leading and trailing  "), "  Leading and trailing  ")
        XCTAssertEqual(ChatFormat.plain("Hello *world* and _italic_ and ~strike~"), "Hello world and italic and strike")
        XCTAssertEqual(ChatFormat.plain("Use `code` here"), "Use code here")
        XCTAssertEqual(ChatFormat.plain("[Example](https://example.com)"), "Example")
        XCTAssertEqual(ChatFormat.plain("> Quoted line\nNormal line"), "Quoted line\nNormal line")
        XCTAssertEqual(ChatFormat.plain("- First\n2. Second"), "• First\n2. Second")
    }

    func testChatFormatCallFastPathDetectsCallsAcrossLanguages() {
        XCTAssertNil(ChatFormat.call("See you tomorrow at 10"))
        XCTAssertNil(ChatFormat.call("We should talk later"))
        XCTAssertEqual(ChatFormat.call("Missed voice call"), ChatCall(video: false, missed: true))
        XCTAssertEqual(ChatFormat.call("Gemist videogesprek"), ChatCall(video: true, missed: true))
        XCTAssertEqual(ChatFormat.call("Verpasster Videoanruf"), ChatCall(video: true, missed: true))
        XCTAssertEqual(ChatFormat.call("Appel vocal manqué"), ChatCall(video: false, missed: true))
        XCTAssertEqual(ChatFormat.call("Videollamada perdida"), ChatCall(video: true, missed: true))
        XCTAssertEqual(ChatFormat.call("Incoming voice call (2:13)"),
                       ChatCall(video: false, missed: false, outgoing: false, seconds: 133))
    }

    // MARK: Performance

    func testIncrementalSearchStaysFastAcrossTwentyThousandMessages() {
        let threadCount = 250
        let messagesPerThread = 80
        var threads: [String: InboxThread] = [:]
        threads.reserveCapacity(threadCount)
        var items: [ChatListSearchIndex.Item] = []
        items.reserveCapacity(threadCount)

        for t in 0..<threadCount {
            let id = "whatsapp|chat-\(t)"
            var messages: [InboxMessage] = []
            messages.reserveCapacity(messagesPerThread)
            for m in 0..<messagesPerThread {
                let body = (t == 17 && m == 12)
                    ? "Here is the quarterly budget approval document"
                    : "Regular conversation message number \(m) in thread \(t) about everyday plans"
                messages.append(message("\(t)-\(m)", body, TimeInterval(t * 1000 + m), sender: "Person \(m % 5)"))
            }
            threads[id] = thread(id, name: "Conversation \(t)", messages: messages)
            items.append(ChatListSearchIndex.Item(id: id, name: "Conversation \(t)", preview: "Everyday plans", members: nil))
        }

        var index = ChatListSearchIndex()
        // First search builds the folded buffers.
        let warm = index.search("budget", items: items, threads: threads, language: .en)
        XCTAssertEqual(warm.map(\.id), ["whatsapp|chat-17"])

        // Subsequent keystrokes must scan only pre-folded UTF-8 bytes via `memmem`.
        let queries = ["b", "bu", "bud", "budg", "budge", "budget", "approval", "quarterly", "nonexistent", "chat-99"]
        let started = CFAbsoluteTimeGetCurrent()
        for q in queries {
            _ = index.search(q, items: items, threads: threads, language: .en)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        let averageMs = elapsedMs / Double(queries.count)
        XCTAssertLessThan(averageMs, 25, "Expected incremental search over 20k messages to average well under 25ms (was \(averageMs)ms)")
    }
}
