import Foundation

/// What was shared in a chat, the same for every chat app: its photos, videos and GIFs (media), the web links in its
/// messages, and its documents and sound files (docs), newest first. A chat's info shows how many and the newest few,
/// and "Media, links and docs" shows them all. Built from the messages Nook holds of the chat (the inbox and its archive),
/// so every app that brings messages gets it without anything of its own. Foundation only, so it can be tested anywhere.
struct ChatSharedItems: Equatable, Sendable {
    enum Section: String, CaseIterable, Sendable {
        case media, links, docs
    }

    /// A file that came with a message: a photo, video or GIF in `media`, a document or sound in `docs`.
    struct File: Identifiable, Equatable, Sendable {
        let message: InboxMessage
        let media: ChatMedia
        var id: String { message.id }
        var date: Date { message.date }
    }

    /// A web link in a message: one per address, so a message with two links shows twice.
    struct Link: Identifiable, Equatable, Sendable {
        let message: InboxMessage
        let url: URL
        var id: String { message.id + "|" + url.absoluteString }
        var date: Date { message.date }
    }

    var media: [File] = []
    var links: [Link] = []
    var docs: [File] = []

    var count: Int { media.count + links.count + docs.count }
    var isEmpty: Bool { count == 0 }

    func count(_ section: Section) -> Int {
        switch section {
        case .media: return media.count
        case .links: return links.count
        case .docs: return docs.count
        }
    }

    /// The shown kinds that count as media: what a chat app's media grid shows. Stickers and voice messages stay out,
    /// as in the apps themselves.
    static let mediaKinds: Set<ChatMedia.Kind> = [.photo, .video, .gif]
    /// The shown kinds that count as docs: any other file, music and sound files included.
    static let docKinds: Set<ChatMedia.Kind> = [.file, .audio]

    /// What was shared in `messages` (any order; the same message twice counts once), newest first. A deleted message
    /// and a line about the group share nothing.
    init(_ messages: [InboxMessage]) {
        var seen = Set<String>()
        for message in messages.sorted(by: { $0.date > $1.date }) {
            guard seen.insert(message.id).inserted, !message.isDeleted, !message.isNotice else { continue }
            if let media = message.media {
                let kind = media.shownKind
                if Self.mediaKinds.contains(kind) {
                    self.media.append(File(message: message, media: media))
                } else if Self.docKinds.contains(kind) {
                    docs.append(File(message: message, media: media))
                }
            }
            for url in Self.links(in: message.text) {
                links.append(Link(message: message, url: url))
            }
        }
    }

    init() {}

    /// The web links in a message's text, in order, each once: what "Copy link" finds (`ChatFormat.addresses`), a link
    /// written without "https://" given one so it opens.
    static func links(in text: String) -> [URL] {
        guard !text.isEmpty else { return [] }
        var found: [URL] = []
        for address in ChatFormat.addresses(text) where address.kind == .link {
            let written = address.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let full = written.lowercased().hasPrefix("http://") || written.lowercased().hasPrefix("https://")
                ? written : "https://" + written
            guard let url = URL(string: full), url.host != nil, !found.contains(url) else { continue }
            found.append(url)
        }
        return found
    }

    /// Items in groups by when they were shared, newest first, as a chat app's media page heads them: "This month",
    /// then each earlier month by name ("October"), with the year once it is not this year's ("October 2025").
    static func months<Item>(_ items: [Item], date: (Item) -> Date, calendar: Calendar = .current, now: Date = Date(),
                             thisMonth: String, monthName: (Date, Bool) -> String) -> [(title: String, items: [Item])] {
        var groups: [(key: DateComponents, title: String, items: [Item])] = []
        let current = calendar.dateComponents([.year, .month], from: now)
        for item in items {
            let when = date(item)
            let key = calendar.dateComponents([.year, .month], from: when)
            if let last = groups.last, last.key == key {
                groups[groups.count - 1].items.append(item)
                continue
            }
            let title = key == current ? thisMonth : monthName(when, key.year != current.year)
            groups.append((key, title, [item]))
        }
        return groups.map { ($0.title, $0.items) }
    }
}
