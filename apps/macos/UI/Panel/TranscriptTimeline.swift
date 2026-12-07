import SwiftUI
import AppKit

/// The whole conversation of a session from the agent's own transcript, laid out as a thread (see
/// TranscriptPresentation): your messages in a bubble on the right, the agent's answers as text on the left, its work as
/// quiet one-line rows in between, and a finished turn folded into "Worked for 1m 3s". While the agent works the
/// transcript is read again every couple of seconds; an earlier session is read once.
struct TranscriptConversation: View {
    let path: String
    let author: String
    let accent: Color
    /// The agent is working: keep reading and show that it is busy.
    var working = false
    /// When the agent started compacting the conversation, as its hooks said (a session in a terminal); nil when it does
    /// not. The live line says so until the compacted notice is in the transcript, also between turns.
    var compactingSince: Date? = nil
    /// Shown when the transcript gives nothing once it was read, or when there is none to read.
    var fallback: [AgentChatMessage] = []
    var onReply: ((String) -> Void)? = nil
    var footer: String? = nil
    /// The composer (and what sits on it) under the conversation, which scrolls on behind it.
    var bottomBar: AnyView? = nil
    /// Reads the conversation from somewhere else than a transcript file (a session in the cloud); nil when it could not.
    var load: (@Sendable () -> [AgentChatMessage]?)? = nil
    /// How often the conversation is read again while the agent works.
    var interval: UInt64 = 2_000_000_000
    @State private var messages: [AgentChatMessage] = []
    @State private var loaded = false
    /// The transcript `messages` belong to.
    @State private var readPath: String?
    /// The session's folder on this Mac, for the files the agent wrote; nil when they are not here (a cloud session).
    var directory: String? = nil
    /// The agent waits on you (its hooks said so): for an approval or for your answer. Nil follows `working`.
    var waitingOn: AgentAnnouncementSnapshot.Status? = nil
    /// Folds, groups and thoughts you opened.
    @State private var open: Set<String> = []
    @Environment(\.sessionSide) private var sideLink
    /// Follows the end while the agent writes, until you scroll away; then a pill brings you back.
    @State private var scroll = ScrollModel()
    @State private var atEnd = true
    /// The conversation is taller than the view: only then the rail with your messages shows.
    @State private var overflows = false
    /// Read only by the handlers: as state, each start and stop of a scroll drew every row of the conversation again.
    @State private var scrollPhase = Unobserved(ScrollPhase.idle)
    /// Where the drawn rows stand, for the new turn held near the top (`TurnPinRoom`); nothing draws from it.
    @State private var drawnRows = DrawnRows()
    /// Which rows are drawn: the last ones, more as you scroll up (`ConversationRows`).
    @State private var rowWindow = RowWindow()
    /// Holds the row you read in place while you read back and what is above it changes height (`TimelineReadingAnchor`).
    @State private var reading = TimelineReadingAnchor()
    /// The step that just ended, held on the live line a moment and kept out of the rows meanwhile.
    @State private var endedHold = EndedStepHold<String>()
    /// The agent that just finished, as two steps: the fold, then the end's finished look in a glide (`FinishGlide`).
    @State private var finishGlide = FinishGlide()
    @State private var finishGlided = 0
    @State private var glidingEnd = false
    /// Where the view stood when it last reported; not state any view draws from.
    @State private var lastFrame = Unobserved<ScrollFrame?>(nil)
    /// The room under a new turn held near the top while its reply grows (`TurnPinRoom`).
    @State private var pinRoom = TurnPinRoom()
    /// Where you left this conversation last time (TimelineVisitStore), read as it opens.
    @State private var visit: TimelineVisit?
    /// The row the "New since your last visit" line sits above; decided once the conversation has loaded.
    @State private var newSince: String?
    /// The transcript was read fresh for this view (not only taken from the cache): what is new since shows then.
    @State private var freshRead = false
    /// A search hit opened the conversation on words (`PanelViewModel.sessionFind`) before it was read: once it is, the view
    /// goes to their match instead of staying at the end.
    @State private var findsOnRead = false
    @State private var derived = TranscriptDerived()
    /// "Find in conversation" (⌘F): the bar is open, what it looks for, its matches and the one chosen.
    @State private var finding = false
    @State private var findQuery = ""
    @State private var found = TranscriptSearch.Result.idle
    @State private var findIndex: Int?

    /// The chosen match while the find bar is open.
    private var foundMatch: TranscriptSearch.Match? {
        guard finding, let findIndex, found.matches.indices.contains(findIndex) else { return nil }
        return found.matches[findIndex]
    }
    /// The first turn drawn (`HistoryWindow`): a long conversation opens with its latest turns, "Show earlier messages"
    /// and a mark on the rail widen it. Nil until the conversation has landed.
    @State private var historyStart: Int?

    /// The conversation as read from the transcript; before this view's first read, as it was read last time, so a
    /// conversation you switch back to shows from the first frame instead of after the read is under way.
    private var transcriptMessages: [AgentChatMessage] {
        messages.isEmpty && readPath != path ? TranscriptCache.messages(path) ?? [] : messages
    }

    /// There is no transcript to wait for, or this view's read of it is done.
    private var readFinished: Bool {
        (path.isEmpty && load == nil) || (loaded && readPath == path)
    }

    private var shown: [AgentChatMessage] {
        TranscriptPresentation.shown(read: transcriptMessages, fallback: fallback, readFinished: readFinished)
    }

    /// The agent compacts the conversation now: its hooks said it started, and the transcript has no compacted notice
    /// for it yet (`HookCompaction`).
    private var compacting: Bool {
        compactingSince.map { !HookCompaction.finished(shown, since: $0) } ?? false
    }

    /// How long the compaction runs, for its live line. Its hooks give no end to learn from, so there is no estimate.
    private var compactionProgress: WorkProgress? {
        compacting ? compactingSince.map { WorkProgress(reported: nil, started: $0, expected: nil) } : nil
    }

    /// What a screen reader is told about the conversation (`AgentAnnouncer`); only built while one listens.
    private var announcement: AgentAnnouncementSnapshot {
        guard AgentAnnouncer.listening else { return .idle }
        let messages = shown
        let status = waitingOn ?? (working || compacting ? .working : .idle)
        let step = status == .working
            ? AgentAnnouncer.spokenStep(compacting ? .compacting : TranscriptPresentation.activity(messages)) : nil
        return AgentAnnouncements.snapshot(messages, status: status, step: step)
    }

    /// The session's key in TimelineVisitStore: its transcript; nil for a conversation read from elsewhere.
    private var visitKey: String? { path.isEmpty ? nil : "transcript:" + path }

