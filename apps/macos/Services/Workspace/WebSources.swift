import Foundation

// The web pages a coding agent looked at, read out of its web steps, the same for every agent: Claude Code's WebSearch
// (`Links: [{"title":…,"url":…}]`) and WebFetch (`url`), Codex's web search (its `action`: a search, an opened page, a
// find in a page), Gemini CLI's google_web_search (`[1] Title (https://…)` under "Sources:") and web_fetch (the URLs in
// its prompt), OpenCode's and other agents' search results (`Title: …` / `URL: …`, Markdown links, bare addresses).
// The transcript shows them as pages you can open: under a web step, and for a whole turn under its answer.
//
// Foundation only, so the tests read every agent's output without a view.

/// One web page an agent found, read or cited.
struct WebSource: Identifiable, Equatable, Hashable, Sendable {
    enum Role: Int, Comparable, Sendable {
        /// The agent opened and read the page (a fetch, an opened page).
        case read
        /// The answer links the page.
        case cited
        /// A search turned it up.
        case found

        static func < (lhs: Role, rhs: Role) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let url: URL
    /// The page's title as the search or the answer named it; nil when nothing named it.
    var title: String?
    var role: Role = .found

    var id: String { url.absoluteString }

    /// "docs.github.com": the host without "www.".
    var host: String { WebSources.host(url) }

    /// What the page is called: its title, else its address without the scheme ("github.com/org/repo").
    var label: String { title.flatMap { $0.isEmpty ? nil : $0 } ?? WebSources.display(url) }
}

/// A web step of the agent, as the transcript shows it opened: what it asked, the pages, and what came back in words.
struct WebStep: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case search, fetch }

    var kind: Kind
    /// The search query, or (for a fetch) nil.
    var query: String?
    /// What the agent asked about the page it fetched (Claude Code's WebFetch `prompt`).
    var prompt: String?
    /// The results of a search, or the page a fetch read (a redirect's target after it).
    var sources: [WebSource]
    /// What the tool said back in words: a search's summary or a fetch's answer, without the list of links.
    var answer: String?
}

enum WebSources {
    // MARK: One step

