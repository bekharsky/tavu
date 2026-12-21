import Foundation
import CoreGraphics
import simd
import Testing
@testable import TavuMac

@Test func epubArchiveRoundTripsStoredEntries() throws {
    let repeated = String(repeating: "compressible text ", count: 100)
    let archive = ZipArchiveWriter.makeEPUB(files: [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "OEBPS/test.txt", data: Data(repeated.utf8)),
    ])
    let reader = try ZipArchiveReader(data: archive)
    #expect(String(decoding: try reader.read("mimetype"), as: UTF8.self) == "application/epub+zip")
    #expect(reader.entries["mimetype"]?.method == 0)
    #expect(reader.entries["OEBPS/test.txt"]?.method == 8)
    #expect(String(decoding: try reader.read("OEBPS/test.txt"), as: UTF8.self) == repeated)
}

@Test func zipReaderRejectsDuplicatesUnsafePathsAndBadChecksums() throws {
    let duplicate = ZipArchiveWriter.makeEPUB(files: [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
    ])
    #expect(throws: ZipError.self) { try ZipArchiveReader(data: duplicate) }

    let unsafe = ZipArchiveWriter.makeEPUB(files: [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "..\\outside", data: Data("bad".utf8)),
    ])
    #expect(throws: ZipError.self) { try ZipArchiveReader(data: unsafe) }

    var corrupt = ZipArchiveWriter.makeEPUB(files: [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "OEBPS/test.txt", data: Data("unique-checksum-payload".utf8)),
    ])
    let payload = Data("unique-checksum-payload".utf8)
    let range = try #require(corrupt.range(of: payload))
    corrupt[range.lowerBound] ^= 0xff
    let archive = try ZipArchiveReader(data: corrupt)
    #expect(throws: ZipError.self) { try archive.read("OEBPS/test.txt") }
}

@Test func builderProducesValidPackageSkeleton() throws {
    let data = try NativeEPUBBuilder.build(book: NativeBook(
        title: "Test", author: "Author", language: "en",
        chapters: [.init(title: "One", paragraphs: ["Hello world."])]
    ))
    let reader = try ZipArchiveReader(data: data)
    #expect(reader.entries["mimetype"] != nil)
    #expect(reader.entries["META-INF/container.xml"] != nil)
    #expect(reader.entries["OEBPS/package.opf"] != nil)
    #expect(reader.entries["OEBPS/text/chapter-1.xhtml"] != nil)
    try NativeEPUBValidator.validate(data)
}

@Test func nativeEPUBRenderingMatchesGoldenStructure() throws {
    let book = NativeBook(
        title: "Golden", language: "fi",
        chapters: [.init(
            title: "First < One", paragraphs: [],
            bodyHTML: #"<section class="front-matter"><h1>First &amp; One</h1><p>Text with <em>emphasis</em>.</p><table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table></section>"#
        )]
    )
    let archive = try ZipArchiveReader(data: try NativeEPUBBuilder.build(book: book))
    let actual = String(decoding: try archive.read("OEBPS/text/chapter-1.xhtml"), as: UTF8.self)
    let fixture = try #require(Bundle.module.url(forResource: "structured-chapter.golden", withExtension: "xhtml"))
    let expected = try String(contentsOf: fixture, encoding: .utf8).trimmingCharacters(in: .newlines)
    #expect(actual == expected)
}

@Test func validatorRejectsBrokenXHTMLResourceReferences() throws {
    let missingImage = try NativeEPUBBuilder.build(book: NativeBook(
        title: "Broken", language: "en",
        chapters: [.init(title: "Chapter", paragraphs: [], bodyHTML: #"<p>Text</p><img src="../images/missing.png" alt="Missing"/>"#)]
    ))
    #expect(throws: ZipError.self) { try NativeEPUBValidator.validate(missingImage) }

    let missingAnchor = try NativeEPUBBuilder.build(book: NativeBook(
        title: "Broken", language: "en",
        chapters: [.init(title: "Chapter", paragraphs: [], bodyHTML: ##"<p><a href="#missing">Broken link</a></p>"##)]
    ))
    #expect(throws: ZipError.self) { try NativeEPUBValidator.validate(missingAnchor) }
}

@Test func builderDoesNotInventVisibleTitlesForUnnamedSpineItems() throws {
    let data = try NativeEPUBBuilder.build(book: NativeBook(
        title: "Test", author: nil, language: "en",
        chapters: [
            .init(
                title: "",
                paragraphs: [],
                bodyHTML: "<p class=\"dedication\">For somebody.</p>",
                includeInNavigation: false
            ),
        ]
    ))
    let archive = try ZipArchiveReader(data: data)
    #expect(archive.entries.values.allSatisfy { ($0.externalAttributes >> 16) & 0o777 == 0o644 })
    let chapter = String(decoding: try archive.read("OEBPS/text/chapter-1.xhtml"), as: UTF8.self)
    let navigation = String(decoding: try archive.read("OEBPS/nav.xhtml"), as: UTF8.self)
    #expect(!chapter.contains("Chapter 1"))
    #expect(!navigation.contains("Chapter 1"))
    #expect(chapter.contains("For somebody."))
}

@Test func htmlEntitiesDecodeToUnicodeExactlyOnce() {
    #expect(decodeXML("H&auml;n ty&ouml;skentelee &ndash; t&auml;&auml;ll&auml;.") == "Hän työskentelee – täällä.")
    #expect(escapeXML(decodeXML("M&amp;M &ouml;")) == "M&amp;M ö")
}

@Test func workshopLayoutReservesProgressWithoutChangingWindowSize() {
    #expect(WorkshopLayout.fixedContentHeight == WorkshopLayout.windowHeight)
    #expect(WorkshopLayout.footerHeight >= 50)
    #expect(WorkshopLayout.actionWidth >= 176)
}

@Test func captainsDaughterKeepsContentsSeparateFromOpening() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let directory = root.appendingPathComponent("web/public/library/books/captains-daughter")
    let source = directory.appendingPathComponent("ru.epub")
    let translation = directory.appendingPathComponent("fi.epub")
    let parsed = try NativeEPUBParser().parse(url: translation)
    let paragraphs = parsed.chapters.flatMap(\.paragraphs)
    let kinds = parsed.chapters.flatMap(\.paragraphKinds)
    #expect(!paragraphs.contains { $0.contains("Produced by Tapio") || $0.contains("The Project Gutenberg eBook") })
    let contents = try #require(paragraphs.firstIndex { $0.contains("SISÄLLYS") })
    #expect(kinds[contents] == .tableOfContentsEntry)
    let imprint = try #require(paragraphs.firstIndex { $0.contains("Helsinki, 1876") })
    #expect(kinds[imprint] == .frontMatter)

    let data = try NativeBilingualConverter().convertStructurally(sourceURL: source, translationURL: translation)
    let archive = try ZipArchiveReader(data: data)
    let chapters = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/chapter-") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }
    let pairs = chapters.flatMap { $0.components(separatedBy: "<div class=\"pair\"") }
    #expect(pairs.contains { $0.contains("Отец мой Андрей Петрович") && $0.contains("Isäni, Andrei Petrovitsh Grinev") })
    #expect(pairs.contains { $0.contains("Глава I") && $0.contains("ENSIMMÄINEN LUKU") })
    #expect(!pairs.contains { $0.contains("SISÄLLYS") && $0.contains("Глава I") })
}

@Test func bilingualConversionPreservesBookStructureAndSemantics() throws {
    let sourceURL = try writeTemporaryEPUB(syntheticBilingualSource())
    let translationURL = try writeTemporaryEPUB(syntheticBilingualTranslation())
    defer {
        try? FileManager.default.removeItem(at: sourceURL)
        try? FileManager.default.removeItem(at: translationURL)
    }

    let data = try NativeBilingualConverter().convertStructurally(
        sourceURL: sourceURL,
        translationURL: translationURL
    )
    let archive = try ZipArchiveReader(data: data)
    let package = String(decoding: try archive.read("OEBPS/package.opf"), as: UTF8.self)
    let navigation = String(decoding: try archive.read("OEBPS/nav.xhtml"), as: UTF8.self)
    let chapters = try archive.entries.keys
        .filter { $0.hasPrefix("OEBPS/text/chapter-") }
        .sorted()
        .map { String(decoding: try archive.read($0), as: UTF8.self) }
    let allText = chapters.joined()

    #expect(package.contains("properties=\"cover-image\""))
    #expect(archive.entries["OEBPS/images/source-image-1.jpg"] != nil)
    #expect(archive.entries["OEBPS/images/source-image-2.png"] != nil)
    #expect(navigation.contains(">Sisällysluettelo<"))
    #expect(navigation.contains(">Ensimmäinen luku: ALKU<"))
    #expect(!navigation.contains("Unnamed advertisement"))
    #expect(!allText.contains("&amp;auml;"))
    #expect(cleanHTML(allText).contains("Hän työskentelee täällä. Toinen virke pysyy samassa kappaleessa."))
    #expect(!allText.contains(#">Chapter 1<"#))
    #expect(!allText.contains(#">Chapter 2<"#))
    #expect(!allText.contains(#">Chapter 3<"#))
    #expect(!allText.contains(#">Chapter 4<"#))

    let dedication = try #require(chapters.first { $0.contains("Omistettu Jörgille") })
    #expect(dedication.contains("class=\"dedication\""))
    #expect(dedication.contains("Dedicated to George"))
    #expect(!dedication.contains("SISÄLLYSLUETTELO"))
    #expect(!dedication.contains("<h1>"))

    let contents = try #require(chapters.first { $0.contains("SISÄLLYSLUETTELO") })
    #expect(contents.components(separatedBy: "class=\"toc-entry\"").count - 1 == 2)
    // The source uses h4 for its contents heading. Preserve its level and text.
    #expect(contents.components(separatedBy: "<h4").count - 1 == 1)
    #expect(contents.contains(">SISÄLLYSLUETTELO</h4>"))
    #expect(!contents.contains("Dedicated to George"))

    let story = try #require(chapters.first { cleanHTML($0).contains("Hän työskentelee täällä") })
    let firstParagraph = try #require(story.range(of: "Hän <em>työskentelee</em> täällä"))
    let illustration = try #require(story.range(of: "source-image-2.png"))
    let secondParagraph = try #require(story.range(of: "Seuraava kappale"))
    #expect(firstParagraph.lowerBound < illustration.lowerBound)
    #expect(illustration.lowerBound < secondParagraph.lowerBound)
    #expect(story.contains("<em>työskentelee</em>"))
    #expect(!story.contains("onclick"))

    let advertisement = try #require(chapters.first { $0.contains("Visit example.com") })
    #expect(advertisement.contains("class=\"centered\""))
    #expect(!advertisement.contains("<h1>"))
}

@Test func bilingualPreflightRejectsClearlyDifferentEditionSizes() async throws {
    let sourceURL = try writeTemporaryEPUB(syntheticBilingualSource())
    let tinyURL = try writeTemporaryEPUB(syntheticEPUB(
        title: "Tiny",
        language: "en",
        chapters: [.init(id: "one", href: "text/one.xhtml", navigationTitle: "One", body: "<p>Short.</p>")],
        includeImages: false
    ))
    defer {
        try? FileManager.default.removeItem(at: sourceURL)
        try? FileManager.default.removeItem(at: tinyURL)
    }

    do {
        _ = try await NativeBilingualConverter().convertWithReport(
            sourceURL: sourceURL,
            translationURL: tinyURL,
            progress: { _, _ in }
        )
        Issue.record("Clearly incompatible editions should be rejected before embedding")
    } catch let error as BilingualConversionError {
        guard case .incompatibleEditions = error else {
            Issue.record("Unexpected bilingual preflight error: \(error)")
            return
        }
    }
}

@Test func parsesExternalCompressedEpubWhenProvided() throws {
    guard let path = ProcessInfo.processInfo.environment["TAVU_REFERENCE_EPUB"] else { return }
    let book = try NativeEPUBParser().parse(url: URL(fileURLWithPath: path))
    #expect(!book.title.isEmpty)
    #expect(!book.chapters.isEmpty)
    #expect(book.chapters.contains { !$0.paragraphs.isEmpty })
    if ProcessInfo.processInfo.environment["TAVU_EXPECT_PRESERVED_MEDIA"] == "1" {
        #expect(book.coverAsset != nil)
        #expect(!book.assets.isEmpty)
        #expect(book.chapters.flatMap(\.inlineAssets).count > 0)
        #expect(book.chapters.filter(\.includeInNavigation).count > 1)
    }
}

@Test func parsesEPUB2NCXAndPreservesStructuredXHTML() throws {
    let url = try writeTemporaryEPUB(syntheticEPUB2())
    defer { try? FileManager.default.removeItem(at: url) }
    let book = try NativeEPUBParser().parse(url: url)
    let chapter = try #require(book.chapters.first)
    let markup = chapter.paragraphMarkup.compactMap { $0 }.joined()
    #expect(chapter.title == "NCX Chapter")
    #expect(chapter.includeInNavigation)
    #expect(markup.contains("<strong>important</strong>"))
    #expect(markup.contains("class=\"list-marker\""))
    #expect(markup.contains("<table"))
    #expect(!markup.contains("onclick"))
}

@Test func convertsExternalPdfWhenProvided() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let input = environment["TAVU_REFERENCE_PDF"] else { return }
    let document = try PDFKitPageProvider().document(from: URL(fileURLWithPath: input))
    let ocr = VisionOCRProvider()
    var recognized: [RecognizedPDFPage] = []
    for page in document.pages where !page.isCover {
        recognized.append(.init(page: page, lines: try await ocr.recognize(page.image)))
    }
    let pages = PDFLayoutAnalyzer().analyze(recognized)
    if environment["TAVU_PDF_DIAGNOSTICS"] == "1" {
        for (index, page) in pages.enumerated() {
            let headings = page.blocks.filter { $0.kind == .heading }.compactMap(\.text)
            let sample = page.blocks.compactMap(\.text).prefix(3).joined(separator: " | ")
            let rawChapters = recognized[index].lines.map(\.text).filter { $0.localizedCaseInsensitiveContains("chapter") }
            print("PDFPAGE \(index + 1): lines=\(recognized[index].lines.count) blocks=\(page.blocks.count) images=\(page.assets.count) headings=\(headings) rawChapters=\(rawChapters) sample=\(sample)")
        }
    }
    let book = PDFBookAssembler().assemble(
        pages: pages,
        fallbackTitle: document.title ?? URL(fileURLWithPath: input).deletingPathExtension().lastPathComponent,
        metadataAuthor: document.author,
        language: "en",
        coverJPEG: document.pages.first(where: \.isCover).flatMap { PDFImageCodec.jpeg($0.image, quality: 0.9) }
    )
    let data = try NativeEPUBBuilder.build(book: book)
    let reader = try ZipArchiveReader(data: data)
    #expect(reader.entries["OEBPS/package.opf"] != nil)
    #expect(reader.entries.keys.filter { $0.hasPrefix("OEBPS/text/chapter-") }.count >= 3)
    #expect(reader.entries.keys.contains { $0.hasPrefix("OEBPS/images/illustration-") })
    if let output = environment["TAVU_REFERENCE_OUTPUT"] {
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}

@Test func convertsReferencePDFPreviewWhenProvided() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let input = environment["TAVU_PREVIEW_PDF"],
          let output = environment["TAVU_PREVIEW_OUTPUT"] else { return }
    let maximumPages = Int(environment["TAVU_PREVIEW_PAGE_COUNT"] ?? "15") ?? 15
    let firstPage = Int(environment["TAVU_PREVIEW_FIRST_PAGE"] ?? "1") ?? 1
    let scale = CGFloat(Double(environment["TAVU_PREVIEW_SCALE"] ?? "2.5") ?? 2.5)
    let pageRanges: [ClosedRange<Int>]? = environment["TAVU_PREVIEW_PAGE_RANGES"]?.split(separator: ",").compactMap { component in
        let bounds = component.split(separator: "-", maxSplits: 1).compactMap {
            Int(String($0).trimmingCharacters(in: .whitespaces))
        }
        guard bounds.count == 2, bounds[0] > 0, bounds[0] <= bounds[1] else { return nil }
        return bounds[0]...bounds[1]
    }
    let converter = NativePDFConverter(pageProvider: PDFKitPageProvider(
        scale: scale,
        firstPhysicalPage: firstPage,
        maximumPhysicalPages: maximumPages,
        physicalPageRanges: pageRanges
    ))
    let data = try await converter.convert(url: URL(fileURLWithPath: input)) { _, _ in }
    try NativeEPUBValidator.validate(data)
    try data.write(to: URL(fileURLWithPath: output), options: .atomic)
}

@Test func nativeFullWidthGeometryPreventsFalseOCRColumns() throws {
    let image = try #require(testImage())
    let rows = ["zero", "one", "two", "three"]
    let fragments = rows.enumerated().flatMap { row, name -> [OCRLine] in
        let y = 0.78 - CGFloat(row) * 0.08
        return [
            OCRLine(text: "Left fragment \(name) text", confidence: 0.9, box: CGRect(x: 0.08, y: y, width: 0.28, height: 0.025)),
            OCRLine(text: "Right fragment \(name) text", confidence: 0.9, box: CGRect(x: 0.58, y: y, width: 0.28, height: 0.025)),
        ]
    }
    let native = (0..<6).map { row in
        OCRLine(
            text: "A complete source line spanning the normal body width \(row)",
            confidence: 1,
            box: CGRect(x: 0.07, y: 0.8 - CGFloat(row) * 0.06, width: 0.84, height: 0.02)
        )
    }
    let page = RenderedPDFPage(
        image: image, physicalPage: 1, side: .full, isCover: false,
        textLines: native
    )
    let analyzed = try #require(PDFLayoutAnalyzer().analyze([
        RecognizedPDFPage(page: page, lines: fragments),
    ]).first)
    let text = analyzed.blocks.compactMap(\.text).joined(separator: " ")
    let positions = rows.flatMap { name in
        [text.range(of: "Left fragment \(name)")?.lowerBound,
         text.range(of: "Right fragment \(name)")?.lowerBound]
    }
    let resolved = try positions.map { try #require($0) }
    #expect(zip(resolved, resolved.dropFirst()).allSatisfy(<))
}