    private var visitRows: [TimelineLanding.Row] {
        derived.rows.map { ($0.id, $0.visitDate) }
    }

    /// What lets go of the held height of the last rows (`HeldHeight`): a new turn, a block opened or closed, earlier
    /// turns drawn above.
    static func holdKey(turns: Int, open: Set<String>, start: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(turns)
        hasher.combine(open)
        hasher.combine(start)
        return hasher.finalize()
    }

    var body: some View {
        // Only a conversation read from the transcript is kept for the next visit, not the fallback shown before it.
        let ended = working && !compacting ? TranscriptPresentation.endedStep(shown) : nil
        // Just finished: for one frame the end still looks as it did while working (`FinishGlide`).
        let settling = finishGlided >= 0 && finishGlide.settling(path, active: working, following: scroll.shouldFollowEnd,
                                                                 glided: $finishGlided, gliding: $glidingEnd)
        let _ = derived.update(shown, working: working || settling, held: endedHold.held(ended), directory: directory,
                               path: transcriptMessages.isEmpty ? "" : path)
        let allRows = derived.rows
        // Only the latest turns of a long conversation are drawn, from the turn the window starts at.
        let perTurn = TranscriptPresentation.rowsPerTurn(allRows)
        let start = HistoryWindow.clamped(historyStart ?? HistoryWindow.initialStart(rowsPerTurn: perTurn), turnCount: perTurn.count)
        let firstRow = min(allRows.count, HistoryWindow.firstRow(rowsPerTurn: perTurn, start: start))
        let rows = firstRow > 0 ? Array(allRows[firstRow...]) : allRows
        let outputs = derived.outputs
        let turns = derived.turns
        // Drawn in full, the last rows and more as you scroll up (`ConversationRows`).
        let drawnFrom = rowWindow.start(rows.map { AnyHashable($0.id) },
                                        minimum: HistoryWindow.eagerRows(rowsPerTurn: perTurn, start: start), key: path)
        let beforeNew = newSince.flatMap { id in rows.firstIndex { $0.id == id } }.flatMap { $0 > 0 ? rows[$0 - 1].id : nil }
        HStack(alignment: .top, spacing: 0) {
            ScrollViewReader { proxy in
                // No scroll bar, not even when the system shows them always: the rail beside it marks your messages and scrolls.
                ScrollView {
                    // Every row drawn in full, only the last ones of a long conversation until you scroll up
                    // (`ConversationRows`).
                    VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                        if shown.isEmpty {
                            if readFinished {
                                Text(tr("agents.noMessagesInTranscript"))
                                    .font(NookTheme.TextStyle.body)
                                    .foregroundStyle(NookTheme.textTertiary)
                            } else {
                                // Most transcripts are read in a moment: nothing shows unless it takes longer.
                                PatientSpinner().frame(height: 160)
                            }
                        }
                        // Once every row of the window is drawn: before that, scrolling up draws them (`RowWindow`).
                        if firstRow > 0, drawnFrom == 0 {
                            TimelineEarlierRow {
                                // What you looked at stays where it is: the earlier turns go above it.
                                let anchor = rows.first?.id
                                scroll.userScrolled()
                                historyStart = HistoryWindow.earlier(from: start)
                                if let anchor { DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) } }
                            }
                        }
                        // While the agent works, its last rows never get shorter: what folds away into "Ran 3 commands"
                        // leaves room instead of bouncing the conversation down, also once you scroll up (`AgentRunPanel`).
                        ConversationRows(items: rows, from: drawnFrom,
                                         holdsHeight: (working || settling) && !finding && waitingOn == nil,
                                         holdKey: Self.holdKey(turns: perTurn.count, open: open, start: start),
                                         glidesGrowth: (working || settling && !glidingEnd) && scroll.shouldFollowEnd && !finding,
                                         working: working) { row in
                            if row.id == newSince {
                                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                                    TimelineNewDivider()
                                    self.row(row)
                                }
                                .countsAsDrawnRow(drawnRows, id: row.id, reading: reading)
                                .id(row.id)
                            } else {
                                // The "new since" line is a hairline of its own: a fold right above it gives up its own.
                                self.row(row, ruled: row.id != beforeNew)
                                    .countsAsDrawnRow(drawnRows, id: row.id, reading: reading).id(row.id)
                            }
                        }
                        // A compaction between turns (your /compact while the agent waits): the line under the last turn.
                        if compacting && !working {
                            TranscriptLiveLine(activity: .compacting, progress: compactionProgress).id("compacting")
                        }
                        if let footer {
                            Text(footer)
                                .font(NookTheme.TextStyle.detail)
                                .foregroundStyle(NookTheme.textTertiary)
                                .padding(.top, NookTheme.Spacing.xs)
                        }
                        // Room under a new turn held near the top while its reply grows (`TurnPinRoom`).
                        TurnPinRoomSpacer(pin: pinRoom)
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .scrollTargetLayout()
                    // The conversation's own space, where its rows report where they stand (`countsAsDrawnRow`).
                    .coordinateSpace(name: TimelineSpace.name)
                    .readingStackTop(reading)
                    .readingScroller(reading, followsEnd: { scroll.shouldFollowEnd && !finding && !glidingEnd && !pinRoom.holds && scrollPhase.value != .animating }) { deltaY in
                        if scroll.releases(wheel: deltaY) {
                            scroll.userScrolled()
                        } else if scroll.returns(wheel: deltaY) {
                            scroll.userScrolledDown()
                        }
                    }
                    .chatColumn()
                    .padding(.vertical, NookTheme.Spacing.xs)
                    .coordinateSpace(name: TimelineSpace.content)
                }
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // Open at the newest message; the transcript loads after the view appears, so also follow it once it arrives.
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
                // Only while following does growth keep the end in place: reading higher up, a working agent's new
                // output below leaves the text you read where it is instead of pushing it up.
                // Not while a new turn is held near the top: its room shrinks as its reply grows, and the view stays put.
                .defaultScrollAnchor(scroll.shouldFollowEnd && !glidingEnd && !pinRoom.holds ? .bottom : nil, for: .sizeChanges)
                // An agent that just finished: from where the view stands to its new end, in one glide (`FinishGlide`).
                .glidesToEnd(after: finishGlided, gliding: $glidingEnd, proxy: proxy)
                .scrollIndicators(.never)
                .onScrollGeometryChange(for: ScrollFrame.self) { geometry in
                    ScrollFrame(geometry)
                } action: { old, frame in
                    lastFrame.value = frame
                    pinRoom.viewed(container: frame.container)
                    // The agent just finished: its fold is laid out, the finished look may come (`FinishGlide`).
                    finishGlide.laidOut()
                    // Reading back: what you read stays put while the rows above it change height.
                    reading.moved(offset: frame.offset, container: frame.container, insetTop: frame.insetTop,
                                  holding: !scroll.shouldFollowEnd && !finding && scrollPhase.value != .animating)
                    keepEnd(old, frame, proxy)
                    // Near the top of the drawn rows: a page more above, what you read staying put (`RowWindow`).
                    rowWindow.scrolled(frame)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    // Within the toolbar and composer around the view: forgetting the toolbar left the pill up at the end.
                    ScrollFrame(geometry).nearEnd
                } action: { _, nowAtEnd in
                    atEnd = nowAtEnd
                    // Back at the end follows again when you scrolled down to it, not when it came into view by itself
                    // (`ScrollModel.endInView`).
                    scroll.endInView(nowAtEnd)
                }
                .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height > $0.containerSize.height + 1 } action: { _, now in
                    overflows = now
                }
                .overlay(alignment: .leading) {
                    if overflows, !finding, !derived.marks.isEmpty {
                        TranscriptPromptRail(marks: derived.marks) { mark in
                            scroll.userScrolled()
                            let drawing = rowWindow.reveal(mark.row)
                            // A message the window leaves out widens it first.
                            let turn = TranscriptPresentation.turn(ofRow: mark.row, in: derived.rows)
                            let widens = turn.map { $0 < start } ?? false
                            if widens, let turn { historyStart = HistoryWindow.revealing(turn, from: start) }
                            // Drawn in the next pass: the scroll waits for it.
                            if widens || drawing {
                                DispatchQueue.main.async { withAnimation(NookTheme.scroll) { proxy.scrollTo(mark.row, anchor: .top) } }
                            } else {
                                withAnimation(NookTheme.scroll) { proxy.scrollTo(mark.row, anchor: .top) }
                            }
                        }
                        .padding(.vertical, NookTheme.Spacing.md)
                        .transition(.opacity)
                    }
                }
                // Only a step of yours up stops following (`readingScroller`), never where the view stands (`AgentRunPanel`).
                .onScrollPhaseChange { _, phase in scrollPhase.value = phase }
                // The conversation scrolls on behind the composer; the pill back to the end rides on top of it.
                .composerInset(spacing: bottomBar == nil ? 0 : NookTheme.Spacing.xxxl) {
                    VStack(spacing: NookTheme.Spacing.lg) {
                        // The agent's task list, as above a session Nook runs itself: the phase it works on now.
                        if bottomBar != nil, let tasks = derived.tasks,
                           working || !RunTasks.isFinished(tasks), TaskChecklist.showsAboveComposer(tasks) {
                            AgentActivityDock(tasks: tasks, working: working).chatColumn()
                        }
                        (bottomBar ?? AnyView(Color.clear.frame(height: 0)))
                    }
                    .toEndPill(scroll.showsToEndPill(atEnd: atEnd) && !shown.isEmpty && !finding) {
                        scroll.jumpedToEnd()
                        withAnimation(NookTheme.scroll) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                // Only while you are at the end: reading higher up, new messages do not pull you down.
                // Not while it glides to its end (`glidesToEnd`): this took it there at once.
                .onChange(of: shown) { _, _ in
                    if scroll.shouldFollowEnd, !glidingEnd { scrollToEnd(proxy) }
                }
                // A new turn while you follow: up near the top in one glide, its reply growing under it (`TurnPinRoom`).
                .onChange(of: allRows.last(where: Self.isPrompt)?.id) { _, id in
                    guard let id, AnyHashable(id) != pinRoom.pinned else { return }
                    pinRoom.track(id)
                    guard scroll.pinsNewTurn(sentByYou: false) else { return }
                    pinRoom.pin(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        guard scroll.isPinned, pinRoom.pinned == AnyHashable(id) else { return }
                        withAnimation(NookTheme.scroll) { proxy.scrollTo(id, anchor: .top) }
                    }
                }
                // The reply filled the view and the agent works with tools: on to the end, and following from there.
                .onChange(of: PinRelease(holds: pinRoom.holds, work: workUnderPin(allRows))) { _, now in
                    guard scroll.releasesPin(room: now.holds ? 1 : 0, workStarted: now.work) else { return }
                    scroll.jumpedToEnd()
                    pinRoom.drop()
                    // Down to the end in one glide (`glidesToEnd`), holding no end meanwhile: what the reply wrote past its
                    // room came in at once as the view took its end again.
                    glidingEnd = true
                    finishGlided += 1
                }
                .onChange(of: path) { _, _ in pinRoom.reset() }
                // Always the end once it has loaded, with what is new since your last visit under its line.
                .onChange(of: freshRead) { _, read in
                    guard read else { return }
                    land(proxy)
                    guard findsOnRead else { return }
                    findsOnRead = false
                    revealFound(proxy)
                }
                .onAppear {
                    drawnRows.pin = pinRoom
                    rowWindow.reading = reading
                    visit = visitKey.flatMap { TimelineVisitStore.shared.visit(for: $0) }
                    if let visit { open = visit.open }
                    scrollToEnd(proxy)
                    DispatchQueue.main.async { scrollToEnd(proxy) }
                }
                .onDisappear { rememberVisit() }
                .overlay(alignment: .top) {
                    if finding {
                        TimelineFindBar(query: $findQuery, state: found.state, count: found.matches.count, current: findIndex,
                                        previous: { stepFind(proxy, forward: false) },
                                        next: { stepFind(proxy, forward: true) },
                                        close: closeFind)
                            .padding(.horizontal, NookTheme.Spacing.xs)
                            .padding(.top, NookTheme.Spacing.xs)
                    }
                }
                .keyCommand("chat.find") { openFind() }
                // Opened from a search hit: find what it matched, as in a session Nook runs, whichever agent wrote it.
                .onReceive(AppModel.shared.viewModel.$sessionFind) { wanted in
                    guard let wanted, !wanted.isEmpty else { return }
                    AppModel.shared.viewModel.sessionFind = nil
                    openFind()
                    findQuery = wanted
                    if freshRead { revealFound(proxy) } else { findsOnRead = true }
                }
                .onChange(of: findQuery) { _, query in
                    found = TranscriptSearch.search(allRows, query: query)
                    findIndex = found.next(after: nil)
                    if let findIndex { reveal(findIndex, proxy) }
                }
                // A working agent writes on: its new words count too, and the chosen match stays where it was.
                // Over every row, also the turns the window leaves out: a match there widens it.
                .onChange(of: allRows) { _, rows in
                    guard finding, !findQuery.isEmpty else { return }
                    let chosen = foundMatch?.rowID
                    found = TranscriptSearch.search(rows, query: findQuery)
                    findIndex = chosen.flatMap { id in found.matches.firstIndex { $0.rowID == id } } ?? found.next(after: nil)
                }
            }
        }
        // Exactly the width it is given, however wide a row inside wants to be: measuring a row that runs past the window
        // would hand the panels more room than there is and push everything off both sides.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        // A file the agent links to (`src/app.swift:12`) opens in your editor at that line.
        .environment(\.fileLinkBase, directory)
        // What the agent produced goes to the outputs tab and diff panel of the side panel around the conversation (`SessionWorkbench`).
        .preference(key: SessionOutputsReport.self, value: SessionOutputsReport(outputs: outputs, turns: turns, pullRequest: derived.pullRequest))
        // VoiceOver hears the step, the finished replies and what waits on you, as for a session Nook runs.
        .announcesAgentProgress(key: "transcript:" + path, author: author, snapshot: announcement)
        // The step that just ended goes back into the rows once its moment on the live line is over.
        .task(id: ended) {
            guard let ended else { return }
            try? await Task.sleep(for: .seconds(AgentActivity.stepDwell))
            guard !Task.isCancelled else { return }
            endedHold.release(ended)
        }
        // A compaction between turns is followed too, until its notice is in the transcript.
        .task(id: path + (working || compactingSince != nil ? "#working" : "")) {
            // Another session in the same place: its conversation as read last time shows at once (never the previous
            // session's), and the read below brings it up to date.
            if readPath != path {
                readPath = path
                historyStart = nil
                messages = TranscriptCache.messages(path) ?? []
                loaded = !messages.isEmpty
            }
            while !Task.isCancelled {
                let path = self.path
                // The first read is what you wait for; later ones follow a working agent in the background.
                let priority: TaskPriority = loaded ? .utility : .userInitiated
                if let load = self.load {
                    // Without an answer the conversation already shown stays.
                    if let fresh = await Task.detached(priority: priority, operation: { load() }).value, fresh != messages { messages = fresh }
                } else if !path.isEmpty {
                    let fresh = await Task.detached(priority: priority) { AgentTranscript.recent(path: path) }.value
                    if fresh != messages { messages = fresh }
                }
                guard !Task.isCancelled, readPath == path else { break }
                TranscriptCache.store(messages, path)
                loaded = true
                freshRead = true
                // An earlier session does not change any more: read once.
                guard working || compacting else { break }
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    // MARK: Rows

    /// One row, drawn again only when what it shows changed: the conversation's body runs on every read of a working
    /// agent and on every keystroke in the composer under it, and most rows stay the same.
    private func row(_ row: TranscriptRow, ruled: Bool = true) -> some View {
        TranscriptRowView(row: row, answers: row.id == derived.answerable, cards: derived.rowCards[row.id] ?? [:],
                          sources: derived.rowSources[row.id] ?? [:],
                          checks: derived.foldChecks[row.id] ?? [],
                          open: open.isEmpty ? [] : open.intersection(derived.rowOpenKeys[row.id] ?? []), ruled: ruled, directory: directory,
                          side: sideLink, live: row.id == "live" ? shown : [], compactingSince: row.id == "live" && compacting ? compactingSince : nil,
                          // Only the row with the match, or the fold around it, draws again as the choice moves.
                          found: foundMatch.flatMap { $0.rowID == row.id || $0.containers.contains(row.id) ? $0.rowID : nil },
                          onReply: onReply,
                          toggle: { toggle($0) })
            .equatable()
    }

    // MARK: Find

    private func openFind() {
        finding = true
        scroll.findStarted()
    }

    private func closeFind() {
        finding = false
        findQuery = ""
        found = .idle
        findIndex = nil
        scroll.findEnded()
    }

    private func stepFind(_ proxy: ScrollViewProxy, forward: Bool) {
        guard let target = forward ? found.next(after: findIndex) : found.previous(before: findIndex) else { return }
        findIndex = target
        reveal(target, proxy)
    }

    /// Opens the folds around the match, then scrolls to it.
    /// The chosen match once the conversation settled where it opens (`land`), which would take the view back to its end.
    private func revealFound(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if let findIndex { reveal(findIndex, proxy) }
        }
    }

    private func reveal(_ index: Int, _ proxy: ScrollViewProxy) {
        guard found.matches.indices.contains(index) else { return }
        let match = found.matches[index]
        scroll.userScrolled()
        // Drawn down from its top-level row (`RowWindow`).
        rowWindow.reveal(match.containers.first ?? match.rowID)
        // A match in a turn the window leaves out widens it first (its top-level row: the outermost fold, or itself).
        let perTurn = TranscriptPresentation.rowsPerTurn(derived.rows)
        let start = HistoryWindow.clamped(historyStart ?? HistoryWindow.initialStart(rowsPerTurn: perTurn), turnCount: perTurn.count)
        if let turn = TranscriptPresentation.turn(ofRow: match.containers.first ?? match.rowID, in: derived.rows), turn < start {
            historyStart = HistoryWindow.revealing(turn, from: start)
        }
        if !match.containers.allSatisfy(open.contains) {
            withAnimation(NookTheme.reveal) { open.formUnion(match.containers) }
        }
        DispatchQueue.main.async { withAnimation(NookTheme.scroll) { proxy.scrollTo(match.rowID, anchor: .center) } }
    }

    /// At once, as `AgentRunPanel.toggleBlock`: animated, every row of a long conversation moved for each frame of it.
    private func toggle(_ key: String) {
        if open.contains(key) { open.remove(key) } else { open.insert(key) }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        guard !shown.isEmpty || footer != nil else { return }
        proxy.scrollTo("bottom", anchor: .bottom)
    }

    /// Keeps the conversation at its end while it is there. The anchor for size changes alone let it slip up as it opens:
    /// the lazy rows below measure taller after the first scroll, and the composer under it grows (a card, a draft),
    /// which changes the inset rather than the content. Either happens at the end without you, so the conversation stays
    /// there; only a step of yours (`readingScroller`: the wheel, the trackpad, a scroll key) scrolls away.
    /// What decides whether a held new turn gives way to following (`ScrollModel.releasesPin`).
    private struct PinRelease: Equatable {
        let holds: Bool
        let work: Bool
    }

    private static func isPrompt(_ row: TranscriptRow) -> Bool {
        if case .user = row { return true }
        return false
    }

    /// The agent works with tools or thinks under the held message.
    private func workUnderPin(_ rows: [TranscriptRow]) -> Bool {
        guard let pinned = pinRoom.pinned, let at = rows.lastIndex(where: { AnyHashable($0.id) == pinned }) else { return false }
        return rows[(at + 1)...].contains { row in
            switch row {
            case .thinking, .step, .group, .fold, .continued, .superseded: return true
            case .live(let step, let thought): return step != nil || thought != nil
            case .user, .assistant, .notice, .working, .interrupted: return false
            }
        }
    }

    private func keepEnd(_ old: ScrollFrame, _ new: ScrollFrame, _ proxy: ScrollViewProxy) {
        // Back to the end while following: a size change off the end, or the scroll view putting back an old offset by
        // itself, also while a scroll of yours toward the end runs out (`ScrollModel.keepsEnd`). At once
        // (`TimelineReadingAnchor.jump`), so no frame shows the conversation off its end. Only while following: once
        // you scrolled (a wheel step stops following before the view moves by it), nothing pulls the view back.
        if !glidingEnd, !pinRoom.holds, scroll.keepsEnd(movedFrom: old, to: new, animating: scrollPhase.value == .animating) {
            if reading.jump(to: new.maxOffset) { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    /// Once the conversation has loaded: its very end, with what came in since your last visit under its line. Scrolls
    /// again while the layout settles: the lazy rows only learn their real height once laid out, so a single scroll from
    /// far up lands short of the end. Stops when you scroll away in the meantime.
    private func land(_ proxy: ScrollViewProxy) {
        // The window opens on the latest turns and stays there as new ones come in.
        if historyStart == nil {
            let perTurn = TranscriptPresentation.rowsPerTurn(derived.rows)
            if !perTurn.isEmpty { historyStart = HistoryWindow.initialStart(rowsPerTurn: perTurn) }
        }
        newSince = visit.flatMap { TimelineLanding.firstNew(visitRows, since: $0.lastViewedAt) }
        scroll.jumpedToEnd()
        // Each frame until it stays there (`EndSettle`).
        EndSettle.run(following: { scroll.shouldFollowEnd && !glidingEnd }, frame: { lastFrame.value }) { scrollToEnd(proxy) }
    }

    /// What you opened and when you left the conversation.
    private func rememberVisit() {
        guard let visitKey, loaded else { return }
        TimelineVisitStore.shared.remember(sessionID: visitKey, visit: TimelineVisit(open: open, lastViewedAt: Date()))
    }
}

/// One row of `TranscriptConversation`, keyed on what it shows: its row, whether its answer can be answered, the cards
/// and checks under it, what is open, and the file the side panel shows. The closures are compared by presence only.
private struct TranscriptRowView: View, Equatable {
    let row: TranscriptRow
    /// The last answer, whose options can be tapped to reply.
    let answers: Bool
    /// The changed-files cards under the answers in this row, by answer id.
    let cards: [String: TurnDiff]
    /// The web pages each turn looked at, under the answers in this row, by answer id.
    let sources: [String: [WebSource]]
    /// The tests and builds a fold holds.
    let checks: [VerificationCheck]
    let open: Set<String>
    let ruled: Bool
    let directory: String?
    let side: SessionSideLink
    /// The whole conversation, for the live line only (what the agent does now and its task list); empty for other rows.
    let live: [AgentChatMessage]
    /// Since when the live line's agent compacts the conversation (`HookCompaction`); nil for other rows.
    let compactingSince: Date?
    private var compacting: Bool { compactingSince != nil }
    /// The row of the find bar's chosen match, lit up (it can sit inside a fold this row holds).
    let found: String?
    let onReply: ((String) -> Void)?
    let toggle: (String) -> Void

    static func == (lhs: TranscriptRowView, rhs: TranscriptRowView) -> Bool {
        lhs.row == rhs.row && lhs.answers == rhs.answers && lhs.ruled == rhs.ruled && lhs.directory == rhs.directory
            && lhs.side.shownFile == rhs.side.shownFile && (lhs.onReply == nil) == (rhs.onReply == nil)
            && lhs.open == rhs.open && lhs.cards == rhs.cards && lhs.sources == rhs.sources && lhs.checks == rhs.checks && lhs.live == rhs.live
            && lhs.found == rhs.found && lhs.compactingSince == rhs.compactingSince
    }

    var body: some View {
        if case .superseded(let id, let inner) = row {
            let key = "superseded:" + id
            TranscriptSupersededFold(open: open.contains(key), toggle: { toggle(key) }) {
                ForEach(inner) { flatRow($0, answers: false).id($0.id) }
            }
        } else if case let (key, text, inner)? = Self.fold(row) {
            TranscriptFold(text: text, open: open.contains(key), checks: checks, ruled: ruled, toggle: { toggle(key) }) {
                ForEach(inner) { flatRow($0, answers: false).id($0.id) }
            }
        } else {
            flatRow(row, answers: answers)
        }
    }

    /// A fold's key, its line ("Worked for 1m 3s", "Continued for 20s") and the rows it holds; nil for any other row.
    private static func fold(_ row: TranscriptRow) -> (key: String, text: String, rows: [TranscriptRow])? {
        switch row {
        case .fold(let id, let seconds, let inner):
            return ("fold:" + id, seconds.map { tr("ws.fold.worked", AgentPathFormat.duration($0)) } ?? tr("agents.timeline.worked"), inner)
        case .continued(let id, let seconds, let inner):
            return ("continued:" + id,
                    seconds.map { tr("agents.timeline.continuedFor", AgentPathFormat.duration($0)) } ?? tr("agents.timeline.continued"), inner)
        default:
            return nil
        }
    }

    /// Every row but a fold (a fold holds only these).
    @ViewBuilder
    private func flatRow(_ row: TranscriptRow, answers: Bool) -> some View {
        let lit = row.id == found
        flatRowContent(row, answers: answers)
            .padding(.horizontal, lit ? NookTheme.Spacing.xs : 0)
            .padding(.vertical, lit ? NookTheme.Spacing.xxs : 0)
            .roundedBackground(NookTheme.iris.opacity(lit ? 0.16 : 0), radius: NookTheme.Radius.control)
    }

    @ViewBuilder
    private func flatRowContent(_ row: TranscriptRow, answers: Bool) -> some View {
        switch row {
        case .user(let message):
            // Space above your message: each turn starts as its own block, as in the Nook chat.
            TranscriptUserMessage(text: message.text, date: message.date, steered: message.queued)
                .padding(.top, message.queued ? NookTheme.Spacing.xs : TranscriptStyle.turnGap - NookTheme.Spacing.sm)
                .padding(.bottom, NookTheme.Spacing.xxs)
        case .assistant(let message, let isFinal):
            // Only the final answer of a turn has the footer (copy and time).
            TranscriptReply(text: message.text, date: message.updated ?? message.date, footer: isFinal,
                            onChoose: answers ? onReply : nil) {
                // The web pages the turn looked at, right under its answer.
                if let sources = sources[message.id] { TurnWebSources(sources: sources).equatable() }
                // What the turn changed, under its answer: a click opens the diff beside the conversation.
                if let turn = cards[message.id] {
                    TurnChangesCard(turn: turn, directory: directory) { file in
                        side.openDiff(TurnDiffSelection(turn: turn.id, file: file))
                    }
                }
            }
            .padding(.bottom, isFinal ? 0 : NookTheme.Spacing.xxs)
        case .thinking(let message):
            thinking(message)
        case .step(let step) where directory != nil && SharedFiles.isShare(step):
            SharedFilesRow(input: AgentActivity.input(step.input) ?? [:], directory: directory ?? "", showFile: side.showFile,
                           shownFile: side.shownFile)
        case .step(let step):
            // A picture the step looked at shows under it.
            let images = ViewedImages.resolved(ViewedImages.paths(step), in: directory)
            if images.isEmpty {
                stepLine(step)
            } else {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    stepLine(step)
                    ViewedImagesRow(paths: images)
                }
            }
        case .group(let id, let steps, let thoughts):
            group(id: id, steps: steps, thoughts: thoughts)
        case .fold, .continued, .superseded:
            EmptyView()
        case .notice(let message):
            TranscriptNotice(message: message)
        case .working(let since):
            TranscriptWorkingLine(since: since)
        case .live(let step, let thought):
            // The agent's task list, live, then why it does what it does now (the thought right before it) and what it
            // does in words rather than a bare "Thinking…".
            // While it compacts (its hooks said so) the agent does nothing else.
            let activity: AgentActivity = compacting ? .compacting : step.map { AgentActivity.of($0) }
                ?? (thought == nil ? TranscriptPresentation.activity(live) : .thinking(""))
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                if let thought { thinking(thought) }
                TranscriptLiveLine(activity: activity, tasks: TranscriptPresentation.tasks(live), help: step.map(Self.label),
                                   progress: compactingSince.map { WorkProgress(reported: nil, started: $0, expected: nil) })
            }
        case .interrupted(_, let seconds):
            TranscriptWorkLine(symbol: "stop.circle",
                               label: seconds.map { tr("agents.transcript.stoppedAfter", AgentPathFormat.duration($0)) }
                                   ?? tr("agents.transcript.interrupted"))
                .padding(.bottom, NookTheme.Spacing.md)
        }
    }

    private func group(id: String, steps: [AgentToolStep], thoughts: [String: [AgentChatMessage]]) -> some View {
        let key = "group:" + id
        let tally = ToolTally(steps: steps)
        // The pictures its steps looked at stay in sight under the group, open or folded: one row for all of them.
        return TranscriptWorkGroup(tally: tally, open: open.contains(key), toggle: { toggle(key) },
                                   images: ViewedImages.resolved(steps.flatMap { ViewedImages.paths($0) }, in: directory)) {
            ForEach(steps) { step in
                ForEach(thoughts[step.id] ?? []) { thinking($0) }
                stepLine(step)
            }
        }
    }

    /// One step. A step that set the agent's task list (TodoWrite, update_plan) opens to that list; a step that read or
    /// wrote a file on this Mac opens that file in the side panel; a command or another tool opens to its whole command
    /// line and what it gave back.
    private func stepLine(_ step: AgentToolStep) -> some View {
        let key = "step:" + step.id
        let tasks = step.tasks.flatMap { $0.isEmpty ? nil : $0 }
        let file = tasks == nil ? directory.flatMap { folder in step.file.map { SessionOutputs.resolve($0, in: folder) } } : nil
        // A command or another tool opens to its whole command line and what it gave back, as a tool call in a session
        // Nook runs does.
        let command = tasks == nil && file == nil ? TranscriptPresentation.fullCommand(step) : nil
        let output = tasks == nil && file == nil ? step.output : nil
        let web: (() -> WebStep?)? = WebSources.isWeb(step.name)
            ? { WebSources.step(tool: step.name, input: AgentActivity.input(step.input) ?? [:], output: step.output) } : nil
        let opens = tasks != nil || command != nil || output != nil || (web != nil && step.input != nil)
        let text = TranscriptStepText.parts(step)
        return VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            TranscriptWorkLine(symbol: TranscriptSymbols.symbol(step.name), label: text.verb, detail: text.detail, mono: text.mono,
                               failed: step.state == .failed, checks: Verification.check(step).map { [$0] } ?? [],
                               open: opens ? open.contains(key) : nil, reveals: file.map { $0 == side.shownFile }, quietChevron: true) {
                if let file { side.showFile(file) } else { toggle(key) }
            }
            // Why it failed, right under it, then what it opens to.
            TranscriptStepDetail(error: step.state == .failed ? step.error : nil, open: open.contains(key), command: command,
                                 output: output, failed: step.state == .failed, tasks: tasks,
                                 commandSyntax: step.command != nil ? .shell : nil, web: web)
        }
    }

    /// The agent's reasoning on one line, the whole of it a click away.
    private func thinking(_ message: AgentChatMessage) -> some View {
        let key = "think:" + message.id
        return TranscriptThought(text: message.text, open: open.contains(key)) { toggle(key) }
    }

    /// "Ran  npm test": what the agent did, then what it did that to.
    private static func label(_ step: AgentToolStep) -> String {
        let text = TranscriptStepText.parts(step)
        return text.detail.isEmpty ? text.verb : text.verb + "  " + text.detail
    }
}

