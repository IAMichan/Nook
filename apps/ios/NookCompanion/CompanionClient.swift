import Foundation
import Network
import UIKit
import WidgetKit
import UserNotifications

/// The phone's side of the companion (docs/COMPANION.md, "Staying connected"). While the app is in front a supervisor
/// keeps one live connection to the Mac (`CompanionChannel`): it checks every route at once (`RouteProbe.pick`), connects
/// over the best one that answers, gets the sessions pushed when they change, and connects again with backoff when the
/// connection dies. A Mac that does not offer live connections yet is asked for the list every few seconds instead.
/// Messages written while the Mac is away wait in an outbox and go as soon as it answers again.
@MainActor
final class CompanionClient: ObservableObject {
    static let shared = CompanionClient()

    enum Phase: Equatable {
        case unpaired
        case pairing
        case connected
        case offline(String)
    }

    @Published private(set) var phase: Phase {
        // Any new state (connected again, offline shown, another Mac) ends a grace; while one runs the phase stays.
        didSet { endGrace() }
    }
    @Published private(set) var sessions: [SessionDigest] = []
    @Published private(set) var macName = ""
    @Published var notice: String?
    /// Set when a notification was tapped: the session to open.
    @Published var openSession: String?
    /// The session whose screen is open, so a push about it arrives without a banner.
    var visibleSession: String?
    /// Approvals and questions answered on this phone, hidden until the Mac drops them (`settle`).
    private var settledItems = SettledItems()
    /// A session opened to write to it ("Send a message" on a row): its screen puts the keyboard in its composer once.
    var focusComposer: String?
    /// A `nook://prompt` link that was opened: the New session sheet shows with its text.
    @Published var pendingPrompt: PromptLink?
    /// A quick action from the app's icon, for `RootView` to act on once (`AppShortcut`).
    @Published var pendingShortcut: AppShortcut?
    /// The session whose snooze moment is being picked (`SnoozeSheet`, shown by `RootView`).
    @Published var snoozing: SessionDigest?
    /// A session action that asks first (rename, delete, end), shown by `RootView` (`SessionPromptHost`).
    @Published var sessionPrompt: SessionPrompt?
    /// Whether the Mac has push set up (answer to the last `register`), nil while unknown.
    @Published private(set) var macPushReady: Bool?
    /// `CompanionFeature` values the Mac understands; empty for a Mac that only answers what waits.
    @Published private(set) var features: Set<String> = []
    /// Whether the active Mac advertises features this phone build does not recognize.
    @Published private(set) var hasUnrecognizedMacFeatures = false
    /// What a new session can start with, once asked.
    @Published private(set) var launchOptions: LaunchOptions?
    /// The conversation of each session that was opened, by session id.
    @Published private(set) var timelines: [String: [TimelineEntry]] = [:]
    /// Older pages of a session's conversation, asked for by scrolling up (`loadEarlier`), oldest first. Kept apart from
    /// `timelines`, which the Mac replaces whole; the screen joins the two (`conversation`).
    @Published private(set) var earlier: [String: [TimelineEntry]] = [:]
    /// Sessions whose conversation was paged back to its start.
    @Published private(set) var reachedStart: Set<String> = []
    /// Entries the Mac clipped, in full once asked for (`loadFullEntry`), by entry id.
    @Published private(set) var fullTexts: [String: String] = [:]
    /// The session on screen whose conversation follows live (`CompanionOp.watch`), kept across reconnects.
    private(set) var watchedSession: String?
    /// The chat open in the Chats tab, followed live (`watchChat`); watched again after a reconnect.
    private(set) var watchedChat: String?
    /// Nook's conversation open on screen, followed live (`watchConversation`); watched again after a reconnect.
    private(set) var watchedConversation: String?
    /// The screen that watches it: a screen that went away only stops its own watch, never a newer screen's.
    private var conversationOwner: UUID?
    /// When the watched conversation last changed on this phone: an answer that goes quiet for long is asked again.
    private(set) var conversationHeard = Date.distantPast
    /// The changed files of a session (`CompanionOp.diff`).
    @Published private(set) var diffs: [String: [DiffFileDigest]] = [:]
    /// The Mac's scheduled tasks (`CompanionFeature.scheduledTasks`), as `tasks` and `taskAct` last answered.
    @Published var scheduledTasks: [ScheduledTaskDigest]?
    /// Messages your Mac refused, per session, to edit and send again or to drop, so a
    /// rejected message is restored into the composer instead of lost.
    @Published var rejected: [RejectedMessage] = []
    /// Nook's own chats, and the messages of each one that was opened.
    @Published private(set) var conversations: [ChatDigest] = []
    @Published private(set) var chatLines: [String: [ChatLine]] = [:]
    /// With `CompanionFeature.nookChats`: the conversations the last search or the open archive found (`chatSearch`),
    /// nil while neither is asked for, and how many wait in the archive.
    @Published var nookFound: [ChatDigest]?
    /// The choices of Nook's composer as the Mac offers them now (`CompanionFeature.nookComposer`).
    @Published var nookComposer: NookComposerDigest?
    /// What Nook could do next that you put away here (its conversation and first step), hidden at once.
    @Published var dismissedSuggestions: Set<String> = []
    @Published private(set) var nookArchived = 0
    /// Nook's home as the Mac's Nook tab shows it (`CompanionOp.home`): For you, the agenda, the limits, what plays and
    /// where to start; nil until the Mac answered.
    @Published private(set) var home: HomeDigest?
    /// False when the Mac said Nook has no brain set up, so chatting cannot work yet.
    @Published private(set) var brainReady = true
    /// The Mac's Chats tab: every chat app in one inbox, and the messages of each chat that was opened, by chat id.
    @Published private(set) var inbox: [InboxChatDigest] = []
    @Published private(set) var inboxLines: [String: [InboxLine]] = [:]
    /// Who is typing in each chat that was opened, by chat id, as the Mac last said.
    @Published private(set) var inboxTyping: [String: [InboxTypist]] = [:]
    /// Unread messages in every chat, for the badge on the Chats tab.
    var inboxUnread: Int { inbox.reduce(0) { $0 + $1.unread } }
    /// With `CompanionFeature.chatActions`: whether a chat has older messages than the phone has, by chat id.
    @Published private(set) var inboxMore: [String: Bool] = [:]
    /// The chats the last search found (`inboxSearch`), and each chat's info as the Mac last said (`inboxInfo`).
    @Published private(set) var inboxFound: [InboxChatDigest] = []
    @Published private(set) var inboxInfo: [String: InboxChatInfo] = [:]
    /// Why the inbox may be empty: "chatsoff" (nothing is collected on the Mac) or "chatsaccess" (macOS does not let
    /// Nook read the notifications); nil when it is fine.
    @Published private(set) var inboxStatus: String?
    /// Messages that wait for the Mac (`CompanionOutbox`); a session shows its own.
    @Published private(set) var outbox = CompanionOutbox()
    /// The route the live connection (or the last answer) went over.
    @Published private(set) var activeRoute: CompanionRoute?
    /// Whether this app and Nook on the Mac speak a protocol both understand (`CompanionCompatibility`), and the Mac's
    /// app version, from the last `hello`, `list` or `subscribe` answer.
    @Published private(set) var compatibility: CompanionCompatibility = .ok
    @Published private(set) var macAppVersion: String?
    /// What the Mac lets this phone do (`CompanionScope` names), from the last answer that listed features; nil from a
    /// Mac without scopes, which allows everything.
    @Published private(set) var scopes: Set<String>?
    /// Every Mac this phone is paired with (`CompanionPairings`), the active one (the live connection goes there), and
    /// what waits on each of the others, checked now and then.
    @Published private(set) var macs: [PairedMac] = []
    @Published private(set) var activeMacID: String?
    @Published private(set) var otherSessions: [String: [SessionDigest]] = [:]
    /// Whether each other paired computer answered the last time it was checked (`refreshOthers`), by its id; a
    /// computer not checked yet is missing.
    @Published private(set) var otherReachable: [String: Bool] = [:]
    /// Pairing another Mac: the pairing screen shows while the current Mac stays paired.
    @Published var addingMac = false

    /// What kind of computer the active one is (a Mac, or Nook on Windows or Linux); a Mac until it says.
    var platform: CompanionPlatform { macs.first { $0.id == activeMacID }?.kind ?? .mac }
    /// A `bindKey` request is on its way (`bindDeviceKey`): answers to hello, list and subscribe meanwhile send no second.
    private var bindingKey = false
    /// When the active Mac last answered the list, live or (at launch) from what the phone kept (`CompanionCache`):
    /// while it cannot be reached the list says "Last updated HH:mm · not connected".
    @Published private(set) var lastUpdated: Date?
    /// Connected, and still catching up on what changed while the phone was away (after connecting, and after the app
    /// comes back to the front), a "synchronizing" step before "live". The header says so while it lasts.
    @Published private(set) var synchronizing = false
    /// The name of a Mac that removed this iPhone (`CompanionResponse.revoked`), until the user pairs again or lets it go.
    @Published var revokedMac: String?
    /// The conversation a question that waited in the outbox started, by its request id, once the Mac took it.
    @Published private(set) var askedConversations: [String: String] = [:]
    /// The pull requests of Agents › Pull requests on the Mac, each session's linked ones, and each one opened, by its
    /// address (`CompanionFeature.pullRequests`). Kept per Mac (`PullCache`), so they read without a connection.
    @Published var pulls: [PullDigest] = []
    @Published var pullsAt: Date?
    @Published var linkedPulls: [String: [PullDigest]] = [:]
    @Published var pullDetails: [String: PullDetailDigest] = [:]
    /// The issues of Agents › Issues on the Mac (`CompanionFeature.issues`), from every forge and tracker it reads.
    @Published var issues: [IssueDigest] = []
    /// The Mac's notification settings for its phones (`CompanionFeature.notifySettings`), once read.
    @Published var notify: CompanionNotifySettings?
    /// Sessions older than the live list (`CompanionOp.history`), paged in on request as the Mac's settled sessions;
    /// where the next page starts, and whether the last one came.
    @Published var olderSessions: [SessionDigest] = []
    @Published var olderCursor: String?
    @Published var olderEnded = false
    /// Sessions the Mac found for the words in the search field, the older ones included, and where more start.
    @Published var foundSessions: [SessionDigest] = []
    @Published var foundCursor: String?
    @Published var foundQuery = ""
    /// A gentle word when the Mac and this app work together but one speaks an older protocol (`CompanionVersionNotice`).
    @Published private(set) var versionNotice: CompanionVersionNotice?
    private(set) var pushToken: String?
    /// What the phone keeps of the active Mac's pull requests (`PullCacheStore`).
    var pullCache = PullCache()
    /// When the limits were last asked for the usage widget.
    var usageAskedAt: Date?

    /// The last answers of the active Mac, kept for the next launch (`CacheStore`), and the save that is coming.
    private var cache = CompanionCache()
    private var cacheSave: Task<Void, Never>?
    /// What waited when delivered notifications were last cleared (`DeliveredNotifications`).
    private var clearedPending: Set<String>?
    /// Deny and Reply buttons that could not reach their Mac (`NotificationRetries`).
    private var retries = RetryStore.load()
    /// Whether the app is in front; a Mac with `CompanionFeature.foreground` leaves out pushes while it is.
    private var inFront = false
    /// Answers to outbox entries that were sent, by request id, for the one waiting on it (`deliver`).
    private var drained: [String: CompanionResponse] = [:]

    private var pairings = CompanionPairings()
    private var link: PairingLink?
    /// The ways to reach the Mac, the best first (`CompanionRoutes`); what the Mac reports is learned into it.
    private(set) var routes: [CompanionRoute] = []
    /// Whether a `hello` or `list` answer told us what the Mac can do. An old Mac sends no `features`: then the
    /// empty set is known too, so a screen does not keep asking.
    private var featuresKnown = false
    /// When the Mac was last looked for on the network, so a Mac that is off is not searched on every attempt.
    private var lastSearch: Date?

    // The connection: one supervisor while the app is in front, one live channel at a time.
    private var supervisor: Task<Void, Never>?
    private var supervisorGeneration = 0
    private var channel: CompanionChannel?
    private var failures = 0
    /// Set to connect again at once instead of after a backoff: a better route answered, or the app is back after a break.
    private var replacing = false
    /// The sleep of the wait between attempts that is going on, if any: cancelled to cut it short (back in front,
    /// another network).
    private var pauseSleep: Task<Void, Never>?
    /// A better route found while connected over a later one, tried first next; held back for a while when it then fails.
    private var preferredRoute: CompanionRoute?
    private var cooldowns = RouteCooldowns()
    private var silentBackoff = SilentRouteBackoff()
    /// In-flight parallel replacement race started on foreground resume (`appBecameActive`).
    private var replacementTask: Task<Void, Never>?
    /// A pre-opened, pre-subscribed channel handed over from a parallel replacement race or zero-drop better-route upgrade.
    private var handedOff: RouteProbe.Connected?
    private var backgroundedAt: Date?
    private let pathMonitor = NWPathMonitor()
    private var pathSignature: String?
    private var draining = false
    /// Whether the phone has a network at all, and the last refusal the Mac gave a connection attempt, for
    /// "Why can't I connect?" (`CompanionDiagnosis`).
    private var isOnline = true
    private var lastRefusal: CompanionError?
    /// A live connection broke a moment ago: the phone keeps trying before it says the Mac is offline
    /// (`ConnectionGrace`), with the reason to show when that time runs out.
    private var grace = ConnectionGrace()
    private var graceTimer: Task<Void, Never>?
    private var graceReason = ""

    /// What the active Mac could do last time, and its outbox, each kept per Mac (`CompanionPairings.storageName`).
    private var featuresKey: String { storageName("companion.features") }
    var outboxName: String { storageName("companion-outbox.json") }

    private func storageName(_ base: String) -> String {
        guard let id = pairings.active?.id else { return base }
        return CompanionPairings.storageName(base, mac: id, legacyID: pairings.legacyID)
    }

