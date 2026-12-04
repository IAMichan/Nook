import Foundation
import MLX
import MLXLMCommon

/// Autocomplete on the model Nook's brain already downloaded (MLX), so nothing else has to be downloaded. It works like
/// `LlamaCompleter`: the certainty threshold, the surest of several candidates written side by side (where nothing has to be
/// spelled first), a bonus for the user's own words, other words to pick, and the suggestion handed over word by word while it
/// is being written.
///
/// Speed comes from checkpoints: the cache is copied at fixed points of the prompt (every 64 tokens, `KVCache.copy()`), and
/// each key continues from the newest checkpoint the new prompt still starts with. So a letter typed costs a few dozen
/// tokens, also on models whose cache cannot be cut back (hybrid models like Qwen 3.5, sliding windows like Gemma 4).
///
/// The brain's models are chat models: the prompt goes in their chat template as a request, with their answer begun by the
/// text typed so far (`CompletionChat`), instead of as a bare document they would answer instead of continue.
///
/// It only ever uses the model the brain itself uses, and never loads another one: the chat keeps its model in memory. A chat
/// answer always goes first: while the brain is writing one, autocomplete shows nothing.
final class BrainCompleter: CompletionEngine, @unchecked Sendable {
    let modelID: String
    var identity: String { CompletionSource.brainPrefix + modelID }
    /// The greedy suggestion and two others, as rows of one batch (see `generateRanked`). A model whose cache cannot take rows
    /// writes the greedy one alone.
    var candidateLimit: Int { 3 }

    /// Short lock: the request counter and the word bonus. Never held while the model runs.
    private let lock = NSLock()
    private var latest = 0
    let following = CompletionFollowing()
    private var favored: [String: Double] = [:]
    private var strength: Float = 0
    private var biasVersion = 0
    private var dropCheckpoint = false

    /// Held while the model runs: one generation at a time touches the checkpoint.
    private let work = NSLock()
    private var checkpoint: Checkpoint?
    private var biasCache: (owner: ObjectIdentifier, version: Int, bias: [Int: Float], array: MLXArray?)?
    /// The user's turn in the chat template for the last context, in tokens; nil tokens when the model has no template.
    private var request: (owner: ObjectIdentifier, context: String, tokens: [Int]?)?

    private struct Checkpoint {
        let owner: ObjectIdentifier
        let tokens: [Int]
        let layers: [KVCache]
    }

    /// Longest prompt read, in tokens.
    private static let maxPromptTokens = 2_048
    /// Checkpoints sit on multiples of this many tokens…
    private static let step = 64
    /// …and at least this far before the end, so typing a few letters stays after the newest one.
    private static let tail = 24
    /// A long prompt is read in pieces of this many tokens (a multiple of `step`): between pieces a newer request can stop it,
    /// and what was read is kept as a checkpoint for that request.
    private static let readChunk = 256

    private var unloadObserver: NSObjectProtocol?

    init(modelID: String) {
        self.modelID = modelID
        // The model left memory: its prompt cache (hundreds of MB of MLX arrays) goes too. Off the main thread, since a
        // generation that is still finishing holds `work`.
        unloadObserver = NotificationCenter.default.addObserver(forName: EmbeddedModel.didUnload, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async { self?.releaseCaches() }
        }
    }

    deinit {
        if let unloadObserver { NotificationCenter.default.removeObserver(unloadObserver) }
    }

    private func releaseCaches() {
        work.withLock {
            checkpoint = nil
            biasCache = nil
            request = nil
        }
    }

    func cancel() { lock.withLock { latest += 1 } }
    private func begin() -> Int { lock.withLock { latest += 1; return latest } }
    private func superseded(_ id: Int) -> Bool { lock.withLock { latest != id } }

    func setPersonalization(words: [String: Double], strength: Double) {
        lock.withLock {
            favored = words
            self.strength = Float(strength)
            biasVersion += 1
        }
    }

