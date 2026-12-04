import SwiftUI
import AVKit

/// A chat's photos and videos on the media stage (`ChatMediaStage.gallery`): what it shows, and where in it you are.
struct ChatGallery {
    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            /// A still photo: it zooms.
            case photo
            /// A video, or a GIF that came as a short video: it plays.
            case video
            /// A GIF, a sticker or another picture that may move: shown whole, moving.
            case animated
        }

        /// The message's id.
        let id: String
        let url: URL
        /// The picture to show until the sharp one is read: the photo or the video's first frame.
        let preview: NSImage?
        let name: String
        let kind: Kind
        /// Who sent it ("You" for your own), and when, for the line above the picture.
        let sender: String
        let date: Date?

        var isVideo: Bool { kind == .video }

        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.url == b.url && a.kind == b.kind && (a.preview == nil) == (b.preview == nil)
        }
    }

    let owner: UUID
    var items: [Item]
    var position: ChatGalleryPosition
    /// Fetches the messages before the oldest one shown; nil where the chat cannot load older ones.
    let loadOlder: (() async -> Bool)?
    /// Shows the picture's message in its own app (Quick Look); the stage closes first.
    let open: (String) -> Void
    var loadingOlder = false
    /// A step back is waiting for older messages to come in.
    var wantsOlder = false
    /// Older messages were asked for and none with a picture came: the chat's first picture is on view.
    var reachedStart = false
    /// The picture it opened at, and where its video was when it came from a bubble that played it: it carries on there.
    var startID: String? = nil
    var startTime: CMTime = .zero

    var current: Item? { items.indices.contains(position.index) ? items[position.index] : nil }
    /// More can come before the first picture: the strip offers it, and ← at the first picture asks for it.
    var canLoadOlder: Bool { loadOlder != nil && !reachedStart }
}

/// A chat's photos and videos over the whole window, as WhatsApp shows them: the one you clicked big (a photo zooms, a
/// video plays), who sent it and when above it, ‹ and › beside it (or ← and →), and every picture of the chat in a
/// strip under it, the one on view lit. Going back past the oldest one fetches older messages for theirs. Every chat
/// app's pictures come here from the chat (`ChatTranscript`).
struct ChatMediaGallery: View {
    @ObservedObject var stage: ChatMediaStage

