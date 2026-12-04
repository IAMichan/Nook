import Foundation

// Typed turn results: a caller (session_start, delegate_task, a workflow step) passes a JSON schema, the child is told to
// end its turn with a JSON value that matches it, and Nook checks the reply. A reply that does not match goes back to
// the child once with what was wrong; after that the caller gets the problems instead of a result.
// Foundation only, so tests can use it independently.

/// What Nook keeps on a session that owes a typed result: the schema, how often it was asked again, and the outcome.
struct OutputContract: Codable, Equatable, Sendable {
    /// The schema as compact JSON text (sorted keys).
    var schema: String
    /// How many times the child was sent the validation errors and asked again (at most `OutputSchema.maxRetries`).
    var retries = 0
    /// The parsed result as JSON text, once a reply matched.
    var result: String? = nil
    /// Why the last reply did not match (one problem per line), once the retries are used up.
    var error: String? = nil

    init(schema: String) { self.schema = schema }

    /// The parsed result, for a caller that wants the object itself.
    var resultObject: Any? {
        result.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) }
    }

    /// Settled: a result, or an error after the last retry.
    var isSettled: Bool { result != nil || error != nil }

    /// Checks the last message of a turn that ended well. A match keeps the result; a miss returns the message to send
    /// back to the child (once), and after that keeps the problems as the error. A failed turn is not checked: the caller
    /// gets the failure itself. Returns nil when nothing has to go back.
    mutating func evaluate(reply: String) -> String? {
        guard !isSettled, let schema = OutputSchema.schema(fromText: schema) else { return nil }
        switch OutputSchema.check(reply: reply, schema: schema) {
        case .valid(let json):
            result = json
            return nil
        case .invalid(let problems):
            guard retries < OutputSchema.maxRetries else {
                error = problems.joined(separator: "\n")
                return nil
            }
            retries += 1
            return OutputSchema.retryMessage(problems, schemaText: self.schema)
        }
    }
}

/// How an agent is held to a typed result besides the instruction in its prompt (`ProviderCapabilities.structuredOutput`).
/// Nook checks the reply in every case (`OutputContract.evaluate`); a native route only makes a match likelier.
enum StructuredOutputRoute: Equatable, Sendable {
    /// Only the instruction: Gemini CLI, OpenCode, Cursor, Grok, Antigravity, Pi and the ACP agents have no schema option
    /// for a coding session.
    case instruction
    /// A launch flag with the schema (Claude Code's `--json-schema`, with `-p`); the matching value comes back as the
    /// result's `structured_output`. It holds for the whole process, so only a session that owes a result starts with it.
    case launchFlag(String)
    /// A field of each turn's request with the schema (Codex app-server `turn/start` `outputSchema`): the final message of
    /// that turn is the JSON value.
    case turnParameter(String)

    /// The launch arguments for a session that still owes a result of `schema`.
    func launchArguments(schema: String?) -> [String] {
        guard let schema, !schema.isEmpty else { return [] }
        switch self {
        case .launchFlag(let flag): return [flag, schema]
        case .instruction, .turnParameter: return []
        }
    }

    /// The fields of a turn's request for a session that still owes a result of `schema`.
    func turnParameters(schema: String?) -> [String: Any] {
        guard let schema, let object = OutputSchema.schema(fromText: schema) else { return [:] }
        switch self {
        case .turnParameter(let key): return [key: object]
        case .instruction, .launchFlag: return [:]
        }
    }
}

enum OutputSchema {
    /// A schema bigger than this is refused: it goes into the child's prompt.
    static let maxSchemaBytes = 16_000
    /// How often a reply that does not match is sent back with its problems.
    static let maxRetries = 1
    /// At most this many problems are listed in a retry or an error.
    static let maxProblems = 12

    enum Failure: Error, Equatable, Sendable {
        case notAnObject
        case invalidJSON
        case tooLarge

        var message: String {
            switch self {
            case .notAnObject: return "output_schema must be a JSON Schema object (for example {\"type\":\"object\",\"properties\":{…}})."
            case .invalidJSON: return "output_schema is not valid JSON."
            case .tooLarge: return "output_schema is larger than \(OutputSchema.maxSchemaBytes) bytes."
            }
        }
    }

