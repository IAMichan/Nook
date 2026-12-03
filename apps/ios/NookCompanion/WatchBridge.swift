import Foundation
import Observation
import UIKit
import WatchConnectivity

/// The iPhone's half of Nook on the Apple Watch (docs/COMPANION.md › Apple Watch, `WatchLink`). The watch asks, the
/// iPhone sends it to the Mac with its own pairing and hands back the answer; and whenever the list of sessions changes
/// the iPhone leaves it in the watch's application context, so the watch shows what needs you the moment it opens.
/// A request from the watch wakes the app in the background: it answers without opening a live connection.
@MainActor
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    private var lastSent: WatchSnapshot?
    private var lastGlance: WatchGlance?
    /// The snapshot last seen in the client, and the send that waits for the list to settle.
    private var lastSeen: WatchSnapshot?
    private var pendingSend: Task<Void, Never>?

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        observe()
    }

    /// The list, the computer's name and whether it is connected, read while Observation tracks them: a change to one
    /// of them reads them again (and tracks again) on the next turn of the main loop.
    private func observe() {
        let snapshot = withObservationTracking {
            let client = CompanionClient.shared
            return WatchSnapshot(paired: client.phase != .unpaired, macName: client.macName,
                                 connected: client.phase == .connected,
                                 sessions: client.sessions.map(WatchLink.trim), updated: 0)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        schedule(snapshot)
    }

    /// Sent when it changed, once it held still for two seconds, so a list that streams in does not flood the watch.
    private func schedule(_ snapshot: WatchSnapshot) {
        guard snapshot != lastSeen else { return }
        lastSeen = snapshot
        pendingSend?.cancel()
        pendingSend = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.publish(snapshot)
        }
    }

    private func publish(_ snapshot: WatchSnapshot) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        var snapshot = snapshot
        snapshot.updated = Date().timeIntervalSince1970
        // The newest sessions while the whole list would not fit.
        while let data = try? WatchLink.encode(snapshot), data.count > WatchLink.maxMessage, !snapshot.sessions.isEmpty {
            snapshot.sessions.removeLast(max(1, snapshot.sessions.count / 4))
        }
        guard let data = try? WatchLink.encode(snapshot) else { return }
        try? session.updateApplicationContext([WatchLink.snapshotKey: data])
        lastSent = snapshot
        sendGlance(snapshot, over: session)
    }

    /// The complication's count, sent as complication user info while one is on the face: that wakes the watch app even
    /// when it is not open, so the face is current. Only for a change in what it shows, since the system allows a
    /// limited number a day (`remainingComplicationUserInfoTransfers`).
    private func sendGlance(_ snapshot: WatchSnapshot, over session: WCSession) {
        let glance = WatchGlance(sessions: snapshot.sessions, connected: snapshot.connected, updated: snapshot.updated)
        guard session.isComplicationEnabled, !(lastGlance?.sameAs(glance) ?? false),
              session.remainingComplicationUserInfoTransfers > 0, let data = try? JSONEncoder().encode(glance) else { return }
        session.transferCurrentComplicationUserInfo([WatchGlance.key: data])
        lastGlance = glance
    }

    /// Sends the watch's request to the active computer and answers with what the watch shows.
    func handle(_ data: Data) async -> WatchReply {
        guard var request = try? WatchLink.decode(CompanionRequest.self, from: data) else { return WatchReply(problem: .notAllowed) }
        guard WatchLink.allowedOps.contains(request.op) else { return WatchReply(problem: .notAllowed) }
        let client = CompanionClient.shared
        guard client.phase != .unpaired else { return WatchReply(problem: .unpaired) }
        // Stamped by the iPhone: the computer checks the time against the clock it knows of this iPhone.
        request.sent = Date().timeIntervalSince1970
        // Done in the background too: the system gives a woken app a little time, this asks for enough to finish.
        let task = UIApplication.shared.beginBackgroundTask(withName: "nook.watch.request")
        defer { UIApplication.shared.endBackgroundTask(task) }

        if WatchLink.writes.contains(request.op) {
            switch await client.deliver(request) {
            case .sent(let response): return WatchReply(response: WatchLink.trim(response))
            case .waiting: return WatchReply(waiting: true)
            case .refused: return WatchReply(problem: .refused)
            }
        }
        guard let response = await client.reply(to: request) else { return WatchReply(problem: .unreachable) }
        if response.ok, !Self.reads.contains(request.op) {
            // What the watch decided shows on the iPhone too.
            Task { await client.refresh() }
        }
        return WatchReply(response: WatchLink.trim(response), problem: response.ok ? nil : .refused)
    }

    private static let reads: Set<CompanionOp> = [.list, .timeline, .chats, .chat, .inbox, .inboxChat]
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        Task { @MainActor in
            // A watch that was just set up gets the list now, not with the next change.
            if let last = self.lastSent { self.publish(last) }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Another watch was paired: start over with it.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            if let last = self.lastSent { self.publish(last) }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in
            let answer = await self.handle(messageData)
            reply((try? WatchLink.encode(answer)) ?? Data())
        }
    }
}
