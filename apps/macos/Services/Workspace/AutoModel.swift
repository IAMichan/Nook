import Foundation

/// "Auto" in the model menu: Nook picks the agent, account, model and reasoning effort for each turn itself, over every
/// model of every connected agent you allow in Settings › Workspace › Auto model choice. It weighs what the turn asks
/// for (complexity, technical/coding signals, Plan mode, previous turn), each model's strength (tier, family, generation
/// and reasoning depth) and how much room each account's usage limits leave. While limits have room, model strength and
/// task fit decide first; when an account's 5-hour or weekly window runs full (or fills faster than it resets) Nook
/// spares it by moving to another agent or account with room, or stepping effort and model weight down. Depends only on
/// Foundation so tests can use it.
enum AutoModel {
    /// The value "Auto" is stored under, as a session's or Settings' model.
    static let id = "auto"

    /// The SF Symbol "Auto" is drawn with, in the model menu and on the composer's pill.
    static let symbol = "wand.and.stars"

    /// How heavy a model is, or how heavy a turn is.
    enum Tier: Int, Comparable, CaseIterable, Sendable {
        case light, standard, strong

        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        /// The key of how the tier reads (`auto.tier.*`).
        var key: String { "auto.tier.\(self)" }
    }

    /// How much room the usage limits leave.
    enum Pressure: Int, Comparable, Sendable {
        case relaxed, tight, critical

        static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
    }

    /// One usage window of the account: how full it is, and how far into the window we are (0...1, nil when unknown).
    struct Window: Equatable, Sendable {
        var percent: Double
        var elapsed: Double?
    }

    /// A model Nook may pick: under which agent and account, with that account's usage windows and the effort levels it
    /// offers. In order of preference (the agent in use first, then the others), and per agent in the order of its menu.
    struct Candidate: Equatable, Sendable {
        var id: String
        var name: String
        var provider: RunProvider = .claude
        var profileID: String = ""
        var windows: [Window] = []
        /// Reasoning effort levels this model accepts (empty when none or encoded as model variants).
        var efforts: [String] = []
        /// Runs on this Mac (free, no external quota).
        var local: Bool = false

        func runs(on account: Account?) -> Bool { account.map { $0.provider == provider && $0.profileID == profileID } ?? true }
    }

    /// An agent with one of its accounts.
    struct Account: Equatable, Hashable, Sendable {
        var provider: RunProvider
        var profileID: String
    }

    /// What a turn asks for: its band, continuous complexity (0...1), whether it is technical/coding work, whether Plan
    /// mode is active, and an optional explicit effort hint.
    struct TaskProfile: Equatable, Sendable {
        var tier: Tier
        var complexity: Double
        var isTechnical: Bool = false
        var isPlan: Bool = false
        var effortHint: String? = nil

        /// A profile built from a tier alone (for callers that already determined the band).
        static func forTier(_ tier: Tier) -> TaskProfile {
            let complexity: Double = tier == .light ? 0.22 : tier == .standard ? 0.55 : 0.86
            return TaskProfile(tier: tier, complexity: complexity)
        }
    }

    /// What Nook picked and why.
    struct Decision: Equatable, Sendable {
        var provider: RunProvider
        var profileID: String
        var model: String
        /// The tier of the picked model.
        var tier: Tier
        /// What the turn asked for.
        var need: Tier
        var pressure: Pressure
        /// The fullest window, for the reason Nook gives.
        var fullest: Double
        /// The reasoning effort chosen for this turn; nil when the model offers none.
        var effort: String? = nil
        /// Continuous task complexity (0...1) that guided model strength and effort.
        var complexity: Double = 0.5
        /// Whether Plan mode lifted this choice.
        var isPlan: Bool = false
    }

    // MARK: Models & Strength

    private static let lightWords = ["haiku", "mini", "nano", "flash", "lite", "small", "fast", "spark", "instant"]
    private static let strongWords = ["opus", "fable", "mythos", "max", "pro", "ultra", "large"]
    private static let codingFamilies = ["fable", "mythos", "opus", "codex"]
    private static let fastFamilies = ["flash", "haiku", "mini", "nano", "lite", "fast", "instant", "spark"]

