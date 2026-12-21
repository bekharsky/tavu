import AppKit
import PDFKit

protocol PDFPageProvider {
    func document(from url: URL) throws -> RenderedPDFDocument
}

struct PDFKitPageProvider: PDFPageProvider {
    var scale: CGFloat = 2.5
    var firstPhysicalPage: Int = 1
    /// Used by preview/export tooling to process an initial physical-page range
    /// without changing how the app converts a complete book.
    var maximumPhysicalPages: Int?
    /// Optional one-based, inclusive ranges used by calibration tooling. When
    /// present, these take precedence over the contiguous preview range.
    var physicalPageRanges: [ClosedRange<Int>]?
    private let sourceClassifier = PDFPageSourceClassifier()
    private let compositionAnalyzer = PDFPageCompositionAnalyzer()

    init(
        scale: CGFloat = 2.5,
        firstPhysicalPage: Int = 1,
        maximumPhysicalPages: Int? = nil,
        physicalPageRanges: [ClosedRange<Int>]? = nil
    ) {
        self.scale = scale
        self.firstPhysicalPage = firstPhysicalPage
        self.maximumPhysicalPages = maximumPhysicalPages
        self.physicalPageRanges = physicalPageRanges
    }

    func document(from url: URL) throws -> RenderedPDFDocument {
        guard let pdf = PDFDocument(url: url), pdf.pageCount > 0 else { throw PDFConversionError.unreadable }
        var output: [RenderedPDFPage] = []
        var beginsWithCoverSpread = false

        for index in selectedPageIndices(pageCount: pdf.pageCount) {
            guard let page = pdf.page(at: index), let raster = render(page) else { continue }
            let textLines = nativeTextLines(page)
            let composition = page.pageRef.map(compositionAnalyzer.analyze) ?? .init()
            let sourceProfile = sourceClassifier.classify(lines: textLines, composition: composition)
            if isSpread(raster) {
                if index == 0 {
                    beginsWithCoverSpread = true
                    if let right = half(raster, side: .right) {
                        let halfLines = lines(textLines, for: .right)
                        output.append(.init(image: right, physicalPage: 1, side: .right, isCover: true, textLines: halfLines, sourceProfile: sourceClassifier.classify(lines: halfLines, composition: composition)))
                    }
                } else if beginsWithCoverSpread && index == pdf.pageCount - 1 {
                    if let left = half(raster, side: .left) {
                        let halfLines = lines(textLines, for: .left)
                        output.append(.init(image: left, physicalPage: index + 1, side: .left, isCover: false, textLines: halfLines, sourceProfile: sourceClassifier.classify(lines: halfLines, composition: composition)))
                    }
                } else {
                    if let left = half(raster, side: .left) {
                        let halfLines = lines(textLines, for: .left)
                        output.append(.init(image: left, physicalPage: index + 1, side: .left, isCover: false, textLines: halfLines, sourceProfile: sourceClassifier.classify(lines: halfLines, composition: composition)))
                    }
                    if let right = half(raster, side: .right) {
                        let halfLines = lines(textLines, for: .right)
                        output.append(.init(image: right, physicalPage: index + 1, side: .right, isCover: false, textLines: halfLines, sourceProfile: sourceClassifier.classify(lines: halfLines, composition: composition)))
                    }
                }
            } else {
                output.append(.init(
                    image: raster,
                    physicalPage: index + 1,
                    side: .full,
                    isCover: index == 0 && isLikelyCover(textLines, pageCount: pdf.pageCount),
                    textLines: textLines,
                    sourceProfile: sourceProfile
                ))
            }
            if ProcessInfo.processInfo.environment["TAVU_PDF_DIAGNOSTICS"] == "1" {
                let nativeScore = String(format: "%.2f", sourceProfile.nativeTextScore)
                let imageCoverage = String(format: "%.2f", composition.largestImageCoverage)
                print("PDFSOURCE page=\(index + 1) kind=\(sourceProfile.kind.rawValue) strategy=\(sourceProfile.textStrategy.rawValue) native=\(nativeScore) textOps=\(composition.textOperatorCount) invisibleTextOps=\(composition.invisibleTextOperatorCount) images=\(composition.imagePaintCount) maxImage=\(imageCoverage)")
            }
        }
        let attributes = pdf.documentAttributes
        return .init(
            title: attributes?[PDFDocumentAttribute.titleAttribute] as? String,
            author: attributes?[PDFDocumentAttribute.authorAttribute] as? String,
            pages: output
        )
    }

