import Foundation

// Where a request typed in the Double Tap field goes: changing a part of the document, filling in the form, writing at
// the cursor, or the chat (an answer, a plan, a task Nook takes over). The words of the request decide first; when they
// do not, what is in front decides (`DoubleTapScene`, read as the field opened): with text selected, "korter" or "in het
// Engels" is about that text, and in an empty reply box, "zeg dat ik morgen kom" is the reply to type.
//
// Also here: how much a Double Tap prompt may hold for the brain it runs on (`promptBudget`), so a small model on this Mac
// (Apple Intelligence has 4,096 tokens) gets a prompt it can read instead of one it refuses or reads half of.

/// What Double Tap does with a request.
enum DoubleTapRoute: Equatable {
    /// Change the part of the document the request names (`DoubleTap.edit`).
    case edit
    /// Fill in the empty fields of the form in front (`DoubleTap.fill`).
    case fill
    /// Write at the cursor, replacing the selection (`DoubleTap.write`).
    case write
    /// The chat, with the window in front attached: an answer, a plan, a task Nook takes over.
    case ask
}

extension DoubleTapLogic {
    // MARK: Route

    /// Where `request` goes. `scene`: what was in front as the field opened, nil when it is unknown (opened from Nook, or
    /// not read yet). The words decide first (`asksToEdit`, `asksToFill`, `asksToWrite`); then a selection turns a change
    /// of text ("korter", "formeler", "in het Engels", "fix the typos") into writing over it, and an empty reply box
    /// turns what to say ("zeg dat ik morgen kom", "ja graag, om drie uur") into the reply. Anything else, and every
    /// question, goes to the chat.
    static func route(_ request: String, scene: DoubleTapScene?) -> DoubleTapRoute {
        if asksToEdit(request) { return .edit }
        if asksToFill(request) { return .fill }
        if asksToWrite(request) { return .write }
        guard let scene, !scene.blocked, scene.focus != .none else { return .ask }
        let lowered = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lowered.isEmpty, !namesPlace(lowered), !ChatIntent.postsOnline(lowered) else { return .ask }
        let words = lowered.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
        let selected = !scene.selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if selected, asksToChangeText(words), !asksQuestion(lowered, words: words) { return .write }
        if isReplyBox(scene), scene.focusEmpty, saysWhatToReply(words) { return .write }
        return .ask
    }