/// The rows, outputs and turn diffs of a conversation, worked out again only when its messages change. The view's body
/// runs far more often (a scroll starting and stopping, the side panel resizing, a fold opening), and each of these walks
/// the whole transcript. Comparing the same array again is cheap: Swift sees it is the same storage.
@MainActor
private final class TranscriptDerived {
    private var key: (messages: [AgentChatMessage], working: Bool, held: String?, directory: String?)?
    private(set) var rows: [TranscriptRow] = []
    private(set) var outputs: [SessionOutput] = []
    private(set) var turns: [TurnDiff] = []
    private(set) var marks: [PromptMark] = []
    /// The last pull request the conversation links (`gh pr create` printed it, or the agent wrote it).
    private(set) var pullRequest: URL?
    /// The agent's latest task list (`TranscriptPresentation.tasks`), for the strip above the composer.
    private(set) var tasks: [RunTaskStep]?
    /// The tests and builds each fold holds, by the fold's row id: reading every command again on each redraw of the
    /// timeline cost more than the rest of the row.
    private(set) var foldChecks: [String: [VerificationCheck]] = [:]
    /// The last answer while the agent waits: only it can still be answered by tapping one of its options.
    private(set) var answerable: String?
    /// The changed-files cards under the answers each row holds, by the row's id (a fold's by the fold's).
    private(set) var rowCards: [String: [String: TurnDiff]] = [:]
    /// The web pages each finished turn looked at, under its last answer, by the row's id and the answer's id.
    private(set) var rowSources: [String: [String: [WebSource]]] = [:]
    /// The keys of `open` each row reads (its fold, group, steps and thoughts), by the row's id, so opening one of them
    /// draws that row again and not every row.
    private(set) var rowOpenKeys: [String: Set<String>] = [:]