    private func selectedPageIndices(pageCount: Int) -> [Int] {
        guard pageCount > 0 else { return [] }
        if let ranges = physicalPageRanges, !ranges.isEmpty {
            var selected = Set<Int>()
            for range in ranges {
                let lower = max(1, range.lowerBound)
                let upper = min(pageCount, range.upperBound)
                guard lower <= upper else { continue }
                selected.formUnion((lower...upper).map { $0 - 1 })
            }
            return selected.sorted()
        }

        let firstIndex = min(pageCount, max(0, firstPhysicalPage - 1))
        let count = min(pageCount - firstIndex, max(0, maximumPhysicalPages ?? pageCount))
        guard count > 0 else { return [] }
        return Array(firstIndex..<(firstIndex + count))
    }

    private func render(_ page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    private func isSpread(_ image: CGImage) -> Bool {
        let ratio = CGFloat(image.width) / max(1, CGFloat(image.height))
        guard ratio > 1.22 else { return false }
        let midpoint = image.width / 2
        let left = inkRatio(image, from: 0, to: midpoint)
        let right = inkRatio(image, from: midpoint, to: image.width)
        let gutterWidth = max(8, image.width / 40)
        let gutter = inkRatio(image, from: midpoint - gutterWidth, to: midpoint + gutterWidth)
        return left > 0.006 && right > 0.006 && gutter < max(0.025, (left + right) * 0.42)
    }

    private func nativeTextLines(_ page: PDFPage) -> [OCRLine] {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0,
              let selection = page.selection(for: bounds) else { return [] }
        return selection.selectionsByLine().compactMap { line in
            let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return nil }
            let box = line.bounds(for: page)
            guard !box.isNull, !box.isEmpty else { return nil }
            return OCRLine(
                text: text,
                confidence: 1,
                box: CGRect(
                    x: (box.minX - bounds.minX) / bounds.width,
                    y: (box.minY - bounds.minY) / bounds.height,
                    width: box.width / bounds.width,
                    height: box.height / bounds.height
                )
            )
        }
    }

    private func lines(_ lines: [OCRLine], for side: PDFPageSide) -> [OCRLine] {
        guard side != .full else { return lines }
        return lines.compactMap { line in
            let belongs = side == .left ? line.box.midX < 0.5 : line.box.midX >= 0.5
            guard belongs else { return nil }
            let x = side == .left ? line.box.minX * 2 : (line.box.minX - 0.5) * 2
            return OCRLine(
                text: line.text,
                confidence: line.confidence,
                box: CGRect(x: max(0, x), y: line.box.minY, width: min(1, line.box.width * 2), height: line.box.height),
                alternatives: line.alternatives
            )
        }
    }

    private func isLikelyCover(_ lines: [OCRLine], pageCount: Int) -> Bool {
        guard pageCount > 1 else { return false }
        let text = lines.map(\.text).joined(separator: " ")
        return lines.count <= 14 && text.count <= 320
    }

    private func half(_ image: CGImage, side: PDFPageSide) -> CGImage? {
        let midpoint = image.width / 2
        let rect = side == .left
            ? CGRect(x: 0, y: 0, width: midpoint, height: image.height)
            : CGRect(x: midpoint, y: 0, width: image.width - midpoint, height: image.height)
        return image.cropping(to: rect)
    }

    private func inkRatio(_ image: CGImage, from startX: Int, to endX: Int) -> Double {
        guard let pixels = PDFPixelBuffer(image) else { return 0 }
        var ink = 0, samples = 0
        for y in stride(from: 0, to: image.height, by: 8) {
            for x in stride(from: startX, to: endX, by: 8) {
                samples += 1
                if pixels.luminance(x: x, y: y) < 238 { ink += 1 }
            }
        }
        return Double(ink) / Double(max(1, samples))
    }
}

struct PDFPixelBuffer {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        var storage = [UInt8](repeating: 255, count: width * height * 4)
        guard let context = CGContext(
            data: &storage, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bytes = storage
    }

    func luminance(x: Int, y: Int) -> UInt8 {
        let offset = (y * width + x) * 4
        let value = (Int(bytes[offset]) * 299 + Int(bytes[offset + 1]) * 587 + Int(bytes[offset + 2]) * 114) / 1000
        return UInt8(clamping: value)
    }
}

enum PDFImageCodec {
    static func jpeg(_ image: CGImage, quality: CGFloat) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