    init() {
        pairings = PairingStore.load()
        phase = .unpaired
        loadActive()
        phase = link == nil ? .unpaired : .offline("")
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind = [NWInterface.InterfaceType.wifi, .wiredEthernet, .cellular].first { path.usesInterfaceType($0) }
            let signature = "\(kind.map { "\($0)" } ?? "other") \(path.gateways.map { "\($0)" }.joined(separator: ","))"
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(signature: signature, online: online) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "nook.companion.path"))
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-NookDemo") { loadDemo() }
        #endif
    }

    // MARK: Pairing

    /// Pairs with the code the Mac shows. The first request, `hello`, proves the phone holds the key; the Mac then keeps the
    /// device. It goes to every address in the code at once, so a phone that cannot resolve the Mac's .local name still
    /// pairs over one of its addresses.
    func pair(link text: String) {
        // A machine code pairs another computer to run sessions on, never a phone.
        guard let parsed = PairingLink.parse(text), !parsed.machine else { notice = String(localized: "That is not a valid pairing code."); return }
        phase = .pairing
        notice = nil
        let candidates = CompanionRoutes.initial(from: parsed)
        let name = UIDevice.current.name
        Task {
            do {
                guard let picked = await RouteProbe.pick(candidates, key: parsed.key, makeRequest: { CompanionRequest.versioned(.hello, text: name) }) else {
                    throw CompanionClientError.timeout
                }
                let response = picked.answer
                guard response.ok else { throw CompanionClientError.refused(response.error) }
                var next = pairings
                guard next.add(parsed, routes: candidates, platform: response.platform) else { throw CompanionClientError.tooManyMacs }
                guard PairingStore.save(next) else { throw CompanionClientError.storage }
                stopConnection()
                cacheActiveSessions()
                pairings = next
                loadActive()
                addingMac = false
                revokedMac = nil
                activeRoute = picked.route
                macName = response.macName ?? parsed.macName
                apply(response, to: CompanionRequest(op: .hello))
                Notifications.setBadge(sessions.needingYou)
                phase = .connected
                failures = 0
                superviseIfNeeded()
                await Notifications.requestAndRegister()
            } catch {
                phase = link == nil ? .unpaired : .offline(error.localizedDescription)
                notice = String(localized: "Pairing failed: \(error.localizedDescription) The code works once, for five minutes; make a new one on your computer.")
            }
        }
    }

    /// Unpairs from the active Mac; another paired Mac becomes the active one.
    func unpair() {
        stopConnection()
        Task { await LiveActivities.shared.endAll() }
        guard let id = pairings.active?.id else { phase = .unpaired; return }
        forgetActive(id)
    }

    /// The Mac removed this iPhone (`CompanionResponse.revoked`): its key is dead, so the pairing goes, with its push key
    /// (`PairingStore.save` keeps only those of paired Macs), its Live Activities and what was kept of it; the phone
    /// says so and offers to pair again, and goes on with another paired Mac if there is one.
    private func revoked() {
        guard let mac = pairings.active else { return }
        CompanionDiagnosticsLog.phone.record("revoked", ["macs": String(pairings.macs.count)])
        stopConnection()
        Task { await LiveActivities.shared.endAll() }
        if let key = mac.link?.key { PushKeyStore.forget(pairingKey: key) }
        revokedMac = mac.name
        forgetActive(mac.id)
    }

    /// Drops the active Mac's pairing and everything kept for it; another paired Mac becomes the active one.
    private func forgetActive(_ id: String) {
        cacheSave?.cancel()
        cacheSave = nil
        outbox = CompanionOutbox()
        OutboxStore.save(outbox, name: outboxName)
        UserDefaults.standard.removeObject(forKey: featuresKey)
        CacheStore.remove(mac: id)
        PullCacheStore.remove(mac: id)
        ClockOffsets.forget(id)
        DeviceKeyStore.forget(id)
        for entry in retries.waiting(for: id) { retries.remove(entry.id) }
        RetryStore.save(retries)
        pairings.remove(id)
        PairingStore.save(pairings)
        otherSessions[id] = nil
        // What was typed for this Mac's sessions and chats goes with it.
        PhoneDrafts().clear()
        // The widget showed this Mac's agents: they go with it (the next Mac's list fills it again).
        AppGroup.remove(AgentActivitySnapshot.fileName)
        WidgetCenter.shared.reloadTimelines(ofKind: AgentActivityWidgetKind.kind)
        loadActive()
        guard link != nil else { phase = .unpaired; return }
        phase = .offline("")
        superviseIfNeeded()
    }

    /// Makes another paired Mac the active one: the live connection moves there.
    func switchMac(to id: String) {
        guard id != pairings.active?.id, pairings.contains(id) else { return }
        CompanionDiagnosticsLog.phone.record("switchMac", ["macs": String(pairings.macs.count)])
        stopConnection()
        Task { await LiveActivities.shared.endAll() }
        cacheActiveSessions()
        pairings.select(id)
        PairingStore.save(pairings)
        loadActive()
        phase = .offline("")
        superviseIfNeeded()
        Task { await sendPushRegistration() }
    }

    /// The active Mac's sessions stay in the list under its name once another Mac is active.
    private func cacheActiveSessions() {
        guard let id = pairings.active?.id else { return }
        otherSessions[id] = sessions
        otherReachable[id] = phase == .connected
    }

    /// Takes in the active Mac: its pairing, routes, features and outbox; what was shown for the previous one goes.
    private func loadActive() {
        // What the previous Mac answered last is written before its place is taken.
        flushCache()
        let mac = pairings.active
        link = mac?.link
        routes = mac?.routes ?? []
        macName = mac?.name ?? ""
        macs = pairings.macs
        activeMacID = mac?.id
        if let id = mac?.id { otherSessions[id] = nil; otherReachable[id] = nil }
        // What the Mac could do last time, so a message written before the first answer can already wait in the outbox.
        features = Set(UserDefaults.standard.stringArray(forKey: featuresKey) ?? [])
        hasUnrecognizedMacFeatures = false
        outbox = OutboxStore.load(name: outboxName)
        // The last the phone saw of this Mac, until it answers: shown as not live ("Last updated …"), never over newer.
        cache = mac.map { CacheStore.load(mac: $0.id) } ?? CompanionCache()
        pullCache = mac.map { PullCacheStore.load(mac: $0.id) } ?? PullCache()
        pulls = pullCache.list
        pullsAt = pullCache.listAt.map(Date.init(timeIntervalSince1970:))
        linkedPulls = pullCache.linked
        pullDetails = pullCache.details.mapValues(\.detail)
        versionNotice = nil
        olderSessions = []
        olderCursor = nil
        olderEnded = false
        foundSessions = []
        foundCursor = nil
        foundQuery = ""
        sessions = cache.sessions
        timelines = cache.allTimelines
        launchOptions = cache.launch
        lastUpdated = cache.savedAt
        clearedPending = nil
        featuresKnown = false
        // Nook's chats and the Chats tab as the phone saw them last, so they read also while the Mac cannot be reached.
        conversations = cache.conversations
        chatLines = cache.allChatLines
        inbox = cache.inbox
        inboxLines = cache.allInboxLines
        inboxTyping = [:]
        inboxStatus = nil
        compatibility = .ok
        macAppVersion = nil
        scopes = nil
        macPushReady = nil
        activeRoute = nil
        preferredRoute = nil
        cooldowns = RouteCooldowns()
        silentBackoff.reset()
        lastRefusal = nil
        lastSearch = nil
        failures = 0
    }

    /// Keeps the active Mac's routes with its pairing.
    private func saveRoutes(_ next: [CompanionRoute]) {
        guard let id = pairings.active?.id else { return }
        pairings.setRoutes(next, for: id)
        PairingStore.save(pairings)
    }

    /// Writes what the active Mac answered last a moment from now, once for a burst of changes (a conversation that
    /// streams changes every second).
    private func scheduleCacheSave() {
        guard let id = activeMacID, cacheSave == nil else { return }
        cacheSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            // Cancelled: `flushCache` wrote it already and let go of this task.
            guard let self, !Task.isCancelled else { return }
            self.cacheSave = nil
            guard self.activeMacID == id else { return }
            // Copied here; encoded and written off the main thread (`CacheStore.save`).
            CacheStore.save(self.cache, mac: id)
        }
    }

    /// Writes a save that is still coming now (before another Mac becomes active).
    private func flushCache() {
        guard let pending = cacheSave, let id = activeMacID else { return }
        pending.cancel()
        cacheSave = nil
        CacheStore.save(cache, mac: id)
    }

    /// Asks every other paired Mac what waits there, for the Agents list; one that does not answer keeps what it said last.
    func refreshOthers() async {
        for mac in pairings.others {
            guard let key = mac.link?.key,
                  let picked = await RouteProbe.pick(mac.routes, key: key, makeRequest: { CompanionRequest.versioned(.list) }),
                  picked.answer.ok, let list = picked.answer.sessions else {
                otherReachable[mac.id] = false
                continue
            }
            // Only what that Mac lets this phone see comes back; an empty list is fine.
            otherSessions[mac.id] = list
            otherReachable[mac.id] = true
            learnPlatform(picked.answer.platform, for: mac.id)
            // Its notifications about what no longer waits go too; the badge stays the active Mac's.
            Notifications.clearAnswered(pending: DeliveredNotifications.pending(list), mac: mac.id, onlyMac: false, badge: nil)
        }
        let paired = Set(pairings.macs.map(\.id))
        for id in otherSessions.keys where !paired.contains(id) { otherSessions[id] = nil }
        for id in otherReachable.keys where !paired.contains(id) { otherReachable[id] = nil }
    }

    /// Keeps what a computer said it is (`CompanionResponse.platform`) with its pairing, for its name and icon.
    private func learnPlatform(_ platform: String?, for id: String) {
        guard pairings.setPlatform(platform, for: id) else { return }
        PairingStore.save(pairings)
        macs = pairings.macs
    }

    // MARK: Staying connected

    /// The app came to the front: connect, or check the connection. Probes the existing socket while racing a fresh
    /// replacement in parallel (`CompanionWakeup.replacementDelay` — immediate after a real break, 0.75s after a quick
    /// switch away): if the existing socket answers first, we keep it and resync; if the replacement connects first,
    /// we hand off with zero drop.
    func appBecameActive() {
        let wakeup = CompanionWakeup.onActive(backgroundedAt: backgroundedAt, now: Date())
        backgroundedAt = nil
        inFront = true
        LiveActivities.shared.inFront = true
        Task { await LiveActivities.shared.reconcile(sessions) }
        // Buttons on notifications that could not reach their Mac get another go, quietly.
        if !retries.entries.isEmpty { Task { await retryNotificationActions(mac: nil, quiet: true) } }
        guard link != nil else { return }
        // What other apps shared meanwhile goes to its Mac's outbox (`ShareQueue`).
        takeShares()
        guard supervisor != nil else {
            failures = 0
            superviseIfNeeded()
            return
        }
        wakeUp(resetBackoff: true)
        guard let channel else { return }
        if wakeup == .reconnect {
            CompanionDiagnosticsLog.phone.record("wakeup", ["action": "reconnect"])
        }
        raceReplacement(current: channel, delay: wakeup.replacementDelay)
    }

    func appWentToBackground() {
        backgroundedAt = Date()
        inFront = false
        LiveActivities.shared.inFront = false
        flushCache()
        // The Mac sends pushes again from now on (`CompanionFeature.foreground`); without this word it does after a few
        // seconds of silence anyway (`ForegroundPolicy`).
        guard let channel, channel.isOpen, can(CompanionFeature.foreground) else { return }
        let work = BackgroundWork("Nook: going to the background")
        Task {
            _ = try? await channel.request(CompanionRequest(op: .ping, foreground: false),
                                           timeout: CompanionTiming.probeTimeout(for: channel.route))
            work.end()
        }
    }

    private func superviseIfNeeded() {
        guard link != nil, supervisor == nil else { return }
        supervisorGeneration += 1
        let generation = supervisorGeneration
        supervisor = Task { [weak self] in
            await self?.supervise()
            // A supervisor that was replaced in the meantime (paired again) leaves its successor alone.
            if self?.supervisorGeneration == generation { self?.supervisor = nil }
        }
    }

    private func stopConnection() {
        replacementTask?.cancel()
        replacementTask = nil
        handedOff?.channel.close()
        handedOff = nil
        supervisor?.cancel()
        supervisor = nil
        channel?.close()
        channel = nil
    }

    /// Builds a `subscribe` request with the current foreground state and opt-in incremental deltas.
    private func makeSubscribeRequest() -> CompanionRequest {
        var req = CompanionRequest.versioned(.subscribe)
        req.foreground = inFront
        req.deltas = true
        return req
    }

    /// Races a liveness probe on `current` against a fresh `RouteProbe.connect` started after `delay` seconds.
    /// If `current` answers the probe first, the replacement race is cancelled and we resync; if a replacement
    /// connects first, we hand it off before closing `current` for a zero-drop swap.
    private func raceReplacement(current: CompanionChannel, delay: TimeInterval) {
        guard let link else { return }
        replacementTask?.cancel()
        let key = link.key
        let candidateRoutes = attemptOrder()
        let pingReq = CompanionRequest(op: .ping, foreground: can(CompanionFeature.foreground) ? inFront : nil)
        let probeTimeout = CompanionTiming.probeTimeout(for: current.route)
        let subscribeFactory: @Sendable () -> CompanionRequest = { [inFront] in
            var req = CompanionRequest.versioned(.subscribe)
            req.foreground = inFront
            req.deltas = true
            return req
        }
        replacementTask = Task { [weak self] in
            enum Outcome: Sendable {
                case alive
                case dead
                case replaced(RouteProbe.Connected?)
            }
            let outcome = await withTaskGroup(of: Outcome.self) { group -> Outcome in
                group.addTask {
                    do {
                        _ = try await current.request(pingReq, timeout: probeTimeout)
                        return .alive
                    } catch {
                        return .dead
                    }
                }
                group.addTask {
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        if Task.isCancelled { return .replaced(nil) }
                    }
                    return .replaced(await RouteProbe.connect(candidateRoutes, key: key, makeSubscribe: subscribeFactory))
                }
                var probeFailed = false
                while let result = await group.next() {
                    switch result {
                    case .alive:
                        group.cancelAll()
                        return .alive
                    case .replaced(let connected):
                        if let connected, connected.answer.ok {
                            group.cancelAll()
                            return .replaced(connected)
                        }
                        connected?.channel.close()
                        if probeFailed {
                            group.cancelAll()
                            return .dead
                        }
                    case .dead:
                        probeFailed = true
                        // When replacement had a head-start delay, cut straight to supervisor reconnect instead of
                        // waiting out the remaining delay; when delay == 0, let the already-running race finish.
                        if delay > 0 {
                            group.cancelAll()
                            return .dead
                        }
                    }
                }
                return .dead
            }
            guard let self, !Task.isCancelled else {
                if case .replaced(let connected) = outcome { connected?.channel.close() }
                return
            }
            guard self.channel === current else {
                if case .replaced(let connected) = outcome { connected?.channel.close() }
                return
            }
            switch outcome {
            case .alive:
                await self.resynchronize()
            case .replaced(let connected?):
                CompanionDiagnosticsLog.phone.record("wakeupReplaced", ["route": connected.channel.route.logKind])
                self.handedOff?.channel.close()
                self.handedOff = connected
                self.replacing = true
                current.close()
            case .dead, .replaced(nil):
                CompanionDiagnosticsLog.phone.record("probeFailed", ["route": current.route.logKind, "error": "wakeup"])
                self.replacing = true
                current.close()
            }
        }
    }

    /// Ends a wait between attempts; after a new network or the app coming back, the backoff starts over.
    private func wakeUp(resetBackoff: Bool) {
        if resetBackoff { failures = 0 }
        pauseSleep?.cancel()
    }

    /// Waits between attempts with one sleep for the whole delay, which `wakeUp` (or the supervisor being cancelled)
    /// ends early: checking a flag a few times a second woke the main thread all the while the Mac was out of reach.
    /// A wake-up before the wait starts does not shorten it, as before.
    private func pause(_ seconds: TimeInterval) async {
        let sleep = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
        pauseSleep = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
        // Another wait may have started meanwhile (a supervisor that replaced this one): that one stays cancellable.
        if pauseSleep == sleep { pauseSleep = nil }
    }

    /// Wi-Fi to cellular, another Wi-Fi network, or back online: look again at once, check the connection, and whether a
    /// better route works now (home again: LAN instead of Tailscale).
    private func networkChanged(signature: String, online: Bool) {
        isOnline = online
        let previous = pathSignature
        pathSignature = online ? signature : nil
        guard online, previous != signature, previous != nil || phase != .connected else { return }
        CompanionDiagnosticsLog.phone.record("network", ["changed": previous == nil ? "online" : "other"])
        silentBackoff.reset()
        wakeUp(resetBackoff: true)
        if let channel {
            Task {
                await probe(channel)
                await checkBetterRoutes(channel)
            }
        }
    }

    /// The routes in the order to try them: a better route that just answered first.
    private func attemptOrder() -> [CompanionRoute] {
        guard let preferred = preferredRoute, let index = routes.firstIndex(where: { $0.hostKey == preferred.hostKey }) else { return routes }
        var ordered = routes
        let route = ordered.remove(at: index)
        ordered.insert(route, at: 0)
        return ordered
    }

    /// The Mac did not answer. Right after a live connection broke this waits out the grace (`ConnectionGrace`) while
    /// the supervisor tries again; otherwise, or once the grace ran out, the phone says the Mac cannot be reached.
    private func unreachable(_ reason: String) {
        let now = Date()
        if phase == .connected { grace.lost(at: now) }
        guard let left = grace.remaining(at: now), left > 0 else {
            endGrace()
            phase = .offline(reason)
            return
        }
        if graceTimer == nil {
            CompanionDiagnosticsLog.phone.record("grace", ["reason": reason.isEmpty ? "closed" : "failed"])
        }
        graceReason = reason
        guard graceTimer == nil else { return }
        graceTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
            guard !Task.isCancelled, let self, self.grace.lostAt != nil else { return }
            self.graceTimer = nil
            let reason = self.graceReason
            self.endGrace()
            CompanionDiagnosticsLog.phone.record("graceEnded", [:])
            if self.phase == .connected { self.phase = .offline(reason) }
        }
    }

    private func endGrace() {
        grace.end()
        graceTimer?.cancel()
        graceTimer = nil
    }

    private func supervise() async {
        while !Task.isCancelled, let link {
            // Fast path: a parallel replacement race or zero-drop better-route upgrade already opened and subscribed
            // the next channel before closing the previous one.
            if let preconnected = handedOff {
                handedOff = nil
                replacing = false
                if preconnected.channel.isOpen {
                    await runConnectedChannel(preconnected)
                    if Task.isCancelled { return }
                    if replacing {
                        replacing = false
                        continue
                    }
                    await pause(grace.retryWait(RetryBackoff.delay(failures: max(failures, 1), random: Double.random(in: 0...1)), at: Date()))
                    continue
                } else {
                    preconnected.channel.close()
                }
            }

            let macID = PairedDevice.identifier(forKey: link.key)
            let clockBefore = ClockOffsets.offset(for: macID)

            // Single-handshake connect: race every route with live `CompanionChannel`s sending `subscribe`, keeping
            // the winning channel open and closing losers. Falls back to `list` polling for pre-streaming Macs.
            let connected: RouteProbe.Connected?
            if featuresKnown && !can(CompanionFeature.stream) {
                connected = nil
            } else {
                connected = await RouteProbe.connect(attemptOrder(), key: link.key, makeSubscribe: { self.makeSubscribeRequest() })
            }

            if Task.isCancelled {
                connected?.channel.close()
                return
            }

            // Pre-streaming Mac fallback (either known non-streaming or refused `subscribe` with `.badRequest`).
            if connected == nil && featuresKnown && !can(CompanionFeature.stream) ||
                (connected != nil && connected?.answer.ok == false && connected?.answer.error == .badRequest) {
                connected?.channel.close()
                guard let picked = await RouteProbe.pick(attemptOrder(), key: link.key, makeRequest: { CompanionRequest.versioned(.list) }) else {
                    if Task.isCancelled { return }
                    CompanionDiagnosticsLog.phone.record("unreachable", ["routes": attemptOrder().map(\.logKind).joined(separator: ","),
                                                                         "failures": String(failures)])
                    if await relocate() { continue }
                    failures += 1
                    unreachable(CompanionClientError.timeout.localizedDescription)
                    await pause(grace.retryWait(RetryBackoff.delay(failures: failures, random: Double.random(in: 0...1)), at: Date()))
                    continue
                }
                if Task.isCancelled { return }
                if let preferred = preferredRoute, preferred.hostKey != picked.route.hostKey { cooldowns.hold(preferred, now: Date()) }
                preferredRoute = nil
                lastRefusal = picked.answer.ok ? nil : picked.answer.error
                guard picked.answer.ok else {
                    if picked.answer.error == .stale {
                        if CompanionClock.changed(clockBefore, ClockOffsets.offset(for: macID)) { continue }
                        failures = max(failures + 1, 6)
                    } else {
                        failures += 1
                    }
                    phase = .offline(refusalText(picked.answer.error))
                    await pause(RetryBackoff.delay(failures: failures, random: Double.random(in: 0...1)))
                    continue
                }
                activeRoute = picked.route
                apply(picked.answer, to: CompanionRequest(op: .list))
                phase = .connected
                await runPolling()
                if Task.isCancelled { return }
                if replacing {
                    replacing = false
                    continue
                }
                await pause(grace.retryWait(RetryBackoff.delay(failures: max(failures, 1), random: Double.random(in: 0...1)), at: Date()))
                continue
            }

            guard let connected else {
                // Nothing answered: the Mac may listen on another port now; Bonjour finds it on the local network.
                CompanionDiagnosticsLog.phone.record("unreachable", ["routes": attemptOrder().map(\.logKind).joined(separator: ","),
                                                                     "failures": String(failures)])
                if await relocate() { continue }
                failures += 1
                unreachable(CompanionClientError.timeout.localizedDescription)
                await pause(grace.retryWait(RetryBackoff.delay(failures: failures, random: Double.random(in: 0...1)), at: Date()))
                continue
            }

            let route = connected.channel.route
            if let preferred = preferredRoute, preferred.hostKey != route.hostKey { cooldowns.hold(preferred, now: Date()) }
            preferredRoute = nil
            lastRefusal = connected.answer.ok ? nil : connected.answer.error
            CompanionDiagnosticsLog.phone.record(connected.answer.ok ? "route" : "refused",
                                                 ["route": route.logKind, "error": connected.answer.error?.rawValue ?? "",
                                                  "failures": String(failures)])
            guard connected.answer.ok else {
                connected.channel.close()
                if connected.answer.error == .stale {
                    // The Mac said its time (`CompanionFeature.clock`): the next attempt carries the corrected time, now.
                    if CompanionClock.changed(clockBefore, ClockOffsets.offset(for: macID)) { continue }
                    // A clock that is off does not get better by asking fast: straight to the longest wait.
                    failures = max(failures + 1, 6)
                } else {
                    failures += 1
                }
                phase = .offline(refusalText(connected.answer.error))
                await pause(RetryBackoff.delay(failures: failures, random: Double.random(in: 0...1)))
                continue
            }

            if connected.answer.features?.contains(CompanionFeature.stream) == true {
                await runConnectedChannel(connected)
            } else {
                connected.channel.close()
                activeRoute = route
                apply(connected.answer, to: CompanionRequest(op: .subscribe))
                phase = .connected
                await runPolling()
            }
            if Task.isCancelled { return }
            if replacing {
                replacing = false
                continue
            }
            await pause(grace.retryWait(RetryBackoff.delay(failures: max(failures, 1), random: Double.random(in: 0...1)), at: Date()))
        }
    }

    /// Runs an already-open, already-subscribed `CompanionChannel` until it closes.
    private func runConnectedChannel(_ connected: RouteProbe.Connected) async {
        let channel = connected.channel
        let route = channel.route
        activeRoute = route
        self.channel = channel
        let since = Date()
        apply(connected.answer, to: CompanionRequest(op: .subscribe))
        channel.setCompressRequests(can(CompanionFeature.compression))
        channel.attachUpdateHandler { [weak self] update in
            Task { @MainActor in self?.received(update) }
        }
        phase = .connected
        channel.startHeartbeat()
        synchronizing = true
        Task {
            await afterConnecting()
            synchronizing = false
        }
        await watch(channel)
        if self.channel === channel { self.channel = nil }
        CompanionDiagnosticsLog.phone.record("closed", ["route": route.logKind, "up": String(Int(Date().timeIntervalSince(since))),
                                                        "replacing": replacing ? "yes" : "no"])
        if Task.isCancelled { return }
        if Date().timeIntervalSince(since) >= RetryBackoff.stableAfter { failures = 0 }
        if !replacing {
            failures += 1
            unreachable("")
        }
    }

    /// While the channel lives: detect silent sockets, look for a better route now and then, and keep the Chats badge
    /// current (the inbox is not part of what the Mac sends by itself).
    private func watch(_ channel: CompanionChannel) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await channel.waitClosed() }
            group.addTask { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(CompanionTiming.silentSocketCheckAfter * 1_000_000_000))
                guard !Task.isCancelled, channel.framesReceived == 0 else { return }
                await self?.probe(channel)
            }
            group.addTask { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(CompanionTiming.betterRouteEvery * 1_000_000_000))
                    if Task.isCancelled { return }
                    await self?.checkBetterRoutes(channel)
                }
            }
            group.addTask { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if Task.isCancelled { return }
                    // A Mac that sends the inbox by itself (`liveChats`) needs no asking.
                    let live = await self?.can(CompanionFeature.liveChats) ?? false
                    if !live { await self?.refreshInbox() }
                    await self?.refreshOthers()
                }
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// A Mac without live connections: ask for the list every few seconds over the route that answered, as before.
    private func runPolling() async {
        let since = Date()
        while !Task.isCancelled, !replacing {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            await refresh()
            guard phase == .connected else { break }
            // The Mac was updated: switch to a live connection.
            if can(CompanionFeature.stream) {
                replacing = true
                break
            }
        }
        if Date().timeIntervalSince(since) >= RetryBackoff.stableAfter { failures = 0 }
        if !replacing { failures += 1 }
    }

    private func afterConnecting() async {
        // A new connection has no session open on the Mac yet: the one on screen follows again.
        if let session = watchedSession { await watchSession(session) }
        if let chat = watchedChat { await watchChat(chat) }
        if let conversation = watchedConversation { await watchConversation(conversation) }
        await LiveActivities.shared.reconcile(sessions)
        takeShares()
        await drainOutbox()
        if let id = activeMacID, !retries.waiting(for: id).isEmpty { await retryNotificationActions(mac: id, quiet: true) }
        await refreshInbox()
        await refreshUsage()
        await refreshOthers()
    }

    private func refreshInbox() async {
        guard phase == .connected, can(CompanionFeature.inbox) else { return }
        await perform(inboxRequest, quiet: true)
    }

    /// What the Mac sent by itself over the live connection.
    private func received(_ update: CompanionResponse) {
        // The Mac removed this iPhone (`CompanionFeature.revoke`): nothing more will open; pair again.
        if update.revoked == true { return revoked() }
        apply(update, to: CompanionRequest(op: .list))
        Task { await LiveActivities.shared.reconcile(sessions) }
    }

    /// Back in front after a glance elsewhere, on a connection that still answers: what is open is asked again from where
    /// the phone left it (the session's last entry, the open chat, the lists), resubscribing from the last sequence on
    /// every wakeup, so nothing an update lost while the phone slept stays behind.
    func resynchronize() async {
        guard phase == .connected, channel != nil, !synchronizing else { return }
        synchronizing = true
        defer { synchronizing = false }
        await perform(CompanionRequest.versioned(.list), quiet: true)
        if let session = watchedSession { await watchSession(session) }
        if let chat = watchedChat { await watchChat(chat) }
        if let conversation = watchedConversation { await watchConversation(conversation) }
        await refreshInbox()
        if can(CompanionFeature.chat), allows(.nookChat) { await loadChats() }
    }

    /// A quick look whether the channel still answers; if not, it is replaced at once.
    private func probe(_ channel: CompanionChannel) async {
        do {
            // Says too whether the app is in front, which may have changed since the connection was made.
            _ = try await channel.request(CompanionRequest(op: .ping, foreground: can(CompanionFeature.foreground) ? inFront : nil),
                                          timeout: CompanionTiming.probeTimeout(for: channel.route))
        } catch {
            guard self.channel === channel else { return }
            CompanionDiagnosticsLog.phone.record("probeFailed", ["route": channel.route.logKind, "error": error.localizedDescription])
            replacing = true
            channel.close()
        }
    }

    /// While connected over a later route, checks earlier routes that are not backed off; when one answers, opens and
    /// subscribes a new channel over it BEFORE closing the current channel so upgrades are zero-drop.
    private func checkBetterRoutes(_ channel: CompanionChannel) async {
        guard let link, self.channel === channel,
              let index = routes.firstIndex(where: { $0.hostKey == channel.route.hostKey }), index > 0 else { return }
        let now = Date()
        let better = routes[..<index].filter { cooldowns.allows($0, now: now) && silentBackoff.allows($0, now: now) }
        guard !better.isEmpty else { return }
        let key = link.key
        let answered = await withTaskGroup(of: (Int, Bool).self) { group -> [Bool] in
            for (position, route) in better.enumerated() {
                let request = CompanionRequest(op: .ping)
                let timeout = CompanionTiming.probeTimeout(for: route)
                group.addTask {
                    (position, await RouteProbe.check(route, key: key, request: request, timeout: timeout) != nil)
                }
            }
            var results = [Bool](repeating: false, count: better.count)
            for await (position, ok) in group { results[position] = ok }
            return results
        }
        let checkedAt = Date()
        for (position, ok) in answered.enumerated() {
            if ok {
                silentBackoff.recordAnswered(better[position])
            } else {
                silentBackoff.recordSilent(better[position], now: checkedAt)
            }
        }
        guard let first = answered.firstIndex(of: true), self.channel === channel else { return }
        let target = better[first]
        // Open and subscribe the better route BEFORE closing the current channel so frames are never dropped.
        guard let upgraded = await RouteProbe.connect([target], key: key, makeSubscribe: { self.makeSubscribeRequest() }),
              upgraded.answer.ok else {
            cooldowns.hold(target, now: Date())
            return
        }
        guard self.channel === channel else {
            upgraded.channel.close()
            return
        }
        CompanionDiagnosticsLog.phone.record("betterRoute", ["from": channel.route.logKind, "to": target.logKind])
        handedOff?.channel.close()
        handedOff = upgraded
        replacing = true
        channel.close()
    }

    /// Asks Bonjour where the Mac listens now; true when that is somewhere new (another port, an address not tried yet).
    private func relocate() async -> Bool {
        guard let link, lastSearch.map({ Date().timeIntervalSince($0) > 20 }) ?? true else { return false }
        lastSearch = Date()
        guard let place = await MacFinder.find(name: link.macName) else { return false }
        if routes.contains(where: { $0.hostKey == place.host.lowercased() && $0.port == place.port }) { return false }
        // The Mac listens on one port on every network: all direct routes follow it.
        var next = routes.map { route -> CompanionRoute in
            guard !route.isRelay else { return route }
            var moved = route
            moved.port = place.port
            return moved
        }
        if !next.contains(where: { $0.hostKey == place.host.lowercased() }) {
            next = CompanionRoutes.insert(next, CompanionRoute(host: place.host, port: place.port, learned: true))
        }
        routes = next
        saveRoutes(routes)
        return true
    }

    /// Takes in the addresses the Mac reported; a better route than the one in use is checked right away.
    private func learn(_ reported: [CompanionEndpoint]) {
        guard let merged = CompanionRoutes.merge(routes, reported: reported) else { return }
        routes = merged
        saveRoutes(merged)
        if let channel, let index = merged.firstIndex(where: { $0.hostKey == channel.route.hostKey }), index > 0 {
            Task { await checkBetterRoutes(channel) }
        }
    }

    /// What to try when the Mac cannot be reached from where the phone is now; nil when the relay is set up.
    var awayHint: String? {
        guard link != nil, !routes.contains(where: \.isRelay) else { return nil }
        if routes.contains(where: { $0.kind == .tailnet || $0.kind == .vpn }) {
            return String(localized: "Away from home? Check that Tailscale is on on this iPhone.")
        }
        return String(localized: "Away from home? Turn on Tailscale on this iPhone and on your Mac, or set up a relay in Nook on your Mac.")
    }

    private func refusalText(_ error: CompanionError?) -> String {
        switch error {
        case .stale: return String(localized: "The clocks of your phone and your Mac are too far apart.")
        case .rateLimited: return String(localized: "Slow down a little.")
        default: return String(localized: "Your Mac refused this.")
        }
    }

    // MARK: The outbox

    /// Sends what waits in the outbox, oldest first, until the Mac cannot be reached. Each message keeps its id, so one
    /// whose answer got lost is not carried out twice (`CommandReceipts` on the Mac).
    func drainOutbox() async {
        guard !draining, let link else { return }
        draining = true
        defer { draining = false }
        if !outbox.expire(now: Date()).isEmpty {
            OutboxStore.save(outbox, name: outboxName)
            notice = String(localized: "What waited too long for your Mac was not sent.")
        }
        while let entry = outbox.entries.first {
            let request = CompanionOutbox.resend(entry, now: Date())
            guard let response = try? await transport(request, link: link) else { return }
            // Refused for now (still being handled, a burst, the clocks): it waits for the next try.
            if !response.ok, let error = response.error, CompanionOutbox.waitsAfter(error, op: request.op) { return }
            outbox.remove(entry.id)
            OutboxStore.save(outbox, name: outboxName)
            if drained.count > 50 { drained.removeAll() }
            drained[entry.id] = response
            if response.ok {
                apply(response, to: request)
                switch request.op {
                case .send where response.message == "queued":
                    notice = String(localized: "Queued: the session is still busy.")
                case .ask:
                    // The chat it started (or went on with) can open now.
                    if let created = response.created { askedConversations[entry.id] = created }
                    await loadChats()
                case .inboxSend:
                    await loadInbox()
                    if let chat = request.item { await loadInboxChat(chat) }
                default:
                    break
                }
            } else if let session = request.session, request.op == .send {
                // Kept with why, in the session, to edit and send again: nothing you wrote is lost.
                rejected.append(RejectedMessage(session: session, text: request.text ?? "", images: request.images ?? [],
                                                reason: RejectedMessage.reason(response)))
            } else if request.op == .start || request.op == .ask || request.op == .inboxSend {
                notice = String(localized: "Your Mac did not take what waited for it: \(RejectedMessage.reason(response))")
            } else {
                notice = String(localized: "Your Mac refused this.")
            }
        }
    }

    /// Something you wrote (a message, a new session, a question to Nook, a message to a chat): through the outbox when
    /// the Mac answers repeats once (`CompanionFeature.retry`), so it waits on the phone while the Mac cannot be reached;
    /// straight to the Mac otherwise.
    func deliver(_ request: CompanionRequest) async -> Delivery {
        guard can(CompanionFeature.retry), outbox.enqueue(request, now: Date()) else {
            return await perform(request).map(Delivery.sent) ?? .refused
        }
        OutboxStore.save(outbox, name: outboxName)
        // Without a connection it waits for the supervisor to reach the Mac, rather than for a timeout here.
        guard phase == .connected, !draining else { return .waiting }
        await drainOutbox()
        guard let response = drained.removeValue(forKey: request.id) else { return .waiting }
        return response.ok ? .sent(response) : .refused
    }

    enum Delivery {
        /// The Mac took it, with its answer.
        case sent(CompanionResponse)
        /// It waits in the outbox until the Mac can be reached.
        case waiting
        /// The Mac said no (the reason is in `notice`, or with the message in its session).
        case refused
    }

    // MARK: Actions

    func refresh() async {
        guard link != nil else { return }
        await perform(CompanionRequest.versioned(.list))
        guard phase == .connected else { return }
        // The Live Activities follow the list (and the Mac gets the tokens it does not have yet).
        await LiveActivities.shared.reconcile(sessions)
        // The chats too, for the badge on the Chats tab.
        if can(CompanionFeature.inbox) { await perform(inboxRequest, quiet: true) }
    }

    /// The token iOS gave this app for pushes: kept, and sent to the Mac (sealed) so it can notify this phone.
    func registerPush(token: Data) async {
        let hex = APNsJWT.tokenHex(token)
        pushToken = hex
        await sendPushRegistration()
    }

    /// Whether this build's push tokens are for Apple's production service; a debug build has sandbox tokens.
    static var apnsProduction: Bool {
        #if DEBUG
        return false
        #else
        return true
        #endif
    }

    func sendPushRegistration() async {
        guard let link, let pushToken else { return }
        let environment = Self.apnsProduction ? "production" : "development"
        if let response = try? await transport(CompanionRequest(op: .register, item: environment, text: pushToken), link: link), response.ok {
            macPushReady = response.message == "push"
        }
    }

    /// Hands the Mac a Live Activity token (or says one ended, or that they are off). The Mac's "push"/"nopush" when it
    /// took it, nil when it could not be reached or does not know Live Activities.
    func registerLive(_ registration: LiveActivityRegistration) async -> String? {
        guard let link, can(CompanionFeature.liveActivity),
              let response = try? await transport(CompanionRequest(op: .liveActivity, live: registration), link: link),
              response.ok else { return nil }
        return response.message ?? "nopush"
    }

    /// `reason`: with a denial, what the agent is told (the Mac passes it on; an older Mac only denies).
    /// The approval leaves the screen at the tap (`settle`) and comes back only when the Mac could not take it.
    /// `always`: "Always allow" (`CompanionFeature.agentsTab`), for an approval the agent can remember (`canAlways`).
    func decide(_ session: SessionDigest, item: SessionDigest.Item, allow: Bool, always: Bool = false, reason: String = "") async {
        settle(item.id)
        var request = CompanionRequest(op: .decide, session: session.id, item: item.id,
                                       text: allow || reason.isEmpty ? nil : reason, allow: allow)
        if allow, always, can(CompanionFeature.agentsTab) { request.decision = ApprovalChoice.always.rawValue }
        let response = await perform(request)
        if response == nil { unsettle(item.id) }
    }

    /// `answers`: every question of the ask at once, by question id (`CompanionFeature.agentsTab`); `text` is then unused.
    func answer(_ session: SessionDigest, item: SessionDigest.Item, text: String, answers: [String: [String]]? = nil) async {
        settle(item.id)
        var request = CompanionRequest(op: .answer, session: session.id, item: item.id, text: answers == nil ? text : nil)
        if can(CompanionFeature.agentsTab) { request.answers = answers }
        let response = await perform(request)
        if response == nil { unsettle(item.id) }
    }

    // MARK: Answered at the tap

    /// Hides an approval or question you just answered from every list on the phone (`SettledItems`).
    private func settle(_ item: String) {
        settledItems.settle(item, at: Date())
        let list = settledItems.hiding(sessions, now: Date())
        guard list != sessions else { return }
        sessions = list
        Notifications.setBadge(list.needingYou)
    }

    /// The Mac did not take it: it shows again, as the Mac lists it.
    private func unsettle(_ item: String) {
        guard settledItems.unsettle(item) else { return }
        Task { await refresh() }
    }

    /// A message to a session. With a Mac that answers repeats once (`CompanionFeature.retry`) it goes through the
    /// outbox: kept on the phone until the Mac took it, so it is not lost when the Mac cannot be reached right now.
    func send(_ session: SessionDigest, text: String, steer: Bool = false, images: [CompanionImage] = [],
              files: [CompanionFile] = []) async {
        await send(sessionID: session.id, text: text, steer: steer, images: images, files: files)
    }

    /// A message to a session by its id, as a reply typed in a notification sends it. `steer`: into the running turn now
    /// rather than after it (a Mac without `CompanionFeature.steer` puts it in line either way). `files`: dropped on the
    /// session (`composerDrop`), for a Mac that takes them (`CompanionFeature.attachments`).
    func send(sessionID: String, text: String, steer: Bool = false, images: [CompanionImage] = [], files: [CompanionFile] = []) async {
        var request = CompanionRequest(op: .send, session: sessionID, text: text,
                                       steer: steer && can(CompanionFeature.steer) ? true : nil,
                                       images: images.isEmpty || !can(CompanionFeature.images) ? nil : images,
                                       attachments: files.isEmpty || !can(CompanionFeature.attachments) ? nil : files)
        // A steer is for the turn you saw: when it has ended by the time the message arrives (from the outbox, say), the
        // Mac puts it in line instead of steering the next turn.
        if request.steer == true { request.turn = sessions.first { $0.id == sessionID }?.turn }
        _ = await deliver(request)
    }

    func stop(_ session: SessionDigest) async {
        // The turn you saw: a Stop that arrives late, or again over another route, never stops a turn that started after it.
        var request = CompanionRequest(op: .stop, session: session.id)
        request.turn = session.turn
        await perform(request)
    }

    /// Manages a session from afar (rename, archive, snooze, end), as the Mac's Agents list does.
    /// The answer, so a fork can open the session it made (`created`).
    @discardableResult
    func manage(_ session: SessionDigest, _ action: SessionAction, text: String? = nil, items: [String]? = nil) async -> CompanionResponse? {
        guard can(CompanionFeature.manage) else { return nil }
        var request = CompanionRequest(op: .manage, session: session.id, item: action.rawValue, text: text)
        request.items = items
        return await perform(request)
    }

    // MARK: Starting a session

    func can(_ feature: String) -> Bool { features.contains(feature) }

    /// The Mac cannot be reached right now: what shows is what the phone kept of it (`CompanionCache`).
    var isOffline: Bool {
        if case .offline = phase { return true }
        return false
    }

    /// What you write while the Mac cannot be reached waits on the phone and goes once it answers (`deliver`); a Mac
    /// that does not answer repeats once (`CompanionFeature.retry`) gets nothing until it is connected again.
    var writingWaits: Bool { can(CompanionFeature.retry) }

    /// Whether the Mac lets this phone do what `scope` covers; the screens hide what it may not.
    func allows(_ scope: CompanionScope) -> Bool {
        if let scopes { return scopes.contains(scope.rawValue) }
        return scope != .fullControl
    }

    /// `can`, after asking the Mac first when its features are not known yet (a screen that loads right after launch,
    /// before the first `list` came back).
    private func supports(_ feature: String) async -> Bool {
        if !featuresKnown, link != nil { await refresh() }
        return can(feature)
    }

    func loadLaunchOptions() async {
        guard await supports(CompanionFeature.start) else { return }
        await perform(CompanionRequest(op: .options))
    }

    /// Starts a session on the Mac (through the outbox, so it waits while the Mac cannot be reached). `.sent` carries the
    /// new session's id in `created`; `.refused` has the reason in `notice`.
    func start(_ launch: LaunchRequest, images: [CompanionImage] = [], files: [CompanionFile] = []) async -> Delivery {
        await deliver(CompanionRequest(op: .start, launch: launch,
                                       images: images.isEmpty || !can(CompanionFeature.images) ? nil : images,
                                       attachments: files.isEmpty || !can(CompanionFeature.attachments) ? nil : files))
    }

    // MARK: A session's conversation

    func loadTimeline(_ sessionID: String) async {
        guard await supports(CompanionFeature.timeline) else { return }
        await perform(CompanionRequest(op: .timeline, session: sessionID), quiet: true)
    }

    /// A session's conversation as the screen shows it: the older pages, then the recent conversation, each entry once.
    func conversation(_ sessionID: String) -> [TimelineEntry] {
        let recent = timelines[sessionID] ?? []
        guard let older = earlier[sessionID], !older.isEmpty else { return recent }
        let ids = Set(recent.map(\.id))
        return older.filter { !ids.contains($0.id) } + recent
    }

    /// The Mac can page back and send clipped entries in full (`CompanionFeature.fullTranscript`).
    var canReadFullTranscript: Bool { can(CompanionFeature.fullTranscript) }

    /// The page before the oldest entry the phone has. False when there is nothing older (or the Mac cannot say).
    @discardableResult
    func loadEarlier(_ sessionID: String) async -> Bool {
        guard canReadFullTranscript, !reachedStart.contains(sessionID),
              let oldest = conversation(sessionID).first?.id else { return false }
        guard let response = await perform(CompanionRequest(op: .timeline, session: sessionID, item: oldest), quiet: true),
              response.ok, let page = response.timeline else { return false }
        let known = Set(conversation(sessionID).map(\.id))
        let fresh = page.filter { !known.contains($0.id) }
        if fresh.isEmpty {
            reachedStart.insert(sessionID)
            return false
        }
        earlier[sessionID] = fresh + (earlier[sessionID] ?? [])
        return true
    }

    /// An entry the Mac clipped, in full (`CompanionOp.entry`); nil when the Mac cannot send it.
    @discardableResult
    func loadFullEntry(_ sessionID: String, entry: String) async -> String? {
        if let known = fullTexts[entry] { return known }
        guard canReadFullTranscript,
              let text = await perform(CompanionRequest(op: .entry, session: sessionID, item: entry), quiet: true)?.entryText
        else { return nil }
        fullTexts[entry] = text
        return text
    }

    /// Opens a session's conversation live (`CompanionOp.watch`): the Mac answers with it whole, then sends what changes
    /// by itself. False when this Mac cannot, and the screen asks every few seconds instead.
    @discardableResult
    func watchSession(_ sessionID: String) async -> Bool {
        watchedSession = sessionID
        guard await supports(CompanionFeature.liveTimeline), phase == .connected else { return false }
        // The conversation the phone still has (from before, or kept since the last launch): only what came after it.
        let last = can(CompanionFeature.resume) ? timelines[sessionID]?.last?.id : nil
        return await perform(CompanionRequest(op: .watch, session: sessionID, item: last), quiet: true)?.ok == true
    }

    /// The session left the screen: the Mac stops sending its conversation (unless another one opened meanwhile).
    func unwatchSession(_ sessionID: String) async {
        guard watchedSession == sessionID else { return }
        watchedSession = nil
        guard can(CompanionFeature.liveTimeline), phase == .connected else { return }
        await perform(CompanionRequest(op: .watch), quiet: true)
    }

    /// Whether the open session follows live right now, so its screen need not ask.
    var timelineIsLive: Bool { can(CompanionFeature.liveTimeline) && phase == .connected && channel != nil }

    /// One folder or file of a session (`CompanionOp.files`).
    func loadFiles(_ sessionID: String, path: String) async -> FolderDigest? {
        #if DEBUG
        if Self.isDemo { return Self.demoFolder(path) }
        #endif
        guard await supports(CompanionFeature.workspace) else { return nil }
        return await perform(CompanionRequest(op: .files, session: sessionID, item: path), quiet: true)?.folder
    }

    /// The terminals of a session (`CompanionOp.terminals`).
    func loadTerminals(_ sessionID: String) async -> [TerminalDigest]? {
        #if DEBUG
        if Self.isDemo {
            return [TerminalDigest(id: "t1", title: "swift test", running: false,
                                   output: "Test Suite 'RelayClientTests' passed\nExecuted 8 tests, with 0 failures")]
        }
        #endif
        guard await supports(CompanionFeature.workspace) else { return nil }
        return await perform(CompanionRequest(op: .terminals, session: sessionID), quiet: true)?.terminals
    }

    /// What a session changed in its folder (`CompanionOp.diff`).
    func loadDiff(_ sessionID: String) async {
        guard await supports(CompanionFeature.diff) else { return }
        await perform(CompanionRequest(op: .diff, session: sessionID), quiet: true)
    }

    /// A refused message back in your hands: taken off the list, to put in the composer.
    func takeRejected(_ message: RejectedMessage) -> RejectedMessage {
        rejected.removeAll { $0.id == message.id }
        return message
    }

    // MARK: Nook's own chats

    func loadChats() async {
        guard await supports(CompanionFeature.chat) else { return }
        await perform(CompanionRequest(op: .chats), quiet: true)
    }

    func loadChat(_ conversationID: String) async {
        guard await supports(CompanionFeature.chat) else { return }
        await perform(CompanionRequest(op: .chat, conversation: conversationID), quiet: true)
    }

    /// Asks Nook; nil `conversationID` starts a new chat. Through the outbox, so a question waits while the Mac cannot be
    /// reached: `.waiting(id)` names the request, whose chat shows up in `askedConversations` once the Mac took it.
    func ask(_ text: String, in conversationID: String?, images: [CompanionImage] = []) async -> AskOutcome {
        // Pictures only to a Mac that takes them with a question (`CompanionFeature.nookChats`).
        let pictures = can(CompanionFeature.nookChats) && !images.isEmpty ? images : nil
        let request = CompanionRequest(op: .ask, text: text, conversation: conversationID, images: pictures)
        switch await deliver(request) {
        case .sent(let response):
            await loadChats()
            return response.created.map(AskOutcome.asked) ?? .refused
        case .waiting:
            return .waiting(request.id)
        case .refused:
            return .refused
        }
    }

    enum AskOutcome {
        /// The chat it went to.
        case asked(String)
        /// Waits in the outbox, by request id.
        case waiting(String)
        case refused
    }

    /// A share from another app into the outbox, waiting from when it was shared. False when it cannot wait there.
    func enqueueShared(_ request: CompanionRequest, sharedAt: Date) -> Bool {
        guard outbox.enqueue(request, now: sharedAt) else { return false }
        OutboxStore.save(outbox, name: outboxName)
        return true
    }

    /// Something that waits in the outbox is let go: it will not be sent.
    func discardWaiting(_ id: String) {
        outbox.remove(id)
        OutboxStore.save(outbox, name: outboxName)
    }

    // MARK: The Chats tab

    func loadInbox() async {
        guard await supports(CompanionFeature.inbox) else { return }
        await perform(inboxRequest, quiet: true)
    }

    /// The Chats tab's list as this phone asks for it: with the status updates and channels too, for the app tabs, from a
    /// Mac that lists them (`CompanionFeature.chatActions`).
    private var inboxRequest: CompanionRequest {
        CompanionRequest(op: .inbox, allow: can(CompanionFeature.chatActions) ? true : nil)
    }

    func loadInboxChat(_ chatID: String) async {
        guard await supports(CompanionFeature.inbox) else { return }
        await perform(CompanionRequest(op: .inboxChat, item: chatID), quiet: true)
    }

    /// Opens a chat live (`CompanionOp.watchChat`): the Mac answers with its messages, then sends what changes by itself.
    /// False when this Mac cannot, and the screen asks every few seconds instead.
    @discardableResult
    func watchChat(_ chatID: String) async -> Bool {
        watchedChat = chatID
        guard await supports(CompanionFeature.liveChats), phase == .connected else { return false }
        return await perform(CompanionRequest(op: .watchChat, item: chatID), quiet: true)?.ok == true
    }

    /// The chat left the screen: the Mac stops sending its messages (unless another one opened meanwhile).
    func unwatchChat(_ chatID: String) async {
        guard watchedChat == chatID else { return }
        watchedChat = nil
        guard can(CompanionFeature.liveChats), phase == .connected else { return }
        await perform(CompanionRequest(op: .watchChat), quiet: true)
    }

    /// Takes a conversation's messages as the Mac sent them: all of them, the ones after a message both have, or Nook's
    /// new words (`ConversationDelta`). An update that does not build on what this phone has (one got lost on the way)
    /// asks for the conversation again, once.
    private func takeMessages(_ response: CompanionResponse, conversation: String) {
        guard let next = ConversationDelta.apply(lines: response.messages, after: response.messagesAfter,
                                                 append: response.messageAppend, to: chatLines[conversation]) else {
            CompanionDiagnosticsLog.phone.record("conversationGap", ["append": response.messageAppend == nil ? "0" : "1"])
            Task { [weak self] in
                guard let self else { return }
                if self.watchedConversation == conversation { await self.watchConversation(conversation, resume: false) }
                else { await self.loadChat(conversation) }
            }
            return
        }
        if conversation == watchedConversation { conversationHeard = Date() }
        if chatLines[conversation] != next { chatLines[conversation] = next }
        // Kept for when the Mac is out of reach; a streaming answer is saved once per burst (`scheduleCacheSave`).
        if cache.record(chatLines: next, chat: conversation, at: Date()) { scheduleCacheSave() }
    }

    /// Opens one of Nook's conversations live (`CompanionOp.watchConversation`): the Mac answers with its messages, then
    /// sends Nook's new words by itself as it writes them. With `resume`, only what came after the last finished message
    /// this phone has comes back. False when this Mac cannot, and the screen asks instead.
    @discardableResult
    func watchConversation(_ conversationID: String, resume: Bool = true, owner: UUID? = nil) async -> Bool {
        watchedConversation = conversationID
        if let owner { conversationOwner = owner }
        guard await supports(CompanionFeature.liveConversation), phase == .connected else { return false }
        let from = resume ? ConversationDelta.resumePoint(chatLines[conversationID]) : nil
        let ok = await perform(CompanionRequest(op: .watchConversation, item: from, conversation: conversationID), quiet: true)?.ok == true
        if ok { conversationHeard = Date() }
        return ok
    }

    /// Nook is writing in the watched conversation, but nothing came for a while: an update may be stuck on a bad
    /// connection, so the screen asks again (cheap: only what came after the last finished message).
    func conversationStalled(_ conversationID: String, now: Date = Date()) -> Bool {
        watchedConversation == conversationID && chatLines[conversationID]?.last?.streaming == true
            && now.timeIntervalSince(conversationHeard) > CompanionTiming.conversationStall
    }

    /// The conversation left the screen: the Mac stops sending it (unless another one opened meanwhile).
    func unwatchConversation(_ conversationID: String, owner: UUID? = nil) async {
        guard watchedConversation == conversationID, owner == nil || owner == conversationOwner else { return }
        watchedConversation = nil
        conversationOwner = nil
        guard can(CompanionFeature.liveConversation), phase == .connected else { return }
        await perform(CompanionRequest(op: .watchConversation), quiet: true)
    }

    /// Whether the open Nook conversation follows live right now, so its screen need not ask.
    var conversationIsLive: Bool { can(CompanionFeature.liveConversation) && phase == .connected && channel != nil }

    /// Whether the Chats tab and Nook's conversations follow live right now, so their screens need not ask.
    var chatsAreLive: Bool { can(CompanionFeature.liveChats) && phase == .connected && channel != nil }

    /// Your own words to a chat (a WhatsApp chat on the Mac), as an answer to `replyTo` when one is quoted. Through the
    /// outbox: it waits while the Mac cannot be reached, shown in the chat as waiting.
    func sendInbox(_ text: String, to chatID: String, replyTo: String? = nil) async -> Delivery {
        let delivery = await deliver(CompanionRequest(op: .inboxSend, item: chatID, text: text, replyTo: replyTo))
        if case .sent = delivery { await loadInbox() }
        return delivery
    }

    /// Read (`read`) or unread by hand; read tells WhatsApp too.
    func markInbox(_ chatID: String, read: Bool) async {
        await perform(CompanionRequest(op: .inboxMark, item: chatID, allow: read))
    }

    /// Pictures and files with your words to a chat whose app takes them (`InboxAbility.photo`, `.file`), through the
    /// outbox like words alone.
    func sendInbox(_ text: String, to chatID: String, replyTo: String? = nil, images: [CompanionImage], files: [CompanionFile]) async -> Delivery {
        var request = CompanionRequest(op: .inboxSend, item: chatID, text: text, replyTo: replyTo, images: images.isEmpty ? nil : images)
        request.attachments = files.isEmpty ? nil : files
        let delivery = await deliver(request)
        if case .sent = delivery { await loadInbox() }
        return delivery
    }

    /// Something done in a chat as on the Mac (`CompanionOp.inboxAct`), after your own tap: true when the Mac did it. The
    /// Mac answers with the chat and the list as they are after it; a refusal says why in `notice`.
    @discardableResult
    func actInInbox(_ chatID: String, _ action: InboxAction) async -> Bool {
        guard can(CompanionFeature.chatActions) else { return false }
        var request = CompanionRequest(op: .inboxAct, item: chatID)
        request.chatAction = action
        return await perform(request) != nil
    }

    /// The messages before the oldest one the phone has of a chat, read back from its app where Nook has no more.
    func loadOlderInbox(_ chatID: String) async {
        guard can(CompanionFeature.chatActions), let oldest = inboxLines[chatID]?.first?.id else { return }
        await perform(CompanionRequest(op: .inboxOlder, item: chatID, text: oldest), quiet: true)
    }

    /// A chat's info, as the Mac's chat info shows it.
    func loadInboxInfo(_ chatID: String) async {
        guard can(CompanionFeature.chatActions) else { return }
        await perform(CompanionRequest(op: .inboxInfo, item: chatID), quiet: true)
    }

    /// The chats whose name, people or messages hold `words`, as the Mac's search finds them.
    func searchInbox(_ words: String) async {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard can(CompanionFeature.chatActions), !words.isEmpty else {
            if !inboxFound.isEmpty { inboxFound = [] }
            return
        }
        await perform(CompanionRequest(op: .inboxSearch, text: words), quiet: true)
    }

    /// The photos of messages, asked for by `ChatMediaStore`.
    func fetchInboxMedia(_ chatID: String, lines: [String]) async -> [InboxMedia] {
        await perform(CompanionRequest(op: .inboxMedia, item: chatID, items: lines), quiet: true)?.inboxMedia ?? []
    }

    func stopChat(_ conversationID: String) async {
        await perform(CompanionRequest(op: .chatStop, conversation: conversationID))
    }

    // MARK: Why it does not connect

    /// Checks every route once more, in detail, and says what stands in the way (`CompanionDiagnosis`).
    func diagnose() async -> CompanionDiagnosis.Result {
        guard let link else { return CompanionDiagnosis.diagnose(.init(online: isOnline, probes: [])) }
        let key = link.key
        let checked = routes
        let outcomes = await withTaskGroup(of: (Int, CompanionDiagnosis.RouteOutcome).self) { group -> [CompanionDiagnosis.RouteOutcome] in
            for (index, route) in checked.enumerated() {
                group.addTask { (index, await RouteDiagnostics.probe(route, key: key)) }
            }
            var results = [CompanionDiagnosis.RouteOutcome](repeating: .unchecked, count: checked.count)
            for await (index, outcome) in group { results[index] = outcome }
            return results
        }
        let probes = zip(checked, outcomes).map { CompanionDiagnosis.Probe(route: $0.0, outcome: $0.1) }
        let result = CompanionDiagnosis.diagnose(.init(online: isOnline, probes: probes, compatibility: compatibility, lastError: lastRefusal))
        var fields = ["cause": result.cause.rawValue]
        for (index, probe) in probes.enumerated() { fields["\(probe.route.logKind).\(index)"] = String(describing: probe.outcome) }
        CompanionDiagnosticsLog.phone.record("diagnosis", fields)
        return result
    }

    /// What "Copy diagnostics" puts on the clipboard: versions, what is set up, and the redacted log. Nothing is sent.
    func diagnosticsBundle() -> String {
        CompanionDiagnosticsLog.phone.bundle(about: [
            "app": CompanionProtocol.appVersion ?? "?", "protocol": String(CompanionProtocol.version),
            "macApp": macAppVersion ?? "?", "macs": String(pairings.macs.count),
            "routes": routes.map(\.logKind).joined(separator: ","), "features": features.sorted().joined(separator: ","),
            "compatibility": String(describing: compatibility), "phase": String(describing: phase),
            "scopes": scopes.map { $0.sorted().joined(separator: ",") } ?? "all",
        ])
    }

    // MARK: Device key

    /// Tells the active Mac this phone's device key (`CompanionOp.bindKey`); from its "bound" on, every request to it is
    /// signed. "other" means the Mac already holds a different key for this pairing (this phone lost its own): only
    /// pairing again helps.
    private func bindDeviceKey(_ id: String) async {
        defer { bindingKey = false }
        guard let publicKey = DeviceKeyStore.publicKey(for: id) else { return }
        let response = await perform(CompanionRequest(op: .bindKey, text: publicKey.base64EncodedString()), quiet: true)
        guard id == pairings.active?.id else { return }
        switch response?.message {
        case "bound":
            DeviceKeyStore.markBound(id)
            CompanionDiagnosticsLog.phone.record("deviceKey", ["state": "bound"])
        case "other":
            CompanionDiagnosticsLog.phone.record("deviceKey", ["state": "other"])
            notice = String(localized: "Your Mac knows another key for this iPhone. Pair again with the code in Nook on your Mac.")
        default:
            break
        }
    }

    // MARK: Versions

    /// Opens Nook's update panel on the Mac, where the update waits for a click there; nothing is installed from the
    /// phone. Says what happened in `notice`.
    func requestMacUpdate() async {
        guard can(CompanionFeature.requestUpdate), let response = await perform(CompanionRequest(op: .requestUpdate)) else { return }
        switch response.message {
        case "available": notice = String(localized: "The update is waiting on your Mac: install it there.")
        case "none": notice = String(localized: "Nook on your Mac has no update ready yet.")
        default: notice = String(localized: "Nook on your Mac cannot update itself. Update it the way you installed it.")
        }
    }

    /// Whether this phone may install the Mac's update: the Mac takes it and the pairing may operate there.
    var installsMacUpdate: Bool { can(CompanionFeature.installUpdate) && allows(.operate) }

    /// Whether Settings and the computer menu offer an update button: installing from here, or else showing it there.
    var offersMacUpdate: Bool { installsMacUpdate || can(CompanionFeature.requestUpdate) }

    /// The update button in Settings and the computer menu: installs from the phone when it may, else opens the
    /// update panel on the Mac.
    func updateMac() async {
        if installsMacUpdate { await installMacUpdate() } else { await requestMacUpdate() }
    }

    /// Installs the update the home offers on the Mac, or restarts into one that waited for working agents. The answer
    /// carries the home again, so the card follows; `notice` says what happens.
    func installMacUpdate() async {
        guard installsMacUpdate, !Self.isDemo, let response = await perform(CompanionRequest(op: .installUpdate)) else { return }
        switch response.message {
        case "installing": notice = String(localized: "Nook on your Mac is installing the update. It starts again by itself.")
        case "waiting": notice = String(localized: "Agents on your Mac are still working. Tap Restart now to stop them and finish the update.")
        case "restarting": notice = String(localized: "Nook on your Mac is restarting into the new version.")
        case "blocked": notice = String(localized: "This update needs a choice on your Mac. Nook opened it there.")
        case "none": notice = String(localized: "Nook on your Mac has no update ready yet.")
        default: notice = String(localized: "Nook on your Mac cannot update itself. Update it the way you installed it.")
        }
    }

    /// Sends a request and takes in whatever the answer carries. The answer when the Mac said yes, else nil with the reason
    /// in `notice`. `quiet` is for the requests a screen repeats by itself: a session or chat that is gone says so on that
    /// screen instead of in an alert every few seconds.
    @discardableResult
    func perform(_ req: CompanionRequest, quiet: Bool = false) async -> CompanionResponse? {
        guard let link else { return nil }
        do {
            let response = try await transport(req, link: link)
            if response.ok {
                apply(response, to: req)
                // The Mac answered: whatever broke, it is reachable.
                if phase == .connected { endGrace() }
                if phase != .connected {
                    phase = .connected
                    // The Mac answers again while the supervisor waits between attempts: try the live connection now.
                    if channel == nil { wakeUp(resetBackoff: true) }
                }
                if !outbox.entries.isEmpty, !draining { Task { await drainOutbox() } }
                if let message = response.message {
                    switch message {
                    // A question to Nook waits in its conversation, where it shows (`ChatDigest.queued`).
                    case "queued" where req.op == .ask: break
                    case "queued": notice = String(localized: "Queued: the session is still busy.")
                    case "nobrain": brainReady = false
                    default: break
                    }
                } else if req.op == .chats {
                    brainReady = true
                }
                return response
            }
            if quiet, response.error == .unknownSession { return nil }
            if quiet, response.error == .unknownItem, req.op == .inboxChat { return nil }
            switch response.error {
            case .notAllowedFromPhone where req.op == .inboxSend:
                notice = String(localized: "Nook can only read this chat: answer it in its own app.")
            case .notAllowedFromPhone where response.message == "signature":
                notice = String(localized: "Your Mac knows another key for this iPhone. Pair again with the code in Nook on your Mac.")
            case .notAllowedFromPhone: notice = String(localized: "Not possible from your phone: open it on your Mac.")
            case .unknownSession where req.conversation != nil: notice = String(localized: "This chat is gone."); await loadChats()
            case .unknownItem where req.op == .inboxSend || req.op == .inboxMark:
                notice = String(localized: "This chat is gone."); await loadInbox()
            case .unknownItem, .unknownSession: notice = String(localized: "That has already been handled."); await refresh()
            case .stale: notice = String(localized: "The clocks of your phone and your Mac are too far apart.")
            case .rateLimited: notice = String(localized: "Slow down a little.")
            case .failed where response.message == "nobrain":
                brainReady = false
                notice = String(localized: "Nook has no brain set up on your Mac yet: choose one in Nook › Settings.")
            case .failed where response.message?.isEmpty == false:
                notice = String(localized: "Your Mac could not do this: \(response.message ?? "")")
            default: notice = String(localized: "Your Mac refused this.")
            }
        } catch {
            // With a live connection the supervisor decides whether the Mac is gone; a request that timed out alone
            // does not say so. Without one, right after it broke, the grace runs while it comes back.
            if channel == nil { unreachable(error.localizedDescription) }
        }
        return nil
    }

    /// A request whose answer the caller reads itself, refusals included, without a notice or a change of the
    /// connection's state: the preview's browser asks many at once and shows a failed one in the page.
    func reply(to req: CompanionRequest) async -> CompanionResponse? {
        guard let link else { return nil }
        return try? await transport(req, link: link)
    }

    /// Takes in what an answer carries. Every poll answers, mostly with the same data: a value is only assigned when it
    /// changed, so the screens are not redrawn each time.
    private func apply(_ response: CompanionResponse, to req: CompanionRequest) {
        // The badge is set on (re)connecting too, so one left from before is corrected. Older sessions (`history`) are
        // no live list: they are taken in where they were asked for. Incremental session deltas (`sessionDeltas`)
        // update the current list in place and self-heal with a full `list` fetch if an order mismatch occurs.
        let rawSessions: [SessionDigest]?
        if req.op == .history {
            rawSessions = nil
        } else if let full = response.sessions {
            rawSessions = full
        } else if response.sessionsChanged != nil || response.sessionsRemoved != nil || response.sessionsOrder != nil {
            if let merged = SessionListDelta.apply(changed: response.sessionsChanged ?? [],
                                                   removed: response.sessionsRemoved ?? [],
                                                   order: response.sessionsOrder, to: sessions) {
                rawSessions = merged
            } else {
                rawSessions = nil
                Task { await refresh() }
            }
        } else {
            rawSessions = nil
        }
        let live = rawSessions.map { settledItems.hiding($0, now: Date()) }
        if let list = live, list != sessions || phase != .connected {
            if list.needingYou != sessions.needingYou || phase != .connected { Notifications.setBadge(list.needingYou) }
            if list != sessions { sessions = list }
        }
        if let list = live { tookList(list) }
        if let name = response.macName, name != macName {
            macName = name
            if let id = pairings.active?.id {
                pairings.rename(id, to: name)
                PairingStore.save(pairings)
                macs = pairings.macs
            }
        }
        if req.op == .hello || req.op == .list || req.op == .subscribe, let id = pairings.active?.id {
            learnPlatform(response.platform, for: id)
        }
        // Only these answers report the Mac's feature list. Missing features on an older Mac clear this warning;
        // unrelated answers leave the last handshake result alone.
        if req.op == .hello || req.op == .list || req.op == .subscribe {
            let unknown = CompanionCompatibility.unknownFeatures(response.features)
            let hasUnknown = unknown?.isEmpty == false
            if hasUnknown != hasUnrecognizedMacFeatures { hasUnrecognizedMacFeatures = hasUnknown }
        }
        // Only an answer to hello, list or subscribe says what the Mac speaks (it carries the features too).
        if response.features != nil {
            let compatible = CompanionCompatibility.check(response)
            if compatible != compatibility { compatibility = compatible }
            if response.appVersion != macAppVersion { macAppVersion = response.appVersion }
            let granted = response.scopes.map(Set.init)
            if granted != scopes { scopes = granted }
            let notice = CompanionCompatibility.notice(response)
            if notice != versionNotice { versionNotice = notice }
        }
        if let features = response.features, Set(features) != self.features {
            self.features = Set(features)
            UserDefaults.standard.set(features, forKey: featuresKey)
            channel?.setCompressRequests(can(CompanionFeature.compression))
        }
        // A Mac that takes device keys gets this phone's once, right after pairing (`CompanionDeviceKey`).
        if response.features?.contains(CompanionFeature.deviceKey) == true, let id = pairings.active?.id,
           !DeviceKeyStore.isBound(id), !bindingKey {
            bindingKey = true
            Task { await bindDeviceKey(id) }
        }
        if let endpoints = response.endpoints { learn(endpoints) }
        // The relay the Mac uses now ("" when none): the route through it follows.
        if let relay = CompanionRoutes.withRelay(routes, relay: response.relay) {
            routes = relay
            saveRoutes(relay)
        }
        if req.op == .list || req.op == .hello || req.op == .subscribe { featuresKnown = true }
        if let options = response.launch, options != launchOptions {
            launchOptions = options
            // Kept, so a new session can be written (and wait in the outbox) while the Mac cannot be reached.
            cache.launch = options
            scheduleCacheSave()
        }
        if let append = response.timelineAppend, let session = response.timelineSession ?? req.session,
           response.timelineBefore == nil, req.item == nil || req.op != .timeline {
            if let merged = TimelineDelta.applyAppend(append, to: timelines[session]) {
                if timelines[session] != merged {
                    timelines[session] = merged
                    cache.record(timeline: merged, session: session, at: Date())
                    scheduleCacheSave()
                }
            } else {
                Task { await loadTimeline(session) }
            }
        } else if let timeline = response.timeline, let session = response.timelineSession ?? req.session,
                  response.timelineBefore == nil, req.item == nil || req.op != .timeline {
            // An update builds on the entry the phone already has; missing it, the whole conversation is asked for once.
            if let merged = TimelineDelta.apply(timeline, after: response.timelineAfter, to: timelines[session]) {
                if timelines[session] != merged {
                    timelines[session] = merged
                    cache.record(timeline: merged, session: session, at: Date())
                    scheduleCacheSave()
                }
            } else {
                Task { await loadTimeline(session) }
            }
        }
        if let files = response.diff, let session = req.session, diffs[session] != files { diffs[session] = files }
        if let list = response.conversations {
            if list != conversations { conversations = list }
            if cache.record(conversations: list) { scheduleCacheSave() }
        }
        if let found = response.conversationsFound, req.op == .chatSearch, found != nookFound { nookFound = found }
        if let archived = response.conversationsArchived, archived != nookArchived { nookArchived = archived }
        if let home = response.home, home != self.home { self.home = home }
        if response.messages != nil || response.messageAppend != nil,
           let conversation = response.messagesConversation ?? response.created ?? req.conversation {
            takeMessages(response, conversation: conversation)
        }
        if let chats = response.inbox {
            if chats != inbox { inbox = chats }
            if cache.record(inbox: chats) { scheduleCacheSave() }
            // The chats' own pictures: the ones the phone does not have yet, or that changed (`CompanionFeature.avatars`).
            if can(CompanionFeature.avatars) { ChatPictures.shared.update(chats, client: self) }
            // The real logo of each chat app on its chats, as the Mac shows it.
            if can(CompanionFeature.appIcons) { ChatPictures.shared.updateAppIcons(Set(chats.map(\.app)), client: self) }
            if response.message != inboxStatus { inboxStatus = response.message }
        }
        if let lines = response.inboxLines, let chat = response.inboxChat ?? req.item {
            // An older page goes before what the phone has; the newest messages keep the older ones paged back to.
            let kept = inboxLines[chat] ?? []
            let next = response.inboxBefore.map { InboxPaging.prepend(lines, before: $0, to: kept) }
                ?? InboxPaging.merge(latest: lines, into: kept)
            if inboxLines[chat] != next {
                inboxLines[chat] = next
                // Only the newest messages are kept for when the Mac is away, as before.
                if response.inboxBefore == nil, cache.record(inboxLines: lines, chat: chat, at: Date()) { scheduleCacheSave() }
            }
            if let more = response.inboxMore, inboxMore[chat] != more { inboxMore[chat] = more }
        }
        if let found = response.inboxFound, found != inboxFound { inboxFound = found }
        if let info = response.inboxInfo, inboxInfo[info.chat] != info { inboxInfo[info.chat] = info }
        takePulls(response, for: req)
        if let list = response.issues, req.op == .issues, issues != list { issues = list }
        if let notify = response.notify, self.notify != notify { self.notify = notify }
        if let accounts = response.usage?.accounts ?? response.home?.accounts { keepUsage(accounts) }
        if rawSessions != nil || response.launch != nil || response.features != nil { writeShareTargets() }
        // A Mac that says nothing of typing leaves it empty, never standing from an earlier answer.
        if response.inboxLines != nil, response.inboxBefore == nil, let chat = response.inboxChat ?? req.item {
            let typing = response.inboxTyping ?? []
            if inboxTyping[chat] ?? [] != typing { inboxTyping[chat] = typing }
        }
    }


    /// A list the active Mac answered just now: kept for the next launch, and the notifications about what no longer
    /// waits are taken away, with the badge set to what still does.
    private func tookList(_ list: [SessionDigest]) {
        let now = Date()
        // "Last updated HH:mm": a new value only when the minute changed, so a list every second redraws nothing.
        if lastUpdated.map({ Int($0.timeIntervalSince1970 / 60) != Int(now.timeIntervalSince1970 / 60) }) ?? true { lastUpdated = now }
        cache.record(sessions: list, at: now)
        scheduleCacheSave()
        keepAgentActivity(list, now: now)
        let pending = DeliveredNotifications.pending(list)
        guard pending != clearedPending, let mac = activeMacID else { return }
        clearedPending = pending
        Notifications.clearAnswered(pending: pending, mac: mac, onlyMac: pairings.macs.count == 1, badge: list.needingYou)
    }

    // MARK: Buttons on notifications

    /// Reads the pairings again when the app was started while the phone was locked (the Keychain could not be read
    /// then), so a notification's button finds its Mac once the phone is unlocked.
    private func reloadPairingsIfNeeded() {
        guard pairings.isEmpty else { return }
        let stored = PairingStore.load()
        guard !stored.isEmpty else { return }
        pairings = stored
        loadActive()
        phase = .offline("")
    }

    /// Opens a session from a notification: of the Mac that sent it, which becomes the active one when it is not.
    func open(session: String, mac: String?) {
        reloadPairingsIfNeeded()
        if let mac, mac != pairings.active?.id, pairings.contains(mac) { switchMac(to: mac) }
        openSession = session
    }

    /// A button on a notification (Allow, Deny, Reply), for the Mac that sent it (`mac` in the push; a Mac that does not
    /// say means the active one). Over the live connection when that Mac has one; otherwise the app keeps running in the
    /// background for it, looks for the best route to that Mac (the local network, Tailscale, the relay;
    /// `RouteProbe.pick`) and sends it there. When nothing answers, a notification says so: a Deny or a Reply is kept to
    /// try again (`NotificationRetries`), and a Reply also waits in that Mac's outbox.
    func notificationAction(_ request: CompanionRequest, mac macID: String?) async {
        reloadPairingsIfNeeded()
        guard let mac = macID.flatMap({ id in pairings.macs.first { $0.id == id } }) ?? pairings.active else { return }
        let work = BackgroundWork("Nook: answering from a notification")
        defer { work.end() }
        if let response = await deliverOnce(request, to: mac) {
            took(response, for: request, from: mac)
            return
        }
        CompanionDiagnosticsLog.phone.record("actionUnreachable", ["op": request.op.rawValue,
                                                                   "routes": mac.routes.map(\.logKind).joined(separator: ",")])
        let kept = retries.add(request, mac: mac.id, now: Date())
        RetryStore.save(retries)
        if request.op == .send { keepInOutbox(request, mac: mac) }
        await Notifications.couldNotReach(mac.name, mac: mac.id, session: request.session, retry: kept, id: request.id)
    }

    /// Tries again what notification buttons could not deliver, for one Mac or all: on a tap on "Couldn't reach", when
    /// the app comes to the front, and once connected to that Mac. `quiet`: no new notification when it still fails.
    func retryNotificationActions(mac only: String?, quiet: Bool) async {
        reloadPairingsIfNeeded()
        retries.expire(now: Date())
        defer { RetryStore.save(retries) }
        guard !retries.entries.isEmpty else { return }
        let work = BackgroundWork("Nook: trying again")
        defer { work.end() }
        for id in only.map({ [$0] }) ?? retries.macs {
            guard let mac = pairings.macs.first(where: { $0.id == id }) else {
                for entry in retries.waiting(for: id) { retries.remove(entry.id) }
                continue
            }
            for entry in retries.waiting(for: id) {
                var request = entry.request
                request.sent = Date().timeIntervalSince1970
                guard let response = await deliverOnce(request, to: mac) else {
                    if !quiet {
                        await Notifications.couldNotReach(mac.name, mac: mac.id, session: request.session, retry: true, id: entry.id)
                    }
                    // The Mac is out of reach: what else waits for it waits too.
                    break
                }
                retries.remove(entry.id)
                removeFromOutbox(entry.id, mac: mac)
                Notifications.removeCouldNotReach(entry.id)
                took(response, for: request, from: mac)
            }
        }
    }

    /// One request to one Mac, now: over the live connection when it is that Mac's, else over the best route that
    /// answers (`RouteProbe.pick`, the relay included). Nil when the Mac could not be reached. The request keeps its id,
    /// so a repeat after a lost answer is not carried out twice (`CommandReceipts`).
    private func deliverOnce(_ request: CompanionRequest, to mac: PairedMac) async -> CompanionResponse? {
        guard let link = mac.link else { return nil }
        if mac.id == pairings.active?.id, let channel, channel.isOpen,
           let response = try? await channel.request(request, timeout: 15) {
            return response
        }
        let clockBefore = ClockOffsets.offset(for: mac.id)
        // The route is found with a list (any Mac answers it), so the request itself goes over one route only, once.
        guard let picked = await RouteProbe.pick(mac.id == pairings.active?.id ? routes : mac.routes, key: link.key,
                                                 makeRequest: { CompanionRequest.versioned(.list) }) else { return nil }
        if picked.answer.ok, mac.id != pairings.active?.id, let list = picked.answer.sessions {
            otherSessions[mac.id] = list
            otherReachable[mac.id] = true
            learnPlatform(picked.answer.platform, for: mac.id)
        }
        var response = try? await exchange(request, link: link, route: picked.route)
        // Refused for the clock while the Mac said its time: once more, with the time corrected.
        if response?.error == .stale, CompanionClock.changed(clockBefore, ClockOffsets.offset(for: mac.id)) {
            response = try? await exchange(request, link: link, route: picked.route)
        }
        return response
    }

    /// Takes in a Mac's answer to a button: the active Mac's like any answer, another Mac's into its list. A refusal is
    /// the Mac's last word (the approval was answered on the Mac already): nothing to try again.
    private func took(_ response: CompanionResponse, for request: CompanionRequest, from mac: PairedMac) {
        if mac.id == pairings.active?.id {
            if response.ok { apply(response, to: request) }
            // The Mac answers: the supervisor need not wait out its backoff.
            if phase != .connected, channel == nil { wakeUp(resetBackoff: true) }
        } else if let list = response.sessions {
            otherSessions[mac.id] = list
        }
    }

    /// The outbox file and the features of a Mac, by its pairing id (`CompanionPairings.storageName`).
    private func outboxFile(for mac: PairedMac) -> String {
        CompanionPairings.storageName("companion-outbox.json", mac: mac.id, legacyID: pairings.legacyID)
    }

    /// A Reply that could not go also waits in its Mac's outbox (when that Mac answers repeats once,
    /// `CompanionFeature.retry`): shown in its session, it goes once the phone reaches that Mac.
    private func keepInOutbox(_ request: CompanionRequest, mac: PairedMac) {
        let featuresName = CompanionPairings.storageName("companion.features", mac: mac.id, legacyID: pairings.legacyID)
        guard (UserDefaults.standard.stringArray(forKey: featuresName) ?? []).contains(CompanionFeature.retry) else { return }
        if mac.id == pairings.active?.id {
            guard outbox.enqueue(request, now: Date()) else { return }
            OutboxStore.save(outbox, name: outboxName)
        } else {
            var other = OutboxStore.load(name: outboxFile(for: mac))
            guard other.enqueue(request, now: Date()) else { return }
            OutboxStore.save(other, name: outboxFile(for: mac))
        }
    }

    private func removeFromOutbox(_ id: String, mac: PairedMac) {
        if mac.id == pairings.active?.id {
            guard outbox.entries.contains(where: { $0.id == id }) else { return }
            outbox.remove(id)
            OutboxStore.save(outbox, name: outboxName)
        } else {
            var other = OutboxStore.load(name: outboxFile(for: mac))
            guard other.entries.contains(where: { $0.id == id }) else { return }
            other.remove(id)
            OutboxStore.save(other, name: outboxFile(for: mac))
        }
    }

    // MARK: Transport

    /// Sends a request: over the live connection when there is one, else over one short connection to the route in use
    /// (or the best known one). A request the Mac refused for the clock, while saying its time (`CompanionFeature.clock`),
    /// goes once more with the corrected time.
    private func transport(_ req: CompanionRequest, link: PairingLink) async throws -> CompanionResponse {
        let mac = PairedDevice.identifier(forKey: link.key)
        let clockBefore = ClockOffsets.offset(for: mac)
        let response = try await transportOnce(req, link: link)
        guard response.error == .stale, CompanionClock.changed(clockBefore, ClockOffsets.offset(for: mac)) else { return response }
        return try await transportOnce(req, link: link)
    }

    /// One try of `transport`. A request the Mac answers once (`CompanionFeature.retry`) may go again after the live
    /// connection broke under it: a repeat gets the first answer, it is never carried out twice.
    private func transportOnce(_ req: CompanionRequest, link: PairingLink) async throws -> CompanionResponse {
        if let channel, channel.isOpen {
            do {
                return try await channel.request(req, timeout: 15)
            } catch {
                // A slow answer on a connection that still lives is just slow.
                if channel.isOpen { throw error }
                guard !CommandReceipts.keeps(req.op) || can(CompanionFeature.retry) else { throw error }
            }
        }
        return try await request(req, using: link)
    }

    /// One short connection. When the Mac does not take it, it may have restarted on another port (or got another
    /// address): it is looked for by its Bonjour name, and the request goes there once. The key never changes, so a Mac
    /// that moved keeps working without pairing again.
    private func request(_ req: CompanionRequest, using link: PairingLink) async throws -> CompanionResponse {
        guard let route = activeRoute ?? routes.first else { throw CompanionClientError.timeout }
        do {
            return try await exchange(req, link: link, route: route)
        } catch where MacFinder.unreachable(error) {
            guard await relocate(), let moved = routes.first(where: { $0.hostKey != route.hostKey || $0.port != route.port }) else { throw error }
            let response = try await exchange(req, link: link, route: moved)
            activeRoute = moved
            return response
        }
    }

    private func exchange(_ req: CompanionRequest, link: PairingLink, route: CompanionRoute) async throws -> CompanionResponse {
        let framed = try CompanionChannel.frame(req, key: link.key, deviceID: PairedDevice.identifier(forKey: link.key),
                                                compress: can(CompanionFeature.compression))
        let key = link.key
        let reply = try await Exchange.run(route: route, key: key, payload: framed)
        // Opened and decoded off the main thread: a timeline, a diff, a file or a picture can be a large answer, and the
        // live channel decodes on its own queue too (`CompanionChannel.handle`).
        let response = try await Task.detached(priority: Task.currentPriority) {
            let opened = try CompanionSeal.open(reply, pairingKey: key, direction: .response)
            return try CompanionWire.decode(CompanionResponse.self, from: opened)
        }.value
        guard response.id == req.id else { throw CompanionClientError.badRequest }
        ClockOffsets.learn(from: response, mac: PairedDevice.identifier(forKey: link.key))
        return response
    }
}

