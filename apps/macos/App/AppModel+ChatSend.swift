// Doing things in a chat from the Chats tab: text, files, polls, places and contact cards, emoji, edits, deletions, read
// marks, votes, and pinning, muting, archiving and deleting the chat, in every chat Nook can write in, the same way for every app.
import Foundation

/// Where what you send in a chat goes: WhatsApp through the linked phone's gateway (by the chat's key across accounts,
/// `WAChatKey`), Telegram through TDLib, Teams through
/// the website's session, Slack through its web API, Messages through the Messages app on this Mac (the last three by
/// the chat's name in Nook), Snapchat through its website (by the chat's name too), mail through the Mail app (by the
/// chat's id, one person in one account, `MailChatData.chatID`), or any app the chat helper on this Mac links (Instagram,
/// Messenger, Signal…). A chat
/// without one is only read: its text is copied for its own app instead.
enum ChatRoute: Equatable {
    case whatsApp(String)
    case telegram(Int64)
    case teams(String)
    case slack(String)
    case messages(String)
    case snapchat(String)
    case mail(String)
    case linked(String)

    var isWhatsApp: Bool {
        if case .whatsApp = self { return true }
        return false
    }
}

extension AppModel {
    /// Where the Chats tab sends for this chat; nil when Nook can only read it.
    func chatRoute(for entry: ChatsEntry) -> ChatRoute? {
        chatRoute(app: entry.app, name: entry.name, chatID: entry.chatID)
    }

    /// Where a chat card, the companion or Nook sends for this chat; nil when Nook can only read it.
    func chatRoute(for thread: InboxThread) -> ChatRoute? {
        chatRoute(app: thread.app, name: thread.name, chatID: thread.chatID)
    }

    /// The route of a chat by its app, its name and its own id in its app (`InboxThread.chatID`).
    func chatRoute(app: String, name: String, chatID: String?) -> ChatRoute? {
        let capture = ChatCaptureService.shared
        // A linked phone's WhatsApp chat goes through its gateway, by its key across accounts, while its account is linked.
        let gateway = capture.whatsAppGatewayBridge
        if app == gateway.app, let key = chatID { return gateway.isLinked(key) ? .whatsApp(key) : nil }
        let telegram = capture.telegramBridge
        if app == telegram.app, telegram.isReady, let id = telegram.chatID(named: name) { return .telegram(id) }
        if let id = capture.serviceBridge.chatID(app: app, name: name) { return .linked(id) }
        if app == capture.teamsBridge.app, capture.teamsBridge.canSend(name: name) { return .teams(name) }
        if app == capture.slackBridge.app, capture.slackBridge.canSend(name: name) { return .slack(name) }
        if app == capture.messagesBridge.app, capture.messagesBridge.canSend(name: name) { return .messages(name) }
        if app == capture.snapchatBridge.app, capture.snapchatBridge.canSend(name: name) { return .snapchat(name) }
        if app == capture.mailBridge.app, let id = chatID, capture.mailBridge.canSend(chatID: id) { return .mail(id) }
        return nil
    }

