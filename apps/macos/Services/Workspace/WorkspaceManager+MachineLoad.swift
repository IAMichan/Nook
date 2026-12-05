import Foundation

/// The load of the places sessions run on (`MachineLoad`), read when a turn ends and when you send a message: this Mac
/// from the kernel (no process started), a machine with one small script over the shared ssh connection, at most once a
/// minute each. Nothing runs while no agent works.
@MainActor
final class MachineLoadMonitor {
    static let shared = MachineLoadMonitor()
    /// The key of this Mac among the places.
    static let thisMac = "this-mac"
    /// A machine is asked at most this often.
    static let remoteInterval: TimeInterval = 60

    private(set) var episodes = LoadEpisodes()
    private var lastRead: [String: Date] = [:]
    private var reading: Set<String> = []

    /// Reads this Mac now; a machine in the background, when its last reading is a minute old.
    func refresh(place: String, target: RemoteTarget?, folder: String) {
        guard let target else {
            episodes.record(place: place, reading: Self.localReading(folder: folder))
            return
        }
        if let last = lastRead[place], Date().timeIntervalSince(last) < Self.remoteInterval { return }
        guard reading.insert(place).inserted else { return }
        lastRead[place] = Date()
        Task {
            let reading = await Task.detached(priority: .utility) { () -> MachineLoadReading? in
                guard let output = try? ProcessRunner.run(RemoteLaunch.ssh, RemoteLaunch.run("sh", ["-c", MachineLoad.script, "sh", folder],
                                                                                             target: target, directory: nil),
                                                          environment: RemoteLaunch.environment(for: target), timeout: 20),
                      output.status == 0 else { return nil }
                return MachineLoad.parse(output.stdout)
            }.value
            self.reading.remove(place)
            if let reading { self.episodes.record(place: place, reading: reading) }
        }
    }

    func take(session: UUID, place: String) -> LoadEpisodes.Episode? {
        episodes.take(session: session, place: place)
    }

    /// This Mac: the load average from the kernel, memory as macOS's own pressure level says (warning or worse counts
    /// as nearly full), and the free space of the session's disk.
    static func localReading(folder: String) -> MachineLoadReading {
        var reading = MachineLoadReading(loadAverage: SystemLoad.loadAverage, cores: ProcessInfo.processInfo.activeProcessorCount)
        let pressure = SystemLoad.memoryPressureLevel
        if pressure >= 4 { reading.memoryUsed = 0.97 } else if pressure >= 2 { reading.memoryUsed = 0.93 }
        let url = URL(fileURLWithPath: folder.isEmpty ? NSHomeDirectory() : folder)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let total = values.volumeTotalCapacity, total > 0, let available = values.volumeAvailableCapacityForImportantUsage {
            reading.diskFree = min(1, Double(available) / Double(total))
        }
        return reading
    }
}

extension WorkspaceManager {
    /// The place's key for `MachineLoadMonitor`: the machine's id, or this Mac.
    func loadPlace(_ run: WorkspaceRun) -> String {
        run.remote?.machineID ?? MachineLoadMonitor.thisMac
    }

    /// After a turn: the place it ran on is read again, so your next message knows how it is doing.
    func refreshMachineLoad(_ id: UUID) {
        guard let run = run(id) else { return }
        MachineLoadMonitor.shared.refresh(place: loadPlace(run), target: run.remote, folder: run.workingDirectory)
    }

    /// Your message, with a one-time note in its hidden part when the place the session runs on is under heavy load,
    /// once per episode. The timeline says it was told, so nothing goes to the agent unseen.
    func withLoadNote(_ id: UUID, _ text: String) -> String {
        guard let run = run(id), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        let place = loadPlace(run)
        let monitor = MachineLoadMonitor.shared
        monitor.refresh(place: place, target: run.remote, folder: run.workingDirectory)
        guard let episode = monitor.take(session: id, place: place) else { return text }
        // The agent reads English, as every note to it; the timeline says it in your language.
        let note = MachineLoad.note(place: run.remote?.name ?? "this Mac", reasons: episode.reasons, reading: episode.reading)
        append(id, RunEvent(kind: .system, text: tr("ws.load.told", placeName(HandoffPlace.of(run))), tool: "load", detail: note))
        return ContextRefs.attachMode("machine-load", note, to: text)
    }
}
