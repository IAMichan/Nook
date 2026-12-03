import SwiftUI
import UIKit

// The one scroll view every conversation on the phone reads in: a session, a chat with Nook, and a chat in your apps.
//
// It keeps what you read where it is. It opens at the newest message and follows what arrives only while you are at the
// end; once you scroll up it holds still, however much the agent writes, and an arrow over the composer brings you back.
// What floats over the end (the arrow, "Working for 12s") is an overlay, so it never changes the room the conversation
// has: a floating control that took room in the layout moved the text each time it came and went, and with the end
// tracked by distance that could flip back and forth while you read.

/// What a conversation's content and dock may ask of its scroll view.
@MainActor
struct ConversationScrollControl {
    fileprivate let proxy: ScrollViewProxy
    fileprivate let follow: () -> Void
    fileprivate let land: () -> Void

    /// To the newest message, and following again from there (after you send something, for instance).
    func scrollToEnd(animated: Bool = true) {
        follow()
        if animated {
            withAnimation(Theme.reveal) { proxy.scrollTo(ConversationScrollEnd.id, anchor: .bottom) }
        } else {
            proxy.scrollTo(ConversationScrollEnd.id, anchor: .bottom)
        }
    }

    /// A row at the top of the screen, without animation, and the conversation holds still there: a chat opens at the
    /// first message you had not read. Where that row is near the end anyway, the conversation follows the end again.
    func land(on id: some Hashable) {
        land()
        proxy.scrollTo(id, anchor: .top)
    }

    /// A row by its id, without animation: after an older page came in above it, so it stays where you read it.
    func scrollTo(_ id: some Hashable, anchor: UnitPoint = .top) {
        proxy.scrollTo(id, anchor: anchor)
    }
}

enum ConversationScrollEnd {
    static let id = "conversation-end"
    /// Closer than this to the end counts as reading the end again.
    static let near: CGFloat = 32
    /// Farther than this, you left it to read; in between nothing changes, so the state never flickers.
    static let far: CGFloat = 120
}

/// A conversation that stays put while you read it (see the top of this file).
struct ConversationScroll<Content: View, Floating: View, Dock: View>: View {
    /// Changes whenever something new arrives at the end: a message, a step, text that streams in.
    let followKey: AnyHashable
    /// Room kept free under the last message for what floats over the end.
    var floatingRoom: CGFloat = 0
    @ViewBuilder var content: (ConversationScrollControl) -> Content
    /// Over the end of the conversation, beside the arrow back to it: "Working for 12s", for instance.
    @ViewBuilder var floating: () -> Floating
    /// Under the conversation: the composer, or what waits on you.
    @ViewBuilder var dock: (ConversationScrollControl) -> Dock

    @State private var atEnd = true
    /// Moved away from the end by `land(on:)`, not by your finger: the next move counts as leaving the end.
    @State private var landing = false
    /// Before iOS 18: the bottom of the part of the scroll view you see (`LegacyEndTracker`).
    @State private var visibleBottom: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            let control = ConversationScrollControl(proxy: proxy, follow: { atEnd = true }, land: {
                landing = true
                // A landing that did not move the conversation (it was there already) is no landing later on.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { landing = false }
            })
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    content(control)
                    Color.clear
                        .frame(height: max(1, floatingRoom))
                        .id(ConversationScrollEnd.id)
                }
                .modifier(LegacyEndTracker(atEnd: $atEnd, visibleBottom: visibleBottom))
            }
            .coordinateSpace(name: LegacyEndTracker.space)
            .background {
                if #unavailable(iOS 18) {
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { visibleBottom = geometry.size.height - geometry.safeAreaInsets.bottom }
                            .onChange(of: geometry.size.height - geometry.safeAreaInsets.bottom) { _, bottom in visibleBottom = bottom }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(EndAnchor(atEnd: atEnd))
            .modifier(EndTracker(atEnd: $atEnd, landing: $landing))
            .modifier(KeepsEndAboveKeyboard(control: control))
            .onAppear { proxy.scrollTo(ConversationScrollEnd.id, anchor: .bottom) }
            // New at the end: followed only while you are there, without an animation that would wobble while text
            // streams in. Scrolled up, nothing moves.
            .onChange(of: followKey) { _, _ in
                guard atEnd else { return }
                proxy.scrollTo(ConversationScrollEnd.id, anchor: .bottom)
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: Theme.Spacing.md) {
                    floating()
                    if !atEnd {
                        ScrollToEndButton { control.scrollToEnd() }
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, Theme.Spacing.md)
                .animation(Theme.reveal, value: atEnd)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                dock(control)
                    // The dock grows and shrinks (the queue, sub-agents, a reply tray, a taller message): that changes
                    // the room the conversation has, not its content, so the scroll view keeps its offset and the end
                    // would slide under the dock and the floating "Working for…". While you read the end, it stays in
                    // sight. On the next turn of the run loop: the scroll view takes the dock's new inset only after
                    // this layout pass, and a scroll before that lands where the end was.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                        guard atEnd else { return }
                        DispatchQueue.main.async { proxy.scrollTo(ConversationScrollEnd.id, anchor: .bottom) }
                    }
            }
        }
        // A conversation gets the whole height on the phone, as a chat app gives it: the tabs step aside while you read
        // and write, and come back with the list (the back button, or a swipe). What waits elsewhere still reaches you
        // through pushes, and the tabs keep their counts for when you are back.
        .toolbar(.hidden, for: .tabBar)
    }
}