    /// Everything Nook can do in the chat behind `route`. This list is also what every action checks before it goes
    /// (`runInChat`), so what the Chats tab offers is exactly what works.
    func chatAbilities(_ route: ChatRoute?) -> ChatAbilities {
        let capture = ChatCaptureService.shared
        switch route {
        case .whatsApp(let key):
            let (link, jid) = WhatsAppAccounts.shared.route(key)
            // Muting and deleting a chat go through OpenWA; GOWA has no call for either. "Mark as read" always goes to the
            // link, also while it reconnects: it then says why it could not, instead of opening WhatsApp and claiming the
            // chat was read there.
            return ChatAbilities(send: true, sends: link.sends, reply: true, react: true, edit: link.canEdit, delete: link.canDelete,
                                 markRead: true, markUnread: link.canMarkUnreadInWhatsApp, pin: link.canPin, mute: link.canMuteInWhatsApp, archive: link.canArchive,
                                 deleteChat: link.canDeleteChat, pinned: link.isPinned(jid), muted: link.isMutedInWhatsApp(jid), vote: link.canVote,
                                 editFor: ChatLimits.whatsAppEdit, deleteFor: ChatLimits.whatsAppDelete, maxText: WAReply.maxLength)
        case .telegram(let id):
            let telegram = capture.telegramBridge
            return ChatAbilities(send: true, sends: ChatOutgoing.Kind.everything, reply: true, react: true, edit: true, delete: true,
                                 markRead: true, markUnread: true, pin: true, mute: true, archive: true, deleteChat: true,
                                 pinned: telegram.isPinned(id), muted: telegram.isMuted(id), vote: true, deleteForMe: true,
                                 maxText: ChatLimits.telegramText)
        case .teams:
            // Teams' website session takes text, pictures, answers, emoji, edits, deletions and read and unread marks;
            // not other files (they live in SharePoint), and it has no pinning, muting or archiving Nook can reach.
            return ChatAbilities(send: true, sends: capture.teamsBridge.sends, reply: true, react: true, edit: true,
                                 delete: true, markRead: true, markUnread: true)
        case .slack:
            // Slack's Web API has no pinning, muting or archiving of a direct conversation, and no polls.
            return ChatAbilities(send: true, sends: capture.slackBridge.sends, reply: true, react: true, edit: true, delete: true,
                                 markRead: true, markUnread: true)
        case .messages:
            // Messages lets another app send text and files, and nothing else.
            return ChatAbilities(send: true, sends: capture.messagesBridge.sends)
        case .snapchat:
            // Snapchat for Web takes typed text and a picture from Nook, and nothing else Nook can reach.
            return ChatAbilities(send: true, sends: capture.snapchatBridge.sends)
        case .mail:
            // Mail sends your answer as a reply, with any file attached, and marks mail read or unread; it has no emoji,
            // edits, polls or pinning another app can reach.
            return ChatAbilities(send: true, sends: capture.mailBridge.sends, markRead: true, markUnread: true)
        case .linked(let id):
            let bridge = capture.serviceBridge
            // A chat the helper does not list (any more) offers only what every network takes: text. The helper has no
            // call to delete a chat in its network: such a chat is removed from Nook only.
            guard let chat = bridge.chats[id] else { return ChatAbilities(send: true, sends: bridge.sends, markRead: true, markUnread: true) }
            // What the chat's network says it takes (its room features, as Beeper reads them): only those files,
            // answers, archiving and marking unread, and edits and deletions within its time. A poll, a place and a
            // contact still go, as text where the network has none of its own.
            let files = ChatOutgoing.Kind.files
            let sends = chat.files.map { bridge.sends.subtracting(files).union($0) } ?? bridge.sends
            return ChatAbilities(send: true, sends: sends, reply: chat.canReply, react: chat.canReact,
                                 edit: chat.canEdit, delete: chat.canDelete, markRead: true, markUnread: chat.canMarkUnread,
                                 pin: true, mute: true, archive: chat.canArchive, pinned: chat.isPinned, muted: chat.isMuted,
                                 vote: chat.canVote, editFor: chat.editFor, deleteFor: chat.deleteFor, maxText: chat.maxText)
        case nil:
            return ChatAbilities()
        }
    }

    /// The people "@" offers in the answer field of the chat behind `route` (`name` in its app), each by their id in that
    /// app: each app's bridge knows its own and turns "@Name" into its own tag as it sends (`ChatTags`). Messages,
    /// Snapchat and Mail have no tags: there a group's people are offered by name, and go as words.
    func chatTagPeople(_ route: ChatRoute?, name: String) -> [ChatTagPerson] {
        guard let route else { return [] }
        let capture = ChatCaptureService.shared
        switch route {
        case .whatsApp(let key):
            let (link, jid) = WhatsAppAccounts.shared.route(key)
            return link.tagPeople(jid)
        case .telegram(let id): return capture.telegramBridge.tagPeople(id)
        case .teams(let chat): return capture.teamsBridge.tagPeople(chat)
        case .slack(let chat): return capture.slackBridge.tagPeople(chat)
        case .linked(let id): return capture.serviceBridge.tagPeople(id)
        case .messages, .snapchat, .mail:
            let thread = capture.loadedInbox.threads[ChatInbox.key(app: chatAppID(route), chat: name)]
            return (thread?.members ?? []).map { ChatTagPerson(name: $0, id: $0) }
        }
    }

