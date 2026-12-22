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
    public static let choices: [(id: String, name: String)] = [
        ("mlx-community/Llama-3.2-3B-Instruct-4bit", "Llama 3.2 3B (1.8 GB)"),
        ("mlx-community/LFM2-8B-A1B-4bit", "LFM2 8B-A1B, mixture of experts (4.7 GB)"),
        ("mlx-community/Qwen3-4B-4bit", "Qwen3 4B (2.3 GB)"),
    ]

    private struct Loaded: Sendable {
        var container: ModelContainer
        var yes: [Int]
        var no: [Int]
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
            throw error
        }
    }

    public func unload() {
        current = nil
        Memory.clearCache()
    }

    public func classify(_ messages: [ReaperCore.ChatMessage], model id: String) async throws -> Verdict {
        let m = try await model(id)
        let (yes, no) = (m.yes, m.no)
        let chat = messages.map { ["role": $0.role, "content": $0.content] }
        let pYes = try await m.container.perform { context -> Float in
            var tokens = try context.tokenizer.applyChatTemplate(messages: chat)
            if id.contains("Qwen3") {  // skip its thinking section
                tokens += context.tokenizer.encode(text: "<think>\n\n</think>\n\n", addSpecialTokens: false)
            }
            guard !tokens.isEmpty else { throw ReaperError("empty prompt") }
            let cache = try context.model.newCache(parameters: nil)
            let input = MLXArray(tokens.map(Int32.init))[.newAxis]
            // All but the last token only fill the cache: evaluating it alone
            // never materialises logits for the whole prompt
            var at = 0
            while at < tokens.count - 1 {
                let end = min(at + 512, tokens.count - 1)
                _ = context.model(input[0..., at..<end], cache: cache)
                eval(cache.flatMap { $0.innerState() })
                at = end
            }
            let logits = context.model(input[0..., at...], cache: cache)[0, -1].asType(.float32)
            let y = logSumExp(logits[MLXArray(yes.map(Int32.init))])
            let n = logSumExp(logits[MLXArray(no.map(Int32.init))])
            return sigmoid(y - n).item(Float.self)
        }
        return Verdict(delete: pYes >= 0.5, confidence: Double(max(pYes, 1 - pYes)))
    }
}