    /// The open-keys a row (and the rows a fold holds) reads, as `TranscriptRowView` makes them.
    private static func openKeys(_ row: TranscriptRow) -> [String] {
        switch row {
        case .thinking(let message): return ["think:" + message.id]
        case .step(let step): return ["step:" + step.id]
        case .group(let id, let steps, let thoughts):
            return ["group:" + id] + steps.map { "step:" + $0.id } + thoughts.values.flatMap { $0.map { "think:" + $0.id } }
        case .fold(let id, _, let inner): return ["fold:" + id] + inner.flatMap(openKeys)
        case .continued(let id, _, let inner): return ["continued:" + id] + inner.flatMap(openKeys)
        case .superseded(let id, let inner): return ["superseded:" + id] + inner.flatMap(openKeys)
        case .live(_, let thought): return thought.map { ["think:" + $0.id] } ?? []
        case .user, .assistant, .notice, .working, .interrupted: return []
        }
    }

    /// The last one per transcript: switching back to a conversation takes its rows as they were instead of laying the
    /// whole thread out again before the first frame.
    private static var byPath: [String: TranscriptDerived] = [:]
    private static var order: [String] = []
    private static let limit = 12

    func update(_ messages: [AgentChatMessage], working: Bool, held: String? = nil, directory: String?, path: String) {
        if key == nil, !path.isEmpty, let known = Self.byPath[path], let knownKey = known.key {
            key = knownKey
            rows = known.rows
            outputs = known.outputs
            turns = known.turns
            marks = known.marks
            pullRequest = known.pullRequest
            tasks = known.tasks
            foldChecks = known.foldChecks
            answerable = known.answerable
            rowCards = known.rowCards
            rowSources = known.rowSources
            rowOpenKeys = known.rowOpenKeys
        }
        if let key, key.working == working, key.held == held, key.directory == directory, key.messages == messages { return }
        defer { remember(path) }
        key = (messages, working, held, directory)
        rows = TranscriptPresentation.rows(messages, working: working, held: held)
        outputs = SessionOutputs.collect(messages, directory: directory ?? "").filter { directory != nil || !$0.isFile }
        turns = TurnDiff.collect(messages)
        marks = TranscriptPresentation.promptMarks(rows)
        pullRequest = RunPullRequestLinks.last(in: messages)
        tasks = TranscriptPresentation.tasks(messages)
        foldChecks = [:]
        for row in rows {
            switch row {
            case .fold(_, _, let inner), .continued(_, _, let inner), .superseded(_, let inner):
                foldChecks[row.id] = Verification.latest(TranscriptPresentation.steps(inner).compactMap(Verification.check))
            default: break
            }
        }
        rowOpenKeys = Dictionary(rows.map { ($0.id, Set(Self.openKeys($0))) }, uniquingKeysWith: { first, _ in first })
        answerable = working ? nil : messages.last(where: { $0.kind == .assistant })?.id
        // A turn still at work gets its card when it is done (a message you sent while it worked is part of that turn).
        let lastPrompt = messages.last(where: { $0.kind == .user && !$0.queued })?.id
        let cards = Dictionary(turns.filter { !(working && $0.id == lastPrompt) }.compactMap { turn in turn.answerID.map { ($0, turn) } },
                               uniquingKeysWith: { first, _ in first })
        rowCards = [:]
        rowSources = [:]
        let sources = Self.webSources(messages, working: working)
        for row in rows {
            let answers: [TranscriptRow]
            switch row {
            case .fold(_, _, let inner), .continued(_, _, let inner), .superseded(_, let inner): answers = inner
            default: answers = [row]
            }
            for case let .assistant(message, _) in answers {
                if let card = cards[message.id] { rowCards[row.id, default: [:]][message.id] = card }
                if let found = sources[message.id] { rowSources[row.id, default: [:]][message.id] = found }
            }
        }
    }

