import Foundation

// A turn that failed because the agent's login ran out ("OAuth session expired and could not be refreshed", "Invalid API
// key · Please run /login"). The failed turn's banner then offers to sign in again: in your browser where the agent's
// login allows it, else in the Terminal window the account settings open. Pure decisions, Foundation only, so it is
// tested on its own.

enum AgentSignInFailure {
    /// Whether a failure's text says the agent needs you to sign in again (`FailureClassifier.signInPhrases`, the one
    /// list for every agent).
    static func needsSignIn(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return FailureClassifier.saysSignIn(text.lowercased())
    }

    /// Whether Nook can start the agent's sign-in for you. ACP agents you add sign in themselves, in their next session.
    static func canSignInAgain(_ provider: RunProvider) -> Bool {
        switch provider {
        case .claude, .codex, .gemini, .antigravity, .opencode, .cursor, .grok, .pi: return true
        case .acp: return false
        }
    }
}

/// Whether an account's login still works, before Nook sends a session there on its own (going on after a usage limit
/// on another account or agent). Known from a turn of that account that failed on its login, and, where the agent says
/// it, from the agent itself: Claude Code's `claude auth status` names when its login reaches its time limit
/// (`loginExpiresAt`), after which it cannot be renewed. Pure decisions, Foundation only.
enum AccountSignInCheck {
    /// The arguments that ask the agent for its login state, for an agent that has such a command.
    static func statusArguments(_ provider: RunProvider) -> [String]? {
        switch provider {
        case .claude: return ["auth", "status"]
        // No command that says whether the login still works (Codex's `login status` only says that one exists).
        case .codex, .gemini, .antigravity, .opencode, .cursor, .grok, .pi, .acp: return nil
        }
    }

    /// Whether the output of `statusArguments` says the login no longer works; nil when it does not say.
    static func needsSignIn(_ provider: RunProvider, output: String, now: Date = Date()) -> Bool? {
        switch provider {
        case .claude: return claudeNeedsSignIn(output, now: now)
        case .codex, .gemini, .antigravity, .opencode, .cursor, .grok, .pi, .acp: return nil
        }
    }

    /// Whether `claude auth status` says this login no longer works: signed out, or past its time limit. Nil when its
    /// output does not say (an older Claude Code, an API key, unreadable output): then Nook does not hold the session up.
    static func claudeNeedsSignIn(_ output: String, now: Date = Date()) -> Bool? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"),
              let object = (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any]
        else { return nil }
        if let loggedIn = object["loggedIn"] as? Bool, !loggedIn { return true }
        guard let text = object["loginExpiresAt"] as? String, let expires = date(text) else { return nil }
        return expires <= now
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