/// The round arrow back to the newest message.
struct ScrollToEndButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(icon: "arrow.down")
                .font(Theme.font(14, .semibold))
                .foregroundStyle(Theme.paper)
                .frame(width: 44, height: 44)
                .floatingGlass(Circle())
        }
        .buttonStyle(PressFade())
        .accessibilityLabel("Scroll to end")
    }
}

/// Where the conversation stays when its size changes (iOS 18): at the end while you read the end, so new text pushes
/// the older text up; at what you read once you scrolled up, so text that arrives below never moves it. It opens at the
/// end either way. Before iOS 18 the scroll view keeps its offset, and `onAppear` opens it at the end.
private struct EndAnchor: ViewModifier {
    let atEnd: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(atEnd ? .bottom : .top, for: .sizeChanges)
        } else {
            content
        }
    }
}

/// When the keyboard comes up to write, the conversation goes to its newest message and follows from there, as a chat
/// app does: what you answer stays in sight right above the box instead of disappearing behind the keyboard. Once when
/// the keyboard starts to come, and again the moment it is up (its own notification, not a guessed delay: the room it
/// takes is only there after its animation, which lasts longer with a hardware keyboard's bar or a slow phone).
private struct KeepsEndAboveKeyboard: ViewModifier {
    let control: ConversationScrollControl

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                control.scrollToEnd(animated: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                control.scrollToEnd()
            }
    }
}

/// How far the end is (iOS 18), with room between "at the end" and "left it" so the state does not flicker. Only your
/// own scrolling leaves the end: a long answer that arrives makes the content taller before the scroll view has
/// followed it, and that must not count as you scrolling away.
private struct EndTracker: ViewModifier {
    @Binding var atEnd: Bool
    /// Moved by `ConversationScrollControl.land(on:)`: away from the end counts without your finger, once.
    @Binding var landing: Bool
    @State private var scrolling = false

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content
                .onScrollPhaseChange { _, phase in
                    scrolling = phase == .interacting || phase == .decelerating
                }
                .onScrollGeometryChange(for: EndDistance.self) { geometry in
                    let visible = geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
                    if geometry.contentSize.height <= visible { return .near }
                    let maxOffset = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height
                    return EndDistance(maxOffset - geometry.contentOffset.y)
                } action: { _, distance in
                    switch distance {
                    case .near where !atEnd: atEnd = true
                    case .far where atEnd && scrolling: atEnd = false
                    case .far, .between:
                        if landing, atEnd { atEnd = false }
                    default: break
                    }
                    landing = false
                }
        } else {
            content
        }
    }
}

/// Before iOS 18: the same distance, from where the content's bottom sits in the scroll view.
private struct LegacyEndTracker: ViewModifier {
    static let space = "conversation-scroll"
    @Binding var atEnd: Bool
    let visibleBottom: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content
        } else {
            content
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: ContentBottom.self, value: geometry.frame(in: .named(Self.space)).maxY)
                })
                .onPreferenceChange(ContentBottom.self) { bottom in
                    guard visibleBottom > 0 else { return }
                    switch EndDistance(bottom - visibleBottom) {
                    case .near where !atEnd: atEnd = true
                    case .far where atEnd: atEnd = false
                    default: break
                    }
                }
        }
    }
}

private enum EndDistance: Equatable {
    case near, between, far

    init(_ distance: CGFloat) {
        if distance < ConversationScrollEnd.near {
            self = .near
        } else if distance > ConversationScrollEnd.far {
            self = .far
        } else {
            self = .between
        }
    }
}

private struct ContentBottom: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
