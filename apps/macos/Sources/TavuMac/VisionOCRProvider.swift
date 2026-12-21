import CoreGraphics
import Vision

struct VisionOCRProvider: OCRProvider {
    let id = "apple-vision"

    func recognize(_ image: CGImage) async throws -> [OCRLine] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            request.customWords = PDFStructuralVocabulary.ocrCustomWords
            request.minimumTextHeight = 0.006
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { observation in
                let candidates = observation.topCandidates(5)
                guard let candidate = candidates.first else { return nil }
                return OCRLine(
                    text: candidate.string,
                    confidence: candidate.confidence,
                    box: observation.boundingBox,
                    alternatives: candidates.dropFirst().map(\.string)
                )
            }
        }.value
    }
}
