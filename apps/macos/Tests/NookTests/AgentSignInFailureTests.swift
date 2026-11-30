import XCTest

final class AgentSignInFailureTests: XCTestCase {
    typealias F = AgentSignInFailure

    func testLoginErrorsAskToSignInAgain() {
        XCTAssertTrue(F.needsSignIn("Failed to authenticate: OAuth session expired and could not be refreshed"))
        XCTAssertTrue(F.needsSignIn("Invalid API key · Please run /login"))
        XCTAssertTrue(F.needsSignIn("API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\"}}"))
        XCTAssertTrue(F.needsSignIn("Not logged in. Run `codex login`."))
        XCTAssertTrue(F.needsSignIn("Request had invalid authentication credentials: Unauthorized"))
    }

    func testOtherErrorsDoNot() {
        XCTAssertFalse(F.needsSignIn(nil))
        XCTAssertFalse(F.needsSignIn(""))
        XCTAssertFalse(F.needsSignIn("Prompt is too long: 210000 tokens > 200000 maximum"))
        XCTAssertFalse(F.needsSignIn("API Error: 529 Overloaded"))
        XCTAssertFalse(F.needsSignIn("interrupted"))
    }

    func testEveryAgentNookSignsInOffersIt() {
        for provider in RunProvider.allCases {
            XCTAssertEqual(F.canSignInAgain(provider), provider != .acp, provider.rawValue)
        }
    }

    func testClaudeLoginPastItsTimeLimitNeedsSignIn() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let status = { (expires: String) in #"{"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": "\#(expires)"}"# }
        XCTAssertEqual(AccountSignInCheck.claudeNeedsSignIn(status("2027-01-15T08:00:00.000Z"), now: now), true)
        XCTAssertEqual(AccountSignInCheck.claudeNeedsSignIn(status("2027-01-15T08:00:00Z"),
                                                            now: Date(timeIntervalSince1970: 1_700_000_000)), false)
        XCTAssertEqual(AccountSignInCheck.claudeNeedsSignIn(#"{"loggedIn": false}"#, now: now), true)
    }

    func testUnclearStatusDoesNotHoldTheSession() {
        XCTAssertNil(AccountSignInCheck.claudeNeedsSignIn(#"{"loggedIn": true, "authMethod": "apiKey"}"#))
        XCTAssertNil(AccountSignInCheck.claudeNeedsSignIn("Unknown command: auth"))
        XCTAssertNil(AccountSignInCheck.claudeNeedsSignIn(#"{"loggedIn": true, "loginExpiresAt": "soon"}"#))
    }

    func testOnlyAgentsThatSayTheirLoginStateAreAsked() {
        for provider in RunProvider.allCases {
            XCTAssertEqual(AccountSignInCheck.statusArguments(provider) != nil, provider == .claude, provider.rawValue)
            XCTAssertNil(provider == .claude ? nil : AccountSignInCheck.needsSignIn(provider, output: #"{"loggedIn": false}"#))
        }
    }
}
