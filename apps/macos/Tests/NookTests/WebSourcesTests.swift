import XCTest

/// The web pages every agent's web steps looked at (`WebSources`), as the transcript shows them.
final class WebSourcesTests: XCTestCase {
    func testClaudeCodeSearchListsItsLinksWithTitles() throws {
        let output = """
        Web search results for query: "swift regex"

        Links: [{"title":"Swift Regex \\"Builder\\"","url":"https://developer.apple.com/documentation/regexbuilder"},{"title":"Forums","url":"https://forums.swift.org/t/regex/1"}]

        Swift has a **Regex** type since 5.7.

        REMINDER: You MUST include the sources above in your response to the user using markdown hyperlinks.
        """
        let step = try XCTUnwrap(WebSources.step(tool: "WebSearch", input: ["query": "swift regex"], output: output))
        XCTAssertEqual(step.kind, .search)
        XCTAssertEqual(step.query, "swift regex")
        XCTAssertEqual(step.sources.map(\.url.absoluteString),
                       ["https://developer.apple.com/documentation/regexbuilder", "https://forums.swift.org/t/regex/1"])
        XCTAssertEqual(step.sources.first?.title, "Swift Regex \"Builder\"")
        XCTAssertEqual(step.answer, "Swift has a **Regex** type since 5.7.", "the header, the list and the reminder are left out")
    }

    func testAListCutOffHalfwayStillGivesItsWholeEntries() {
        let output = #"Links: [{"title":"A","url":"https://a.example.com/x"},{"title":"B","url":"https://b.exa"#
        XCTAssertEqual(WebSources.results(in: output).map(\.host), ["a.example.com"])
        XCTAssertNil(WebSources.searchAnswer(output))
    }

    func testGeminiNumberedSources() {
        let output = """
        Web search results for "rust async":

        Rust's async is zero-cost [1].

        Sources:
        [1] The Async Book (https://rust-lang.github.io/async-book/)
        [2] Tokio (https://tokio.rs)
        """
        let sources = WebSources.step(tool: "google_web_search", input: ["query": "rust async"], output: output)?.sources ?? []
        XCTAssertEqual(sources.map(\.label), ["The Async Book", "Tokio"])
    }

    func testTitleAndURLPairs() {
        let output = "Title: Exa search\nPublished: 2025\nURL: https://exa.ai/search\n\nTitle: Other\nURL: https://other.dev/"
        XCTAssertEqual(WebSources.results(in: output).map(\.label), ["Exa search", "Other"])
    }

    func testFetchReadsItsPageAndARedirect() throws {
        let output = """
        REDIRECT DETECTED: The URL redirects to a location that was not fetched automatically.

            Original URL: https://developers.openai.com/codex/hooks
            Redirect URL (from the server's Location header — server-supplied, not verified): https://learn.chatgpt.com/docs/hooks
        """
        let step = try XCTUnwrap(WebSources.step(tool: "WebFetch",
                                                 input: ["url": "https://developers.openai.com/codex/hooks", "prompt": "List the hooks"],
                                                 output: output))
        XCTAssertEqual(step.kind, .fetch)
        XCTAssertEqual(step.prompt, "List the hooks")
        XCTAssertEqual(step.sources.map(\.host), ["developers.openai.com", "learn.chatgpt.com"])
        XCTAssertEqual(step.sources.first?.role, .read)
    }

    func testGeminiFetchNamesItsPagesInThePrompt() {
        let sources = WebSources.sources(tool: "web_fetch", input: ["prompt": "Summarize https://a.dev/x and https://b.dev/y."],
                                         output: "ok")
        XCTAssertEqual(sources.map(\.url.absoluteString), ["https://a.dev/x", "https://b.dev/y"])
    }

    func testCodexOpenedPageIsRead() throws {
        let step = try XCTUnwrap(WebSources.step(tool: "web_search",
                                                 input: ["action": ["type": "open_page", "url": "https://docs.rs/serde"]],
                                                 output: nil))
        XCTAssertEqual(step.kind, .fetch)
        XCTAssertEqual(step.sources.map(\.role), [.read])
        let search = try XCTUnwrap(WebSources.step(tool: "web_search", input: ["action": ["type": "search", "query": "serde"]],
                                                   output: nil))
        XCTAssertEqual(search.kind, .search)
        XCTAssertEqual(search.query, "serde")
    }

    func testOtherToolsAreNoWebSteps() {
        XCTAssertNil(WebSources.step(tool: "Bash", input: ["command": "curl https://x.dev"], output: "https://x.dev"))
        XCTAssertTrue(WebSources.isWeb("WebFetch"))
        XCTAssertFalse(WebSources.isWeb("Read"))
    }

    func testAddressesLoseTheSentenceAroundThem() {
        let text = "See https://example.com/a. Or (https://en.wikipedia.org/wiki/Swift_(language)), and <https://x.dev/y>!"
        XCTAssertEqual(WebSources.addresses(in: text).map(\.absoluteString),
                       ["https://example.com/a", "https://en.wikipedia.org/wiki/Swift_(language)", "https://x.dev/y"])
    }

    func testMarkdownLinksKeepTheirWords() {
        let links = WebSources.links(in: "Read [the guide](https://a.dev/guide) and [https://b.dev](https://b.dev).")
        XCTAssertEqual(links.map(\.label), ["the guide", "b.dev"])
    }

    func testATurnPutsReadPagesFirstThenCitedThenFound() {
        let search = [WebSource(url: URL(string: "https://found.dev/a")!, title: "Found"),
                      WebSource(url: URL(string: "https://cited.dev/b")!, title: "Cited")]
        let fetch = [WebSource(url: URL(string: "https://read.dev/c")!, title: nil, role: .read)]
        let sources = WebSources.turn([search, fetch], answer: "As [the docs](https://www.cited.dev/b/) say, and https://new.dev too.")
        XCTAssertEqual(sources.map(\.host), ["read.dev", "cited.dev", "new.dev", "found.dev"])
        XCTAssertEqual(sources.map(\.role), [.read, .cited, .cited, .found])
        XCTAssertEqual(sources[1].title, "Cited", "the search's title stays")
    }

    func testATurnWithoutWebStepsHasNoSources() {
        XCTAssertEqual(WebSources.turn([], answer: "Opened https://github.com/a/b/pull/1"), [])
    }

    func testDisplayShortensAnAddress() throws {
        XCTAssertEqual(WebSources.display(try XCTUnwrap(URL(string: "https://www.github.com/"))), "github.com")
        let long = try XCTUnwrap(URL(string: "https://docs.example.com/" + String(repeating: "segment/", count: 20) + "end"))
        let shown = WebSources.display(long)
        XCTAssertTrue(shown.hasPrefix("docs.example.com/"))
        XCTAssertTrue(shown.hasSuffix("/end"))
        XCTAssertTrue(shown.contains("…"))
    }
}
