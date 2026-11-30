import SwiftUI

/// A chat's info, the same for every chat app: a click on the chat's name, its face or "Info" in its header opens it.
/// Who it is (their picture, name, number or username), calling them by voice or video in their app (or with FaceTime),
/// what was shared in the chat ("Media, links and docs", which opens `ChatsSharedPage` in its place), what their app
/// said of them (bio, number, address… a group's description and people), the groups you share with them, and what can
/// be done with the chat. Only what the app offers shows (`ChatAbilities`, `ChatCalls`).
struct ChatsInfoSheet: View {
    let entry: ChatsEntry
    @ObservedObject var capture: ChatCaptureService
    /// The chats you pinned in Nook: the row says at once whether this one is.
    @ObservedObject private var pins = ChatPins.shared
    /// Opens another chat (a group you share) in the Chats tab.
    let openChat: (String) -> Void
    /// Runs a change in the chat's app; the chat shows a failure.
    let run: (@escaping () async throws -> Void) -> Void
    /// Removing waits for a yes in the chat: from Nook only (false), or in its app too.
    let remove: (Bool) -> Void
    /// The chat is archived in its app: the chat closes.
    let afterArchive: () -> Void
    let close: () -> Void

    @State private var allGroups = false
    /// The info itself, or its "Media, links and docs" page on top of it.
    @State private var sharedOpen = false
    @State private var section: ChatSharedItems.Section = .media
    /// What was shared in the chat, read when the info opens; nil until then.
    @State private var shared: ChatSharedItems?
    private var app: AppModel { AppModel.shared }
    private var appName: String { MessagingApps.app(id: entry.app)?.name ?? entry.app }
    private var isGroup: Bool { entry.kind == .group || (entry.members?.count ?? 0) > 1 || entry.profile?.admins != nil }

    /// How many shared groups show before "Show all".
    private static let groupsShown = 3
    /// How many of the newest photos and videos the info shows under "Media, links and docs".
    private static let previewsShown = 4

