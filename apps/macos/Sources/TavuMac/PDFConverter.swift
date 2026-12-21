import CoreGraphics
import Foundation
import NaturalLanguage

protocol OCRProvider: Sendable {
    var id: String { get }
    func recognize(_ image: CGImage) async throws -> [OCRLine]
}

struct NativePDFConverter {
    var pageProvider: any PDFPageProvider = PDFKitPageProvider()
    var ocrProvider: any OCRProvider = VisionOCRProvider()
    var layoutAnalyzer = PDFLayoutAnalyzer()
    var bookAssembler = PDFBookAssembler()
    var bookBuilder: any NativeBookBuilding = NativeEPUBBookBuilder()
    private let sourceClassifier = PDFPageSourceClassifier()

    func convert(url: URL, progress: @escaping (Double, String) -> Void) async throws -> Data {
        progress(0.02, "Preparing pages…")
        let document = try pageProvider.document(from: url)
        guard !document.pages.isEmpty else { throw PDFConversionError.noPages }

        var recognized: [RecognizedPDFPage] = []
        let contentPages = document.pages.filter { !$0.isCover }
        for (index, page) in contentPages.enumerated() {
            try Task.checkCancellation()
            let lines: [OCRLine]
            // Fixture/custom providers may not run PDFKit preflight. Classify
            // their lines here as well so the converter has one decision path.
            let sourceProfile = page.sourceProfile.kind == .unknown
                ? sourceClassifier.classify(lines: page.textLines, composition: page.sourceProfile.composition)
                : page.sourceProfile
            if sourceProfile.textStrategy == .native {
                progress(0.06 + Double(index) / Double(max(1, contentPages.count)) * 0.62, "Reading page \(index + 1) of \(contentPages.count)…")
                lines = try await repairNativeDisplayHeadings(on: page)
            } else {
                progress(0.06 + Double(index) / Double(max(1, contentPages.count)) * 0.62, "Recognizing page \(index + 1) of \(contentPages.count)…")
                lines = try await recognize(page)
            }
            recognized.append(.init(page: page, lines: lines))
        }

        progress(0.7, "Recovering layout and illustrations…")
        try Task.checkCancellation()
        let analyzed = layoutAnalyzer.analyze(recognized)
        progress(0.86, "Building book structure…")
        let sample = analyzed.flatMap(\.blocks).compactMap(\.text).prefix(40).joined(separator: " ")
        let language = NLLanguageRecognizer.dominantLanguage(for: sample)?.rawValue ?? "und"
        let cover = document.pages.first(where: \.isCover).flatMap { PDFImageCodec.jpeg($0.image, quality: 0.9) }
        let book = bookAssembler.assemble(
            pages: analyzed,
            fallbackTitle: document.title ?? url.deletingPathExtension().lastPathComponent,
            metadataAuthor: document.author,
            language: language,
            coverJPEG: cover
        )
        progress(0.94, "Building EPUB…")
        return try bookBuilder.build(book: book)
    }