    /// The people "@" offers on a chat's card in the notch (`chatTagPeople`).
    func chatTagPeople(card: NookCard) -> [ChatTagPerson] {
        guard let id = Self.chatCardThread(card), let thread = ChatCaptureService.shared.loadedInbox.threads[id] else { return [] }
        return chatTagPeople(chatRoute(for: thread), name: thread.name)
    }

    /// What can go to a chat besides text.
    func chatSends(_ route: ChatRoute?) -> Set<ChatOutgoing.Kind> { chatAbilities(route).sends }

    /// Which files the chat's app takes as they are (`ChatFileRules`); nil for an app that takes every file as it is
    /// (Messages, Mail) or a chat Nook cannot write in.
    func chatFileRules(_ route: ChatRoute?) -> ChatFileRules? {
        switch route {
        case .whatsApp: return .whatsApp
        case .telegram: return .telegram
        case .teams, .slack, .linked: return .web
        case .snapchat: return .snapchat
        case .messages, .mail, nil: return nil
        }
    }

    /// The one way every action in a chat goes, whatever its app: the checks every app shares (`ChatAction.refusal`:
    /// the app takes it, there is text, the message is yours), then the app's own bridge (`work`, which only
    /// translates), then the chat is read again from its app, and the action is logged under one name. A refusal or a
    /// failure throws a sentence for the chat to show; nothing is logged then.
    func runInChat(_ action: ChatAction, route: ChatRoute, name: String, text: String? = nil, fromMe: Bool = true,
                   sentAt: Date? = nil, result: String = "verstuurd", work: () async throws -> Void) async throws {
        let abilities = chatAbilities(route)
        if let refusal = action.refusal(abilities, text: text, fromMe: fromMe, sentAt: sentAt) {
            throw NookError(refusal.message(app: chatAppName(route), abilities: abilities))
        }
        try await work()
        readChatSoon(route)
        store.audit(tool: action.auditTool, args: "\(chatAppName(route)): \(name)", result: result)
    }

    /// After a change from Nook, the chat is read again from its app at once and twice more shortly after, so it shows
    /// what the app made of it (its id, ticks, the edit as the app keeps it). The WhatsApp gateways push every change to
    /// Nook themselves (their webhook), and the link shows the change the moment the gateway took it.
    private func readChatSoon(_ route: ChatRoute) {
        guard let app = bridgeApp(route) else { return }
        ChatCaptureService.shared.readSoon(app)
    }

    /// The bridge that reads a route's chat, by its app id; nil for WhatsApp through a gateway, which reads itself. The
    /// chat helper reads all of its apps in one go.
    private func bridgeApp(_ route: ChatRoute) -> String? {
        let capture = ChatCaptureService.shared
        switch route {
        case .whatsApp: return nil
        case .telegram: return capture.telegramBridge.app
        case .teams: return capture.teamsBridge.app
        case .slack: return capture.slackBridge.app
        case .messages: return capture.messagesBridge.app
        case .snapchat: return capture.snapchatBridge.app
        case .mail: return capture.mailBridge.app
        case .linked: return capture.serviceBridge.app
        }
    }

    /// The app a route's chat is in ("telegram"; the network's own for a chat the helper links).
    private func chatAppID(_ route: ChatRoute) -> String {
        let capture = ChatCaptureService.shared
        switch route {
        case .whatsApp: return capture.whatsAppGatewayBridge.app
        case .linked(let chat): return capture.serviceBridge.chats[chat]?.app ?? capture.serviceBridge.app
        default: return bridgeApp(route) ?? ""
        }
    }

