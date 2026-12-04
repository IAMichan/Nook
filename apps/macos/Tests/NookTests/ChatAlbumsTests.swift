import XCTest

final class ChatAlbumsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, _ author: String = "Tirza", after seconds: TimeInterval = 0,
                      kind: ChatAlbums.Item.Kind = .picture, alone: Bool = false) -> ChatAlbums.Item {
        ChatAlbums.Item(id: id, author: author, date: start.addingTimeInterval(seconds), kind: kind, standsAlone: alone)
    }

    func testPicturesSentTogetherBecomeOneAlbum() {
        let items = (0..<9).map { item("p\($0)", after: TimeInterval($0)) }
        let layout = ChatAlbums.layout(items)
        XCTAssertEqual(layout.leading["p0"]?.ids, items.map(\.id))
        XCTAssertEqual(layout.inside, Set(items.dropFirst().map(\.id)))
        XCTAssertEqual(ChatAlbums.hidden(9), 5)
        XCTAssertEqual(ChatAlbums.hidden(3), 0)
    }

    func testOnePictureStaysOnItsOwn() {
        XCTAssertTrue(ChatAlbums.albums([item("a"), item("t", kind: .other), item("b")]).isEmpty)
    }

    func testAnotherSenderTextOrCaptionEndsTheAlbum() {
        let items = [item("a"), item("b", after: 1), item("c", "Jan", after: 2), item("d", "Jan", after: 3),
                     item("e", "Jan", after: 4, alone: true), item("f", "Jan", after: 5)]
        XCTAssertEqual(ChatAlbums.albums(items).map(\.ids), [["a", "b"], ["c", "d"]])
    }

    func testPicturesFarApartInTimeStaySeparate() {
        let items = [item("a"), item("b", after: 10), item("c", after: 10 + ChatAlbums.gap + 1), item("d", after: 20 + ChatAlbums.gap)]
        XCTAssertEqual(ChatAlbums.albums(items).map(\.ids), [["a", "b"], ["c", "d"]])
    }

    func testGalleryStepsStopAtTheEndsAndFollowOlderPictures() {
        var position = ChatGalleryPosition(count: 3, index: 0)
        XCTAssertFalse(position.hasPrevious)
        XCTAssertEqual(position.stepped(-1).index, 0)
        position = position.stepped(1).stepped(1).stepped(1)
        XCTAssertEqual(position.index, 2)
        XCTAssertFalse(position.hasNext)
        let older = ChatGalleryPosition(count: 3, index: 0).prepended(4)
        XCTAssertEqual(older.index, 4)
        XCTAssertEqual(older.count, 7)
        XCTAssertEqual(ChatGalleryPosition(count: 0, index: 5).index, 0)
    }
}