    var body: some View {
        if let gallery = stage.gallery, let item = gallery.current {
            VStack(spacing: 0) {
                ZStack {
                    content(item, gallery: gallery)
                        .id(item.id)
                        .transition(.opacity)
                    arrows(gallery)
                }
                .overlay(alignment: .topLeading) { header(item, gallery: gallery) }
                ChatGalleryStrip(gallery: gallery, select: { stage.select($0) }, older: { stage.olderPictures() })
            }
            .background(Color.black)
            .animation(NookTheme.hover, value: item.id)
            // A photo hears its keys itself (`ImageModal`); everything else is stepped through and closed from here.
            .onWindowKeyDown(enabled: item.kind != .photo) { event in
                guard event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return false }
                switch event.keyCode {
                case 53: stage.close(); return true
                case 123: stage.step(-1); return true
                case 124: stage.step(1); return true
                default: return false
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ item: ChatGallery.Item, gallery: ChatGallery) -> some View {
        let open = { stage.close(); gallery.open(item.id) }
        switch item.kind {
        case .video:
            if stage.playsVideos {
                ChatVideoStageView(video: ChatMediaStage.Video(url: item.url, name: item.name,
                                                               time: item.id == gallery.startID ? gallery.startTime : .zero),
                                   onClose: stage.close)
            } else {
                // The notch's panel plays no videos itself: the picture of it, and a click plays it in a window.
                ChatGalleryVideoPoster(item: item, onClose: stage.close)
            }
        case .animated:
            ChatGalleryAnimated(item: item, onClose: stage.close, onOpen: open)
        case .photo:
            if let preview = item.preview ?? ChatMediaImages.cached(item.url) {
                ImageModal(url: item.url, preview: preview, name: item.name, fills: true,
                           onClose: stage.close, onOpen: open, onStep: { stage.step($0) })
            } else {
                ChatGalleryLoadingPhoto(url: item.url, name: item.name, onClose: stage.close, onOpen: open,
                                        onStep: { stage.step($0) })
            }
        }
    }

    /// ‹ and › at the sides, each only where there is somewhere to go; ‹ at the first picture fetches older ones.
    private func arrows(_ gallery: ChatGallery) -> some View {
        HStack {
            if gallery.position.hasPrevious || gallery.canLoadOlder {
                ChatGalleryArrow(icon: "chevron.left", label: tr("chat.gallery.previous"), busy: gallery.loadingOlder) {
                    stage.step(-1)
                }
            }
            Spacer(minLength: 0)
            if gallery.position.hasNext {
                ChatGalleryArrow(icon: "chevron.right", label: tr("chat.gallery.next"), busy: false) { stage.step(1) }
            }
        }
        .padding(.horizontal, NookTheme.Spacing.lg)
    }

    /// Who sent the picture, when, and where it is among the chat's pictures.
    private func header(_ item: ChatGallery.Item, gallery: ChatGallery) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            Text(item.sender)
                .font(NookTheme.TextStyle.strong)
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Text([item.date.map { $0.formatted(date: .abbreviated, time: .shortened) }, gallery.position.label]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(Color.white.opacity(0.7))
                .lineLimit(1)
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.vertical, NookTheme.Spacing.sm)
        .background(NookTheme.shape(NookTheme.Radius.control).fill(Color.black.opacity(0.45)))
        .padding(NookTheme.Spacing.md)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// A GIF or sticker big, moving, with Open and Close in the corner as on a photo.
private struct ChatGalleryAnimated: View {
    let item: ChatGallery.Item
    let onClose: () -> Void
    let onOpen: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.85)
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
            AnimatedPicture(url: item.url)
                .padding(NookTheme.Spacing.xxl)
                .accessibilityElement()
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(.isImage)
            HStack(spacing: NookTheme.Spacing.sm) {
                MediaOverlayButton("arrow.up.forward.app", label: tr("card.attachment.open"), action: onOpen)
                MediaOverlayButton("xmark", label: tr("button.close"), action: onClose)
            }
            .padding(NookTheme.Spacing.md)
        }
    }
}

/// A video where the stage plays none (the notch's panel): its picture with a play button that plays it big in a window
/// of its own (`VideoWindow`).
private struct ChatGalleryVideoPoster: View {
    let item: ChatGallery.Item
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            ZStack {
                if let preview = item.preview ?? ChatVideoStills.cached(item.url)?.image {
                    Image(nsImage: preview)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
                MediaOverlayButton("play.fill", label: tr("card.video.play"), size: .play, detail: item.name) {
                    VideoWindow.shared.show(item.url, title: item.name, at: .zero, aspect: item.preview?.size)
                }
            }
            .padding(NookTheme.Spacing.xxl)
            MediaOverlayButton("xmark", label: tr("button.close"), action: onClose)
                .padding(NookTheme.Spacing.md)
        }
    }
}

/// A photo whose picture is not in memory yet: read off the main thread, then shown as any other.
private struct ChatGalleryLoadingPhoto: View {
    let url: URL
    let name: String
    let onClose: () -> Void
    let onOpen: () -> Void
    let onStep: (Int) -> Void
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                ImageModal(url: url, preview: image, name: name, fills: true, onClose: onClose, onOpen: onOpen, onStep: onStep)
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(name)
            }
        }
        .task(id: url) {
            let url = self.url
            image = await Task.detached(priority: .userInitiated) { ChatMediaImages.image(url) }.value
        }
    }
}

/// ‹ or › beside the picture: a round dark button, a spinner while older pictures are fetched.
private struct ChatGalleryArrow: View {
    let icon: String
    let label: String
    let busy: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color.black.opacity(hovering ? 0.7 : 0.5))
                if busy {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(icon: icon)
                        .font(NookTheme.font(15, .semibold))
                        .foregroundStyle(Color.white)
                }
            }
            .frame(width: 40, height: 40)
            .contentShape(Circle())
        }
        .buttonStyle(.nookPlain)
        .disabled(busy)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .nookTip(label)
        .accessibilityLabel(label)
    }
}

