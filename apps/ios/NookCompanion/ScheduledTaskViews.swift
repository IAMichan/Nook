import SwiftUI

// The Mac's scheduled tasks on the phone (`CompanionFeature.scheduledTasks`): one quiet row on the Nook tab that says
// what runs next, and a page with every task, what will run first, then the paused and finished ones. A tap opens the
// latest run; a long press (or the row's menu) runs it now, pauses or resumes it, or deletes it. A new task is asked of
// Nook in words, as on the Mac's Nook tab.

/// The row on the Nook tab: how many tasks there are and when the next one runs. Nothing while there are none.
struct ScheduledTasksRow: View {
    @Environment(CompanionClient.self) private var client

    var body: some View {
        let tasks = client.scheduledTasks ?? []
        Group {
            if !tasks.isEmpty {
                OpenLink(value: ChatRoute.scheduled) {
                    HStack(spacing: Theme.Spacing.md) {
                        Image(icon: "clock").font(Theme.font(13, .medium)).foregroundStyle(Theme.textSecondary)
                        Text("Scheduled").font(Theme.TextStyle.strong).foregroundStyle(Theme.textStrong)
                        Text(tasks.count, format: .number)
                            .font(Theme.TextStyle.caption).monospacedDigit().foregroundStyle(Theme.textTertiary)
                        Spacer(minLength: Theme.Spacing.md)
                        if let line = Self.next(tasks) {
                            Text(line).font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary).lineLimit(1)
                        }
                        Image(icon: "chevron.right").font(Theme.font(11, .semibold)).foregroundStyle(Theme.textTertiary)
                    }
                    .padding(.horizontal, Theme.Spacing.lg)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowPress())
            }
        }
    }

    /// "Running now", or when the next one runs ("next 09:00").
    static func next(_ tasks: [ScheduledTaskDigest]) -> String? {
        if tasks.contains(where: \.running) { return String(localized: "Running now") }
        guard let next = tasks.filter(\.active).compactMap(\.nextRun).min() else { return nil }
        return String(localized: "next \(ScheduledTaskLine.when(next))")
    }
}

/// Every scheduled task of the Mac.
struct ScheduledTasksView: View {
    @Environment(CompanionClient.self) private var client
    @State private var deleting: ScheduledTaskDigest?

