import SwiftUI

/// Photos and videos sent together, as one album in the chat (`ChatAlbums`): two side by side, three as one wide over
/// two, four or more as a square of four with "+N" on the last for the rest. A click on a tile opens the chat's
/// pictures at that one (`ChatMediaGallery`); a right-click on a tile opens that picture's own menu
/// (`ChatMessageMenu`), while the album's chevron acts on them all. The same for every chat app.
struct ChatAlbumGrid: View {
    /// What one picture's menu offers: its message's actions, and its emoji row.
    struct TileMenu {
        var entries: [NookMenuEntry]
        var mine: String?
        var onReact: ((String) -> Void)?
    }

    let bubbles: [ChatBubble]
    /// The menu of a tile's message; nil where the chat offers no menu per picture.
    var menu: ((ChatBubble) -> TileMenu)? = nil
    let open: (ChatBubble) -> Void

    static let width: CGFloat = PhotoButton.maxWidth
    static let gap: CGFloat = 2

    private var half: CGFloat { (Self.width - Self.gap) / 2 }
    private var hidden: Int { ChatAlbums.hidden(bubbles.count) }

    var body: some View {
        Group {
            switch bubbles.count {
            case 0, 1:
                EmptyView()
            case 2:
                HStack(spacing: Self.gap) {
                    tile(0, width: half, height: 200)
                    tile(1, width: half, height: 200)
                }
            case 3:
                VStack(spacing: Self.gap) {
                    tile(0, width: Self.width, height: 170)
                    HStack(spacing: Self.gap) {
                        tile(1, width: half, height: 120)
                        tile(2, width: half, height: 120)
                    }
                }
            default:
                VStack(spacing: Self.gap) {
                    HStack(spacing: Self.gap) {
                        tile(0, width: half, height: half)
                        tile(1, width: half, height: half)
                    }
                    HStack(spacing: Self.gap) {
                        tile(2, width: half, height: half)
                        tile(3, width: half, height: half, more: hidden)
                    }
                }
            }
        }
        .roundedClip(NookTheme.Radius.card)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(format: tr("chat.album.label"), bubbles.count))
    }

    private func tile(_ index: Int, width: CGFloat, height: CGFloat, more: Int = 0) -> some View {
        let bubble = bubbles[index]
        return ChatAlbumTile(bubble: bubble, more: more, menu: menu) { open(bubble) }
            .frame(width: width, height: height)
    }
}

/// One picture of an album: filled into its tile, a video with a play mark, the last one dimmed with "+N" when more
/// follow; lighter under the pointer.
private struct ChatAlbumTile: View {
    let bubble: ChatBubble
    let more: Int
    let menu: ((ChatBubble) -> ChatAlbumGrid.TileMenu)?
    let action: () -> Void
    @State private var image: NSImage?
    @State private var hovering = false
    /// Its menu is open, where it was right-clicked.
    @State private var menuOpen = false
    @State private var menuAt: UnitPoint = .center

    private var url: URL? {
        switch bubble.media {
        case .photo(let url), .video(let url): return url
        default: return nil
        }
    }

    private var isVideo: Bool {
        if case .video = bubble.media { return true }
        return false
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Rectangle().fill(NookTheme.ink.opacity(0.35))
                if let picture = image ?? bubble.image {
                    Image(nsImage: picture)
                        .resizable()
                        .scaledToFill()
                } else if isVideo {
                    Image(icon: "video")
                        .font(NookTheme.font(18))
                        .foregroundStyle(NookTheme.paper.opacity(0.7))
                } else {
                    ProgressView().controlSize(.small)
                }
                if isVideo, more == 0 {
                    MediaOverlayGlyph("play.fill", size: .medium)
                }
                if more > 0 {
                    Rectangle().fill(NookTheme.ink.opacity(0.5))
                    Text("+\(more)")
                        .font(NookTheme.TextStyle.display)
                        .foregroundStyle(NookTheme.paper)
                }
            }
            .clipped()
            .opacity(hovering ? 0.88 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .onRightClick(enabled: menu != nil && hovering) { point, _ in
            menuAt = point
            menuOpen = true
        }
        .popover(isPresented: $menuOpen, attachmentAnchor: .point(menuAt), arrowEdge: .top) {
            if let tile = menu?(bubble) {
                ChatMessageMenu(entries: tile.entries, mine: tile.mine, onReact: tile.onReact) { menuOpen = false }
            }
        }
        .accessibilityLabel("\(tr("card.video.enlarge")): \(bubble.attachment ?? "")")
        .task(id: url) {
            guard bubble.image == nil, !isVideo, let url else { return }
            if let cached = ChatMediaImages.cached(url) { image = cached; return }
            image = await Task.detached(priority: .utility) { ChatMediaImages.image(url) }.value
        }
    }
}