@Test func sourceConfirmedColumnsRemainLeftToRight() throws {
    let image = try #require(testImage())
    let rows = ["zero", "one", "two", "three"]
    let lines = rows.enumerated().flatMap { row, name -> [OCRLine] in
        let y = 0.78 - CGFloat(row) * 0.08
        return [
            OCRLine(text: "Left column row \(name) text", confidence: 0.9, box: CGRect(x: 0.06, y: y, width: 0.38, height: 0.025)),
            OCRLine(text: "Right column row \(name) text", confidence: 0.9, box: CGRect(x: 0.56, y: y, width: 0.38, height: 0.025)),
        ]
    }
    let page = RenderedPDFPage(
        image: image, physicalPage: 1, side: .full, isCover: false,
        textLines: lines
    )
    let analyzed = try #require(PDFLayoutAnalyzer().analyze([
        RecognizedPDFPage(page: page, lines: lines),
    ]).first)
    let text = analyzed.blocks.compactMap(\.text).joined(separator: " ")
    let leftEnd = try #require(text.range(of: "Left column row three")?.lowerBound)
    let rightStart = try #require(text.range(of: "Right column row zero")?.lowerBound)
    #expect(leftEnd < rightStart)
}

@Test func indentedShortLinesDoNotCreateFalseColumns() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "A long opening line of one ordinary paragraph that continues", confidence: 1, box: CGRect(x: 0.15, y: 0.80, width: 0.68, height: 0.025)),
        OCRLine(text: "through another full line in the same centered text frame", confidence: 1, box: CGRect(x: 0.16, y: 0.75, width: 0.66, height: 0.025)),
        OCRLine(text: "and ends with a short line.", confidence: 1, box: CGRect(x: 0.34, y: 0.70, width: 0.30, height: 0.025)),
        OCRLine(text: "A second paragraph begins below and stays in source order.", confidence: 1, box: CGRect(x: 0.15, y: 0.61, width: 0.68, height: 0.025)),
        OCRLine(text: "Its short ending must remain last.", confidence: 1, box: CGRect(x: 0.32, y: 0.56, width: 0.34, height: 0.025)),
        OCRLine(text: "A third paragraph provides enough varied geometry.", confidence: 1, box: CGRect(x: 0.15, y: 0.47, width: 0.68, height: 0.025)),
    ]
    let analyzed = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0]
    let text = analyzed.blocks.compactMap(\.text).joined(separator: " ")
    #expect(text.range(of: "continues through another full line") != nil)
    #expect(text.range(of: "text frame and ends with a short line") != nil)
    #expect(text.range(of: "source order. Its short ending") != nil)
}

@Test func prefaceRunningHeadKeepsContinuationInFrontMatter() {
    let lines = [
        OCRLine(text: "Introduction 2", confidence: 1, box: CGRect(x: 0.75, y: 0.05, width: 0.15, height: 0.02)),
        OCRLine(text: "This continuation contains normal introductory prose for the reader.", confidence: 1, box: CGRect(x: 0.12, y: 0.72, width: 0.72, height: 0.03)),
    ]
    let page = AnalyzedPDFPage(
        blocks: lines.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
        continuesPrevious: false, assets: [], physicalPage: 2, sourceInkRatio: 0.06, sourceLines: lines
    )
    #expect(PDFPageSemanticClassifier().classify([page]) == [.preface])
}

@Test func numberedMarkersOverrideMisleadingFullWidthColumnGeometry() throws {
    let image = try #require(testImage())
    let lines = (0..<4).flatMap { row -> [OCRLine] in
        let y = 0.78 - CGFloat(row) * 0.09
        return [
            OCRLine(text: "\(128 + row). Left description \(row).", confidence: 0.95, box: CGRect(x: 0.07, y: y, width: 0.39, height: 0.026)),
            OCRLine(text: "\(132 + row). Right description \(row).", confidence: 0.95, box: CGRect(x: 0.55, y: y - 0.018, width: 0.39, height: 0.026)),
        ]
    }
    let misleadingNative = (0..<6).map { row in
        OCRLine(
            text: "A PDF selection incorrectly spanning both printed columns \(row)",
            confidence: 1,
            box: CGRect(x: 0.06, y: 0.82 - CGFloat(row) * 0.06, width: 0.88, height: 0.02)
        )
    }
    let page = RenderedPDFPage(
        image: image, physicalPage: 1, side: .full, isCover: false,
        textLines: misleadingNative
    )
    let analyzed = try #require(PDFLayoutAnalyzer().analyze([
        RecognizedPDFPage(page: page, lines: lines),
    ]).first)
    let numbers = analyzed.blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == Array(128...135))
}

@Test func ambiguousGlyphMarkersNeedAConfirmedNumericRun() throws {
    let image = try #require(testImage())
    let lines = ["lig. First", "izo. Second", "121. Third", "122. Fourth", "123. Fifth"]
        .enumerated().map { index, text in
            OCRLine(text: text, confidence: 0.9, box: CGRect(x: 0.08, y: 0.8 - CGFloat(index) * 0.07, width: 0.72, height: 0.025))
        }
    let page = RecognizedPDFPage(
        page: .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: lines),
        lines: lines
    )
    let numbers = PDFLayoutAnalyzer().analyze([page])[0].blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == [119, 120, 121, 122, 123])

    let prose = [
        OCRLine(text: "lig. This is not surrounded by a numeric sequence.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.8, width: 0.72, height: 0.025)),
        OCRLine(text: "Ordinary prose remains ordinary prose.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.72, width: 0.72, height: 0.025)),
    ]
    let prosePage = RecognizedPDFPage(
        page: .init(image: image, physicalPage: 2, side: .full, isCover: false, textLines: prose),
        lines: prose
    )
    let proseText = PDFLayoutAnalyzer().analyze([prosePage])[0].blocks.compactMap(\.text).joined(separator: " ")
    #expect(proseText.contains("lig."))
    #expect(!proseText.contains("119."))
}

@Test func leadingRuleArtifactDoesNotHideAListNumber() throws {
    let image = try #require(testImage())
    let lines = [
        OCRLine(text: "| 127. Motion used in pumps.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.75, width: 0.72, height: 0.025)),
        OCRLine(text: "128. The following mechanism.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.66, width: 0.72, height: 0.025)),
    ]
    let page = RecognizedPDFPage(
        page: .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: lines),
        lines: lines
    )
    let numbers = PDFLayoutAnalyzer().analyze([page])[0].blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == [127, 128])
}

@Test func longTallSentenceIsNotPromotedToHeading() throws {
    let image = try #require(testImage())
    let lines = [
        OCRLine(text: "Ordinary body line establishes the normal type size.", confidence: 1, box: CGRect(x: 0.1, y: 0.76, width: 0.8, height: 0.025)),
        OCRLine(text: "The jaws are opened by the weight and closed by the rotating cam.", confidence: 1, box: CGRect(x: 0.18, y: 0.64, width: 0.64, height: 0.06)),
    ]
    let page = RecognizedPDFPage(
        page: .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: lines),
        lines: lines
    )
    let blocks = PDFLayoutAnalyzer().analyze([page])[0].blocks
    #expect(!blocks.contains { $0.kind == .heading })
}

@Test func pdfConverterUsesUsableTextLayerWithoutOCR() async throws {
    let image = try #require(testImage())
    let titleLines = [
        OCRLine(text: "A Proper Digital Book Title", confidence: 1, box: CGRect(x: 0.2, y: 0.72, width: 0.6, height: 0.08)),
        OCRLine(text: "An Author With A Complete Name", confidence: 1, box: CGRect(x: 0.25, y: 0.55, width: 0.5, height: 0.04)),
    ]
    let chapterLines = [
        OCRLine(text: "Chapter 1", confidence: 1, box: CGRect(x: 0.4, y: 0.82, width: 0.2, height: 0.07)),
        OCRLine(text: "This text comes directly from the embedded PDF text layer and should remain readable.", confidence: 1, box: CGRect(x: 0.1, y: 0.65, width: 0.8, height: 0.04)),
        OCRLine(text: "It must not invoke the optical character recognition provider at all.", confidence: 1, box: CGRect(x: 0.1, y: 0.58, width: 0.8, height: 0.04)),
    ]
    let document = RenderedPDFDocument(title: "Digital Book", author: "Test Author", pages: [
        .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: titleLines),
        .init(image: image, physicalPage: 2, side: .full, isCover: false, textLines: chapterLines),
    ])
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: document),
        ocrProvider: RejectingOCRProvider()
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    try NativeEPUBValidator.validate(data)
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("embedded PDF text layer"))
}

@Test func pageSourceClassifierSeparatesDigitalScanAndSearchableScan() {
    let lines = [
        OCRLine(text: "A complete publisher PDF line with reliable embedded Unicode text.", confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.03)),
        OCRLine(text: "A second line supplies enough evidence without assuming a language or publisher.", confidence: 1, box: CGRect(x: 0.1, y: 0.64, width: 0.8, height: 0.03)),
    ]
    let classifier = PDFPageSourceClassifier()

    let digital = classifier.classify(lines: lines, composition: .init(
        textOperatorCount: 12, imagePaintCount: 3, vectorPaintCount: 8, largestImageCoverage: 0.24
    ))
    #expect(digital.kind == .bornDigital)
    #expect(digital.textStrategy == .native)

    let scan = classifier.classify(lines: [], composition: .init(
        textOperatorCount: 0, imagePaintCount: 1, vectorPaintCount: 0, largestImageCoverage: 0.98
    ))
    #expect(scan.kind == .scanned)
    #expect(scan.textStrategy == .ocr)

    let searchableScan = classifier.classify(lines: lines, composition: .init(
        textOperatorCount: 12, invisibleTextOperatorCount: 12,
        imagePaintCount: 1, vectorPaintCount: 0, largestImageCoverage: 0.98
    ))
    #expect(searchableScan.kind == .searchableScan)
    #expect(searchableScan.textStrategy == .ocr)

    let designedRasterBackground = classifier.classify(lines: lines, composition: .init(
        textOperatorCount: 12, invisibleTextOperatorCount: 0,
        imagePaintCount: 1, vectorPaintCount: 3, largestImageCoverage: 0.98
    ))
    #expect(designedRasterBackground.kind == .searchableScan)
    #expect(designedRasterBackground.textStrategy == .native)
}

@Test func pageSourceClassifierTreatsBrokenUnicodeAsLocalDamage() {
    let broken = [
        OCRLine(text: "amikeninciinamasaanemenaamesetaiataadeies", confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.03)),
        OCRLine(text: "Ordinary-looking fragments do not rescue a demonstrably corrupt glyph mapping.", confidence: 1, box: CGRect(x: 0.1, y: 0.64, width: 0.8, height: 0.03)),
    ]
    let profile = PDFPageSourceClassifier().classify(lines: broken, composition: .init(
        textOperatorCount: 10, imagePaintCount: 0, vectorPaintCount: 2, largestImageCoverage: 0
    ))
    #expect(profile.kind == .bornDigital)
    #expect(profile.textStrategy == .ocr)
    #expect(profile.nativeTextScore < 0.72)
}

@Test func sparseDigitalTitleKeepsNativeText() {
    let title = [
        OCRLine(text: "Getting Started", confidence: 1, box: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.08)),
    ]
    let profile = PDFPageSourceClassifier().classify(lines: title, composition: .init(
        textOperatorCount: 1, imagePaintCount: 0, vectorPaintCount: 4, largestImageCoverage: 0
    ))
    #expect(profile.kind == .bornDigital)
    #expect(profile.textStrategy == .native)
}

