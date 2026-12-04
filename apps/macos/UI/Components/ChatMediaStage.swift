import SwiftUI
import AVKit

/// A chat's video or photo shown over the whole of Nook's main window, from where its bubble was: in a window that is
/// split with another app (or already full screen) it fills exactly that window's part of the screen, never the whole
/// display. For a video, its full-screen button takes an ordinary window full screen, and closing the video brings it
/// back. Every chat app's videos come here, the ones sent as files and the ones a link points at (`VideoTile`), and so
/// does every picture that is enlarged (`ImageModal`). The notch's panel has a stage for pictures only
/// (`NotchPanelStage`): a video opens big in a window of its own (`VideoWindow`), and a card shows a photo over itself.
@MainActor
final class ChatMediaStage: ObservableObject {
    struct Video: Identifiable {
        let id = UUID()
        let url: URL
        let name: String
        let time: CMTime
    }

    struct Photo: Identifiable {
        let id = UUID()
        let url: URL
        let preview: NSImage
        let name: String
        /// Shows the photo in its app (Quick Look); the stage closes first.
        let open: () -> Void
    }

    @Published var video: Video?
    @Published var photo: Photo?
    /// A chat's photos and videos to go through, one big with all of them small under it (`ChatMediaGallery`).
    @Published var gallery: ChatGallery?
    /// Whether videos play here too; where they do not, they open in `VideoWindow`.
    let playsVideos: Bool

    init(playsVideos: Bool = true) {
        self.playsVideos = playsVideos
    }

    /// Whether a video or photo is on the stage.
    var isShowing: Bool { video != nil || photo != nil || gallery != nil }

    func show(_ url: URL, name: String, at time: CMTime) {
        withAnimation(NookTheme.reveal) {
            photo = nil
            gallery = nil
            video = Video(url: url, name: name, time: time)
        }
    }

    func show(photo url: URL, preview: NSImage, name: String, open: @escaping () -> Void) {
        withAnimation(NookTheme.reveal) {
            video = nil
            gallery = nil
            photo = Photo(url: url, preview: preview, name: name, open: open)
        }
    }

    func close() {
        withAnimation(NookTheme.reveal) {
            video = nil
            photo = nil
            gallery = nil
        }
    }

    /// Opens a chat's photos and videos at one of them (`id`, a message's id). `owner` is the chat view that opened it:
    /// only that one keeps the list up to date while it is open (`updateGallery`).
    func showGallery(owner: UUID, items: [ChatGallery.Item], at id: String, time: CMTime = .zero,
                     loadOlder: (() async -> Bool)?, open: @escaping (String) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(NookTheme.reveal) {
            video = nil
            photo = nil
            gallery = ChatGallery(owner: owner, items: items, position: ChatGalleryPosition(count: items.count, index: index),
                                  loadOlder: loadOlder, open: open, startID: id, startTime: time)
        }
    }

    /// The chat's messages changed while its gallery is open (older ones came in, a new photo arrived): the list
    /// follows, and the picture on view stays on view.
    func updateGallery(owner: UUID, items: [ChatGallery.Item]) {
        guard var gallery, gallery.owner == owner, gallery.items != items else { return }
        let current = gallery.current?.id
        let index = current.flatMap { id in items.firstIndex(where: { $0.id == id }) } ?? gallery.position.index
        let added = gallery.wantsOlder ? index - gallery.position.index : 0
        gallery.items = items
        gallery.position = ChatGalleryPosition(count: items.count, index: index)
        if gallery.wantsOlder {
            gallery.wantsOlder = false
            gallery.loadingOlder = false
            // A step back asked for these: take it now that there is something to step to.
            if added > 0 { gallery.position = gallery.position.stepped(-1) }
        }
        self.gallery = gallery
    }

    /// One step through the gallery (-1 back, +1 on). Back at the oldest picture asks the chat's app for older
    /// messages; the step is taken once they are in.
    func step(_ delta: Int) {
        guard var gallery else { return }
        if delta < 0, !gallery.position.hasPrevious {
            olderPictures()
            return
        }
        gallery.position = gallery.position.stepped(delta)
        self.gallery = gallery
    }

    /// Goes to the picture at `index` (a click in the strip).
    func select(_ index: Int) {
        guard var gallery else { return }
        gallery.position = ChatGalleryPosition(count: gallery.items.count, index: index)
        self.gallery = gallery
    }

