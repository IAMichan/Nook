import Foundation
import WatchConnectivity
import WatchKit

/// Nook on the Apple Watch (docs/COMPANION.md › Apple Watch). It holds no pairing of its own: every request goes to Nook
/// Companion on the iPhone (`WatchBridge` there), which sends it to the computer and hands back the answer
/// (`WatchLink`). What the iPhone last knew comes in the application context, so the list shows at once.
@MainActor
final class WatchClient: NSObject, ObservableObject {
    static let shared = WatchClient()

    @Published private(set) var snapshot: WatchSnapshot?
    /// The live list once the computer answered, else what the iPhone last sent.
    @Published private(set) var sessions: [SessionDigest] = []
    @Published private(set) var timelines: [String: [TimelineEntry]] = [:]
    @Published private(set) var conversations: [ChatDigest] = []
    @Published private(set) var chatLines: [String: [ChatLine]] = [:]
    @Published private(set) var inbox: [InboxChatDigest] = []
    @Published private(set) var inboxLines: [String: [InboxLine]] = [:]
    /// The iPhone can be reached right now.
    @Published private(set) var reachable = false
    /// Something to say for a moment: a refusal, or that a message waits on the iPhone.
    @Published var notice: String?
    /// Approvals and questions answered here, hidden until the computer drops them.
    private var answered: Set<String> = []

    var paired: Bool { snapshot?.paired ?? true }
    var macName: String { snapshot?.macName ?? "" }
    var ordered: [SessionDigest] { WatchSessions.ordered(sessions) }
    var needingYou: Int { sessions.filter(WatchSessions.needsYou).count }

    func start() {
        #if DEBUG
        if Self.demo { loadDemo(); return }
        #endif
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func take(_ snapshot: WatchSnapshot) {
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
        sessions = hidingAnswered(snapshot.sessions)
        keepGlance()
    }

    /// The complication's count, from the list as the watch has it now; the face is drawn again only when it changed.
    private func keepGlance() {
        let glance = WatchGlance(sessions: sessions, connected: snapshot?.connected ?? false,
                                 updated: snapshot?.updated ?? Date().timeIntervalSince1970)
        WatchComplications.keep(glance)
    }

    private func hidingAnswered(_ list: [SessionDigest]) -> [SessionDigest] {
        // Forget answers the computer no longer lists, keep hiding the others.
        let listed = Set(list.flatMap { $0.items.map(\.id) })
        answered.formIntersection(listed)
        return list.map { session in
            var session = session
            session.items.removeAll { answered.contains($0.id) }
            return session
        }
    }

    // MARK: Asking the iPhone

    enum Outcome {
        case done(CompanionResponse)
        /// It waits on the iPhone and goes as soon as the computer can be reached.
        case waiting
        case failed
    }

    @discardableResult
    func ask(_ request: CompanionRequest) async -> Outcome {
        #if DEBUG
        if Self.demo { return .failed }
        #endif
        guard WCSession.default.activationState == .activated, let data = try? WatchLink.encode(request) else {
            notice = String(localized: "Open Nook Companion on your iPhone.")
            return .failed
        }
        let reply: WatchReply
        do {
            let answer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                WCSession.default.sendMessageData(data, replyHandler: { continuation.resume(returning: $0) },
                                                  errorHandler: { continuation.resume(throwing: $0) })
            }
            reply = try WatchLink.decode(WatchReply.self, from: answer)
        } catch {
            notice = String(localized: "Your iPhone can't be reached.")
            return .failed
        }
        if reply.waiting {
            notice = String(localized: "Waiting on your iPhone until your computer can be reached.")
            return .waiting
        }
        guard let response = reply.response, reply.problem == nil, response.ok else {
            notice = Self.words(reply)
            return .failed
        }
        apply(response, to: request)
        return .done(response)
    }

    private static func words(_ reply: WatchReply) -> String {
        switch reply.problem {
        case .unpaired: return String(localized: "Pair Nook Companion on your iPhone with your computer first.")
        case .unreachable: return String(localized: "Your computer can't be reached.")
        case .notAllowed: return String(localized: "Not possible from your watch.")
        case .refused, nil:
            switch reply.response?.error {
            case .unknownItem, .unknownSession: return String(localized: "That has already been handled.")
            case .notAllowedFromPhone: return String(localized: "Not possible from your phone: open it on your Mac.")
            default: return String(localized: "Your Mac refused this.")
            }
        }
    }

    private func apply(_ response: CompanionResponse, to request: CompanionRequest) {
        if let list = response.sessions {
            let next = hidingAnswered(list.map(WatchLink.trim))
            if next != sessions { sessions = next }
            // The computer answered just now.
            WatchComplications.keep(WatchGlance(sessions: sessions, connected: true, updated: Date().timeIntervalSince1970))
        }
        if let timeline = response.timeline, let id = request.session { timelines[id] = timeline }
        if let list = response.conversations { conversations = list }
        if let lines = response.messages, let id = request.conversation ?? response.created { chatLines[id] = lines }
        if let list = response.inbox { inbox = list }
        if let lines = response.inboxLines, let id = request.item { inboxLines[id] = lines }
    }