extension CompanionDiagnosticsLog {
    /// The phone's companion log (docs/COMPANION.md, "Diagnostics"): local only, copied redacted from "Why can't I connect?".
    static let phone = CompanionDiagnosticsLog(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("companion-diagnostics.ndjson"))
}

extension CompanionRoute {
    /// The kind of route for the diagnostics log: never its address.
    var logKind: String { isRelay ? "relay" : kind.rawValue }
}

/// Messages that wait for a Mac, one file per Mac (`name`), of the app, that only opens while the phone is unlocked.
enum OutboxStore {
    private static func url(_ name: String) -> URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(name)
    }

    static func load(name: String) -> CompanionOutbox {
        guard let url = url(name), let data = try? Data(contentsOf: url),
              let outbox = try? JSONDecoder().decode(CompanionOutbox.self, from: data) else { return CompanionOutbox() }
        return outbox
    }

    static func save(_ outbox: CompanionOutbox, name: String) {
        guard let url = url(name) else { return }
        if outbox.entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(outbox) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
}


enum CompanionClientError: LocalizedError {
    case refused(CompanionError?)
    case storage, badRequest, timeout, closed, tooManyMacs

    var errorDescription: String? {
        switch self {
        case .refused: return String(localized: "Your Mac refused the code.")
        case .storage: return String(localized: "The key could not be saved.")
        case .badRequest: return String(localized: "Unreadable reply from your Mac.")
        case .timeout: return String(localized: "Your Mac does not answer. Is the companion on, and is the Mac awake? Away from home it needs “Reach this Mac away from home” or Tailscale.")
        case .closed: return String(localized: "The connection was lost.")
        case .tooManyMacs: return String(localized: "This iPhone is paired with as many computers as it can keep. Unpair one first.")
        }
    }
}

