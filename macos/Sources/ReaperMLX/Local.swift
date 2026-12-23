import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import ReaperCore
import Tokenizers

/// Asks an on-device model a yes/no question and reads the answer from the
/// next-token probabilities, so nothing is generated. One email at a time.
public actor LocalModel: LocalClassifier {
    /// `bar` is the raw Yes probability to delete at, found with `reaper-check
    /// labels`: models differ in how sure they sound. On 125 hand-labelled
    /// emails Qwen3.5 4B ranked as well as Claude Sonnet, within the noise.
    /// Llama 3.2 3B, LFM2.5 8B-A1B, Gemma 4 E4B and Qwen3.5 9B did worse.
    public static let choices: [(id: String, name: String, bar: Double)] = [
        ("mlx-community/Qwen3.5-4B-MLX-4bit", "Qwen3.5 4B (3.1 GB)", 0.15)
    ]

    /// Moves `bar` to the app's own delete bar (0.7), keeping the order.
    static func calibrate(_ p: Double, bar: Double) -> Double {
        func logit(_ x: Double) -> Double { log(x / (1 - x)) }
        let x = min(max(p, 1e-6), 1 - 1e-6)
        return 1 / (1 + exp(-(logit(x) - logit(bar) + logit(Config(email: "").deleteConfidence))))
    }

    private struct Loaded: Sendable {
        var container: ModelContainer
        var yes: [Int]
        var no: [Int]
        var shared = Prefix()
    }

    /// The start every prompt has in common (the instructions), already read
    /// by the model. Only touched inside the container's `perform`.
    private final class Prefix: @unchecked Sendable {
        var tokens: [Int] = []
        var cache: [any KVCache] = []
        var last: [Int] = []
    }

    private var current: (id: String, task: Task<Loaded, Error>)?
    private let onProgress: @Sendable (Double?) -> Void

    /// `onProgress` gets the download fraction while a model loads, then nil.
    public init(onProgress: @escaping @Sendable (Double?) -> Void = { _ in }) {
        self.onProgress = onProgress
    }

    private func model(_ id: String) async throws -> Loaded {
        if current?.id != id {
            unload()
            let report = onProgress
            current = (
                id,
                Task {
                    defer { report(nil) }
                    // Keeps freed buffers from piling up on a small Mac
                    Memory.cacheLimit = 256 << 20
                    let c = try await LLMModelFactory.shared.loadContainer(
                        from: #hubDownloader(), using: #huggingFaceTokenizerLoader(),
                        configuration: ModelConfiguration(id: id),
                        progress: .download { report($0.fractionCompleted) })
                    let (yes, no) = await c.perform { context in
                        func ids(_ words: [String]) -> [Int] {
                            words.compactMap {
                                let t = context.tokenizer.encode(text: $0, addSpecialTokens: false)
                                return t.count == 1 ? t[0] : nil
                            }
                        }
                        return (ids(["Yes", "yes", " Yes", " yes"]), ids(["No", "no", " No", " no"]))
                    }
                    guard !yes.isEmpty, !no.isEmpty else {
                        throw ReaperError("\(id) can't answer yes or no in one token")
                    }
                    return Loaded(container: c, yes: yes, no: no)
                }
            )
        }
        do { return try await current!.task.value } catch {
            if current?.id == id { current = nil }
            if error is CancellationError { throw error }
            throw FatalAIError(message: "The model on this Mac didn't load: \(error.localizedDescription)")
        }
    }

    public func unload() {
        current = nil
        Memory.clearCache()
    }

    public func classify(_ messages: [ReaperCore.ChatMessage], model id: String) async throws -> Verdict {
        let m = try await model(id)
        let (yes, no, shared) = (m.yes, m.no, m.shared)
        let chat = messages.map { ["role": $0.role, "content": $0.content] }
        let pYes = try await m.container.perform { context -> Float in
            var tokens = try context.tokenizer.applyChatTemplate(
                messages: chat, tools: nil, additionalContext: ["enable_thinking": false])
            // Reasoning models: an empty thinking section, so the next token is the answer
            let end = context.tokenizer.decode(tokenIds: Array(tokens.suffix(8)))
            if id.contains("Qwen3") || id.contains("LFM2.5-8B"), !end.contains("</think>") {
                let close = end.contains("<think>") ? "\n</think>\n\n" : "<think>\n\n</think>\n\n"
                tokens += context.tokenizer.encode(text: close, addSpecialTokens: false)
            }
            guard !tokens.isEmpty else { throw ReaperError("empty prompt") }
            let input = MLXArray(tokens.map(Int32.init))[.newAxis]
            // All but the last token only fill the cache: evaluating it alone
            // never materialises logits for the whole prompt
            func read(_ from: Int, _ to: Int, _ cache: [any KVCache]) {
                var at = from
                while at < to {
                    let next = min(at + 512, to)
                    _ = context.model(input[0..., at..<next], cache: cache)
                    eval(cache.flatMap { $0.innerState() })
                    at = next
                }
            }
            if shared.tokens.isEmpty || !tokens.starts(with: shared.tokens) {
                let same = min(zip(tokens, shared.last).prefix { $0 == $1 }.count, tokens.count - 1)
                shared.tokens = same >= 64 ? Array(tokens[..<same]) : []
                shared.cache = try context.model.newCache(parameters: nil)
                read(0, shared.tokens.count, shared.cache)
            }
            shared.last = tokens
            let cache = shared.tokens.isEmpty ? try context.model.newCache(parameters: nil) : shared.cache.map { $0.copy() }
            let at = tokens.count - 1
            read(shared.tokens.count, at, cache)
            let logits = context.model(input[0..., at...], cache: cache)[0, -1].asType(.float32)
            let y = logSumExp(logits[MLXArray(yes.map(Int32.init))])
            let n = logSumExp(logits[MLXArray(no.map(Int32.init))])
            return sigmoid(y - n).item(Float.self)
        }
        let bar = Self.choices.first { $0.id == id }?.bar ?? Config(email: "").deleteConfidence
        let p = Self.calibrate(Double(pYes), bar: bar)
        return Verdict(delete: p >= 0.5, confidence: max(p, 1 - p))
    }
}