    /// The web pages of each turn (from your message to the next), under its last answer, by the answer's id; the turn
    /// at work gets them when it is done.
    private static func webSources(_ messages: [AgentChatMessage], working: Bool) -> [String: [WebSource]] {
        var result: [String: [WebSource]] = [:]
        var steps: [[WebSource]] = []
        var answer: AgentChatMessage?
        func close() {
            if let answer {
                let found = WebSources.turn(steps, answer: answer.text)
                if !found.isEmpty { result[answer.id] = found }
            }
            steps = []
            answer = nil
        }
        for message in messages {
            switch message.kind {
            case .user where !message.queued:
                close()
            case .tools:
                for step in message.steps where WebSources.isWeb(step.name) {
                    steps.append(WebSources.sources(tool: step.name, input: AgentActivity.input(step.input) ?? [:],
                                                    output: step.output))
                }
            case .assistant:
                answer = message
            default:
                break
            }
        }
        if !working { close() }
        return result
    }

    private func remember(_ path: String) {
        guard !path.isEmpty, !rows.isEmpty else { return }
        Self.byPath[path] = self
        Self.order.removeAll { $0 == path }
        Self.order.append(path)
        while Self.order.count > Self.limit { Self.byPath[Self.order.removeFirst()] = nil }
    }
}

