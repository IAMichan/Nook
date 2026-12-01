// The Chats tab and the chat cards: every chat app in one inbox, every chat answered the same way.
import SwiftUI

/// Chats from every chat app in one list and one kind of card: WhatsApp through the linked phone, Telegram, Slack,
/// Teams, Messages, Snapchat, the chat helper's networks, and what other apps' notifications bring. A chat Nook writes in
/// is answered right there, in the Chats tab and on its card; any other chat's answer is copied for its own app.
extension AppModel {
    /// Whether an app's own link (`OwnLink`) is connected right now.
    static func isLinked(_ link: OwnLink) -> Bool {
        switch link {
        case .whatsAppGateway: return WhatsAppAccounts.shared.isConnected
        }
    }

    func startChats() {
        let capture = ChatCaptureService.shared
        // A linked phone brings WhatsApp in live, your own messages included: its notifications would only repeat it.
        capture.skips = { notice in MessagingApps.known(notice.app)?.ownLink.map(Self.isLinked) == true }
        capture.onFresh = { [weak self] ids in ids.forEach { self?.presentChat($0) } }
        // Automations that wait for a message (every chat app, Mail included) start from the same news.
        capture.onArrived = { messages in ScheduledTaskStore.shared.messagesArrived(messages) }
        // Read in its own app (on the phone, in the app on this Mac): a card still waiting in line goes, and so does its
        // macOS notification; the card on screen stays (you may be typing) and follows its chat.
        capture.onReadElsewhere = { [weak self] ids in
            guard let self else { return }
            for id in ids {
                self.viewModel.removePending(id: Self.chatCardPrefix + id)
                SystemNotifier.shared.withdraw(Self.chatCardPrefix + id)
            }
        }
        // The chats with a card up or in line: their apps are read quickly meanwhile, for every app alike.
        capture.watching = { [weak self] in
            Set(self?.viewModel.cardIDs(prefix: Self.chatCardPrefix).map { String($0.dropFirst(Self.chatCardPrefix.count)) } ?? [])
        }
        // A chat's card follows its chat while it is up or waits in line: the newest message, your own answer and its
        // ticks show in it, not only what was there when it came up.
        capture.$inbox
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] inbox in
                self?.refreshChatCards(inbox)
                self?.withdrawReadChatNotifications(inbox)
            }
            .store(in: &bag)
        capture.start()
    }

    /// The chats whose card was drawn last, as they were then: a card is drawn again only when its chat changed.
    private static var drawnChatCards: [String: InboxThread] = [:]

    private func refreshChatCards(_ inbox: ChatInbox) {
        let shown = viewModel.cardIDs(prefix: Self.chatCardPrefix)
        Self.drawnChatCards = Self.drawnChatCards.filter { shown.contains(Self.chatCardPrefix + $0.key) }
        for token in shown {
            let id = String(token.dropFirst(Self.chatCardPrefix.count))
            guard let thread = inbox.threads[id], Self.drawnChatCards[id] != thread else { continue }
            showChatCard(id, opened: false)
        }
    }

    static let chatCardPrefix = "chatnotice-"

    /// The chats with a macOS notification up that were seen unread since it came.
    private static var unreadWithNotification: Set<String> = []

    /// A chat read anywhere (in Nook, by answering it, in its app or on the phone): its macOS notification goes, as
    /// it does in the chat app itself. Only once the chat was seen unread with it up, so an app that counts nothing
    /// unread never loses its notification at once.
    private func withdrawReadChatNotifications(_ inbox: ChatInbox) {
        let live = SystemNotifier.shared.live.filter { $0.hasPrefix(Self.chatCardPrefix) }
        let ids = Set(live.map { String($0.dropFirst(Self.chatCardPrefix.count)) })
        Self.unreadWithNotification.formIntersection(ids)
        for id in ids {
            if inbox.threads[id]?.unread ?? 0 > 0 {
                Self.unreadWithNotification.insert(id)
            } else if Self.unreadWithNotification.remove(id) != nil {
                SystemNotifier.shared.withdraw(Self.chatCardPrefix + id)
            }
        }
    }

    /// Reply typed on a chat's macOS notification: it goes to the chat as on its card, which reads the chat too. When
    /// it cannot go, the chat's card comes up with the text back in its field and why, so nothing typed is lost.
    func replyFromNotification(_ id: String, text: String) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return }
        let token = Self.chatCardPrefix + id
        let backOnCard: (String?) -> Void = { [weak self] problem in
            guard let self else { return }
            self.presentChat(id, asked: true)
            let shown = self.editShownCard(token) { $0.draft = reply; $0.notice = problem }
            if !shown, let problem { self.viewModel.present(self.errorCard(problem)) }
        }
        // "@nook …" asks Nook to write it, and a chat Nook cannot write in copies the answer: both on the card.
        guard let thread = ChatCaptureService.shared.loadedInbox.threads[id], let route = chatRoute(for: thread),
              ChatDraft.instruction(in: reply) == nil else { return backOnCard(nil) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sendChatText(reply, route: route, chat: thread.name, thread: id)
                self.viewModel.dismissCard(id: token)
                self.viewModel.finish(tr("whatsapp.sent", thread.name))
            } catch {
                backOnCard(tr("whatsapp.card.notSent", error.localizedDescription))
            }
        }
    }

    /// Mark as read on a chat's macOS notification: as Read on its card.
    func readChatFromNotification(_ id: String) {
        readFromCard(id)
        viewModel.dismissCard(id: Self.chatCardPrefix + id)
    }

    /// The chat a chat card shows, by its id in the shared inbox; nil for any other card.
    static func chatCardThread(_ card: NookCard) -> String? {
        card.id.hasPrefix(chatCardPrefix) ? String(card.id.dropFirst(chatCardPrefix.count)) : nil
    }

    /// Someone wrote in a chat (of any app): kept in the notice history, and shown the way Settings › Notifications says
    /// for chats of that app (a card with the chat and a field to answer, one line, or a macOS notification). Nothing is
    /// marked read by showing it. `asked`: you opened the chat yourself ("@chat Jan"), so the card comes up now,
    /// whatever the rules.
    func presentChat(_ id: String, asked opened: Bool = false) {
        let capture = ChatCaptureService.shared
        guard let thread = capture.loadedInbox.threads[id] else { return }
        let token = Self.chatCardPrefix + id
        let asked = opened || viewModel.hasCard(id: token)
        guard asked ? !thread.messages.isEmpty : thread.messages.contains(where: { !$0.isMine }) else { return }
        let context = Self.chatContext(thread)
        // In the notice history: the newest message from them, once (the card also follows your own answers and ticks).
        var line = ""
        if !opened, let last = thread.messages.last(where: { !$0.isMine }) {
            let text = (thread.isGroup && !last.sender.isEmpty ? last.sender + ": " : "") + last.summary
            if NoticeHistory.shared.entries.first(where: { $0.key == token })?.detail != NoticeLog.detail(text) {
                line = text
                logNotice(.info, title: thread.name, detail: line, context: context, target: .chat(id), key: token,
                          source: .chats, app: thread.app)
            }
        }
        guard !asked else {
            showChatCard(id, opened: opened)
            return
        }
        // Nothing new from them (your own answer, new ticks): nothing to tell.
        guard !line.isEmpty else { return }
        // A chat you snoozed (Follow up › Later) keeps quiet until its time; the history has the message already.
        guard !ChatFollowUpStore.shared.follow.isSnoozed(id, now: Date()) else { return }
        // A question in a private chat, or a mention in a group that is otherwise quiet, may pass a burst of other
        // pop-ups (`ChatNoticePriority`); never the gaps or the rules.
        let rules = ChatNoticeRulesStore.shared.rules
        let newest = thread.messages.last(where: { !$0.isMine })
        let priority = ChatNoticePriority.raises(kind: thread.noticeKind, mentionsMe: newest?.mentionsMe == true,
                                                 asksQuestion: TextKit.asksQuestion(newest?.text ?? ""),
                                                 quietByKind: rules.kindIsQuiet(thread.noticeKind, app: thread.app),
                                                 mode: rules.mode(for: id))
        let open: () -> Void = { [weak self] in self?.presentChat(id, asked: true) }
        deliverNotice(.chats, app: thread.app, id: token, pace: "chat:" + id, priority: priority, title: thread.name,
                      subtitle: context, body: line,
                      card: { [weak self] in self?.showChatCard(id, opened: false) },
                      strip: { [weak self] in
                          self?.viewModel.notify(thread.name + ": " + line, button: tr("notices.openChat"), action: open)
                      },
                      open: open,
                      window: { [weak self] in self?.showChats(ChatsFocus(chat: id)) },
                      // Answered and read on the banner itself, as on the card; a chat Nook cannot write in is
                      // answered on its card, where the answer is copied for its app.
                      banner: NoticeBanner(
                          target: .chat(id),
                          reply: chatRoute(for: thread) == nil ? nil : { [weak self] text in
                              self?.replyFromNotification(id, text: text)
                          },
                          read: { [weak self] in self?.readChatFromNotification(id) }),
                      // Held back by the pacer (an earlier pop-up a moment ago), it still comes up while the chat is unread.
                      stillNew: {
                          let capture = ChatCaptureService.shared
                          guard let thread = capture.loadedInbox.threads[id] else { return false }
                          return thread.unread > 0 && capture.isShown(thread)
                      })
    }

    /// Where a chat is, as its card, notice and search result say it: its app, and the account while the app has more
    /// than one linked ("WhatsApp · Business"), or the linked account for integrations such as Instagram.
    static func chatContext(_ thread: InboxThread) -> String {
        let app = MessagingApps.app(id: thread.app)?.name ?? thread.app
        let account = thread.account ?? ChatLinker.shared.accountName(for: thread.app)
        return account.map { app + " · " + $0 } ?? app
    }

    /// The card of a chat, the same for every app: its messages (they scroll back), a field to answer it (in the chat
    /// itself where Nook writes in it, else copied for its app), quoting a message and putting an emoji on it where the
    /// app takes them, Read, Let Nook answer, the chat in the Chats tab and in its app, and Quiet and Hide. Redrawn
    /// when it is on screen already. `opened`: you opened the chat yourself, so the card takes the keyboard and comes
    /// first.
    private func showChatCard(_ id: String, opened: Bool) {
        guard let thread = ChatCaptureService.shared.loadedInbox.threads[id], !thread.messages.isEmpty else { return }
        Self.drawnChatCards[id] = thread
        let token = Self.chatCardPrefix + id
        let appName = MessagingApps.app(id: thread.app)?.name ?? thread.app
        let route = chatRoute(for: thread)
        let abilities = chatAbilities(route)
        let entry = ChatsEntry.entry(thread)
        viewModel.register("\(token)#read") { [weak self] in self?.readFromCard(id) }
        viewModel.register("\(token)#nook") { [weak self] in self?.letNookAnswer(id) }
        viewModel.register("\(token)#open") { [weak self] in self?.showChats(ChatsFocus(chat: id)) }
        viewModel.register("\(token)#app") { [weak self] in self?.openChatApp(thread.app) }
        viewModel.register("\(token)#quiet") {
            ChatNoticeRulesStore.shared.setMode(.muted, for: id)
            AttentionFeedbackStore.shared.record(.muted, source: NoticeSource.chats.rawValue, app: thread.app, subject: id)
        }
        viewModel.register("\(token)#hide") { [weak self] in
            ChatNoticeRulesStore.shared.setHidden(true, chat: id)
            AttentionFeedbackStore.shared.record(.muted, source: NoticeSource.chats.rawValue, app: thread.app, subject: id)
            self?.viewModel.dismissCard(id: token)
        }
        // The newest a bridged chat keeps (a chat only notifications bring keeps every message: its newest that many).
        let bubbles = ChatBubble.bubbles(thread, last: ChatInbox.keep) { NookDates.clock($0) }
        let unread = thread.unread > 1 ? " · \(tr("whatsapp.card.unread", thread.unread))" : ""
        let card = NookCard(
            id: token,
            mood: .remind,
            context: Self.chatContext(thread) + unread,
            appIcon: thread.app,
            title: thread.name,
            detail: .chat(bubbles),
            primary: CardAction(label: tr("whatsapp.card.read"), outcome: .callback("\(token)#read", "")),
            secondary: CardAction(label: tr("button.later"), outcome: .dismiss),
            contentHeight: Self.chatCardHeight(bubbles),
            input: true,
            inputPrompt: route == nil ? tr("chats.reply.copyPrompt", thread.name) : tr("whatsapp.card.answer", thread.name),
            // A new message never takes the keyboard from what you are doing; a chat you opened yourself does.
            focusesInput: opened,
            chatReply: true,
            replyCopiesTo: route == nil ? appName : nil,
            chatQuotes: abilities.reply,
            chatReacts: abilities.react,
            extra: [CardAction(label: tr("whatsapp.card.nook"), outcome: .callback("\(token)#nook", ""), symbol: "sparkles")],
            more: [CardAction(label: tr("notices.openChat"), outcome: .callback("\(token)#open", ""), symbol: "bubble.left.and.bubble.right"),
                   CardAction(label: tr("notices.openApp", appName), outcome: .callback("\(token)#app", ""),
                              symbol: "arrow.up.forward.app"),
                   CardAction(label: tr("whatsapp.card.quiet"), outcome: .callback("\(token)#quiet", ""), symbol: "bell.slash"),
                   CardAction(label: tr("whatsapp.card.mute"), outcome: .callback("\(token)#hide", ""), symbol: "eye.slash")],
            escape: CardAction(label: "", outcome: .dismiss)
        )
        let fresh = !viewModel.hasCard(id: token)
        // A hidden notch (a full-screen app) keeps it in line until it shows again.
        if opened, !viewModel.isShowing(card: token) {
            // Asked for: in front now, ahead of the queue, instead of waiting behind the chat.
            viewModel.removePending(id: token)
            viewModel.presentUrgent(card)
        } else if viewModel.hasCard(id: token) {
            viewModel.updateCard(card)
        } else {
            viewModel.present(card)
        }
        // Coming up: its app is read for it, so the card scrolls back further and shows its newest files; the card
        // follows the chat as that comes in.
        if fresh || opened { Task { await openedChat(entry) } }
    }

    /// Read on a chat's card, by your own click: read in Nook, and in its app too where answering does so for that app
    /// (Settings › Chats) and something was new.
    private func readFromCard(_ id: String) {
        guard let thread = ChatCaptureService.shared.loadedInbox.threads[id] else { return }
        let entry = ChatsEntry.entry(thread)
        let hadUnread = thread.unread > 0
        markChatReadInNook(entry)
        guard hadUnread, ChatNoticeRulesStore.shared.rules.readsOnReply(thread.app),
              let route = chatRoute(for: thread), chatAbilities(route).markRead else { return }
        let through = ChatCaptureService.shared.readMark(id)
        Task { [weak self] in
            // Read in the app only when the app took it: a refusal leaves the chat read in Nook alone, with "Mark as read
            // in <app>" still offered.
            do {
                try await self?.markReadInChatApp(route, name: thread.name)
                ChatCaptureService.shared.markReadInApp(id, through: through)
            } catch {}
        }
    }

    /// "Let Nook answer" on a chat's card: Nook reads only this chat and proposes an answer you approve. Asking for a
    /// draft teaches memory nothing about you.
    private func letNookAnswer(_ id: String) {
        guard let thread = ChatCaptureService.shared.loadedInbox.threads[id] else { return }
        // Read as Read on the card reads it: in Nook, and in the app where Settings › Chats says so.
        readFromCard(id)
        // WhatsApp's linked phone is read by its key across accounts; every other chat by its name and app.
        let focus: Prefetch.Call
        if case .whatsApp(let key) = chatRoute(for: thread) {
            focus = Prefetch.Call(tool: "whatsapp_live", input: ["chat": key, "limit": 20])
        } else {
            focus = Prefetch.Call(tool: "chat_inbox", input: ["chat": thread.name, "app": thread.app, "limit": 20])
        }
        ask(tr("whatsapp.card.nookPrompt", thread.name), focus: [focus], reflects: false)
    }

    /// Return in a chat card's field: the text goes to that chat as typed (as an answer to `replyTo` when a message was
    /// quoted), where Nook writes in it; else it is copied for its app. The card shows it going out above its field;
    /// when that fails it says why and puts the text back, so nothing typed is lost.
    func replyFromCard(_ text: String, card: NookCard, replyTo: String? = nil) {
        guard let id = Self.chatCardThread(card), let thread = ChatCaptureService.shared.loadedInbox.threads[id] else { return }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "@nook …" is a request to Nook, never a message for the chat; the card's field lets Nook write it.
        guard !reply.isEmpty, ChatDraft.instruction(in: reply) == nil else { return }
        guard let route = chatRoute(for: thread) else {
            copyCardReply(reply, card: card)
            return
        }
        editShownCard(card.id) { $0.notice = nil; $0.sending = reply; $0.draft = nil }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sendChatText(reply, route: route, chat: thread.name, replyTo: replyTo, thread: id)
                self.viewModel.dismissCard(id: card.id)
                self.viewModel.finish(tr("whatsapp.sent", thread.name))
            } catch {
                let shown = self.editShownCard(card.id) {
                    $0.sending = nil
                    $0.notice = tr("whatsapp.card.notSent", error.localizedDescription)
                    $0.draft = reply
                }
                if !shown { self.viewModel.present(self.errorCard(error.localizedDescription)) }
            }
        }
    }

    /// The field of a chat card quoted one of its messages: the text goes to that chat as an answer to it.
    func replyCardMessage(_ text: String, to bubble: ChatBubble, card: NookCard) {
        guard Self.chatCardThread(card) != nil else { return handleCardReply(text, card: card) }
        replyFromCard(text, card: card, replyTo: bubble.id)
    }

    /// An emoji on a message in a chat card, after your own click: it goes to the chat (the same emoji again takes it
    /// back) and is logged as every action in a chat is; the card follows, or says why it could not.
    func reactCardMessage(_ bubble: ChatBubble, _ emoji: String, card: NookCard) {
        guard let id = Self.chatCardThread(card), let thread = ChatCaptureService.shared.loadedInbox.threads[id],
              let route = chatRoute(for: thread) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.reactInChat(emoji, to: bubble, route: route, thread: id, name: thread.name)
            } catch {
                self.editShownCard(card.id) { $0.notice = error.localizedDescription }
            }
        }
    }

    /// A click on a file in a chat card's bubble: from this Mac when Nook has it, fetched from its app where Nook can
    /// (WhatsApp's gateway), else in its app. The card stays open and says what happens.
    func openCardAttachment(_ bubble: ChatBubble, card: NookCard) {
        guard let id = Self.chatCardThread(card), let thread = ChatCaptureService.shared.loadedInbox.threads[id] else { return }
        if bubble.file == nil, let name = bubble.attachment { editShownCard(card.id) { $0.notice = tr("whatsapp.file.opening", name) } }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.openChatFile(bubble, in: ChatsEntry.entry(thread))
                self.editShownCard(card.id) { if $0.notice != nil { $0.notice = nil } }
            } catch {
                let shown = self.editShownCard(card.id) { $0.notice = error.localizedDescription }
                if !shown { self.viewModel.present(self.errorCard(error.localizedDescription)) }
            }
        }
    }

    /// A chat card's field, for a chat Nook cannot write in: the text goes on the clipboard and the app opens to paste
    /// it, as in the Chats tab.
    func copyCardReply(_ text: String, card: NookCard) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty, ChatDraft.instruction(in: reply) == nil,
              let id = Self.chatCardThread(card), let thread = ChatCaptureService.shared.loadedInbox.threads[id]
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        viewModel.dismissCard(id: card.id)
        openChatApp(thread.app)
        viewModel.finish(tr("chats.reply.copied", card.replyCopiesTo ?? thread.app))
    }

    /// Opens a chat app: beside the chat in Nook when Nook can show it there (the Mac app, else its web version), else
    /// the Mac app in its own window.
    func openChatApp(_ appID: String) {
        if let app = EmbeddedAppCatalog.find(appID) {
            openEmbeddedApp(app)
            showChat()
            return
        }
        let workspace = NSWorkspace.shared
        guard let url = MessagingApps.app(id: appID)?.bundleIDs.lazy
            .compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first else {
            // No Mac app: a website you added (or a known app's web version) opens in the browser.
            if let source = MessagingApps.app(id: appID), let host = source.domains.first ?? source.site,
               let site = URL(string: "https://" + host) {
                workspace.open(site)
            }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.openApplication(at: url, configuration: configuration) { _, _ in }
    }

    /// A file in a WhatsApp chat in the Chats tab: fetched from the gateway and shown in Quick Look, else in the app the
    /// Mac uses for it.
    func openWhatsAppFile(_ bubble: ChatBubble, chat: String) async throws {
        let (link, jid) = WhatsAppAccounts.shared.route(chat)
        let url = try await link.download(message: bubble.id, chat: jid)
        let shown = FilePreviewWindow.shared.show(url, title: bubble.attachment ?? url.lastPathComponent)
        guard shown || NSWorkspace.shared.open(url) else { throw NookError(tr("whatsapp.file.noApp")) }
    }

    // MARK: From the chat

    /// The Chats tab, on what `focus` asks for.
    func showChats(_ focus: ChatsFocus = ChatsFocus()) {
        viewModel.chatsFocus = focus
        viewModel.show(.panel(.inbox))
    }

    /// The Chats tab's id of the chat with this name, the same for every app: a WhatsApp chat by its name or number in
    /// a linked account first (as WhatsApp finds it), else any chat that shows by its name.
    func chatsEntryID(named name: String) -> String? {
        let capture = ChatCaptureService.shared
        if let target = WhatsAppAccounts.shared.resolve(name) {
            let id = ChatInbox.key(app: capture.whatsAppGatewayBridge.app, id: target.key)
            if let thread = capture.loadedInbox.threads[id], capture.isShown(thread) { return id }
        }
        return capture.loadedInbox.thread(named: name, among: capture.isShown)?.id
    }

    /// The chats "@chat …" offers, newest first, the same for every app: each with where it is and how many are new.
    /// Asked on every key after `@`, so the sorted list is kept while the inbox, the rules and the apps stay the same
    /// (and a few seconds at most, for what the key does not see: a linked account, a name).
    func chatChoices() -> [(name: String, detail: String)] {
        let capture = ChatCaptureService.shared
        let inbox = capture.loadedInbox
        let key = ChatChoicesCache.Key(inbox: capture.inboxRevision, rules: ChatNoticeRulesStore.shared.rules,
                                       sources: capture.sources)
        if key == ChatChoicesCache.key, Date().timeIntervalSince(ChatChoicesCache.made) < ChatChoicesCache.lifetime {
            return ChatChoicesCache.choices
        }
        let choices = inbox.sorted.filter(capture.isShown).map { thread -> (name: String, detail: String) in
            let context = Self.chatContext(thread)
            return (thread.name, thread.unread > 0 ? context + " · " + tr("whatsapp.card.unread", thread.unread) : context)
        }
        ChatChoicesCache.key = key
        ChatChoicesCache.made = Date()
        ChatChoicesCache.choices = choices
        return choices
    }

    /// The chats `#` offers as where a message goes, newest first: every chat app's, only the ones Nook can write in
    /// (`chatRoute`) and may show (not hidden, not kept on this Mac), each with its exact id for `chat_send`.
    func chatRecipients() -> [ChatRecipientChoice] {
        let capture = ChatCaptureService.shared
        let key = ChatChoicesCache.Key(inbox: capture.inboxRevision, rules: ChatNoticeRulesStore.shared.rules,
                                       sources: capture.sources)
        if key == ChatRecipientsCache.key, Date().timeIntervalSince(ChatRecipientsCache.made) < ChatChoicesCache.lifetime {
            return ChatRecipientsCache.choices
        }
        let choices = capture.loadedInbox.sorted
            .filter { capture.isShown($0) && ChatInboxConnector.reveals($0) && chatRoute(for: $0) != nil }
            .map { thread -> ChatRecipientChoice in
                let context = Self.chatContext(thread)
                return ChatRecipientChoice(
                    id: thread.id, app: thread.app, appName: MessagingApps.app(id: thread.app)?.name ?? thread.app,
                    name: thread.name,
                    detail: thread.unread > 0 ? context + " · " + tr("whatsapp.card.unread", thread.unread) : context)
            }
        ChatRecipientsCache.key = key
        ChatRecipientsCache.made = Date()
        ChatRecipientsCache.choices = choices
        return choices
    }

    // MARK: Nook writes a message

    /// "@nook …" in a chat's answer field: the message Nook writes from the chat and what you asked, and what you asked
    /// to be done. As in Nook Chat, Nook may look things up first ("summarize Gijs's mail for Arjan") with the same tools
    /// and privacy rules, and propose actions ("make a reminder for this"); `onLookup` hears each lookup as it starts and
    /// ends. Nothing is sent or done here: the message goes into the field and the actions wait for your click. Throws
    /// with a sentence you can act on.
    func draftChatMessage(app appName: String, chat name: String, transcript: String, instruction: String,
                          onLookup: @escaping @MainActor (ChatDraft.Lookup) -> Void = { _ in }) async throws -> ChatDraftResult {
        guard settings.brainReady else { throw NookError(tr("chats.draft.noBrain")) }
        let prompt = ChatDraft.prompt(app: appName, chat: name, transcript: transcript, instruction: instruction)
        let ask = ChatDraft.request(in: instruction)
        guard ChatDraft.wantsLookup(instruction, smallBrain: settings.brainProfile.isSmall)
                || (!ask.isEmpty && BrainService.needsTools(ask)) else {
            guard let answer = await brain.rewrite(system: ChatDraft.system, prompt: prompt, timeout: 90),
                  let message = ChatDraft.clean(answer) else { throw NookError(tr("chats.draft.failed")) }
            return ChatDraftResult(message: message, actions: [])
        }
        let tools = draftTools(onLookup)
        let box = DraftPlanBox()
        // The dates of the coming days, so "on Monday" in a reminder is the right Monday.
        let dated = prompt + "\n\n" + ChatIntent.dateSheet()
        _ = try await RetrievalLedger.withTimeout(150) { [brain] in
            box.plan = try await brain.writeInChat(system: ChatDraft.lookupSystem, prompt: dated, request: ask, tools: tools)
            return ""
        }
        guard let plan = box.plan else { throw NookError(tr("chats.draft.failed")) }
        let steps = planSteps(plan.actions)
        let actions = zip(plan.actions, steps).map { ChatDraftAction(action: $0.0, step: $0.1) }
        let message = ChatDraft.message(in: plan.text)
        guard message != nil || !actions.isEmpty else { throw NookError(tr("chats.draft.failed")) }
        return ChatDraftResult(message: message, actions: actions)
    }

    /// The tools Nook may use in a chat's "@nook …": what Nook Chat may use, without what the privacy level keeps on this
    /// Mac and without the screen (no taking over, no clicking in apps). Each read tool reports itself to `onLookup` as
    /// it runs; an action tool only becomes a proposal.
    func draftTools(_ onLookup: @escaping @MainActor (ChatDraft.Lookup) -> Void) -> [ToolSpec] {
        let counter = LookupCounter()
        let excluded: Set<String> = [TakeoverPolicy.toolName, ChatTools.planTool]
        return scopedTools(privacyScope(.automatic), ledger: nil)
            .filter { !excluded.contains($0.name) && SourceCatalog.source(forTool: $0.name) != SourceCatalog.screen }
            .map { spec in
                guard spec.kind == .read else { return spec }
                let run = spec.run
                return ToolSpec(name: spec.name, description: spec.description, schema: spec.schema, kind: spec.kind,
                                summarize: spec.summarize, tag: spec.tag,
                                run: { input in
                                    counter.value += 1
                                    var step = ChatDraft.Lookup(id: counter.value, source: SourceCatalog.source(forTool: spec.name),
                                                                query: ChatDraft.Lookup.query(in: input))
                                    onLookup(step)
                                    defer {
                                        step.done = true
                                        onLookup(step)
                                    }
                                    return try await run(input)
                                })
            }
    }

    /// The answer a chat's empty field suggests (`ChatReplySuggestion`): what "@nook" alone would write, without lookups
    /// or actions, by the chosen brain. Nil when there is no brain or it wrote nothing.
    func suggestChatReply(app appName: String, chat name: String, transcript: String) async -> String? {
        guard settings.brainReady else { return nil }
        let prompt = ChatDraft.prompt(app: appName, chat: name, transcript: transcript, instruction: "")
        return await brain.rewrite(system: ChatDraft.system, prompt: prompt, timeout: 60)
    }

    /// The same for a card's field: the chat the card shows, as `draftCardReply` reads it. A card that is no chat has
    /// nothing to answer.
    func suggestCardReply(_ card: NookCard) async -> String? {
        guard card.chatReply, case .chat(let bubbles) = card.detail else { return nil }
        let thread = Self.chatCardThread(card).flatMap { ChatCaptureService.shared.loadedInbox.threads[$0] }
        let app = thread.map { MessagingApps.app(id: $0.app)?.name ?? $0.app } ?? card.replyCopiesTo ?? card.context
        let transcript = ChatBubble.transcript(Array(bubbles.suffix(30)), contact: card.title)
        return await suggestChatReply(app: app, chat: card.title, transcript: transcript)
    }

    /// Runs what Nook proposed under a chat's "@nook …", after your click, as a plan in Nook Chat runs: one step after
    /// another, stopping at the first that fails.
    func runDraftActions(_ actions: [PlannedAction]) async -> (results: [String], failure: String?) {
        store.audit(tool: "plan_goedgekeurd", args: planSteps(actions).map(\.text).joined(separator: " | "), result: "")
        return await perform(actions)
    }

    /// "@nook …" in a card's field: the message Nook writes from the chat the card shows, as the Chats tab does. A card
    /// from Nook itself (an answer, a question back) is that chat's one message, so Nook writes your answer to it.
    func draftCardReply(_ instruction: String, card: NookCard,
                        onLookup: @escaping @MainActor (ChatDraft.Lookup) -> Void = { _ in }) async throws -> ChatDraftResult {
        guard case .chat(let bubbles) = card.detail else {
            return try await draftChatMessage(app: "Nook", chat: "Nook", transcript: "Nook: " + card.title, instruction: instruction,
                                              onLookup: onLookup)
        }
        let thread = Self.chatCardThread(card).flatMap { ChatCaptureService.shared.loadedInbox.threads[$0] }
        let app = thread.map { MessagingApps.app(id: $0.app)?.name ?? $0.app } ?? card.replyCopiesTo ?? card.context
        let transcript = ChatBubble.transcript(Array(bubbles.suffix(30)), contact: card.title)
        return try await draftChatMessage(app: app, chat: card.title, transcript: transcript, instruction: instruction,
                                          onLookup: onLookup)
    }
}

