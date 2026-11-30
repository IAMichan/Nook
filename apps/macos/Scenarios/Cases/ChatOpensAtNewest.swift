import AppKit
import SwiftUI

/// Opening a chat (any chat app: they all show `ChatTranscript`) shows its newest message, and the chat stays there
/// while what comes in the first moments settles: the chat's history from its app, pictures and link cards that grow a
/// message, the read mark, and the window changing width (the side panel, the sidebar), which wraps every message anew.
/// It used to end up somewhere up in the history now and then, and stay there.
///
/// It hosts the real transcript in a window that is never on screen, opens a chat several times with those changes in
/// a different order each time, and checks, once each has settled, that the view is at its end.
final class ChatOpensAtNewest: Scenario {
    /// How far from its end the view may rest and still count as there.
    static let margin = 2.0

    func testChatOpensAtNewest() throws {
        try scenario("A chat opens at its newest message and stays there while it settles") { _, screen, app in
            let model = ChatOpenModel()
            let host = NSHostingView(rootView: ChatOpenHost(model: model))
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

            var misses: [String] = []
            for round in 0..<8 {
                model.open(round: round)
                screen.settle(0.4)
                guard let scrollView = Self.scrollView(in: host) else {
                    throw ScenarioFailure.couldNotRun("the chat's scroll view was not found")
                }
                var rng = SeededGenerator(seed: UInt64(round + 1))
                // What comes in after opening, in an order of its own each round.
                let changes: [(String, () -> Void)] = [
                    ("history", { model.history() }),
                    ("grow", { model.grow(using: &rng) }),
                    ("narrow", { Self.width(window, 420) }),
                    ("wide", { Self.width(window, 720) }),
                    ("read mark", { model.markRead() }),
                    ("message", { model.arrive() }),
                    ("grow above", { model.growAbove() }),
                    // The scroll view moving up by itself, with no step of yours: SwiftUI does that when messages wrap
                    // anew or a picture takes its size (the agent conversations measured it, 2026-11-26).
                    ("moved by itself", { Self.nudge(scrollView, up: 300) }),
                ].shuffled(using: &rng)
                for (name, change) in changes {
                    change()
                    // A frame or two between changes, as they come in the first moments.
                    for _ in 0..<3 {
                        screen.refresh()
                        RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                    }
                    let off = Self.offEnd(scrollView)
                    if ProcessInfo.processInfo.environment["CHAT_OPEN_TRACE"] != nil {
                        log(String(format: "round %d, %@: %.0f pt off the end", round, name, off))
                    }
                }
                screen.settle(1.0)
                let off = Self.offEnd(scrollView)
                if off > Self.margin {
                    misses.append(String(format: "round %d: %.0f pt above the newest message", round, off))
                    if misses.count == 1 { try app.screenshot("opened up in the history") }
                }
            }
            try app.screenshot("opened chat")
            log("misses: \(misses.isEmpty ? "none" : misses.joined(separator: "; "))")
            if !misses.isEmpty {
                throw ScenarioFailure.assertion("\(misses.count) of 8 chats did not stay at their newest message: \(misses.joined(separator: "; "))")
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

    /// Moves the clip view up as the scroll view does by itself: no wheel step, no key.
    private static func nudge(_ scrollView: NSScrollView, up: Double) {
        let clip = scrollView.contentView
        let y = max(-Double(clip.contentInsets.top), Double(clip.bounds.origin.y) - up)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    private static func width(_ window: NSWindow, _ width: Double) {
        var frame = window.frame
        frame.size.width = width
        window.setFrame(frame, display: false)
    }

    private static func scrollView(in root: NSView) -> NSScrollView? {
        if let scroll = root as? NSScrollView { return scroll }
        for view in root.subviews { if let found = scrollView(in: view) { return found } }
        return nil
    }
}

/// A chat that opens with the few messages this Mac has, then gets the rest of its history, taller messages, a read
/// mark and a new message, as a chat app's bridge sends them in the first moments.
@MainActor
final class ChatOpenModel: ObservableObject {
    @Published var bubbles: [ChatBubble] = []
    @Published var newFrom: String?
    /// A new transcript per chat, as the Chats tab makes.
    @Published var chat = 0
    private var all: [ChatBubble] = []
    private var next = 0
    private var older = 0

    func open(round: Int) {
        next = 200
        all = (0..<200).map { Self.bubble($0, round: round) }
        bubbles = Array(all.suffix(6))
        newFrom = nil
        older = 0
        chat = round
    }

    func history() {
        // The whole history at once, with the messages already shown (as the bridge sends them).
        let shown = Set(bubbles.map(\.id))
        bubbles = all.filter { !shown.contains($0.id) } + bubbles
    }

    /// A few of the last messages get a picture or a link's card: taller.
    func grow(using rng: inout SeededGenerator) {
        guard !bubbles.isEmpty else { return }
        for _ in 0..<3 {
            let index = max(bubbles.count - 1 - Int.random(in: 0..<min(6, bubbles.count), using: &rng), 0)
            bubbles[index].text += "\n" + String(repeating: "A link's card that came in late and made this taller. ", count: 4)
        }
    }

    /// A message far above what is in view grows.
    func growAbove() {
        guard bubbles.count > 40 else { return }
        bubbles[bubbles.count - 40].text += "\n" + String(repeating: "Taller now. ", count: 30)
    }

    /// The chat's app sends older messages a moment after it is asked (a chat too short to scroll asks at once).
    func loadOlder() async -> Bool {
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard older < 60 else { return false }
        let page = (0..<30).map { Self.bubble(-1 - older - $0, round: chat) }.reversed()
        older += 30
        bubbles.insert(contentsOf: page, at: 0)
        return true
    }

    func markRead() {
        guard bubbles.count > 12 else { return }
        newFrom = bubbles[bubbles.count - 10].id
    }

    func arrive() {
        bubbles.append(Self.bubble(next, round: chat))
        next += 1
    }

    private static func bubble(_ index: Int, round: Int) -> ChatBubble {
        let filler = String(repeating: "and a few more words to wrap the line ", count: ((index + 1000) * 7 + round) % 6)
        return ChatBubble(id: "c\(round)-m\(index)", text: String(format: "Message %05d %@", index + 1000, filler), time: "12:00",
                          date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 2_400),
                          fromMe: index % 3 == 0)
    }
}

private struct ChatOpenHost: View {
    @ObservedObject var model: ChatOpenModel

    var body: some View {
        ChatTranscript(bubbles: model.bubbles, contact: "Sam \(model.chat)", fills: true,
                       onLoadOlder: { await model.loadOlder() }, newFrom: model.newFrom)
            .id(model.chat)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The same changes in the same order for a round on every run.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
