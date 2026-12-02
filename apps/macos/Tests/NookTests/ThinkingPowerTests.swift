import XCTest

/// "Thinking power": a place's models with their levels as one row of steps from light to heavy, the meters under the
/// slider, and the bands Auto may pick from.
final class ThinkingPowerTests: XCTestCase {
    private let haiku = ThinkingPower.Model(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", efforts: ["low", "medium", "high"])
    private let sonnet = ThinkingPower.Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", efforts: ["high", "low", "medium"])
    private let opus = ThinkingPower.Model(id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: ["low", "medium", "high"])
    private let fable = ThinkingPower.Model(id: "claude-fable-5-2", name: "Claude Fable 5.2")

    func testStepsGoFromLightToHeavyByBandThenFamily() {
        let steps = ThinkingPower.steps([fable, opus, sonnet, haiku])
        XCTAssertEqual(steps.map(\.base), [haiku.id, haiku.id, haiku.id, sonnet.id, sonnet.id, sonnet.id,
                                           opus.id, opus.id, opus.id, fable.id])
        XCTAssertEqual(steps.map(\.tier), [.light, .light, .light, .standard, .standard, .standard,
                                           .strong, .strong, .strong, .strong])
        XCTAssertEqual(steps[3...5].map(\.effort), ["low", "medium", "high"], "levels lightest first")
        XCTAssertNil(steps[9].effort, "a model without levels is one step")
    }

    func testFamilyWeightReadsWholeWords() {
        XCTAssertEqual(ThinkingPower.familyWeight(id: "gemini-3-flash-lite", name: "Gemini 3 Flash Lite"), 10)
        XCTAssertEqual(ThinkingPower.familyWeight(id: "gpt-5-mini", name: "GPT-5 Mini"), 20)
        XCTAssertEqual(ThinkingPower.familyWeight(id: "gemini-3-flash", name: "Gemini 3 Flash"), 30)
        XCTAssertEqual(ThinkingPower.familyWeight(id: "gemini-3-pro", name: "Gemini 3 Pro"), 50, "Gemini is not mini")
        XCTAssertEqual(ThinkingPower.familyWeight(id: "claude-sonnet", name: ""), 60)
        XCTAssertEqual(ThinkingPower.familyWeight(id: "claude-opus", name: ""), 70)
        XCTAssertEqual(ThinkingPower.familyWeight(id: "claude-mythos", name: ""), 90)
        // Inside the light band the lighter family comes first.
        let steps = ThinkingPower.steps([.init(id: "acme-haiku", name: "Acme Haiku"), .init(id: "acme-nano", name: "Acme Nano"),
                                         .init(id: "acme-flash", name: "Acme Flash")])
        XCTAssertEqual(steps.map(\.model), ["acme-nano", "acme-flash", "acme-haiku"])
    }

    func testAFamilyOfLevelsHasAStepPerMember() {
        let family = ThinkingPower.Model(id: "gemini-3-pro-low", name: "Gemini 3 Pro", efforts: ["low", "high"],
                                         variants: [.init(level: "low", id: "gemini-3-pro-low"), .init(level: "high", id: "gemini-3-pro-high")])
        let steps = ThinkingPower.steps([family])
        XCTAssertEqual(steps.map(\.model), ["gemini-3-pro-low", "gemini-3-pro-high"])
        XCTAssertEqual(steps.map(\.level), ["low", "high"])
        XCTAssertEqual(steps.map(\.effort), [nil, nil], "the level is in the model, not set as effort")
        XCTAssertEqual(steps.map(\.shownLevel), ["low", "high"])
    }

    func testUnknownLevelsComeAfterTheKnownOnesInTheirOwnOrder() {
        XCTAssertEqual(ThinkingPower.sortedEfforts(["turbo", "high", "low", "deep", "low", "max", "minimal"]),
                       ["minimal", "low", "high", "max", "turbo", "deep"])
    }

    func testFindingTheStepInUse() {
        let steps = ThinkingPower.steps([haiku, sonnet, fable])
        XCTAssertEqual(ThinkingPower.stepIndex(steps, model: sonnet.id, effort: "high"), 5)
        XCTAssertEqual(ThinkingPower.stepIndex(steps, model: sonnet.id, effort: nil), 4, "the agent's default: the middle")
        XCTAssertEqual(ThinkingPower.stepIndex(steps, model: sonnet.id, effort: "xhigh"), 4, "a level it does not list")
        XCTAssertEqual(ThinkingPower.stepIndex(steps, model: fable.id, effort: "high"), 6)
        XCTAssertNil(ThinkingPower.stepIndex(steps, model: "unknown", effort: nil))
        XCTAssertNil(ThinkingPower.stepIndex(steps, model: "", effort: nil))
        XCTAssertEqual(ThinkingPower.stepIndex(steps, model: "sonnet", effort: "low",
                                               same: { $0 == $1 || ($0.contains("sonnet") && $1 == "sonnet") }), 3, "an alias")
    }

    func testBandsAndModelStarts() {
        let steps = ThinkingPower.steps([haiku, sonnet, opus, fable])
        XCTAssertEqual(ThinkingPower.tierStarts(steps), [0, 3, 6])
        XCTAssertEqual(ThinkingPower.modelStarts(steps), [0, 3, 6, 9])
        XCTAssertEqual(ThinkingPower.bands(steps).map(\.range), [0...2, 3...5, 6...9])
        XCTAssertEqual(ThinkingPower.middle(of: .strong, in: steps), 7)
        XCTAssertEqual(ThinkingPower.middle(of: .light, in: steps), 1)
        XCTAssertNil(ThinkingPower.middle(of: .light, in: ThinkingPower.steps([fable])))
    }

    func testMetersFollowBandAndLevel() {
        let steps = ThinkingPower.steps([haiku, opus, fable])
        XCTAssertEqual(ThinkingPower.meters(at: 0, in: steps), .init(speed: 5, depth: 1, usage: 1), "light and low")
        XCTAssertEqual(ThinkingPower.meters(at: 1, in: steps), .init(speed: 4, depth: 2, usage: 2))
        XCTAssertEqual(ThinkingPower.meters(at: 5, in: steps), .init(speed: 1, depth: 5, usage: 5), "heavy and high")
        XCTAssertEqual(ThinkingPower.meters(at: 6, in: steps), .init(speed: 2, depth: 4, usage: 4), "one step: the middle")
        let local = ThinkingPower.steps([.init(id: "llama-3-8b", name: "Llama 3 8B", local: true)])
        XCTAssertEqual(ThinkingPower.meters(at: 0, in: local).usage, 0, "free on this Mac")
        XCTAssertEqual(ThinkingPower.usageKey(0), "thinking.usage.0")
        XCTAssertEqual(ThinkingPower.speedKey(9), "thinking.speed.5")
    }

    func testTwoThumbsStayInOrderAndInRange() {
        XCTAssertEqual(ThinkingPower.clampRange(lower: 4, upper: 1, count: 6), 1...4)
        XCTAssertEqual(ThinkingPower.clampRange(lower: -2, upper: 9, count: 6), 0...5)
        XCTAssertEqual(ThinkingPower.clampRange(lower: 1, upper: 2, count: 0), 0...0)
        XCTAssertEqual(ThinkingPower.nearestThumb(0, in: 2...6), .lower)
        XCTAssertEqual(ThinkingPower.nearestThumb(9, in: 2...6), .upper)
        XCTAssertEqual(ThinkingPower.nearestThumb(3, in: 2...6), .lower)
        XCTAssertEqual(ThinkingPower.nearestThumb(4, in: 2...6), .upper, "a tie goes to the upper one")
        XCTAssertEqual(ThinkingPower.nearestThumb(5, in: 2...6), .upper)
    }

    func testAutosBandsAsStepsAndBack() {
        let steps = ThinkingPower.steps([haiku, sonnet, opus].map { ThinkingPower.Model(id: $0.id, name: $0.name) })
        XCTAssertEqual(ThinkingPower.range(of: AutoModel.allTiers, in: steps), 0...2)
        XCTAssertEqual(ThinkingPower.range(of: .standard ... .strong, in: steps), 1...2)
        XCTAssertEqual(ThinkingPower.tiers(of: 0...1, in: steps), .light ... .standard)
        XCTAssertNil(ThinkingPower.tiers(of: 0...7, in: steps))
    }

    func testAutoKeepsToTheAllowedBands() {
        let lite = AutoModel.Candidate(id: "acme-lite", name: "Acme Lite")
        let core = AutoModel.Candidate(id: "acme-core", name: "Acme Core")
        let max = AutoModel.Candidate(id: "acme-max", name: "Acme Max")
        XCTAssertEqual(AutoModel.within([lite, core, max], tiers: AutoModel.allTiers), [lite, core, max])
        XCTAssertEqual(AutoModel.within([lite, core, max], tiers: .standard ... .strong), [core, max])
        XCTAssertEqual(AutoModel.within([lite, core, max], tiers: .light ... .light), [lite])
        XCTAssertEqual(AutoModel.within([core], tiers: .light ... .light), [core], "nothing in range: every candidate stays")
        // A pick within the bands: a light turn gets the lightest allowed model.
        let allowed = AutoModel.within([lite, core, max], tiers: .standard ... .strong)
        XCTAssertEqual(AutoModel.pick(allowed, need: .light)?.model, core.id)
    }

    func testStoredBoundsReadBack() {
        XCTAssertEqual(AutoModel.tiers(stored: []), AutoModel.allTiers)
        XCTAssertEqual(AutoModel.tiers(stored: [2, 1]), AutoModel.Tier.standard ... .strong)
        XCTAssertEqual(AutoModel.tiers(stored: [0, 7]), AutoModel.allTiers, "unreadable bounds: every band")
        XCTAssertEqual(AutoModel.stored(AutoModel.allTiers), [])
        XCTAssertEqual(AutoModel.stored(.light ... .standard), [0, 1])
    }

    func testVersionNumberAndVersionOrdering() {
        XCTAssertEqual(ThinkingPower.versionNumber(id: "claude-opus-5-5", name: "Claude Opus 5.5"), 5.05, accuracy: 0.0001)
        XCTAssertEqual(ThinkingPower.versionNumber(id: "claude-opus-4-6-20251117", name: "Claude Opus 4.6"), 4.06, accuracy: 0.0001)
        XCTAssertEqual(ThinkingPower.versionNumber(id: "gemini-3-pro", name: "Gemini 3 Pro"), 3.0, accuracy: 0.0001)
        XCTAssertEqual(ThinkingPower.versionNumber(id: "llama-3-8b", name: "Llama 3 8B"), 3.0, accuracy: 0.0001)
        XCTAssertEqual(ThinkingPower.versionNumber(id: "custom-model", name: "Custom"), 0)

        let older = ThinkingPower.Model(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6")
        let newer = ThinkingPower.Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5")
        XCTAssertEqual(ThinkingPower.steps([newer, older]).map(\.model), [older.id, newer.id])
    }
}