/// Finds the Mac on the local network by the Bonjour service its companion server announces
/// (`CompanionConstants.bonjourType`, named after the Mac), and where it listens now.
private enum MacFinder {
    struct Place {
        let host: String
        let port: UInt16
    }

    /// Errors that mean nothing listens at the saved place: refused, unreachable, or no answer at all.
    static func unreachable(_ error: Error) -> Bool {
        if case CompanionClientError.timeout = error { return true }
        guard let error = error as? NWError else { return false }
        switch error {
        case .posix(let code): return [.ECONNREFUSED, .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH, .ETIMEDOUT].contains(code)
        case .dns: return true
        default: return false
        }
    }

    /// The service named `name`, or the only one there is (the Mac was renamed); nil when none answers in a few seconds.
    static func find(name: String) async -> Place? {
        guard let endpoint = await browse(name: name) else { return nil }
        return await resolve(endpoint)
    }

    private static func browse(name: String) async -> NWEndpoint? {
        await withCheckedContinuation { continuation in
            let browser = NWBrowser(for: .bonjour(type: CompanionConstants.bonjourType, domain: nil), using: .tcp)
            let queue = DispatchQueue(label: "nook.companion.browse")
            let once = OnceValue<NWEndpoint?>(continuation)
            func finish(_ endpoint: NWEndpoint?) {
                browser.cancel()
                once.resume(endpoint)
            }
            browser.browseResultsChangedHandler = { results, _ in
                let services = results.map(\.endpoint)
                if let named = services.first(where: { if case .service(name, _, _, _) = $0 { return true } else { return false } }) {
                    finish(named)
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { finish(nil) }
            }
            browser.start(queue: queue)
            // Without the exact name, settle for the only Mac that answered.
            queue.asyncAfter(deadline: .now() + 3) {
                let services = browser.browseResults.map(\.endpoint)
                finish(services.count == 1 ? services[0] : nil)
            }
        }
    }

    /// Where a service listens, as an IPv4 or IPv6 address and port: connect to it and read the other end.
    private static func resolve(_ endpoint: NWEndpoint) async -> Place? {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let queue = DispatchQueue(label: "nook.companion.resolve")
            let once = OnceValue<Place?>(continuation)
            func finish(_ place: Place?) {
                connection.cancel()
                once.resume(place)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        let raw: String
                        switch host {
                        case .ipv4(let address): raw = "\(address)"
                        case .ipv6(let address): raw = "\(address)"
                        case .name(let name, _): raw = name
                        @unknown default: raw = "\(host)"
                        }
                        let text = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
                        finish(Place(host: text, port: port.rawValue))
                    } else {
                        finish(nil)
                    }
                case .failed, .waiting: finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 4) { finish(nil) }
        }
    }

    /// Resumes a continuation once, however many callbacks race.
    private final class OnceValue<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Never>?

        init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

        func resume(_ value: Value) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }
}

