import Foundation

/// A mail an answer wrote for the user to send: shown as a mail card (From, To, Cc, Bcc, Subject and the text) instead of
/// a block of text, so the user can fill in what is missing and send it, or open it in Mail.
///
/// An agent writes it as a ```mail block: header lines (`To:`, `Cc:`, `Bcc:`, `Subject:`, `From:`, also in the five app
/// languages), a blank line, then the text. A quoted draft (`> Hi Jan, … > Regards,`) becomes one too, with the
/// headers it has, so a mail written as a plain quote still gets the card, and so does a quote under a list of headers
/// (`- **To:** …`, `- **Subject:** …`, `- **Text:**`).
///
/// A `Draft:` header holds the link of a draft the agent already saved in the user's mailbox (through a connector): the
/// card then shows that draft and opens it, instead of sending a second, new mail.
struct MailTemplate: Equatable, Hashable {
    var from = ""
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    /// The link of the saved draft this mail is, as written (`Draft: https://…`); empty for a mail still to send.
    var draft = ""

    /// The saved draft to open: an http(s) link only.
    var draftURL: URL? {
        guard let url = URL(string: draft), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil else { return nil }
        return url
    }

    /// The fence languages that hold a mail.
    static let languages: Set<String> = ["mail", "email", "e-mail", "eml"]

    private enum Header { case from, to, cc, bcc, subject, draft }

    /// Header names, lowercased, in English, Dutch, German, French and Spanish.
    private static let headers: [String: Header] = [
        "from": .from, "van": .from, "von": .from, "de": .from, "sender": .from, "afzender": .from,
        "to": .to, "aan": .to, "an": .to, "à": .to, "a": .to, "para": .to, "recipient": .to, "recipients": .to,
        "ontvanger": .to, "ontvangers": .to, "destinataire": .to, "destinataires": .to, "empfänger": .to,
        "cc": .cc, "kopie": .cc, "copie": .cc, "copia": .cc,
        "bcc": .bcc, "cci": .bcc, "cco": .bcc, "bkopie": .bcc,
        "subject": .subject, "onderwerp": .subject, "betreff": .subject, "objet": .subject, "asunto": .subject,
        "draft": .draft, "saved draft": .draft, "concept": .draft, "entwurf": .draft, "brouillon": .draft, "borrador": .draft
    ]

    /// Labels a list puts before the text of a mail (`- **Text:**`), lowercased, in the five app languages.
    private static let bodyLabels: Set<String> = [
        "text", "body", "message", "tekst", "bericht", "inhoud", "inhalt", "nachricht", "texte", "texto", "mensaje", "cuerpo"
    ]

    /// The header a line opens (`**Subject:** Hello` too), and its value; nil when the line is text.
    private static func header(_ line: String) -> (Header, String)? {
        let plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let colon = plain.firstIndex(of: ":") else { return nil }
        let name = plain[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard name.count <= 14, let kind = headers[name] else { return nil }
        return (kind, plain[plain.index(after: colon)...].trimmingCharacters(in: .whitespaces))
    }

    /// Reads header lines from the top of `text`, the rest is the body. `needsHeaders`: nil when no header line came first.
    private static func read(_ text: String, needsHeaders: Bool) -> MailTemplate? {
        var lines = text.components(separatedBy: "\n")
        var mail = MailTemplate()
        var found = 0
        while let first = lines.first {
            let trimmed = first.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                lines.removeFirst()
                // The blank line after the headers starts the text; one before any header is skipped.
                if found > 0 { break }
                continue
            }
            guard let (kind, value) = header(trimmed) else { break }
            switch kind {
            case .from: mail.from = value
            case .to: mail.to = value
            case .cc: mail.cc = value
            case .bcc: mail.bcc = value
            case .subject: mail.subject = value
            case .draft: mail.draft = link(value)
            }
            found += 1
            lines.removeFirst()
        }
        if needsHeaders, found == 0 { return nil }
        mail.body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return mail
    }

