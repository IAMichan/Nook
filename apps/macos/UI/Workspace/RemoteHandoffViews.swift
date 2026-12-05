import SwiftUI

// The views of "Continue on…" and of ports forwarded from another machine: the line in both sessions' timelines that
// leads to the other one, the offer to forward a server the agent started there, and the bar above a remote session's
// browser with its ports.

/// "Continued on Buildbox in a new session" / "Continued from …": a quiet line with Open, which shows the other session.
struct SessionMovedLine: View {
    let text: String
    /// The other session's id (`RunEvent.output`).
    let sessionID: String?

    var body: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            TranscriptWorkLine(symbol: "arrow.right.circle", label: text)
            if let id = sessionID.flatMap(UUID.init(uuidString:)), AppModel.shared.workspace.run(id) != nil {
                SmallGhostButton(title: tr("ws.continueOn.open")) { AppModel.shared.openWorkspace(run: id) }
            }
        }
    }
}

/// "The agent started a server on Buildbox at port 3000": Forward and open, or Open once it is forwarded.
struct ForwardOfferLine: View {
    let text: String
    let runID: UUID?
    let port: Int?
    @ObservedObject private var forwards = PortForwardManager.shared
    @State private var busy = false

    var body: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            TranscriptWorkLine(symbol: "dot.radiowaves.left.and.right", label: text)
            if let runID, let port, let target = AppModel.shared.workspace.run(runID)?.remote {
                if let forward = forwards.forward(on: target.machineID, remotePort: port) {
                    SmallGhostButton(title: tr("forward.open", String(forward.localPort))) { open(forward) }
                } else {
                    SmallGhostButton(title: tr("forward.offer.button")) { start(port, target: target, runID: runID) }
                        .disabled(busy)
                }
            }
        }
    }

    private func start(_ port: Int, target: RemoteTarget, runID: UUID) {
        busy = true
        Task {
            defer { busy = false }
            do {
                open(try await forwards.start(port, target: target, runID: runID))
            } catch {
                ToastCenter.shared.error(tr("forward.failed", String(port)), detail: error.localizedDescription)
            }
        }
    }

    private func open(_ forward: PortForward) {
        AppModel.shared.openLinkBeside(forward.url, forced: true)
    }
}

/// Above the browser of a session on another machine: the servers its folder runs there, each forwarded with a tap (and
/// opened here), with a stop button once it is. Asks the machine every few seconds only while somebody sees it.
struct RemoteForwardStrip: View {
    let target: RemoteTarget
    let runID: UUID?
    @ObservedObject var browser: BrowserStore
    @ObservedObject private var forwards = PortForwardManager.shared
    @State private var ports: [RemotePort] = []
    @State private var gate = AttentionGate()
    @State private var starting: Set<Int> = []

    var body: some View {
        // A VStack, not a Group: it exists while still empty, so the scan below starts.
        VStack(alignment: .leading, spacing: 0) {
            let shown = shownPorts
            if !shown.isEmpty {
                SidePanelToolbar {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: NookTheme.Spacing.sm) {
                            Image(icon: "dot.radiowaves.left.and.right")
                                .font(NookTheme.font(10, .semibold))
                                .foregroundStyle(NookTheme.textTertiary)
                            ForEach(shown) { port in chip(port) }
                        }
                    }
                }
            }
        }
        .task(id: target.directory) {
            var wait: UInt64 = 4
            while !Task.isCancelled {
                await gate.waitUntilSeen()
                if Task.isCancelled { return }
                let found = await WorkspaceManager.remotePorts(target)
                if found != ports {
                    withAnimation(NookTheme.reveal) { ports = found }
                    wait = 4
                } else {
                    wait = min(wait + 4, 20)
                }
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            }
        }
        .attentionGate(gate)
    }

    /// The ports found there, and the ones forwarded for this machine that the scan does not see (printed by the agent).
    private var shownPorts: [RemotePort] {
        var all = ports
        for forward in forwards.forwards(on: target.machineID) where !all.contains(where: { $0.port == forward.remotePort }) {
            all.append(RemotePort(port: forward.remotePort))
        }
        return all.sorted { $0.port < $1.port }
    }

    @ViewBuilder
    private func chip(_ port: RemotePort) -> some View {
        let forward = forwards.forward(on: target.machineID, remotePort: port.port)
        let open = forward.map { URL(string: browser.address)?.port == $0.localPort } ?? false
        let name = port.command.isEmpty ? ":\(port.port)" : "\(port.command) :\(port.port)"
        Button {
            if let forward { browser.go(forward.url.absoluteString) } else { start(port.port) }
        } label: {
            Text(forward == nil ? tr("forward.chip", name) : tr("forward.chip.forwarded", name, String(forward!.localPort)))
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(open ? NookTheme.paper : NookTheme.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(NookTheme.shape(NookTheme.Radius.control).fill(open ? NookTheme.smoke : NookTheme.field))
        }
        .buttonStyle(.nookPlain)
        .disabled(starting.contains(port.port))
        .nookTip(forward == nil ? tr("forward.offer.help", String(port.port), target.name) : tr("forward.open", String(forward!.localPort)))
        if let forward {
            let title = tr("forward.stop", String(port.port))
            Button { forwards.stop(forward) } label: {
                Image(icon: "stop.fill")
                    .font(NookTheme.font(8, .semibold))
                    .foregroundStyle(NookTheme.textSecondary)
                    .frame(width: 18, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .nookTip(title)
            .accessibilityLabel(title)
        }
    }

    private func start(_ port: Int) {
        starting.insert(port)
        Task {
            defer { starting.remove(port) }
            do {
                let forward = try await forwards.start(port, target: target, runID: runID)
                browser.go(forward.url.absoluteString)
            } catch {
                ToastCenter.shared.error(tr("forward.failed", String(port)), detail: error.localizedDescription)
            }
        }
    }
}

/// Settings › Machines: what each machine forwards to this Mac now, a section per machine with a stop button per port.
/// Nothing while no port is forwarded.
struct ForwardedPortsSection: View {
    let machines: [RemoteMachine]
    @ObservedObject private var forwards = PortForwardManager.shared

    var body: some View {
        ForEach(PortForwardPlan.grouped(forwards.forwards, machineOrder: machines.map(\.id)), id: \.machineID) { group in
            Section(tr("forward.settings.title", group.forwards.first?.machineName ?? group.machineID)) {
                ForEach(group.forwards) { forward in
                    HStack(spacing: NookTheme.Spacing.sm) {
                        Text(tr("forward.settings.row", String(forward.localPort), String(forward.remotePort)))
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.textSecondary)
                        Spacer(minLength: NookTheme.Spacing.sm)
                        SmallGhostButton(title: tr("forward.open.short")) { AppModel.shared.openLinkBeside(forward.url, forced: true) }
                        SmallGhostButton(title: tr("forward.stop.short")) { forwards.stop(forward) }
                    }
                }
            }
        }
    }
}