/// Notification permission, the push token, the buttons on a notification and the badge.
enum Notifications {
    static func requestAndRegister() async {
        let center = UNUserNotificationCenter.current()
        registerCategories()
        let granted = (try? await center.requestAuthorization(options: [.alert, .badge, .sound, .timeSensitive])) ?? false
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    static func registerCategories() {
        // The buttons ask for the phone to be unlocked: the pairings (the keys to reach the Mac) only open then.
        let deny = UNNotificationAction(identifier: PushCategory.actionDeny, title: String(localized: "Deny"),
                                        options: [.destructive, .authenticationRequired])
        let allow = UNNotificationAction(identifier: PushCategory.actionAllow, title: String(localized: "Allow"),
                                         options: [.authenticationRequired])
        // Answer the agent right from a notification that its turn ended, without opening the app.
        let reply = UNTextInputNotificationAction(identifier: PushCategory.actionReply, title: String(localized: "Reply"),
                                                  options: [.authenticationRequired],
                                                  textInputButtonTitle: String(localized: "Send"),
                                                  textInputPlaceholder: String(localized: "Message to the agent"))
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([
            UNNotificationCategory(identifier: PushCategory.approvalDeny, actions: [deny], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: PushCategory.approvalAllow, actions: [deny, allow], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: PushCategory.question, actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: PushCategory.info, actions: [reply], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: PushCategory.retry, actions: [], intentIdentifiers: [], options: [])
        ])
    }

    static func setBadge(_ count: Int) {
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }

    /// Takes away the delivered notifications of `mac` about approvals and questions that no longer wait
    /// (`DeliveredNotifications`), and sets the badge to what still does (nil leaves it).
    static func clearAnswered(pending: Set<String>, mac: String, onlyMac: Bool, badge: Int?) {
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications().map { note in
                DeliveredNotifications.Delivered(id: note.request.identifier, nook: note.request.content.userInfo["nook"] as? [String: Any])
            }
            let stale = DeliveredNotifications.stale(delivered, pending: pending, mac: mac, onlyMac: onlyMac)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
            if let badge { setBadge(badge) }
        }
    }

