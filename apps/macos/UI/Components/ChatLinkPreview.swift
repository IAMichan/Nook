import SwiftUI
import AVKit
import ImageIO
import LinkPresentation
import UniformTypeIdentifiers

/// A web address in a chat message, shown under its text the way chat apps show one, the same in every app: a picture
/// or a GIF as itself, a video that plays in the bubble, a sound file with its player, and any other page as a card with
/// its picture, title and site (with a play mark for a YouTube, Vimeo, TikTok or Instagram reel link). A click on a card
/// opens the page. While its preview loads the card keeps room for its picture, so the chat does not move when it comes;
/// a page without one shows a slim line with the site.
struct ChatLinkPreview: View {
    let url: URL
    let fromMe: Bool

    var body: some View {
        switch ChatFormat.linkKind(url) {
        case .image: ChatRemotePicture(url: url)
        case .video: VideoTile(url: url, poster: nil, name: url.lastPathComponent)
        case .audio: ChatAudioView(url: url, seconds: nil, name: url.lastPathComponent, fromMe: fromMe)
        case .page: ChatLinkCard(url: url)
        }
    }
}

/// A page's card: its picture on top, then its site and its title.
private struct ChatLinkCard: View {
    static let width: CGFloat = 280

    let url: URL
    @State private var preview: ChatLinkPreviews.Preview?
    @State private var hovering = false
    @Environment(\.chatMediaLive) private var live

    init(url: URL) {
        self.url = url
        // A preview fetched before (scrolled past, another chat) is there in the first frame, at its own size.
        _preview = State(initialValue: ChatLinkPreviews.shared.cached(url))
    }

