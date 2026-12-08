import SwiftUI

/// Settings › Connections › On your Mac › Chats: the switch for `ChatCaptureService` (off until you turn it on, since it
/// reads every notification macOS shows), and what Nook may read of the chats it collected: the unread ones as context,
/// and any chat with `chat_inbox`. Messages are untrusted text from other people, never instructions.
@MainActor
final class ChatInboxConnector: ContextSource {
    static let sourceID = "chats"

    let id = ChatInboxConnector.sourceID
    var title: String { tr("chats.source.title") }
    let symbol = "tray.full.fill"
    var accent: Color { NookTheme.blue }
    var iconDomain: String? { nil }
    private(set) var status = ConnectorStatus()

    private var capture: ChatCaptureService { ChatCaptureService.shared }

    init() {
        // Chat apps no other source stands for (Slack, Discord and Teams can have connectors of their own; "line" and "x"
        // are everyday words).
        SourceCatalog.register(SourceDescriptor(id: id, title: "Chats", kind: .builtIn), tools: ["chat_inbox", "chat_send"],
                               aliases: ["telegram", "instagram", "insta", "messenger", "signal", "snapchat", "viber", "wechat",
                                         "skype", "threema", "dm'?s?"])
    }

    var isActive: Bool { ConnectorToggle.isOn(id, default: false) }
    var refreshInterval: TimeInterval { 60 }

    func refresh() async {
        // The switch in Settings decides; the service follows it.
        if capture.enabled != isActive { capture.enabled = isActive }
        if isActive { await capture.poll() }
        switch capture.status {
        case .off:
            status = ConnectorStatus(state: .off, detail: tr("chats.source.detail"))
        case .needsAccess:
            status = ConnectorStatus(state: .error(tr("chats.capture.needsAccess")), errorKind: .auth)
        case .failed(let message):
            status = ConnectorStatus(state: .error(message))
        case .running:
            let inbox = capture.inbox
            status = ConnectorStatus(state: .ok, headline: tr("chats.source.count", inbox.threads.count),
                                     detail: tr("chats.source.detail"), updated: Date(), needsAttention: false)
        }
    }

    func contextLines() -> [String] {
        guard isActive, capture.status == .running else { return [] }
        let unread = capture.loadedInbox.sorted.filter { $0.unread > 0 && capture.isShown($0) }
        var lines = ["Chats from the user's other chat apps (collected from their notifications on this Mac; Telegram, Instagram, Messenger, Signal and more): read one with chat_inbox, or find a message in all of them (the user's own sent ones too) with its query."]
        let writable = Self.writableApps()
        lines.append(writable.isEmpty ? "Nook cannot answer in these apps."
            : "Nook can answer in chats of \(writable.joined(separator: ", ")) with chat_send (the user approves the exact text first); chats of other apps are read only.")
        if !unread.isEmpty { lines.append("Unread chats:\n" + ChatInbox.overview(unread, limit: 6)) }
        return lines
    }

    /// Whether a chat shows to this call: shown in the Chats tab, and of an app the caller may see (`BridgeChats.withholds`).
    static func reveals(_ thread: InboxThread) -> Bool {
        ChatCaptureService.shared.isShown(thread) && !BridgeChats.withholds(app: thread.app)
    }

    /// The chat a message tool's `to` means, by the name the Chats tab shows, with its app's name: an agent often passes
    /// a chat's id ("whatsapp#316…@s.whatsapp.net") or a number, which a plan step or approval should not show. The
    /// same pick `chat_send` sends to (`ChatInbox.pick`), so the line names the chat the message will go to; nil when
    /// no shown chat or several fit, or off the main thread (a step's summary is drawn on it).
    nonisolated static func shownChat(_ to: String, app: String? = nil) -> (app: String, name: String)? {
        let wanted = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated {
            let appID = app.flatMap { $0.isEmpty ? nil : (MessagingApps.app(named: $0)?.id ?? $0.lowercased()) }
            guard let thread = ChatCaptureService.shared.loadedInbox.thread(named: wanted, app: appID, among: reveals),
                  !thread.name.isEmpty else { return nil }
            return (MessagingApps.app(id: thread.app)?.name ?? thread.app, thread.name)
        }
    }