/// Where a conversation is scrolled, for handlers that read it. Kept out of the view's own state: it changes on every
/// scroll, and no view draws from it.
@Observable
@MainActor
final class TimelineViewport {
    var frame = ScrollFrame()
}

/// Your messages as a ladder of short marks along the leading edge of the conversation: one per
/// message, in order and the same distance apart, however far apart the messages are. A click scrolls to the
/// message and hovering shows the prompt you wrote. There is no scroll bar: the conversation scrolls on its own. When
/// there are more messages than marks fit, the newest ones show. In a conversation too narrow for a margin beside its
/// column the marks would lie over the messages: there they show only while the pointer is on the leading edge.
struct TranscriptPromptRail: View {
    let marks: [PromptMark]
    /// The widest the conversation's column gets, to tell whether there is a margin beside it for the rail.
    var column: CGFloat = PanelLayout.chatColumn
    let onSelect: (PromptMark) -> Void
    @State private var hovered: String?
    /// The width of the conversation the rail lies over (the overlay is offered all of it).
    @State private var room: CGFloat = 0
    /// Whether the pointer is on the rail's strip.
    @State private var onRail = false

    private static let width: CGFloat = 20
    /// The height each mark takes, and so the distance between two marks, while they fit.
    private static let pitch: CGFloat = NookTheme.Spacing.md