    var body: some View {
        ZStack {
            if sharedOpen {
                ChatsSharedPage(entry: entry, items: shared ?? ChatSharedItems(), section: $section,
                                canLoadOlder: capture.canLoadOlder(entry.id), loadOlder: loadOlder,
                                open: openFile, fetch: { await app.sharedChatFile($0, in: entry) },
                                back: { sharedOpen = false })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                info
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: 360, height: sharedOpen ? 560 : nil, alignment: .top)
        .frame(maxHeight: 620)
        .animation(NookTheme.reveal, value: sharedOpen)
        .task(id: entry.id) { await reload() }
        .onChange(of: capture.inbox.threads[entry.id]?.messages.count) { _, _ in Task { await reload() } }
        // A file the chat's app brought for a message the chat holds (asked for by a tile): the page shows it.
        .onChange(of: filesHere) { _, _ in Task { await reload() } }
    }

    private var info: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xl) {
                identity
                actions
                sharedSection
                ChatInfoPanel(name: entry.name, members: ChatInfoButton.sorted(entry.members ?? [], admins: entry.profile?.admins),
                              profile: profileWithPhone, isGroup: isGroup, appName: appName, showsTitle: false,
                              showsNothing: false, face: { [thread = capture.inbox.threads[entry.id]] in thread?.face(ofMember: $0) })
                if !isGroup { commonGroups }
                chatActions
                dangerActions
            }
            .padding(NookTheme.Spacing.lg)
        }
    }

    /// How many of the chat's messages have their file on this Mac.
    private var filesHere: Int {
        capture.inbox.threads[entry.id]?.messages.reduce(0) { $0 + ($1.media?.path == nil ? 0 : 1) } ?? 0
    }

    private func reload() async {
        shared = await ChatSharedLoader.load(entry.id, capture: capture)
    }

    /// A few batches of older messages from the chat's app, as scrolling back brings them, then what they shared.
    private func loadOlder() async -> Bool {
        var any = false
        for _ in 0..<4 {
            guard await capture.loadOlder(entry.id) else { break }
            any = true
        }
        await reload()
        return any
    }

    private func openShared(_ picked: ChatSharedItems.Section) {
        section = picked
        sharedOpen = true
    }

    /// A shared file: on this Mac in Quick Look, else fetched first (also one only the archive still holds,
    /// `AppModel.sharedChatFile`) or shown in the chat's app (`AppModel.openChatFile`).
    private func openFile(_ message: InboxMessage) {
        run { [app, entry] in
            var message = message
            if message.media?.url == nil, let url = await app.sharedChatFile(message, in: entry) {
                message.media?.path = url.path
            }
            try await app.openChatFile(ChatBubble(message, time: ""), in: entry)
        }
    }

    /// The number the chat is known by shows as its number when its app gave none.
    private var profileWithPhone: ChatProfile {
        var profile = entry.profile ?? ChatProfile()
        if ChatProfile.text(profile.phone) == nil, !isGroup { profile.phone = app.chatPhone(entry) }
        return profile
    }

    private var subtitle: String {
        var parts: [String] = []
        if let phone = app.chatPhone(entry), !isGroup {
            parts.append(phone)
        } else if let username = ChatProfile.text(entry.profile?.username) {
            parts.append(username.hasPrefix("@") ? username : "@" + username)
        }
        parts.append(entry.account.map { appName + " · " + $0 } ?? appName)
        return parts.joined(separator: " · ")
    }

    private var identity: some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            ChatsFace(entry: entry, size: 84)
                .padding(.bottom, NookTheme.Spacing.xxs)
            Text(entry.name)
                .font(NookTheme.TextStyle.heading)
                .foregroundStyle(NookTheme.paper)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            if isGroup, let count = groupSize {
                Text(tr("chats.info.groupSize", count))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// A group's people, you included, as far as its app says.
    private var groupSize: Int? {
        if let members = entry.members, !members.isEmpty { return members.count + (members.contains(ChatMembership.me) ? 0 : 1) }
        return entry.profile?.memberCount.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Voice and video in the chat's app (where it calls), opening the app, and what was shared, as even tiles under the
    /// name; FaceTime beside them where the number or address is known.
    private var actions: some View {
        let calls = app.canCallChat(entry)
        return VStack(spacing: NookTheme.Spacing.sm) {
            HStack(spacing: NookTheme.Spacing.sm) {
                if calls {
                    ChatsInfoTile(symbol: "phone", title: tr("chats.call.voiceShort"), help: tr("chats.call.via", appName)) {
                        call(.voice)
                    }
                    ChatsInfoTile(symbol: "video", title: tr("chats.call.videoShort"), help: tr("chats.call.via", appName)) {
                        call(.video)
                    }
                }
                ChatsInfoTile(symbol: "photo.on.rectangle", title: tr("chats.shared.media"), help: tr("chats.shared.title")) {
                    openShared(.media)
                }
                ChatsInfoTile(symbol: "arrow.up.forward.app", title: appName, help: tr("chats.openApp", appName)) {
                    close()
                    app.openChatApp(entry.app)
                }
            }
            .frame(maxWidth: .infinity)
            if app.chatFaceTimeHandle(entry) != nil {
                HStack(spacing: NookTheme.Spacing.sm) {
                    Image(icon: "video")
                        .font(NookTheme.font(10, .semibold))
                        .foregroundStyle(NookTheme.textTertiary)
                    Text(tr("chats.call.faceTimeLine"))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                    Spacer(minLength: NookTheme.Spacing.xs)
                    ChatsInfoLink(title: tr("chats.call.voiceShort")) { call(.voice, faceTime: true) }
                    ChatsInfoLink(title: tr("chats.call.videoShort")) { call(.video, faceTime: true) }
                }
                .padding(.horizontal, NookTheme.Spacing.xs)
            }
        }
    }

    private func call(_ kind: ChatCallKind, faceTime: Bool = false) {
        close()
        app.startChatCall(entry, kind: kind, faceTime: faceTime)
    }

    /// "Media, links and docs": how many, and the newest photos and videos, as a chat app shows them in its info. A click
    /// on the row opens the page with all of them; a click on a picture opens that one.
    private var sharedSection: some View {
        ChatsInfoSection(title: tr("chats.shared.media")) {
            ChatsInfoRow(symbol: "photo.on.rectangle", title: tr("chats.shared.title"),
                         value: shared.map { "\($0.count)" }, chevron: true) {
                openShared(.media)
            }
            if let media = shared?.media, !media.isEmpty {
                HStack(spacing: NookTheme.Spacing.xs) {
                    ForEach(media.prefix(Self.previewsShown)) { file in
                        ChatsSharedTile(file: file, fetch: { await app.sharedChatFile($0, in: entry) }, action: openFile)
                    }
                    ForEach(0..<max(0, Self.previewsShown - media.count), id: \.self) { _ in
                        Color.clear.aspectRatio(1, contentMode: .fit)
                    }
                }
                .padding(.horizontal, NookTheme.Spacing.sm)
                .padding(.bottom, NookTheme.Spacing.sm)
            }
            if let shared, shared.links.count + shared.docs.count > 0 {
                HStack(spacing: NookTheme.Spacing.xs) {
                    if !shared.links.isEmpty {
                        ChatsInfoChip(symbol: "link", title: tr("chats.shared.count.links", shared.links.count)) {
                            openShared(.links)
                        }
                    }
                    if !shared.docs.isEmpty {
                        ChatsInfoChip(symbol: "doc", title: tr("chats.shared.count.docs", shared.docs.count)) {
                            openShared(.docs)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, NookTheme.Spacing.sm)
                .padding(.bottom, NookTheme.Spacing.sm)
            }
        }
    }

    /// The groups of the same app that list this person, from what Nook holds of every chat.
    @ViewBuilder
    private var commonGroups: some View {
        let threads = capture.inbox.threads.values.filter(capture.isShown)
        let groups = ChatCommonGroups.groups(with: entry.name, app: entry.app, in: Array(threads))
        if !groups.isEmpty {
            ChatsInfoSection(title: tr("chats.info.commonGroups", groups.count)) {
                ForEach(allGroups ? groups : Array(groups.prefix(Self.groupsShown)), id: \.id) { thread in
                    ChatsInfoGroupRow(entry: ChatsEntry.entry(thread), members: members(thread)) {
                        close()
                        openChat(thread.id)
                    }
                }
                if groups.count > Self.groupsShown {
                    ChatsInfoRow(symbol: allGroups ? "chevron.up" : "chevron.down",
                                 title: tr(allGroups ? "chats.info.showLess" : "chats.info.showAll")) {
                        withAnimation(NookTheme.reveal) { allGroups.toggle() }
                    }
                }
            }
        }
    }

    /// "Arjan, Noah, You".
    private func members(_ thread: InboxThread) -> String {
        (thread.members ?? []).map { $0 == ChatMembership.me ? tr("chat.you") : $0 }.joined(separator: ", ")
    }

    /// Pinning on top of Nook's list (every app), pin, mute and archive in the app where it lets Nook, and exporting
    /// the chat.
    @ViewBuilder
    private var chatActions: some View {
        let route = app.chatRoute(for: entry)
        let abilities = app.chatAbilities(route)
        let pinned = pins.isPinned(entry.id)
        ChatsInfoSection(title: tr("chats.info.settings")) {
            ChatsInfoRow(symbol: pinned ? "pin.slash" : "pin", title: tr(pinned ? "chats.unpin" : "chats.pin")) {
                pins.toggle(entry.id)
            }
            if let route, abilities.pin {
                ChatsInfoRow(symbol: abilities.pinned ? "pin.slash" : "pin",
                             title: tr(abilities.pinned ? "chats.unpinInApp" : "chats.pinInApp", appName)) {
                    run { try await app.setChatPinned(!abilities.pinned, route: route, name: entry.name) }
                }
            }
            if let route, abilities.mute {
                ChatsInfoRow(symbol: abilities.muted ? "bell" : "bell.slash",
                             title: tr(abilities.muted ? "chats.unmuteInApp" : "chats.muteInApp", appName)) {
                    run { try await app.setChatMuted(!abilities.muted, route: route, name: entry.name) }
                }
            }
            if let route, abilities.archive {
                ChatsInfoRow(symbol: "archivebox", title: tr("chats.archiveInApp", appName)) {
                    close()
                    run {
                        try await app.archiveChat(route: route, thread: app.chatThread(entry), name: entry.name)
                        afterArchive()
                    }
                }
            }
            if capture.inbox.threads[entry.id] != nil {
                ChatsInfoRow(symbol: "square.and.arrow.down", title: tr("chats.info.export")) {
                    close()
                    app.exportChat(entry)
                }
            }
        }
    }

    /// Blocking (in the app) and removing the chat, from Nook or in its app: apart, in red, at the bottom.
    @ViewBuilder
    private var dangerActions: some View {
        let route = app.chatRoute(for: entry)
        let abilities = app.chatAbilities(route)
        let removable = app.chatThread(entry) != nil
        if !isGroup || removable {
            ChatsInfoSection(title: nil) {
                // No chat app lets another app block or report someone: that stays in the app.
                if !isGroup {
                    ChatsInfoRow(symbol: "hand.raised", title: tr("chats.info.blockInApp", appName), tint: NookTheme.coral) {
                        close()
                        app.openChatApp(entry.app)
                    }
                }
                if removable {
                    ChatsInfoRow(symbol: "trash", title: tr("chats.remove"), tint: NookTheme.coral) {
                        close()
                        remove(false)
                    }
                    if route != nil, abilities.deleteChat {
                        ChatsInfoRow(symbol: "trash", title: tr("chats.deleteInApp", appName), tint: NookTheme.coral) {
                            close()
                            remove(true)
                        }
                    }
                }
            }
        }
    }
}

/// A part of a chat's info: a small heading over a card of rows, as Settings groups its rows.
private struct ChatsInfoSection<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            if let title {
                Text(title)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textSecondary)
                    .padding(.leading, NookTheme.Spacing.xs)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content() }
                .padding(NookTheme.Spacing.xxs)
                .cardBackground(NookTheme.smoke, stroke: NookTheme.line, radius: NookTheme.Radius.card)
        }
    }
}

