import Foundation

/// "Thinking power" in the model picker: every model of a place (an agent or one of its accounts) with every reasoning
/// level it takes, as one row of steps from light to heavy, so one slider walks model and effort together. The bands are
/// `AutoModel.Tier` (fast, balanced, heavy); inside a band lighter families come first. A model whose agent lists one
/// model per level (`ModelVariants`) has a step per member; one with effort levels a step per level; any other one step.
/// The meters (speed, depth, usage) are a rough guide from band and level, not a measurement. Foundation only, so tests
/// can use it.
enum ThinkingPower {
    /// The levels in the order the slider walks them; a level an agent names otherwise comes after these, as it lists them.
    static let effortOrder = ["minimal", "low", "medium", "high", "xhigh", "max", "thinking"]

    /// A model of the place, with what it offers.
    struct Model: Equatable, Sendable {
        /// The id the menu lists it under (a family's first member for an agent that lists a model per level).
        var id: String
        var name: String
        /// The levels set with the effort control; empty when it has none.
        var efforts: [String] = []
        /// The members of its family, ordered by `ModelVariants.order`; empty when it has no siblings.
        var variants: [ModelVariants.Member] = []
        /// Runs on this Mac: costs nothing.
        var local = false
    }

    /// One stop of the slider: the model to run and the effort to set with it.
    struct Step: Equatable, Hashable, Sendable {
        /// The id to run (a family's member for a variant step).
        var model: String
        /// The id the menu lists the model under.
        var base: String
        var name: String
        var tier: AutoModel.Tier
        /// The effort to set; nil for a variant step or a model without levels.
        var effort: String?
        /// The member's level for a variant step ("" is the member without a level); nil otherwise.
        var level: String?
        var local = false

        /// The level this step stands for, whichever way it is set.
        var shownLevel: String? { effort ?? level.flatMap { $0.isEmpty ? nil : $0 } }
    }

    // MARK: Order