    #if DEBUG
    // What `loadDemo` (WatchDemo.swift) fills in.
    func snapshotForDemo(_ snapshot: WatchSnapshot) { take(snapshot) }
    var demoTimelines: [String: [TimelineEntry]] { get { timelines } set { timelines = newValue } }
    var demoConversations: [ChatDigest] { get { conversations } set { conversations = newValue } }
    var demoChatLines: [String: [ChatLine]] { get { chatLines } set { chatLines = newValue } }
    var demoInbox: [InboxChatDigest] { get { inbox } set { inbox = newValue } }
    var demoInboxLines: [String: [InboxLine]] { get { inboxLines } set { inboxLines = newValue } }
    #endif

    // MARK: What the screens do

    func refresh() async {
        await ask(.versioned(.list))
    }

    func decide(_ session: SessionDigest, _ item: SessionDigest.Item, allow: Bool) async {
        answered.insert(item.id)
        sessions = hidingAnswered(sessions)
        keepGlance()
        WKInterfaceDevice.current().play(allow ? .success : .click)
        if case .done = await ask(CompanionRequest(op: .decide, session: session.id, item: item.id, allow: allow)) { return }
        answered.remove(item.id)
        await refresh()
    }

    func answer(_ session: SessionDigest, _ item: SessionDigest.Item, text: String) async {
        answered.insert(item.id)
        sessions = hidingAnswered(sessions)
        keepGlance()
        WKInterfaceDevice.current().play(.success)
        if case .done = await ask(CompanionRequest(op: .answer, session: session.id, item: item.id, text: text)) { return }
        answered.remove(item.id)
        await refresh()
    }

    func send(_ session: SessionDigest, text: String) async {
        if case .done = await ask(CompanionRequest(op: .send, session: session.id, text: text)) {
            WKInterfaceDevice.current().play(.success)
            await loadTimeline(session.id)
        }
    }

    func stop(_ session: SessionDigest) async {
        var request = CompanionRequest(op: .stop, session: session.id)
        // Only the turn you saw: a Stop that arrives late never stops work that started after it.
        request.turn = session.turn
        if case .done = await ask(request) { WKInterfaceDevice.current().play(.stop) }
    }

    func loadTimeline(_ sessionID: String) async {
        await ask(CompanionRequest(op: .timeline, session: sessionID))
    }

    func loadChats() async {
        await ask(CompanionRequest(op: .chats))
    }

    func loadChat(_ conversationID: String) async {
        await ask(CompanionRequest(op: .chat, conversation: conversationID))
    }

    /// Asks Nook; nil starts a new conversation. The conversation it went to, once the computer took it.
    func askNook(_ text: String, in conversationID: String?) async -> String? {
        guard case .done(let response) = await ask(CompanionRequest(op: .ask, text: text, conversation: conversationID)) else {
            return nil
        }
        WKInterfaceDevice.current().play(.success)
        let id = response.created ?? conversationID
        if let id { await loadChat(id) }
        return id
    }

    func loadInbox() async {
        await ask(CompanionRequest(op: .inbox))
    }

    func loadInboxChat(_ chatID: String) async {
        await ask(CompanionRequest(op: .inboxChat, item: chatID))
    }

    func sendInbox(_ text: String, to chatID: String) async {
        if case .done = await ask(CompanionRequest(op: .inboxSend, item: chatID, text: text)) {
            WKInterfaceDevice.current().play(.success)
            await loadInboxChat(chatID)
        }
    }

    func markRead(_ chatID: String) async {
        await ask(CompanionRequest(op: .inboxMark, item: chatID, allow: true))
    }
}

extension WatchClient: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext
        let reachable = session.isReachable
        Task { @MainActor in
            self.reachable = reachable
            self.takeContext(context)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.takeContext(applicationContext) }
    }

    /// The complication's count from the iPhone, also while the app is not open (`WatchBridge.sendGlance`).
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let data = userInfo[WatchGlance.key] as? Data,
              let glance = try? JSONDecoder().decode(WatchGlance.self, from: data) else { return }
        Task { @MainActor in WatchComplications.keep(glance) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            guard reachable != self.reachable else { return }
            self.reachable = reachable
        }
    }

    @MainActor
    private func takeContext(_ context: [String: Any]) {
        guard let data = context[WatchLink.snapshotKey] as? Data,
              let snapshot = try? WatchLink.decode(WatchSnapshot.self, from: data) else { return }
        take(snapshot)
    }
}