    /// With `options.candidates` above 1 (and nothing to spell first, nobody waiting for words one by one), writes the candidates as
    /// rows of one batch, returns the surest and hands the others to `branches` (see `generateRanked`).
    func complete(prompt: CompletionPrompt, options: CompletionOptions, partial: (@Sendable (String) -> Void)?,
                  branches: (@Sendable ([CompletionResult]) -> Void)?) async -> CompletionResult? {
        let id = begin()
        following.start(id)
        defer { following.stop(id) }
        guard let container = try? await EmbeddedModel.shared.completionContainer(modelID) else {
            // The model left memory (or the chat is busy with it): the checkpoint belongs to a model that may be gone.
            lock.withLock { dropCheckpoint = true }
            return nil
        }
        guard !superseded(id) else { return nil }
        let owner = ObjectIdentifier(container)
        let stopStrings = ModelAdvisor.catalog.first { $0.id == modelID }?.family.stopTokens ?? []
        if partial == nil, !options.heal, options.candidates > 1 {
            let (result, others) = await container.perform { context -> (CompletionResult?, [CompletionResult]) in
                self.work.withLock {
                    self.generateRanked(context: context, owner: owner, prompt: prompt, options: options, stops: stopStrings) { self.superseded(id) }
                }
            }
            if let branches, !others.isEmpty, !superseded(id) { branches(others) }
            return result
        }
        return await container.perform { context -> CompletionResult? in
            self.work.withLock {
                self.generate(context: context, owner: owner, prompt: prompt, options: options, stops: stopStrings, partial: partial) {
                    self.superseded(id)
                }
            }
        }
    }

    /// Reads `prompt` up to its checkpoint without writing anything, so the next request only reads the last few tokens. Does
    /// not stop the running request; a newer request stops it between pieces and goes on from what it read.
    func warm(prompt: CompletionPrompt) {
        let id = lock.withLock { latest }
        Task {
            guard let container = try? await EmbeddedModel.shared.completionContainer(self.modelID), !self.superseded(id) else { return }
            let owner = ObjectIdentifier(container)
            _ = await container.perform { context -> Bool in
                self.work.withLock { (try? self.prime(context, owner: owner, prompt: prompt) { self.superseded(id) }) != nil }
            }
        }
    }

    func alternatives(prompt: CompletionPrompt, excluding: String, followedBy: String, count: Int) async -> [String] {
        let id = begin()
        guard let container = try? await EmbeddedModel.shared.completionContainer(modelID), !superseded(id) else { return [] }
        let owner = ObjectIdentifier(container)
        return await container.perform { context -> [String] in
            self.work.withLock {
                self.rankedWords(context: context, owner: owner, prompt: prompt, excluding: excluding, followedBy: followedBy, count: count) {
                    self.superseded(id)
                }
            }
        }
    }

    // MARK: Under the work lock

    /// The prompt in tokens: the user's turn in the model's chat template, then the text as the start of its answer. Without a
    /// template, the prompt as a document. Too long, the text is cut from the front, the request kept.
    private func tokens(_ context: ModelContext, owner: ObjectIdentifier, prompt: CompletionPrompt) -> [Int] {
        if request?.owner != owner || request?.context != prompt.context {
            let message: [String: any Sendable] = ["role": "user", "content": CompletionChat.request(context: prompt.context)]
            // No thinking first (Qwen 3): the answer has to start right away.
            let frame = try? context.tokenizer.applyChatTemplate(messages: [message], tools: nil, additionalContext: ["enable_thinking": false])
            request = (owner, prompt.context, frame)
        }
        guard let frame = request?.tokens, !frame.isEmpty else {
            let tokens = context.tokenizer.encode(text: prompt.document, addSpecialTokens: true)
            return Array(tokens.suffix(Self.maxPromptTokens))
        }
        let text = context.tokenizer.encode(text: prompt.text, addSpecialTokens: false)
        return frame + text.suffix(max(0, Self.maxPromptTokens - frame.count))
    }