/// Every picture of the chat in a row under the big one, oldest left: the one on view lit and kept in the middle, a
/// click goes to another, and "Older" at the start fetches the pictures before them.
private struct ChatGalleryStrip: View {
    let gallery: ChatGallery
    let select: (Int) -> Void
    let older: () -> Void

    static let side: CGFloat = 46

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: NookTheme.Spacing.xs) {
                    if gallery.canLoadOlder {
                        Button(action: older) {
                            HStack(spacing: NookTheme.Spacing.xs) {
                                if gallery.loadingOlder {
                                    ProgressView().controlSize(.small).tint(.white)
                                } else {
                                    Image(icon: "clock.arrow.circlepath")
                                }
                                Text(tr("chat.gallery.older"))
                            }
                            .font(NookTheme.TextStyle.label)
                            .foregroundStyle(Color.white.opacity(0.85))
                            .padding(.horizontal, NookTheme.Spacing.md)
                            .frame(height: Self.side)
                            .background(NookTheme.shape(NookTheme.Radius.control).fill(Color.white.opacity(0.1)))
                            .contentShape(NookTheme.shape(NookTheme.Radius.control))
                        }
                        .buttonStyle(.nookPlain)
                        .disabled(gallery.loadingOlder)
                        .accessibilityLabel(tr("chat.gallery.older"))
                    }
                    ForEach(Array(gallery.items.enumerated()), id: \.element.id) { index, item in
                        ChatGalleryThumb(item: item, current: index == gallery.position.index) { select(index) }
                            .id(item.id)
                    }
                }
                .padding(.horizontal, NookTheme.Spacing.lg)
                .padding(.vertical, NookTheme.Spacing.md)
            }
            .frame(height: Self.side + NookTheme.Spacing.md * 2)
            .background(Color.black.opacity(0.6))
            .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1) }
            .onAppear { proxy.scrollTo(gallery.current?.id, anchor: .center) }
            .onChange(of: gallery.current?.id) { _, id in
                withAnimation(NookTheme.reveal) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

/// One picture in the strip: square, the one on view in full with a light ring, the others dimmed until the pointer is
/// on them; a video with a play mark.
private struct ChatGalleryThumb: View {
    let item: ChatGallery.Item
    let current: Bool
    let action: () -> Void
    @State private var hovering = false
    @State private var image: NSImage?

    var body: some View {
        Button(action: action) {
            ZStack {
                Rectangle().fill(Color.white.opacity(0.08))
                if let picture = image ?? item.preview {
                    Image(nsImage: picture)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(icon: item.isVideo ? "video" : "photo")
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                if item.isVideo {
                    Image(icon: "play.fill")
                        .font(NookTheme.font(11, .bold))
                        .foregroundStyle(Color.white)
                        .shadow(radius: 2)
                }
            }
            .frame(width: ChatGalleryStrip.side, height: ChatGalleryStrip.side)
            .roundedClip(NookTheme.Radius.chip)
            .overlay {
                NookTheme.shape(NookTheme.Radius.chip)
                    .strokeBorder(Color.white, lineWidth: current ? 2 : 0)
            }
            .opacity(current || hovering ? 1 : 0.55)
            .scaleEffect(current ? 1.06 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .animation(NookTheme.hover, value: current)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(current ? .isSelected : [])
        .task(id: item.url) {
            guard item.preview == nil else { return }
            if item.isVideo {
                image = ChatVideoStills.cached(item.url)?.image
                if image == nil { image = await ChatVideoStills.still(item.url).image }
                return
            }
            let url = item.url
            if let cached = ChatMediaImages.cached(url, side: 160) { image = cached; return }
            image = await Task.detached(priority: .utility) { ChatMediaImages.image(url, side: 160) }.value
        }
    }
}
