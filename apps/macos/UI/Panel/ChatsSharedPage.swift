import SwiftUI

/// What a chat's info and its "Media, links and docs" page read, for every chat app: the messages Nook holds of the
/// chat (its inbox) together with every older one its archive keeps, so the page goes back past what the chat shows.
@MainActor
enum ChatSharedLoader {
    /// At most this many messages that shared something are read from the archive: years of a busy group.
    static let limit = 3_000

    static func load(_ id: String, capture: ChatCaptureService) async -> ChatSharedItems {
        let held = capture.inbox.threads[id]?.messages ?? []
        let stored = await ChatArchive.shared?.read { $0.shared(id, limit: limit) } ?? []
        // The inbox's copy first: it may already have the file a bridge fetched since it was written.
        let heldIDs = Set(held.map(\.id))
        let items = ChatSharedItems(held + stored.filter { !heldIDs.contains($0.id) })
        return items
    }
}

/// "Media, links and docs" of a chat, inside its info: the photos, videos and GIFs in a grid by month, the links with
/// their page's title and picture, and the documents with their first page. A click opens one (Quick Look, the browser,
/// or the chat's app for a file Nook does not have). The same for every chat app.
struct ChatsSharedPage: View {
    let entry: ChatsEntry
    let items: ChatSharedItems
    @Binding var section: ChatSharedItems.Section
    /// The chat's app keeps older messages than Nook has (`ChatCaptureService.canLoadOlder`).
    let canLoadOlder: Bool
    /// Brings in older messages from the chat's app and reads the items again; false when none came.
    let loadOlder: () async -> Bool
    /// Opens a message's file (`AppModel.openChatFile`); the chat shows a failure.
    let open: (InboxMessage) -> Void
    /// A file Nook does not have yet, asked of the chat's app as its tile comes into view (`AppModel.sharedChatFile`):
    /// also one of a message months back. Nil while it has not come.
    let fetch: (InboxMessage) async -> URL?
    let back: () -> Void

    @State private var loadingOlder = false
    private var appName: String { MessagingApps.app(id: entry.app)?.name ?? entry.app }

    var body: some View {
        VStack(spacing: 0) {
            bar
            NookDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.lg) {
                    switch section {
                    case .media: mediaGrid
                    case .links: linkList
                    case .docs: docList
                    }
                    footer
                }
                .padding(NookTheme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(section)
        }
    }