    /// Says that a button on a notification could not reach the Mac named `name`: with `retry`, a tap tries again
    /// (`CompanionClient.retryNotificationActions`); an Allow is not kept, so it says to answer again.
    static func couldNotReach(_ name: String, mac: String, session: String?, retry: Bool, id: String) async {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Not sent")
        content.body = retry ? String(localized: "Couldn’t reach \(name). Tap to try again.")
            : String(localized: "Couldn’t reach \(name): your answer was not sent. Open the app to answer again.")
        content.categoryIdentifier = PushCategory.retry
        if let session { content.threadIdentifier = session }
        var nook: [String: Any] = ["mac": mac, "retry": retry]
        if let session { nook["session"] = session }
        content.userInfo = ["nook": nook]
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: couldNotReachID(id), content: content, trigger: nil))
    }

    static func removeCouldNotReach(_ id: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [couldNotReachID(id)])
    }

    private static func couldNotReachID(_ id: String) -> String { "nook-retry-" + id }
}

/// A message your Mac refused (`CompanionClient.rejected`): what you wrote, the pictures with it, and why, in words.
struct RejectedMessage: Identifiable, Equatable {
    let id = UUID()
    let session: String
    let text: String
    let images: [CompanionImage]
    let reason: String

    static func reason(_ response: CompanionResponse) -> String {
        if let message = response.message, !message.isEmpty { return message }
        switch response.error ?? .failed {
        case .unknownSession: return String(localized: "This session is gone.")
        case .badRequest: return String(localized: "The message was empty or too long, or a picture could not be read.")
        case .notAllowedFromPhone: return String(localized: "Your Mac does not let this iPhone send that.")
        default: return String(localized: "Your Mac refused this.")
        }
    }
}