    /// A web address or domain in the request: a task on that site, not text here.
    static func namesPlace(_ lowered: String) -> Bool {
        if lowered.contains("http") || lowered.contains("www.") { return true }
        return lowered.range(of: #"[a-z0-9-]+\.[a-z]{2,}"#, options: .regularExpression) != nil
    }

    /// Words that say how a text should change, in every language Nook speaks: a comparative ("korter", "formeller"), a
    /// tone, a language to put it in, or what to fix. Matched as the start of a word, so "korter" also covers "kortere".
    static let changeWords: [String] = [
        "korter", "langer", "formeler", "formeel", "informeler", "informeel", "vriendelijk", "zakelijk", "beleefd",
        "duidelijk", "beter", "netter", "simpel", "eenvoudig", "professione", "bondig", "krachtig", "persoonlijk",
        "spelfout", "typfout", "spelling", "grammatica", "opsomming", "samenvatt",
        "shorter", "longer", "formal", "informal", "casual", "friendl", "polite", "clearer", "simpler", "professional",
        "concise", "better", "punchier", "typo", "grammar", "bullet", "summar",
        "kürzer", "kuerzer", "länger", "laenger", "formell", "freundlich", "höflich", "klarer", "einfacher", "besser",
        "rechtschreib", "tippfehler", "grammatik", "zusammenfass",
        "court", "formel", "poli", "clair", "simple", "mieux", "orthograph", "faute", "grammaire", "résum",
        "corto", "amable", "claro", "mejor", "ortograf", "errores", "gramática", "gramatica", "resum"
    ]
    /// Languages to put a text in, in every language Nook speaks.
    static let languageWords: [String] = [
        "engels", "nederlands", "duits", "frans", "spaans", "italiaans",
        "english", "dutch", "german", "french", "spanish", "italian",
        "englisch", "niederländisch", "deutsch", "französisch", "spanisch",
        "anglais", "néerlandais", "allemand", "français", "espagnol",
        "inglés", "ingles", "holandés", "neerlandés", "alemán", "francés", "español"
    ]

    /// Whether the words say how a selected text should change ("korter", "in het Engels", "make it friendlier").
    static func asksToChangeText(_ words: [String]) -> Bool {
        words.contains { word in
            changeWords.contains { word.hasPrefix($0) } || languageWords.contains(word)
        }
    }

    /// Words that start what to say in a reply ("zeg dat…", "bedank haar", "yes, see you then"), in every language Nook
    /// speaks: the first word of the request.
    static let replyStarts: Set<String> = [
        "zeg", "laat", "bedank", "accepteer", "weiger", "bevestig", "vraag", "ja", "nee", "graag", "prima", "oké", "oke",
        "sorry", "excuses", "groet", "feliciteer",
        "say", "tell", "thank", "thanks", "accept", "decline", "confirm", "ask", "yes", "no", "sure", "ok", "okay", "apologize",
        "apologise", "congratulate",
        "sag", "sage", "danke", "bedanke", "akzeptiere", "lehne", "bestätige", "frag", "frage", "nein", "gerne", "gern",
        "entschuldige", "gratuliere",
        "dis", "dites", "remercie", "accepte", "refuse", "confirme", "demande", "oui", "non", "volontiers", "désolé", "félicite",
        "di", "dile", "agradece", "acepta", "rechaza", "confirma", "pregunta", "sí", "si", "claro", "perdón", "felicita"
    ]

    /// Whether the request reads as what to say in a reply ("zeg dat ik morgen kom", "ja graag, om drie uur").
    static func saysWhatToReply(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        return replyStarts.contains(first)
    }

    /// Question words that open a question to Nook rather than an instruction, in every language Nook speaks.
    static let questionStarts: Set<String> = [
        "wat", "wie", "waar", "wanneer", "waarom", "hoe", "welk", "welke", "hoeveel", "is", "zijn", "klopt", "betekent",
        "what", "who", "where", "when", "why", "how", "which", "does", "do", "are", "means",
        "was", "wer", "wo", "wann", "warum", "welche", "welcher", "ist", "sind", "stimmt", "bedeutet",
        "que", "quoi", "qui", "où", "quand", "pourquoi", "comment", "quel", "quelle", "est",
        "qué", "quién", "dónde", "cuándo", "cómo", "cuál", "es"
    ]
    /// A polite instruction that ends in a question mark ("kun je dit korter maken?", "could you make this friendlier?").
    static let politeStarts: Set<String> = [
        "kun", "kan", "kunt", "wil", "wilt", "zou", "can", "could", "would", "will", "please", "kannst", "könntest",
        "können", "würdest", "bitte", "peux", "pouvez", "pourrais", "pourriez", "puedes", "podrías", "puede"
    ]

    /// Whether the request is a question to Nook ("wat betekent dit?", "is dit correct?") rather than an instruction,
    /// also a polite one ("kun je dit korter maken?").
    static func asksQuestion(_ lowered: String, words: [String]) -> Bool {
        guard let first = words.first else { return false }
        if questionStarts.contains(first) { return true }
        return lowered.hasSuffix("?") && !politeStarts.contains(first)
    }

    // MARK: How much a prompt may hold

    /// Characters a Double Tap prompt may take on a brain with `contextTokens` of context that may answer with up to
    /// `outputTokens`, next to `systemChars` of system prompt. About 2.7 characters a token keeps a small model on this
    /// Mac under its limit also for Dutch and German, which take more tokens than English. Never under 1,500 characters
    /// (the request and the text around the cursor must fit) and never over 60,000 (a large brain reads faster with less).
    static func promptBudget(contextTokens: Int, outputTokens: Int, systemChars: Int) -> Int {
        let room = (contextTokens - outputTokens - 150) * 27 / 10 - systemChars
        return min(60_000, max(1_500, room))
    }

    /// No limit of its own: the sections keep their own caps.
    static let unlimited = 1_000_000

    /// The facts that fit in `limit` characters, in the order given (strongest first).
    static func fittedFacts(_ facts: [String], limit: Int) -> [String] {
        var used = 0
        var kept: [String] = []
        for fact in facts {
            let cost = fact.count + 3
            guard used + cost <= limit else { break }
            used += cost
            kept.append(fact)
        }
        return kept
    }

    /// Adds the text on screen last, in what is left of `budget` once the rest of the prompt is in (`lines`), at most
    /// `cap` characters. Left out when less than a few lines would fit.
    static func appendScreen(_ screen: String, to lines: inout [String], budget: Int, cap: Int) {
        let shown = screen.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shown.isEmpty else { return }
        let used = lines.reduce(0) { $0 + $1.count + 1 } + 20
        let room = min(cap, budget - used)
        guard room >= 200 else { return }
        lines.append("")
        lines.append("Text on screen:")
        lines.append(String(shown.prefix(room)))
    }
}
