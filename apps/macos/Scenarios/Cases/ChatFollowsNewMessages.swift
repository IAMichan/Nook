import AppKit
import SwiftUI

/// An open chat you are at the end of shows each new message in full (any chat app: they all show `ChatTranscript`).
/// A message from someone else comes with the read strip ("1 new", "Read in Nook") above the field, which makes the chat
/// shorter while the new message glides in. The glide aimed at where the message was when it started and ended with
/// it half under that strip, near enough to the end that nothing put it right (2026-12-04).
///
/// It hosts the real transcript above a strip that comes and goes, in a window that is never on screen, lets messages
/// arrive with the strip appearing at a different moment each round, and checks, once each has settled, that the view
/// is at its end.
final class ChatFollowsNewMessages: Scenario {
    /// How far from its end the view may rest and still count as there.
    static let margin = 2.0
    static let rounds = 12
    static let leftRounds = 4

    func testChatFollowsNewMessages() throws {
        try scenario("An open chat shows a new message in full, also when the read strip comes up with it") { _, screen, app in
            let model = ChatFollowModel()
            let host = NSHostingView(rootView: ChatFollowHost(model: model))
            host.sizingOptions = []
            // Far outside every screen and never ordered in: nothing shows, nothing takes focus.
            let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 560, height: 640),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
            defer { window.close() }
            screen.window = window
            screen.settle(0.5)
            // Past the first moments after opening, in which what comes in is simply there without a glide.
            screen.settle(2.5)

            var misses: [String] = []
            for round in 0..<Self.rounds {
                guard let scrollView = Self.scrollView(in: host) else {
                    throw ScenarioFailure.couldNotRun("the chat's scroll view was not found")
                }
                // Each round its own mix: someone typing first (their bubble goes as the message comes), the strip
                // sliding in or simply there, with the message or a few frames later, a tall message or a short one.
                let typingFirst = round % 2 == 1
                let animated = (round / 2) % 2 == 1
                let delay = [0, 3, 8][(round / 4) % 3]
                let tall = round % 3 == 0
                // The strip from the last message stays half of the rounds, as it does until the chat is read.
                if model.strip, round % 4 < 2 {
                    withAnimation(NookTheme.reveal) { model.strip = false }
                }
                screen.settle(0.6)
                if typingFirst {
                    model.typing = "Sam is typing…"
                    screen.settle(0.8)
                    // Their typing bubble shows in full too.
                    let off = Self.offEnd(scrollView)
                    if off > Self.margin {
                        misses.append(String(format: "round %d: typing %.0f pt below the view", round, off))
                        if misses.count == 1 { try app.screenshot("typing under the strip") }
                    }
                }
                model.arrive(tall: tall)
                for frame in 0..<14 {
                    if frame == delay {
                        if animated { withAnimation(NookTheme.reveal) { model.strip = true } } else { model.strip = true }
                    }
                    screen.refresh()
                    RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                }
                screen.settle(1.0)
                let off = Self.offEnd(scrollView)
                if ProcessInfo.processInfo.environment["CHAT_FOLLOW_TRACE"] != nil {
                    log(String(format: "round %d (typing %d, animated %d, strip after %d frames, tall %d): %.0f pt off the end",
                               round, typingFirst ? 1 : 0, animated ? 1 : 0, delay, tall ? 1 : 0, off))
                }
                if off > Self.margin {
                    misses.append(String(format: "round %d: %.0f pt above the newest message", round, off))
                    if misses.count == 1 { try app.screenshot("new message under the strip") }
                }
            }
            // A scroll that never ended as far as the chat can tell: you left Nook for another app while it still glided
            // (which is also when the strip shows: the window is not in front), and the scroll view stayed in its
            // gesture. Nothing of yours moves the chat any more, so what comes in is followed again.
            for round in 0..<Self.leftRounds {
                guard let scrollView = Self.scrollView(in: host) else {
                    throw ScenarioFailure.couldNotRun("the chat's scroll view was not found")
                }
                withAnimation(NookTheme.reveal) { model.strip = false }
                screen.settle(0.6)
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
                screen.settle(2.5)
                model.arrive(tall: round % 2 == 0)
                for frame in 0..<14 {
                    if frame == round { withAnimation(NookTheme.reveal) { model.strip = true } }
                    screen.refresh()
                    RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                }
                screen.settle(1.0)
                let off = Self.offEnd(scrollView)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
                if ProcessInfo.processInfo.environment["CHAT_FOLLOW_TRACE"] != nil {
                    log(String(format: "left mid-scroll, round %d: %.0f pt off the end", round, off))
                }
                if off > Self.margin {
                    misses.append(String(format: "left mid-scroll, round %d: %.0f pt above the newest message", round, off))
                    if misses.count == 1 { try app.screenshot("new message under the strip") }
                }
            }
            try app.screenshot("chat with new messages")
            log("misses: \(misses.isEmpty ? "none" : misses.joined(separator: "; "))")
            if !misses.isEmpty {
                throw ScenarioFailure.assertion("\(misses.count) of \(Self.rounds + Self.leftRounds) new messages were not shown in full: \(misses.joined(separator: "; "))")
            }
        }
    }

    /// How far the scroll view stands above its end.
    private static func offEnd(_ scrollView: NSScrollView) -> Double {
        let clip = scrollView.contentView
        let content = Double(scrollView.documentView?.frame.height ?? 0)
        let end = max(-Double(clip.contentInsets.top), content + Double(clip.contentInsets.bottom) - Double(clip.bounds.height))
        return end - Double(clip.bounds.origin.y)
    }

    private static func scrollView(in root: NSView) -> NSScrollView? {
        if let scroll = root as? NSScrollView { return scroll }
        for view in root.subviews { if let found = scrollView(in: view) { return found } }
        return nil
    }
}

/// An open chat with enough history to scroll, a message coming in now and then, and the read strip under it.
@MainActor
final class ChatFollowModel: ObservableObject {
    @Published var bubbles: [ChatBubble] = (0..<60).map { ChatFollowModel.bubble($0, tall: false) }
    @Published var strip = false
    @Published var typing: String?
    private var next = 60

    /// A message from them, which ends their typing in the same moment, as their app sends it.
    func arrive(tall: Bool) {
        typing = nil
        bubbles.append(Self.bubble(next, tall: tall))
        next += 1
    }

    private static func bubble(_ index: Int, tall: Bool) -> ChatBubble {
        let filler = String(repeating: "and a few more words to wrap the line ", count: tall ? 5 : index % 3)
        return ChatBubble(id: "m\(index)", text: "Message \(index) \(filler)", time: "12:00",
                          date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 600),
                          fromMe: false)
    }
}

private struct ChatFollowHost: View {
    @ObservedObject var model: ChatFollowModel

    var body: some View {
        VStack(spacing: 0) {
            ChatTranscript(bubbles: model.bubbles, contact: "Sam", fills: true, typing: model.typing)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The read strip above the field, as the Chats tab shows it while the chat is unread.
            if model.strip {
                Color.gray.frame(height: 44)
            }
            Color.black.frame(height: 48)
        }
    }
}