    /// The mail in a ```mail block. Without any header line, all of it is the text.
    static func fenced(_ body: String) -> MailTemplate {
        read(body, needsHeaders: false) ?? MailTemplate(body: body.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The address in a header value written as a link: `<https://…>` or `[Open](https://…)`.
    private static func link(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespaces)
        if let open = text.range(of: "]("), text.hasSuffix(")") {
            text = String(text[open.upperBound..<text.index(before: text.endIndex)])
        }
        if text.hasPrefix("<"), text.hasSuffix(">") { text = String(text.dropFirst().dropLast()) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// A line of its own that holds only the link of a saved draft (`Draft: https://…`, `**Concept:** <https://…>`).
    static func draftLine(_ line: String) -> String? {
        guard let (kind, value) = header(line), kind == .draft else { return nil }
        let mail = MailTemplate(draft: link(value))
        return mail.draftURL == nil ? nil : mail.draft
    }

    private static let boldLabelRegex = try? NSRegularExpression(pattern: #"\*\*([^*:\n]{1,14}):\*\*"#)

    /// The headers of one list item: `**To:** a@b.nl, **Cc:** c@b.nl (both of you)` holds two. Nil when the item is no
    /// header line.
    private static func listHeaders(_ item: String) -> [(Header?, String)]? {
        let text = item.trimmingCharacters(in: .whitespaces)
        let ns = text as NSString
        let matches = boldLabelRegex?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? []
        // Bold labels split the item; without any, the whole item is one plain `To: …` line.
        var segments: [String] = []
        if matches.isEmpty {
            segments = [text]
        } else {
            guard ns.substring(to: matches[0].range.location).trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            for (offset, match) in matches.enumerated() {
                let end = offset + 1 < matches.count ? matches[offset + 1].range.location : ns.length
                segments.append(ns.substring(with: NSRange(location: match.range.location, length: end - match.range.location)))
            }
        }
        var found: [(Header?, String)] = []
        for segment in segments {
            var line = segment.trimmingCharacters(in: .whitespaces)
            while let last = line.last, ",;".contains(last) { line.removeLast() }
            if let (kind, value) = header(line) {
                found.append((kind, value))
            } else {
                let plain = line.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
                guard plain.hasSuffix(":"), bodyLabels.contains(String(plain.dropLast()).lowercased()) else { return nil }
                found.append((nil, ""))
            }
        }
        return found
    }

    /// An address value as a list writes it: `[jan@b.nl](mailto:jan@b.nl) (he asked)` is `jan@b.nl`.
    private static func address(_ value: String) -> String {
        var text = value
        if let rx = try? NSRegularExpression(pattern: #"\[([^\]]*)\]\([^)]*\)"#) {
            text = rx.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        }
        if let paren = text.range(of: " (") { text = String(text[..<paren.lowerBound]) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// A quote under a list that holds only the mail's headers (and maybe a `Text:` label): the mail an answer laid
    /// out as a list. Nil unless the list names a recipient or a subject.
    static func listed(_ items: [String], quote: String) -> MailTemplate? {
        let body = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !items.isEmpty, items.count <= 8, !body.isEmpty else { return nil }
        var mail = MailTemplate(body: body)
        for item in items {
            guard let headers = listHeaders(item) else { return nil }
            for (kind, value) in headers {
                switch kind {
                case .from?: mail.from = address(value)
                case .to?: mail.to = address(value)
                case .cc?: mail.cc = address(value)
                case .bcc?: mail.bcc = address(value)
                case .subject?: mail.subject = value
                case .draft?: mail.draft = link(value)
                case nil: break
                }
            }
        }
        guard !mail.to.isEmpty || !mail.subject.isEmpty else { return nil }
        return mail
    }

    /// Words a mail opens with, lowercased, in the five app languages.
    private static let greetings = [
        "hi", "hello", "hey", "dear", "good morning", "good afternoon", "good evening",
        "hoi", "ha", "hallo", "beste", "lieve", "geachte", "goedemorgen", "goedemiddag", "goedenavond", "dag",
        "liebe", "lieber", "sehr geehrte", "sehr geehrter", "guten tag", "moin",
        "bonjour", "bonsoir", "cher", "chère", "salut", "madame", "monsieur",
        "hola", "estimado", "estimada", "buenos días", "buenas tardes", "querido", "querida"
    ]

    /// Lines a mail closes with, lowercased, without their comma.
    private static let signOffs = [
        "regards", "kind regards", "best regards", "best", "cheers", "thanks", "thank you", "sincerely", "yours sincerely",
        "all the best", "warm regards",
        "groet", "groeten", "met vriendelijke groet", "met vriendelijke groeten", "vriendelijke groet", "hartelijke groet",
        "hartelijke groeten", "groetjes", "liefs", "dank", "bedankt", "alvast bedankt", "mvg", "gr",
        "grüße", "gruß", "viele grüße", "beste grüße", "mit freundlichen grüßen", "lg", "vg",
        "cordialement", "bien à vous", "bien cordialement", "salutations", "merci", "à bientôt", "bises",
        "saludos", "un saludo", "atentamente", "un abrazo", "gracias", "cordiales saludos"
    ]

    private static func opensWithGreeting(_ line: String) -> Bool {
        let lower = line.lowercased().trimmingCharacters(in: .whitespaces)
        guard lower.hasSuffix(","), lower.count <= 60 else { return false }
        return greetings.contains { lower == $0 + "," || lower.hasPrefix($0 + " ") }
    }

    private static func isSignOff(_ line: String) -> Bool {
        var lower = line.lowercased().trimmingCharacters(in: .whitespaces)
        while let last = lower.last, ",.!".contains(last) { lower.removeLast() }
        return signOffs.contains(lower)
    }

    /// A quote that is a mail: it opens with mail headers, or with a greeting and closes with a sign-off near its end.
    static func quoted(_ text: String) -> MailTemplate? {
        if let mail = read(text, needsHeaders: true), !mail.to.isEmpty || !mail.subject.isEmpty, !mail.body.isEmpty {
            return mail
        }
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count >= 3, let first = lines.first, opensWithGreeting(first),
              lines.suffix(3).contains(where: isSignOff) else { return nil }
        return MailTemplate(body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