    private var host: String {
        var host = url.host ?? url.absoluteString
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        return host
    }

    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: { card }
            .buttonStyle(.nookPlain)
            .onHover { hovering = $0 }
            .animation(NookTheme.hover, value: hovering)
            .nookTip(url.absoluteString)
            .accessibilityLabel((preview?.title).map { "\($0), \(host)" } ?? host)
            // Fetched once its message comes near view, not for every link in the history at once.
            .task(id: live ? url : nil) {
                guard live, preview == nil else { return }
                preview = await ChatLinkPreviews.shared.preview(url)
            }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            picture
            caption
        }
        // Its usual width, narrower in a narrow chat so it stays inside its bubble.
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minWidth: 0, idealWidth: Self.width, maxWidth: Self.width)
        .background(NookTheme.ink.opacity(hovering ? 0.45 : 0.32))
        .roundedClip(NookTheme.Radius.card)
        .roundedStrokeBorder(NookTheme.hairline, radius: NookTheme.Radius.card)
        .contentShape(Rectangle())
    }

    /// The page's picture, 16:9, with a play mark for a video page. Its room is kept while the preview loads: most
    /// pages have one, and a card that grew by its picture pushed the chat around it.
    @ViewBuilder
    private var picture: some View {
        if preview == nil {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .accessibilityHidden(true)
        } else if let image = preview?.image {
            ZStack {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                if ChatFormat.isVideoPage(url) { playMark }
            }
        }
    }

    private var playMark: some View {
        MediaOverlayGlyph("play.fill", size: .play)
            .accessibilityHidden(true)
    }

    /// The site with its icon, and the page's title under it.
    private var caption: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            HStack(spacing: NookTheme.Spacing.xs) {
                SiteIcon(domain: url.host, fallback: "link", tint: NookTheme.textTertiary, size: 12)
                Text(host)
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
                    .lineLimit(1)
            }
            if let title = preview?.title, !title.isEmpty {
                Text(title)
                    .font(NookTheme.TextStyle.strong)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.vertical, NookTheme.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A picture a message links to, fetched once into Nook's caches and then shown as a photo (or a GIF that plays); a
/// click enlarges it and a second click shrinks it back to its normal size. A slim line with its site stands in while
/// it loads and when it cannot be fetched.
private struct ChatRemotePicture: View {
    let url: URL
    @State private var file: URL?
    @State private var failed = false
    @State private var enlarged = false
    @State private var hovering = false
    @Environment(\.chatMediaLive) private var live

    /// The picture decoded at a bubble's size, off the main thread (`ChatMediaImages.load`).
    @State private var image: NSImage?

    init(url: URL) {
        self.url = url
        // Fetched and decoded before: the picture shows in the first frame, not a tile of another size first.
        let file = ChatLinkPreviews.shared.cachedFile(url)
        _file = State(initialValue: file)
        _image = State(initialValue: file.flatMap { ChatMediaImages.cached($0) })
    }

    private var label: String {
        enlarged ? tr("button.shrink") : tr("button.enlarge")
    }

    private func normalSize(for image: NSImage) -> CGSize {
        guard image.size.width > 0, image.size.height > 0 else {
            return CGSize(width: PhotoButton.maxWidth, height: PhotoButton.maxHeight)
        }
        let scale = min(PhotoButton.maxWidth / image.size.width, PhotoButton.maxHeight / image.size.height)
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    var body: some View {
        Group {
            if let file, ChatMediaImages.isAnimated(file) {
                ChatGIFView(url: file, name: url.lastPathComponent)
            } else if file != nil, let image {
                let size = enlarged
                    ? ImageAttachment.enlargedSize(for: image, maxWidth: 520, maxHeight: 420, minEdge: 380)
                    : normalSize(for: image)
                Button {
                    withAnimation(NookTheme.reveal) { enlarged.toggle() }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: size.width, maxHeight: size.height)
                            .roundedClip(NookTheme.Radius.card)
                        if hovering || enlarged {
                            ChatPictureSizeBadge(enlarged: enlarged)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
                .onHover { hovering = $0 }
                .contextMenu {
                    Button {
                        withAnimation(NookTheme.reveal) { enlarged.toggle() }
                    } label: {
                        Label(label, icon: enlarged ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    Button { NSWorkspace.shared.open(url) } label: {
                        Label(tr("card.attachment.open"), icon: "arrow.up.forward.app")
                    }
                }
                .accessibilityLabel("\(label): \(url.lastPathComponent)")
            } else if failed {
                ChatLinkCard(url: url)
            } else {
                NookTheme.shape(NookTheme.Radius.card)
                    .fill(NookTheme.ink.opacity(0.3))
                    .fittedMedia(CGSize(width: PhotoButton.maxWidth, height: PhotoButton.maxHeight * 0.75))
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .task(id: live ? url : nil) {
            guard live, image == nil, !failed else { return }
            let fetched: URL?
            if let file { fetched = file } else { fetched = await ChatLinkPreviews.shared.file(url) }
            guard !Task.isCancelled else { return }
            guard let fetched else {
                failed = true
                return
            }
            if ChatMediaImages.isAnimated(fetched) {
                file = fetched
                return
            }
            let decoded = await ChatMediaImages.load(fetched)
            guard !Task.isCancelled else { return }
            image = decoded
            file = fetched
            failed = decoded == nil
        }
    }
}

/// What Nook knows of the links in chats: each page's title and picture, and the pictures links point at, fetched once
/// and kept on disk (`ChatPictureDisk`), so a chat opened again, also after a restart, shows its cards at once. Only
/// addresses that are in a message near view (or among a chat's newest, `ChatMediaWarmup`) are asked. A page is read the
/// quick way first (`LinkMetadata`: a video site's oEmbed answer, else the page's `<head>`), and only when that says
/// nothing by `LPMetadataProvider`, which loads the whole page and often took seconds. The previews stay in memory up
/// to `previewBytes` of pictures, decoded at the card's size, and go when macOS runs low on memory.
@MainActor
final class ChatLinkPreviews {
    static let shared = ChatLinkPreviews()

    struct Preview {
        var title: String?
        var image: NSImage?
    }

    private final class Box {
        let preview: Preview
        init(_ preview: Preview) { self.preview = preview }
    }

    /// The pictures of the cards, at most this many bytes decoded.
    private static let previewBytes = 24 * 1024 * 1024
    /// A card's picture in pixels on its longest side: twice the card's width, for a Retina screen.
    nonisolated private static let previewPixels: CGFloat = 560
    /// How long a preview kept on disk is shown before its page is asked again (a title may change).
    nonisolated private static let keptFor: TimeInterval = 14 * 24 * 3600
    /// How long the quick route may take before the full page load is tried instead.
    nonisolated private static let quickTimeout: TimeInterval = 6
    /// How sites see Nook asking: as the link preview it is, as chat apps' own previews ask. Sites answer a preview
    /// bot with the page and its tags, where a browser first gets a cookie wall (nu.nl, AD) or a page filled by script.
    nonisolated private static let userAgent = "Mozilla/5.0 (compatible; NookLinkPreview/1.0; bot)"

    private let previews: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.totalCostLimit = previewBytes
        return cache
    }()
    private var loading: [URL: Task<Preview, Never>] = [:]
    private var files: [URL: URL] = [:]
    /// Links whose picture was looked for on disk this launch: a card asks on every draw, the disk once.
    private var looked: Set<URL> = []
    private var fetching: [URL: Task<URL?, Never>] = [:]

    /// The largest picture a link may bring in.
    nonisolated private static let maxBytes = 12_000_000

    private init() {
        MemoryPressure.shared.register("chatLinkPreviews", emptying: previews)
    }

    /// The preview when it was fetched before and is still in memory, without fetching it.
    func cached(_ url: URL) -> Preview? { previews.object(forKey: url as NSURL)?.preview }

    /// Whether the preview is in memory, or being fetched.
    func isKnown(_ url: URL) -> Bool { cached(url) != nil || loading[url] != nil }

    /// The picture a link points at when it was fetched before (also on an earlier launch), without fetching it.
    func cachedFile(_ url: URL) -> URL? {
        if let known = files[url] {
            if FileManager.default.fileExists(atPath: known.path) { return known }
            files[url] = nil
            return nil
        }
        guard looked.insert(url).inserted else { return nil }
        let destination = Self.destination(url)
        guard FileManager.default.fileExists(atPath: destination.path) else { return nil }
        files[url] = destination
        return destination
    }

    func preview(_ url: URL) async -> Preview {
        if let known = previews.object(forKey: url as NSURL) { return known.preview }
        if let running = loading[url] { return await running.value }
        let task = Task<Preview, Never> { await Self.fetch(url) }
        loading[url] = task
        let preview = await task.value
        loading[url] = nil
        previews.setObject(Box(preview), forKey: url as NSURL, cost: preview.image.map(DecodedImage.cost) ?? 0)
        return preview
    }

    /// The preview from disk, else from the web: the quick way, then the full page load when that said nothing.
    private static func fetch(_ url: URL) async -> Preview {
        let key = "link-" + LinkMetadata.stableKey("preview|" + url.absoluteString)
        if let stored = await Task.detached(priority: .userInitiated, operation: { stored(key) }).value { return stored }
        let page = await withDeadline(quickTimeout) { await quickPage(url) } ?? LinkMetadata.Page()
        var image: NSImage?
        if let address = page.image { image = await picture(address) }
        if image == nil, let thumbnail = LinkMetadata.youTubeThumbnail(url), thumbnail != page.image {
            image = await picture(thumbnail)
        }
        var preview = Preview(title: page.title, image: image)
        if preview.title == nil, preview.image == nil { preview = await fullPage(url) }
        // Only what was found is kept: a site that did not answer (offline, down) is asked again next time.
        if preview.title != nil || preview.image != nil { store(preview, key: key) }
        return preview
    }

    /// What a video site's oEmbed answer says (with a YouTube video's own picture when it names none), else what the
    /// page's `<head>` says.
    nonisolated private static func quickPage(_ url: URL) async -> LinkMetadata.Page {
        if let endpoint = LinkMetadata.oEmbed(url) {
            var page = LinkMetadata.Page()
            if let (data, response) = try? await ConnectorHTTP.session.data(for: request(endpoint)), succeeded(response) {
                page = LinkMetadata.parseOEmbed(data)
            }
            if page.image == nil { page.image = LinkMetadata.youTubeThumbnail(url) }
            if !page.isEmpty { return page }
        }
        guard let (bytes, response) = try? await ConnectorHTTP.session.bytes(for: request(url)), succeeded(response) else {
            return LinkMetadata.Page()
        }
        defer { bytes.task.cancel() }
        // A cookie wall's title is not the page's: the full page load reads it instead.
        if let landed = response.url, LinkMetadata.isConsentWall(landed) { return LinkMetadata.Page() }
        // A PDF or a download is no page with tags.
        if let type = response.mimeType?.lowercased(), !type.contains("html") { return LinkMetadata.Page() }
        var data = Data()
        data.reserveCapacity(64 * 1024)
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count % 16_384 == 0, data.count >= LinkMetadata.headBytes || LinkMetadata.hasHead(data) { break }
            }
        } catch {}
        return LinkMetadata.parse(LinkMetadata.text(data), base: response.url ?? url)
    }

    /// The page as `LPMetadataProvider` loads it: slow, but it also reads pages that fill their tags by script.
    private static func fullPage(_ url: URL) async -> Preview {
        let provider = LPMetadataProvider()
        provider.timeout = 10
        guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return Preview() }
        let title = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var image: NSImage?
        if let provider = metadata.imageProvider ?? metadata.iconProvider {
            image = await Self.image(from: provider)
        }
        return Preview(title: title?.isEmpty == true ? nil : title, image: image)
    }

    /// A page's picture, decoded at the card's size; nil when it cannot be fetched or is too large.
    nonisolated private static func picture(_ address: URL) async -> NSImage? {
        guard let (data, response) = try? await ConnectorHTTP.session.data(for: request(address, timeout: 8)),
              succeeded(response), data.count <= maxBytes else { return nil }
        return DecodedImage.image(data, maxPixel: previewPixels)
    }

    nonisolated private static func request(_ url: URL, timeout: TimeInterval = quickTimeout) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/json;q=0.9,image/*;q=0.8,*/*;q=0.5",
                         forHTTPHeaderField: "Accept")
        return request
    }

    nonisolated private static func succeeded(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
    }

    /// `operation`'s answer, or nil when it takes longer than `seconds` (it is then cancelled).
    nonisolated private static func withDeadline<T: Sendable>(_ seconds: TimeInterval,
                                                              _ operation: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: On disk

    private struct Note: Codable {
        var title: String?
        var image: Bool
        var at: Date
    }

    /// The preview kept under `key`, when it is there and not too old. Read off the main thread.
    nonisolated private static func stored(_ key: String) -> Preview? {
        guard let data = ChatPictureDisk.note(key, ext: "link"),
              let note = try? JSONDecoder().decode(Note.self, from: data),
              Date().timeIntervalSince(note.at) < keptFor else { return nil }
        var preview = Preview(title: note.title)
        if note.image {
            // Its picture went (the folder was trimmed): fetched again.
            guard let image = ChatPictureDisk.image(key) else { return nil }
            preview.image = image
        }
        return preview
    }

    private static func store(_ preview: Preview, key: String) {
        if let image = preview.image { ChatPictureDisk.store(image, key: key) }
        let note = Note(title: preview.title, image: preview.image != nil, at: Date())
        if let data = try? JSONEncoder().encode(note) { ChatPictureDisk.storeNote(data, key: key, ext: "link") }
    }

    /// Where the picture a link points at is kept: the same file on every launch.
    private static func destination(_ url: URL) -> URL {
        ChatMedia.destination(key: "link-" + LinkMetadata.stableKey(url.absoluteString),
                              name: url.lastPathComponent.isEmpty ? "picture" : url.lastPathComponent)
    }

    /// The picture a link points at, as a file on this Mac; nil when it cannot be fetched or is too large.
    func file(_ url: URL) async -> URL? {
        if let known = cachedFile(url) { return known }
        if let running = fetching[url] { return await running.value }
        let destination = Self.destination(url)
        let task = Task<URL?, Never>.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: destination.path) { return destination }
            guard let (data, response) = try? await ConnectorHTTP.session.data(for: Self.request(url, timeout: 12)),
                  Self.succeeded(response), data.count <= Self.maxBytes,
                  CGImageSourceCreateWithData(data as CFData, nil).map(CGImageSourceGetCount) ?? 0 > 0 else { return nil }
            try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? data.write(to: destination, options: .atomic)) == nil ? nil : destination
        }
        fetching[url] = task
        let file = await task.value
        fetching[url] = nil
        if let file { files[url] = file }
        return file
    }

    private static func image(from provider: NSItemProvider) async -> NSImage? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data.flatMap { DecodedImage.image($0, maxPixel: previewPixels) })
            }
        }
    }
}