@Test func pdfConverterFallsBackToOCRForGarbledNativeTextLayer() async throws {
    let image = try #require(testImage())
    let brokenLayer = [
        OCRLine(text: "amikeninciinamasaanemenaamesetaiataadeies", confidence: 1, box: CGRect(x: 0.1, y: 0.84, width: 0.7, height: 0.02)),
        OCRLine(text: "The small Spur- by an arm which preserves a constant dis-", confidence: 1, box: CGRect(x: 0.1, y: 0.55, width: 0.82, height: 0.03)),
        OCRLine(text: "oc vod Aes tance between their centers. This was used", confidence: 1, box: CGRect(x: 0.1, y: 0.51, width: 0.82, height: 0.03)),
    ]
    let recognized = [
        OCRLine(text: "The small spur gear is held by an arm.", confidence: 0.99, box: CGRect(x: 0.1, y: 0.55, width: 0.75, height: 0.04)),
        OCRLine(text: "This page was read with optical character recognition.", confidence: 0.99, box: CGRect(x: 0.1, y: 0.48, width: 0.75, height: 0.04)),
    ]
    let document = RenderedPDFDocument(title: "Broken layer", author: nil, pages: [
        .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: brokenLayer),
    ])
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: document),
        ocrProvider: ReturningOCRProvider(lines: recognized)
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("optical character recognition"))
    #expect(!text.contains("amikeninci"))
}

@Test func brokenUppercaseWordMakesConverterPreferRenderedOCRSpacing() async throws {
    let image = try #require(testImage())
    let native = [
        OCRLine(text: "THE want of acomprehensive collection and descriptions of ME-", confidence: 1, box: CGRect(x: 0.08, y: 0.70, width: 0.82, height: 0.03)),
        OCRLine(text: "CHANICAL MOVEMENTS has long been felt by readers.", confidence: 1, box: CGRect(x: 0.08, y: 0.65, width: 0.72, height: 0.03)),
    ]
    let recognized = [
        OCRLine(text: "The want of a comprehensive collection and descriptions of ME-", confidence: 0.98, box: CGRect(x: 0.08, y: 0.70, width: 0.82, height: 0.03)),
        OCRLine(text: "CHANICAL MOVEMENTS has long been felt by readers.", confidence: 0.98, box: CGRect(x: 0.08, y: 0.65, width: 0.72, height: 0.03)),
    ]
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: .init(title: "Spacing", author: nil, pages: [
            .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: native),
        ])),
        ocrProvider: ReturningOCRProvider(lines: recognized)
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("a comprehensive"))
    #expect(text.contains("MECHANICAL MOVEMENTS"))
    #expect(!text.contains("acomprehensive"))
    #expect(!text.contains("ME- CHANICAL"))
}

@Test func currencyGlyphInsideWordMakesConverterPreferRenderedOCR() async throws {
    let image = try #require(testImage())
    let native = [
        OCRLine(text: "A GENERIC TITLE PAGE", confidence: 1, box: CGRect(x: 0.20, y: 0.78, width: 0.60, height: 0.05)),
        OCRLine(text: "EIGHTEENTH £DITION,", confidence: 1, box: CGRect(x: 0.30, y: 0.58, width: 0.40, height: 0.04)),
    ]
    let recognized = [
        OCRLine(text: "A GENERIC TITLE PAGE", confidence: 0.99, box: CGRect(x: 0.20, y: 0.78, width: 0.60, height: 0.05)),
        OCRLine(text: "EIGHTEENTH EDITION,", confidence: 0.99, box: CGRect(x: 0.30, y: 0.58, width: 0.40, height: 0.04)),
    ]
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: .init(title: "Generic", author: nil, pages: [
            .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: native),
        ])),
        ocrProvider: ReturningOCRProvider(lines: recognized)
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("EIGHTEENTH EDITION"))
    #expect(!text.contains("£DITION"))
}

@Test func arbitrarySymbolEmbeddedInsideWordMakesConverterPreferRenderedOCR() async throws {
    let image = try #require(testImage())
    let native = [
        OCRLine(text: "A GENERIC TITLE PAGE", confidence: 1, box: CGRect(x: 0.20, y: 0.78, width: 0.60, height: 0.05)),
        OCRLine(text: "MECHANI|CAL DEVICES", confidence: 1, box: CGRect(x: 0.25, y: 0.58, width: 0.50, height: 0.04)),
    ]
    let recognized = [
        OCRLine(text: "A GENERIC TITLE PAGE", confidence: 0.99, box: CGRect(x: 0.20, y: 0.78, width: 0.60, height: 0.05)),
        OCRLine(text: "MECHANICAL DEVICES", confidence: 0.99, box: CGRect(x: 0.25, y: 0.58, width: 0.50, height: 0.04)),
    ]
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: .init(title: "Generic", author: nil, pages: [
            .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: native),
        ])),
        ocrProvider: ReturningOCRProvider(lines: recognized)
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("MECHANICAL DEVICES"))
    #expect(!text.contains("MECHANI|CAL"))
}

@Test func standaloneCurrencyAndProgrammingSymbolsKeepUsableNativeText() async throws {
    let image = try #require(testImage())
    let native = [
        OCRLine(text: "The listed prices are £10, $5, €8, and ¥900 for the complete reference edition.", confidence: 1, box: CGRect(x: 0.08, y: 0.70, width: 0.84, height: 0.04)),
        OCRLine(text: "The accompanying programming appendix discusses C++ without corrupt embedded glyphs.", confidence: 1, box: CGRect(x: 0.08, y: 0.62, width: 0.84, height: 0.04)),
    ]
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: .init(title: "Symbols", author: nil, pages: [
            .init(image: image, physicalPage: 1, side: .full, isCover: false, textLines: native),
        ])),
        ocrProvider: RejectingOCRProvider()
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("£10, $5, €8, and ¥900"))
    #expect(text.contains("C++"))
}

@Test func isolatedDamagedPageDoesNotDisableGoodNativeTextElsewhere() async throws {
    let image = try #require(testImage())
    func nativePage(_ number: Int, _ sentence: String) -> RenderedPDFPage {
        .init(image: image, physicalPage: number, side: .full, isCover: false, textLines: [
            OCRLine(text: sentence, confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.035)),
            OCRLine(text: "A second complete native line confirms that this page has a usable embedded layer.", confidence: 1, box: CGRect(x: 0.1, y: 0.64, width: 0.8, height: 0.035)),
        ])
    }
    let brokenLayer = [
        OCRLine(text: "amikeninciinamasaanemenaamesetaiataadeies", confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.03)),
        OCRLine(text: "oc vod Aes tance between their centers and more corrupted text", confidence: 1, box: CGRect(x: 0.1, y: 0.64, width: 0.8, height: 0.03)),
    ]
    let document = RenderedPDFDocument(title: "Mixed layer", author: nil, pages: [
        nativePage(1, "The first native page must remain embedded text and must never be sent through OCR."),
        nativePage(2, "The second native page must remain embedded text and must never be sent through OCR."),
        .init(image: image, physicalPage: 3, side: .full, isCover: false, textLines: brokenLayer),
        nativePage(4, "The fourth native page must remain embedded text and must never be sent through OCR."),
    ])
    let recognized = [
        OCRLine(text: "Only this damaged page should be recovered through OCR.", confidence: 0.99, box: CGRect(x: 0.1, y: 0.7, width: 0.75, height: 0.04)),
        OCRLine(text: "Its repaired text should coexist with all reliable native pages.", confidence: 0.99, box: CGRect(x: 0.1, y: 0.63, width: 0.75, height: 0.04)),
    ]
    let converter = NativePDFConverter(
        pageProvider: FixturePDFPageProvider(document: document),
        ocrProvider: ReturningOCRProvider(lines: recognized)
    )
    let data = try await converter.convert(url: URL(fileURLWithPath: "/fixture.pdf")) { _, _ in }
    let archive = try ZipArchiveReader(data: data)
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("first native page"))
    #expect(text.contains("second native page"))
    #expect(text.contains("fourth native page"))
    #expect(text.contains("Only this damaged page"))
    #expect(!text.contains("amikeninci"))
}

@Test func pdfLayoutReadsColumnsLeftToRight() {
    let image = try! #require(testImage())
    let lines = [
        OCRLine(text: "Left column first paragraph.", confidence: 1, box: CGRect(x: 0.08, y: 0.78, width: 0.40, height: 0.03)),
        OCRLine(text: "Right column first paragraph.", confidence: 1, box: CGRect(x: 0.52, y: 0.78, width: 0.40, height: 0.03)),
        OCRLine(text: "Left column second paragraph.", confidence: 1, box: CGRect(x: 0.08, y: 0.64, width: 0.40, height: 0.03)),
        OCRLine(text: "Right column second paragraph.", confidence: 1, box: CGRect(x: 0.52, y: 0.64, width: 0.40, height: 0.03)),
        OCRLine(text: "Left column third paragraph.", confidence: 1, box: CGRect(x: 0.08, y: 0.50, width: 0.40, height: 0.03)),
        OCRLine(text: "Right column third paragraph.", confidence: 1, box: CGRect(x: 0.52, y: 0.50, width: 0.40, height: 0.03)),
        OCRLine(text: "Left column fourth paragraph.", confidence: 1, box: CGRect(x: 0.08, y: 0.36, width: 0.40, height: 0.03)),
        OCRLine(text: "Right column fourth paragraph.", confidence: 1, box: CGRect(x: 0.52, y: 0.36, width: 0.40, height: 0.03)),
    ]
    let page = RecognizedPDFPage(page: .init(image: image, physicalPage: 1, side: .full, isCover: false), lines: lines)
    let blocks = PDFLayoutAnalyzer().analyze([page])[0].blocks.compactMap(\.text).joined(separator: " ")
    let leftEnd = try! #require(blocks.range(of: "Left column fourth"))
    let rightStart = try! #require(blocks.range(of: "Right column first"))
    #expect(leftEnd.lowerBound < rightStart.lowerBound)
}

@Test func pdfLayoutRemovesRepeatedRunningHeadsAndPageNumbers() {
    let image = try! #require(testImage())
    let pages = (15...17).map { number in
        RecognizedPDFPage(page: .init(image: image, physicalPage: number, side: .full, isCover: false), lines: [
            OCRLine(
                text: number == 15 ? "xv MECHANICAL MOVEMENTS." : number == 16 ? "MECHANICAL MOVEMENTS." : "vl MECHANICAL MOVEMENTS.",
                confidence: 1, box: CGRect(x: 0.34, y: 0.86, width: 0.32, height: 0.025)
            ),
            OCRLine(text: number == 15 ? "I5" : number == 16 ? "II" : "\(number)", confidence: 1, box: CGRect(x: 0.90, y: 0.86, width: 0.03, height: 0.025)),
            OCRLine(text: "The actual book text belongs in the EPUB.", confidence: 1, box: CGRect(x: 0.10, y: 0.60, width: 0.75, height: 0.035)),
        ])
    }
    let output = PDFLayoutAnalyzer().analyze(pages).flatMap(\.blocks).compactMap(\.text).joined(separator: " ")
    #expect(output.contains("actual book text"))
    #expect(!output.contains("MECHANICAL MOVEMENTS"))
    #expect(!output.contains(" 15 "))
}

@Test func fragmentedAndNoisyRunningHeadsAreRemovedByRecurringMarginTokens() throws {
    let image = try #require(testImage())
    let pages = (0..<5).map { page -> RecognizedPDFPage in
        let header = page == 4 ? "MercHANICAL" : "MECHANICAL"
        let movement = page == 3 ? "MOovEMENTS." : "MOVEMENTS."
        let lines = [
            OCRLine(text: page == 4 ? "Tr" : "", confidence: 0.8, box: CGRect(x: 0.02, y: 0.81, width: 0.04, height: 0.06)),
            OCRLine(text: header, confidence: 0.9, box: CGRect(x: 0.30, y: 0.83, width: 0.20, height: 0.025)),
            OCRLine(text: movement, confidence: 0.9, box: CGRect(x: 0.51, y: 0.83, width: 0.20, height: 0.025)),
            OCRLine(text: "\(39 + page)", confidence: 0.9, box: CGRect(x: 0.90, y: 0.83, width: 0.03, height: 0.025)),
            OCRLine(text: "The actual mechanical description on page \(page) must remain in the book.", confidence: 1, box: CGRect(x: 0.09, y: 0.62, width: 0.80, height: 0.03)),
        ].filter { !$0.text.isEmpty }
        return RecognizedPDFPage(
            page: .init(image: image, physicalPage: page + 1, side: .full, isCover: false, textLines: lines),
            lines: lines
        )
    }
    let text = PDFLayoutAnalyzer().analyze(pages).flatMap(\.blocks).compactMap(\.text).joined(separator: " ")
    #expect(!text.localizedCaseInsensitiveContains("movements"))
    #expect(!text.contains("Tr"))
    #expect(text.contains("actual mechanical description"))
}

@Test func longMarginContentMentioningOneHeaderWordIsPreserved() throws {
    let image = try #require(testImage())
    let pages = (1...3).map { page -> RecognizedPDFPage in
        var lines = [
            OCRLine(text: "Example Book For Dummies", confidence: 1, box: CGRect(x: 0.30, y: 0.92, width: 0.40, height: 0.025)),
            OCRLine(text: "Ordinary body paragraph on page \(page) remains available.", confidence: 1, box: CGRect(x: 0.12, y: 0.60, width: 0.70, height: 0.03)),
        ]
        if page == 2 {
            lines.append(OCRLine(
                text: "Watch the videos at the Dummies website for several helpful demonstrations.",
                confidence: 1, box: CGRect(x: 0.18, y: 0.84, width: 0.70, height: 0.03)
            ))
        }
        return .init(
            page: .init(image: image, physicalPage: page, side: .full, isCover: false, textLines: lines),
            lines: lines
        )
    }
    let text = PDFLayoutAnalyzer().analyze(pages).flatMap(\.blocks).compactMap(\.text).joined(separator: " ")
    #expect(!text.contains("Example Book For Dummies"))
    #expect(text.contains("Watch the videos at the Dummies website"))
}

@Test func illustrationDetectorIgnoresPageFrameOutsideContentArea() {
    let image = try! #require(framedTestImage())
    let illustrations = PDFIllustrationDetector().detect(in: image, excluding: [])
    #expect(illustrations.isEmpty)
}

@Test func illustrationDetectorFindsLocalFigureOnProseHeavyPage() {
    let image = try! #require(mixedContentTestImage())
    let prose = (0..<10).map { index in
        OCRLine(
            text: "This is a normal paragraph line surrounding an illustration.",
            confidence: 1,
            box: CGRect(x: 0.56, y: 0.82 - CGFloat(index) * 0.065, width: 0.34, height: 0.025)
        )
    }
    let illustrations = PDFIllustrationDetector().detect(in: image, excluding: prose)
    #expect(!illustrations.isEmpty)
    #expect(illustrations.contains { $0.box.midX < 0.5 })
}

@Test func repeatedMarginGlyphsBecomeSemanticIconsButAnIsolatedGlyphDoesNot() throws {
    let image = try #require(repeatedMarginIconsTestImage())
    let lines = (0..<4).map { index in
        OCRLine(
            text: "A substantial paragraph begins beside this reusable semantic marker.",
            confidence: 1,
            box: CGRect(x: 0.30, y: 0.72 - CGFloat(index) * 0.14, width: 0.58, height: 0.025)
        )
    }
    let detected = PDFIllustrationDetector().detect(in: image, excluding: lines)
    let icons = detected.filter { $0.role == .icon }
    #expect(icons.count == 4)
    #expect(icons.allSatisfy { $0.box.width < 0.10 && $0.box.height < 0.09 })
    #expect(zip(icons, icons.dropFirst()).allSatisfy { upper, lower in
        upper.box.intersection(lower.box).isNull
    })

    let isolatedLines = [lines[0]]
    let isolated = PDFIllustrationDetector().detect(in: image, excluding: isolatedLines)
    #expect(isolated.allSatisfy { $0.role != .icon })
}