    /// A cache that holds the prompt up to the newest usable checkpoint, and the tokens still to be read (at least one).
    private func prime(_ context: ModelContext, owner: ObjectIdentifier, prompt: CompletionPrompt,
                       isCancelled: () -> Bool) throws -> (layers: [KVCache], fresh: [Int], all: [Int])? {
        let tokens = self.tokens(context, owner: owner, prompt: prompt)
        guard !tokens.isEmpty else { return nil }
        if lock.withLock({ () -> Bool in defer { dropCheckpoint = false }; return dropCheckpoint }) { checkpoint = nil }

        var layers: [KVCache]
        var read = 0
        if let saved = checkpoint, saved.owner == owner, saved.tokens.count < tokens.count, tokens.starts(with: saved.tokens) {
            layers = saved.layers.map { $0.copy() }
            read = saved.tokens.count
        } else {
            checkpoint = nil
            layers = context.model.newCache(parameters: nil)
        }
        // Move the checkpoint forward when the prompt has grown a step past it (or there is none yet).
        let target = max(0, ((tokens.count - Self.tail) / Self.step) * Self.step)
        if target - read >= Self.step {
            // In pieces: when a newer request comes in, keep what was read as the checkpoint and stop.
            while read < target {
                let end = min(read + Self.readChunk, target)
                _ = try TokenIterator(input: LMInput(tokens: MLXArray(Array(tokens[read ..< end]))), model: context.model, cache: layers,
                                      processor: nil, sampler: ArgMaxSampler(), prefillStepSize: 512, maxTokens: 0)
                read = end
                if read < target, isCancelled() { break }
            }
            let copies = layers.map { $0.copy() }
            eval(copies.flatMap { $0.state })
            checkpoint = Checkpoint(owner: owner, tokens: Array(tokens[..<read]), layers: copies)
            if read < target { return nil }
        }
        return (layers, Array(tokens[read...]), tokens)
    }

    /// The word bonus as token ids, and the vocabulary-sized array for it, rebuilt only when the words or the model change.
    private func bias(_ tokenizer: MLXLMCommon.Tokenizer, owner: ObjectIdentifier) -> (bias: [Int: Float], array: MLXArray?) {
        let (words, power, version) = lock.withLock { (favored, strength, biasVersion) }
        if let cached = biasCache, cached.owner == owner, cached.version == version { return (cached.bias, cached.array) }
        var result: [Int: Float] = [:]
        if power > 0 {
            for (word, weight) in words {
                // In the middle of a sentence a word starts with a space in most vocabularies.
                guard let token = tokenizer.encode(text: " " + word, addSpecialTokens: false).first else { continue }
                result[token] = max(result[token] ?? 0, Float(weight) * power * 2.5)
            }
        }
        biasCache = (owner, version, result, nil)
        return (result, nil)
    }

    private func keepBiasArray(_ array: MLXArray?, owner: ObjectIdentifier) {
        guard let array, var cached = biasCache, cached.owner == owner, cached.array == nil else { return }
        cached.array = array
        biasCache = cached
    }

    /// Text of `tokens` as it follows `anchor`. SentencePiece tokenizers drop the space at the start of a decoded text, so
    /// decoding the new tokens alone would glue the first word to the word before it.
    private func decode(_ tokenizer: MLXLMCommon.Tokenizer, _ tokens: [Int], after anchor: Int?) -> String {
        guard let anchor else { return tokenizer.decode(tokenIds: tokens, skipSpecialTokens: true) }
        let base = tokenizer.decode(tokenIds: [anchor], skipSpecialTokens: true)
        let whole = tokenizer.decode(tokenIds: [anchor] + tokens, skipSpecialTokens: true)
        return whole.hasPrefix(base) ? String(whole.dropFirst(base.count)) : tokenizer.decode(tokenIds: tokens, skipSpecialTokens: true)
    }