/// A frame of a video and how long it lasts, read once per video: a video whose app sent no picture of it still shows
/// what it is. A file still coming in is waited for (`ChatVideoAsset`); one that still gave no frame is asked again a
/// while later rather than never, so a video that came in late gets its picture too.
@MainActor
enum ChatVideoStills {
    struct Still {
        var image: NSImage?
        var seconds: Double?
    }

    /// How long a video that gave no frame is left alone before it is tried again.
    private static let retry: TimeInterval = 30

    private final class Box {
        let still: Still
        init(_ still: Still) { self.still = still }
    }

    /// The stills made, up to 32 MB of pictures (a 640-pixel still is about 1.6 MB); one that went is read back from disk.
    private static let stills: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.totalCostLimit = 32 * 1024 * 1024
        MemoryPressure.shared.register("chatVideoStills", emptying: cache)
        return cache
    }()
    private static var failed: [URL: Date] = [:]
    /// The stills being made, by video: the bubble and the warm-up of its chat (`ChatMediaWarmup`) share one.
    private static var making: [URL: Task<Still, Never>] = [:]

    /// The still when it was made before, without making it: a bubble shows it in its first frame.
    static func cached(_ url: URL) -> Still? { stills.object(forKey: url as NSURL)?.still }

    static func still(_ url: URL) async -> Still {
        if let known = cached(url) { return known }
        if let running = making[url] { return await running.value }
        if let at = failed[url], Date().timeIntervalSince(at) < retry { return Still() }
        let task = Task { await make(url) }
        making[url] = task
        let still = await task.value
        making[url] = nil
        if still.image == nil {
            if !Task.isCancelled { failed[url] = Date() }
        } else {
            stills.setObject(Box(still), forKey: url as NSURL, cost: still.image.map(DecodedImage.cost) ?? 0)
            failed[url] = nil
        }
        return still
    }

    /// The still from disk when it was made on an earlier launch (`ChatPictureDisk`), else from the video itself.
    private static func make(_ url: URL) async -> Still {
        let stored = ChatPictureDisk.key(url, variant: "still-640", always: true)
        if let stored, let image = await Task.detached(priority: .userInitiated, operation: { ChatPictureDisk.image(stored) }).value {
            return Still(image: image, seconds: ChatPictureDisk.seconds(stored))
        }
        guard let asset = await ChatVideoAsset.load(url) else { return Still() }
        let seconds = try? await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let at = CMTime(seconds: min(0.5, (seconds ?? 1) / 2), preferredTimescale: 600)
        let image = (try? await generator.image(at: at).image).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        let still = Still(image: image, seconds: seconds.flatMap { $0.isFinite ? $0 : nil })
        // Filed under the file as it is now: it may have grown while it was waited for.
        if let image, let settled = ChatPictureDisk.key(url, variant: "still-640", always: true) {
            ChatPictureDisk.store(image, key: settled, seconds: still.seconds)
        }
        return still
    }
}