@Test func sparsePageWithSmallGraphicDoesNotBecomeFullPagePlate() throws {
    let image = try #require(mixedContentTestImage())
    let lines = [
        OCRLine(text: "A SHORT DISPLAY HEADING", confidence: 1, box: CGRect(x: 0.55, y: 0.78, width: 0.34, height: 0.04)),
        OCRLine(text: "A brief introductory line remains reflowable text.", confidence: 1, box: CGRect(x: 0.55, y: 0.70, width: 0.34, height: 0.03)),
    ]
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let analyzed = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0]
    let figureBoxes = analyzed.blocks.compactMap { block -> CGRect? in
        if case .figure = block.kind { return block.box }
        return nil
    }
    #expect(!figureBoxes.isEmpty)
    #expect(figureBoxes.allSatisfy { $0.area < 0.5 })
    #expect(analyzed.blocks.compactMap(\.text).joined().contains("brief introductory"))
}

@Test func chapterReferencesDoNotBecomeChapterBoundaries() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "Chapter 7 and Track 33 contain further examples.", confidence: 1, box: CGRect(x: 0.10, y: 0.75, width: 0.72, height: 0.03)),
        OCRLine(text: "This is the continuation of the same ordinary paragraph.", confidence: 1, box: CGRect(x: 0.10, y: 0.70, width: 0.72, height: 0.03)),
    ]
    let analyzed = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0]
    #expect(analyzed.blocks.first?.kind == .paragraph)

    let book = PDFBookAssembler().assemble(
        pages: [.init(
            blocks: [
                .init(kind: .heading, text: "Chapter 1", box: CGRect(x: 0.4, y: 0.9, width: 0.2, height: 0.06)),
                .init(kind: .paragraph, text: "Chapter 7 and Track 33 contain further examples.", box: lines[0].box),
            ],
            continuesPrevious: false, assets: []
        )],
        fallbackTitle: "Test", metadataAuthor: nil, language: "en", coverJPEG: nil
    )
    #expect(book.chapters.count == 1)
    #expect(book.chapters[0].bodyHTML?.contains("Chapter 7 and Track 33") == true)
}

@Test func guillemetRunsBecomeUnorderedItems() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "»» First callout item", confidence: 1, box: CGRect(x: 0.1, y: 0.75, width: 0.6, height: 0.03)),
        OCRLine(text: "» Second callout item", confidence: 1, box: CGRect(x: 0.1, y: 0.65, width: 0.6, height: 0.03)),
    ]
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    #expect(blocks.map(\.kind) == [.unorderedItem, .unorderedItem])
}

@Test func repeatedSingleGlyphMarkerArtifactsAreRemovedWithoutDamagingLists() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "A sentence ends here » h » h » h »", confidence: 0.8, box: CGRect(x: 0.1, y: 0.78, width: 0.72, height: 0.03)),
        OCRLine(text: "Another ends here » . » . » . »", confidence: 0.8, box: CGRect(x: 0.1, y: 0.68, width: 0.72, height: 0.03)),
        OCRLine(text: "» Read the charts carefully.", confidence: 0.9, box: CGRect(x: 0.1, y: 0.58, width: 0.72, height: 0.03)),
    ]
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    let text = blocks.compactMap(\.text).joined(separator: " ")
    #expect(!text.contains("» h"))
    #expect(!text.contains("» ."))
    #expect(text.contains("Read the charts carefully"))
    #expect(blocks.contains { $0.kind == .unorderedItem })
}

@Test func prefaceProseDoesNotInheritCenteredPhysicalFrame() {
    let prose = PDFContentBlock(
        kind: .paragraph,
        text: "This is ordinary introductory prose in a centered print frame.",
        box: CGRect(x: 0.16, y: 0.55, width: 0.68, height: 0.12)
    )
    let heading = PDFContentBlock(
        kind: .heading, text: "PREFACE",
        box: CGRect(x: 0.38, y: 0.80, width: 0.24, height: 0.05)
    )
    let page = AnalyzedPDFPage(blocks: [heading, prose], continuesPrevious: false, assets: [])
    let html = PDFSemanticFrontMatterRenderer(inline: { $0 }).render(
        pages: [page], role: .preface, metadataAuthor: nil
    )
    #expect(html.contains("<h2 class=\"centered\">PREFACE</h2>"))
    #expect(html.contains("<p>This is ordinary introductory prose"))
    #expect(!html.contains("<p class=\"centered\">This is ordinary"))
}

@Test func shadedPanelBecomesSemanticAside() throws {
    let image = try #require(shadedPanelTestImage())
    let lines = [
        OCRLine(text: "A GENERIC SIDEBAR", confidence: 1, box: CGRect(x: 0.22, y: 0.72, width: 0.50, height: 0.05)),
        OCRLine(text: "This panel contains a complete explanatory paragraph.", confidence: 1, box: CGRect(x: 0.22, y: 0.64, width: 0.55, height: 0.03)),
        OCRLine(text: "Its background, not its wording, identifies the structure.", confidence: 1, box: CGRect(x: 0.22, y: 0.57, width: 0.55, height: 0.03)),
        OCRLine(text: "A third line makes the text enclosure unambiguous.", confidence: 1, box: CGRect(x: 0.22, y: 0.50, width: 0.55, height: 0.03)),
    ]
    let regions = PDFShadedRegionDetector().detect(in: image, lines: lines)
    #expect(regions.count == 1)
    #expect(regions[0].contains(CGPoint(x: lines[1].box.midX, y: lines[1].box.midY)))
}

@Test func compactShadedTextPanelBecomesAsideInsteadOfIllustration() throws {
    let image = try #require(compactShadedPanelTestImage())
    let lines = [
        OCRLine(text: "PRACTICE TIP", confidence: 1, box: CGRect(x: 0.35, y: 0.66, width: 0.26, height: 0.035)),
        OCRLine(text: "Keep a relaxed wrist while practicing this exercise.", confidence: 1, box: CGRect(x: 0.34, y: 0.59, width: 0.32, height: 0.028)),
    ]
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let analyzed = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0]
    #expect(analyzed.assets.isEmpty)
    #expect(analyzed.blocks.contains { block in
        if case .aside = block.kind { return true }
        return false
    })
}

@Test func adjacentFigureLabelRendersAsFigcaption() {
    let figure = CGRect(x: 0.30, y: 0.35, width: 0.45, height: 0.30)
    let caption = CGRect(x: 0.12, y: 0.40, width: 0.15, height: 0.08)
    let book = PDFBookAssembler().assemble(
        pages: [.init(blocks: [
            .init(kind: .heading, text: "Chapter 1", box: CGRect(x: 0.4, y: 0.9, width: 0.2, height: 0.05)),
            .init(kind: .definition(term: "FIGURE 1-2", description: "A useful diagram."), text: "FIGURE 1-2: A useful diagram.", box: caption),
            .init(kind: .figure(assetID: "illustration-1"), text: nil, box: figure),
        ], continuesPrevious: false, assets: [
            .init(id: "illustration-1", href: "images/illustration-0001.jpg", mediaType: "image/jpeg", data: Data([1]))
        ])],
        fallbackTitle: "Test", metadataAuthor: nil, language: "en", coverJPEG: nil
    )
    let html = book.chapters.first?.bodyHTML ?? ""
    #expect(html.contains("<figcaption>FIGURE 1-2: A useful diagram.</figcaption>"))
    #expect(!html.contains("class=\"no-indent\"") )
}

@Test func fb2ConverterPreservesStructureImagesAndMetadata() throws {
    let source = ##"<?xml version="1.0" encoding="utf-8"?><FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:xlink="http://www.w3.org/1999/xlink"><description><title-info><genre>prose</genre><author><first-name>Ada</first-name><last-name>Author</last-name></author><author><nickname>Second Writer</nickname></author><book-title>Structured FB2</book-title><coverpage><image xlink:href="#cover"/></coverpage><lang>en</lang></title-info><publish-info><publisher>Test Press</publisher></publish-info></description><body><section><title><p>Opening</p></title><p>Text with <emphasis>emphasis</emphasis> and <strong>strength</strong>.</p><poem><stanza><v>First verse</v><v>Second verse</v></stanza></poem><table><tr><th>Key</th><th>Value</th></tr><tr><td>A</td><td>1</td></tr></table><image xlink:href="#illustration"/><section><title><p>Nested</p></title><p>Nested section text.</p></section></section></body><binary id="cover" content-type="image/png">AQIDBA==</binary><binary content-type="image/jpeg" id="illustration">/9j/2Q==</binary></FictionBook>"##
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tavu-\(UUID().uuidString).fb2")
    try Data(source.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let data = try NativeFB2Converter().convert(url: url)
    try NativeEPUBValidator.validate(data)
    let archive = try ZipArchiveReader(data: data)
    let package = String(decoding: try archive.read("OEBPS/package.opf"), as: UTF8.self)
    let chapters = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/chapter-") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(package.contains("Ada Author, Second Writer"))
    #expect(package.contains("Test Press"))
    #expect(package.contains("media-type=\"image/png\" properties=\"cover-image\""))
    #expect(chapters.contains("<em>emphasis</em>"))
    #expect(chapters.contains("class=\"poem\""))
    #expect(chapters.contains("<table>"))
    #expect(chapters.contains("fb2-image-2.jpg"))
    #expect(chapters.contains("Nested section text."))
    #expect(!chapters.contains(">Chapter "))
}

@Test func bilingualConverterAcceptsReplaceableParserAndBuilder() throws {
    let source = NativeBook(
        title: "Source", language: "en",
        chapters: [.init(title: "", paragraphs: ["One paragraph."])]
    )
    let translation = NativeBook(
        title: "Translation", language: "fi",
        chapters: [.init(title: "", paragraphs: ["Yksi kappale."])]
    )
    let expected = Data("custom-builder".utf8)
    let components = NativeConversionComponents(
        bookParser: SequentialBookParser([source, translation]),
        bookBuilder: ConstantBookBuilder(data: expected),
        embeddingLoader: MLXSentenceEmbeddingProviderLoader()
    )
    let output = try NativeBilingualConverter(components: components).convertStructurally(
        sourceURL: URL(fileURLWithPath: "/source.epub"),
        translationURL: URL(fileURLWithPath: "/translation.epub")
    )
    #expect(output == expected)
}

@Test func bilingualCancellationIsNotDowngradedToStructuralFallback() async {
    let book = NativeBook(
        title: "Book", language: "en",
        chapters: [.init(title: "", paragraphs: ["A paragraph long enough for alignment."])]
    )
    let components = NativeConversionComponents(
        bookParser: SequentialBookParser([book, book]),
        bookBuilder: NativeEPUBBookBuilder(),
        embeddingLoader: SlowEmbeddingLoader()
    )
    let task = Task {
        try await NativeBilingualConverter(components: components).convertWithReport(
            sourceURL: URL(fileURLWithPath: "/source.epub"),
            translationURL: URL(fileURLWithPath: "/translation.epub"),
            progress: { _, _ in }
        )
    }
    try? await Task.sleep(for: .milliseconds(20))
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Cancellation should stop conversion")
    } catch is CancellationError {
        // Expected: cancellation must never silently select structural alignment.
    } catch {
        Issue.record("Unexpected cancellation error: \(error)")
    }
}

@Test func assemblerRepairsDialogueAndFigurePageBreaks() {
    let box = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.1)
    let title = AnalyzedPDFPage(
        blocks: [
            .init(kind: .heading, text: "Test Book", box: box),
            .init(kind: .paragraph, text: "Test Author", box: box),
        ],
        continuesPrevious: false,
        assets: []
    )
    let start = AnalyzedPDFPage(
        blocks: [
            .init(kind: .heading, text: "Chapter 1", box: box),
            .init(kind: .paragraph, text: "'This sentence crosses a page. It still", box: box),
        ],
        continuesPrevious: false,
        assets: []
    )
    let finish = AnalyzedPDFPage(
        blocks: [
            .init(kind: .figure(assetID: "illustration-1"), text: nil, box: box),
            .init(kind: .paragraph, text: "'belongs to the same paragraph.'", box: box),
        ],
        continuesPrevious: false,
        assets: [.init(id: "illustration-1", href: "images/illustration-0001.jpg", mediaType: "image/jpeg", data: Data())]
    )

    let book = PDFBookAssembler().assemble(
        pages: [title, start, finish], fallbackTitle: "Test Book", metadataAuthor: nil,
        language: "en", coverJPEG: nil
    )
    let html = book.chapters.last?.bodyHTML ?? ""
    #expect(html.contains("This sentence crosses a page. It still belongs to the same paragraph."))
    #expect((html.range(of: "same paragraph.")?.lowerBound ?? html.endIndex) < (html.range(of: "<figure>")?.lowerBound ?? html.startIndex))
}

@Test func assemblerKeepsFirstContentPageAndLocalizedChapterHeading() {
    let box = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.04)
    let firstContent = AnalyzedPDFPage(
        blocks: (0..<18).map {
            .init(kind: .paragraph, text: "Opening content line \($0) must not be mistaken for a title page.", box: box)
        },
        continuesPrevious: false,
        assets: []
    )
    let localizedChapter = AnalyzedPDFPage(
        blocks: [
            .init(kind: .heading, text: "Luku 1", box: box),
            .init(kind: .paragraph, text: "Varsinainen luku alkaa tästä.", box: box),
        ],
        continuesPrevious: false,
        assets: []
    )
    let book = PDFBookAssembler().assemble(
        pages: [firstContent, localizedChapter], fallbackTitle: "Finnish Book", metadataAuthor: nil,
        language: "fi", coverJPEG: nil
    )
    let html = book.chapters.compactMap(\.bodyHTML).joined()
    #expect(html.contains("Opening content line 0"))
    #expect(html.contains("<h1 class=\"chapter-title\">Luku 1</h1>"))
    #expect(!html.contains("Chapter 1"))
}

@Test func assemblerPreservesOrderedListStartsAcrossSeparatedRuns() {
    let box = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.04)
    let book = PDFBookAssembler().assemble(
        pages: [
            .init(blocks: [.init(kind: .heading, text: "Test Book", box: box)], continuesPrevious: false, assets: []),
            .init(blocks: [
                .init(kind: .orderedItem(number: 1), text: "1. First mechanism", box: box),
                .init(kind: .orderedItem(number: 2), text: "2. Second mechanism", box: box),
                .init(kind: .paragraph, text: "An intervening note.", box: box),
                .init(kind: .orderedItem(number: 6), text: "6. Sixth mechanism", box: box),
            ], continuesPrevious: false, assets: []),
        ], fallbackTitle: "Test Book", metadataAuthor: nil, language: "en", coverJPEG: nil
    )
    let html = book.chapters.last?.bodyHTML ?? ""
    #expect(html.contains("<ol start=\"1\"><li>First mechanism</li><li>Second mechanism</li></ol>"))
    #expect(html.contains("<ol start=\"6\"><li>Sixth mechanism</li></ol>"))
}