    private func stopIDs(_ context: ModelContext, _ stops: Set<String>) -> Set<Int> {
        var ids = context.configuration.eosTokenIds
        if let eos = context.tokenizer.eosTokenId { ids.insert(eos) }
        for stop in stops { if let id = context.tokenizer.convertTokenToId(stop) { ids.insert(id) } }
        return ids
    }

    private func generate(context: ModelContext, owner: ObjectIdentifier, prompt: CompletionPrompt, options: CompletionOptions, stops: Set<String>,
                          partial: (@Sendable (String) -> Void)?, isCancelled: () -> Bool) -> CompletionResult? {
        guard !isCancelled() else { return nil }
        // Mid-word, read the prompt without the word and let the model spell it again (see CompletionHealing): a word cut off by
        // the cursor tokenizes oddly, and the model would rather not go on from it than finish it.
        let healing = options.heal ? prompt.healed() : (prompt: prompt, pending: "")
        do {
            guard let (layers, fresh, all) = try prime(context, owner: owner, prompt: healing.prompt, isCancelled: isCancelled), !isCancelled() else { return nil }
            let bonus = bias(context.tokenizer, owner: owner)
            let sampler = ConfidenceSampler(bias: bonus.bias, biasArray: bonus.array)
            if !healing.pending.isEmpty {
                let tokenizer = context.tokenizer
                sampler.spell(healing.pending, after: all.last) { token, anchor in self.decode(tokenizer, [token], after: anchor) }
            }
            let stopIDs = stopIDs(context, stops)
            var kept: [Int] = []
            var text = ""
            var reported = 0
            var candidate = CompletionCandidate()
            var iterator = try TokenIterator(input: LMInput(tokens: MLXArray(fresh)), model: context.model, cache: layers,
                                             processor: nil, sampler: sampler, prefillStepSize: 512,
                                             maxTokens: options.maxTokens + (healing.pending.isEmpty ? 0 : 6))
            defer { keepBiasArray(sampler.biasArray, owner: owner) }
            var step = 0
            while let token = iterator.next() {
                let probability = step < sampler.probabilities.count ? sampler.probabilities[step] : 0
                let spelling = step < sampler.spelling.count && sampler.spelling[step]
                step += 1
                if isCancelled() || sampler.lost { return nil }
                // What only spells the word already typed is not part of the suggestion.
                if spelling {
                    kept.append(token)
                    continue
                }
                // Not sure any more (or the end): stop here, and never in the middle of a word.
                guard candidate.keep(probability: probability, isEnd: stopIDs.contains(token), firstBar: options.minFirstProbability,
                                     options: options,
                                     continuesWord: CompletionHealing.continuesWord(decode(context.tokenizer, [token], after: kept.last ?? all.last)))
                else { break }
                kept.append(token)
                text = decode(context.tokenizer, kept, after: all.last)
                // The word already typed comes first: the suggestion is what follows it.
                if !healing.pending.isEmpty {
                    guard text.hasPrefix(healing.pending) else { return nil }
                    text.removeFirst(healing.pending.count)
                }
                if let newline = text.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                    text = String(text[..<newline])
                    candidate.end()
                    break
                }
                if let typed = following.text, !CompletionFollowing.fits(text, typed: typed) { return nil }
                if text.completionWordCount > options.maxWords {
                    candidate.end(atWordLimit: true)
                    break
                }
                // Hand over each finished word right away, so the suggestion appears while the rest is still being written.
                let finished = CompletionStreaming.finishedWords(text)
                if finished > reported, let partial {
                    reported = finished
                    partial(text)
                }
            }
            return candidate.result(text: text)
        } catch {
            checkpoint = nil
            return nil
        }
    }

    /// Writes the greedy suggestion and the ones that start with the next likeliest tokens as rows of one batch: the prompt's
    /// cache is repeated per row, and every step reads one token per row (`[rows, 1]`), all at the same position, so it costs
    /// about what one row does. Returns the one to show (see `CompletionRanking`) and the others, for the memo. A model whose
    /// cache is not of a kind known to take rows this way (see `batchable`) writes the greedy row alone.
    private func generateRanked(context: ModelContext, owner: ObjectIdentifier, prompt: CompletionPrompt, options: CompletionOptions,
                                stops: Set<String>, isCancelled: () -> Bool) -> (shown: CompletionResult?, others: [CompletionResult]) {
        guard !isCancelled() else { return (nil, []) }
        do {
            guard let (layers, fresh, all) = try prime(context, owner: owner, prompt: prompt, isCancelled: isCancelled), !isCancelled() else { return (nil, []) }
            // The rest of the prompt, as one row: the logits for the first token.
            var state: LMOutput.State?
            var logits: MLXArray
            switch try context.model.prepare(LMInput(tokens: MLXArray(fresh)), cache: layers, windowSize: 512) {
            case .tokens(let rest):
                let output = context.model(rest[text: .newAxis], cache: layers, state: nil)
                state = output.state
                logits = output.logits[0..., -1, 0...]
            case .logits(let output):
                state = output.state
                logits = output.logits[0..., -1, 0...]
            }
            let raw = logits.asType(.float32)
            let bonus = bias(context.tokenizer, owner: owner)
            let biasArray = bonus.bias.isEmpty ? nil : (bonus.array?.dim(-1) == raw.dim(-1) ? bonus.array : Self.biasArray(bonus.bias, size: raw.dim(-1)))
            defer { keepBiasArray(biasArray, owner: owner) }
            let stopIDs = stopIDs(context, stops)
            let tokenizer = context.tokenizer

            // The first token of each row: the greedy one, then the likeliest others that do not spell the same word.
            let (mainToken, mainProbability) = Self.pick(raw, row: 0, bias: biasArray)
            var starts: [(token: Int, probability: Float)] = [(mainToken, mainProbability)]
            let others = min(options.candidates, candidateLimit) - 1
            if others > 0, state == nil, Self.batchable(layers) {
                let mainText = decode(tokenizer, [mainToken], after: all.last).trimmingCharacters(in: .whitespaces)
                let shifted = exp(raw - raw.max(axis: -1, keepDims: true))
                let total = shifted.sum().item(Float.self)
                let order = argSort(-raw, axis: -1)[0, 0 ..< (others + 3)].asType(.int32).asArray(Int32.self).map(Int.init)
                for token in order where starts.count <= others && token != mainToken && !stopIDs.contains(token) {
                    let probability = shifted[0, token].item(Float.self) / total
                    let text = decode(tokenizer, [token], after: all.last).trimmingCharacters(in: .whitespaces)
                    guard probability >= Self.minBranchProbability, !text.isEmpty,
                          mainText.isEmpty || (!mainText.hasPrefix(text) && !text.hasPrefix(mainText)) else { continue }
                    starts.append((token, probability))
                }
            }
            let rows = starts.count
            if rows > 1 {
                // The caches are classes: changing each one changes the cache the model reads.
                for var layer in layers {
                    // The meta state (a rotating cache's place in its window) stays; only the arrays get a row per candidate.
                    let meta = layer.metaState
                    layer.state = layer.state.map { concatenated(Array(repeating: $0, count: rows), axis: 0) }
                    layer.metaState = meta
                }
            }

            struct Row {
                var token: Int
                var kept: [Int] = []
                var text = ""
                var candidate = CompletionCandidate()
            }
            var sequences = starts.map { Row(token: $0.token) }
            /// Takes `token` (with `probability`) as the next one of row `index`, or ends it there.
            func take(_ token: Int, _ probability: Float, into index: Int) {
                let bar = index == 0 ? options.minFirstProbability : Self.minBranchProbability
                let previous = sequences[index].kept.last ?? all.last
                guard sequences[index].candidate.keep(probability: probability, isEnd: stopIDs.contains(token), firstBar: bar, options: options,
                                                      continuesWord: CompletionHealing.continuesWord(decode(tokenizer, [token], after: previous)))
                else { return }
                sequences[index].kept.append(token)
                sequences[index].token = token
                var text = decode(tokenizer, sequences[index].kept, after: all.last)
                if let newline = text.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                    text = String(text[..<newline])
                    sequences[index].candidate.end()
                }
                sequences[index].text = text
                if text.completionWordCount > options.maxWords { sequences[index].candidate.end(atWordLimit: true) }
            }
            for (index, start) in starts.enumerated() { take(start.token, start.probability, into: index) }
            for _ in 1..<max(options.maxTokens, 2) {
                if isCancelled() { return (nil, []) }
                guard sequences.contains(where: { !$0.candidate.done }) else { break }
                // Every row reads a token, also one that is done (its last again): the rows stay the same length.
                let input = MLXArray(sequences.map { Int32($0.token) }).reshaped([rows, 1])
                let output = context.model(LMInput.Text(tokens: input), cache: layers, state: state)
                state = output.state
                let step = output.logits[0..., -1, 0...].asType(.float32)
                for index in sequences.indices where !sequences[index].candidate.done {
                    let (token, probability) = Self.pick(step, row: index, bias: biasArray)
                    take(token, probability, into: index)
                }
                // Typed past everything written so far: this request has nothing left to give.
                if let typed = following.text, !sequences.contains(where: { CompletionFollowing.fits($0.text, typed: typed) }) { return (nil, []) }
            }
            let results = following.keep(sequences.map { $0.candidate.result(text: $0.text) })
            guard let pick = CompletionRanking.best(results, minFirstProbability: options.minFirstProbability) else {
                return (nil, results.dropFirst().compactMap { $0 })
            }
            return (results[pick], results.indices.filter { $0 != pick }.compactMap { results[$0] })
        } catch {
            checkpoint = nil
            return (nil, [])
        }
    }

    /// Caches known to take a row per candidate by repeating their arrays: plain and rotating key-value caches (most models,
    /// Gemma's sliding window). Others (quantized, chunked, the state of hybrid models) write the greedy row alone, rather than
    /// risk a shape MLX would stop the app on.
    private static func batchable(_ layers: [KVCache]) -> Bool {
        !layers.isEmpty && layers.allSatisfy { type(of: $0) == KVCacheSimple.self || type(of: $0) == RotatingKVCache.self }
    }

    /// A candidate starts with a token at least this likely (as with the llama engine).
    private static let minBranchProbability: Float = 0.03

    /// The most likely token of `row` after the word bonus, with its probability before the bonus (softmax over all tokens).
    private static func pick(_ logits: MLXArray, row: Int, bias: MLXArray?) -> (Int, Float) {
        let raw = logits[row]
        let scores = bias.map { raw + $0 } ?? raw
        let token = argMax(scores, axis: -1).item(Int.self)
        let shifted = exp(raw - raw.max())
        return (token, (shifted[token] / shifted.sum()).item(Float.self))
    }

    private static func biasArray(_ bias: [Int: Float], size: Int) -> MLXArray {
        var values = [Float](repeating: 0, count: size)
        for (token, bonus) in bias where token >= 0 && token < size { values[token] = bonus }
        return MLXArray(values)
    }

    /// With `followedBy`, ranked by how well that text goes on after each word, as `LlamaCompleter.rankedWords` does.
    private func rankedWords(context: ModelContext, owner: ObjectIdentifier, prompt: CompletionPrompt, excluding: String,
                             followedBy: String, count: Int, isCancelled: () -> Bool) -> [String] {
        var text = prompt
        while text.text.last == " " { text.text.removeLast() }
        do {
            guard !isCancelled(), let (layers, fresh, all) = try prime(context, owner: owner, prompt: text, isCancelled: isCancelled) else { return [] }
            let bonus = bias(context.tokenizer, owner: owner)
            let first = ConfidenceSampler(bias: bonus.bias, biasArray: bonus.array, candidates: count * 4)
            // Reading the prompt leaves the cache at its end (the sampled token is not read yet): a starting point for every
            // candidate word.
            _ = try TokenIterator(input: LMInput(tokens: MLXArray(fresh)), model: context.model, cache: layers,
                                  processor: nil, sampler: first, prefillStepSize: 512, maxTokens: 1)
            let start = layers.map { $0.copy() }
            let stopIDs = stopIDs(context, [])
            let following = followedBy.isEmpty ? []
                : Array(context.tokenizer.encode(text: followedBy, addSpecialTokens: false).prefix(CompletionWords.fitTokens))
            var results: [String] = []
            var scores: [Float] = []
            for (rank, candidate) in first.candidates.enumerated() {
                if isCancelled() || results.count == count { break }
                if stopIDs.contains(candidate) { continue }
                var pieces = [candidate]
                var iterator = try TokenIterator(input: LMInput(tokens: MLXArray([candidate])), model: context.model,
                                                 cache: start.map { $0.copy() }, processor: nil, sampler: ArgMaxSampler(),
                                                 prefillStepSize: 512, maxTokens: 4)
                while let next = iterator.next() {
                    // The rest of the same word: letters, and no space before them.
                    let piece = decode(context.tokenizer, [next], after: pieces.last)
                    guard let character = piece.first, character.isLetter || character == "'" else { break }
                    pieces.append(next)
                }
                guard let entry = CompletionWords.acceptable(decode(context.tokenizer, pieces, after: all.last), excluding: excluding,
                                                             among: results) else { continue }
                if !following.isEmpty {
                    // How well the rest of the sentence goes on after this word: a filler ("very", "please") that fits what
                    // comes before but not what comes after ranks low.
                    let fit = try fit(context, of: following, after: pieces, from: start)
                    scores.append(first.candidateLogProbabilities[rank] + fit)
                }
                results.append(entry)
            }
            guard !following.isEmpty else { return results }
            return results.indices.sorted { (scores[$0], -$0) > (scores[$1], -$1) }.map { results[$0] }
        } catch {
            checkpoint = nil
            return []
        }
    }
}

