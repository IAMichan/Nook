import XCTest

/// Where a Double Tap request goes (`DoubleTapLogic.route`), and that its prompts fit the brain they go to.
final class DoubleTapRouteTests: XCTestCase {
    private let selection: DoubleTapScene = {
        var scene = DoubleTapScene(bundleID: "com.microsoft.Word", focus: .text,
                                   selection: "Ik kom morgen iets later binnen want de trein rijdt niet.")
        scene.focusEmpty = false
        return scene
    }()
    private let replyBox = DoubleTapScene(bundleID: "net.whatsapp.WhatsApp", focus: .text)
    private let window = DoubleTapScene(bundleID: "com.apple.Preview", focus: .none)

    // MARK: Words decide first

    func testTheWordsOfTheRequestDecideFirst() {
        XCTAssertEqual(DoubleTapLogic.route("punt 5 moet dit worden", scene: nil), .edit)
        XCTAssertEqual(DoubleTapLogic.route("vul het formulier in", scene: nil), .fill)
        XCTAssertEqual(DoubleTapLogic.route("schrijf een sollicitatiebrief", scene: nil), .write)
        XCTAssertEqual(DoubleTapLogic.route("zet dit in mijn agenda", scene: nil), .ask)
    }

    // MARK: A selection

    func testAChangeOfTheSelectionRewritesIt() {
        for request in ["korter", "maak dit korter", "in het Engels", "formeler graag", "fix the typos",
                        "make it friendlier", "kun je dit zakelijker maken?", "auf Deutsch", "en español"] {
            XCTAssertEqual(DoubleTapLogic.route(request, scene: selection), .write, request)
        }
    }

    func testWithoutASelectionAChangeIsNotTyped() {
        XCTAssertEqual(DoubleTapLogic.route("korter", scene: window), .ask)
        XCTAssertEqual(DoubleTapLogic.route("korter", scene: nil), .ask)
    }

    func testAQuestionAboutTheSelectionGoesToTheChat() {
        XCTAssertEqual(DoubleTapLogic.route("wat betekent dit?", scene: selection), .ask)
        XCTAssertEqual(DoubleTapLogic.route("is dit beter Engels?", scene: selection), .ask)
        XCTAssertEqual(DoubleTapLogic.route("zet dit in mijn agenda", scene: selection), .ask)
    }

    // MARK: A reply box

    func testWhatToSayInAnEmptyReplyBoxIsTheReply() {
        for request in ["zeg dat ik morgen kom", "ja graag, om drie uur", "bedank haar voor de uitnodiging",
                        "tell him I'll be late", "sag ihr, dass ich komme"] {
            XCTAssertEqual(DoubleTapLogic.route(request, scene: replyBox), .write, request)
        }
    }

    func testAQuestionInAReplyBoxIsAnswered() {
        XCTAssertEqual(DoubleTapLogic.route("Hoe kunnen we hier als Infaris goed op reageren?", scene: replyBox), .ask)
        XCTAssertEqual(DoubleTapLogic.route("wie is dit?", scene: replyBox), .ask)
    }

    func testWhatToSayOutsideAReplyBoxIsNotTyped() {
        var document = DoubleTapScene(bundleID: "com.microsoft.Word", focus: .text)
        document.focusEmpty = false
        XCTAssertEqual(DoubleTapLogic.route("zeg dat ik morgen kom", scene: document), .ask)
        var filled = replyBox
        filled.focusEmpty = false
        XCTAssertEqual(DoubleTapLogic.route("zeg dat ik morgen kom", scene: filled), .ask)
    }

    func testABlockedAppOrAWebAddressIsNeverTyped() {
        var blocked = selection
        blocked.blocked = true
        XCTAssertEqual(DoubleTapLogic.route("korter", scene: blocked), .ask)
        XCTAssertEqual(DoubleTapLogic.route("korter op bol.com", scene: selection), .ask)
    }

    // MARK: What fits

