import Foundation

// When the place a session runs on (this Mac or a machine over SSH) is under heavy load, its agent hears of it once,
// in the hidden part of your next message (`<nook_context>`), so it does not start a heavy parallel build on top. Once per
// episode: the load has to drop clearly below the line before a new episode, and a new note, can start. Foundation only and
// pure; `MachineLoadMonitor` takes the readings.

/// One reading of a place. Every figure is optional: a machine that does not say leaves it out, and it then never counts.
struct MachineLoadReading: Equatable, Sendable {
    /// The one-minute load average.
    var loadAverage: Double?
    var cores: Int?
    /// The share of memory in use, 0…1.
    var memoryUsed: Double?
    /// The share of the session's disk still free, 0…1.
    var diskFree: Double?

    /// The load average per core.
    var loadPerCore: Double? {
        guard let loadAverage, let cores, cores > 0 else { return nil }
        return loadAverage / Double(cores)
    }
}

/// Why a place counts as under heavy load.
enum MachineLoadReason: String, CaseIterable, Sendable {
    case cpu, memory, disk
}

enum MachineLoad {
    /// Load per core from which a place counts as busy, and the level it has to drop below before that ends. Higher than
    /// `SystemLoad.busyPerCore` (1.0): an agent's own build is expected to fill the cores; this is about piling on.
    static let cpuEnter = 1.5, cpuLeave = 1.0
    /// The share of memory in use from which memory is short, and below which it is fine again.
    static let memoryEnter = 0.92, memoryLeave = 0.85
    /// The share of the disk free at or below which it is nearly full, and above which it is fine again.
    static let diskEnter = 0.05, diskLeave = 0.08

    /// What makes the place heavy now. `was` is what made it heavy at the last reading: a reason that held stays until its
    /// figure drops below the lower line, so a figure hovering at the line does not start a new episode each reading.
    static func reasons(_ reading: MachineLoadReading, was: Set<MachineLoadReason> = []) -> Set<MachineLoadReason> {
        var reasons: Set<MachineLoadReason> = []
        if let perCore = reading.loadPerCore, perCore >= (was.contains(.cpu) ? cpuLeave : cpuEnter) { reasons.insert(.cpu) }
        if let used = reading.memoryUsed, used >= (was.contains(.memory) ? memoryLeave : memoryEnter) { reasons.insert(.memory) }
        if let free = reading.diskFree, free <= (was.contains(.disk) ? diskLeave : diskEnter) { reasons.insert(.disk) }
        return reasons
    }

    /// A `sh` script that prints a machine's load for `parse`, with `$1` the session's folder (for its disk): Linux's
    /// `/proc`, else `sysctl` (a Mac, a BSD), and `df` everywhere.
    static let script = """
    if [ -r /proc/loadavg ]; then printf 'load %s\\n' "$(cut -d' ' -f1 /proc/loadavg)"; \
    else printf 'load %s\\n' "$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{print $1}')"; fi
    printf 'cores %s\\n' "$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)"
    if [ -r /proc/meminfo ]; then awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t>0) printf "mem %s %s\\n", t, a}' /proc/meminfo; fi
    df -Pk "${1:-$HOME}" 2>/dev/null | awk 'NR==2{printf "disk %s %s\\n", $2, $4}'
    exit 0
    """

    /// The reading in the output of `script`.
    static func parse(_ output: String) -> MachineLoadReading {
        var reading = MachineLoadReading()
        for raw in output.split(whereSeparator: \.isNewline) {
            let words = raw.split(separator: " ").map(String.init)
            guard let key = words.first else { continue }
            switch key {
            case "load":
                if words.count >= 2, let value = Double(words[1].replacingOccurrences(of: ",", with: ".")), value >= 0 {
                    reading.loadAverage = value
                }
            case "cores":
                if words.count >= 2, let value = Int(words[1]), value > 0 { reading.cores = value }
            case "mem":
                if words.count >= 3, let total = Double(words[1]), let available = Double(words[2]), total > 0, available >= 0 {
                    reading.memoryUsed = min(1, max(0, 1 - available / total))
                }
            case "disk":
                if words.count >= 3, let total = Double(words[1]), let available = Double(words[2]), total > 0, available >= 0 {
                    reading.diskFree = min(1, available / total)
                }
            default:
                continue
            }
        }
        return reading
    }

    /// What the agent reads: where, why, and what to do instead. English, as every note to an agent.
    static func note(place: String, reasons: Set<MachineLoadReason>, reading: MachineLoadReading) -> String {
        var why: [String] = []
        for reason in MachineLoadReason.allCases where reasons.contains(reason) {
            switch reason {
            case .cpu:
                if let load = reading.loadAverage, let cores = reading.cores {
                    why.append(String(format: "the processors are busy (load %.1f on %d cores)", load, cores))
                } else {
                    why.append("the processors are busy")
                }
            case .memory:
                why.append(reading.memoryUsed.map { "memory is nearly full (\(Int(($0 * 100).rounded())) % in use)" } ?? "memory is nearly full")
            case .disk:
                why.append(reading.diskFree.map { "the disk is nearly full (\(Int(($0 * 100).rounded())) % free)" } ?? "the disk is nearly full")
            }
        }
        return "Nook: \(place) is under heavy load right now: " + why.joined(separator: "; ") + ". Avoid heavy parallel "
            + "builds and test runs for now: run one job at a time (a low -j, a single test worker), prefer incremental "
            + "builds, and do not start extra servers or watchers you do not need. This is a one-time note; carry on as "
            + "usual once your work no longer needs that much."
    }
}

/// Load episodes per place, and which session has heard of the current one. A place's episode starts when it turns
/// heavy and ends when it is calm again; each session hears of an episode at most once, at its next message.
struct LoadEpisodes: Equatable, Sendable {
    struct Episode: Equatable, Sendable {
        var number: Int
        var reasons: Set<MachineLoadReason>
        var reading: MachineLoadReading
    }

    private(set) var current: [String: Episode] = [:]
    private var counter = 0
    private var told: [UUID: Int] = [:]

    /// Takes a reading of `place`. True when an episode started or ended with it.
    @discardableResult
    mutating func record(place: String, reading: MachineLoadReading) -> Bool {
        let before = current[place]
        let reasons = MachineLoad.reasons(reading, was: before?.reasons ?? [])
        switch (before, reasons.isEmpty) {
        case (nil, true):
            return false
        case (nil, false):
            counter += 1
            current[place] = Episode(number: counter, reasons: reasons, reading: reading)
            return true
        case (.some, true):
            current[place] = nil
            return true
        case (.some(var episode), false):
            // Still the same episode: what it is about and the latest figures follow the reading.
            episode.reasons = reasons
            episode.reading = reading
            current[place] = episode
            return false
        }
    }

    /// The episode `session` should hear of now on `place`, marking it told; nil when the place is calm or the session
    /// already heard of this episode.
    mutating func take(session: UUID, place: String) -> Episode? {
        guard let episode = current[place], told[session] != episode.number else { return nil }
        told[session] = episode.number
        return episode
    }

    /// A session that ended: nothing is kept for it.
    mutating func forget(session: UUID) {
        told[session] = nil
    }
}