    /// A model's weight inside its band: lighter families first. Read from the words of the id and the name, like
    /// `AutoModel.tier` (whole words: "Gemini" is not "mini").
    static func familyWeight(id: String, name: String) -> Int {
        let words = Set((id + " " + name).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let hints: [([String], Int)] = [
            (["lite", "nano"], 10),
            (["mini", "small", "spark", "instant"], 20),
            (["flash"], 30),
            (["haiku"], 40),
            (["fable", "mythos"], 90),
            (["opus"], 70),
            (["max"], 65),
            (["codex"], 62),
            (["sonnet"], 60),
        ]
        return hints.first { $0.0.contains(where: words.contains) }?.1 ?? 50
    }

    /// Generation/version read from a model's name or id ("Claude Opus 5.5" -> 5.05, "claude-opus-4-6-20251117" -> 4.06,
    /// "gemini-3-pro" -> 3.0), ignoring dates (20251117) and parameter/context counts (8b, 200k, 1m). 0 when none.
    static func versionNumber(id: String, name: String) -> Double {
        for source in [name, id] where !source.isEmpty {
            if let v = parseVersion(source) { return v }
        }
        return 0
    }

    // Compiled once: Auto scores every candidate model with these, several times per choice.
    private static let dottedVersion = try? NSRegularExpression(pattern: #"(?<![0-9a-z])([1-9][0-9]?)\.([0-9]{1,2})(?![0-9a-z])"#)
    private static let dashedVersion = try? NSRegularExpression(pattern: #"(?:^|[-_\s])([1-9][0-9]?)-([0-9]{1,2})(?=$|[-_\s])"#)
    private static let generationNumber = try? NSRegularExpression(pattern: #"(?<![0-9a-z.])([1-9][0-9]?)(?![0-9a-z.])"#)

    private static func parseVersion(_ text: String) -> Double? {
        let lower = text.lowercased()
        let ns = lower as NSString
        let full = NSRange(location: 0, length: ns.length)
        // Dotted major.minor ("5.5", "2.5", "5.12"), not followed by parameter/token unit.
        if let rx = dottedVersion,
           let m = rx.firstMatch(in: lower, range: full),
           let major = Int(ns.substring(with: m.range(at: 1))), major <= 20,
           let minor = Int(ns.substring(with: m.range(at: 2))) {
            return Double(major) + Double(minor) / 100.0
        }
        // Dashed major-minor in ids ("claude-opus-5-5", "claude-fable-5-1"), ignoring 4+ digit dates.
        if let rx = dashedVersion,
           let m = rx.firstMatch(in: lower, range: full),
           let major = Int(ns.substring(with: m.range(at: 1))), major <= 20,
           let minor = Int(ns.substring(with: m.range(at: 2))) {
            return Double(major) + Double(minor) / 100.0
        }
        // Standalone generation number ("gemini-3-pro", "gpt-5-mini"), skipping dates and 8b/200k/1m.
        if let rx = generationNumber,
           let m = rx.firstMatch(in: lower, range: full),
           let major = Int(ns.substring(with: m.range(at: 1))), major <= 20 {
            return Double(major)
        }
        return nil
    }

    /// The band of a model, as Auto reads it.
    static func tier(id: String, name: String) -> AutoModel.Tier {
        AutoModel.tier(of: AutoModel.Candidate(id: id, name: name))
    }

    /// `levels` lightest first: the known ones by `effortOrder`, the rest after them in the order given.
    static func sortedEfforts(_ levels: [String]) -> [String] {
        var seen = Set<String>()
        let unique = levels.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let rank = { (level: String) in effortOrder.firstIndex(of: level.lowercased()) ?? effortOrder.count }
        return unique.enumerated().sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Every step of `models`, lightest first.
    static func steps(_ models: [Model]) -> [Step] {
        let rated = models.enumerated().map { entry in
            (offset: entry.offset, model: entry.element, tier: tier(id: entry.element.id, name: entry.element.name),
             weight: familyWeight(id: entry.element.id, name: entry.element.name),
             version: versionNumber(id: entry.element.id, name: entry.element.name))
        }
        let ordered = rated.sorted { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.weight != b.weight { return a.weight < b.weight }
            if a.version != b.version { return a.version < b.version }
            let byName = a.model.name.localizedStandardCompare(b.model.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return a.offset < b.offset
        }
        return ordered.flatMap { entry -> [Step] in
            let model = entry.model
            if model.variants.count > 1 {
                return model.variants.map {
                    Step(model: $0.id, base: model.id, name: model.name, tier: entry.tier, level: $0.level, local: model.local)
                }
            }
            let efforts = sortedEfforts(model.efforts)
            if !efforts.isEmpty {
                return efforts.map {
                    Step(model: model.id, base: model.id, name: model.name, tier: entry.tier, effort: $0, local: model.local)
                }
            }
            return [Step(model: model.id, base: model.id, name: model.name, tier: entry.tier, local: model.local)]
        }
    }

    // MARK: Finding a step

    /// The step of `model` at `effort`: the exact one, else the middle step of that model (its effort is not listed, or
    /// it runs at the agent's default), else nil. `same` says whether two names stand for one model ("opus" and its id).
    static func stepIndex(_ steps: [Step], model: String, effort: String?,
                          same: (String, String) -> Bool = { $0 == $1 }) -> Int? {
        guard !model.isEmpty else { return nil }
        if let exact = steps.firstIndex(where: { same($0.model, model) && $0.effort == effort }) { return exact }
        // A family's member is a step of its own; a model of the menu may also be named by its base id.
        var own = steps.indices.filter { same(steps[$0].model, model) }
        if own.isEmpty { own = steps.indices.filter { same(steps[$0].base, model) } }
        guard !own.isEmpty else { return nil }
        return own[own.count / 2]
    }

    /// Where a new band begins (the first step included).
    static func tierStarts(_ steps: [Step]) -> [Int] {
        steps.indices.filter { $0 == 0 || steps[$0].tier != steps[$0 - 1].tier }
    }

    /// Where a new model begins (the first step included).
    static func modelStarts(_ steps: [Step]) -> [Int] {
        steps.indices.filter { $0 == 0 || steps[$0].base != steps[$0 - 1].base }
    }

    /// Each band with the steps it spans, in order.
    static func bands(_ steps: [Step]) -> [(tier: AutoModel.Tier, range: ClosedRange<Int>)] {
        let starts = tierStarts(steps)
        return starts.enumerated().map { entry in
            let end = entry.offset + 1 < starts.count ? starts[entry.offset + 1] - 1 : steps.count - 1
            return (steps[entry.element].tier, entry.element...end)
        }
    }

    /// The middle step of a band, where a click on its label lands.
    static func middle(of tier: AutoModel.Tier, in steps: [Step]) -> Int? {
        bands(steps).first { $0.tier == tier }.map { $0.range.lowerBound + ($0.range.count - 1) / 2 }
    }

    // MARK: Meters

    /// Speed, depth and usage on a scale of 1 to 5 (usage 0: free, a model on this Mac).
    struct Meters: Equatable, Sendable {
        var speed: Int
        var depth: Int
        var usage: Int
    }

    /// The meters of a step: its band (0...2) plus where it sits among its model's steps (0...2, the middle without
    /// levels). Light and low is fast, shallow and cheap; heavy and high is slow, deep and costly.
    static func meters(at index: Int, in steps: [Step]) -> Meters {
        guard steps.indices.contains(index) else { return Meters(speed: 3, depth: 3, usage: 3) }
        let step = steps[index]
        let own = steps.indices.filter { steps[$0].base == step.base }
        let position = own.firstIndex(of: index) ?? 0
        let effort = own.count > 1 ? Int((Double(position) * 2 / Double(own.count - 1)).rounded()) : 1
        let raw = step.tier.rawValue + effort
        let clamp = { (value: Int) in min(5, max(1, value)) }
        return Meters(speed: clamp(5 - raw), depth: clamp(1 + raw), usage: step.local ? 0 : clamp(1 + raw))
    }

    /// The keys of how a meter reads (`thinking.speed.*`, `thinking.depth.*`, `thinking.usage.*`).
    static func speedKey(_ value: Int) -> String { "thinking.speed.\(min(5, max(1, value)))" }
    static func depthKey(_ value: Int) -> String { "thinking.depth.\(min(5, max(1, value)))" }
    static func usageKey(_ value: Int) -> String { "thinking.usage.\(min(5, max(0, value)))" }

    /// The key of a band's name (`thinking.tier.*`).
    static func tierKey(_ tier: AutoModel.Tier) -> String { "thinking.tier.\(tier)" }

    // MARK: Two thumbs (Auto)

    /// A range of steps whose ends stay in `0..<count` with `lower <= upper`.
    static func clampRange(lower: Int, upper: Int, count: Int) -> ClosedRange<Int> {
        guard count > 0 else { return 0...0 }
        let lo = min(max(lower, 0), count - 1), hi = min(max(upper, 0), count - 1)
        return min(lo, hi)...max(lo, hi)
    }

    enum Thumb: Sendable { case lower, upper }

    /// The thumb a click at `index` moves: the lower one at or below it, the upper one at or above it, else the nearer
    /// one (the upper one on a tie).
    static func nearestThumb(_ index: Int, in range: ClosedRange<Int>) -> Thumb {
        if index < range.lowerBound { return .lower }
        if index > range.upperBound { return .upper }
        return index - range.lowerBound < range.upperBound - index ? .lower : .upper
    }

    /// The steps the bands `tiers` span: what Auto's thumbs show for its stored range. Nil when no step is in it.
    static func range(of tiers: ClosedRange<AutoModel.Tier>, in steps: [Step]) -> ClosedRange<Int>? {
        let inside = steps.indices.filter { tiers.contains(steps[$0].tier) }
        guard let first = inside.first, let last = inside.last else { return nil }
        return first...last
    }

    /// The bands a range of steps reaches: what Auto stores when you move its thumbs.
    static func tiers(of range: ClosedRange<Int>, in steps: [Step]) -> ClosedRange<AutoModel.Tier>? {
        guard steps.indices.contains(range.lowerBound), steps.indices.contains(range.upperBound) else { return nil }
        let lo = steps[range.lowerBound].tier, hi = steps[range.upperBound].tier
        return min(lo, hi)...max(lo, hi)
    }
}

extension AutoModel {
    /// Every band: what Auto may pick from when you set no bounds.
    static let allTiers: ClosedRange<Tier> = .light ... .strong

    /// Stored bounds (`Tier` raw values, lightest and heaviest) as a range of bands: every band when none, or something
    /// unreadable, is stored.
    static func tiers(stored bounds: [Int]) -> ClosedRange<Tier> {
        guard bounds.count == 2, let lo = Tier(rawValue: bounds[0]), let hi = Tier(rawValue: bounds[1]) else { return allTiers }
        return min(lo, hi)...max(lo, hi)
    }

    /// What is stored for a range of bands: nothing for every band, so a setting left alone stays open.
    static func stored(_ tiers: ClosedRange<Tier>) -> [Int] {
        tiers == allTiers ? [] : [tiers.lowerBound.rawValue, tiers.upperBound.rawValue]
    }

    /// The candidates within the bands you allow Auto (Settings, or the two thumbs in the model picker). When none is in
    /// them every candidate stays: a range that leaves nothing would otherwise fall back on the agent's default anyway.
    static func within(_ candidates: [Candidate], tiers: ClosedRange<Tier>) -> [Candidate] {
        guard tiers != allTiers else { return candidates }
        let inside = candidates.filter { tiers.contains(tier(of: $0)) }
        return inside.isEmpty ? candidates : inside
    }
}