@Test func assemblerPreservesComplexFrontMatterAsSemanticText() {
    let box = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.05)
    func sourcePage(_ number: Int, text: String, ink: Double = 0.08) -> AnalyzedPDFPage {
        .init(
            blocks: text.isEmpty ? [] : [.init(kind: .paragraph, text: text, box: box)],
            continuesPrevious: false,
            assets: [],
            sourcePageAsset: .init(
                id: "source-page-\(number)", href: "images/source-page-\(number).jpg",
                mediaType: "image/jpeg", data: Data([UInt8(number)])
            ),
            physicalPage: number,
            sourceInkRatio: ink,
            sourceLines: text.isEmpty ? [] : [.init(text: text, confidence: 1, box: box)]
        )
    }
    let book = PDFBookAssembler().assemble(
        pages: [
            sourcePage(2, text: "A DECORATIVE TITLE PAGE"),
            sourcePage(3, text: "Digitized by the Internet Archive with funding from a foundation"),
            sourcePage(4, text: "OCR dust", ink: 0.005),
            sourcePage(5, text: "INDEX: the numerals are references, not pages"),
            sourcePage(6, text: "Cams, 95, 96, 97. Gears, 7, 43, 49. Levers, 12, 13, 14."),
        ],
        fallbackTitle: "A Test Book", metadataAuthor: "Test Author", language: "en", coverJPEG: nil
    )

    #expect(book.chapters.map(\.title) == ["Front matter", "Index"])
    #expect(book.assets.isEmpty)
    let html = book.chapters.compactMap(\.bodyHTML).joined()
    #expect(html.contains("A DECORATIVE TITLE PAGE"))
    #expect(html.contains("source-front-matter"))
    #expect(html.contains("centered-layout"))
    #expect(html.contains("<h1>Index</h1>"))
    #expect(!html.contains("index-flow"))
    #expect(!html.contains("index-grid"))
    #expect(!html.contains("index-column"))
    #expect(!html.contains("<img"))
    #expect(!html.contains("Digitized by the Internet Archive"))
    #expect(!html.contains("OCR dust"))
}

@Test func indexRecoversMissingAndDamagedAlphabetHeadingsGenerically() {
    let lines = ["INDEX", "A.", "Aardvark, 1.", "B.", "Balance, 2.", "Cams, 3.", "Differential, 4.", "Pp", "Pantograph, 5."]
        .enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.9,
                box: CGRect(x: 0.1, y: 0.9 - CGFloat(index) * 0.075, width: 0.4, height: 0.035)
            )
        }
    let blank = AnalyzedPDFPage(
        blocks: [], continuesPrevious: false, assets: [],
        sourcePageAsset: .init(id: "blank", href: "images/blank.jpg", mediaType: "image/jpeg", data: Data([0])),
        physicalPage: 1, sourceInkRatio: 0, sourceLines: []
    )
    let index = AnalyzedPDFPage(
        blocks: [.init(kind: .heading, text: "INDEX", box: lines[0].box)],
        continuesPrevious: false, assets: [],
        sourcePageAsset: .init(id: "index", href: "images/index.jpg", mediaType: "image/jpeg", data: Data([1])),
        physicalPage: 2, sourceInkRatio: 0.08, sourceLines: lines
    )
    let book = PDFBookAssembler().assemble(
        pages: [blank, index], fallbackTitle: "Test", metadataAuthor: nil,
        language: "en", coverJPEG: nil
    )
    let html = book.chapters.compactMap(\.bodyHTML).joined()
    #expect(html.contains("<h2>A.</h2>"))
    #expect(html.contains("<h2>B.</h2>"))
    #expect(html.contains("<h2>C.</h2><p>Cams, 3.</p>"))
    #expect(html.contains("<h2>D.</h2><p>Differential, 4.</p>"))
    #expect(html.contains("<h2>P.</h2><p>Pantograph, 5.</p>"))
    #expect(!html.contains(">Pp<"))
}

@Test func semanticClassifierDefaultsUnmarkedProseToBody() {
    func page(_ text: String, box: CGRect) -> AnalyzedPDFPage {
        .init(
            blocks: [.init(kind: .paragraph, text: text, box: box)],
            continuesPrevious: false,
            assets: [],
            physicalPage: 1,
            sourceInkRatio: 0.08,
            sourceLines: [.init(text: text, confidence: 0.95, box: box)]
        )
    }
    let title = page("A UNIVERSAL BOOK TITLE", box: CGRect(x: 0.2, y: 0.7, width: 0.6, height: 0.06))
    let prose = page(
        "This novel begins immediately without a chapter label and continues as ordinary flowing prose.",
        box: CGRect(x: 0.08, y: 0.7, width: 0.84, height: 0.04)
    )
    let centeredDivider = page("A CENTERED SCENE DIVIDER", box: CGRect(x: 0.2, y: 0.7, width: 0.6, height: 0.05))
    #expect(PDFPageSemanticClassifier().classify([title, prose, centeredDivider]) == [.title, .body, .body])
}

@Test func structuralHeadingUsesExactAlternativeOnlyInDisplayPosition() {
    let displayBox = CGRect(x: 0.36, y: 0.72, width: 0.28, height: 0.05)
    #expect(PDFStructuralVocabulary.preferredHeading(
        from: ["Phebe’ Be", "PREFACE."], box: displayBox
    ) == "PREFACE")
    #expect(PDFStructuralVocabulary.preferredHeading(
        from: ["Phebe’ Be", "PREFACE."],
        box: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.025)
    ) == nil)
    #expect(PDFStructuralVocabulary.preferredHeading(
        from: ["Phebe’ Be", "Perhaps"], box: displayBox
    ) == nil)
}

@Test func pdfLayoutPreservesDetectedDropCapWithoutPageDecoration() throws {
    let image = try #require(testImage())
    let lines = [
        OCRLine(text: "T", confidence: 1, box: CGRect(x: 0.10, y: 0.70, width: 0.035, height: 0.085)),
        OCRLine(text: "he opening paragraph starts here.", confidence: 1, box: CGRect(x: 0.14, y: 0.72, width: 0.55, height: 0.035)),
        OCRLine(text: "It continues as ordinary reflowable prose.", confidence: 1, box: CGRect(x: 0.10, y: 0.64, width: 0.60, height: 0.035)),
    ]
    let page = RecognizedPDFPage(
        page: .init(image: image, physicalPage: 1, side: .full, isCover: false),
        lines: lines
    )
    let analyzed = try #require(PDFLayoutAnalyzer().analyze([page]).first)
    #expect(analyzed.blocks.first?.startsWithDropCap == true)

    let book = PDFBookAssembler().assemble(
        pages: [analyzed], fallbackTitle: "Test", metadataAuthor: nil,
        language: "en", coverJPEG: nil
    )
    let html = book.chapters.compactMap(\.bodyHTML).joined()
    #expect(html.contains("class=\"drop-cap\""))
    #expect(!html.contains("source-layout-page"))
}

@Test func semanticClassifierAllowsJacketBlurbBeforeStrongTitle() {
    func page(_ lines: [String], centered: Bool) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: centered ? 0.2 : 0.08, y: 0.8 - CGFloat(index) * 0.08, width: centered ? 0.6 : 0.84, height: 0.04)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let blurb = page([
        "This descriptive jacket copy is dense prose placed before the interior title page of the volume.",
        "It must not permanently lock the classifier into body mode after only one isolated page.",
    ], centered: false)
    let title = page(["A UNIVERSAL TITLE", "A GENERAL SUBTITLE", "AN AUTHOR NAME"], centered: true)
    #expect(PDFPageSemanticClassifier().classify([blurb, title]) == [.body, .title])
}

@Test func semanticClassifierDoesNotTurnImageCreditsIntoCopyrightPages() {
    func page(_ lines: [String], centered: Bool = false) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: centered ? 0.2 : 0.08, y: 0.84 - CGFloat(index) * 0.06, width: centered ? 0.6 : 0.82, height: 0.03)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let body = page([
        "Ordinary chapter prose continues across this page and explains the subject in full.",
        "A second paragraph makes the established body sequence unambiguous for classification.",
    ])
    let creditedFigurePage = page([
        "This paragraph discusses the illustrated technique in ordinary narrative form.",
        "Photograph © Example Photographer, printed in the author’s studio notes.",
    ])
    let lateDisplay = page(["A SHORT CENTERED DISPLAY LINE"], centered: true)
    #expect(PDFPageSemanticClassifier().classify([
        body, body, creditedFigurePage, lateDisplay,
    ]) == [.body, .body, .body, .body])
}

@Test func semanticClassifierUsesGenericFrontMatterStructure() {
    func page(_ lines: [String], centered: Bool = false) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: centered ? 0.2 : 0.08, y: 0.82 - CGFloat(index) * 0.07, width: centered ? 0.6 : 0.84, height: 0.035)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let title = page(["A BOOK TITLE", "A SUBTITLE", "AN AUTHOR"], centered: true)
    let copyright = page(["Copyright © 2026", "All rights reserved", "ISBN 978-0-00-000000-0"], centered: true)
    let contents = page(["CONTENTS"], centered: true)
    let contentsContinuation = page([
        "Opening Chapter ........ 1", "Another Chapter ........ 9",
        "Third Chapter ........ 17", "Appendix ........ 25",
    ])
    let body = page([
        "The book begins with ordinary prose and no dependency on a particular title or language.",
        "Its second sentence makes the body-text classification structurally unambiguous.",
    ])
    #expect(PDFPageSemanticClassifier().classify([
        title, copyright, contents, contentsContinuation, body,
    ]) == [.title, .copyright, .contents, .contents, .body])
}

@Test func semanticClassifierContinuesModernContentsWithoutDotLeaders() {
    func page(_ lines: [String]) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: 0.08, y: 0.84 - CGFloat(index) * 0.06, width: 0.76, height: 0.03)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let heading = page(["CONTENTS"])
    let continuation = page([
        "Chapter 7", "Playing Your First Song", "Chapter 8", "Fingerpicking Patterns",
        "Chapter 9", "Advanced Rhythm Techniques",
    ])
    #expect(PDFPageSemanticClassifier().classify([heading, continuation]) == [.contents, .contents])
}

@Test func semanticClassifierAllowsSmallDecorationsOnSparseTitleLeaf() {
    let lines = [
        OCRLine(text: "A UNIVERSAL BOOK TITLE", confidence: 1, box: CGRect(x: 0.22, y: 0.74, width: 0.56, height: 0.06)),
        OCRLine(text: "by A. Writer", confidence: 1, box: CGRect(x: 0.36, y: 0.60, width: 0.28, height: 0.035)),
        OCRLine(text: "A Publishing Brand", confidence: 1, box: CGRect(x: 0.35, y: 0.48, width: 0.30, height: 0.03)),
    ]
    let page = AnalyzedPDFPage(
        blocks: [
            .init(kind: .figure(assetID: "ornament-1"), text: nil, box: CGRect(x: 0.15, y: 0.84, width: 0.70, height: 0.06)),
            .init(kind: .figure(assetID: "ornament-2"), text: nil, box: CGRect(x: 0.38, y: 0.38, width: 0.24, height: 0.05)),
        ] + lines.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
        continuesPrevious: false, assets: [], physicalPage: 1,
        sourceInkRatio: 0.05, sourceLines: lines
    )
    #expect(PDFPageSemanticClassifier().classify([page]) == [.title])
}

@Test func semanticContentsSplitsCollapsedEntriesIntoOneReflowableColumn() {
    func page(_ number: Int, lines: [OCRLine]) -> AnalyzedPDFPage {
        .init(
            blocks: lines.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [],
            sourcePageAsset: .init(
                id: "source-\(number)", href: "images/source-\(number).jpg",
                mediaType: "image/jpeg", data: Data([UInt8(number)])
            ),
            physicalPage: number, sourceInkRatio: 0.08, sourceLines: lines
        )
    }
    let contents = page(1, lines: [
        .init(text: "Table of Contents", confidence: 1, box: CGRect(x: 0.30, y: 0.88, width: 0.40, height: 0.05)),
        .init(
            text: "PART 1: GETTING STARTED . . . . 1 CHAPTER 1: First Steps . . . . 3",
            confidence: 1, box: CGRect(x: 0.08, y: 0.74, width: 0.84, height: 0.035)
        ),
        .init(
            text: "Holding the Instrument . . . . 5 Tuning Carefully . . . . 9",
            confidence: 1, box: CGRect(x: 0.14, y: 0.66, width: 0.76, height: 0.035)
        ),
    ])
    let body = page(2, lines: [
        .init(
            text: "Ordinary body prose begins here and continues as a complete explanatory sentence.",
            confidence: 1, box: CGRect(x: 0.08, y: 0.72, width: 0.84, height: 0.035)
        ),
    ])
    let book = PDFBookAssembler().assemble(
        pages: [contents, body], fallbackTitle: "A Test Book", metadataAuthor: nil,
        language: "en", coverJPEG: nil
    )
    let html = book.chapters.first(where: { $0.title == "Contents" })?.bodyHTML ?? ""
    #expect(html.contains("toc-level-1"))
    #expect(html.contains("toc-level-2"))
    #expect(html.contains("toc-level-3"))
    #expect(html.components(separatedBy: "class=\"toc-entry").count - 1 == 4)
    #expect(html.contains("<span class=\"toc-page\">9</span>"))
    #expect(!html.contains(". . . ."))
    #expect(!html.contains("centered"))
}

@Test func semanticContentsHandlesVeryLongCollapsedRowsWithoutRegexBacktracking() {
    let source = (1...300).map { "Entry \($0) . . . . \($0)" }.joined(separator: " ")
    let line = OCRLine(
        text: source, confidence: 1,
        box: CGRect(x: 0.05, y: 0.7, width: 0.9, height: 0.04)
    )
    let page = AnalyzedPDFPage(
        blocks: [.init(kind: .paragraph, text: source, box: line.box)],
        continuesPrevious: false, assets: [], physicalPage: 1,
        sourceInkRatio: 0.08, sourceLines: [line]
    )
    let html = PDFSemanticFrontMatterRenderer(inline: { $0 }).render(
        pages: [page], role: .contents, metadataAuthor: nil
    )
    #expect(html.components(separatedBy: "class=\"toc-entry").count - 1 == 300)
    #expect(html.contains("<span class=\"toc-page\">300</span>"))
}

@Test func semanticContentsDropsLeaderWhenNextEntryLostItsLocator() {
    let source = "Holding your uke left-handed . . . . . Developing Your Strumming . . . . . 32"
    let line = OCRLine(
        text: source, confidence: 1,
        box: CGRect(x: 0.05, y: 0.7, width: 0.9, height: 0.04)
    )
    let page = AnalyzedPDFPage(
        blocks: [.init(kind: .paragraph, text: source, box: line.box)],
        continuesPrevious: false, assets: [], physicalPage: 1,
        sourceInkRatio: 0.08, sourceLines: [line]
    )
    let html = PDFSemanticFrontMatterRenderer(inline: { $0 }).render(
        pages: [page], role: .contents, metadataAuthor: nil
    )
    #expect(html.components(separatedBy: "class=\"toc-entry").count - 1 == 2)
    #expect(html.contains("Holding your uke left-handed</span></p>"))
    #expect(html.contains("Developing Your Strumming</span> <span class=\"toc-page\">32</span>"))
    #expect(!html.contains(". . ."))
}

