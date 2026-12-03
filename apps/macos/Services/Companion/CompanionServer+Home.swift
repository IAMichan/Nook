import SwiftUI

/// Nook's home and usage for the iPhone companion: the same Today rows, agenda, player and plan limits as the notch and
/// Settings › Coding agents, read from the same places so the phone and the Mac never disagree.
extension CompanionServer {
    // MARK: Home

    func home(_ request: CompanionRequest, app: AppModel) -> CompanionResponse {
        refreshQuotasNow(app)
        let now = Date()
        let lines = app.todayItems.prefix(8).map { item in
            HomeDigest.Line(id: item.id, title: CompanionPolicy.clip(item.title, limit: 200),
                            subtitle: CompanionPolicy.clip(item.subtitle, limit: 200), icon: Self.icon(item.logo), tone: Self.tone(item.color),
                            session: Self.homeSession(item.id), chat: Self.homeChat(item.id))
        }
        let events = app.upcoming.filter { $0.end > now }.prefix(8).map { event in
            HomeDigest.Event(id: event.id, title: CompanionPolicy.clip(event.title, limit: 200), start: event.start.timeIntervalSince1970,
                             end: event.end.timeIntervalSince1970, location: CompanionPolicy.clip(event.location, limit: 120),
                             calendar: CompanionPolicy.clip(event.calendar, limit: 120))
        }
        let track = app.nowPlaying.current.map { info in
            HomeDigest.Track(title: CompanionPolicy.clip(info.title, limit: 200), artist: CompanionPolicy.clip(info.artist, limit: 200),
                             album: CompanionPolicy.clip(info.album, limit: 200), app: CompanionPolicy.clip(info.app, limit: 60),
                             playing: info.isPlaying,
                             position: info.estimatedPosition(at: now), duration: Double(info.duration))
        }
        let digest = HomeDigest(lines: Array(lines), events: Array(events), suggestions: app.startSuggestions.prefix(4).map { CompanionPolicy.clip($0.text, limit: 200) },
                                track: track, accounts: accounts(app), update: updateOffer())
        return CompanionResponse(id: request.id, ok: true, sessions: digests(app), home: digest)
    }

    /// The phone's id of the session a Today row is about, from the row's id (`AppModel.agentAttention`): an agent in a
    /// terminal ("agent-<key>", the phone's `terminal:<key>`) or a session Nook runs ("run-<id>"); nil for other rows.
    static func homeSession(_ itemID: String) -> String? {
        if itemID.hasPrefix("agent-") { return CompanionAgents.terminalPrefix + itemID.dropFirst("agent-".count) }
        if itemID.hasPrefix("run-") { return String(itemID.dropFirst("run-".count)) }
        return nil
    }

    /// The chat a Today row about a reply you owe is about ("owed-<chat>", `AppModel.owedChatAttention`); nil otherwise.
    static func homeChat(_ itemID: String) -> String? {
        itemID.hasPrefix("owed-") ? String(itemID.dropFirst("owed-".count)) : nil
    }

    // MARK: Updates

    /// The update the phone's home shows; nil when there is nothing to install. A step back to Stable is not offered
    /// there: it is chosen and started in Settings on this Mac.
    func updateOffer() -> UpdateOffer? {
        let updater = AppUpdater.shared
        let version: String
        let changes: Int
        if let release = updater.releaseUpdate {
            if release.downgrade { return nil }
            version = release.version.description
            changes = release.changeCount
        } else if let available = updater.available {
            version = available.shortTarget
            changes = available.count
        } else {
            return nil
        }
        let state: String
        switch updater.phase {
        case .installing: state = "installing"
        case .readyToRestart, .readyToBuildInXcode: state = "readyToRestart"
        case .failed: state = "failed"
        default: state = "available"
        }
        let installing = if case .installing = updater.phase { true } else { false }
        return UpdateOffer(version: version, state: state, changes: changes, progress: installing ? updater.downloadProgress : nil)
    }