    /// The app's name for the audit log ("Telegram").
    private func chatAppName(_ route: ChatRoute) -> String {
        let id = chatAppID(route)
        return MessagingApps.app(id: id)?.name ?? id
    }

    /// You answered in a chat (`thread`, its id in the shared inbox; nil does nothing): it is read in Nook, and in its
    /// app too where Settings › Chats says so for that app (on by default), so whoever wrote sees you read it. `told`:
    /// the app heard it with the answer already (WhatsApp's link does that when it sends text). A failure there leaves
    /// the answer sent.
    func answeredInChat(_ route: ChatRoute, name: String, thread: String?, told: Bool = false) async {
        // Without the chat's id this was one part of a send that reads the chat once, at its end.
        guard let thread else { return }
        let capture = ChatCaptureService.shared
        capture.markRead(thread)
        let through = capture.readMark(thread)
        guard ChatNoticeRulesStore.shared.rules.readsOnReply(chatAppID(route)), chatAbilities(route).markRead else { return }
        // The app heard it with the answer, or hears it now: the chat is read there too, not only once its bridge
        // reads the app again.
        if !told {
            guard (try? await markReadInChatApp(route, name: name)) != nil else { return }
        }
        capture.markReadInApp(thread, through: through)
    }

    // MARK: Sending

    /// Your text from the Chats tab (as an answer to `replyTo` when set), after your own Return or click. `thread` is the
    /// chat's id in the shared inbox: answering reads it (`answeredInChat`).
    func sendChatText(_ text: String, route: ChatRoute, chat name: String, replyTo: String? = nil,
                      thread: String? = nil) async throws {
        let capture = ChatCaptureService.shared
        let replyTo = chatAbilities(route).reply ? replyTo : nil
        try await runInChat(.send, route: route, name: name, text: text) {
            switch route {
            case .whatsApp(let key): try await WhatsAppAccounts.shared.send(text, to: key, replyTo: replyTo)
            case .telegram(let id): try capture.telegramBridge.send(text: text, to: id, replyTo: replyTo)
            case .teams(let chat): try await capture.teamsBridge.send(text: text, to: chat, replyTo: replyTo)
            case .slack(let chat): try await capture.slackBridge.send(text: text, to: chat, replyTo: replyTo)
            case .messages(let chat): try await capture.messagesBridge.send(text: text, to: chat)
            case .snapchat(let chat): try await capture.snapchatBridge.send(text: text, to: chat)
            case .mail(let chat): try await capture.mailBridge.send(text: text, to: chat)
            case .linked(let id): try await capture.serviceBridge.send(text: text, to: id, replyTo: replyTo)
            }
        }
        // WhatsApp's link tells the phone itself, as it sends (`WhatsAppLink.send`).
        await answeredInChat(route, name: name, thread: thread, told: route.isWhatsApp)
    }