/// One of the even tiles under a chat's name in its info: its icon over its name (call, video, media, the app).
private struct ChatsInfoTile: View {
    let symbol: String
    let title: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: NookTheme.Spacing.xs) {
                Image(icon: symbol)
                    .font(NookTheme.font(15, .medium))
                    .foregroundStyle(NookTheme.paper)
                    .frame(height: 18)
                Text(title)
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, NookTheme.Spacing.md)
            .padding(.horizontal, NookTheme.Spacing.xs)
            .cardBackground(hovering ? NookTheme.graphite : NookTheme.smoke, stroke: NookTheme.line, radius: NookTheme.Radius.card)
            .contentShape(NookTheme.shape(NookTheme.Radius.card))
        }
        .buttonStyle(.nookPress)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .nookTip(help)
        .accessibilityLabel(help)
    }
}

/// A small link-like button ("Call", "Video" after "Or with FaceTime").
private struct ChatsInfoLink: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.blue)
                .underline(hovering)
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .pointerStyle(.link)
    }
}

/// A small pill under the newest media: how many links or docs, a click opens that part of the page.
private struct ChatsInfoChip: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.xs) {
                Image(icon: symbol)
                    .font(NookTheme.font(10, .semibold))
                Text(title)
                    .font(NookTheme.TextStyle.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
            .padding(.horizontal, NookTheme.Spacing.sm)
            .padding(.vertical, NookTheme.Spacing.xxs + 1)
            .cardBackground(NookTheme.outlineFill, stroke: NookTheme.outlineStroke, radius: NookTheme.Radius.pill)
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
    }
}

