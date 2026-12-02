#if DEBUG
import Foundation

// `-NookDemo`: sample sessions, a conversation with Nook and chats, so the watch's screens can be looked at in the
// Simulator without an iPhone. `-NookDemoShow session|conversation|inbox|chat` opens that screen.
extension WatchClient {
    static var demo: Bool { ProcessInfo.processInfo.arguments.contains("-NookDemo") }

    static var demoRoute: WatchRoute? {
        switch UserDefaults.standard.string(forKey: "NookDemoShow") {
        case "session": return .session("s1")
        case "question": return .session("s2")
        case "conversation": return .conversation("c1")
        case "inbox": return .inbox
        case "chat": return .chat("w1")
        default: return nil
        }
    }

    func loadDemo() {
        let now = Date().timeIntervalSince1970
        let approval = SessionDigest.Item(id: "i1", kind: .approval, title: "Run swift test",
                                          detail: "swift test --filter CompanionRoutesTests", canAllow: true, options: [])
        let question = SessionDigest.Item(id: "i2", kind: .question, title: "Which relay should the fix use?",
                                          detail: "", canAllow: false, options: ["Nook's relay", "Your own"])
        let sessions = [
            SessionDigest(id: "s1", title: "Fix the relay backoff", agent: "Claude Code", attention: "approval", folder: "nook",
                          branch: "fix/relay", updated: now - 60, excerpt: "I'll run the route tests to check the fix.",
                          items: [approval]),
            SessionDigest(id: "s2", title: "Usage page in Settings", agent: "Codex", attention: "input", folder: "nook",
                          branch: nil, updated: now - 300, excerpt: "", items: [question]),
            SessionDigest(id: "s3", title: "Translate the watch strings", agent: "Gemini CLI", attention: "working",
                          folder: "nook", branch: nil, updated: now - 30, excerpt: "Adding the Dutch strings…", items: []),
            SessionDigest(id: "s4", title: "Release notes 0.9", agent: "Claude Code", attention: "ready", folder: "site",
                          branch: nil, updated: now - 4000, excerpt: "Done: the notes are in CHANGELOG.md.", items: []),
        ]
        snapshotForDemo(WatchSnapshot(paired: true, macName: "MacBook Pro", connected: true, sessions: sessions,
                                      updated: now - 20))
        demoTimelines = ["s1": [
            TimelineEntry(id: "t1", kind: .user, text: "The relay keeps backing off after the Mac wakes. Fix it.",
                          detail: nil, date: now - 600, failed: false),
            TimelineEntry(id: "t2", kind: .tool, text: "CompanionRelayClient.swift", detail: "Read", date: now - 560, failed: false),
            TimelineEntry(id: "t3", kind: .change, text: "+12 −3", detail: "CompanionRelayClient.swift", date: now - 400, failed: false),
            TimelineEntry(id: "t4", kind: .assistant, text: "The backoff now resets when the Mac wakes. I'll run the route tests to check the fix.",
                          detail: nil, date: now - 90, failed: false),
        ]]
        demoConversations = [
            ChatDigest(id: "c1", title: "Today", updated: now - 120, busy: false, waiting: false,
                       preview: "Two meetings, the first at 10:00."),
            ChatDigest(id: "c2", title: "Groceries", updated: now - 9000, busy: false, waiting: false, preview: "Added milk."),
        ]
        demoChatLines = ["c1": [
            ChatLine(id: "l1", fromNook: false, text: "What's on today?", date: now - 130, streaming: false, status: "",
                     failed: false, onMac: false),
            ChatLine(id: "l2", fromNook: true, text: "Two meetings: design review at 10:00 and lunch with Anna at 12:30.",
                     date: now - 120, streaming: false, status: "", failed: false, onMac: false),
        ]]
        demoInbox = [
            InboxChatDigest(id: "w1", app: "whatsapp", appName: "WhatsApp", name: "Anna", preview: "Lunch at 12:30?",
                            last: now - 200, unread: 2, canSend: true, ticks: nil, waitsInApp: true),
            InboxChatDigest(id: "t1", app: "telegram", appName: "Telegram", name: "Team", preview: "Jan: build is green",
                            last: now - 3000, unread: 0, canSend: false, ticks: nil, waitsInApp: false),
        ]
        demoInboxLines = ["w1": [
            InboxLine(id: "m1", text: "Are you coming today?", date: now - 400, sender: "", fromMe: false, attachment: nil,
                      ticks: nil, quoteSender: nil, quoteText: nil, reactions: []),
            InboxLine(id: "m2", text: "Yes!", date: now - 300, sender: "", fromMe: true, attachment: nil, ticks: "read",
                      quoteSender: nil, quoteText: nil, reactions: []),
            InboxLine(id: "m3", text: "Lunch at 12:30?", date: now - 200, sender: "", fromMe: false, attachment: nil,
                      ticks: nil, quoteSender: nil, quoteText: nil, reactions: []),
        ]]
    }
}
#endif

#if DEBUG
import SwiftUI
import WidgetKit

/// `-NookDemoShow complications`: the complication in each family, with something waiting and with nothing, to look at
/// without putting it on a face.
struct WatchComplicationsDemo: View {
    private let now = Date()

    var body: some View {
        let waiting = WatchGlance(waiting: 2, first: "Run swift test", working: 1, connected: true,
                                  updated: now.timeIntervalSince1970)
        let calm = WatchGlance(waiting: 0, first: nil, working: 1, connected: true, updated: now.timeIntervalSince1970)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                HStack(spacing: Theme.Spacing.lg) {
                    ComplicationView(entry: GlanceEntry(date: now, glance: waiting), drawnAs: .accessoryCircular)
                        .frame(width: 52, height: 52)
                        .clipShape(Circle())
                    ComplicationView(entry: GlanceEntry(date: now, glance: calm), drawnAs: .accessoryCircular)
                        .frame(width: 52, height: 52)
                        .clipShape(Circle())
                }
                ComplicationView(entry: GlanceEntry(date: now, glance: waiting), drawnAs: .accessoryRectangular)
                    .frame(height: 76)
                ComplicationView(entry: GlanceEntry(date: now, glance: calm), drawnAs: .accessoryRectangular)
                    .frame(height: 76)
                ComplicationView(entry: GlanceEntry(date: now, glance: waiting), drawnAs: .accessoryInline)
            }
            .padding(.horizontal, Theme.Spacing.sm)
        }
    }
}
#endif