    /// Asks the chat's app for messages before the oldest one shown, for the pictures in them.
    func olderPictures() {
        guard var gallery, let loadOlder = gallery.loadOlder, !gallery.loadingOlder, !gallery.reachedStart else { return }
        gallery.loadingOlder = true
        gallery.wantsOlder = true
        let owner = gallery.owner
        self.gallery = gallery
        Task { @MainActor [weak self] in
            let loaded = await loadOlder()
            // The new messages may still be on their way to the chat view; give them a moment before giving up.
            try? await Task.sleep(for: .milliseconds(loaded ? 600 : 0))
            guard let self, var gallery = self.gallery, gallery.owner == owner, gallery.loadingOlder else { return }
            gallery.loadingOlder = false
            gallery.wantsOlder = false
            // Nothing older came, or no pictures in it: the start of the chat's media is reached.
            gallery.reachedStart = !loaded || gallery.position.index == 0
            self.gallery = gallery
        }
    }
}

extension EnvironmentValues {
    /// Where a chat's video or a picture goes big: the stage of the window or the notch's panel; nil on a notch card.
    @Entry var chatMediaStage: ChatMediaStage?
    /// Opens the chat's pictures at the one with this file, at this point of its video (a bubble's video that is
    /// enlarged); false when the file is not one of them, or nothing opens galleries here.
    @Entry var chatGalleryOpener: ((URL, CMTime) -> Bool)? = nil
}

extension View {
    /// Lets the chats in this window show their videos and photos over all of it. Add it once, at the window's root.
    func chatMediaStage(_ stage: ChatMediaStage) -> some View {
        environment(\.chatMediaStage, stage)
            .overlay { ChatMediaStageOverlay(stage: stage) }
    }
}

/// The notch's panel with a stage for pictures. It is closed with the panel, so a picture never waits for the next time.
struct NotchPanelStage<Content: View>: View {
    @StateObject private var stage = ChatMediaStage(playsVideos: false)
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .chatMediaStage(stage)
            .onDisappear { stage.close() }
    }
}

private struct ChatMediaStageOverlay: View {
    @ObservedObject var stage: ChatMediaStage

    var body: some View {
        ZStack {
            if stage.gallery != nil {
                ChatMediaGallery(stage: stage)
                    .transition(.opacity)
            } else if let video = stage.video {
                ChatVideoStageView(video: video, onClose: stage.close)
                    .id(video.id)
                    .transition(.opacity)
            } else if let photo = stage.photo {
                ImageModal(url: photo.url, preview: photo.preview, name: photo.name, fills: true,
                           onClose: stage.close,
                           onOpen: { stage.close(); photo.open() })
                    .id(photo.id)
                    .transition(.opacity)
            }
        }
        .clipped()
    }
}

/// The video itself over the window or panel: the system's player with its controls, and buttons to exit full screen and to close
/// (Escape closes too).
struct ChatVideoStageView: View {
    let video: ChatMediaStage.Video
    let onClose: () -> Void
    /// ← and → step through a gallery around the video (`ChatMediaGallery`); nil on a video of its own.
    var onStep: ((Int) -> Void)? = nil
    /// Waits for a file still coming in and says so when it cannot be played (`ChatVideoPlayback`).
    @StateObject private var playback: ChatVideoPlayback

    init(video: ChatMediaStage.Video, onClose: @escaping () -> Void, onStep: ((Int) -> Void)? = nil) {
        self.video = video
        self.onClose = onClose
        self.onStep = onStep
        _playback = StateObject(wrappedValue: ChatVideoPlayback(url: video.url))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            switch playback.phase {
            case .ready:
                StagePlayer(player: playback.player)
                    .accessibilityLabel(video.name)
            case .loading:
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(tr("card.video.loading"))
            case .failed:
                ChatVideoFailure(url: video.url, retry: playback.retry)
            }
            HStack(spacing: NookTheme.Spacing.xs) {
                stageButton("arrow.down.right.and.arrow.up.left",
                            label: tr("card.video.exitFullScreen"),
                            action: onClose)
                stageButton("xmark", label: tr("button.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(NookTheme.Spacing.md)
        }
        .onAppear { playback.start(at: video.time) }
        .onDisappear {
            playback.stop()
        }
        .onWindowKeyDown(enabled: onStep != nil) { event in
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return false }
            switch event.keyCode {
            case 123: onStep?(-1); return true
            case 124: onStep?(1); return true
            default: return false
            }
        }
    }

    private func stageButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        MediaOverlayButton(symbol, label: label, size: .medium, action: action)
    }
}

/// The system's player at the size of the window, the picture whole.
private struct StagePlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        // Its own full screen would take the whole display, also out of a split screen: the stage's button does it.
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