extension BrainCompleter {
    /// The summed log probability of the word's pieces after its first and of `following` after the word, read as one batch
    /// from a copy of `start` (the cache at the end of the prompt).
    fileprivate func fit(_ context: ModelContext, of following: [Int], after pieces: [Int], from start: [KVCache]) throws -> Float {
        let read = pieces + following.dropLast()
        let targets = Array(pieces.dropFirst()) + following
        let input = MLXArray(read.map(Int32.init)).reshaped([1, read.count])
        let output = context.model(LMInput.Text(tokens: input), cache: start.map { $0.copy() }, state: nil)
        // Row i holds the logits after read[i], so it scores targets[i].
        let rows = output.logits[0].asType(.float32)
        let picked = rows[MLXArray((0 ..< targets.count).map(Int32.init)), MLXArray(targets.map(Int32.init))]
        return (picked.sum() - logSumExp(rows, axis: -1).sum()).item(Float.self)
    }
}

/// Greedy choice with the word bonus, remembering how sure the model was of each token (before the bonus) and, when asked,
/// the most likely first tokens. Mid-word it first spells the word already typed (see `spell`).
private final class ConfidenceSampler: LogitSampler {
    let bias: [Int: Float]
    let wanted: Int
    private(set) var biasArray: MLXArray?
    private(set) var probabilities: [Float] = []
    private(set) var candidates: [Int] = []
    /// The log probability of each of `candidates` (before the bonus).
    private(set) var candidateLogProbabilities: [Float] = []
    /// Per token: it only spelled the word already typed.
    private(set) var spelling: [Bool] = []
    /// No likely token spells the word already typed: there is no suggestion.
    private(set) var lost = false
    /// The bytes of the typed word still to be spelled, the token before, and how a token reads after another.
    private var required: [UInt8] = []
    private var previous: Int?
    private var reads: ((Int, Int?) -> String)?
    /// The most likely tokens looked through for one that spells the word.
    private static let spellCandidates = 256

