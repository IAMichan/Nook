import Foundation

/// A model that continues text for autocomplete. Two kinds: `LlamaCompleter` (a GGUF file through llama.cpp) and
/// `BrainCompleter` (the model Nook's brain downloaded, through MLX). Both work the same way: a certainty threshold, the
/// prompt kept in the model's cache between keys, a bonus for the user's own words, other words to pick, and the candidates
/// that start with the next likeliest words written side by side in one batch, the surest shown (see `CompletionRanking`).
protocol CompletionEngine: AnyObject, Sendable {
    /// The source it runs (`CompletionSource.identity`).
    var identity: String { get }
    /// How many suggestions it can write side by side to pick the surest (`CompletionOptions.candidates`, `CompletionRanking`).
    /// 1: one greedy suggestion. Writing them one after another would multiply the wait, so an engine counts only what it
    /// can write in one batch.
    var candidateLimit: Int { get }
    /// Makes the running request stop at its next token.
    func cancel()
    /// Takes along what was typed while a request runs (see `CompletionFollowing`).
    var following: CompletionFollowing { get }
    /// Continues the text of `prompt`; nil when superseded, not sure enough, busy, or failed. `partial` gets the text so far
    /// each time another word is finished, so the suggestion can show before the model is done. A chat model reads the prompt
    /// as a request with its answer already begun (`CompletionChat`), a base model as a document.
    /// `branches` gets the other ways the text could go on (other first words), when the engine writes them, after the
    /// suggestion and only while no newer request came. With `options.candidates` above 1 and room for it, they are written
    /// alongside the suggestion and the surest of all is returned.
    func complete(prompt: CompletionPrompt, options: CompletionOptions, partial: (@Sendable (String) -> Void)?,
                  branches: (@Sendable ([CompletionResult]) -> Void)?) async -> CompletionResult?
    /// Reads `prompt` into the model's cache ahead of the next key, without writing anything or stopping the running request.
    func warm(prompt: CompletionPrompt)
    /// Words that could come next, most likely first, each with the space before it when the model would put one there.
    /// With `followedBy` (the text after a selected word), the words after which that text reads most naturally first.
    func alternatives(prompt: CompletionPrompt, excluding: String, followedBy: String, count: Int) async -> [String]
    /// Leans generation toward words the user writes often. Strength 0 turns it off.
    func setPersonalization(words: [String: Double], strength: Double)
}

extension CompletionEngine {
    func complete(prompt: CompletionPrompt, options: CompletionOptions, partial: (@Sendable (String) -> Void)?) async -> CompletionResult? {
        await complete(prompt: prompt, options: options, partial: partial, branches: nil)
    }
}

enum CompletionWords {
    /// How many tokens of the text after a selected word rank its alternatives: enough to tell whether the sentence still
    /// reads on (agreement, a fixed preposition), few enough to stay quick for ten candidates.
    static let fitTokens = 6

    /// Whether a generated piece of word is fine as an alternative: letters, an apostrophe or a hyphen, at least two letters,
    /// not the word it replaces, not one already listed.
    static func acceptable(_ raw: String, excluding: String, among results: [String]) -> String? {
        let word = raw.trimmingCharacters(in: .whitespaces)
        let entry = (raw.first == " " ? " " : "") + word
        guard word.count >= 2, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" }), word.lowercased() != excluding.lowercased(),
              !results.contains(where: { $0.lowercased() == entry.lowercased() }) else { return nil }
        return entry
    }
}
