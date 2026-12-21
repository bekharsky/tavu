import Foundation

protocol SentenceEmbeddingProvider {
    func vectors(for texts: [String], progress: @escaping (Double) -> Void) async throws -> [[Float]]
}

enum SentenceEmbeddingAssets {
    static func invalidOutputError() -> NSError {
        NSError(
            domain: "Tavu.Embeddings", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "The multilingual model returned an invalid result."]
        )
    }

    static func modelDirectory(named modelName: String) throws -> URL {
        let manager = FileManager.default
        let relative = "Models/\(modelName)"
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["TAVU_MODEL_DIR"] {
            candidates.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(relative, isDirectory: true))
        }
        var working = URL(fileURLWithPath: manager.currentDirectoryPath, isDirectory: true)
        for _ in 0..<5 {
            candidates.append(working.appendingPathComponent("data/macos/models/\(modelName)", isDirectory: true))
            working.deleteLastPathComponent()
        }
        if let directory = candidates.first(where: { manager.fileExists(atPath: $0.path) }) { return directory }
        throw NSError(
            domain: "Tavu.Embeddings", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The multilingual alignment model is missing."]
        )
    }
}
