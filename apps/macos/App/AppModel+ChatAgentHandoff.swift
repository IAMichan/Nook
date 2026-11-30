import Foundation

/// "@agent …" in a chat's answer field (`ChatAgentHandoff`): the new-session composer opens with the task and the chat
/// attached, the same for every chat app and for the Chats tab and a message card alike. Nothing is sent to the chat and
/// no session starts: you pick the project and the agent in the composer and start it yourself.
extension AppModel {
    /// A chat's messages as the agent reads them: who wrote each, its words (or its file's name), and when.
    static func agentLines(_ bubbles: [ChatBubble], contact: String) -> [ChatAgentHandoff.Line] {
        bubbles.map { bubble in
            var text = bubble.copyText
            if let attachment = bubble.attachment, !bubble.text.isEmpty, bubble.notice == nil {
                text += " [" + tr("chats.agent.file", attachment) + "]"
            }
            if let quote = bubble.quote, bubble.notice == nil {
                let quoted = quote.text.count > 80 ? String(quote.text.prefix(80)) + "…" : quote.text
                text = "(↪ \(quote.sender): \(quoted)) " + text
            }
            let speaker = bubble.notice != nil ? "" : (bubble.sender.isEmpty ? contact : bubble.sender)
            return ChatAgentHandoff.Line(speaker: speaker, text: text, date: bubble.date, mine: bubble.fromMe)
        }
    }

    /// Opens the new-session composer with `instruction` as the task and the chosen messages of the chat attached.
    func handChatToAgent(app: String, chat: String, instruction: String, lines: [ChatAgentHandoff.Line]) {
        let draft = ChatAgentHandoff.draft(instruction: instruction, app: app, chat: chat, lines: lines, you: tr("chat.you"))
        PromptLinkInbox.shared.pendingChat = ChatAgentRequest(text: draft.text, excerpts: draft.excerpts)
        openWorkspace(newSession: true)
    }
}