    /// Embedded text is normally preferable to OCR, but decorative section
    /// headings are a recurring exception: their custom glyphs often have a
    /// completely wrong Unicode mapping while the surrounding prose is sound.
    /// Re-recognize only large, short, centered display lines and replace one
    /// only when OCR finds an exact conventional publishing heading.
    private func repairNativeDisplayHeadings(on page: RenderedPDFPage) async throws -> [OCRLine] {
        let heights = page.textLines.map(\.box.height).filter { $0 > 0 }.sorted()
        guard let medianHeight = heights.isEmpty ? nil : heights[heights.count / 2] else { return page.textLines }
        var repaired = page.textLines
        for index in repaired.indices {
            let line = repaired[index]
            let wordCount = line.text.split(whereSeparator: \.isWhitespace).count
            let isKnownBodyHeading = line.text.range(
                of: #"^\s*(?:chapter|part|book|volume|section)\b"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            let isKnownFrontMatterHeading = line.text.range(
                of: #"\b(?:contents|preface|foreword|introduction|index|appendix|bibliography|acknowledg(?:e)?ments?)\b"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            let isDisplayLine = wordCount <= 4
                && !isKnownBodyHeading
                && !isKnownFrontMatterHeading
                && line.box.height >= max(0.018, medianHeight * 1.35)
                && line.box.width < 0.72
                && abs(line.box.midX - 0.5) < 0.18
                && line.box.midY > 0.52
            guard isDisplayLine, let crop = displayCrop(for: line.box, in: page.image) else { continue }
            let observations = try await ocrProvider.recognize(crop)
            let candidates = observations.flatMap { [$0.text] + $0.alternatives }
            guard let heading = PDFStructuralVocabulary.preferredHeading(from: candidates, box: line.box) else { continue }
            if ProcessInfo.processInfo.environment["TAVU_PDF_DIAGNOSTICS"] == "1" {
                print("PDFHEADING page=\(page.physicalPage) native=\(line.text.debugDescription) repaired=\(heading.debugDescription) candidates=\(candidates.prefix(8))")
            }
            repaired[index] = OCRLine(
                text: heading,
                confidence: observations.first?.confidence ?? line.confidence,
                box: line.box,
                alternatives: candidates.filter { $0 != heading }
            )
        }
        return repaired
    }

    private func displayCrop(for box: CGRect, in image: CGImage) -> CGImage? {
        let padX = max(0.025, box.width * 0.3)
        let padY = max(0.02, box.height * 0.9)
        let normalized = CGRect(
            x: max(0, box.minX - padX),
            y: max(0, box.minY - padY),
            width: min(1, box.maxX + padX) - max(0, box.minX - padX),
            height: min(1, box.maxY + padY) - max(0, box.minY - padY)
        )
        let pixels = CGRect(
            x: normalized.minX * CGFloat(image.width),
            y: (1 - normalized.maxY) * CGFloat(image.height),
            width: normalized.width * CGFloat(image.width),
            height: normalized.height * CGFloat(image.height)
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !pixels.isNull, pixels.width >= 2, pixels.height >= 2 else { return nil }
        return image.cropping(to: pixels)
    }

    private func recognize(_ page: RenderedPDFPage) async throws -> [OCRLine] {
        guard let split = columnSplit(in: page.textLines) else {
            return try await ocrProvider.recognize(page.image)
        }
        let splitX = min(page.image.width - 1, max(1, Int(CGFloat(page.image.width) * split)))
        let leftRect = CGRect(x: 0, y: 0, width: splitX, height: page.image.height)
        let rightRect = CGRect(x: splitX, y: 0, width: page.image.width - splitX, height: page.image.height)
        guard let leftImage = page.image.cropping(to: leftRect),
              let rightImage = page.image.cropping(to: rightRect) else {
            return try await ocrProvider.recognize(page.image)
        }
        async let leftLines = ocrProvider.recognize(leftImage)
        async let rightLines = ocrProvider.recognize(rightImage)
        let left = try await leftLines.map { line in
            OCRLine(text: line.text, confidence: line.confidence, box: CGRect(
                x: line.box.minX * split, y: line.box.minY,
                width: line.box.width * split, height: line.box.height
            ), alternatives: line.alternatives)
        }
        let right = try await rightLines.map { line in
            OCRLine(text: line.text, confidence: line.confidence, box: CGRect(
                x: split + line.box.minX * (1 - split), y: line.box.minY,
                width: line.box.width * (1 - split), height: line.box.height
            ), alternatives: line.alternatives)
        }
        return left + right
    }

    private func columnSplit(in lines: [OCRLine]) -> CGFloat? {
        let candidates = lines.filter { (0.18...0.55).contains($0.box.width) && $0.text.count >= 12 }
        let left = candidates.filter { $0.box.midX < 0.5 }
        let right = candidates.filter { $0.box.midX >= 0.5 }
        guard left.count >= 4, right.count >= 4 else { return nil }
        let leftCenter = left.map(\.box.midX).sorted()[left.count / 2]
        let rightCenter = right.map(\.box.midX).sorted()[right.count / 2]
        // Boundaries reported by damaged PDF text layers often overlap even
        // across a visible gutter. Two separated center clusters still tell us
        // where to crop before OCR, which also improves recognition accuracy.
        guard rightCenter - leftCenter >= 0.18 else { return nil }
        return (leftCenter + rightCenter) / 2
    }
}

enum PDFConversionError: LocalizedError {
    case unreadable
    case noPages

    var errorDescription: String? {
        switch self {
        case .unreadable: "The PDF could not be opened."
        case .noPages: "The PDF contains no pages."
        }
    }
}