    /// A file, a poll, a place or a contact card from the Chats tab, after your own click. A sticker or GIF you send is
    /// kept for the sticker panel. Answering this way reads the chat too (`answeredInChat`).
    func sendChatItem(_ outgoing: ChatOutgoing, route: ChatRoute, chat name: String, replyTo: String? = nil,
                      thread: String? = nil) async throws {
        let capture = ChatCaptureService.shared
        let replyTo = chatAbilities(route).reply ? replyTo : nil
        try await runInChat(.sendItem(outgoing.kind), route: route, name: name) {
            if case .file(let file) = outgoing, file.tooLarge { throw NookError(tr("chat.compose.tooLarge", file.name)) }
            // Each file is made to fit its app first, the same way for every app (WhatsApp's link does it itself, as
            // it also sends for Nook's tools).
            let outgoing = route.isWhatsApp ? outgoing : try await ChatSendPrep.prepare(outgoing, rules: chatFileRules(route))
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.send(outgoing, to: jid, replyTo: replyTo)
            case .telegram(let id): try capture.telegramBridge.send(outgoing, to: id, replyTo: replyTo)
            case .slack(let chat): try await capture.slackBridge.send(outgoing, to: chat, replyTo: replyTo)
            case .messages(let chat): try await capture.messagesBridge.send(outgoing, to: chat)
            case .linked(let id): try await capture.serviceBridge.send(outgoing, to: id, replyTo: replyTo)
            case .mail(let chat): try await capture.mailBridge.send(outgoing, to: chat)
            case .teams(let chat): try await capture.teamsBridge.send(outgoing, to: chat, replyTo: replyTo)
            case .snapchat(let chat): try await capture.snapchatBridge.send(outgoing, to: chat)
            }
        }
        if case .file(let file) = outgoing, file.kind == .sticker || file.kind == .gif {
            ChatStickers.remember(file.url, gif: file.kind == .gif)
        }
        await answeredInChat(route, name: name, thread: thread)
    }

    /// Which files sent together go as one message in the chat's app (`ChatGrouping`).
    func chatGrouping(_ route: ChatRoute?) -> ChatGrouping {
        switch route {
        case .telegram: return .telegram
        case .slack, .mail: return .anyFiles
        case .teams: return .pictures
        case .whatsApp, .messages, .snapchat, .linked, nil: return .single
        }
    }

    /// Several files as one message (an album) in an app that groups them (`chatGrouping`), after your own click: each
    /// made to fit its app first, the caption of the first as the album's. One file goes as `sendChatItem` sends it.
    func sendChatAlbum(_ files: [ChatAttachment], route: ChatRoute, chat name: String, replyTo: String? = nil) async throws {
        guard files.count > 1, let first = files.first else {
            if let file = files.first { try await sendChatItem(.file(file), route: route, chat: name, replyTo: replyTo) }
            return
        }
        let capture = ChatCaptureService.shared
        let replyTo = chatAbilities(route).reply ? replyTo : nil
        try await runInChat(.sendItem(ChatOutgoing.Kind(first.kind)), route: route, name: name) {
            let sends = chatSends(route)
            guard files.allSatisfy({ sends.contains(ChatOutgoing.Kind($0.kind)) }) else {
                throw NookError(tr("chat.compose.unsupported"))
            }
            if let large = files.first(where: \.tooLarge) { throw NookError(tr("chat.compose.tooLarge", large.name)) }
            var ready: [ChatAttachment] = []
            for file in files {
                guard let rules = chatFileRules(route) else { ready.append(file); continue }
                ready.append(try await ChatSendPrep.prepare(file, rules: rules))
            }
            switch route {
            case .telegram(let id): try capture.telegramBridge.sendAlbum(ready, to: id, replyTo: replyTo)
            case .slack(let chat): try await capture.slackBridge.sendFiles(ready, to: chat, replyTo: replyTo)
            case .teams(let chat): try await capture.teamsBridge.sendPictures(ready, to: chat)
            case .mail(let chat): try await capture.mailBridge.sendFiles(ready, to: chat)
            case .whatsApp, .messages, .snapchat, .linked:
                throw NookError(tr("chat.compose.unsupported"))
            }
        }
        for file in files where file.kind == .sticker || file.kind == .gif {
            ChatStickers.remember(file.url, gif: file.kind == .gif)
        }
    }

    /// What came of sending several files at once (`sendChatFiles`).
    struct ChatFilesOutcome {
        /// The files that did not go, each with why, in the order they were added.
        var failed: [(file: ChatAttachment, error: Error)] = []
        /// The typed words, when they went with none of the files and not after them either.
        var unsentText = ""
        /// Why the words after the files did not go.
        var textError: Error?
        var allSent: Bool { failed.isEmpty && textError == nil }
    }

    /// Several files and the words typed with them, after your own Return or click, the same for the Chats tab and the
    /// companion: each file in the order added, as the nearest kind the chat takes (`ChatAttachment.fitting`), files next
    /// to each other as one album where the app groups them (`chatGrouping`), the words as the caption of the first file
    /// (or album) that carries one, else as a message after them; only the first answers `replyTo`. A file or album that
    /// fails does not stop the others: it comes back in the outcome with why, and a caption it carried goes with the
    /// next one or after them. `progress` hears each step (`ChatSendBatch.Step`), a video's conversion too.
    func sendChatFiles(_ files: [ChatAttachment], text: String, route: ChatRoute, chat name: String,
                       replyTo: String? = nil, thread: String? = nil,
                       progress: @escaping @MainActor (ChatSendBatch.Step) -> Void = { _ in }) async -> ChatFilesOutcome {
        let sends = chatSends(route)
        var outcome = ChatFilesOutcome()
        var caption = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var answers = replyTo
        var fitting: [ChatAttachment] = []
        for file in files {
            if let fits = file.fitting(sends) {
                fitting.append(fits)
            } else {
                outcome.failed.append((file, NookError(tr("chat.compose.unsupported"))))
                progress(.finished(1))
            }
        }
        let converting: @Sendable (Double) -> Void = { fraction in Task { @MainActor in progress(.converting(fraction)) } }
        for var group in chatGrouping(route).groups(fitting) {
            progress(.started(group[0].name))
            let captioned = !caption.isEmpty && ChatForward.captioned.contains(group[0].kind)
            if captioned { group[0].caption = caption }
            do {
                try await ChatSendPrep.$progress.withValue(converting) {
                    if group.count == 1 {
                        try await sendChatItem(.file(group[0]), route: route, chat: name, replyTo: answers)
                    } else {
                        try await sendChatAlbum(group, route: route, chat: name, replyTo: answers)
                    }
                }
                answers = nil
                if captioned { caption = "" }
            } catch {
                for file in group {
                    let original = files.first { $0.id == file.id } ?? file
                    outcome.failed.append((original, error))
                }
            }
            progress(.finished(group.count))
        }
        let order = files.map(\.id)
        outcome.failed.sort { (order.firstIndex(of: $0.file.id) ?? 0) < (order.firstIndex(of: $1.file.id) ?? 0) }
        // Answering reads the chat, once for the whole send.
        if !caption.isEmpty {
            do {
                try await sendChatText(caption, route: route, chat: name, replyTo: answers, thread: thread)
            } catch {
                outcome.unsentText = caption
                outcome.textError = error
            }
        } else if outcome.failed.count < files.count {
            await answeredInChat(route, name: name, thread: thread)
        }
        return outcome
    }

    /// A message forwarded to another chat, after your own click: its file (with its text as the caption where that
    /// goes) and its text, through that chat's own route, as if you sent them there. The chat it goes to stays as it
    /// was: forwarding is no answer, so it is not marked read.
    func forwardChatMessage(_ forward: ChatForward, to entry: ChatsEntry) async throws {
        guard let route = chatRoute(for: entry) else { throw NookError(tr(ChatAction.Refusal.unsupported.rawValue)) }
        guard let parts = forward.parts(sends: chatSends(route)) else {
            throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
        }
        if let attachment = parts.attachment {
            try await sendChatItem(.file(attachment), route: route, chat: entry.name)
        }
        if !parts.text.isEmpty {
            try await sendChatText(parts.text, route: route, chat: entry.name)
        }
    }
}

