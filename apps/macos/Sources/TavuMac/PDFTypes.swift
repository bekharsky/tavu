import CoreGraphics
import Foundation

struct OCRLine: Sendable {
    let text: String
    let confidence: Float
    let box: CGRect
    /// Lower-ranked OCR hypotheses. They are useful for short display text,
    /// where language correction has little surrounding context to work with.
    var alternatives: [String] = []
    var startsWithDropCap: Bool = false
}

struct RenderedPDFPage {
    let image: CGImage
    let physicalPage: Int
    let side: PDFPageSide
    let isCover: Bool
    var textLines: [OCRLine] = []
    var sourceProfile: PDFPageSourceProfile = .unknown
}

enum PDFPageSourceKind: String, Sendable {
    /// Text and page geometry are represented by PDF drawing operators.
    case bornDigital
    /// A page-sized raster is the page; OCR is the primary text source.
    case scanned
    /// A page-sized raster has a usable searchable text layer on top of it.
    case searchableScan
    /// An image-only plate or an otherwise undecidable sparse page.
    case imageOnly
    case unknown
}

enum PDFTextStrategy: String, Sendable {
    case native
    case ocr
}

struct PDFPageComposition: Sendable {
    var textOperatorCount = 0
    var invisibleTextOperatorCount = 0
    var imagePaintCount = 0
    var vectorPaintCount = 0
    /// Largest painted image area divided by page area. This is based on the
    /// PDF graphics state, not on the image's pixel dimensions.
    var largestImageCoverage: CGFloat = 0
}

struct PDFPageSourceProfile: Sendable {
    let kind: PDFPageSourceKind
    let textStrategy: PDFTextStrategy
    let nativeTextScore: Double
    let composition: PDFPageComposition

    static let unknown = PDFPageSourceProfile(
        kind: .unknown,
        textStrategy: .ocr,
        nativeTextScore: 0,
        composition: .init()
    )
}

enum PDFPageSide { case full, left, right }

struct RenderedPDFDocument {
    let title: String?
    let author: String?
    let pages: [RenderedPDFPage]
}

struct RecognizedPDFPage {
    let page: RenderedPDFPage
    let lines: [OCRLine]
}

indirect enum PDFBlockKind: Equatable {
    case heading
    case paragraph
    case unorderedItem
    /// The source number is retained so separately detected portions of one
    /// list do not restart at 1 when rendered into EPUB HTML.
    case orderedItem(number: Int?)
    case definition(term: String, description: String)
    case figure(assetID: String)
    case icon(assetID: String)
    case captionedFigure(assetID: String, caption: String)
    case tableImage(assetID: String)
    case table(rows: [[String]], hasHeader: Bool)
    case formula(assetID: String)
    case aside(title: String?, blocks: [PDFContentBlock])
}

struct PDFContentBlock: Equatable {
    var kind: PDFBlockKind
    var text: String?
    var box: CGRect
    var startsWithDropCap: Bool = false
}

struct AnalyzedPDFPage {
    var blocks: [PDFContentBlock]
    var continuesPrevious: Bool
    var assets: [NativeBook.Asset]
    /// A lossless-layout fallback for pages whose typography is itself part of
    /// the content (covers, title pages, contents, indexes, colophons, etc.).
    /// It is only embedded when the assembler classifies the page as complex
    /// front matter, so ordinary prose remains reflowable.
    var sourcePageAsset: NativeBook.Asset? = nil
    var physicalPage: Int = 0
    var sourceInkRatio: Double = 0
    /// Filtered OCR observations before paragraph coalescing. Front-matter
    /// renderers use these to preserve explicit column boundaries.
    var sourceLines: [OCRLine] = []
}

extension CGRect {
    var area: CGFloat { max(0, width) * max(0, height) }

    func overlapRatio(with other: CGRect) -> CGFloat {
        let overlap = intersection(other)
        return overlap.isNull ? 0 : overlap.area / max(area, 0.000_001)
    }
}