    private static func words(of candidate: Candidate) -> Set<String> {
        Set((candidate.id + " " + candidate.name).lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    /// A model's weight from its id and name: "Claude Haiku 5.5" and "gpt-5-mini" are light, "Claude Opus 5.5",
    /// "GPT-5.1-Codex-Max" and "Gemini 3 Pro" strong, anything else standard. A light word wins: "Gemini Flash Pro" is light.
    static func tier(of candidate: Candidate) -> Tier {
        let w = words(of: candidate)
        if lightWords.contains(where: w.contains) { return .light }
        if strongWords.contains(where: w.contains) { return .strong }
        return .standard
    }

    /// Continuous capability/strength score (0...1) combining band, family strength, model generation/version and
    /// reasoning depth. Allows Auto to distinguish stronger models within the same band (e.g. Fable > Opus > Codex-Max >
    /// Pro, Opus 5.5 > Opus 4.6, Sonnet 5.5 > base).
    static func strength(of candidate: Candidate) -> Double {
        let band = tier(of: candidate)
        let family = ThinkingPower.familyWeight(id: candidate.id, name: candidate.name)
        let base: Double
        switch band {
        case .light:
            base = 0.08 + min(max(Double(family) - 10, 0), 40) / 40.0 * 0.24
        case .standard:
            base = 0.44 + min(max(Double(family) - 40, 0), 30) / 30.0 * 0.20
        case .strong:
            base = 0.72 + min(max(Double(family) - 50, 0), 40) / 40.0 * 0.22
        }
        let version = ThinkingPower.versionNumber(id: candidate.id, name: candidate.name)
        let versionBonus = min(0.08, version * 0.014)

        let w = words(of: candidate)
        let loweredEfforts = Set(candidate.efforts.map { $0.lowercased() })
        var reasoningBonus = 0.0
        if loweredEfforts.contains("xhigh") || loweredEfforts.contains("max") || loweredEfforts.contains("thinking")
            || w.contains("thinking") || w.contains("xhigh") {
            reasoningBonus = 0.02
        } else if loweredEfforts.contains("high") || w.contains("high") {
            reasoningBonus = 0.01
        } else if w.contains("low") || w.contains("minimal") {
            reasoningBonus = -0.03
        }
        return min(1.0, max(0.0, base + versionBonus + reasoningBonus))
    }

    /// Small bonus when a model's specialization fits the kind of turn (coding/debugging vs quick non-technical lookup).
    static func taskAffinity(of candidate: Candidate, for task: TaskProfile) -> Double {
        let w = words(of: candidate)
        if task.isTechnical {
            var bonus = 0.0
            if codingFamilies.contains(where: w.contains) { bonus += 0.05 }
            else if w.contains("sonnet") { bonus += 0.03 }
            let loweredEfforts = Set(candidate.efforts.map { $0.lowercased() })
            if loweredEfforts.contains("high") || loweredEfforts.contains("xhigh") || w.contains("thinking") {
                bonus += 0.01
            }
            return bonus
        }
        if task.tier == .light && fastFamilies.contains(where: w.contains) {
            return 0.03
        }
        return 0.0
    }

    // MARK: The turn

    /// Work that wants a strong model (English and Dutch, the languages most prompts here come in; others fall back on length).
    private static let heavyWords = [
        "architecture", "architect", "refactor", "redesign", "rewrite", "migrate", "migration", "debug", "investigate",
        "root cause", "race condition", "concurrency", "deadlock", "performance", "security", "vulnerability", "design",
        "implement", "feature", "algorithm", "optimize", "optimise", "plan", "complex", "across", "entire", "whole",
        "integration", "parity", "audit",
        "architectuur", "herschrijf", "herstructureer", "migreer", "onderzoek", "oorzaak", "ontwerp", "implementeer",
        "bouw", "optimaliseer", "ingewikkeld", "geheel", "hele", "overal", "slim", "slimmer", "beveiliging",
    ]

    /// Broad scope across many files or systems.
    private static let multiScopeWords = [
        "across", "entire", "whole", "all", "every", "multiple", "several", "codebase", "monorepo",
        "alle", "meerdere", "geheel", "hele", "overal", "verschillende",
    ]

    /// Work a light model does as well.
    private static let lightTaskWords = [
        "typo", "rename", "format", "lint", "comment", "commit", "push", "translate", "summarize", "summarise", "explain",
        "what is", "what does", "list", "bump", "version", "changelog", "readme", "status",
        "spelfout", "hernoem", "formatteer", "vertaal", "samenvatting", "vat samen", "leg uit", "wat is", "wat doet",
        "versie", "opsomming",
    ]

    /// Signs that a short prompt is still real work: something broken, or code and files in the message.
    private static let workWords = [
        "bug", "error", "crash", "fails", "failing", "broken", "fix", "wrong", "doesn't work", "does not work", "not working",
        "exception", "stack trace", "build", "test", "tests", "why", "how", "waarom", "hoe", "kapot", "werkt niet",
        "fout", "mislukt", "los op", "repareer", "probleem", "problem", "issue",
    ]

    /// Code or a path in the prompt.
    private static func looksLikeCode(_ prompt: String) -> Bool {
        prompt.contains("```") || prompt.contains("::") || prompt.contains("->") || prompt.contains("()")
            || prompt.range(of: #"\b[\w-]+\.(swift|ts|tsx|js|py|rs|go|kt|java|rb|cpp|h|json|yml|md)\b"#, options: .regularExpression) != nil
            || prompt.range(of: #"(^|\s)[\w.-]+/[\w./-]+"#, options: .regularExpression) != nil
    }

    /// Rich task profile for a turn: band, continuous complexity (0...1), technical/coding flag, Plan mode and effort hint.
    static func profile(prompt: String, effort: String? = nil, previous: Tier? = nil, isPlan: Bool = false) -> TaskProfile {
        let text = " " + prompt.lowercased() + " "
        let length = prompt.trimmingCharacters(in: .whitespacesAndNewlines).count
        let heavy = heavyWords.count(where: { contains(text, $0) })
        let light = lightTaskWords.count(where: { contains(text, $0) })
        let work = workWords.count(where: { contains(text, $0) })
        let broad = multiScopeWords.count(where: { contains(text, $0) })
        let code = looksLikeCode(prompt)
        let technical = work > 0 || code || heavy > 0

        var tier: Tier = .standard
        if length > 1500 || heavy >= 2 || (heavy == 1 && length > 300) || (heavy == 1 && (work > 0 || code) && length > 120) {
            tier = .strong
        } else if heavy == 0 && length < 300 && (light > 0 || (length < 40 && !(work > 0 || code))) {
            tier = .light
        }
        if isPlan && length > 0 {
            if tier == .light { tier = .standard }
            else if tier == .standard && (heavy >= 1 || broad >= 1 || length > 180) { tier = .strong }
        }
        if let previous, tier < previous, length < 200 {
            tier = Tier(rawValue: max(tier.rawValue, previous.rawValue - 1)) ?? tier
        }
        switch effort?.lowercased() {
        case "high", "xhigh", "max", "thinking": tier = max(tier, .standard)
        case "low", "minimal": tier = min(tier, .standard)
        default: break
        }

        let complexity: Double
        switch tier {
        case .light:
            let base = light > 0 ? 0.14 : 0.18
            let extra = min(0.14, Double(length) / 1500.0) + (technical ? 0.08 : 0)
            complexity = min(0.36, max(0.10, base + extra))
        case .standard:
            let base = 0.48
            let extra = min(0.14, Double(length) / 2500.0)
                + (work > 0 ? 0.05 : 0)
                + (code ? 0.05 : 0)
                + Double(heavy) * 0.07
                + (broad > 0 ? 0.05 : 0)
                + (isPlan ? 0.10 : 0)
            complexity = min(0.72, max(0.40, base + extra))
        case .strong:
            let base = 0.76
            let extra = min(0.10, Double(heavy) * 0.025)
                + min(0.08, Double(length) / 3000.0)
                + (broad > 0 ? 0.05 : 0)
                + (code ? 0.03 : 0)
                + (isPlan ? 0.05 : 0)
            complexity = min(1.0, max(0.74, base + extra))
        }

        return TaskProfile(tier: tier, complexity: complexity, isTechnical: technical, isPlan: isPlan, effortHint: effort)
    }

    /// What a turn asks for: its words, its length and the effort you set, and where the chat stands. A short prompt is only
    /// light when it carries nothing technical ("fix the crash in Foo.swift" is not light for being short). Heavy work lifts
    /// a session at once, in the same chat, but it steps down one tier at a time: a short follow-up ("ja doe maar", "and
    /// the other one?") to a strong turn stays standard, so a hard thread does not fall to a light model between messages.
    static func need(prompt: String, effort: String? = nil, previous: Tier? = nil) -> Tier {
        profile(prompt: prompt, effort: effort, previous: previous).tier
    }

    /// `word` as a whole word or phrase in `text` (which starts and ends with a space).
    private static func contains(_ text: String, _ word: String) -> Bool {
        guard let range = text.range(of: word) else { return false }
        let before = text[text.index(before: range.lowerBound)]
        let after = range.upperBound < text.endIndex ? text[range.upperBound] : " "
        return !before.isLetter && !after.isLetter
    }

    // MARK: Limits

    /// The room the windows leave: critical from 90 % in any window, tight from 70 % or when a window fills clearly
    /// faster than it resets (well ahead of an even pace).
    static func pressure(_ windows: [Window]) -> Pressure {
        var result: Pressure = .relaxed
        for window in windows {
            if window.percent >= 90 { return .critical }
            let ahead = window.elapsed.map { window.percent >= 40 && window.percent > $0 * 100 + 20 } ?? false
            if window.percent >= 70 || ahead { result = .tight }
        }
        return result
    }

    // MARK: Effort

    /// Chooses the matching reasoning effort from `offered` for `task` under `pressure`. Honors an explicit hint while
    /// limits are relaxed; scales effort down when limits are tight or critical. Nil when the model offers no effort levels.
    static func pickEffort(offered: [String], task: TaskProfile, pressure: Pressure) -> String? {
        let sorted = ThinkingPower.sortedEfforts(offered)
        guard !sorted.isEmpty else { return nil }
        if pressure == .relaxed, let hint = task.effortHint, !hint.isEmpty,
           let matched = sorted.first(where: { $0.caseInsensitiveCompare(hint) == .orderedSame }) {
            return matched
        }
        let fraction: Double
        switch pressure {
        case .critical:
            fraction = 0.0
        case .tight:
            fraction = min(task.complexity * 0.48, 0.45)
        case .relaxed:
            switch task.tier {
            case .light: fraction = 0.0
            case .standard: fraction = 0.45
            case .strong: fraction = task.complexity >= 0.92 ? 1.0 : 0.75
            }
        }
        let index = min(sorted.count - 1, max(0, Int((fraction * Double(sorted.count - 1)).rounded())))
        return sorted[index]
    }

    // MARK: Picking

    /// How well a candidate fits `task` within its band (higher is better): monotonic in generation/version and task
    /// affinity, favoring stronger models for standard/strong/technical work and fast modern models for trivial light turns.
    private static func quality(of candidate: Candidate, for task: TaskProfile) -> Double {
        let affinity = taskAffinity(of: candidate, for: task)
        if task.tier == .light && !task.isTechnical && task.complexity < 0.25 {
            let version = min(0.08, ThinkingPower.versionNumber(id: candidate.id, name: candidate.name) * 0.014)
            let family = Double(ThinkingPower.familyWeight(id: candidate.id, name: candidate.name)) * 0.0005
            return version + affinity - family
        }
        return strength(of: candidate) + affinity
    }

    /// The model and effort for a turn, over every candidate. Combines coarse tier fit, limit pressure and session
    /// continuity with fine-grained model strength (family, generation, reasoning depth) and task affinity: while limits
    /// have room, a clearly stronger, newer or better-fitting model wins even if a weaker model has slightly more headroom;
    /// when models are equally strong (or limits tighten), headroom decides. Nil when nothing is allowed.
    static func pick(_ candidates: [Candidate], task: TaskProfile, current: Account? = nil) -> Decision? {
        let rated = candidates.enumerated().map { entry -> (
            index: Int, candidate: Candidate, tier: Tier, pressure: Pressure,
            score: Int, quality: Double, fullest: Double
        ) in
            let tier = tier(of: entry.element)
            let pressure = pressure(entry.element.windows)
            let spare: Tier = pressure == .relaxed ? .strong : pressure == .tight ? .standard : .light
            let score = abs(tier.rawValue - task.tier.rawValue) + 2 * max(0, tier.rawValue - spare.rawValue)
                + (current != nil && !entry.element.runs(on: current) ? 1 : 0)
            let q = quality(of: entry.element, for: task)
            let fullest = entry.element.windows.map(\.percent).max() ?? 0
            return (entry.offset, entry.element, tier, pressure, score, q, fullest)
        }
        let best = rated.min { a, b in
            if a.score != b.score { return a.score < b.score }
            let stayA = current != nil && a.candidate.runs(on: current), stayB = current != nil && b.candidate.runs(on: current)
            if stayA != stayB { return stayA }
            if a.pressure != b.pressure { return a.pressure < b.pressure }
            if a.tier != b.tier { return a.pressure == .relaxed ? a.tier > b.tier : a.tier < b.tier }
            // Under pressure, spare the fuller account first; while relaxed, model strength, version and task affinity win.
            if a.pressure == .relaxed {
                if abs(a.quality - b.quality) > 0.005 { return a.quality > b.quality }
                if a.fullest != b.fullest { return a.fullest < b.fullest }
            } else {
                if a.fullest != b.fullest { return a.fullest < b.fullest }
                if abs(a.quality - b.quality) > 0.005 { return a.quality > b.quality }
            }
            return a.index < b.index
        }
        guard let best else { return nil }
        let effort = pickEffort(offered: best.candidate.efforts, task: task, pressure: best.pressure)
        return Decision(provider: best.candidate.provider, profileID: best.candidate.profileID, model: best.candidate.id,
                        tier: best.tier, need: task.tier, pressure: best.pressure, fullest: best.fullest,
                        effort: effort, complexity: task.complexity, isPlan: task.isPlan)
    }

    /// Backwards-compatible overload: picks using a tier alone.
    static func pick(_ candidates: [Candidate], need: Tier, current: Account? = nil) -> Decision? {
        pick(candidates, task: .forTier(need), current: current)
    }

    /// The models Nook may pick from: the ones you allowed that the agent still offers, or, when you allowed none, every
    /// current model it offers. Models waiting on an agent update and older ones are never picked on their own.
    /// An agent whose models you all untick stores `none`, so Auto leaves it out.
    static func candidates(_ choices: [ModelChoice], allowed: [String], same: (String, String) -> Bool,
                           account: Account? = nil, windows: [Window] = [],
                           efforts: (String) -> [String] = { _ in [] }) -> [Candidate] {
        let usable = choices.filter { !$0.id.isEmpty && !$0.needsUpdate }
        let picked = allowed.isEmpty
            ? usable.filter { !$0.isLegacy }
            : usable.filter { choice in allowed.contains { !$0.isEmpty && same($0, choice.id) } }
        return picked.map {
            Candidate(id: $0.id, name: $0.name, provider: account?.provider ?? .claude, profileID: account?.profileID ?? "",
                      windows: windows, efforts: efforts($0.id))
        }
    }

    /// What Settings stores for an agent of which you allow no model at all.
    static let none = [""]

    /// The key of the reason Nook gives in the session (`auto.reason.*`).
    static func reasonKey(_ decision: Decision) -> String {
        switch decision.pressure {
        case .critical: return "auto.reason.critical"
        case .tight where decision.need > decision.tier: return "auto.reason.tight"
        default:
            if decision.isPlan && decision.tier >= .standard { return "auto.reason.plan" }
            if decision.need == .strong && decision.complexity >= 0.92 && decision.tier == .strong {
                return "auto.reason.strongest"
            }
            return "auto.reason." + String(describing: decision.need)
        }
    }
}