    init(bias: [Int: Float], biasArray: MLXArray?, candidates: Int = 0) {
        self.bias = bias
        self.biasArray = biasArray
        wanted = candidates
    }

    /// The first tokens must spell `word` (the word the cursor is in, with the spaces before it) after the token `anchor`.
    func spell(_ word: String, after anchor: Int?, reads: @escaping (Int, Int?) -> String) {
        required = Array(word.utf8)
        previous = anchor
        self.reads = reads
    }

    func sample(logits: MLXArray) -> MLXArray {
        let raw = logits.asType(.float32)
        var scores = raw
        if !bias.isEmpty {
            if biasArray == nil || biasArray?.dim(-1) != raw.dim(-1) {
                var values = [Float](repeating: 0, count: raw.dim(-1))
                for (token, bonus) in bias where token >= 0 && token < values.count { values[token] = bonus }
                biasArray = MLXArray(values)
            }
            if let biasArray { scores = raw + biasArray }
        }
        if !required.isEmpty, let reads { return spelled(raw: raw, scores: scores, reads: reads) }
        spelling.append(false)
        let token = argMax(scores, axis: -1)
        let id = token.item(Int.self)
        // Softmax over the raw logits, for the chosen token only.
        let shifted = exp(raw - raw.max(axis: -1, keepDims: true))
        probabilities.append((shifted[0, id] / shifted.sum()).item(Float.self))
        if wanted > 0, candidates.isEmpty {
            let order = argSort(-scores, axis: -1)[0, 0 ..< wanted]
            candidates = order.asType(.int32).asArray(Int32.self).map(Int.init)
            let logs = raw[0] - logSumExp(raw[0], axis: -1)
            candidateLogProbabilities = logs[order].asArray(Float.self)
        }
        return token
    }