/// The suggested answers of every chat (`ChatReplySuggestion`), one per chat for its newest message, shared by the
/// Chats tab and the chat cards so a chat open in both asks once and shows the same.
@MainActor
final class ChatReplySuggestions: ObservableObject {
    static let shared = ChatReplySuggestions()

    @Published private(set) var states: [String: ChatReplySuggestionState] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    /// The suggestion to show for `turn` now, if any.
    func shown(_ turn: ChatReplySuggestion.Turn?) -> String? {
        turn.flatMap { states[$0.chat]?.shown(for: $0) }
    }

    /// A chat's field is on screen: writes a suggestion for its newest message through `write` when the gate allows it.
    func request(_ turn: ChatReplySuggestion.Turn?, fieldEmpty: Bool, busy: Bool, write: @escaping () async -> String?) {
        guard let turn else { return }
        let settings = AppSettings.shared
        let gate = ChatReplySuggestion.Gate(
            enabled: settings.suggestChatReply, brainReady: settings.brainReady, fieldEmpty: fieldEmpty, busy: busy,
            alreadyTried: states[turn.chat]?.turn == turn, stale: ChatReplySuggestion.Gate.isStale(turn.date))
        guard gate.allows else { return }
        states[turn.chat] = ChatReplySuggestionState(turn: turn, phase: .writing)
        tasks[turn.chat]?.cancel()
        tasks[turn.chat] = Task { [weak self] in
            let text = ChatReplySuggestion.clean(await write())
            guard let self, !Task.isCancelled, self.states[turn.chat]?.turn == turn,
                  self.states[turn.chat]?.phase == .writing else { return }
            self.tasks[turn.chat] = nil
            self.states[turn.chat] = ChatReplySuggestionState(turn: turn, phase: text.map { .ready($0) } ?? .done)
        }
    }