    /// `installUpdate`: installs what the update button offers, or restarts into an update that waited for agents. A
    /// checkout that needs a decision (uncommitted changes, another branch) or a run from Xcode stays a click on the Mac.
    func installUpdate(_ request: CompanionRequest, app: AppModel, deviceID: String) -> CompanionResponse {
        let updater = AppUpdater.shared
        let message: String
        switch updater.phase {
        case .unavailable:
            message = "unavailable"
        case .installing:
            message = "installing"
        case .readyToRestart where updater.waitingDowngradeFrom != nil:
            // A step back to Stable finishes from this Mac, never from the phone (as on Windows and Linux).
            message = "none"
        case .readyToRestart:
            message = "restarting"
            audit("update_restart", deviceName(deviceID))
            // A moment, so the answer reaches the phone before Nook quits.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { updater.restart() }
        default:
            if !updater.hasUpdate || updater.releaseUpdate?.downgrade == true {
                // A step back to Stable starts only from this Mac, never from the phone.
                message = "none"
            } else if updater.fromXcode || (updater.available.map { $0.preflight != .ready } ?? false) {
                updater.showPanel()
                message = "blocked"
            } else {
                audit("update_install", deviceName(deviceID))
                updater.install()
                message = "installing"
            }
        }
        var answer = home(request, app: app)
        answer.message = message
        return answer
    }

    private func deviceName(_ id: String) -> String {
        CompanionStore.shared.devices.first { $0.id == id }?.name ?? ""
    }

    /// The player's buttons. Only what the notch's player offers; nothing else on the Mac is controlled from here.
    func music(_ request: CompanionRequest, app: AppModel) -> CompanionResponse {
        let command: NowPlayingService.Command
        switch request.text {
        case "playpause": command = .playPause
        case "next": command = .next
        case "previous": command = .previous
        default: return .failure(request.id, .badRequest)
        }
        guard app.nowPlaying.current != nil else { return .failure(request.id, .unknownItem) }
        app.nowPlaying.control(command)
        audit("music", request.text ?? "")
        return home(request, app: app)
    }

    private static func icon(_ logo: TodayItem.Logo?) -> String {
        switch logo {
        case .source(let id): return "source:" + id
        case .agent(let name): return "agent:" + name
        case .symbol(let name): return "symbol:" + name
        case nil: return "symbol:circle.fill"
        }
    }

    /// The state colors keep their meaning on the phone; anything else is Nook's own iris.
    private static func tone(_ color: Color) -> String {
        if color == NookTheme.amber { return "amber" }
        if color == NookTheme.coral || color == NookTheme.coralSoft { return "coral" }
        if color == NookTheme.mint || color == NookTheme.mintSoft { return "mint" }
        return "iris"
    }

    // MARK: Usage

    func usage(_ request: CompanionRequest, app: AppModel) -> CompanionResponse {
        refreshQuotasNow(app)
        let range = request.item.flatMap(UsageRange.init(rawValue:)) ?? .week
        let report = UsageReport.make(runs: app.workspace.runs, filter: UsageReport.Filter(range: range, provider: nil, model: nil, project: nil))
        let digest = UsageDigest(
            accounts: accounts(app), range: range.rawValue,
            sessions: report.sessions, completed: report.completed, failed: report.failed, running: report.running,
            inputTokens: report.inputTokens, outputTokens: report.outputTokens,
            cacheTokens: report.cacheReadTokens + report.cacheWriteTokens, cost: report.reportedCostUSD,
            days: report.days.map { .init(day: $0.day.timeIntervalSince1970, agent: $0.provider.displayName, tokens: $0.tokens) },
            models: report.rows.prefix(20).map { row in
                .init(agent: row.provider.displayName, model: CompanionPolicy.clip(row.model, limit: 120), sessions: row.sessions,
                      tokens: row.inputTokens + row.outputTokens + row.cacheReadTokens, cost: row.reportedCostUSD)
            })
        return CompanionResponse(id: request.id, ok: true, usage: digest)
    }

    /// Every connected account with the limits it reported, as in Settings › Coding agents.
    private func accounts(_ app: AppModel) -> [UsageDigest.Account] {
        app.connectedProfiles.map { profile in
            UsageDigest.Account(id: profile.id, agent: profile.kind.shortName, account: AccountLabel.name(profile, app: app),
                                limits: app.quota.limits(for: profile).map { limit in
                                    .init(label: limit.label, percent: limit.percent, resetsAt: limit.resetsAt?.timeIntervalSince1970,
                                          note: limit.note, duration: limit.duration)
                                })
        }
    }

    /// Reads the limits again when the phone looks, at most every two minutes (as a usage view on the Mac does).
    private func refreshQuotasNow(_ app: AppModel) {
        guard Date().timeIntervalSince(QuotaPace.last) > 120 else { return }
        QuotaPace.last = Date()
        app.refreshQuotas()
    }
}

@MainActor
private enum QuotaPace {
    static var last = Date.distantPast
}
