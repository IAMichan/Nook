import SwiftUI

/// A session that runs in Nook on another computer, opened from the Agents list (`NookRemoteSessionID`): its
/// conversation as it follows live over that computer's connection (`NookMachineLinks.watch`), what it waits for, and a
/// field to write to it. Nothing runs on this Mac: every action is a request to that computer, as t3code's clients drive
/// the agents its server runs.
struct NookRemoteSessionPanel: View {
    let id: String
    @ObservedObject private var links = NookMachineLinks.shared
    @ObservedObject private var timelines = NookRemoteTimelines.shared
    @State private var draft = ""
    @State private var sending = false
    /// Per question of the open item, the options picked.
    @State private var picks: [String: Set<String>] = [:]

    private var parts: (machine: String, session: String)? { NookRemoteSessionID.parse(id) }

    private var session: NookRemoteSession? {
        guard let parts else { return nil }
        let names = Dictionary(NookMachines.load().map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return NookRemoteSession.all(states: links.states, names: names).first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let session {
                header(session)
                NookDivider()
                conversation(session)
                if let item = session.pending { pendingCard(item, session: session) }
                composer(session)
            } else {
                gone
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if let parts { links.watch(parts.machine, session: parts.session) } }
        .onDisappear { if let parts { links.unwatch(parts.machine, session: parts.session) } }
    }

    // MARK: Parts

    private func header(_ session: NookRemoteSession) -> some View {
        HStack(spacing: NookTheme.Spacing.md) {
            AgentLogo(agent: session.digest.agent, size: 18)
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                Text(session.title)
                    .font(NookTheme.TextStyle.strong)
                    .foregroundStyle(NookTheme.textStrong)
                    .lineLimit(1)
                Text(tr("nookRemote.runsOn", session.machineName, session.folderName))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: NookTheme.Spacing.md)
            if session.status == .working {
                SmallGhostButton(title: tr("nookRemote.stop")) {
                    perform { await links.stop(session.machineID, session: session.digest.id, turn: session.digest.turn) }
                }
            }
        }
        .padding(.horizontal, NookTheme.Spacing.xl)
        .padding(.vertical, NookTheme.Spacing.lg)
    }

