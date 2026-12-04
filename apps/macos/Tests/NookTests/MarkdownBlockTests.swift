import XCTest

final class MarkdownBlockTests: XCTestCase {
    func testChartBlockBecomesAChart() {
        let text = "```chart\n{\"type\":\"bar\",\"data\":[{\"label\":\"a\",\"value\":1},{\"label\":\"b\",\"value\":2}]}\n```"
        guard case .chart(let chart) = MarkdownBlock.parse(text).first else { return XCTFail("no chart") }
        XCTAssertEqual(chart.series.first?.points.count, 2)
    }

    func testPlainCodeKeepsItsLanguage() {
        guard case .code(let language, let code, _) = MarkdownBlock.parse("```swift\nlet a = 1\n```").first else { return XCTFail("no code") }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code, "let a = 1")
    }

    func testFenceNamesItsFile() {
        XCTAssertEqual(MarkdownBlock.fence("swift").language, "swift")
        XCTAssertNil(MarkdownBlock.fence("swift").title)
        XCTAssertEqual(MarkdownBlock.fence(#"ts title="src/App.tsx""#).title, "src/App.tsx")
        XCTAssertEqual(MarkdownBlock.fence(#"ts title="src/App.tsx""#).language, "ts")
        XCTAssertEqual(MarkdownBlock.fence("python file=run.py").title, "run.py")
        let bare = MarkdownBlock.fence("Sources/App.swift")
        XCTAssertEqual(bare.language, "swift")
        XCTAssertEqual(bare.title, "Sources/App.swift")
        XCTAssertEqual(MarkdownBlock.fence("").language, "")
        guard case .code(let language, _, let title) = MarkdownBlock.parse("```TS title='Main.ts'\nlet a = 1\n```").first else {
            return XCTFail("no code")
        }
        XCTAssertEqual(language, "ts")
        XCTAssertEqual(title, "Main.ts", "the file name keeps its case")
    }

    func testDetailsFold() {
        let text = "Before\n\n<details>\n<summary>Full log</summary>\n\n- one\n- two\n</details>\n\nAfter"
        let blocks = MarkdownBlock.parse(text)
        XCTAssertEqual(blocks.count, 3)
        guard case .details(let summary, let body) = blocks[1] else { return XCTFail("no details") }
        XCTAssertEqual(summary, "Full log")
        XCTAssertEqual(body, "- one\n- two")
        guard case .paragraph("After") = blocks[2] else { return XCTFail("text after the fold is lost") }
        guard case .details(let one, let inner) = MarkdownBlock.parse("<details><summary>A</summary>x</details>").first else {
            return XCTFail("one line")
        }
        XCTAssertEqual(one, "A")
        XCTAssertEqual(inner, "x")
        // Still streaming: the fold holds what came so far.
        guard case .details(_, let partial) = MarkdownBlock.parse("<details>\n<summary>S</summary>\nhalf").first else {
            return XCTFail("open fold")
        }
        XCTAssertEqual(partial, "half")
        // A nested fold stays in the body.
        let nested = "<details>\n<summary>Out</summary>\n<details>\n<summary>In</summary>\nx\n</details>\n</details>\nend"
        let parsed = MarkdownBlock.parse(nested)
        guard case .details("Out", let outerBody) = parsed.first else { return XCTFail("nested") }
        XCTAssertTrue(outerBody.contains("<summary>In</summary>"))
        XCTAssertEqual(parsed.count, 2)
    }

    func testImageOnItsOwnLine() {
        guard case .image(let alt, let source) = MarkdownBlock.parse("![Shot](https://example.com/a.png)").first else {
            return XCTFail("no image")
        }
        XCTAssertEqual(alt, "Shot")
        XCTAssertEqual(source, "https://example.com/a.png")
        guard case .image(_, "/tmp/x.png") = MarkdownBlock.parse(#"![](/tmp/x.png "title")"#).first else { return XCTFail("path") }
        guard case .paragraph = MarkdownBlock.parse("![x](javascript:alert(1))").first else { return XCTFail("unsafe scheme") }
        guard case .paragraph = MarkdownBlock.parse("See ![x](https://e.com/a.png) here").first else { return XCTFail("inline") }
    }

    func testQuestionBlock() {
        let text = "```question\n{\"question\":\"Welke?\",\"options\":[\"A\",{\"label\":\"B\"}]}\n```"
        guard case .question(let ask, let options) = MarkdownBlock.parse(text).first else { return XCTFail("no question") }
        XCTAssertEqual(ask, "Welke?")
        XCTAssertEqual(options, ["A", "B"])
    }

    func testTrailingChoicesNeedAQuestion() {
        let asked = MarkdownBlock.parse("Wat wil je?\n\n- Optie een\n- Optie twee")
        XCTAssertEqual(MarkdownBlock.trailingChoices(asked)?.options, ["Optie een", "Optie twee"])
        XCTAssertEqual(MarkdownBlock.trailingChoices(asked)?.question, "Wat wil je?")
        let statement = MarkdownBlock.parse("Dit is gedaan.\n\n- Een\n- Twee")
        XCTAssertNil(MarkdownBlock.trailingChoices(statement))
        let nested = MarkdownBlock.parse("Welke wil je?\n\n- Een\n  - detail\n- Twee")
        XCTAssertNil(MarkdownBlock.trailingChoices(nested))
    }

    func testChoiceSplitsItsBoldLeadFromItsExplanation() {
        let measured = MarkdownBlock.choiceParts("**Meten:** start de build en draai `idle-profile.sh`.")
        XCTAssertEqual(measured.title, "Meten")
        XCTAssertEqual(measured.detail, "start de build en draai `idle-profile.sh`.")
        let colonOutside = MarkdownBlock.choiceParts("**Committen**: eerst de tests")
        XCTAssertEqual(colonOutside.title, "Committen")
        XCTAssertEqual(colonOutside.detail, "eerst de tests")
        let plain = MarkdownBlock.choiceParts("Gewoon doorgaan")
        XCTAssertEqual(plain.title, "Gewoon doorgaan")
        XCTAssertNil(plain.detail)
        XCTAssertNil(MarkdownBlock.choiceParts("**Alleen vet**").detail)
        let emphasis = MarkdownBlock.choiceParts("**Snel** doorgaan zonder tests")
        XCTAssertEqual(emphasis.title, "**Snel** doorgaan zonder tests", "bold without a colon is emphasis, not a title")
        XCTAssertNil(emphasis.detail)
        XCTAssertEqual(MarkdownBlock.choiceParts("**Plan B** - later").title, "Plan B")
    }

    func testNestedListKeepsItsDepth() {
        let text = "- **Update:** main is bijgewerkt:\n  - Sessies tonen voortgang\n  - • Nieuwe tests\n    1. Diep\n- **Build:** geslaagd"
        guard case .list(let items) = MarkdownBlock.parse(text).first else { return XCTFail("no list") }
        XCTAssertEqual(items, [
            MarkdownListItem(level: 0, number: nil, text: "**Update:** main is bijgewerkt:"),
            MarkdownListItem(level: 1, number: nil, text: "Sessies tonen voortgang"),
            MarkdownListItem(level: 1, number: nil, text: "Nieuwe tests"),
            MarkdownListItem(level: 2, number: "1.", text: "Diep"),
            MarkdownListItem(level: 0, number: nil, text: "**Build:** geslaagd")
        ])
    }

    func testNumberedListWithBulletsAndBlankLinesStaysOneList() {
        let text = "1. Eerst\n   - detail\n\n2. Daarna\n   vervolg van de regel\n\nKlaar."
        let blocks = MarkdownBlock.parse(text)
        guard case .list(let items) = blocks.first else { return XCTFail("no list") }
        XCTAssertEqual(items.map(\.level), [0, 1, 0])
        XCTAssertEqual(items.last?.text, "Daarna vervolg van de regel")
        guard case .paragraph("Klaar.") = blocks.last else { return XCTFail("no closing paragraph") }
    }

    func testAgentPullRequestTagBecomesACard() {
        let blocks = MarkdownBlock.parse("Klaar.\n\n<pr-created>https://github.com/IAMichan/Nook/pull/537</pr-created>\n\nTests zijn groen.")
        XCTAssertEqual(blocks.count, 3)
        guard case .pullRequest(let url) = blocks[1] else { return XCTFail("no pull request card") }
        XCTAssertEqual(MarkdownBlock.pullRequestReference(url)?.repo, "IAMichan/Nook")
        XCTAssertEqual(MarkdownBlock.pullRequestReference(url)?.number, 537)
        XCTAssertEqual(MarkdownBlock.pullRequestReference(URL(string: "https://gitlab.com/a/b/-/merge_requests/4")!)?.repo, "a/b")
    }

    func testAgentTagsComeOffInlineButNotInCodeOrHTML() {
        XCTAssertEqual(MarkdownBlock.untag("Zie <pr-created>https://example.com/x</pr-created>."), "Zie <https://example.com/x>.")
        XCTAssertEqual(MarkdownBlock.untag("Druk op <kbd>Cmd</kbd>"), "Druk op <kbd>Cmd</kbd>")
        guard case .code(_, let code, _) = MarkdownBlock.parse("```html\n<my-tag>x</my-tag>\n```").first else { return XCTFail("no code") }
        XCTAssertEqual(code, "<my-tag>x</my-tag>")
    }

    func testCalloutAndTask() {
        XCTAssertEqual(Callout.detect("[!WARNING]\nPas op")?.body, "Pas op")
        XCTAssertEqual(Callout.detect("**Tip:** probeer dit")?.body, "probeer dit")
        XCTAssertNil(Callout.detect("gewone quote"))
        XCTAssertEqual(MarkdownBlock.task("[x] klaar")?.done, true)
    }

    func testTableTurnsIntoAChart() {
        let chart = ChartRescue.chart(fromTable: ["Maand", "Omzet"], rows: [["jan", "10"], ["feb", "20"]], title: "")
        XCTAssertEqual(chart?.series.first?.name, "Omzet")
    }

    func testNamesWithDigitsAreNotTableNumbers() {
        XCTAssertNil(ChartRescue.tableNumber("worktrees/nook/nook-test-183d"))
        XCTAssertNil(ChartRescue.tableNumber("1c58d13"))
        XCTAssertEqual(ChartRescue.tableNumber("568 commits"), 568)
        XCTAssertEqual(ChartRescue.tableNumber("€ 12,50"), 12.5)
        XCTAssertNil(ChartRescue.chart(fromTable: ["Map", "Branch"], rows: [["a", "nook/test-183d"], ["b", "nook/test-dd40"]], title: ""))
    }

    func testCodeSpanWithAWebAddressBecomesALink() {
        XCTAssertEqual(MarkdownBlock.codeLink("http://localhost:8080/")?.absoluteString, "http://localhost:8080/")
        XCTAssertEqual(MarkdownBlock.codeLink("localhost:3000/admin")?.absoluteString, "http://localhost:3000/admin")
        XCTAssertEqual(MarkdownBlock.codeLink("https://example.com")?.absoluteString, "https://example.com")
        XCTAssertNil(MarkdownBlock.codeLink("bettr-finance/assets/css/style.css"))
        XCTAssertNil(MarkdownBlock.codeLink("curl http://localhost:8080"))
        XCTAssertNil(MarkdownBlock.codeLink("localhostname"))
        XCTAssertNil(MarkdownBlock.codeLink("javascript:alert(1)"))
    }

    func testBareWebAddressesInTextLeaveTrailingPunctuationOut() {
        let text = "Open http://localhost:8080/. Or see (https://en.wikipedia.org/wiki/Swift_(programming_language)), done."
        let links = MarkdownBlock.bareLinks(text).map(\.url.absoluteString)
        XCTAssertEqual(links, ["http://localhost:8080/", "https://en.wikipedia.org/wiki/Swift_(programming_language)"])
        XCTAssertTrue(MarkdownBlock.bareLinks("no links here").isEmpty)
    }
}