#if DEBUG
// MARK: Demo

extension CompanionClient {
    static var isDemo: Bool { ProcessInfo.processInfo.arguments.contains("-NookDemo") }

    /// A session's folder in the demo: a few entries, and one file's text.
    static func demoFolder(_ path: String) -> FolderDigest {
        switch path {
        case "":
            return FolderDigest(path: "", entries: [.init(name: "Sources", isFolder: true), .init(name: "Tests", isFolder: true),
                                                    .init(name: "Package.swift", isFolder: false, size: 812),
                                                    .init(name: "README.md", isFolder: false, size: 2_410)])
        case "Sources":
            return FolderDigest(path: path, entries: [.init(name: "RelayClient.swift", isFolder: false, size: 6_120)])
        default:
            return FolderDigest(path: path, text: """
            // swift-tools-version:5.9
            import PackageDescription

            let package = Package(name: "Relay", targets: [.target(name: "Relay"), .testTarget(name: "RelayTests")])
            """)
        }
    }

    /// Sample sessions, chats and a conversation, without a Mac (launch argument `-NookDemo`, Debug builds only): to look
    /// at the screens in the Simulator and compare them with the Mac's.
    /// An answer with every kind of block, to judge how the transcript reads (`-NookDemoSession s5`).
    static let demoRichAnswer = """
    The notes for **2.4** are in `docs/RELEASE-NOTES.md`. Here is what changed and why.

    ## What is new

    - **Find in a conversation:** search a session's messages from its title menu.
    - **Turn changes:** each answer ends with the files it changed, with `+` and `−` counts.
    - The phone keeps the last conversation, so it reads without your Mac.
      - Pictures stay on the Mac.

    ### The reconnect fix

    The relay waited up to `64 s` after the Mac woke. It now resets its backoff on wake:

    ```swift
    func macDidWake() {
        backoff = .initial   // start over after sleep
        Task { await reconnect(reason: "wake") }
    }
    ```

    | Case | Before | After |
    |---|---|---|
    | Sleep 5 min | 64 s | 1 s |
    | Wi-Fi switch | 32 s | 1 s |

    > Mention the relay change first: it is what people noticed.

    1. Review the notes.
    2. Merge the pull request.
    3. Tag `v2.4.0`.
    """