    var body: some View {
        let inSight = onRail || room == 0
            || TranscriptPresentation.railAlwaysShown(room: room, column: column, rail: Self.width)
        // The full width only to measure it: clicks pass through to the conversation.
        Color.clear
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
            .overlay(alignment: .leading) {
                rail
                    .opacity(inSight ? 1 : 0)
                    // A hidden mark takes no pointer: the strip under the marks is what notices it coming.
                    .background(Color.clear.contentShape(Rectangle()))
                    .onHover { onRail = $0 }
                    .animation(NookTheme.hover, value: inSight)
            }
    }

    private var rail: some View {
        GeometryReader { geometry in
            let layout = TranscriptPresentation.railLayout(count: marks.count, height: geometry.size.height, pitch: Self.pitch)
            let shown = Array(marks.suffix(layout.fit))
            let lit = hovered.flatMap { id in shown.firstIndex { $0.id == id } }
            // From the first message on: one prompt already has a mark to jump back to.
            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, mark in
                    markButton(mark, pitch: layout.pitch, distance: lit.map { abs($0 - index) })
                }
            }
            .frame(width: Self.width, height: geometry.size.height)
        }
        .frame(width: Self.width)
        .animation(NookTheme.hover, value: hovered)
    }

    /// A mark grows under the pointer, as icons in the Dock do: the one you are on most, its neighbours a little.
    /// `distance` is how many marks away the pointer is, nil when it is not on the rail.
    private static func size(_ distance: Int?) -> CGSize {
        switch distance {
        case 0: CGSize(width: 14, height: 3)
        case 1: CGSize(width: 11, height: 2)
        default: CGSize(width: 8, height: 1.5)
        }
    }

    private func markButton(_ mark: PromptMark, pitch: CGFloat, distance: Int?) -> some View {
        let size = Self.size(distance)
        return Button { onSelect(mark) } label: {
            Capsule()
                .fill(distance == 0 ? NookTheme.paper : NookTheme.textTertiary)
                // Marks drawn close together stay thin, so neighbours never run into each other.
                .frame(width: size.width, height: min(size.height, max(1, pitch - 2)))
                .padding(.leading, NookTheme.Spacing.xs)
                .frame(width: Self.width, height: pitch, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .frame(width: Self.width, height: pitch)
        .hoverCard(instant: true) { PromptCard(text: Self.prompt(mark.text), answer: mark.answer.map(Self.answer)) }
        .onHover { inside in
            if inside { hovered = mark.id } else if hovered == mark.id { hovered = nil }
        }
        .accessibilityLabel(Self.prompt(mark.text))
    }

    /// What you wrote, without the pictures and files sent along, cut when it is too long for a card.
    private static func prompt(_ text: String) -> String {
        let words = ImageAttachment.splittingAttachments(from: text).text.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.count > 600 ? String(words.prefix(599)) + "…" : words
    }

    /// The answer as a few plain lines: its Markdown markers out, its blank lines folded.
    private static func answer(_ text: String) -> String {
        let plain = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("|") }
            .map { line in
                var line = line
                while let first = line.first, "#>*-".contains(first) { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
                return line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            }
            .joined(separator: " ")
        return plain.count > 400 ? String(plain.prefix(399)) + "…" : plain
    }
}

/// The prompt behind a mark on the rail, in a card beside it, with the agent's answer to it under a line.
private struct PromptCard: View {
    let text: String
    var answer: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            Text(text)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.paper)
                .lineLimit(answer == nil ? 12 : 4)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let answer, !answer.isEmpty {
                NookDivider()
                Text(answer)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(NookTheme.Spacing.lg)
        .frame(width: 300, alignment: .leading)
        .background(DropdownStyle.panel)
    }
}

