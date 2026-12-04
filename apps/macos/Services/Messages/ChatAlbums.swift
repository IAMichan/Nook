import Foundation

/// Photos and videos one person sends in a row come together as one album in the chat, as WhatsApp, Telegram and
/// Messages show them: a grid of the first four with "+N" on the last, instead of a tall stack of separate pictures.
/// The same for every chat app: it works on what the transcript already knows of each message.
enum ChatAlbums {
    struct Item: Equatable {
        enum Kind: Equatable {
            /// A photo or a video Nook has on this Mac: it can stand in an album.
            case picture
            /// Anything else (text, a document, a sticker, a voice message, a photo still coming): it ends an album.
            case other
        }

        var id: String
        /// Who sent it (as `ChatTimeline.Item.author`).
        var author: String
        var date: Date?
        var kind: Kind
        /// It says something of its own (a caption, a quote, a poll) or was deleted: it stands alone, so what it says
        /// is not hidden in a grid.
        var standsAlone = false
    }

    /// One album: the ids of its pictures, oldest first. The first one's bubble draws the whole album.
    struct Album: Equatable {
        var ids: [String]
        var leader: String { ids[0] }
    }

    /// How many pictures in a row make an album.
    static let minimum = 2
    /// How far apart two pictures may have been sent to still belong together: one batch, not a day of photos.
    static let gap: TimeInterval = 3 * 60
    /// How many tiles the grid shows; the last one carries "+N" for the rest.
    static let tiles = 4

    static func albums(_ items: [Item], calendar: Calendar = .current) -> [Album] {
        var albums: [Album] = []
        var run: [Item] = []
        func close() {
            if run.count >= minimum { albums.append(Album(ids: run.map(\.id))) }
            run = []
        }
        for item in items {
            guard item.kind == .picture, !item.standsAlone else {
                close()
                continue
            }
            if let last = run.last, !together(last, item, calendar: calendar) { close() }
            run.append(item)
        }
        close()
        return albums
    }

    /// The album each message leads, by its id, and the messages drawn inside another's album (left out of the list).
    static func layout(_ items: [Item], calendar: Calendar = .current) -> (leading: [String: Album], inside: Set<String>) {
        var leading: [String: Album] = [:]
        var inside: Set<String> = []
        for album in albums(items, calendar: calendar) {
            leading[album.leader] = album
            inside.formUnion(album.ids.dropFirst())
        }
        return (leading, inside)
    }

    /// How many pictures are not in the grid: the "+N" on its last tile; 0 when they all fit.
    static func hidden(_ count: Int) -> Int { max(count - tiles, 0) }

    private static func together(_ a: Item, _ b: Item, calendar: Calendar) -> Bool {
        guard a.author == b.author else { return false }
        switch (a.date, b.date) {
        case let (first?, second?):
            return calendar.isDate(first, inSameDayAs: second) && abs(second.timeIntervalSince(first)) <= gap
        case (nil, nil):
            return true
        default:
            return false
        }
    }
}

/// Where the media viewer stands in a chat's photos and videos (`ChatMediaGallery`): which one shows, and what a step
/// to the previous or next one does. At the oldest one a step back asks the chat's app for older messages first.
struct ChatGalleryPosition: Equatable {
    var count: Int
    var index: Int

    init(count: Int, index: Int) {
        self.count = count
        self.index = count == 0 ? 0 : min(max(index, 0), count - 1)
    }

    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index + 1 < count }

    /// The position after a step (-1 back, +1 on); it stays where it is at either end.
    func stepped(_ delta: Int) -> ChatGalleryPosition { ChatGalleryPosition(count: count, index: index + delta) }

    /// The same picture once older ones came in before it (`added` of them): its index moves up with them.
    func prepended(_ added: Int) -> ChatGalleryPosition { ChatGalleryPosition(count: count + added, index: index + added) }

    /// "3 of 12".
    var label: String { count == 0 ? "" : String(format: tr("chat.gallery.position"), index + 1, count) }
}