/// A row in a chat's info: its icon, what it does, and on the right what it stands at or where it leads. Red for what
/// removes or blocks.
private struct ChatsInfoRow: View {
    let symbol: String
    let title: String
    var tint: Color? = nil
    var value: String? = nil
    var chevron = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.md) {
                Image(icon: symbol)
                    .font(NookTheme.font(12, .medium))
                    .foregroundStyle(tint ?? NookTheme.textSecondary)
                    .frame(width: 18)
                Text(title)
                    .font(NookTheme.TextStyle.control)
                    .foregroundStyle(tint ?? NookTheme.paper)
                    .lineLimit(1)
                Spacer(minLength: NookTheme.Spacing.xs)
                if let value {
                    Text(value)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textTertiary)
                        .monospacedDigit()
                }
                if chevron {
                    Image(icon: "chevron.right")
                        .font(NookTheme.font(10, .semibold))
                        .foregroundStyle(NookTheme.textTertiary)
                }
            }
            .padding(.horizontal, NookTheme.Spacing.sm)
            .padding(.vertical, NookTheme.Spacing.sm + NookTheme.Spacing.xxs)
            .hoverRowFill($hovering, radius: NookTheme.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
    }
}

/// A group you share with the person: its face, name and people; a click opens it.
private struct ChatsInfoGroupRow: View {
    let entry: ChatsEntry
    let members: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.md) {
                ChatsFace(entry: entry, size: 30)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(entry.name)
                        .font(NookTheme.TextStyle.control)
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(1)
                    if !members.isEmpty {
                        Text(members)
                            .font(NookTheme.TextStyle.caption)
                            .foregroundStyle(NookTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: NookTheme.Spacing.xs)
                Image(icon: "chevron.right")
                    .font(NookTheme.font(10, .semibold))
                    .foregroundStyle(NookTheme.textTertiary)
            }
            .padding(.horizontal, NookTheme.Spacing.sm)
            .padding(.vertical, NookTheme.Spacing.sm)
            .hoverRowFill($hovering, radius: NookTheme.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
    }
}