    /// The schema an agent passed: an object, or the same as JSON text. nil when none was passed.
    static func parse(_ raw: Any?) -> Result<[String: Any]?, Failure> {
        guard let raw, !(raw is NSNull) else { return .success(nil) }
        var object: Any = raw
        if let text = raw as? String {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { return .success(nil) }
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(clean.utf8)) else { return .failure(.invalidJSON) }
            object = parsed
        }
        guard let schema = object as? [String: Any] else { return .failure(.notAnObject) }
        guard text(schema).utf8.count <= maxSchemaBytes else { return .failure(.tooLarge) }
        return .success(schema)
    }

    /// Compact JSON text with sorted keys: the form kept on a session and shown to the child.
    static func text(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber || value is NSNull,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func schema(fromText text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    // MARK: The child's instruction

    /// What the child is told after its task: end with one JSON block that matches the schema.
    static func instruction(_ schemaText: String) -> String {
        "When you are done, end your final message with one ```json code block holding a single JSON value that matches this JSON Schema exactly (no comments, no trailing text after the block). Nook reads that block as your result:\n```json\n\(schemaText)\n```"
    }

    /// What the child is sent when its reply did not match: the problems, and the schema once more.
    static func retryMessage(_ problems: [String], schemaText: String) -> String {
        let list = problems.prefix(maxProblems).map { "- " + $0 }.joined(separator: "\n")
        return "Nook could not use your result: it does not match the JSON Schema it asked for.\n\(list)\n\nReply with only one corrected ```json code block that matches this schema; do not repeat the work:\n```json\n\(schemaText)\n```"
    }

    // MARK: Checking a reply

    enum Check: Equatable, Sendable {
        /// The JSON text of the value that matched.
        case valid(String)
        case invalid([String])
    }

    /// The reply's last JSON value, checked against the schema.
    static func check(reply: String, schema: [String: Any]) -> Check {
        guard let value = extract(reply) else {
            return .invalid(["The reply has no JSON value. End it with a ```json code block."])
        }
        let problems = self.problems(value, schema: schema)
        return problems.isEmpty ? .valid(text(value)) : .invalid(Array(problems.prefix(maxProblems)))
    }

    /// The JSON value a reply ends with: the last ```json (or bare ```) fence that parses, else the whole reply, else the
    /// last balanced `{…}` or `[…]` in it.
    static func extract(_ reply: String) -> Any? {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        for block in fences(text).reversed() {
            if let value = json(block) { return value }
        }
        if let value = json(text) { return value }
        return lastBalanced(text)
    }

    private static func json(_ text: String) -> Any? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = clean.first, first == "{" || first == "[" else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(clean.utf8))
    }

    /// The contents of the reply's fenced code blocks, in order.
    static func fences(_ text: String) -> [String] {
        var blocks: [String] = []
        var current: [Substring]?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if current == nil {
                // A line that opens and closes a fence (```json {…} ```) is prose, not a block.
                if trimmed.hasPrefix("```"), !(trimmed.count > 6 && trimmed.hasSuffix("```")) { current = [] }
            } else if trimmed == "```" {
                blocks.append(current!.joined(separator: "\n"))
                current = nil
            } else {
                current!.append(line)
            }
        }
        return blocks
    }

    /// The last top-level `{…}` or `[…]` that parses, scanning backwards from the end; strings are respected.
    private static func lastBalanced(_ text: String) -> Any? {
        let characters = Array(text)
        var end = characters.count - 1
        while end >= 0 {
            guard characters[end] == "}" || characters[end] == "]" else { end -= 1; continue }
            if let start = matchingStart(characters, end: end),
               let value = try? JSONSerialization.jsonObject(with: Data(String(characters[start...end]).utf8)) {
                return value
            }
            end -= 1
        }
        return nil
    }

    private static func matchingStart(_ characters: [Character], end: Int) -> Int? {
        var depth = 0
        var inString = false
        var index = end
        while index >= 0 {
            let character = characters[index]
            if inString {
                if character == "\"" && !escaped(characters, index) { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "}" || character == "]" {
                depth += 1
            } else if character == "{" || character == "[" {
                depth -= 1
                if depth == 0 { return index }
            }
            index -= 1
        }
        return nil
    }

    private static func escaped(_ characters: [Character], _ index: Int) -> Bool {
        var backslashes = 0
        var cursor = index - 1
        while cursor >= 0, characters[cursor] == "\\" { backslashes += 1; cursor -= 1 }
        return backslashes % 2 == 1
    }

    // MARK: Validation

    /// What is wrong with `value` for `schema`, one line per problem with its path (`$.items[2].name`); empty when it
    /// matches. The keywords coding agents use: type, properties, required, additionalProperties, items, enum, const,
    /// minItems/maxItems, minLength/maxLength, minimum/maximum, anyOf, oneOf, allOf. Others are ignored.
    static func problems(_ value: Any, schema: [String: Any], path: String = "$") -> [String] {
        var found: [String] = []
        if let types = typeList(schema["type"]), !types.contains(where: { matches(value, type: $0) }) {
            return ["\(path): expected \(types.joined(separator: " or ")), got \(kind(of: value))"]
        }
        if let options = schema["enum"] as? [Any], !options.contains(where: { equal($0, value) }) {
            found.append("\(path): must be one of \(text(options))")
        }
        if let constant = schema["const"], !equal(constant, value) {
            found.append("\(path): must be \(text(constant))")
        }
        if let object = value as? [String: Any], !isNumber(value) {
            let properties = (schema["properties"] as? [String: Any]) ?? [:]
            for key in (schema["required"] as? [String]) ?? [] where object[key] == nil {
                found.append("\(path): missing required property \"\(key)\"")
            }
            for key in object.keys.sorted() {
                let child = path + "." + key
                if let sub = properties[key] as? [String: Any] {
                    found += problems(object[key]!, schema: sub, path: child)
                } else if let sub = schema["additionalProperties"] as? [String: Any] {
                    found += problems(object[key]!, schema: sub, path: child)
                } else if flag(schema["additionalProperties"]) == false {
                    found.append("\(child): property is not allowed")
                }
            }
        }
        if let array = value as? [Any] {
            if let min = int(schema["minItems"]), array.count < min { found.append("\(path): needs at least \(min) items") }
            if let max = int(schema["maxItems"]), array.count > max { found.append("\(path): allows at most \(max) items") }
            if let items = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() { found += problems(item, schema: items, path: "\(path)[\(index)]") }
            }
        }
        if let string = value as? String {
            if let min = int(schema["minLength"]), string.count < min { found.append("\(path): needs at least \(min) characters") }
            if let max = int(schema["maxLength"]), string.count > max { found.append("\(path): allows at most \(max) characters") }
        }
        if isNumber(value), let number = (value as? NSNumber)?.doubleValue {
            if let min = double(schema["minimum"]), number < min { found.append("\(path): must be at least \(format(min))") }
            if let max = double(schema["maximum"]), number > max { found.append("\(path): must be at most \(format(max))") }
        }
        if let all = schema["allOf"] as? [[String: Any]] {
            for sub in all { found += problems(value, schema: sub, path: path) }
        }
        if let any = schema["anyOf"] as? [[String: Any]], !any.isEmpty,
           !any.contains(where: { problems(value, schema: $0, path: path).isEmpty }) {
            found.append("\(path): matches none of the allowed shapes (anyOf)")
        }
        if let one = schema["oneOf"] as? [[String: Any]], !one.isEmpty {
            let matching = one.filter { problems(value, schema: $0, path: path).isEmpty }.count
            if matching != 1 { found.append("\(path): must match exactly one allowed shape (oneOf), matches \(matching)") }
        }
        return found
    }

    private static func typeList(_ raw: Any?) -> [String]? {
        if let one = raw as? String { return [one] }
        if let many = raw as? [String], !many.isEmpty { return many }
        return nil
    }

    private static func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "object": return value is [String: Any]
        case "array": return value is [Any] && !(value is [String: Any])
        case "string": return value is String
        case "boolean": return isBool(value)
        case "number": return isNumber(value)
        case "integer":
            guard isNumber(value), let number = (value as? NSNumber)?.doubleValue else { return false }
            return number.rounded() == number
        case "null": return value is NSNull
        default: return true
        }
    }

    private static func kind(of value: Any) -> String {
        if value is NSNull { return "null" }
        if isBool(value) { return "boolean" }
        if isNumber(value) { return "number" }
        if value is String { return "string" }
        if value is [String: Any] { return "object" }
        if value is [Any] { return "array" }
        return "unknown"
    }

    /// A JSON boolean: an NSNumber made from a Bool.
    static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, !(value is String) else { return false }
        #if canImport(Darwin)
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        // swift-corelibs-foundation: a JSON boolean is an NSNumber of type "c".
        return String(cString: number.objCType) == "c"
        #endif
    }

    private static func isNumber(_ value: Any) -> Bool {
        guard value is NSNumber, !(value is String) else { return false }
        return !isBool(value)
    }

    /// A schema's true/false (a JSON boolean, or a Bool written in Swift).
    private static func flag(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let bool = raw as? Bool, !(raw is String) { return bool }
        return nil
    }

    private static func int(_ raw: Any?) -> Int? { (raw as? NSNumber)?.intValue ?? (raw as? Int) }
    private static func double(_ raw: Any?) -> Double? { (raw as? NSNumber)?.doubleValue ?? (raw as? Double) }

    private static func format(_ number: Double) -> String {
        number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
    }

    private static func equal(_ a: Any, _ b: Any) -> Bool {
        if isBool(a) != isBool(b) { return false }
        return text(a) == text(b)
    }
}