    private func conversation(_ session: NookRemoteSession) -> some View {
        let entries = timelines.entries[id] ?? []
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: NookTheme.Spacing.lg) {
                    if entries.isEmpty {
                        Text(session.digest.excerpt.isEmpty ? tr("nookRemote.loading") : session.digest.excerpt)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.textSecondary)
                    }
                    ForEach(entries) { entry in
                        row(entry, agent: session.digest.agent).id(entry.id)
                    }
                    if session.status == .working {
                        TranscriptWorkLine(symbol: "ellipsis", label: tr("nookRemote.working"), live: true)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: PanelLayout.chatColumn, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, NookTheme.Spacing.xl)
                .padding(.vertical, NookTheme.Spacing.lg)
            }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: entries.last?.id) { _, _ in
                withNookAnimation(NookTheme.Motion.standard) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func row(_ entry: TimelineEntry, agent: String) -> some View {
        let date = Date(timeIntervalSince1970: entry.date)
        switch entry.kind {
        case .user:
            TranscriptUserMessage(text: entry.text, date: date)
        case .assistant:
            TranscriptReply(text: entry.text, date: date, author: agent, footer: false)
        case .tool:
            TranscriptWorkLine(symbol: "terminal", label: entry.text, detail: entry.detail, mono: entry.detail != nil, failed: entry.failed)
        case .change:
            TranscriptWorkLine(symbol: "pencil", label: entry.text, detail: entry.detail, failed: entry.failed)
        case .error:
            TranscriptWorkLine(symbol: "exclamationmark.triangle", label: entry.text, detail: entry.detail, failed: true)
        case .notice:
            TranscriptWorkLine(symbol: "info.circle", label: entry.text, detail: entry.detail)
        }
    }

    /// What the session waits for: an approval (allow, always, deny) or questions (pick options, then send).
    private func pendingCard(_ item: SessionDigest.Item, session: NookRemoteSession) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            Text(item.title)
                .font(NookTheme.TextStyle.strong)
                .foregroundStyle(NookTheme.textStrong)
            if !item.detail.isEmpty {
                Text(item.detail)
                    .font(NookTheme.TextStyle.code)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(8)
                    .textSelection(.enabled)
            }
            switch item.kind {
            case .approval:
                HStack(spacing: NookTheme.Spacing.sm) {
                    if item.canAllow {
                        SmallPrimaryButton(title: tr("nookRemote.allow")) { decide(item, session: session, allow: true) }
                        if item.canAlways == true {
                            SmallGhostButton(title: tr("nookRemote.allowAlways")) { decide(item, session: session, allow: true, always: true) }
                        }
                    }
                    SmallGhostButton(title: tr("nookRemote.deny")) { decide(item, session: session, allow: false) }
                }
            case .question:
                ForEach(item.questions ?? []) { question in
                    VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                        Text(question.question)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.textStrong)
                        FlowOptions(options: question.options, picked: picks[question.id] ?? []) { option in
                            var set = question.multiSelect ? (picks[question.id] ?? []) : []
                            if set.contains(option) { set.remove(option) } else { set.insert(option) }
                            picks[question.id] = set
                        }
                    }
                }
                SmallPrimaryButton(title: tr("nookRemote.answer")) { answer(item, session: session) }
                    .disabled((item.questions ?? []).contains { (picks[$0.id] ?? []).isEmpty })
            }
        }
        .padding(NookTheme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(NookTheme.smoke, radius: NookTheme.Radius.card)
        .padding(.horizontal, NookTheme.Spacing.xl)
        .padding(.bottom, NookTheme.Spacing.md)
        .disabled(sending)
    }

    private func composer(_ session: NookRemoteSession) -> some View {
        HStack(alignment: .bottom, spacing: NookTheme.Spacing.sm) {
            TextField(tr("nookRemote.placeholder", session.machineName), text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(NookTheme.TextStyle.body)
                .lineLimit(1...8)
                .onSubmit { send(session) }
            SmallPrimaryButton(title: tr("nookRemote.send")) { send(session) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending
                          || session.digest.canSend == false)
        }
        .padding(NookTheme.Spacing.md)
        .roundedBackground(NookTheme.composer, radius: NookTheme.Radius.panel)
        .roundedStrokeBorder(NookTheme.fieldStroke, radius: NookTheme.Radius.panel)
        .frame(maxWidth: PanelLayout.chatColumn)
        .padding(.horizontal, NookTheme.Spacing.xl)
        .padding(.bottom, NookTheme.Spacing.lg)
    }

    private var gone: some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            Text(tr("nookRemote.gone.title"))
                .font(NookTheme.TextStyle.strong)
                .foregroundStyle(NookTheme.textStrong)
            Text(tr("nookRemote.gone.detail"))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(NookTheme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    private func send(_ session: NookRemoteSession) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        draft = ""
        perform(restoring: text) { await links.send(session.machineID, session: session.digest.id, text: text) }
    }

    private func decide(_ item: SessionDigest.Item, session: NookRemoteSession, allow: Bool, always: Bool = false) {
        perform { await links.decide(session.machineID, session: session.digest.id, item: item.id, allow: allow, always: always) }
    }

    private func answer(_ item: SessionDigest.Item, session: NookRemoteSession) {
        let answers = picks.mapValues { Array($0) }
        picks = [:]
        perform { await links.answer(session.machineID, session: session.digest.id, item: item.id, answers: answers) }
    }

    /// Runs one request to that computer; a failure says so in a toast (and puts an unsent message back).
    private func perform(restoring text: String? = nil, _ request: @escaping @MainActor () async -> CompanionResponse?) {
        sending = true
        Task { @MainActor in
            let response = await request()
            sending = false
            guard response?.ok != true else { return }
            if let text, draft.isEmpty { draft = text }
            ToastCenter.shared.error(tr("nookRemote.failed"), detail: response?.message ?? tr("nookRemote.notConnected"))
        }
    }
}

/// The options of a question as chips that wrap, the picked ones filled.
private struct FlowOptions: View {
    let options: [String]
    let picked: Set<String>
    let toggle: (String) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: NookTheme.Spacing.sm) { chips }
            VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) { chips }
        }
    }

    private var chips: some View {
        ForEach(options, id: \.self) { option in
            NookFilterChip(title: option, selected: picked.contains(option)) { toggle(option) }
        }
    }
}