    /// The apps with at least one shown chat Nook can write in, by name: the same routes the Chats tab sends through.
    static func writableApps() -> [String] {
        let capture = ChatCaptureService.shared
        var apps: [String] = []
        for thread in capture.loadedInbox.sorted where reveals(thread) && !apps.contains(thread.app) {
            if AppModel.shared.chatRoute(for: thread) != nil { apps.append(thread.app) }
        }
        return apps.map { MessagingApps.app(id: $0)?.name ?? $0 }
    }

    /// Nook reads the chats it has whenever it has any: those it collects, and a linked phone's WhatsApp chats, which
    /// come without collecting.
    var tools: [ToolSpec] {
        guard isActive || WhatsAppAccounts.shared.isConnected else { return [] }
        return [
            ToolSpec(
                name: "chat_inbox",
                description: "The user's chats in WhatsApp, Telegram, Instagram, Messenger, Signal, Messages, Teams, Slack, LinkedIn, Discord and other chat apps, as Nook has them: from each app Nook links, the user's own sent messages included (\"You\"); from an app Nook only reads notifications of, only what came in. With query: the messages in every chat that hold all its words, the user's own too, newest first. Without chat and query: the recent chats, newest first, with unread counts and the newest message. With chat (a name, optionally with app): that chat's messages.",
                schema: ["type": "object", "properties": [
                    "query": ["type": "string", "description": "Words to find in the messages of every chat, sent and received. Optional."],
                    "chat": ["type": "string", "description": "The chat's name (a person or group), number, or id when a name fits several chats. Leave empty for the overview."],
                    "app": ["type": "string", "description": "Only this app: telegram, instagram, messenger, signal, messages, slack, discord, teams…"],
                    "limit": ["type": "integer", "description": "How many messages of the chat (default 20, at most 50)."]
                ]],
                kind: .read,
                summarize: { input in
                    let query = AppData.string(input["query"]).trimmingCharacters(in: .whitespaces)
                    if !query.isEmpty { return tr("chats.tool.search", query) }
                    let chat = AppData.string(input["chat"]).trimmingCharacters(in: .whitespaces)
                    return chat.isEmpty ? tr("chats.tool.overview") : tr("chats.tool.chat", chat)
                },
                tag: { _ in ("", .neutral) },
                run: { input in
                    // Every chat that shows, the same way for every app (`ChatCaptureService.isShown`).
                    let capture = ChatCaptureService.shared
                    let inbox = capture.loadedInbox
                    let shown = inbox.sorted.filter(ChatInboxConnector.reveals)
                    let app = AppData.string(input["app"]).trimmingCharacters(in: .whitespaces).lowercased()
                    let appID = app.isEmpty ? nil : (MessagingApps.app(named: app)?.id ?? app)
                    let query = AppData.string(input["query"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !query.isEmpty {
                        let threads = shown.filter { appID == nil || $0.app == appID }
                        let found = ChatInbox.search(threads, query: query)
                        return found.isEmpty ? "No message in the chats holds \"\(query)\"." : "Messages with \"\(query)\" (newest first):\n" + found
                    }
                    let chat = AppData.string(input["chat"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !chat.isEmpty else {
                        let threads = shown.filter { appID == nil || $0.app == appID }
                        return threads.isEmpty ? "No chats collected yet." : "Recent chats (newest first):\n" + ChatInbox.overview(threads, limit: 20)
                    }
                    let thread: InboxThread
                    switch inbox.pick(chat, app: appID, among: ChatInboxConnector.reveals) {
                    case .one(let found): thread = found
                    case .several(let threads): return ChatInbox.which(chat, among: threads)
                    case .none:
                        let names = shown.prefix(12).map(\.name).joined(separator: ", ")
                        return "No collected chat is called \"\(chat)\". Recent chats: \(names.isEmpty ? "none" : names)."
                    }
                    // Clamped before it becomes an Int: a huge or non-finite number would trap.
                    let requested = AppData.number(input["limit"]) ?? 20
                    let limit = requested.isFinite ? Int(min(max(requested, 1), 50)) : 20
                    let appName = MessagingApps.app(id: thread.app)?.name ?? thread.app
                    let details = ChatInbox.details(thread)
                    return "\(appName) chat with \(thread.name):\n" + (details.isEmpty ? "" : details + "\n\nMessages:\n")
                        + ChatInbox.transcript(thread, limit: limit)
                }
            ),
            ToolSpec(
                name: "chat_send",
                description: "Sends a message from the user's own account to an existing chat in one of their chat apps (WhatsApp, Telegram, Slack, Teams, Messages, Instagram, Messenger, Signal…), the way the user would answer it in Nook's Chats tab. Use when the user asks to message or answer someone in a chat app. Write the message as the user would, in their language and tone, without a signature. A reply answers the chat's newest messages: read the chat first with chat_inbox, and when its newest message is days old, tell the user so instead of answering it as if it were new. The user sees the exact text and chat and approves before anything is sent.",
                schema: ["type": "object", "properties": [
                    "to": ["type": "string", "description": "The chat's name (a person or group) as chat_inbox shows it, its number, or its id when a name fits several chats."],
                    "app": ["type": "string", "description": "The chat's app as chat_inbox shows it: whatsapp, telegram, slack, teams, messages, instagram… Give it whenever the chat's app is known."],
                    "message": ["type": "string", "description": "The full text to send."],
                ], "required": ["to", "message"]],
                kind: .action,
                summarize: { input in
                    let to = AppData.string(input["to"]).trimmingCharacters(in: .whitespaces)
                    let app = AppData.string(input["app"]).trimmingCharacters(in: .whitespaces)
                    let name = app.isEmpty ? tr("chats.source.title") : (MessagingApps.app(named: app)?.name ?? app)
                    // The chat by its name, never its id: "WhatsApp → Anna", not "WhatsApp → whatsapp#316…".
                    let chat = ChatInboxConnector.shownChat(to, app: app)
                    return tr("chats.tool.send", chat?.app ?? name, chat?.name ?? to, AppData.string(input["message"]))
                },
                tag: { _ in (tr("plan.tag.sends"), .caution) },
                run: { input in
                    let capture = ChatCaptureService.shared
                    let app = AppData.string(input["app"]).trimmingCharacters(in: .whitespaces).lowercased()
                    let appID = app.isEmpty ? nil : (MessagingApps.app(named: app)?.id ?? app)
                    let chat = AppData.string(input["to"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let text = AppData.string(input["message"])
                    // A name that fits two chats is never sent to a guess: Nook asks which one.
                    let thread: InboxThread
                    switch capture.loadedInbox.pick(chat, app: appID, among: ChatInboxConnector.reveals) {
                    case .one(let found): thread = found
                    case .several(let threads): throw NookError(ChatInbox.which(chat, among: threads))
                    case .none:
                        let names = capture.loadedInbox.sorted.filter(ChatInboxConnector.reveals).prefix(12).map(\.name).joined(separator: ", ")
                        throw NookError("No chat is called \"\(chat)\". Recent chats: \(names.isEmpty ? "none" : names).")
                    }
                    let appName = MessagingApps.app(id: thread.app)?.name ?? thread.app
                    // The same route and checks as the Chats tab (`runInChat`): what Nook can only read is said, not sent.
                    guard let route = AppModel.shared.chatRoute(for: thread) else {
                        throw NookError(tr("chats.tool.readOnly", appName, thread.name))
                    }
                    try await AppModel.shared.sendChatText(text, route: route, chat: thread.name, thread: thread.id)
                    return "\(appName) message sent to \(thread.name)."
                }
            )
        ]
    }
}