    func loadDemo() {
        let now = Date().timeIntervalSince1970
        macName = "MacBook Pro"
        features = [CompanionFeature.agentsTab, CompanionFeature.gitQuick, CompanionFeature.scheduledTasks, CompanionFeature.preview, CompanionFeature.start, CompanionFeature.fullTranscript, CompanionFeature.timeline, CompanionFeature.chat, CompanionFeature.inbox,
                    CompanionFeature.manage, CompanionFeature.steer, CompanionFeature.images, CompanionFeature.attachments,
                    CompanionFeature.workspace, CompanionFeature.pullRequests, CompanionFeature.pullActions, CompanionFeature.notifySettings, CompanionFeature.chatActions,
                    CompanionFeature.home, CompanionFeature.music, CompanionFeature.nookChats, CompanionFeature.nookComposer,
                    CompanionFeature.actionSuggestions]
        // What a new session can start with, as the Mac offers it (the New session sheet, `-NookDemoShow newSession`).
        launchOptions = LaunchOptions(
            agents: [.init(id: "claude", name: "Claude Code", canPlan: true,
                           models: [.init(id: "", name: "Default"), .init(id: "opus", name: "Opus"), .init(id: "sonnet", name: "Sonnet")],
                           defaultModel: "", canMainThread: true,
                           efforts: [.init(id: "", name: "Default"), .init(id: "high", name: "High")], defaultEffort: "",
                           permissions: [.init(id: "ask", name: "Ask first"), .init(id: "edits", name: "Allow edits")],
                           defaultPermission: "ask"),
                     .init(id: "codex", name: "Codex", canPlan: true)],
            projects: [.init(path: "/Users/demo/nook", name: "nook", canWorktree: true, branches: ["main", "develop"], defaultBase: "main"),
                       .init(path: "/Users/demo/website", name: "website", canWorktree: true)],
            defaultAgent: "claude", defaultProject: "/Users/demo/nook", defaultPlan: false, defaultWorktree: true)
        // Nook's composer choices, as the Mac offers them.
        nookComposer = NookComposerDigest(
            model: "Claude Code · Opus", models: [
                .init(id: "agent|claude|opus", title: "Opus", group: "Claude Code", chosen: true),
                .init(id: "agent|claude|sonnet", title: "Sonnet", group: "Claude Code", chosen: false),
                .init(id: "mlx|qwen", title: "Qwen 3", group: "On your Mac", chosen: false),
            ],
            access: "small", accesses: [
                .init(id: "ask", title: "Ask first", detail: "Every action waits for your click.", chosen: false),
                .init(id: "small", title: "Small things", detail: "Music, volume, an app, a reminder right away.", chosen: true),
                .init(id: "more", title: "More", detail: "Also your calendar and notes.", chosen: false, macOnly: true),
            ],
            scope: "All sources", restricted: false,
            only: [.init(id: "calendar", title: "Calendar", chosen: false), .init(id: "mail", title: "Mail", chosen: false),
                   .init(id: "web", title: "Web", chosen: false)],
            never: [.init(id: "screen", title: "Screen", chosen: false), .init(id: "web", title: "Web", chosen: false),
                    .init(id: "clipboard", title: "Clipboard", chosen: false)])
        pulls = [
            PullDigest(url: "https://github.com/example/nook/pull/1421", repo: "example/nook", number: 1421,
                       title: "Reset the relay backoff after wake", author: "you", state: "open", ci: "passing", review: "required",
                       conflict: false, additions: 48, deletions: 12, updated: now - 900, group: "mine",
                       headBranch: "fix/relay", baseBranch: "main"),
            PullDigest(url: "https://github.com/example/nook/pull/1418", repo: "example/nook", number: 1418,
                       title: "Usage page in Settings", author: "anna", state: "open", ci: "pending", review: "required",
                       conflict: false, additions: 230, deletions: 41, updated: now - 5400, group: "review",
                       headBranch: "feature/usage", baseBranch: "main"),
        ]
        // The pull requests s2 works on: its own branch's, and one it was asked to look at.
        linkedPulls["s2"] = [pulls[0],
                             PullDigest(url: "https://github.com/example/nook/pull/1409", repo: "example/nook", number: 1409,
                                        title: "Keep the relay socket across sleep", author: "you", state: "merged", ci: "passing",
                                        review: "approved", conflict: false, additions: 31, deletions: 4, updated: now - 86000,
                                        group: "linked", headBranch: "fix/relay-sleep", baseBranch: "main")]
        loadPullDemo(now: now)
        sessions = [
            SessionDigest(id: "s1", title: "Add the usage page to Settings", agent: "Claude Code", attention: "approval",
                          folder: "nook", branch: "feature/usage", updated: now - 60, excerpt: "",
                          items: [.init(id: "i1", kind: .approval, title: "Run swift test", detail: "swift test --filter UsageTests",
                                        canAllow: true, options: [])]),
            SessionDigest(id: "s2", title: "Fix the flaky relay reconnect", agent: "Codex", attention: "working",
                          folder: "nook", branch: "fix/relay", updated: now - 180, excerpt: "", items: []),
            SessionDigest(id: "s3", title: "Translate the onboarding", agent: "Gemini CLI", attention: "ready",
                          folder: "website", branch: nil, updated: now - 1500, excerpt: "", items: []),
            SessionDigest(id: "s4", title: "Refactor the chat list", agent: "Cursor", attention: "idle",
                          folder: "nook", branch: "main", updated: now - 7200, excerpt: "", items: []),
            SessionDigest(id: "s5", title: "Write release notes", agent: "OpenCode", attention: "finished",
                          folder: "docs", branch: nil, updated: now - 90000, excerpt: "", items: []),
            SessionDigest(id: "s6", title: "Speed up the chat search", agent: "Claude Code", attention: "working",
                          folder: "nook", branch: "perf/search", updated: now - 40, excerpt: "", items: []),
            SessionDigest(id: "s7", title: "Fix the pricing page layout", agent: "Codex", attention: "ready",
                          folder: "website", branch: "fix/pricing", updated: now - 2400, excerpt: "", items: []),
        ]
        // What each changed, for the row's third line as the Mac's sidebar shows it.
        for (id, lines) in ["s1": (230, 41), "s2": (12, 3), "s6": (88, 20), "s7": (31, 9)] {
            guard let index = sessions.firstIndex(where: { $0.id == id }) else { continue }
            sessions[index].linesAdded = lines.0
            sessions[index].linesRemoved = lines.1
        }
        sessions = Self.demoAgentsTab(sessions, now: now)
        timelines["s5"] = [
            TimelineEntry(id: "r1", kind: .user, text: "Write the release notes for 2.4.", date: now - 90400, failed: false),
            TimelineEntry(id: "r2", kind: .tool, text: "Read CHANGELOG.md", detail: "Read", date: now - 90300, failed: false),
            TimelineEntry(id: "r3", kind: .change, text: "Edited RELEASE-NOTES.md", detail: "docs/RELEASE-NOTES.md", date: now - 90200,
                          failed: false, output: "@@ -1,3 +1,6 @@\n # Nook\n+## 2.4\n+- The phone shows what each turn changed.\n+- Find in a conversation.\n-Draft"),
            TimelineEntry(id: "r4", kind: .assistant, text: Self.demoRichAnswer, date: now - 90100, failed: false),
        ]
        timelines["s2"] = [
            TimelineEntry(id: "t1", kind: .user, text: "The relay drops after the Mac sleeps. Can you find out why?", date: now - 600, failed: false),
            TimelineEntry(id: "t2", kind: .tool, text: "Read RelayClient.swift", date: now - 590, failed: false),
            TimelineEntry(id: "t3", kind: .tool, text: "Searched for reconnect", date: now - 580, failed: false),
            TimelineEntry(id: "t4", kind: .assistant, text: "The socket is closed on sleep, but **the backoff never resets**. I'll reset it when the network comes back.", date: now - 500, failed: false),
            TimelineEntry(id: "t5", kind: .user, text: "Good, go ahead.", date: now - 300, failed: false),
            TimelineEntry(id: "t6", kind: .tool, text: "Edited RelayClient.swift", date: now - 200, failed: false),
            TimelineEntry(id: "t6c", kind: .change, text: "Edited RelayClient.swift", detail: "Sources/Relay/RelayClient.swift",
                          date: now - 199, failed: false,
                          output: "@@ -41,6 +41,9 @@\n     monitor.pathUpdateHandler = { path in\n-        guard path.status == .satisfied else { return }\n+        guard path.status == .satisfied else { return }\n+        self.resetBackoff()\n+        self.reconnect()\n     }"),
            TimelineEntry(id: "t7", kind: .tool, text: "swift test --filter RelayClientTests", detail: "Bash", date: now - 150, failed: false,
                          output: "Building for debugging...\nTest Suite 'RelayClientTests' started\nTest Case 'testBackoffResetsAfterWake' passed (0.012 seconds)\nExecuted 8 tests, with 0 failures"),
            TimelineEntry(id: "t8", kind: .assistant, text: """
            ## What changed

            The backoff now resets when the network comes back:

            1. `RelayClient` listens for `NWPathMonitor` updates.
            2. On a satisfied path it calls `resetBackoff()` and reconnects.
            - [x] Reset on wake
            - [ ] Test on a real Mac sleep

            ```swift
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied else { return }
                self?.resetBackoff(); self?.reconnect(reason: .networkReturned)
            }
            ```

            | Case | Before | After |
            |---|---|---|
            | Sleep 5 min | 64 s to reconnect | 1 s |
            | Wi-Fi switch | 32 s | 1 s |

            > [!NOTE]
            > The old backoff still applies when the relay itself is down.
            """, date: now - 100, failed: false, clipped: true),
        ]
        conversations = [
            ChatDigest(id: "c1", title: "Plan for tomorrow", updated: now - 3600, busy: false, waiting: false, preview: "You have three meetings…",
                       unread: true),
            ChatDigest(id: "c2", title: "Mail from Anna", updated: now - 86000, busy: false, waiting: true, preview: "Shall I answer her?"),
            ChatDigest(id: "c3", title: "Groceries for the weekend", updated: now - 86400 * 9, busy: false, waiting: false,
                       preview: "Pasta, tomatoes, basil and a good olive oil.", pinned: true),
            ChatDigest(id: "c4", title: "Release notes for 2.4", updated: now - 5400, busy: false, waiting: false,
                       preview: "Here is a first draft with the three biggest changes."),
            ChatDigest(id: "c5", title: "Train times to Utrecht", updated: now - 86400 * 3, busy: false, waiting: false,
                       preview: "The 8:12 gets you there at 8:49."),
        ]
        // Two of Nook's chats with their messages, so they read as conversations (`-NookDemoShow nookChat`).
        chatLines = [
            "c1": [ChatLine(id: "c1-1", fromNook: false, text: "What does tomorrow look like?", date: now - 3700,
                            streaming: false, status: "", failed: false, onMac: false),
                   ChatLine(id: "c1-2", fromNook: true, text: """
                   You have three meetings tomorrow:

                   - **09:30** Stand-up with the team
                   - **14:00** Design review, room 3
                   - **16:30** Call with Pieter

                   The morning before the design review is free, a good moment for the slides.
                   """, date: now - 3600, streaming: false, status: "", failed: false, onMac: false)],
            "c2": [ChatLine(id: "c2-1", fromNook: true, text: "Anna asks whether you can move Thursday's lunch to Friday. Shall I answer her?",
                            date: now - 86000, streaming: false, status: "", failed: false, onMac: false)],
        ]
        nookArchived = Self.demoArchive.count
        home = HomeDigest(
            lines: [.init(id: "h1", title: "Run swift test", subtitle: "Claude Code waits for your yes", icon: "agent:Claude Code", tone: "amber",
                          session: "s1"),
                    .init(id: "h2", title: "Design review at 14:00", subtitle: "In 25 minutes · Room 3", icon: "symbol:calendar", tone: "iris")],
            events: [.init(id: "e1", title: "Design review", start: now + 1500, end: now + 4500, location: "Room 3", calendar: "Work"),
                     .init(id: "e2", title: "Dinner with Anna", start: now + 18000, end: now + 23400, location: "", calendar: "Home")],
            suggestions: ["Prepare me for the design review", "What did my agents finish today?", "Summarize my unread mail", "Plan my evening"],
            track: .init(title: "Weightless", artist: "Marconi Union", album: "Weightless", app: "Music", playing: true, position: 80, duration: 480),
            accounts: [.init(id: "a1", agent: "Claude", account: "Work", limits: [.init(label: "5-hour", percent: 42, resetsAt: now + 5400)]),
                       .init(id: "a2", agent: "Codex", account: "Personal", limits: [.init(label: "Weekly", percent: 71, resetsAt: now + 86400 * 2)])])
        // Every chat app takes what its app takes (`InboxAbility`), as the Mac would say.
        let everything = InboxAbility.names(Set(InboxAbility.allCases))
        var anna = InboxChatDigest(id: "w1", app: "whatsapp", appName: "WhatsApp", name: "Anna de Vries", preview: "Zie je morgen!",
                                   last: now - 120, unread: 2, canSend: true, ticks: nil, waitsInApp: false)
        anna.abilities = everything
        anna.pinned = true
        anna.group = false
        var team = InboxChatDigest(id: "w2", app: "telegram", appName: "Telegram", name: "Team Nook", preview: "Jan: de build is groen",
                                   last: now - 3000, unread: 0, canSend: true, ticks: nil, waitsInApp: true)
        team.abilities = everything
        team.group = true
        team.mutedInApp = true
        team.hasInfo = true
        var pieter = InboxChatDigest(id: "w3", app: "messages", appName: "Messages", name: "Pieter", preview: "Top, dank je",
                                     last: now - 90000, unread: 0, canSend: false, ticks: "read", waitsInApp: false)
        pieter.abilities = []
        inbox = [anna, team, pieter]
        var poll = InboxLine(id: "t3", text: "📊 Lunch vrijdag?", date: now - 3200, sender: "Jan", fromMe: false, reactions: [])
        poll.poll = InboxPoll(question: "Lunch vrijdag?", options: [.init(text: "Pizza", votes: 3, chosen: true),
                                                                    .init(text: "Sushi", votes: 1, chosen: false)],
                              multiple: false, counted: true)
        var notice = InboxLine(id: "t1", text: "Sanne is toegevoegd", date: now - 4000, sender: "", fromMe: false, reactions: [])
        notice.notice = true
        var edited = InboxLine(id: "t4", text: "De build is groen, release staat klaar", date: now - 3000, sender: "Jan",
                               fromMe: false, reactions: ["🎉 2"])
        edited.edited = true
        edited.myReactions = ["🎉"]
        inboxLines["w2"] = [notice,
                            InboxLine(id: "t2", text: "Wie pakt de review?", date: now - 3600, sender: "Sanne", fromMe: false, reactions: []),
                            poll, edited]
        inboxMore["w2"] = true
        inboxLines["w1"] = [
            InboxLine(id: "l1", text: "Hoi! Ben je morgen op kantoor?", date: now - 900, sender: "", fromMe: false,
                      attachment: nil, ticks: nil, quoteSender: nil, quoteText: nil, reactions: []),
            InboxLine(id: "l2", text: "Ja, vanaf negen uur", date: now - 600, sender: "", fromMe: true,
                      attachment: nil, ticks: "read", quoteSender: nil, quoteText: nil, reactions: ["👍"]),
            InboxLine(id: "l3", text: "Zie je morgen!", date: now - 120, sender: "", fromMe: false,
                      attachment: nil, ticks: nil, quoteSender: nil, quoteText: nil, reactions: []),
        ]
        // `-NookDemoLong YES`: a long conversation on s2 that the agent keeps adding to, to check that reading it holds
        // still while new work streams in at the end.
        if UserDefaults.standard.bool(forKey: "NookDemoLong") {
            // And a long chat with Anna whose last eight messages from her are new, to check that it opens at them.
            inboxLines["w1"] = (0..<40).map { index in
                let mine = index % 3 == 1
                return InboxLine(id: "old\(index)", text: mine ? "Antwoord \(index)" : "Bericht \(index) van Anna",
                                 date: now - 7200 + Double(index) * 150, sender: mine ? "" : "Anna de Vries", fromMe: mine,
                                 attachment: nil, ticks: mine ? "read" : nil, quoteSender: nil, quoteText: nil, reactions: [])
            }
            if let index = inbox.firstIndex(where: { $0.id == "w1" }) {
                inbox[index].unread = 8
                inbox[index].last = inboxLines["w1"]?.last?.date ?? now
            }
            timelines["s2"] = Self.demoLongConversation(now: now) + (timelines["s2"] ?? [])
            Task { @MainActor [weak self] in
                var step = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard let self else { return }
                    step += 1
                    let entry = step % 4 == 0
                        ? TimelineEntry(id: "live\(step)", kind: .assistant,
                                        text: "Checked step \(step). The reconnect holds after **\(step) sleeps**.\n\n- the socket reopens\n- the backoff resets",
                                        date: Date().timeIntervalSince1970, failed: false)
                        : TimelineEntry(id: "live\(step)", kind: .tool, text: "swift test --filter Relay\(step)", detail: "Bash",
                                        date: Date().timeIntervalSince1970, failed: false)
                    timelines["s2", default: []].append(entry)
                }
            }
        }
        phase = .connected
    }

    /// Twelve finished turns, each a question, a few steps and an answer of a few paragraphs.
    private static func demoLongConversation(now: Double) -> [TimelineEntry] {
        (0..<12).flatMap { turn -> [TimelineEntry] in
            let start = now - Double(12 - turn) * 3600 - 2000
            return [
                TimelineEntry(id: "l\(turn)u", kind: .user, text: "Question \(turn + 1): what about the reconnect after a Wi-Fi switch?",
                              date: start, failed: false),
                TimelineEntry(id: "l\(turn)a", kind: .tool, text: "Read RelayClient.swift", detail: "Read", date: start + 10, failed: false),
                TimelineEntry(id: "l\(turn)b", kind: .tool, text: "rg reconnect", detail: "Grep", date: start + 20, failed: false),
                TimelineEntry(id: "l\(turn)c", kind: .assistant, text: """
                ### Turn \(turn + 1)

                The relay keeps one socket per Mac. When the path changes, `NWPathMonitor` reports it and the client \
                closes the old socket before it opens a new one, so nothing is sent twice.

                1. The path changes.
                2. The client waits for a satisfied path.
                3. It reconnects with a fresh backoff.

                ```swift
                monitor.pathUpdateHandler = { path in reconnect(path) }
                ```

                That is why the phone came back within a second in every run.
                """, date: start + 60, failed: false),
            ]
        }
    }
}
#endif
