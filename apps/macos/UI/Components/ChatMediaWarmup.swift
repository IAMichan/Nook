import AppKit

/// Readies the pictures of a chat's newest messages before its bubbles are drawn, the same for every chat app: the
/// photos decoded at a bubble's size, the videos' stills made and the links' previews fetched (`ChatLinkPreviews`), a
/// few at a time, newest first. Started when the
/// pointer rests on a chat in the list and again as it opens, so the chat appears with its pictures in place instead
/// of with placeholders that fill one by one. The bubbles share these decodes (`ChatMediaImages.load`,
/// `ChatVideoStills.still`): nothing is decoded twice.
@MainActor
enum ChatMediaWarmup {
    /// How many of the newest messages: the page a chat opens with.
    static let count = ChatTranscript.page
    /// How many pictures are made at the same time: enough to fill a chat quickly, few enough to leave the opening
    /// chat's own work room.
    static let parallel = 4

    /// The warm-up going on per chat: hovering a chat and then opening it does not start a second one.
    private static var running: [String: Task<Void, Never>] = [:]

    static func warm(_ thread: InboxThread?) {
        guard let thread, running[thread.id] == nil else { return }
        let files = pictures(thread.messages.suffix(count))
        guard !files.isEmpty else { return }
        let id = thread.id
        running[id] = Task {
            await withTaskGroup(of: Void.self) { group in
                var next = files.makeIterator()
                for _ in 0..<parallel {
                    guard let file = next.next() else { break }
                    group.addTask { await make(file) }
                }
                while await group.next() != nil {
                    guard let file = next.next() else { continue }
                    group.addTask { await make(file) }
                }
            }
            running[id] = nil
        }
    }

    private enum Picture: Sendable {
        case photo(URL), video(URL), link(URL), linkedPicture(URL)
    }

    /// The photos and videos among `messages` that are on this Mac and not made yet, and the links whose preview is
    /// not here yet, newest first.
    private static func pictures(_ messages: ArraySlice<InboxMessage>) -> [Picture] {
        messages.reversed().compactMap { message in
            guard let media = message.media else { return link(message) }
            guard let url = media.url else { return nil }
            switch media.shownKind {
            case .photo:
                // A file still being written is left to its bubble, which waits for it.
                guard ChatMediaImages.cached(url) == nil, ChatMedia.isSettled(url) else { return nil }
                return .photo(url)
            case .video:
                return ChatVideoStills.cached(url) == nil ? .video(url) : nil
            default:
                return nil
            }
        }
    }

    /// The link a text message shows a preview of (as its bubble finds it), when that preview is not here yet. A video
    /// or a sound file a message links to is left to its bubble: it plays from the web.
    private static func link(_ message: InboxMessage) -> Picture? {
        guard message.poll == nil, let url = ChatFormat.firstLink(message.text) else { return nil }
        switch ChatFormat.linkKind(url) {
        case .page: return ChatLinkPreviews.shared.isKnown(url) ? nil : .link(url)
        case .image: return ChatLinkPreviews.shared.cachedFile(url) == nil ? .linkedPicture(url) : nil
        case .video, .audio: return nil
        }
    }

    private static func make(_ picture: Picture) async {
        switch picture {
        case .photo(let url): _ = await ChatMediaImages.load(url)
        case .video(let url): _ = await ChatVideoStills.still(url)
        case .link(let url): _ = await ChatLinkPreviews.shared.preview(url)
        case .linkedPicture(let url):
            guard let file = await ChatLinkPreviews.shared.file(url), !ChatMediaImages.isAnimated(file) else { return }
            _ = await ChatMediaImages.load(file)
        }
    }
}