// MARK: Messages

// Your messages and the agent's answers are the shared `TranscriptUserMessage` and `TranscriptReply`
// (UI/Components/TranscriptMessage.swift), the same as in the Nook chat.

// MARK: Work

// The lines of the agent's work are the shared views in UI/Components/TranscriptWork.swift, the same as in a
// session Nook runs.

/// Something that happened to the conversation, in sight also when its turn folds. A compaction is a quiet word across
/// the column with room around it, as a new day is in a chat ("Context compacted from 167k tokens"); an error or a usage
/// limit is the timeline's problem card, as in a session Nook runs.
struct TranscriptNotice: View {
    let message: AgentChatMessage

    var body: some View {
        switch message.notice {
        case .compacted(let tokens):
            // A rule on both sides, as `TimelineNewDivider`, so the turn before it reads as closed.
            HStack(spacing: NookTheme.Spacing.md) {
                NookDivider()
                Image(icon: "arrow.down.right.and.arrow.up.left")
                Text(tokens.map { tr("agents.notice.compactedFrom", TokenTally.format($0)) } ?? tr("agents.notice.compacted"))
                    .lineLimit(1)
                    .fixedSize()
                NookDivider()
            }
            .font(NookTheme.TextStyle.label)
            .foregroundStyle(NookTheme.textTertiary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, NookTheme.Spacing.md)
            .accessibilityElement(children: .combine)
        case .limit(let text, let resets):
            TimelineProblemCard(symbol: "hourglass", tint: NookTheme.amber,
                                text: resets.map { tr("agents.notice.limitUntil", $0.formatted(date: .omitted, time: .shortened)) }
                                    ?? tr("agents.notice.limit"),
                                detail: resets == nil ? text : nil)
                .padding(.vertical, NookTheme.Spacing.xs)
        case .error(let text):
            TimelineProblemCard(text: text)
                .padding(.vertical, NookTheme.Spacing.xs)
        case nil:
            EmptyView()
        }
    }
}

/// The conversations of the last transcripts read, by path, so opening a session again (or switching back to it) shows
/// its conversation at once instead of an empty panel until the file is read.
@MainActor
enum TranscriptCache {
    private static var byPath: [String: [AgentChatMessage]] = [:]
    private static var order: [String] = []
    private static let limit = 12

    static func messages(_ path: String) -> [AgentChatMessage]? { byPath[path] }

    static func store(_ messages: [AgentChatMessage], _ path: String) {
        guard !path.isEmpty, !messages.isEmpty else { return }
        byPath[path] = messages
        order.removeAll { $0 == path }
        order.append(path)
        while order.count > limit { byPath[order.removeFirst()] = nil }
    }
}

/// A value a view keeps across redraws that it only reads in its handlers (where a scroll is, whether you drag it).
/// Held in `@State`, writing it draws nothing again: written on every scroll, plain state redrew the whole view.
final class Unobserved<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