    private var bar: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            PanelBackButton(action: back)
            Spacer(minLength: 0)
            NookTabBar(items: ChatSharedItems.Section.allCases.map { NookTabBar.Item(value: $0, title: Self.title($0)) },
                       selected: section,
                       onSelect: { picked in withAnimation(NookTheme.reveal) { section = picked } },
                       segmented: true)
            Spacer(minLength: 0)
            // As wide as the back button, so the tabs sit in the middle.
            Color.clear.frame(width: 24, height: 24)
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.vertical, NookTheme.Spacing.sm)
    }

    static func title(_ section: ChatSharedItems.Section) -> String {
        switch section {
        case .media: return tr("chats.shared.media")
        case .links: return tr("chats.shared.links")
        case .docs: return tr("chats.shared.docs")
        }
    }

    // MARK: Media

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: NookTheme.Spacing.xxs), count: 4)

    @ViewBuilder
    private var mediaGrid: some View {
        if items.media.isEmpty {
            empty(.media)
        } else {
            ForEach(Array(months(items.media, date: \.date).enumerated()), id: \.offset) { _, month in
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    monthTitle(month.title)
                    LazyVGrid(columns: Self.columns, spacing: NookTheme.Spacing.xxs) {
                        ForEach(month.items) { file in
                            ChatsSharedTile(file: file, fetch: fetch) { message in open(message) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Links

    @ViewBuilder
    private var linkList: some View {
        if items.links.isEmpty {
            empty(.links)
        } else {
            ForEach(Array(months(items.links, date: \.date).enumerated()), id: \.offset) { _, month in
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    monthTitle(month.title)
                    VStack(spacing: 0) {
                        ForEach(month.items) { link in
                            ChatsSharedLinkRow(link: link, who: who(link.message), when: Self.day(link.date))
                        }
                    }
                    .padding(NookTheme.Spacing.xxs)
                    .roundedBackground(NookTheme.smoke, radius: NookTheme.Radius.card)
                }
            }
        }
    }

    // MARK: Docs

    @ViewBuilder
    private var docList: some View {
        if items.docs.isEmpty {
            empty(.docs)
        } else {
            ForEach(Array(months(items.docs, date: \.date).enumerated()), id: \.offset) { _, month in
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    monthTitle(month.title)
                    VStack(spacing: 0) {
                        ForEach(month.items) { file in
                            ChatsSharedDocRow(file: file, who: who(file.message), when: Self.day(file.date)) {
                                open(file.message)
                            }
                        }
                    }
                    .padding(NookTheme.Spacing.xxs)
                    .roundedBackground(NookTheme.smoke, radius: NookTheme.Radius.card)
                }
            }
        }
    }

    // MARK: Parts

    private func monthTitle(_ title: String) -> some View {
        Text(title)
            .font(NookTheme.TextStyle.label)
            .foregroundStyle(NookTheme.textSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func empty(_ section: ChatSharedItems.Section) -> some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            Image(icon: section == .media ? "photo.on.rectangle" : section == .links ? "link" : "doc")
                .font(NookTheme.font(22, .regular))
                .foregroundStyle(NookTheme.textTertiary)
            Text(tr("chats.shared.empty." + section.rawValue))
                .font(NookTheme.TextStyle.strong)
                .foregroundStyle(NookTheme.paper)
            Text(tr("chats.shared.emptyHint", appName))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, NookTheme.Spacing.xxxl)
    }

    /// How many there are, and going further back in the chat's app while it keeps older messages than Nook has.
    private var footer: some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            if items.count(section) > 0 {
                Text(tr("chats.shared.count." + section.rawValue, items.count(section)))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
            }
            if canLoadOlder {
                Button(action: older) {
                    HStack(spacing: NookTheme.Spacing.xs) {
                        if loadingOlder {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(icon: "clock.arrow.circlepath")
                                .font(NookTheme.font(11, .semibold))
                        }
                        Text(tr("chats.shared.older", appName))
                            .font(NookTheme.TextStyle.label)
                    }
                    .foregroundStyle(NookTheme.textSecondary)
                    .padding(.horizontal, NookTheme.Spacing.md)
                    .padding(.vertical, NookTheme.Spacing.xs)
                    .cardBackground(NookTheme.outlineFill, stroke: NookTheme.outlineStroke, radius: NookTheme.Radius.pill)
                }
                .buttonStyle(.nookPress)
                .disabled(loadingOlder)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, NookTheme.Spacing.sm)
    }

    /// Older messages from the chat's app, a few batches at a time, then the page again.
    private func older() {
        loadingOlder = true
        Task {
            _ = await loadOlder()
            loadingOlder = false
        }
    }

    private func who(_ message: InboxMessage) -> String {
        if message.isMine { return tr("chat.you") }
        return message.sender.isEmpty ? entry.name : message.sender
    }

    private func months<Item>(_ list: [Item], date: (Item) -> Date) -> [(title: String, items: [Item])] {
        ChatSharedItems.months(list, date: date, thisMonth: tr("chats.shared.thisMonth")) { when, withYear in
            Self.formatter(withYear ? "LLLLyyyy" : "LLLL").string(from: when).localizedCapitalized
        }
    }

    static func day(_ date: Date) -> String { formatter("dMMMyyyy").string(from: date) }

    private static var formatters: [String: DateFormatter] = [:]

    /// In the language Nook speaks, made again when that changes.
    private static func formatter(_ template: String) -> DateFormatter {
        let language = I18n.shared.currentLanguage.rawValue
        let key = language + "|" + template
        if let kept = formatters[key] { return kept }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language)
        formatter.setLocalizedDateFormatFromTemplate(template)
        formatters[key] = formatter
        return formatter
    }
}

/// A photo, video or GIF in the grid: square, its picture filling it; a video says how long it is. While the file is not
/// on this Mac the tile shows what it is and asks the chat's app for it once it comes near the view, so scrolling back
/// months fills in as you go; a click opens it (fetched first when it has not come yet).
struct ChatsSharedTile: View {
    let file: ChatSharedItems.File
    let fetch: (InboxMessage) async -> URL?
    /// Opens the message, with the file this tile fetched when its message had none.
    let action: (InboxMessage) -> Void
    @State private var image: NSImage?
    @State private var hovering = false
    /// The tile is in view or within a screen of it: only then is its file asked for.
    @State private var near = false
    /// The file the chat's app gave since the page opened, for a message that had none on this Mac.
    @State private var fetched: URL?

    private var kind: ChatMedia.Kind { file.media.shownKind }

    /// The file on this Mac: the message's own, else the one fetched for this tile.
    private var fileURL: URL? { file.media.url ?? fetched }

    /// The message with the file fetched for it, so opening it needs no second fetch.
    private var message: InboxMessage {
        guard file.media.url == nil, let fetched else { return file.message }
        var message = file.message
        message.media?.path = fetched.path
        return message
    }

    /// The picture when it was decoded before (in the chat, or the last time this page was open): shown at once.
    private var cached: NSImage? {
        guard let url = file.media.path.map({ URL(fileURLWithPath: $0) }) ?? fetched else { return nil }
        return kind == .video ? ChatFileThumbnails.shared.cached(url) : ChatMediaImages.cached(url, side: ChatsSharedTile.side)
    }

    /// The pixels a tile's picture is decoded at: twice the largest tile, for a Retina screen.
    static let side: CGFloat = 240

    var body: some View {
        Button { action(message) } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = image ?? cached {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                    } else {
                        ZStack {
                            NookTheme.smoke
                            Image(icon: kind.symbol)
                                .font(NookTheme.font(14, .regular))
                                .foregroundStyle(NookTheme.textTertiary)
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) { badge }
                .overlay { if hovering { NookTheme.paper.opacity(0.08) } }
                .clipped()
                .roundedClip(NookTheme.Radius.chip)
                .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .accessibilityLabel(file.media.label)
        .chatNearView($near)
        .task(id: near) {
            guard near, file.media.url == nil, fetched == nil else { return }
            fetched = await fetch(file.message)
        }
        .task(id: fileURL) { await load() }
    }

    @ViewBuilder
    private var badge: some View {
        if kind == .video || kind == .gif {
            HStack(spacing: NookTheme.Spacing.xxs) {
                Image(icon: kind == .video ? "play.fill" : "play.square.stack")
                    .font(NookTheme.font(8, .bold))
                if kind == .video, let seconds = file.media.seconds, seconds > 0 {
                    Text(ChatCall.clock(seconds))
                        .font(NookTheme.mono(9, .semibold))
                } else if kind == .gif {
                    Text(tr("chat.media.gif"))
                        .font(NookTheme.font(9, .bold))
                }
            }
            .foregroundStyle(NookTheme.onPrimary)
            .padding(.horizontal, NookTheme.Spacing.xs)
            .padding(.vertical, NookTheme.Spacing.xxs)
            .roundedBackground(NookTheme.primary.opacity(0.85), radius: NookTheme.Radius.chip)
            .padding(NookTheme.Spacing.xs)
        }
    }

    private func load() async {
        guard let url = fileURL else { image = nil; return }
        switch kind {
        case .video:
            image = await ChatFileThumbnails.shared.image(url, kind: .video)
        default:
            image = await ChatMediaImages.load(url, side: Self.side)
        }
    }
}

/// A link that was shared: its page's picture and title as far as the page says, the address, and who shared it when.
struct ChatsSharedLinkRow: View {
    let link: ChatSharedItems.Link
    let who: String
    let when: String
    @State private var preview: ChatLinkPreviews.Preview?
    @State private var hovering = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(link.url)
        } label: {
            HStack(spacing: NookTheme.Spacing.md) {
                picture
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    // The page's own title over its address; the address alone while the page says none.
                    if let title = preview?.title, !title.isEmpty {
                        Text(title)
                            .font(NookTheme.TextStyle.control)
                            .foregroundStyle(NookTheme.paper)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Text(ChatFormat.shortLink(link.url))
                        .font(NookTheme.TextStyle.control)
                        .foregroundStyle(NookTheme.blue)
                        .lineLimit(1)
                    Text(who + " · " + when)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(NookTheme.Spacing.sm)
            .hoverRowFill($hovering, radius: NookTheme.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .contextMenu {
            Button { NSWorkspace.shared.open(link.url) } label: { Label(tr("chats.shared.openLink"), icon: "safari") }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.url.absoluteString, forType: .string)
            } label: { Label(tr("chats.shared.copyLink"), icon: "doc.on.doc") }
        }
        .nookTip(link.url.absoluteString)
        .task(id: link.url) {
            preview = ChatLinkPreviews.shared.cached(link.url)
            if preview == nil { preview = await ChatLinkPreviews.shared.preview(link.url) }
        }
    }

    private var picture: some View {
        ZStack {
            NookTheme.graphite
            if let image = preview?.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                Image(icon: ChatFormat.isVideoPage(link.url) ? "play.rectangle" : "link")
                    .font(NookTheme.font(14, .regular))
                    .foregroundStyle(NookTheme.textSecondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipped()
        .roundedClip(NookTheme.Radius.control)
    }
}

/// A document or sound file that was shared: its first page (or kind), its name, and who shared it when.
struct ChatsSharedDocRow: View {
    let file: ChatSharedItems.File
    let who: String
    let when: String
    let action: () -> Void
    @State private var thumbnail: NSImage?
    @State private var hovering = false

    private var name: String {
        if let name = file.media.name, !name.isEmpty { return name }
        if let path = file.media.path { return (path as NSString).lastPathComponent }
        return file.media.label
    }

    private var details: String {
        var parts = [who, when]
        if let url = file.media.url,
           let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber {
            parts.append(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))
        }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty { parts.append(ext.uppercased()) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.md) {
                ZStack {
                    NookTheme.graphite
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                    } else {
                        Image(icon: file.media.shownKind == .audio ? "music.note" : "doc.text")
                            .font(NookTheme.font(14, .regular))
                            .foregroundStyle(NookTheme.textSecondary)
                    }
                }
                .frame(width: 36, height: 44)
                .clipped()
                .roundedClip(NookTheme.Radius.chip)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(name)
                        .font(NookTheme.TextStyle.control)
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                    Text(details)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if file.media.url == nil {
                    Image(icon: "arrow.down.circle")
                        .font(NookTheme.font(13, .regular))
                        .foregroundStyle(NookTheme.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(NookTheme.Spacing.sm)
            .hoverRowFill($hovering, radius: NookTheme.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .task(id: file.media.path) {
            guard let url = file.media.url, file.media.shownKind == .file else { return }
            thumbnail = await ChatFileThumbnails.shared.image(url, kind: .file)
        }
    }
}