@Test func semanticClassifierContinuesSparseAlphabeticalIndexGenerically() {
    func page(_ lines: [String]) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: 0.08, y: 0.90 - CGFloat(index) * 0.055, width: 0.40, height: 0.025)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let heading = page(["INDEX"])
    let continuation = page([
        "A", "alternate tunings, 117", "amplifiers, 228–229", "B",
        "barre chords, 91, 135", "body position, 24", "C", "capos, 79",
    ])
    #expect(PDFPageSemanticClassifier().classify([heading, continuation]) == [.index, .index])
}

@Test func semanticClassifierBridgesOneDamagedStructuralLeaf() {
    func page(_ lines: [String]) -> AnalyzedPDFPage {
        let observations = lines.enumerated().map { index, text in
            OCRLine(
                text: text, confidence: 0.95,
                box: CGRect(x: 0.08, y: 0.84 - CGFloat(index) * 0.07, width: 0.76, height: 0.03)
            )
        }
        return .init(
            blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
            sourceLines: observations
        )
    }
    let first = page(["CONTENTS AT A GLANCE", "Chapter 1 . . . . 1"])
    let damaged = page(["A merged extraction without its page locators"])
    let resumed = page(["TABLE OF CONTENTS", "Chapter 2 . . . . 19"])
    #expect(PDFPageSemanticClassifier().classify([first, damaged, resumed]) == [.contents, .contents, .contents])
}

@Test func semanticClassifierFindsIndexWhenRunningHeadRemovedItsTitle() {
    let source = [
        "A", "alternate tunings, 117", "amplifiers, 228–229", "apps, 238–239",
        "B", "barre chords, 91, 135", "body position, 24", "bridges, 243",
    ]
    let observations = source.enumerated().map { index, text in
        OCRLine(
            text: text, confidence: 0.95,
            box: CGRect(x: index < 4 ? 0.08 : 0.54, y: 0.90 - CGFloat(index % 4) * 0.07, width: 0.38, height: 0.025)
        )
    }
    let page = AnalyzedPDFPage(
        blocks: observations.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
        continuesPrevious: false, assets: [], physicalPage: 1, sourceInkRatio: 0.08,
        sourceLines: observations
    )
    #expect(PDFPageSemanticClassifier().classify([page]) == [.index])
}

@Test func sourceAwareAssemblerKeepsBackIndexAfterUnchapteredBody() {
    func page(_ number: Int, lines: [String], centered: Bool = false) -> AnalyzedPDFPage {
        let boxes = lines.enumerated().map { index, text in
            OCRLine(
                text: text,
                confidence: 0.95,
                box: CGRect(x: centered ? 0.2 : 0.08, y: 0.82 - CGFloat(index) * 0.08, width: centered ? 0.6 : 0.4, height: 0.035)
            )
        }
        return .init(
            blocks: boxes.map { .init(kind: .paragraph, text: $0.text, box: $0.box) },
            continuesPrevious: false,
            assets: [],
            sourcePageAsset: .init(id: "page-\(number)", href: "images/page-\(number).jpg", mediaType: "image/jpeg", data: Data([1])),
            physicalPage: number,
            sourceInkRatio: 0.08,
            sourceLines: boxes
        )
    }
    let body = page(1, lines: [
        "The narrative starts here without any numbered chapter heading and remains normal prose.",
        "A second substantial sentence confirms that this is body text rather than a title page.",
    ])
    let index = page(2, lines: ["INDEX"], centered: true)
    let continuation = page(3, lines: [
        "Alpha, 1, 2, 3.", "Beta, 4, 5, 6.", "Gamma, 7, 8, 9.",
    ])
    let book = PDFBookAssembler().assemble(
        pages: [body, index, continuation], fallbackTitle: "Universal Book",
        metadataAuthor: nil, language: "en", coverJPEG: nil
    )
    #expect(book.chapters.map(\.title) == ["Universal Book", "Index"])
    #expect(book.chapters[0].bodyHTML?.contains("narrative starts here") == true)
    #expect(book.chapters[1].bodyHTML?.contains("Gamma, 7, 8, 9") == true)
}

@Test func pdfLayoutRepairsDigitLikeListMarkersBeforeGrouping() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "6о. Sixtieth mechanism starts here.", confidence: 0.8, box: CGRect(x: 0.08, y: 0.82, width: 0.38, height: 0.025)),
        OCRLine(text: "Continuation of mechanism sixty.", confidence: 0.9, box: CGRect(x: 0.10, y: 0.77, width: 0.35, height: 0.025)),
        OCRLine(text: "6i. Sixty-first mechanism starts here.", confidence: 0.8, box: CGRect(x: 0.08, y: 0.68, width: 0.38, height: 0.025)),
        OCRLine(text: "Continuation of mechanism sixty-one.", confidence: 0.9, box: CGRect(x: 0.10, y: 0.63, width: 0.35, height: 0.025)),
        OCRLine(text: "62. Sixty-second mechanism starts here.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.54, width: 0.38, height: 0.025)),
        OCRLine(text: "63. Sixty-third mechanism starts here.", confidence: 0.9, box: CGRect(x: 0.08, y: 0.44, width: 0.38, height: 0.025)),
    ]
    let analyzed = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0]
    let numbers = analyzed.blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == [60, 61, 62, 63])
    #expect(analyzed.blocks.first?.text?.hasPrefix("60.") == true)
}

@Test func pdfNumericHeuristicsPreferDigitsWithoutConvertingBareAmbiguousLetters() {
    #expect(PDFNumericHeuristics.leadingMarker(in: "6i. Text")?.marker == .single(61))
    #expect(PDFNumericHeuristics.leadingMarker(in: "II. Text")?.marker == .single(11))
    #expect(PDFNumericHeuristics.leadingMarker(in: "I5. Text")?.marker == .single(15))
    #expect(PDFNumericHeuristics.leadingMarker(in: "1S. Text")?.marker == .single(15))
    #expect(PDFNumericHeuristics.leadingMarker(in: "S. Lettered item") == nil)
    #expect(PDFNumericHeuristics.leadingMarker(in: "B. Lettered item") == nil)
    #expect(PDFNumericHeuristics.leadingMarker(in: "No. Ordinary prose") == nil)
}

@Test func pdfLayoutRestoresOneAndKeepsWrappedNumericReferenceInline() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let source = [
        "5. Fifth item.", "I. First item.", "2. Second item.", "3. Third item.",
        "4. Fourth item.", "6. Sixth item.", "7. Seventh item.", "8. Eighth item.",
        "9. Same purpose as", "8. This sentence continues item nine.", "10. Tenth item.",
    ]
    let lines = source.enumerated().map { index, text in
        OCRLine(text: text, confidence: 0.9, box: CGRect(
            x: 0.10, y: 0.88 - CGFloat(index) * 0.065,
            width: 0.42 - CGFloat(index % 3) * 0.015, height: 0.025
        ))
    }
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    let numbers = blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == Array(1...10))
    let ninth = try #require(blocks.first { block in
        if case .orderedItem(number: 9) = block.kind { return true }
        return false
    })
    #expect(ninth.text?.contains("as 8. This sentence") == true)
}

@Test func pdfLayoutRepairsDoubleCapitalIAsElevenInNumberedRun() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let source = ["15. Fifteen", "II. Eleven", "12. Twelve", "13. Thirteen", "14. Fourteen"]
    let lines = source.enumerated().map { index, text in
        OCRLine(text: text, confidence: 0.9, box: CGRect(x: 0.1, y: 0.8 - CGFloat(index) * 0.1, width: 0.4, height: 0.03))
    }
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    let numbers = blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == [11, 12, 13, 14, 15])
}

@Test func pdfLayoutKeepsCrossColumnContinuationAtItsSourcePosition() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "11. Eleven.", confidence: 1, box: CGRect(x: 0.08, y: 0.80, width: 0.38, height: 0.03)),
        OCRLine(text: "12. Twelve.", confidence: 1, box: CGRect(x: 0.08, y: 0.62, width: 0.38, height: 0.03)),
        OCRLine(text: "13. Thirteen.", confidence: 1, box: CGRect(x: 0.08, y: 0.44, width: 0.38, height: 0.03)),
        OCRLine(text: "14. Fourteen.", confidence: 1, box: CGRect(x: 0.08, y: 0.26, width: 0.38, height: 0.03)),
        OCRLine(text: "15. Starts at the lower left and", confidence: 1, box: CGRect(x: 0.08, y: 0.12, width: 0.38, height: 0.03)),
        OCRLine(text: "continues at the upper right.", confidence: 1, box: CGRect(x: 0.54, y: 0.80, width: 0.38, height: 0.03)),
        OCRLine(text: "16. Sixteen.", confidence: 1, box: CGRect(x: 0.54, y: 0.60, width: 0.38, height: 0.03)),
        OCRLine(text: "17. Seventeen.", confidence: 1, box: CGRect(x: 0.54, y: 0.42, width: 0.38, height: 0.03)),
    ]
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    let numbers = blocks.compactMap { block -> Int? in
        guard case let .orderedItem(number) = block.kind else { return nil }
        return number
    }
    #expect(numbers == Array(11...17))
    #expect(blocks.first(where: { $0.text?.hasPrefix("15.") == true })?.text?.contains("upper right") == true)
}

@Test func pdfLayoutKeepsSharedNumberRangesVisible() throws {
    let image = try #require(testImage())
    let page = RenderedPDFPage(image: image, physicalPage: 1, side: .full, isCover: false)
    let lines = [
        OCRLine(text: "16 and 17. Shared description.", confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.03)),
        OCRLine(text: "19, 20, 21, and 22. Another shared description.", confidence: 1, box: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.03)),
    ]
    let blocks = PDFLayoutAnalyzer().analyze([.init(page: page, lines: lines)])[0].blocks
    #expect(blocks.map(\.kind) == [.paragraph, .paragraph])
    #expect(blocks[0].text?.hasPrefix("16 and 17.") == true)
    #expect(blocks[1].text?.hasPrefix("19, 20, 21, and 22.") == true)
}

@Test func structuredTableDetectorRequiresARegularGrid() {
    let lines = [
        OCRLine(text: "Name", confidence: 1, box: CGRect(x: 0.1, y: 0.8, width: 0.15, height: 0.04)),
        OCRLine(text: "Year", confidence: 1, box: CGRect(x: 0.55, y: 0.8, width: 0.12, height: 0.04)),
        OCRLine(text: "Alpha", confidence: 1, box: CGRect(x: 0.1, y: 0.7, width: 0.15, height: 0.03)),
        OCRLine(text: "2024", confidence: 1, box: CGRect(x: 0.55, y: 0.7, width: 0.12, height: 0.03)),
        OCRLine(text: "Beta", confidence: 1, box: CGRect(x: 0.1, y: 0.6, width: 0.15, height: 0.03)),
        OCRLine(text: "2025", confidence: 1, box: CGRect(x: 0.55, y: 0.6, width: 0.12, height: 0.03)),
    ]
    let tables = PDFStructuredTableDetector().detect(in: lines)
    #expect(tables.count == 1)
    #expect(tables.first?.rows.count == 3)
    #expect(tables.first?.hasHeader == true)

    let box = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.1)
    let book = PDFBookAssembler().assemble(
        pages: [
            .init(blocks: [.init(kind: .heading, text: "Test Book", box: box)], continuesPrevious: false, assets: []),
            .init(blocks: [
                .init(kind: .heading, text: "Chapter 1", box: box),
                .init(kind: .table(rows: tables[0].rows, hasHeader: true), text: nil, box: tables[0].box),
            ], continuesPrevious: false, assets: []),
        ],
        fallbackTitle: "Test Book", metadataAuthor: nil, language: "en", coverJPEG: nil
    )
    #expect(book.chapters.last?.bodyHTML?.contains("<th scope=\"col\">Name</th>") == true)
}

@Test func structuredTableDetectorRejectsParallelIndexColumns() {
    let rows = [
        ("Balance, 12, 14.", "Crank, 39, 116."),
        ("Barometer, 501.", "Drill, 359."),
        ("Blower, fan, 497.", "Eccentrics, 89, 90."),
        ("Brake, friction, 242.", "Fountain, 464."),
    ]
    let lines = rows.enumerated().flatMap { index, row in
        let y = 0.80 - CGFloat(index) * 0.08
        return [
            OCRLine(text: row.0, confidence: 1, box: CGRect(x: 0.08, y: y, width: 0.34, height: 0.03)),
            OCRLine(text: row.1, confidence: 1, box: CGRect(x: 0.55, y: y, width: 0.34, height: 0.03)),
        ]
    }
    #expect(PDFStructuredTableDetector().detect(in: lines).isEmpty)
}

