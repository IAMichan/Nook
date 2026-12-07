import SwiftUI

/// The CPU and memory a working session takes on this Mac, its agent and everything it started:
/// "34 % · 512 MB" in the session's header. Read every three seconds while the session works and is on screen; hidden
/// otherwise.
struct ResourceUsageBadge: View {
    let workspace: WorkspaceManager
    @ObservedObject private var sessionChanges: SessionChanges
    let runID: UUID
    @State private var usage: ResourceUsage?

    init(workspace: WorkspaceManager, runID: UUID) {
        self.workspace = workspace
        _sessionChanges = ObservedObject(wrappedValue: workspace.sessionChanges(for: runID))
        self.runID = runID
    }

    var body: some View {
        let working = workspace.run(runID)?.status.isActive == true
        Group {
            if working, let usage {
                Text(usage.label)
                    .font(NookTheme.TextStyle.label.monospacedDigit())
                    .foregroundStyle(usage.cpuPercent > 300 ? NookTheme.amber : NookTheme.textTertiary)
                    .transition(.opacity)
            }
        }
        .task(id: "\(runID)-\(working)") {
            usage = nil
            guard working else { return }
            var meter = ResourceMeter()
            while !Task.isCancelled {
                let pids = workspace.agentPIDs(runID)
                if pids.isEmpty {
                    usage = nil
                } else {
                    let (tree, time) = await Task.detached(priority: .utility) { () -> ([ProcessSample], TimeInterval) in
                        // Shared with the other views that watch processes this tick; measured at the moment it was read.
                        let table = ProcessTable.shared()
                        var seen = Set<String>()
                        let tree = pids.flatMap { ResourceMeter.tree(root: $0, in: table.value) }.filter { seen.insert($0.identity).inserted }
                        return (tree, table.time)
                    }.value
                    if let measured = meter.measure(tree, at: time) { usage = measured }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}
