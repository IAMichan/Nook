import Foundation

/// What a web page says about itself for a link's card in a chat, read the quick way: a video site's oEmbed answer (a
/// small JSON), else the `<head>` of the page with its Open Graph and Twitter tags. Both take a fraction of the time
/// `LPMetadataProvider` takes, which loads the whole page as a browser would; that one is only asked when these say
/// nothing (`ChatLinkPreviews`). The same for every chat app.
enum LinkMetadata {
    /// A page's title and the address of its picture, as far as it says.
    struct Page: Equatable, Codable {
        var title: String?
        var image: URL?

        var isEmpty: Bool { (title ?? "").isEmpty && image == nil }
    }

    /// How much of a page is read at most while looking for its `<head>`: the tags are near the top.
    static let headBytes = 512 * 1024

    // MARK: Video sites

    /// The video's id of a YouTube link (a watch page, a short, an embed, a live stream, a youtu.be link), else nil.
    static func youTubeID(_ url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        let parts = url.path.split(separator: "/").map(String.init)
        var id: String?
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            id = parts.first
        } else if ["youtube.com", "youtube-nocookie.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            if parts.first == "watch" {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            } else if parts.count >= 2, ["shorts", "embed", "live", "v"].contains(parts[0]) {
                id = parts[1]
            }
        }
        guard let id, id.count == 11, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return id
    }

    /// A YouTube video's own picture, which needs no request to find: the 480-pixel one every video has.
    static func youTubeThumbnail(_ url: URL) -> URL? {
        youTubeID(url).flatMap { URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") }
    }

    /// Where a site answers what a link of it shows (oEmbed): YouTube, Vimeo, TikTok, Spotify, SoundCloud. Nil for any
    /// other site, which is read from its page.
    static func oEmbed(_ url: URL) -> URL? {
        let host = (url.host ?? "").lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        let endpoint: String
        if youTubeID(url) != nil {
            endpoint = "https://www.youtube.com/oembed?format=json&url="
        } else if on("vimeo.com") {
            endpoint = "https://vimeo.com/api/oembed.json?url="
        } else if on("tiktok.com") {
            endpoint = "https://www.tiktok.com/oembed?url="
        } else if on("spotify.com") {
            endpoint = "https://open.spotify.com/oembed?url="
        } else if on("soundcloud.com") {
            endpoint = "https://soundcloud.com/oembed?format=json&url="
        } else {
            return nil
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#")
        guard let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: endpoint + encoded)
    }

    /// The title and picture in an oEmbed answer.
    static func parseOEmbed(_ data: Data) -> Page {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return Page() }
        let title = (json["title"] as? String).map(clean)
        let image = (json["thumbnail_url"] as? String).flatMap(URL.init(string:)).flatMap(web)
        return Page(title: title?.isEmpty == true ? nil : title, image: image)
    }

    // MARK: Pages

    /// Whether `data` holds the whole `<head>` already (or the page's body started): reading further adds nothing.
    static func hasHead(_ data: Data) -> Bool {
        for marker in ["</head", "</HEAD", "<body", "<BODY"] where data.range(of: Data(marker.utf8)) != nil { return true }
        return false
    }

    /// Whether a link landed on a cookie or consent wall instead of its page (`myprivacy.dpgmedia.nl`,
    /// `consent.youtube.com`, Yahoo's `guce`): its title and picture are the wall's, not the page's.
    static func isConsentWall(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let first = host.split(separator: ".").first.map(String.init) ?? ""
        let path = url.path.lowercased()
        return ["consent", "myprivacy", "privacy", "gdpr", "cmp", "guce"].contains(first)
            || path.hasPrefix("/consent") || path.contains("/privacy-gate") || path.hasPrefix("/collectconsent")
    }

    /// The text of a page's first bytes as UTF-8: a character cut off at the end, or a byte that is none, becomes a
    /// replacement character instead of losing the whole text.
    static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// The title and picture a page's `<head>` names: Open Graph first, then Twitter's tags, then the `<title>` and
    /// `image_src`. A picture's address relative to the page is made whole against `base`.
    static func parse(_ html: String, base: URL) -> Page {
        // Only the head: a page's body can name other pages' pictures and titles.
        let head: Substring
        if let end = html.range(of: "</head", options: .caseInsensitive) ?? html.range(of: "<body", options: .caseInsensitive) {
            head = html[..<end.lowerBound]
        } else {
            head = html[...]
        }
        var meta: [String: String] = [:]
        var imageSource: String?
        for tag in tags(in: head) {
            let attributes = self.attributes(tag.attributes)
            if tag.name == "meta" {
                guard let key = (attributes["property"] ?? attributes["name"] ?? attributes["itemprop"])?.lowercased(),
                      let content = attributes["content"], meta[key] == nil else { continue }
                meta[key] = content
            } else if tag.name == "link", imageSource == nil,
                      attributes["rel"]?.lowercased().split(separator: " ").contains("image_src") == true {
                imageSource = attributes["href"]
            }
        }
        let titleTag = head.range(of: "<title", options: .caseInsensitive).flatMap { start -> String? in
            guard let open = head[start.upperBound...].firstIndex(of: ">"),
                  let close = head[open...].range(of: "</title", options: .caseInsensitive) else { return nil }
            return String(head[head.index(after: open)..<close.lowerBound])
        }
        let title = [meta["og:title"], meta["twitter:title"], titleTag, meta["title"]]
            .compactMap { $0.map(clean) }
            .first { !$0.isEmpty }
        let image = [meta["og:image:secure_url"], meta["og:image:url"], meta["og:image"], meta["twitter:image"],
                     meta["twitter:image:src"], meta["image"], imageSource]
            .compactMap { $0 }
            .lazy
            .compactMap { URL(string: decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base) }
            .compactMap { web($0.absoluteURL) }
            .first
        return Page(title: title, image: image)
    }

    /// The `<meta …>` and `<link …>` tags of `html`, with the text of their attributes.
    private static func tags(in html: Substring) -> [(name: String, attributes: Substring)] {
        var found: [(String, Substring)] = []
        var rest = html[...]
        while let open = rest.firstIndex(of: "<") {
            let after = rest.index(after: open)
            guard let close = rest[after...].firstIndex(of: ">") else { break }
            let inside = rest[after..<close]
            let name = inside.prefix { $0.isLetter }.lowercased()
            if name == "meta" || name == "link" { found.append((name, inside.dropFirst(name.count))) }
            rest = rest[rest.index(after: close)...]
        }
        return found
    }

    /// A tag's attributes by their name, lowercased, with their values' entities decoded.
    private static func attributes(_ text: Substring) -> [String: String] {
        var result: [String: String] = [:]
        var index = text.startIndex
        func skipSpace() { while index < text.endIndex, text[index].isWhitespace || text[index] == "/" { index = text.index(after: index) } }
        while true {
            skipSpace()
            guard index < text.endIndex else { break }
            let nameStart = index
            while index < text.endIndex, !text[index].isWhitespace, text[index] != "=", text[index] != "/" {
                index = text.index(after: index)
            }
            let name = text[nameStart..<index].lowercased()
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            guard index < text.endIndex, text[index] == "=" else {
                if !name.isEmpty { result[name] = "" }
                if nameStart == index { index = text.index(after: index) }
                continue
            }
            index = text.index(after: index)
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            guard index < text.endIndex else { break }
            let value: Substring
            if text[index] == "\"" || text[index] == "'" {
                let quote = text[index]
                let start = text.index(after: index)
                let end = text[start...].firstIndex(of: quote) ?? text.endIndex
                value = text[start..<end]
                index = end < text.endIndex ? text.index(after: end) : end
            } else {
                let start = index
                while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
                value = text[start..<index]
            }
            if !name.isEmpty, result[name] == nil { result[name] = decodeEntities(String(value)) }
        }
        return result
    }

    /// A title as a card shows it: entities decoded, on one line, without the spaces around it.
    private static func clean(_ text: String) -> String {
        decodeEntities(text)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—",
        "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "middot": "·", "bull": "•",
    ]

    /// `&amp;`, `&#39;`, `&#x27;` and the other entities pages write in their tags, as the characters they stand for.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let after = rest.index(after: amp)
            if let semi = rest[after...].prefix(10).firstIndex(of: ";") {
                let entity = rest[after..<semi]
                var character: String?
                if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                    character = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if entity.hasPrefix("#") {
                    character = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    character = named[entity.lowercased()]
                }
                if let character {
                    result += character
                    rest = rest[rest.index(after: semi)...]
                    continue
                }
            }
            result += "&"
            rest = rest[after...]
        }
        return result + rest
    }

    /// The address when it is a web one (http or https); a page may name a `data:` picture or a relative path gone wrong.
    private static func web(_ url: URL) -> URL? {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil ? url : nil
    }

    /// The same short name for the same text on every launch (FNV-1a; `hashValue` changes per launch), for files kept
    /// under a web address.
    static func stableKey(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