    /// You took the suggestion or let it go: none for this message any more, and no request left running.
    func dismiss(_ turn: ChatReplySuggestion.Turn?) {
        guard let turn, let state = states[turn.chat], state.turn == turn, state.phase != .done else { return }
        tasks.removeValue(forKey: turn.chat)?.cancel()
        states[turn.chat] = ChatReplySuggestionState(turn: turn, phase: .done)
    }
}

/// Holds the plan of a chat's "@nook …" across the timeout that bounds it.
@MainActor
private final class DraftPlanBox {
    var plan: BrainPlan?
}

/// Numbers the lookups of one draft, shared by its tools.
@MainActor
private final class LookupCounter {
    var value = 0
}

/// The last `chatChoices`, with what it was made from.
@MainActor
/// `chatRecipients` once per inbox change, as `ChatChoicesCache` for `chatChoices`.
private enum ChatRecipientsCache {
    static var key: ChatChoicesCache.Key?
    static var made = Date.distantPast
    static var choices: [ChatRecipientChoice] = []
}

private enum ChatChoicesCache {
    struct Key: Equatable {
        let inbox: Int
        let rules: ChatNoticeRules
        let sources: ChatSources
    }

    static let lifetime: TimeInterval = 5
    static var key: Key?
    static var made = Date.distantPast
    static var choices: [(name: String, detail: String)] = []
}