    /// The most likely token that fits the word still to be spelled, with its probability among the tokens that fit.
    private func spelled(raw: MLXArray, scores: MLXArray, reads: (Int, Int?) -> String) -> MLXArray {
        let count = min(Self.spellCandidates, raw.dim(-1))
        let order = argSort(-scores, axis: -1)[0, 0 ..< count].asType(.int32).asArray(Int32.self).map(Int.init)
        var fitting: [Int] = []
        for id in order where CompletionHealing.fits(Array(reads(id, previous).utf8), required) {
            fitting.append(id)
            if fitting.count == 8 { break }
        }
        // A name or a rare word: none of the likely tokens spells it. Look through the rest of the vocabulary rather than give
        // up (rare: the likely tokens nearly always include a piece of the word).
        if fitting.isEmpty, count < raw.dim(-1) {
            let rest = argSort(-scores, axis: -1)[0, count ..< raw.dim(-1)].asType(.int32).asArray(Int32.self).map(Int.init)
            for id in rest where CompletionHealing.fits(Array(reads(id, previous).utf8), required) {
                fitting.append(id)
                if fitting.count == 8 { break }
            }
        }
        guard let best = fitting.first else {
            lost = true
            probabilities.append(0)
            spelling.append(false)
            return argMax(scores, axis: -1)
        }
        let shifted = exp(raw - raw.max(axis: -1, keepDims: true))
        let weights = fitting.map { shifted[0, $0].item(Float.self) }
        let total = weights.reduce(0, +)
        probabilities.append(total > 0 ? weights[0] / total : 0)
        let bytes = Array(reads(best, previous).utf8)
        spelling.append(bytes.count <= required.count)
        required.removeFirst(min(bytes.count, required.count))
        previous = best
        return MLXArray([UInt32(best)])
    }
}