@Test func buildsExternalBilingualEpubStructurallyWhenProvided() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let source = environment["TAVU_BILINGUAL_SOURCE"],
          let translation = environment["TAVU_BILINGUAL_TRANSLATION"] else { return }
    let data = try NativeBilingualConverter().convertStructurally(
        sourceURL: URL(fileURLWithPath: source), translationURL: URL(fileURLWithPath: translation)
    )
    let archive = try ZipArchiveReader(data: data)
    #expect(archive.entries.keys.contains { $0.hasPrefix("OEBPS/text/chapter-") })
    let text = try archive.entries.keys.filter { $0.hasPrefix("OEBPS/text/chapter-") }
        .map { String(decoding: try archive.read($0), as: UTF8.self) }.joined()
    #expect(text.contains("class=\"translation\""))
    if let output = environment["TAVU_BILINGUAL_OUTPUT"] {
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TAVU_TEST_MLX"] == "1"))
func multilingualMLXEmbeddingsMatchMeaningAcrossLanguages() async throws {
    let provider = try await MLXSentenceEmbeddingProvider.load()
    let vectors = try await provider.vectors(for: [
        "It was a wonderful night, the kind that can only happen when we are young.",
        "Была чудная ночь, такая ночь, которая разве только и может быть тогда, когда мы молоды.",
        "The railway station closes at midnight.",
        Array(repeating: "This long paragraph must not be silently truncated.", count: 80).joined(separator: " "),
    ]) { _ in }
    func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float {
        zip(lhs, rhs).reduce(Float(0)) { $0 + $1.0 * $1.1 }
    }
    #expect(vectors.count == 4)
    #expect(vectors[3].allSatisfy { $0.isFinite })
    #expect(cosine(vectors[0], vectors[1]) > cosine(vectors[0], vectors[2]))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TAVU_BENCHMARK_MLX"] == "1"))
func benchmarksMLXEmbeddingThroughputWhenRequested() async throws {
    let provider = try await MLXSentenceEmbeddingProvider.load()
    let texts = (0..<2048).map { "Sentence \($0) has enough words to resemble a short paragraph from a real book." }
    let started = Date()
    let vectors = try await provider.vectors(for: texts) { _ in }
    let elapsed = Date().timeIntervalSince(started)
    print("MLX_BENCHMARK vectors=\(vectors.count) seconds=\(elapsed) per_second=\(Double(vectors.count) / elapsed)")
    #expect(vectors.count == texts.count)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TAVU_TEST_MLX"] == "1" && ProcessInfo.processInfo.environment["TAVU_BILINGUAL_SOURCE"] != nil && ProcessInfo.processInfo.environment["TAVU_BILINGUAL_TRANSLATION"] != nil))
func buildsExternalBilingualEpubWithMLXWhenProvided() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let source = environment["TAVU_BILINGUAL_SOURCE"],
          let translation = environment["TAVU_BILINGUAL_TRANSLATION"],
          environment["TAVU_TEST_MLX"] == "1" else { return }
    let result = try await NativeBilingualConverter().convertWithReport(
        sourceURL: URL(fileURLWithPath: source),
        translationURL: URL(fileURLWithPath: translation),
        progress: { _, _ in }
    )
    if let preview = result.preview {
        #expect((1...BookPreview.wordLimit).contains(preview.wordCount))
        try NativeEPUBValidator.validate(preview.data)
    }
    #expect(result.report.mode == .semantic)
    #expect(result.report.sourceCoverage > 0.5)
    #expect(result.report.translationCoverage > 0.5)
    let archive = try ZipArchiveReader(data: result.data)
    #expect(archive.entries.keys.contains { $0.hasPrefix("OEBPS/text/chapter-") })
    if let output = environment["TAVU_BILINGUAL_OUTPUT"] {
        try result.data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}

private struct SyntheticChapter {
    let id: String
    let href: String
    let navigationTitle: String?
    let body: String
}

private func syntheticBilingualSource() -> Data {
    syntheticEPUB(
        title: "Synthetic Source",
        language: "fi",
        chapters: [
            .init(
                id: "dedication", href: "text/dedication.xhtml", navigationTitle: nil,
                body: #"<p class="dedication">Omistettu J&ouml;rgille.</p>"#
            ),
            .init(
                id: "contents", href: "text/contents.xhtml", navigationTitle: "Sisällysluettelo",
                body: #"<h4 class="fronthead">SIS&Auml;LLYSLUETTELO</h4><p class="toc">Ensimm&auml;inen luku: ALKU</p><p class="toc">Toinen luku: LOPPU</p>"#
            ),
            .init(
                id: "story", href: "text/story.xhtml", navigationTitle: "Ensimmäinen luku: ALKU",
                body: #"<p class="chapnum">Ensimm&auml;inen luku</p><p class="chaptitle">ALKU</p><p>H&auml;n <em onclick="bad()">ty&ouml;skentelee</em> t&auml;&auml;ll&auml;. Toinen virke pysyy samassa kappaleessa.</p><img src="../images/illustration.png" alt="Diagram"/><p>Seuraava kappale alkaa kuvan j&auml;lkeen.</p>"#
            ),
            .init(
                id: "advertisement", href: "text/advertisement.xhtml", navigationTitle: nil,
                body: #"<p class="center">Visit example.com</p>"#
            ),
        ],
        includeImages: true
    )
}

private func syntheticBilingualTranslation() -> Data {
    syntheticEPUB(
        title: "Synthetic Translation",
        language: "en",
        chapters: [
            .init(
                id: "dedication", href: "text/dedication.xhtml", navigationTitle: nil,
                body: #"<p class="dedication">Dedicated to George.</p>"#
            ),
            .init(
                id: "contents", href: "text/contents.xhtml", navigationTitle: "Contents",
                body: #"<h5>CONTENTS</h5><p class="contents">ONE Start</p><p class="contents">TWO Finish</p>"#
            ),
            .init(
                id: "story", href: "text/story.xhtml", navigationTitle: "Chapter One: START",
                body: #"<p class="chapnum">Chapter One</p><p class="chaptitle">START</p><p>She works here. The second sentence remains in the same paragraph.</p><p>The next paragraph begins after the picture.</p>"#
            ),
            .init(
                id: "advertisement", href: "text/advertisement.xhtml", navigationTitle: nil,
                body: #"<p class="center">Visit example.com</p>"#
            ),
        ],
        includeImages: false
    )
}

private func syntheticEPUB(
    title: String,
    language: String,
    chapters: [SyntheticChapter],
    includeImages: Bool
) -> Data {
    let chapterManifest = chapters.map {
        #"<item id="\#($0.id)" href="\#($0.href)" media-type="application/xhtml+xml"/>"#
    }.joined()
    let imageManifest = includeImages
        ? #"<item id="cover" href="images/cover.jpg" media-type="image/jpeg" properties="cover-image"/><item id="illustration" href="images/illustration.png" media-type="image/png"/>"#
        : ""
    let spine = chapters.map { #"<itemref idref="\#($0.id)"/>"# }.joined()
    let package = #"<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="book-id">synthetic</dc:identifier><dc:title>\#(title)</dc:title><dc:language>\#(language)</dc:language><dc:publisher>Tavu Tests</dc:publisher></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\#(imageManifest)\#(chapterManifest)</manifest><spine>\#(spine)</spine></package>"#
    let navigationItems = chapters.compactMap { chapter -> String? in
        guard let title = chapter.navigationTitle else { return nil }
        return #"<li><a href="\#(chapter.href)">\#(title)</a></li>"#
    }.joined()
    let navigation = #"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><ol>\#(navigationItems)</ol></nav></body></html>"#
    let container = #"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#

    var files: [ZipArchiveWriter.File] = [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "META-INF/container.xml", data: Data(container.utf8)),
        .init(name: "OPS/package.opf", data: Data(package.utf8)),
        .init(name: "OPS/nav.xhtml", data: Data(navigation.utf8)),
    ]
    files += chapters.map { chapter in
        let html = #"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>\#(title)</title></head><body>\#(chapter.body)</body></html>"#
        return .init(name: "OPS/\(chapter.href)", data: Data(html.utf8))
    }
    if includeImages {
        files.append(.init(name: "OPS/images/cover.jpg", data: Data([0xff, 0xd8, 0xff, 0xd9])))
        files.append(.init(name: "OPS/images/illustration.png", data: Data("synthetic-image".utf8)))
    }
    return ZipArchiveWriter.makeEPUB(files: files)
}

private func syntheticEPUB2() -> Data {
    let container = #"<?xml version="1.0"?><container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile media-type="application/oebps-package+xml" full-path="OPS/content.opf"/></rootfiles></container>"#
    let package = #"<?xml version="1.0"?><package version="2.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">epub2</dc:identifier><dc:title>EPUB 2 Fixture</dc:title><dc:language>en</dc:language></metadata><manifest><item media-type="application/x-dtbncx+xml" href="toc.ncx" id="ncx"/><item href="chapter.xhtml" id="chapter" media-type="application/xhtml+xml"/></manifest><spine toc="ncx"><itemref linear="yes" idref="chapter"/></spine></package>"#
    let ncx = #"<?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap><navPoint id="one"><navLabel><text>NCX Chapter</text></navLabel><content src="chapter.xhtml#start"/></navPoint></navMap></ncx>"#
    let chapter = #"<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>Fallback</title></head><body><h1 id="start">One</h1><p>This is <strong onclick="bad()">important</strong>.</p><ol><li>First</li><li>Second</li></ol><table><tr><th>Key</th><th>Value</th></tr><tr><td>A</td><td>1</td></tr></table></body></html>"#
    return ZipArchiveWriter.makeEPUB(files: [
        .init(name: "mimetype", data: Data("application/epub+zip".utf8)),
        .init(name: "META-INF/container.xml", data: Data(container.utf8)),
        .init(name: "OPS/content.opf", data: Data(package.utf8)),
        .init(name: "OPS/toc.ncx", data: Data(ncx.utf8)),
        .init(name: "OPS/chapter.xhtml", data: Data(chapter.utf8)),
    ])
}

private func writeTemporaryEPUB(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("tavu-test-\(UUID().uuidString)")
        .appendingPathExtension("epub")
    try data.write(to: url, options: .atomic)
    return url
}

private struct FixturePDFPageProvider: PDFPageProvider {
    let document: RenderedPDFDocument
    func document(from url: URL) throws -> RenderedPDFDocument { document }
}

private struct RejectingOCRProvider: OCRProvider {
    let id = "rejecting"
    func recognize(_ image: CGImage) async throws -> [OCRLine] {
        throw NSError(domain: "TavuTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "OCR should not be called"])
    }
}

private struct ReturningOCRProvider: OCRProvider {
    let id = "returning"
    let lines: [OCRLine]
    func recognize(_ image: CGImage) async throws -> [OCRLine] { lines }
}

private final class SequentialBookParser: NativeBookParsing {
    private var books: [NativeBook]

    init(_ books: [NativeBook]) { self.books = books }

    func parse(url: URL) throws -> NativeBook {
        guard !books.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return books.removeFirst()
    }
}

private struct ConstantBookBuilder: NativeBookBuilding {
    let data: Data
    func build(book: NativeBook) -> Data { data }
}

private struct SlowEmbeddingLoader: SentenceEmbeddingProviderLoading {
    func load() async throws -> any SentenceEmbeddingProvider { SlowEmbeddingProvider() }
}

private struct SlowEmbeddingProvider: SentenceEmbeddingProvider {
    func vectors(for texts: [String], progress: @escaping (Double) -> Void) async throws -> [[Float]] {
        try await Task.sleep(for: .seconds(2))
        return texts.map { _ in [1, 0] }
    }
}

private func testImage() -> CGImage? {
    let context = CGContext(
        data: nil, width: 120, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: 120, height: 160))
    return context?.makeImage()
}

private func framedTestImage() -> CGImage? {
    let context = CGContext(
        data: nil, width: 400, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: 400, height: 600))
    context?.setStrokeColor(gray: 0, alpha: 1)
    context?.setLineWidth(2)
    context?.stroke(CGRect(x: 8, y: 8, width: 384, height: 584))
    context?.stroke(CGRect(x: 16, y: 16, width: 368, height: 568))
    return context?.makeImage()
}

private func mixedContentTestImage() -> CGImage? {
    let width = 800, height = 1000
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context?.setFillColor(gray: 0.18, alpha: 1)
    for row in 0..<8 {
        for column in 0..<6 where (row + column).isMultiple(of: 2) {
            context?.fill(CGRect(x: 80 + column * 42, y: 250 + row * 42, width: 32, height: 32))
        }
    }
    context?.setStrokeColor(gray: 0.05, alpha: 1)
    context?.setLineWidth(8)
    context?.stroke(CGRect(x: 70, y: 240, width: 280, height: 360))
    return context?.makeImage()
}

private func repeatedMarginIconsTestImage() -> CGImage? {
    let width = 800, height = 1000
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for normalizedY in [0.72, 0.58, 0.44, 0.30] as [CGFloat] {
        let rect = CGRect(x: 135, y: normalizedY * CGFloat(height) - 27, width: 54, height: 54)
        context?.setFillColor(red: 0.95, green: 0.82, blue: 0.10, alpha: 1)
        context?.fillEllipse(in: rect)
        context?.setStrokeColor(gray: 0.05, alpha: 1)
        context?.setLineWidth(7)
        context?.strokeEllipse(in: rect)
        context?.move(to: CGPoint(x: rect.midX, y: rect.minY + 10))
        context?.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - 10))
        context?.strokePath()
    }
    return context?.makeImage()
}

private func shadedPanelTestImage() -> CGImage? {
    let width = 800, height = 1000
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context?.setFillColor(gray: 0.84, alpha: 1)
    context?.fill(CGRect(x: 120, y: 430, width: 560, height: 360))
    return context?.makeImage()
}

private func compactShadedPanelTestImage() -> CGImage? {
    let width = 800, height = 1000
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context?.setFillColor(gray: 0.82, alpha: 1)
    context?.fill(CGRect(x: 240, y: 520, width: 320, height: 180))
    return context?.makeImage()
}

@MainActor @Test func workshopProtectsEditionOrderAndRejectsDuplicateInputs() throws {
    let source = try writeTemporaryEPUB(syntheticBilingualSource())
    let translation = try writeTemporaryEPUB(syntheticBilingualTranslation())
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: translation)
    }
    let model = WorkshopModel()
    model.accept(source, at: 0)
    model.accept(source, at: 1)
    #expect(!model.canRun)
    #expect(model.error != nil)
    model.accept(translation, at: 1)
    #expect(model.canRun)
    #expect(model.error == nil)
    model.swapEditions()
    #expect(model.inputs == [translation, source])
    model.running = true
    model.swapEditions()
    #expect(model.inputs == [translation, source])
}

@Test func bindingFinishesTheNearestPairBeforeZooming() {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    let finish = BookCompletion(startedAt: start.addingTimeInterval(1.91), reducedMotion: false)
    func motion(_ seconds: Double, reduced: Bool = false) -> BindingMotion {
        BindingMotion(startedAt: start, date: finish.startedAt.addingTimeInterval(seconds),
                      completion: finish, settled: false, reduceMotion: reduced)
    }
    let initial = motion(0).leaves
    let landed = motion(BookCompletion.gatheringDuration)
    #expect(initial.count == BindingMotion.count)
    #expect(landed.leaves.isEmpty)
    #expect(landed.wind == 0)
    for leaf in initial.prefix(2) {
        #expect(landed.plate(right: leaf.right) == leaf.plate)
    }
    #expect(abs(landed.focus) < 1e-10)
    #expect(motion(finish.presentationDelay).ribbon == 1)
    #expect(motion(0, reduced: true).focus == 1)
    #expect(motion(0, reduced: true).leaves.isEmpty)
    #expect(motion(0, reduced: true).wind == 0)
}

@Test func vortexAlternatesLanguagesAndKeepsTheLandedInk() throws {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func motion(_ seconds: Double) -> BindingMotion {
        BindingMotion(startedAt: start, date: start.addingTimeInterval(seconds),
                      completion: nil, settled: false, reduceMotion: false)
    }
    let spread = PaperSurface()
    for step in 1...24 {
        let t = Double(step) * BindingMotion.interval
        let before = motion(t - 0.0001)
        let after = motion(t + 0.0001)
        let last = try #require(before.leaves.first)
        #expect(last.right == step.isMultiple(of: 2))
        #expect(after.plate(right: last.right) == last.plate)
        #expect(after.plate(right: !last.right) == before.plate(right: !last.right))
        // The last airborne sample is still rotating. Only the exact contact
        // pose should coincide with the ink that replaces it.
        let page = VortexPage(.init(id: last.id, phase: 1, opacity: 1))
        let sign = last.right ? 1.0 : -1.0
        let target = BindingIllustration.focusTransform(0).scaledBy(x: sign, y: 1)
        for (flying, resting) in zip(page.paper.top + page.paper.bottom, spread.top + spread.bottom) {
            let a = flying.applying(page.transform), b = resting.applying(target)
            #expect(hypot(a.x - b.x, a.y - b.y) < 0.001)
        }
    }
}

@Test func vortexStaysInTheCardAndWindsDownToOneSpread() {
    let frame = CGRect(x: -220, y: 0, width: 440, height: 174)
    for id in 0..<12 {
        var bounds = CGRect.null
        var crossings = 0
        var previousX = 0.0
        for tick in 0...180 {
            let page = VortexPage(.init(id: id, phase: Double(tick) / 180, opacity: 1))
            var transform = page.transform
            let box = page.paper.outline.copy(using: &transform)!.boundingBox
            if previousX * box.midX < 0 { crossings += 1 }
            previousX = box.midX
            bounds = bounds.union(box)
        }
        #expect(frame.contains(bounds))
        #expect(crossings >= 3)
        #expect(bounds.minX < -140 && bounds.maxX > 120)
    }
}