    var body: some View {
        let (active, resting) = ScheduledTaskOrder.sorted(client.scheduledTasks ?? [])
        // The shown order and what each task is doing, nil before the first look: what the list animates on.
        let order: [String]? = client.scheduledTasks.map { _ in (active + resting).map { "\($0.id)|\($0.active)|\($0.running)" } }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                if client.scheduledTasks == nil {
                    ProgressView().controlSize(.large).frame(maxWidth: .infinity).padding(.top, Theme.Spacing.xxxl)
                } else if active.isEmpty, resting.isEmpty {
                    WSEmptyState(symbol: "clock", title: String(localized: "No scheduled tasks"),
                                 message: String(localized: "Ask Nook to do something at a set time, like checking your mail every morning."))
                    if client.can(CompanionFeature.chat) { askButton }
                } else {
                    rows(active)
                    if !resting.isEmpty {
                        SectionHeader(title: String(localized: "Paused and done"))
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.top, active.isEmpty ? 0 : Theme.Spacing.lg)
                        rows(resting)
                    }
                    if client.can(CompanionFeature.chat) { askButton.padding(.top, Theme.Spacing.lg) }
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.lg)
            .readingColumn()
            // Tasks that come, go, or move slide into place; a new time to run or a new status line is not animated.
            .animation(Theme.reveal, value: order)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { SheetTitle(title: String(localized: "Scheduled"), subtitle: "Nook") } }
        .screen()
        .refreshable { await client.loadScheduledTasks() }
        .task {
            // A run that is under way ends by itself: a look every half minute while the page shows.
            while !Task.isCancelled {
                await client.loadScheduledTasks()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .confirmationDialog("Delete this task?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { task in
            Button("Delete \(task.title)", role: .destructive) {
                Haptics.warning()
                Task { await client.taskAct(task, .delete) }
            }
        } message: { _ in
            Text("It stops running. Earlier runs stay where they are.")
        }
    }

    /// A new chat with Nook that starts the words of a task, so you only say what and when.
    private var askButton: some View {
        OpenLink(value: ChatRoute.new(UUID(), String(localized: "Schedule a task: "))) {
            Label("Ask Nook for a new task", systemImage: "plus")
                .font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFade())
    }

    /// A tap opens the latest run: Nook's conversation, or the session; before the first run there is nothing yet.
    @ViewBuilder
    private func rows(_ tasks: [ScheduledTaskDigest]) -> some View {
        ForEach(tasks) { task in
            Group {
                if let conversation = task.conversation {
                    OpenLink(value: ChatRoute.open(conversation)) { ScheduledTaskRow(task: task).equatable() }
                } else {
                    Button { openRun(task) } label: { ScheduledTaskRow(task: task).equatable() }
                }
            }
            .buttonStyle(RowPress())
            .contextMenu { menu(task) }
        }
    }

    @ViewBuilder
    private func menu(_ task: ScheduledTaskDigest) -> some View {
        if client.allows(.operate) {
            Button { act(task, .runNow) } label: { Label("Run now", systemImage: "play") }
                .disabled(task.running)
            if task.enabled {
                Button { act(task, .pause) } label: { Label("Pause", systemImage: "pause") }
            } else if !task.done {
                Button { act(task, .resume) } label: { Label("Resume", systemImage: "play.circle") }
            }
            Divider()
            Button(role: .destructive) { deleting = task } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func act(_ task: ScheduledTaskDigest, _ act: ScheduledTaskAct) {
        Haptics.tap()
        Task { await client.taskAct(task, act) }
    }

    private func openRun(_ task: ScheduledTaskDigest) {
        Haptics.tap()
        if let session = task.session {
            client.openSession = session
        } else {
            client.notice = String(localized: "\(task.title) has not run yet.")
        }
    }
}

/// One task: its name, when it runs and what is next, with the clock in Nook's color while it will run.
/// `Equatable`: a look every half minute redraws only the rows whose task changed.
private struct ScheduledTaskRow: View, Equatable {
    let task: ScheduledTaskDigest

    private var tint: Color {
        if task.running { return Theme.iris }
        if task.lastStatus == "failed" { return Theme.coral }
        return task.active ? Theme.iris : Theme.textTertiary
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md + Theme.Spacing.xxs) {
            Image(icon: task.running ? "clock.arrow.circlepath" : (task.target == .nook ? "sparkles" : "terminal"))
                .font(Theme.font(13, .medium))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    Text(verbatim: task.title)
                        .font(Theme.TextStyle.strong)
                        .foregroundStyle(task.active ? Theme.paper : Theme.textStrong)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(ScheduledTaskLine.status(task))
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(task.running ? Theme.iris : Theme.textTertiary)
                        .fixedSize()
                }
                Text(verbatim: task.schedule).font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary).lineLimit(1)
                if task.lastStatus == "failed", let error = task.lastError, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(Theme.TextStyle.caption).foregroundStyle(Theme.coral).lineLimit(2)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.md + Theme.Spacing.xxs)
        .padding(.vertical, SharedMetrics.rowVertical)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

enum ScheduledTaskLine {
    /// "Running", "Paused", "Done", or when it runs next.
    static func status(_ task: ScheduledTaskDigest) -> String {
        if task.running { return String(localized: "Running") }
        if !task.enabled { return String(localized: "Paused") }
        if task.done { return String(localized: "Done") }
        if let next = task.nextRun { return when(next) }
        return ""
    }

    /// "09:00" today, "Tue 09:00" this week, "12 Dec" later.
    static func when(_ time: Double) -> String {
        let date = Date(timeIntervalSince1970: time)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(.dateTime.hour().minute()) }
        if date.timeIntervalSinceNow < 6 * 24 * 3600 { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}
