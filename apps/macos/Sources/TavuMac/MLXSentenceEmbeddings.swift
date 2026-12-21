import Foundation
import MLX
import MLXEmbedders
import MLXLMCommon
import Tokenizers

/// GPU-backed multilingual sentence embeddings. The model and tokenizer are
/// bundled with the app; MLX executes the batches directly on Apple silicon.
final class MLXSentenceEmbeddingProvider: SentenceEmbeddingProvider {
    static let modelName = "paraphrase-multilingual-MiniLM-L12-v2"

    private let container: EmbedderModelContainer
    private let batchSize: Int

    static func load(batchSize: Int = 128) async throws -> MLXSentenceEmbeddingProvider {
        let directory = try SentenceEmbeddingAssets.modelDirectory(named: modelName)
        let container = try await EmbedderModelFactory.shared.loadContainer(
            from: directory,
            using: HuggingFaceTokenizerLoader()
        )
        return MLXSentenceEmbeddingProvider(container: container, batchSize: batchSize)
    }

    private init(container: EmbedderModelContainer, batchSize: Int) {
        self.container = container
        self.batchSize = batchSize
    }

    func vectors(for texts: [String], progress: @escaping (Double) -> Void) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }

        let prepared = await container.perform { context in
            texts.enumerated().flatMap { item in
                let tokens = context.tokenizer.encode(text: item.element, addSpecialTokens: true)
                return sentenceTokenWindows(tokens.isEmpty ? [0, 2] : tokens).map {
                    (index: item.offset, tokens: $0)
                }
            }
        }.sorted { $0.tokens.count < $1.tokens.count }

        var sums = Array(repeating: [Float](), count: texts.count)
        var counts = Array(repeating: 0, count: texts.count)
        for start in stride(from: 0, to: prepared.count, by: batchSize) {
            try Task.checkCancellation()
            let end = min(prepared.count, start + batchSize)
            let items = Array(prepared[start..<end])
            let longest = items.map(\.tokens.count).max() ?? 1
            let sequenceLength = [16, 32, 64, 128].first(where: { $0 >= longest }) ?? 128

            let vectors = await container.perform { context in
                let tokenRows = items.map { item in
                    item.tokens + Array(repeating: 1, count: sequenceLength - item.tokens.count)
                }
                let input = stacked(tokenRows.map { MLXArray($0.map(Int32.init)) })
                let mask = input .!= 1
                let tokenTypes = MLXArray.zeros(like: input)
                let output = context.model(
                    input,
                    positionIds: nil,
                    tokenTypeIds: tokenTypes,
                    attentionMask: mask
                )
                let pooled = context.pooling(output, mask: mask, normalize: true)
                pooled.eval()
                return pooled.map { $0.asArray(Float.self) }
            }

            for (offset, vector) in vectors.enumerated() {
                let index = items[offset].index
                if sums[index].isEmpty {
                    sums[index] = vector
                } else {
                    for component in vector.indices { sums[index][component] += vector[component] }
                }
                counts[index] += 1
            }
            progress(Double(end) / Double(prepared.count))
            await Task.yield()
        }

        guard counts.allSatisfy({ $0 > 0 }) else { throw SentenceEmbeddingAssets.invalidOutputError() }
        return sums.enumerated().map { index, sum in
            var vector = sum.map { $0 / Float(counts[index]) }
            let magnitude = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
            if magnitude > 0 {
                for component in vector.indices { vector[component] /= magnitude }
            }
            return vector
        }
    }
}

/// MiniLM accepts at most 128 tokens. Preserve both special tokens and use a
/// small overlap so that meaning around a window boundary is represented in
/// both pooled vectors instead of silently truncating the paragraph.
func sentenceTokenWindows(_ tokens: [Int], limit: Int = 128, overlap: Int = 16) -> [[Int]] {
    guard tokens.count > limit, tokens.count >= 2 else { return [tokens] }
    let first = tokens[0]
    let last = tokens[tokens.count - 1]
    let content = Array(tokens.dropFirst().dropLast())
    let capacity = limit - 2
    let stride = max(1, capacity - overlap)
    var windows: [[Int]] = []
    var start = 0
    while start < content.count {
        let end = min(content.count, start + capacity)
        windows.append([first] + Array(content[start..<end]) + [last])
        if end == content.count { break }
        start += stride
    }
    return windows
}

private struct HuggingFaceTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let tokenizer = try await AutoTokenizer.from(modelFolder: directory, strict: false)
        return TokenizerBridge(tokenizer)
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let tokenizer: Tokenizers.Tokenizer

    init(_ tokenizer: Tokenizers.Tokenizer) {
        self.tokenizer = tokenizer
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        tokenizer.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenizer.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }
    var bosToken: String? { tokenizer.bosToken }
    var eosToken: String? { tokenizer.eosToken }
    var unknownToken: String? { tokenizer.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        throw MLXLMCommon.TokenizerError.missingChatTemplate
    }
}