    /// The web step a tool call is, read from its name, input and output; nil for a tool that is not a web search or fetch.
    static func step(tool: String, input: [String: Any], output: String?) -> WebStep? {
        let kind = CanonicalTool.kind(tool)
        let action = input["action"] as? [String: Any] ?? [:]
        switch kind {
        case .webSearch:
            // Codex's web search may open a page or look in one instead of searching (`action.type`).
            let opened = string(action["url"]).flatMap(webURL)
            let query = string(input["query"]) ?? string(action["query"])
                ?? (action["queries"] as? [String])?.first(where: { !$0.isEmpty })
            var sources = results(in: output ?? "")
            if let opened { sources.insert(WebSource(url: opened, title: nil, role: .read), at: 0) }
            return WebStep(kind: opened != nil && query == nil ? .fetch : .search, query: query, prompt: string(action["pattern"]),
                           sources: unique(sources), answer: searchAnswer(output))
        case .webFetch:
            var sources: [WebSource] = []
            if let url = string(input["url"]).flatMap(webURL) ?? string(input["uri"]).flatMap(webURL) {
                sources.append(WebSource(url: url, title: nil, role: .read))
            }
            let prompt = string(input["prompt"])
            // Gemini CLI's web_fetch names its pages inside the prompt.
            if sources.isEmpty, let prompt {
                sources = addresses(in: prompt).map { WebSource(url: $0, title: nil, role: .read) }
            }
            if let redirect = output.flatMap(redirect) { sources.append(WebSource(url: redirect, title: nil, role: .found)) }
            let fetchedOnly = sources.count == 1 && prompt.map { addresses(in: $0).count == 1 } == true
            return WebStep(kind: .fetch, query: nil, prompt: fetchedOnly ? nil : prompt, sources: unique(sources),
                           answer: output.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
        default:
            return nil
        }
    }

    /// The pages a step looked at, for a turn's sources: what it read, and what a search found.
    static func sources(tool: String, input: [String: Any], output: String?) -> [WebSource] {
        step(tool: tool, input: input, output: output)?.sources ?? []
    }

    /// Whether the tool is a web step, by name alone: cheaper than `step` where most calls are something else.
    static func isWeb(_ tool: String) -> Bool {
        let kind = CanonicalTool.kind(tool)
        return kind == .webSearch || kind == .webFetch
    }

    // MARK: A turn

    /// The pages of a turn, for the sources under its answer: the ones it read first, then the ones the answer links,
    /// then what its searches found; each page once, in the order the agent came to it. Links in the answer count only
    /// when the turn went on the web, so an answer that links a pull request alone gets no sources line.
    static func turn(_ steps: [[WebSource]], answer: String?) -> [WebSource] {
        let looked = steps.flatMap { $0 }
        guard !looked.isEmpty else { return [] }
        let cited = answer.map(links(in:)) ?? []
        let citedKeys = Set(cited.map { key($0.url) })
        var merged: [String: WebSource] = [:]
        var order: [String] = []
        func add(_ source: WebSource) {
            let id = key(source.url)
            var next = source
            if citedKeys.contains(id), next.role == .found { next.role = .cited }
            if var known = merged[id] {
                known.role = min(known.role, next.role)
                if known.title == nil { known.title = next.title }
                merged[id] = known
            } else {
                merged[id] = next
                order.append(id)
            }
        }
        looked.forEach(add)
        cited.forEach { add(WebSource(url: $0.url, title: $0.title, role: .cited)) }
        let ranked = order.enumerated().compactMap { index, id in merged[id].map { (index, $0) } }
        return ranked.sorted { ($0.1.role, $0.0) < ($1.1.role, $1.0) }.map(\.1)
    }

    // MARK: Reading text

    /// The pages a search's output lists, with their titles: Claude Code's `Links:` JSON, Gemini CLI's numbered sources,
    /// `Title:`/`URL:` pairs, Markdown links, then any other address in it.
    static func results(in text: String) -> [WebSource] {
        guard text.contains("http") else { return [] }
        var found: [WebSource] = []
        // Claude Code: `Links: [{"title":"…","url":"…"}, …]`, also when the output was cut off inside the list.
        for match in matches(claudeLink, in: text) {
            guard let url = decoded(match[2]).flatMap(webURL) else { continue }
            found.append(WebSource(url: url, title: decoded(match[1]).map(clean)))
        }
        // Gemini CLI: "[1] Title (https://…)".
        for match in matches(numbered, in: text) {
            guard let url = webURL(match[2]) else { continue }
            found.append(WebSource(url: url, title: clean(match[1])))
        }
        // Exa and others: "Title: …" with "URL: …" on one of the next lines.
        for match in matches(titledURL, in: text) {
            guard let url = webURL(match[2]) else { continue }
            found.append(WebSource(url: url, title: clean(match[1])))
        }
        // Past Claude Code's list only its words are read: a list cut off halfway ends in half an address.
        found += text.contains("Links: [") ? (searchAnswer(text).map(links(in:)) ?? []) : links(in: text)
        return unique(found)
    }

    /// The links in Markdown text, with the words they are on, then its bare addresses; each once.
    static func links(in text: String) -> [WebSource] {
        guard text.contains("http") else { return [] }
        var found: [WebSource] = []
        for match in matches(markdownLink, in: text) {
            guard let url = webURL(match[2]) else { continue }
            let title = clean(match[1])
            // "[https://x.y](https://x.y)" names nothing more than its address.
            found.append(WebSource(url: url, title: title.hasPrefix("http") ? nil : title))
        }
        found += addresses(in: text).map { WebSource(url: $0, title: nil) }
        return unique(found)
    }

    /// Every web address in a text, in order, each once, without the punctuation that ends a sentence around it.
    static func addresses(in text: String) -> [URL] {
        guard text.contains("http") else { return [] }
        var seen: Set<String> = []
        var found: [URL] = []
        for match in matches(bareURL, in: text) {
            guard let url = webURL(trimmed(match[0])), seen.insert(key(url)).inserted else { continue }
            found.append(url)
        }
        return found
    }

    /// Where each web address in a text stands (UTF-16 ranges, the sentence's punctuation left out), for making it a link.
    static func addressRanges(in text: String) -> [(range: NSRange, url: URL)] {
        guard text.contains("http"), let regex = bareURL else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let raw = ns.substring(with: match.range)
            let kept = trimmed(raw)
            guard let url = webURL(kept) else { return nil }
            return (NSRange(location: match.range.location, length: (kept as NSString).length), url)
        }
    }

    /// The address a fetch was sent on to ("Redirect URL: https://…"), when it did not follow it.
    static func redirect(_ output: String) -> URL? {
        guard output.contains("REDIRECT") || output.lowercased().contains("redirect url") else { return nil }
        return matches(redirectLine, in: output).first.flatMap { webURL(trimmed($0[1])) }
    }