// MARK: Doing things in a chat

/// What else Nook can do in a chat it writes in, the same for every app as far as its service allows (`ChatAbilities`):
/// read state, emoji, votes, your messages' edits and deletions, and pinning, muting and archiving it in its app. Each
/// goes through `runInChat`; the switches below only pick the app's own call.
extension AppModel {
    /// The linked chat behind a route, when it is one; nil for every other app.
    func linkedChat(_ route: ChatRoute?) -> ChatServiceData.Chat? {
        guard case .linked(let id) = route else { return nil }
        return ChatCaptureService.shared.serviceBridge.chats[id]
    }

    /// Tells the chat's app you read it, after your own click: the chat is read on your phone too and the people who
    /// wrote can see it. Throws when the app refused it.
    func markReadInChatApp(_ route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.markRead, route: route, name: name, result: "doorgegeven") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.markReadInWhatsApp(jid)
            case .telegram(let id): try capture.telegramBridge.markRead(chat: id)
            case .teams(let chat): try await capture.teamsBridge.markRead(name: chat)
            case .slack(let chat): try await capture.slackBridge.markRead(name: chat)
            case .linked(let id): try await capture.serviceBridge.markRead(id)
            case .mail(let chat): try await capture.mailBridge.markRead(chatID: chat)
            case .messages, .snapchat: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Marks the chat unread in its app too, after your own "Mark as unread": it waits on your phone and in the app as
    /// its own "Mark as unread" leaves it. Nobody who wrote sees anything. Throws when the app refused it.
    func markUnreadInChatApp(_ route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.markUnread, route: route, name: name, result: "doorgegeven") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.markUnreadInWhatsApp(jid)
            case .telegram(let id): try capture.telegramBridge.markUnread(chat: id)
            case .teams(let chat): try await capture.teamsBridge.markUnread(name: chat)
            case .slack(let chat): try await capture.slackBridge.markUnread(name: chat)
            case .linked(let id): try await capture.serviceBridge.markUnread(id)
            case .mail(let chat): try await capture.mailBridge.markUnread(chatID: chat)
            case .messages, .snapchat: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Your emoji on a message in any chat Nook writes in, after your own click; the same one again takes it back. The
    /// chat shows it as soon as its app took it, before the app's next read confirms it.
    func reactInChat(_ emoji: String, to bubble: ChatBubble, route: ChatRoute, thread: String?, name: String) async throws {
        let mine = bubble.reactions.contains { $0.emoji == emoji && $0.mine }
        let capture = ChatCaptureService.shared
        try await runInChat(.react, route: route, name: name, result: mine ? "weggehaald" : "verstuurd") {
            switch route {
            case .whatsApp(let key):
                // The link works out your earlier emoji itself and shows the new one in its own inbox.
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.react(emoji, to: bubble.id, chat: jid)
            case .telegram: try capture.telegramBridge.react(emoji, to: bubble.id, mine: mine)
            case .teams(let chat): try await capture.teamsBridge.react(emoji, to: bubble.id, in: chat, mine: mine)
            case .slack(let chat): try await capture.slackBridge.react(emoji, to: bubble.id, in: chat, mine: mine)
            case .linked(let id): try await capture.serviceBridge.react(emoji, to: bubble.id, in: id, mine: mine)
            case .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
            // WhatsApp's link shows it in its chat itself, which the shared inbox then takes over.
            if let thread, !route.isWhatsApp { capture.toggleReaction(emoji, on: bubble.id, in: thread) }
        }
    }

    /// Your vote on a poll, after your own click; the poll shows it at once.
    func voteInChat(_ choice: [String], on bubble: ChatBubble, route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.vote, route: route, name: name) {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.vote(choice, poll: bubble.id, chat: jid)
            case .telegram: try capture.telegramBridge.vote(choice, message: bubble.id)
            case .linked(let id): try await capture.serviceBridge.vote(choice, on: bubble.id, in: id)
            case .teams, .slack, .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// The new text of your message, after your own Return or click.
    func editInChat(_ bubble: ChatBubble, text: String, route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.edit, route: route, name: name, text: text, fromMe: bubble.fromMe, sentAt: bubble.date,
                            result: "bewerkt") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.edit(bubble.id, chat: jid, to: text)
            case .telegram: try capture.telegramBridge.edit(bubble.id, to: text)
            case .teams(let chat): try await capture.teamsBridge.edit(bubble.id, in: chat, to: text)
            case .slack(let chat): try await capture.slackBridge.edit(bubble.id, in: chat, to: text)
            case .linked(let id): try await capture.serviceBridge.edit(bubble.id, in: id, to: text)
            case .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Deletes your message for everyone, after you confirmed it.
    func deleteInChat(_ bubble: ChatBubble, route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.delete, route: route, name: name, fromMe: bubble.fromMe, sentAt: bubble.date,
                            result: "verwijderd") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.delete(bubble.id, chat: jid)
            case .telegram: try capture.telegramBridge.delete(bubble.id)
            case .teams(let chat): try await capture.teamsBridge.delete(bubble.id, in: chat)
            case .slack(let chat): try await capture.slackBridge.delete(bubble.id, in: chat)
            case .linked(let id): try await capture.serviceBridge.delete(bubble.id, in: id)
            case .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Deletes a message for you alone, after you chose it: the chat no longer shows it in Nook (in every app), and an
    /// app that can delete for one person (`ChatAbilities.deleteForMe`: Telegram, on all your devices) does so too.
    /// `chat` is the Chats tab's chat id.
    func deleteInChatForMe(_ bubble: ChatBubble, route: ChatRoute?, chat: String, name: String) {
        if chatAbilities(route).deleteForMe, case .telegram = route {
            try? ChatCaptureService.shared.telegramBridge.delete(bubble.id, forEveryone: false)
        }
        ChatHiddenMessages.shared.hide(bubble.id, in: chat)
        store.audit(tool: "chat_delete_for_me", args: name, result: "verwijderd voor mij")
    }

    /// Pins the chat in its app, or unpins it, after your own click.
    func setChatPinned(_ pinned: Bool, route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.pin, route: route, name: name, result: pinned ? "vastgezet" : "losgemaakt") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.setPinned(pinned, chat: jid)
            case .telegram(let id): try capture.telegramBridge.setPinned(pinned, chat: id)
            case .linked(let id): try await capture.serviceBridge.setPinned(pinned, chat: id)
            case .teams, .slack, .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Mutes the chat in its app, or unmutes it, after your own click.
    func setChatMuted(_ muted: Bool, route: ChatRoute, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.mute, route: route, name: name, result: muted ? "gedempt" : "niet meer gedempt") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.setMutedInWhatsApp(muted, chat: jid)
            case .telegram(let id): try capture.telegramBridge.setMuted(muted, chat: id)
            case .linked(let id): try await capture.serviceBridge.setMuted(muted, chat: id)
            case .teams, .slack, .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
    }

    /// Archives the chat in its app; it leaves the Chats tab too (`thread`, a chat collected in the inbox), and comes
    /// back with a newer message.
    func archiveChat(route: ChatRoute, thread: String?, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.archive, route: route, name: name, result: "gearchiveerd") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.archive(jid)
            case .telegram(let id): try capture.telegramBridge.archive(id)
            case .linked(let id): try await capture.serviceBridge.archive(id)
            case .teams, .slack, .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
        if let thread { capture.remove(thread) }
    }

    /// Deletes the whole chat in its app, for you alone (a group you also leave, as the app itself does), after your own
    /// click and confirmation; it leaves the Chats tab too (`thread`) and comes back only with a newer message.
    func deleteChatInApp(route: ChatRoute, thread: String?, name: String) async throws {
        let capture = ChatCaptureService.shared
        try await runInChat(.deleteChat, route: route, name: name, result: "chat verwijderd") {
            switch route {
            case .whatsApp(let key):
                let (link, jid) = WhatsAppAccounts.shared.route(key)
                try await link.deleteChat(jid)
            case .telegram(let id): try capture.telegramBridge.deleteChat(id)
            case .linked, .teams, .slack, .messages, .snapchat, .mail: throw NookError(tr(ChatAction.Refusal.unsupported.rawValue))
            }
        }
        if let thread { capture.remove(thread) }
    }
}
