import XCTest

/// "Media, links and docs" of a chat, the same for every chat app: what a message shared decides where it shows.
final class ChatSharedItemsTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func message(_ index: Int, _ text: String = "", media: ChatMedia? = nil) -> InboxMessage {
        var message = InboxMessage(id: "m\(index)", sender: "Anna", text: text, date: start.addingTimeInterval(Double(index) * 60))
        message.media = media
        return message
    }

    func testEachFileGoesWhereAChatAppShowsIt() {
        let items = ChatSharedItems([
            message(1, media: ChatMedia(kind: .photo)),
            message(2, media: ChatMedia(kind: .video, seconds: 12)),
            message(3, media: ChatMedia(kind: .gif)),
            message(4, media: ChatMedia(kind: .file, name: "plan.pdf")),
            message(5, media: ChatMedia(kind: .audio, name: "song.mp3")),
            message(6, media: ChatMedia(kind: .voice)),
            message(7, media: ChatMedia(kind: .sticker)),
            // A photo sent as a document is a photo, as its bubble shows it.
            message(8, media: ChatMedia(kind: .file, name: "IMG_1.HEIC")),
        ])
        XCTAssertEqual(items.media.map(\.id), ["m8", "m3", "m2", "m1"], "newest first")
        XCTAssertEqual(items.docs.map(\.id), ["m5", "m4"])
        XCTAssertTrue(items.links.isEmpty)
        XCTAssertEqual(items.count, 6, "voice messages and stickers stay out")
    }

    func testLinksAreFoundInTheTextEachOnce() {
        let items = ChatSharedItems([
            message(1, "Look https://example.com/a and www.nook.app/x, again https://example.com/a"),
            message(2, "[the plan](https://docs.example.com/plan)"),
            message(3, "no link here, mail anna@example.com"),
            message(4, "`https://in.code.com`"),
        ])
        XCTAssertEqual(items.links.map(\.url.absoluteString),
                       ["https://docs.example.com/plan", "https://example.com/a", "https://www.nook.app/x"])
        XCTAssertEqual(Set(items.links.map(\.id)).count, 3)
    }

    func testAFileWithACaptionLinkCountsAsBoth() {
        let items = ChatSharedItems([message(1, "from https://example.com", media: ChatMedia(kind: .photo))])
        XCTAssertEqual(items.media.count, 1)
        XCTAssertEqual(items.links.count, 1)
    }

    func testDeletedMessagesGroupLinesAndCopiesShareNothing() {
        var gone = message(1, "https://example.com", media: ChatMedia(kind: .photo))
        gone.deleted = true
        let notice = InboxMessage.notice(id: "n", date: start, membership: ChatMembership(.added, by: "Anna", people: ["Bo"]))
        let items = ChatSharedItems([gone, notice, message(2, media: ChatMedia(kind: .photo)), message(2, media: ChatMedia(kind: .photo))])
        XCTAssertEqual(items.media.map(\.id), ["m2"])
        XCTAssertTrue(items.links.isEmpty)
    }

    func testMonthsHeadThisMonthThenEachEarlierOne() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day))!
        }
        let now = day(2026, 11, 30)
        let dates = [day(2026, 11, 20), day(2026, 11, 2), day(2026, 10, 5), day(2025, 10, 5)]
        let months = ChatSharedItems.months(dates, date: { $0 }, calendar: calendar, now: now, thisMonth: "This month") { date, year in
            let parts = calendar.dateComponents([.year, .month], from: date)
            return year ? "\(parts.month!)/\(parts.year!)" : "\(parts.month!)"
        }
        XCTAssertEqual(months.map(\.title), ["This month", "10", "10/2025"])
        XCTAssertEqual(months.map(\.items.count), [2, 1, 1])
    }
}