    /// A search's output in words: Claude Code's header line and `Links:` list taken out; nil when nothing else is left.
    static func searchAnswer(_ output: String?) -> String? {
        guard var text = output else { return nil }
        if text.hasPrefix("Web search results for query:"), let end = text.firstIndex(of: "\n") {
            text = String(text[end...])
        }
        if let start = text.range(of: "Links: [") {
            // The list ends at the first "]" that closes it: the line it ends on.
            let rest = text[start.upperBound...]
            if let close = rest.range(of: "}]") {
                text.removeSubrange(start.lowerBound..<close.upperBound)
            } else {
                text.removeSubrange(start.lowerBound...)
            }
        }
        // Claude Code reminds the model to cite its sources; that line is for the model, not for you.
        text = text.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("REMINDER: You MUST include the sources") }
            .joined(separator: "\n")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Showing an address

    static func host(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// An address to read: no scheme, no "www.", no trailing slash, a long path cut in the middle ("github.com/a/…/z").
    static func display(_ url: URL, limit: Int = 60) -> String {
        var path = url.path
        if path == "/" { path = "" }
        var text = host(url) + path
        if let query = url.query, !query.isEmpty { text += "?" + query }
        if text.hasSuffix("/") { text.removeLast() }
        guard text.count > limit else { return text }
        let head = text.prefix(limit / 2)
        let tail = text.suffix(limit / 2 - 1)
        return head + "…" + tail
    }

    /// The same page whatever its fragment, scheme case, "www." or trailing slash says.
    static func key(_ url: URL) -> String {
        var text = host(url) + url.path
        if text.hasSuffix("/") { text.removeLast() }
        if let query = url.query, !query.isEmpty { text += "?" + query }
        return text.lowercased()
    }

    /// A web address (http or https, with a host); nil for anything else.
    static func webURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://"),
              let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? ""),
              let host = url.host, host.contains(".") || host == "localhost" else { return nil }
        return url
    }

    // MARK: Helpers

    private static func unique(_ sources: [WebSource]) -> [WebSource] {
        var index: [String: Int] = [:]
        var result: [WebSource] = []
        for source in sources {
            let id = key(source.url)
            if let at = index[id] {
                if result[at].title == nil { result[at].title = source.title }
                result[at].role = min(result[at].role, source.role)
            } else {
                index[id] = result.count
                result.append(source)
            }
        }
        return result
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A title on one line, without Markdown's emphasis around it.
    private static func clean(_ title: String) -> String {
        title.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_` ").union(.whitespaces))
    }

    /// A JSON string's content ("a \"b\"" → a "b").
    private static func decoded(_ body: String) -> String? {
        guard body.contains("\\") else { return body }
        guard let data = ("\"" + body + "\"").data(using: .utf8),
              let text = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String else { return body }
        return text
    }

    /// An address without what ends the sentence around it: a full stop, a comma, a closing bracket it did not open.
    private static func trimmed(_ raw: String) -> String {
        var text = raw
        while let last = text.last {
            if ".,;:!?'\"*_>".contains(last) {
                text.removeLast()
            } else if last == ")" && text.filter({ $0 == "(" }).count < text.filter({ $0 == ")" }).count {
                text.removeLast()
            } else if last == "]" && text.filter({ $0 == "[" }).count < text.filter({ $0 == "]" }).count {
                text.removeLast()
            } else {
                break
            }
        }
        return text
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> [[String]] {
        guard let regex else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
        }
    }

    private static let claudeLink = try? NSRegularExpression(
        pattern: #"\{\s*"title"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,\s*"url"\s*:\s*"((?:[^"\\]|\\.)*)"\s*\}"#)
    private static let numbered = try? NSRegularExpression(
        pattern: #"(?m)^\s*\[\d+\]\s+(.+?)\s+\((https?://[^\s)]+)\)\s*$"#)
    private static let titledURL = try? NSRegularExpression(
        pattern: #"(?m)^\s*Title:\s*(.+?)\s*\n(?:[^\n]*\n){0,2}?\s*URL:\s*(https?://\S+)"#)
    private static let markdownLink = try? NSRegularExpression(
        pattern: #"\[([^\]\n]{1,300})\]\((https?://[^\s)]+(?:\([^\s)]*\)[^\s)]*)*)\)"#)
    private static let bareURL = try? NSRegularExpression(pattern: #"https?://[^\s<>"'`\\|{}^\[\]]+"#, options: [.caseInsensitive])
    private static let redirectLine = try? NSRegularExpression(
        pattern: #"(?im)^\s*Redirect URL[^:\n]*:\s*(https?://\S+)"#)
}
