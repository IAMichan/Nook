import XCTest

/// Typed turn results: the schema a caller passes, the JSON block the child ends with, the check, and the one retry.
final class OutputSchemaTests: XCTestCase {
    private let schema: [String: Any] = [
        "type": "object",
        "required": ["verdict", "issues"],
        "additionalProperties": false,
        "properties": [
            "verdict": ["type": "string", "enum": ["ok", "changes"]],
            "score": ["type": "integer", "minimum": 0, "maximum": 10],
            "issues": ["type": "array", "maxItems": 3, "items": [
                "type": "object", "required": ["file"],
                "properties": ["file": ["type": "string", "minLength": 1], "line": ["type": "integer"]]
            ]]
        ]
    ]

    private func json(_ text: String) -> Any { try! JSONSerialization.jsonObject(with: Data(text.utf8)) }

    func testAMatchingValueHasNoProblems() {
        let value = json(#"{"verdict":"ok","score":7,"issues":[{"file":"a.swift","line":3}]}"#)
        XCTAssertEqual(OutputSchema.problems(value, schema: schema), [])
    }

    func testProblemsNameTheirPath() {
        let value = json(#"{"verdict":"maybe","score":11.5,"issues":[{"line":"3"}],"extra":true}"#)
        let problems = OutputSchema.problems(value, schema: schema)
        XCTAssertTrue(problems.contains { $0.hasPrefix("$.verdict: must be one of") }, "\(problems)")
        XCTAssertTrue(problems.contains("$.score: expected integer, got number"), "\(problems)")
        XCTAssertTrue(problems.contains("$.issues[0]: missing required property \"file\""), "\(problems)")
        XCTAssertTrue(problems.contains("$.issues[0].line: expected integer, got string"), "\(problems)")
        XCTAssertTrue(problems.contains("$.extra: property is not allowed"), "\(problems)")
    }

    func testBooleansAreNotNumbersAndTheOtherWayAround() {
        XCTAssertEqual(OutputSchema.problems(json("[true]"), schema: ["items": ["type": "integer"]]), ["$[0]: expected integer, got boolean"])
        XCTAssertEqual(OutputSchema.problems(json("[1]"), schema: ["items": ["type": "boolean"]]), ["$[0]: expected boolean, got number"])
        XCTAssertEqual(OutputSchema.problems(json("[null]"), schema: ["items": ["type": ["string", "null"]]]), [])
    }

    func testAnyOfAndOneOf() {
        let either: [String: Any] = ["anyOf": [["type": "string"], ["type": "integer"]]]
        XCTAssertEqual(OutputSchema.problems(json("[\"a\"]"), schema: ["items": either]), [])
        XCTAssertEqual(OutputSchema.problems(json("[1.5]"), schema: ["items": either]).count, 1)
        let one: [String: Any] = ["oneOf": [["type": "number"], ["type": "integer"]]]
        XCTAssertEqual(OutputSchema.problems(json("[2]"), schema: ["items": one]).count, 1, "an integer is a number too")
    }

    func testTheReplyEndsWithAFencedBlock() {
        let reply = """
        I reviewed the change. An earlier draft: ```json {"verdict":"x"} ``` was wrong.

        ```json
        {"verdict": "changes", "issues": [{"file": "b.swift"}]}
        ```
        """
        XCTAssertEqual(OutputSchema.check(reply: reply, schema: schema), .valid(#"{"issues":[{"file":"b.swift"}],"verdict":"changes"}"#))
    }

    func testABareObjectAtTheEndIsFoundToo() {
        let reply = #"Done. Result: {"verdict":"ok","issues":[],"note":"a } in a string"} "#
        guard case .invalid(let problems) = OutputSchema.check(reply: reply, schema: schema) else { return XCTFail("note is not allowed") }
        XCTAssertEqual(problems, ["$.note: property is not allowed"])
        XCTAssertNotNil(OutputSchema.extract(#"text then {"a": "}"}"#) as? [String: Any])
    }

    func testAReplyWithoutJSONSaysSo() {
        guard case .invalid(let problems) = OutputSchema.check(reply: "All done!", schema: schema) else { return XCTFail() }
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(problems[0].contains("no JSON"))
    }

    func testParseTakesAnObjectOrItsText() throws {
        XCTAssertNil(try OutputSchema.parse(nil).get())
        XCTAssertNil(try OutputSchema.parse("  ").get())
        XCTAssertEqual(try OutputSchema.parse(#"{"type":"object"}"#).get()?["type"] as? String, "object")
        func failure(_ raw: Any) -> OutputSchema.Failure? {
            if case .failure(let failure) = OutputSchema.parse(raw) { return failure }
            return nil
        }
        XCTAssertEqual(failure("[1]"), .notAnObject)
        XCTAssertEqual(failure("{nope"), .invalidJSON)
        XCTAssertEqual(failure(["description": String(repeating: "x", count: OutputSchema.maxSchemaBytes)]), .tooLarge)
    }

    func testTheContractRetriesOnceThenKeepsTheProblems() {
        var contract = OutputContract(schema: OutputSchema.text(schema))
        let retry = contract.evaluate(reply: "no json here")
        XCTAssertNotNil(retry)
        XCTAssertTrue(retry!.contains("no JSON value"))
        XCTAssertTrue(retry!.contains(contract.schema), "the schema goes back with the problems")
        XCTAssertEqual(contract.retries, 1)
        XCTAssertFalse(contract.isSettled)

        XCTAssertNil(contract.evaluate(reply: #"{"verdict":"ok"}"#), "no second retry")
        XCTAssertEqual(contract.error, "$: missing required property \"issues\"")
        XCTAssertNil(contract.result)
        XCTAssertTrue(contract.isSettled)
        XCTAssertNil(contract.evaluate(reply: #"{"verdict":"ok","issues":[]}"#), "a settled contract is not checked again")
    }

    func testTheContractKeepsAMatchingResult() {
        var contract = OutputContract(schema: OutputSchema.text(schema))
        XCTAssertNil(contract.evaluate(reply: "```json\n{\"verdict\":\"ok\",\"issues\":[]}\n```"))
        XCTAssertEqual(contract.result, #"{"issues":[],"verdict":"ok"}"#)
        XCTAssertEqual((contract.resultObject as? [String: Any])?["verdict"] as? String, "ok")
        let decoded = try? JSONDecoder().decode(OutputContract.self, from: JSONEncoder().encode(contract))
        XCTAssertEqual(decoded, contract)
    }

    func testEachAgentGetsTheSchemaItsOwnWay() {
        let text = #"{"type":"object"}"#
        for provider in RunProvider.allCases {
            let route = provider.capabilities.structuredOutput
            switch provider {
            case .claude: XCTAssertEqual(route.launchArguments(schema: text), ["--json-schema", text])
            case .codex: XCTAssertEqual(route.turnParameters(schema: text)["outputSchema"] as? [String: String], ["type": "object"])
            case .gemini, .opencode, .cursor, .grok, .antigravity, .pi, .acp:
                XCTAssertEqual(route, .instruction, "\(provider) has no schema option: the instruction and Nook's check carry it")
            }
            XCTAssertEqual(route.launchArguments(schema: nil), [], "nothing for a session that owes no result")
            XCTAssertTrue(route.turnParameters(schema: nil).isEmpty)
        }
    }

    func testClaudesStructuredOutputIsRead() {
        let line = #"{"type":"result","subtype":"success","is_error":false,"result":"","structured_output":{"ok":true}}"#
        guard case .result(let result)? = ClaudeStreamParser.parse(line).first else { return XCTFail() }
        XCTAssertEqual(result.structuredOutput, #"{"ok":true}"#)
    }

    func testTheInstructionCarriesTheSchema() {
        let text = OutputSchema.text(schema)
        XCTAssertTrue(OutputSchema.instruction(text).contains(text))
        XCTAssertTrue(OutputSchema.instruction(text).contains("```json"))
    }
}