    func testAPromptForAppleIntelligenceFitsItsContext() {
        let budget = DoubleTapLogic.promptBudget(contextTokens: 4_096, outputTokens: 700,
                                                 systemChars: DoubleTapLogic.writeSystem.count)
        XCTAssertLessThan(budget + DoubleTapLogic.writeSystem.count, (4_096 - 700) * 3, "fits at ~3 characters a token")
        let long = String(repeating: "Dit is een zin in een lang document. ", count: 600)
        let facts = (1...30).map { "Een feit over de gebruiker met wat tekst erbij, nummer \($0)." }
        let prompt = DoubleTapLogic.writePrompt(request: "schrijf een conclusie", app: "Word", window: "Rapport",
                                                before: long, after: long, selected: "", facts: facts, screen: long,
                                                budget: budget)
        XCTAssertLessThanOrEqual(prompt.count, budget + 200)
        XCTAssertTrue(prompt.contains("schrijf een conclusie"))
        XCTAssertTrue(prompt.contains("nummer 1."), "the strongest facts stay")
    }

    func testAFormPromptFitsASmallBrain() {
        let budget = DoubleTapLogic.promptBudget(contextTokens: 4_096, outputTokens: 700,
                                                 systemChars: DoubleTapLogic.system.count)
        let fields = (1...20).map { DoubleTapField(id: $0, role: "field", label: "Veld \($0)", value: "", focused: $0 == 1) }
        let form = String(repeating: "Een vraag op het formulier die uitlegt wat er in moet. ", count: 300)
        let screen = String(repeating: "Tekst op het scherm. ", count: 600)
        let prompt = DoubleTapLogic.prompt(app: "Safari", window: "Aanmelden", fields: fields, facts: ["Naam: Sam"],
                                           screen: screen, request: "vul in", form: form, budget: budget)
        XCTAssertLessThanOrEqual(prompt.count, budget + 200)
        XCTAssertTrue(prompt.contains("[20] field"), "every field is offered")
        XCTAssertTrue(prompt.contains("Naam: Sam"))
    }

    func testAnEditPromptKeepsTheDocumentFirst() {
        let budget = DoubleTapLogic.promptBudget(contextTokens: 4_096, outputTokens: 700,
                                                 systemChars: DoubleTapLogic.editSystem.count)
        let document = String(repeating: "Een alinea van het document. ", count: 1_000)
        let prompt = DoubleTapLogic.editPrompt(request: "maak de laatste alinea korter", app: "Pages", window: "", document: document,
                                               cursor: NSRange(location: 100, length: 0), clipboard: "", facts: [],
                                               screen: String(repeating: "x", count: 10_000), budget: budget)
        XCTAssertLessThanOrEqual(prompt.count, budget + 400)
        XCTAssertTrue(prompt.contains("Een alinea van het document."))
    }

    func testALargeBrainKeepsTheFullPrompt() {
        let screen = String(repeating: "a", count: 3_000)
        let unlimited = DoubleTapLogic.writePrompt(request: "write", app: "Mail", window: "", before: "", after: "",
                                                   selected: "", facts: [], screen: screen)
        let cloud = DoubleTapLogic.writePrompt(request: "write", app: "Mail", window: "", before: "", after: "",
                                               selected: "", facts: [], screen: screen,
                                               budget: DoubleTapLogic.promptBudget(contextTokens: 120_000, outputTokens: 8_192,
                                                                                   systemChars: 1_500))
        XCTAssertEqual(unlimited, cloud)
    }

    func testFactsAreKeptStrongestFirstWithinTheirShare() {
        XCTAssertEqual(DoubleTapLogic.fittedFacts(["aaaa", "bbbb", "cccc"], limit: 15), ["aaaa", "bbbb"])
        XCTAssertEqual(DoubleTapLogic.fittedFacts(["aaaa"], limit: 2), [])
    }

    func testTheWindowTextShrinksForASmallBrain() {
        let text = DoubleTapLogic.windowText(shown: String(repeating: "a", count: 9_000), recognized: "", limit: 1_000)
        XCTAssertLessThan(text.count, 1_100)
    }
}