@Test func vortexKeepsProjectedLeavesSeparated() {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func check(_ date: Date, completion: BookCompletion? = nil) -> Bool {
        let motion = BindingMotion(startedAt: start, date: date, completion: completion,
                                   settled: false, reduceMotion: false)
        var paths = [CGPath]()
        for leaf in motion.leaves {
            let page = VortexPage(leaf)
            var transform = page.transform
            let path = page.paper.outline.copy(using: &transform)!
            let bounds = path.boundingBox.insetBy(dx: -1, dy: -1)
            for other in paths where bounds.intersects(other.boundingBox) {
                let edge = path.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 2)
                if edge.intersects(other) || path.intersects(other) { return false }
            }
            paths.append(path)
        }
        return true
    }

    // Sample all twelve flutter variations, including stops between landings.
    for tick in 0..<(12 * 60) {
        let date = start.addingTimeInterval(Double(tick) * BindingMotion.interval / 60)
        #expect(check(date))
        if tick.isMultiple(of: 23) {
            let finish = BookCompletion(startedAt: date, reducedMotion: false)
            for frame in 1...Int(ceil(BookCompletion.gatheringDuration * 60)) {
                #expect(check(date.addingTimeInterval(Double(frame) / 60), completion: finish))
            }
        }
    }
}

@Test func vortexLeavesKeepSpinningHorizontallyUntilContact() {
    for id in 0..<12 {
        var previous: SIMD3<Double>?
        var rotation = 0.0
        for tick in 0...120 {
            let leaf = BindingMotion.Leaf(id: id, phase: Double(tick) / 120, opacity: 1)
            let sheet = VortexPage(leaf).paper
            var edge = sheet.foot[0] - sheet.head[0]
            if !leaf.right { edge.x = -edge.x }
            #expect(abs(edge.y) < 1e-9)
            if let previous {
                let step = atan2(previous.x * edge.z - previous.z * edge.x, simd_dot(previous, edge))
                #expect(step > 0)
                if tick == 120 { #expect((0.08...0.16).contains(step)) }
                rotation += step
            }
            if tick == 120 { #expect(abs(edge.x) < 1e-9 && edge.z > 0) }
            previous = edge
        }
        #expect(rotation > 2 * .pi)
    }
}

@Test func vortexSlowsDownThroughoutLandingWithoutStoppingEarly() {
    for id in 0..<12 {
        func angleToContact(frames: Int) -> Double {
            let time = Double(frames) / 60
            let phase = 1 - time / BindingMotion.flightDuration
            let page = VortexPage(.init(id: id, phase: phase, opacity: 1))
            let edge = page.paper.foot[0] - page.paper.head[0]
            return atan2(abs(edge.x), edge.z)
        }
        // Each of the final ten frames should rotate less than its predecessor.
        let angles = (0...10).map { angleToContact(frames: $0) }
        let steps = zip(angles.dropFirst(), angles).map { $0 - $1 }
        #expect(steps[0] > 0 && steps[0] < 0.015)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 < $1 })
        #expect(angleToContact(frames: 0) < 1e-9)
    }
}

@Test func vortexBendsPaperWithoutStretchingItsPrintedSurface() {
    let step = PaperSurface.width / Double(PaperSurface.divisions)
    var maxLengthError = 0.0, maxSkew = 0.0
    var validProjection = true
    for tick in 0...1800 {
        let sheet = VortexPage(.init(id: tick % 12, phase: Double(tick) / 1800, opacity: 1)).paper
        for i in 1...PaperSurface.divisions {
            let edge = sheet.foot[i] - sheet.head[i]
            let across = sheet.head[i] - sheet.head[i - 1]
            maxLengthError = max(maxLengthError, abs(simd_length(edge) - PaperSurface.height),
                                 abs(simd_length(across) - step))
            maxSkew = max(maxSkew, abs(simd_dot(across, edge)))
            validProjection = validProjection && sheet.top[i].x > sheet.top[i - 1].x
                && sheet.bottom[i].x > sheet.bottom[i - 1].x && sheet.top[i].y < sheet.bottom[i].y
        }
    }
    #expect(validProjection)
    #expect(maxLengthError < 1e-9)
    #expect(maxSkew < 1e-9)
}

@Test func parallelColumnsKeepBothLanguagesAndAllPassagesAcrossAlignmentBand() throws {
    func edition(_ language: String, count: Int) throws -> URL {
        let body = (0..<count).map { "<p>Passage \(language)-\($0) ends here.</p>" }.joined()
        return try writeTemporaryEPUB(syntheticEPUB(title: language, language: language, chapters: [
            .init(id: "story", href: "story.xhtml", navigationTitle: "Story", body: body)
        ], includeImages: false))
    }
    let source = try edition("en", count: 141)
    let translation = try edition("fi", count: 155)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: translation)
    }
    let converter = NativeBilingualConverter(options: .init(readingBlocks: .short, translationStyle: .equal,
                                                            fontSize: .large, layout: .table))
    let data = try converter.convertStructurally(sourceURL: source, translationURL: translation)
    try NativeEPUBValidator.validate(data)
    let archive = try ZipArchiveReader(data: data)
    let package = String(decoding: try archive.read("OEBPS/package.opf"), as: UTF8.self)
    #expect(package.contains("<dc:language>en</dc:language><dc:language>fi</dc:language>"))
    let path = try #require(archive.entries.keys.first { $0.hasPrefix("OEBPS/text/chapter-") })
    let html = String(decoding: try archive.read(path), as: UTF8.self)
    #expect(html.contains("parallel-table"))
    #expect(html.contains("xml:lang=\"fi\""))
    for (language, count) in [("en", 141), ("fi", 155)] {
        let segments = html.components(separatedBy: "Passage \(language)-").dropFirst()
        #expect(segments.compactMap { Int($0.prefix(while: { $0.isNumber })) } == Array(0..<count))
    }
}

@Test func repeatedManifestIDsAreRejectedBeforeConversion() throws {
    let url = try writeTemporaryEPUB(syntheticEPUB(title: "Invalid", language: "en", chapters: [
        .init(id: "nav", href: "story.xhtml", navigationTitle: "Story", body: "<p>Example.</p>")
    ], includeImages: false))
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: ZipError.self) { try NativeEPUBParser().parse(url: url) }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["TAVU_TEST_MLX"] == "1"))
func cancelledSaveCanRetryWithoutReplacingEitherEdition() async throws {
    let source = try writeTemporaryEPUB(syntheticBilingualSource())
    let translation = try writeTemporaryEPUB(syntheticBilingualTranslation())
    let destination = source.deletingLastPathComponent().appendingPathComponent("\(UUID()).epub")
    defer {
        for url in [source, translation, destination] { try? FileManager.default.removeItem(at: url) }
    }
    let initialData = try Data(contentsOf: source)
    var choices: [URL?] = [nil, source, destination]
    let model = WorkshopModel { _ in choices.isEmpty ? nil : choices.removeFirst() }
    model.accept(source, at: 0)
    model.accept(translation, at: 1)
    model.run()
    while model.running { try await Task.sleep(for: .milliseconds(50)) }
    try #require(model.canSave)
    model.savePreparedBook()
    #expect(model.error != nil)
    #expect(try Data(contentsOf: source) == initialData)
    #expect(model.canSave)
    let originalOptions = model.options
    defer { try? model.saveOptions(originalOptions) }
    var updated = originalOptions
    updated.fontSize = originalOptions.fontSize == .large ? .regular : .large
    try model.saveOptions(updated)
    #expect(model.canSave)
    model.run()
    model.cancel()
    while model.running { try await Task.sleep(for: .milliseconds(50)) }
    #expect(model.canSave)
    model.savePreparedBook()
    #expect(model.error == nil)
    #expect(model.resultURL == destination)
    #expect(!model.canSave)
    try NativeEPUBValidator.validate(Data(contentsOf: destination))
    model.run()
    model.cancel()
    while model.running { try await Task.sleep(for: .milliseconds(50)) }
    #expect(model.resultURL == destination)
    try model.saveOptions(originalOptions)
    #expect(model.resultURL == destination)
}

@Test func ordinalsNeedHeadingContext() {
    let converter = NativeBilingualConverter()
    #expect(converter.headingOrdinal("Toinen aamu rannalla") == nil)
    #expect(converter.headingOrdinal("One more day.") == nil)
    #expect(converter.headingOrdinal("– Toinen luku –") == 2)
    #expect(converter.headingOrdinal("CHAPTER TWO") == 2)
    #expect(converter.headingOrdinal("Глава вторая") == 2)
}

@Test func parallelExportsCannotBeUsedAsEitherEdition() async throws {
    func edition(_ language: String, _ body: String) throws -> URL {
        try writeTemporaryEPUB(syntheticEPUB(title: language, language: language, chapters: [
            .init(id: "story", href: "story.xhtml", navigationTitle: "Story", body: body)
        ], includeImages: false))
    }
    let source = try edition("fi", "<p>Taas.</p><p>Taas.</p>")
    let translation = try edition("en", #"<div class="pair"><p class="translation">Again.</p><p>Again.</p></div>"#)
    defer {
        for url in [source, translation] { try? FileManager.default.removeItem(at: url) }
    }
    for prefix in ["sovinto", "razvorot"] {
        let legacy = try edition("fi", #"<div class="pair" id="\#(prefix)-pair-6-19"><p>Taas.</p><p class="translation" lang="en">Again.</p></div>"#)
        defer { try? FileManager.default.removeItem(at: legacy) }
        do {
            _ = try await NativeBilingualConverter().convert(sourceURL: legacy, translationURL: translation) { _, _ in }
            Issue.record("Accepted a \(prefix) export as the original")
        } catch BilingualConversionError.parallelInput("original") {}
    }

    for layout in ParallelBookOptions.Layout.allCases {
        var converter = NativeBilingualConverter()
        converter.options.layout = layout
        let data = try converter.convertStructurally(sourceURL: source, translationURL: translation)
        let exported = try writeTemporaryEPUB(data)
        defer { try? FileManager.default.removeItem(at: exported) }
        let archive = try ZipArchiveReader(data: data)
        let path = try #require(archive.entries.keys.first { $0.hasPrefix("OEBPS/text/chapter-") })
        let html = String(decoding: try archive.read(path), as: UTF8.self)
        #expect(html.components(separatedBy: "Again.").count - 1 == 2)
        do {
            _ = try converter.convertStructurally(sourceURL: source, translationURL: exported)
            Issue.record("Accepted a parallel export as the translation")
        } catch BilingualConversionError.parallelInput("translation") {}
    }
}

@Test func previewKeepsWholeParagraphsAndOmitsLaterChapters() throws {
    let paragraph = "<p>" + String(repeating: "garden ", count: 100) + ".</p>"
    func edition(_ language: String, extra: Bool) throws -> URL {
        var chapters = [
            SyntheticChapter(id: "copyright", href: "text/copyright.xhtml", navigationTitle: nil,
                             body: "<p>All rights reserved.</p>"),
            SyntheticChapter(id: "story", href: "text/story.xhtml", navigationTitle: "Story",
                             body: String(repeating: paragraph, count: 30))
        ]
        if extra {
            chapters.append(.init(id: "ending", href: "text/ending.xhtml", navigationTitle: "Ending",
                                  body: #"<p>Excluded ending.</p><img src="../images/illustration.png" alt="End"/>"#))
        }
        return try writeTemporaryEPUB(syntheticEPUB(title: language, language: language,
                                                   chapters: chapters, includeImages: true))
    }
    for extra in [false, true] {
        let source = try edition("en", extra: extra)
        let translation = try edition("fi", extra: extra)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: translation)
        }
        for layout in ParallelBookOptions.Layout.allCases {
            var converter = NativeBilingualConverter()
            converter.options.layout = layout
            let result = try converter.structuralOutput(sourceURL: source, translationURL: translation)
            try NativeEPUBValidator.validate(result.data)
            guard extra else {
                #expect(result.preview == nil)
                continue
            }
            let preview = try #require(result.preview)
            #expect(preview.wordCount == 3_000)
            try NativeEPUBValidator.validate(preview.data)
            let archive = try ZipArchiveReader(data: preview.data)
            #expect(!archive.entries.keys.contains { $0.contains("source-image-2") })
            for path in archive.entries.keys where path.hasSuffix(".xhtml") {
                let html = String(decoding: try archive.read(path), as: UTF8.self)
                #expect(!html.contains("Ending") && !html.contains("Excluded ending"))
            }
        }
    }
}

@Test func shortReadingBlocksPreserveInlineMarkupAcrossRustSlices() throws {
    let sourceBody = ##"<p id="start">One <em id="emphasis">quiet sentence. Another quiet sentence. Third quiet sentence. Fourth quiet sentence. Fifth quiet sentence.</em> <a href="#start">Return here.</a></p>"##
    let targetBody = "<p>First sentence. Second sentence. Third sentence. Fourth sentence. Fifth sentence. Last sentence.</p>"
    func edition(_ language: String, _ body: String) throws -> URL {
        try writeTemporaryEPUB(syntheticEPUB(title: language, language: language, chapters: [
            .init(id: "story", href: "story.xhtml", navigationTitle: "Story", body: body)
        ], includeImages: false))
    }
    let source = try edition("en", sourceBody)
    let target = try edition("fi", targetBody)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: target)
    }
    let converter = NativeBilingualConverter(options: .init(readingBlocks: .short))
    let archive = try ZipArchiveReader(data: converter.convertStructurally(sourceURL: source, translationURL: target))
    let html = String(decoding: try archive.read("OEBPS/text/chapter-1.xhtml"), as: UTF8.self)
    #expect(html.components(separatedBy: "id=\"start\"").count == 2)
    #expect(html.components(separatedBy: "id=\"emphasis\"").count == 2)
    #expect(html.components(separatedBy: "<em").count > 2)
    #expect(html.contains("href=\"#start\""))
    #expect(html.contains("Fourth quiet sentence."))
}

@Test func sentenceWindowsPreserveBoundariesAndOverlap() {
    #expect(sentenceTokenWindows([0, 10, 11, 12, 13, 14, 15, 2], limit: 6, overlap: 2)
        == [[0, 10, 11, 12, 13, 2], [0, 12, 13, 14, 15, 2]])
    #expect(sentenceTokenWindows([0, 10, 2]) == [[0, 10, 2]])
    let tokens = [0] + Array(10..<310) + [2]
    let windows = sentenceTokenWindows(tokens)
    #expect(windows.count == 3)
    #expect(windows.allSatisfy { $0.count <= 128 && $0.first == 0 && $0.last == 2 })
}

@Test func quotedRussianDialogueKeepsSpeechTags() {
    let text = "«Что это? — сказала жена. — Иди сюда». — «Я занят, — ответил он». — «Хорошо!»"
    let parts = quotedDialogueRanges(in: text, within: text.startIndex..<text.endIndex)
        .map { String(text[$0]).trimmingCharacters(in: .whitespacesAndNewlines) }
    #expect(parts == ["«Что это? — сказала жена. — Иди сюда».", "— «Я занят, — ответил он».", "— «Хорошо!»"])
}
