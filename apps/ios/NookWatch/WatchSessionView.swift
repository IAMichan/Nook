import SwiftUI

/// One session on the watch: what waits on you with its buttons, the end of the conversation, and a reply by voice.
struct WatchSessionView: View {
    let sessionID: String
    @EnvironmentObject private var client: WatchClient

    private var session: SessionDigest? { client.sessions.first { $0.id == sessionID } }

    var body: some View {
        Group {
            if let session {
                content(session)
            } else {
                Text("That has already been handled.")
                    .font(Theme.TextStyle.detail)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        // The agent as the short title: a session's own title is often too long for the bar and would scroll there, so it
        // sits on the screen itself, under its state.
        .navigationTitle(session?.agent ?? "")
        .task(id: sessionID) {
            // While the screen is open: the conversation and the list again every few seconds, so a running turn reads
            // live. Stops with the screen.
            while !Task.isCancelled {
                await client.loadTimeline(sessionID)
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                await client.refresh()
            }
        }
    }

    private func content(_ session: SessionDigest) -> some View {
        List {
            Section {
                ForEach(session.items) { item in
                    WatchItemView(session: session, item: item)
                }
            } header: {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: Theme.symbol(session.attention))
                        Text(Theme.word(session.attention))
                    }
                    .font(Theme.TextStyle.label)
                    .foregroundStyle(Theme.color(session.attention))
                    Text(session.title)
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                        .textCase(nil)
                }
            }
            if session.canSend != false {
                Section {
                    WatchDictateButton(title: String(localized: "Reply"), systemImage: "mic.fill") { text in
                        await client.send(session, text: text)
                    }
                    if session.attention == "working" {
                        Button(role: .destructive) {
                            Task { await client.stop(session) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                    }
                }
            }
            Section("Conversation") {
                let entries = (client.timelines[session.id] ?? []).filter { $0.detail != TimelineEntry.compacted }
                if entries.isEmpty {
                    Text(session.excerpt.isEmpty ? String(localized: "Loading…") : session.excerpt)
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(Theme.textSecondary)
                }
                ForEach(entries.reversed()) { entry in
                    WatchTimelineRow(entry: entry)
                }
            }
        }
    }
}

/// An approval or a question: Allow and Deny, or its options and your own words.
private struct WatchItemView: View {
    let session: SessionDigest
    let item: SessionDigest.Item
    @EnvironmentObject private var client: WatchClient

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(item.title)
                .font(Theme.TextStyle.strong)
            if !item.detail.isEmpty {
                if item.kind == .approval {
                    // A command: small mono type on a quiet panel, so a long flag wraps without taking the screen.
                    Text(item.detail)
                        .font(Theme.textFont(11, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(5)
                        .padding(Theme.Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.smoke, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                } else {
                    Text(item.detail)
                        .font(Theme.TextStyle.detail)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(8)
                }
            }
        }
        .listRowBackground(Color.clear)
        switch item.kind {
        case .approval:
            if item.canAllow {
                Button {
                    Task { await client.decide(session, item, allow: true) }
                } label: {
                    Label("Allow", systemImage: "checkmark")
                }
                .tint(Theme.mint)
            }
            Button(role: .destructive) {
                Task { await client.decide(session, item, allow: false) }
            } label: {
                Label("Deny", systemImage: "xmark")
            }
        case .question:
            ForEach(item.options, id: \.self) { option in
                Button(option) {
                    Task { await client.answer(session, item, text: option) }
                }
            }
            WatchDictateButton(title: String(localized: "Answer"), systemImage: "mic.fill") { text in
                await client.answer(session, item, text: text)
            }
        }
    }
}

/// One step of the conversation: your words, the agent's answer, or a quiet line for a tool.
private struct WatchTimelineRow: View {
    let entry: TimelineEntry

    var body: some View {
        switch entry.kind {
        case .user:
            Text(entry.text)
                .font(Theme.TextStyle.detail)
                .padding(Theme.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(Theme.chatMine, in: RoundedRectangle(cornerRadius: Theme.Radius.chatBubble))
                .listRowBackground(Color.clear)
        case .assistant:
            Text(entry.text)
                .font(Theme.TextStyle.detail)
                .listRowBackground(Color.clear)
        case .error:
            Text(entry.text)
                .font(Theme.TextStyle.detail)
                .foregroundStyle(Theme.coral)
                .listRowBackground(Color.clear)
        case .tool, .change, .notice:
            Label {
                Text(entry.detail.map { "\($0) · \(entry.text)" } ?? entry.text)
                    .lineLimit(2)
            } icon: {
                Image(systemName: entry.kind == .change ? "pencil" : entry.failed ? "exclamationmark.triangle" : "wrench.and.screwdriver")
            }
            .font(Theme.TextStyle.caption)
            .foregroundStyle(entry.failed ? Theme.coral : Theme.textTertiary)
            .listRowBackground(Color.clear)
        }
    }
}
