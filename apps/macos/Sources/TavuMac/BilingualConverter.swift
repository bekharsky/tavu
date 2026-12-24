import Accelerate
import Foundation
import NaturalLanguage

struct BilingualConversionOutput: Sendable {
    let data: Data
    let report: BilingualQualityReport
    var preview: BookPreview?
}

struct BilingualQualityReport: Equatable, Sendable {
    enum AlignmentMode: Equatable, Sendable { case semantic, structuralFallback }

    let mode: AlignmentMode
    let sourceCoverage: Double
    let translationCoverage: Double
    let meanSimilarity: Double?
    let lowSimilarityFraction: Double?
    let warnings: [String]

    var userFacingWarning: String? {
        warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }
}

enum BilingualConversionError: LocalizedError {
    case noReadableText
    case parallelInput(String)
    case incompatibleEditions(String)

    var errorDescription: String? {
        switch self {
        case .parallelInput(let role):
            "The \(role) already contains parallel text. Choose a single-language EPUB to avoid duplicating the translation."
        case .noReadableText:
            "One of the books contains no readable text."
        case .incompatibleEditions(let detail):
            "The selected editions do not appear to match. \(detail)"
        }
    }
}

struct NativeBilingualConverter {
    var components: NativeConversionComponents = .production
    var options = ParallelBookOptions()

    private func parseEdition(
        _ url: URL, role: String, progress: (Double, String) -> Void = { _, _ in }
    ) throws -> NativeBook {
        let book = try components.bookParser.parse(url: url, progress: progress)
        guard !book.chapters.contains(where: \.containsParallelPairs) else {
            throw BilingualConversionError.parallelInput(role)
        }
        return book
    }

    func convert(
        sourceURL: URL,
        translationURL: URL,
        progress: @escaping (Double, String) -> Void
    ) async throws -> Data {
        try await convertWithReport(
            sourceURL: sourceURL,
            translationURL: translationURL,
            progress: progress
        ).data
    }

    func convertWithReport(
        sourceURL: URL,
        translationURL: URL,
        limitToFreeWords: Bool = false,
        progress: @escaping (Double, String) -> Void
    ) async throws -> BilingualConversionOutput {
        let parsedSource = try parseEdition(sourceURL, role: "original") { fraction, detail in
            progress(0.02 + fraction * 0.12, "Original · \(detail)")
        }
        let parsedTranslation = try parseEdition(translationURL, role: "translation") { fraction, detail in
            progress(0.14 + fraction * 0.12, "Translation · \(detail)")
        }
        let (source, translation) = limitToFreeWords
            ? BookPreview.limitedEditions(source: parsedSource, translation: parsedTranslation)
            : (parsedSource, parsedTranslation)
        let sourceSegments = try segments(source) { fraction, completed, total in
            progress(0.26 + fraction * 0.04, "Original · paragraph \(completed) of \(total)…")
        }
        let translationSegments = try segments(translation) { fraction, completed, total in
            progress(0.30 + fraction * 0.04, "Translation · paragraph \(completed) of \(total)…")
        }
        guard !sourceSegments.isEmpty, !translationSegments.isEmpty else {
            throw BilingualConversionError.noReadableText
        }
        let compatibilityWarnings = try preflight(source: source, translation: translation, sourceSegments: sourceSegments, translationSegments: translationSegments)

        var sourceVectors: [[Float]]
        var translationVectors: [[Float]]
        var structuralAlignment = false
        var warnings = compatibilityWarnings
        do {
            progress(0.34, "Loading the multilingual model…")
            let embeddings = try await components.embeddingLoader.load()
            progress(0.36, "Reading the original…")
            sourceVectors = try await embeddings.vectors(for: sourceSegments.map(\.text)) { fraction in
                progress(0.36 + fraction * 0.23, "Reading the original…")
            }
            progress(0.59, "Reading the translation…")
            translationVectors = try await embeddings.vectors(for: translationSegments.map(\.text)) { fraction in
                progress(0.59 + fraction * 0.23, "Reading the translation…")
            }
            // Semantic similarity and book structure complement each other.
            // Appending the structural signal prevents locally plausible
            // sentence matches from drifting across chapter or page boundaries.
            sourceVectors = try alignmentVectors(sourceSegments, semantic: sourceVectors)
            translationVectors = try alignmentVectors(translationSegments, semantic: translationVectors)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            progress(0.82, "Multilingual model unavailable. Matching book structure…")
            sourceVectors = try alignmentVectors(sourceSegments)
            translationVectors = try alignmentVectors(translationSegments)
            structuralAlignment = true
            warnings.append("The multilingual model could not be used; alignment was based on book structure only.")
        }

        progress(0.82, "Aligning books…")
        let output = try build(
            source: source,
            translation: translation,
            sourceSegments: sourceSegments,
            translationSegments: translationSegments,
            sourceVectors: sourceVectors,
            translationVectors: translationVectors,
            structuralAlignment: structuralAlignment,
            warnings: warnings,
            generatePreview: false,
            progress: progress
        )
        progress(0.92, "EPUB is ready…")
        return output
    }

    func convertStructurally(sourceURL: URL, translationURL: URL) throws -> Data {
        try structuralOutput(sourceURL: sourceURL, translationURL: translationURL).data
    }

    func structuralOutput(sourceURL: URL, translationURL: URL) throws -> BilingualConversionOutput {
        let source = try parseEdition(sourceURL, role: "original")
        let translation = try parseEdition(translationURL, role: "translation")
        let sourceSegments = try segments(source)
        let translationSegments = try segments(translation)
        guard !sourceSegments.isEmpty, !translationSegments.isEmpty else {
            throw NSError(domain: "Tavu", code: 1, userInfo: [NSLocalizedDescriptionKey: "One of the books contains no readable text."])
        }
        return try build(
            source: source, translation: translation,
            sourceSegments: sourceSegments, translationSegments: translationSegments,
            sourceVectors: try alignmentVectors(sourceSegments), translationVectors: try alignmentVectors(translationSegments),
            structuralAlignment: true,
            warnings: ["The multilingual model was intentionally skipped; alignment was based on book structure only."]
        )
    }

    private func build(
        source: NativeBook,
        translation: NativeBook,
        sourceSegments: [Segment],
        translationSegments: [Segment],
        sourceVectors: [[Float]],
        translationVectors: [[Float]],
        structuralAlignment: Bool,
        warnings initialWarnings: [String],
        generatePreview: Bool = true,
        progress: (Double, String) -> Void = { _, _ in }
    ) throws -> BilingualConversionOutput {
        try Task.checkCancellation()
        let rawBeads = try align(
            source: sourceSegments, target: translationSegments,
            sourceVectors: sourceVectors, targetVectors: translationVectors,
            structural: structuralAlignment,
            progress: { fraction in progress(0.82 + fraction * 0.06, "Aligning books…") }
        )
        let report = try qualityReport(
            beads: rawBeads,
            sourceVectors: sourceVectors,
            translationVectors: translationVectors,
            sourceCount: sourceSegments.count,
            translationCount: translationSegments.count,
            structuralAlignment: structuralAlignment,
            initialWarnings: initialWarnings
        )
        try Task.checkCancellation()
        progress(0.88, "Formatting matched passages…")
        let beads = groupBySourceParagraph(rawBeads, source: sourceSegments, target: translationSegments)
        let cutoff = generatePreview ? try previewCutoff(beads, source: source, segments: sourceSegments) : nil
        var preview: BookPreview?
        var chapters: [NativeBook.Chapter] = source.chapters.map {
            .init(title: $0.title, paragraphs: [], includeInNavigation: $0.includeInNavigation)
        }
        let assetsByID = Dictionary(uniqueKeysWithValues: source.assets.map { ($0.id, $0) })
        var emittedAssets = Array(repeating: Set<String>(), count: chapters.count)
        var paragraphMarkupCache: (key: String, value: ReadingParagraphMarkup)?
        func takeAssets(chapter: Int, through paragraph: Int) -> [String] {
            guard source.chapters.indices.contains(chapter) else { return [] }
            var figures: [String] = []
            for placement in source.chapters[chapter].inlineAssets where placement.beforeParagraph <= paragraph {
                guard !emittedAssets[chapter].contains(placement.assetID), let asset = assetsByID[placement.assetID] else { continue }
                figures.append(
                    #"<figure><img src="../\#(escapeXML(asset.href))" alt="\#(escapeXML(placement.alt))"/></figure>"#
                )
                emittedAssets[chapter].insert(placement.assetID)
            }
            return figures
        }
        func emitAssets(chapter: Int, through paragraph: Int) {
            chapters[chapter].paragraphs.append(contentsOf: takeAssets(chapter: chapter, through: paragraph))
        }
        func book(_ chapters: [NativeBook.Chapter]) -> NativeBook {
            NativeBook(title: source.title, author: source.author, language: source.language,
                       chapters: chapters, coverAsset: source.coverAsset, publisher: source.publisher,
                       assets: source.assets, additionalStylesheet: options.stylesheet,
                       translationLanguage: translation.language)
        }
        var lastSourceChapter: Int?
        for (beadIndex, bead) in beads.enumerated() {
            if beadIndex.isMultiple(of: 32) {
                try Task.checkCancellation()
                progress(0.88 + Double(beadIndex) / Double(max(1, beads.count)) * 0.03, "Formatting passage \(beadIndex + 1) of \(beads.count)…")
            }
            if let cutoff, beadIndex == cutoff.index {
                // Capture only complete pairs, before emitting any assets for the next one.
                var excerpt = chapters
                if cutoff.words == 0, let first = bead.source.first {
                    // A single oversized paragraph may exceed the entire free allowance.
                    let chapter = sourceSegments[first].chapter
                    let original = bead.source.map { sourceSegments[$0].text }.joined(separator: " ")
                    let translated = bead.target.map { translationSegments[$0].text }.joined(separator: " ")
                    let snippet = BookPreview.excerpt(original, language: source.language)
                    let translationSnippet = BookPreview.excerpt(translated, language: translation.language)
                    excerpt[chapter].paragraphs.append(
                        #"<div class="pair" id="tavu-pair-preview"><p>\#(escapeXML(snippet))</p><p class="translation" lang="\#(escapeXML(translation.language))">\#(escapeXML(translationSnippet))</p></div>"#
                    )
                }
                let sample = BookPreview.makeBook(from: book([]), chapters: excerpt,
                                                  assets: Set(emittedAssets.flatMap { $0 }))
                preview = BookPreview(data: try components.bookBuilder.build(book: sample),
                                      wordCount: cutoff.words == 0 ? BookPreview.wordLimit : cutoff.words)
            }
            let sourceItems = bead.source.map { sourceSegments[$0] }
            let targetItems = bead.target.map { translationSegments[$0] }
            let chapter = sourceItems.first?.chapter ?? lastSourceChapter ?? 0
            if let sourceChapter = sourceItems.first?.chapter { lastSourceChapter = sourceChapter }
            if let paragraph = sourceItems.first?.paragraph { emitAssets(chapter: chapter, through: paragraph) }
            let original = sourceItems.map(\.text).joined(separator: " ")
            let translated = targetItems.map(\.text).joined(separator: " ")
            // Stable source anchors also give future dictionary annotations a
            // place to link to without changing the alignment model.
            let pairID = "tavu-pair-\(chapter + 1)-\(bead.source.first.map { String($0) } ?? "gap-\(beadIndex)")"
            var originalHTML = ""
            if !original.isEmpty {
                var groups: [[Segment]] = []
                for item in sourceItems {
                    if let last = groups.last?.last, last.chapter == item.chapter, last.paragraph == item.paragraph {
                        groups[groups.count - 1].append(item)
                    } else {
                        groups.append([item])
                    }
                }
                let sourceMarkup: String?
                if groups.count > 1 {
                    var blocks: [String] = []
                    for (index, group) in groups.enumerated() {
                        if index > 0, let first = group.first {
                            blocks += takeAssets(chapter: first.chapter, through: first.paragraph)
                        }
                        let text = group.map(\.text).joined(separator: " ")
                        blocks.append(originalMarkup(for: group, in: source, cache: &paragraphMarkupCache)
                            ?? "<p>\(escapeXML(text))</p>")
                    }
                    sourceMarkup = blocks.joined()
                } else {
                    sourceMarkup = originalMarkup(for: sourceItems, in: source, cache: &paragraphMarkupCache)
                }
                if let sourceMarkup {
                    originalHTML = sourceMarkup
                } else {
                    let kind = sourceItems.allSatisfy({ $0.kind == sourceItems.first?.kind })
                        ? (sourceItems.first?.kind ?? .body)
                        : .body
                    switch kind {
                    case .heading:
                        originalHTML = "<h2>\(escapeXML(original))</h2>"
                    case .tableOfContentsEntry:
                        originalHTML = #"<p class="toc-entry">\#(escapeXML(original))</p>"#
                    case .dedication:
                        originalHTML = #"<p class="dedication">\#(escapeXML(original))</p>"#
                    case .centered:
                        originalHTML = #"<p class="centered">\#(escapeXML(original))</p>"#
                    case .frontMatter:
                        originalHTML = #"<p class="front-matter">\#(escapeXML(original))</p>"#
                    case .body:
                        originalHTML = "<p>\(escapeXML(original))</p>"
                    }
                }
            }
            let translationHTML: String
            if translated.isEmpty {
                translationHTML = ""
            } else if options.translationStyle == .equal {
                // Use the original block's typography for both languages.
                let content = Self.originalStyle(originalHTML, text: translated) ?? "<p>\(escapeXML(translated))</p>"
                translationHTML = #"<div class="translation" lang="\#(escapeXML(translation.language))" xml:lang="\#(escapeXML(translation.language))">\#(content)</div>"#
            } else {
                translationHTML = #"<p class="translation" lang="\#(escapeXML(translation.language))" xml:lang="\#(escapeXML(translation.language))">\#(escapeXML(translated))</p>"#
            }
            let html: String
            switch options.layout {
            case .sequential:
                html = #"<div class="pair" id="\#(pairID)">\#(originalHTML)\#(translationHTML)</div>"#
            case .table:
                // Each matched block is its own row, so illustrations can stay
                // between blocks and readers can paginate at pair boundaries.
                html = #"<table class="pair parallel-table" id="\#(pairID)"><tbody><tr><td class="original" lang="\#(escapeXML(source.language))" xml:lang="\#(escapeXML(source.language))">\#(originalHTML)</td><td lang="\#(escapeXML(translation.language))" xml:lang="\#(escapeXML(translation.language))">\#(translationHTML)</td></tr></tbody></table>"#
            }
            chapters[chapter].paragraphs.append(html)
        }
        for chapter in chapters.indices { emitAssets(chapter: chapter, through: .max) }
        chapters = chapters.filter { !$0.paragraphs.isEmpty }
        // Bilingual chapters already contain the source book's own semantic
        // headings. Marking the assembled HTML as complete prevents the generic
        // EPUB builder from inventing a visible title for unnamed spine items.
        for index in chapters.indices {
            chapters[index].bodyHTML = chapters[index].paragraphs.joined()
            chapters[index].paragraphs = []
        }
        progress(0.91, "Packaging EPUB…")
        let data = try components.bookBuilder.build(book: book(chapters))
        return .init(data: data, report: report, preview: preview)
    }

    // Only the original consumes the allowance. In short-block mode one paragraph
    // can span several pairs, so remember its start before counting its sentences.
    private func previewCutoff(_ pairs: [Bead], source: NativeBook, segments: [Segment]) throws
        -> (index: Int, words: Int)? {
        var budget = BookPreview.Budget(language: source.language)
        var boundary = (index: 0, words: 0)
        var previous: Segment?
        for (index, pair) in pairs.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            guard let first = pair.source.first.map({ segments[$0] }) else { continue }
            if previous?.chapter != first.chapter || previous?.paragraph != first.paragraph {
                boundary = (index, budget.words)
            }
            let wordsBeforePair = budget.words
            for id in pair.source {
                let item = segments[id]
                previous = item
                guard !source.chapters[item.chapter].isFrontMatter,
                      item.kind != .tableOfContentsEntry, item.kind != .dedication else { continue }
                budget.add(item.text)
                if budget.words > BookPreview.wordLimit {
                    return boundary.words == 0 ? (index, wordsBeforePair) : boundary
                }
            }
        }
        return nil
    }

    private struct Segment {
        let chapter: Int
        let paragraph: Int
        let text: String
        let kind: NativeBook.Chapter.ParagraphKind
        let isHeading: Bool
        let headingOrdinal: Int?
        let textRange: Range<Int>
        let allowsShortBlocks: Bool
    }
    private struct Bead { var source: [Int]; var target: [Int] }

    private func preflight(
        source: NativeBook,
        translation: NativeBook,
        sourceSegments: [Segment],
        translationSegments: [Segment]
    ) throws -> [String] {
        let sourceCharacters = sourceSegments.reduce(0) { $0 + $1.text.count }
        let translationCharacters = translationSegments.reduce(0) { $0 + $1.text.count }
        let characterRatio = sizeRatio(sourceCharacters, translationCharacters)
        let segmentRatio = sizeRatio(sourceSegments.count, translationSegments.count)
        guard characterRatio <= 8, segmentRatio <= 8 else {
            throw BilingualConversionError.incompatibleEditions(
                "Their readable text differs by more than eight times."
            )
        }

        var warnings: [String] = []
        if characterRatio > 2.75 || segmentRatio > 2.75 {
            warnings.append("The editions differ substantially in length; some passages may remain unmatched.")
        }
        let sourceChapterCount = source.chapters.filter { !$0.paragraphs.isEmpty }.count
        let translationChapterCount = translation.chapters.filter { !$0.paragraphs.isEmpty }.count
        if min(sourceChapterCount, translationChapterCount) >= 3,
           sizeRatio(sourceChapterCount, translationChapterCount) > 2.5 {
            warnings.append("The editions have substantially different chapter structures.")
        }

        let sourceOrdinals = Set(sourceSegments.compactMap(\.headingOrdinal))
        let translationOrdinals = Set(translationSegments.compactMap(\.headingOrdinal))
        if sourceOrdinals.count >= 2, translationOrdinals.count >= 2,
           sourceOrdinals.isDisjoint(with: translationOrdinals) {
            warnings.append("The detected chapter numbering does not agree between the editions.")
        }
        return warnings
    }

    private func sizeRatio(_ lhs: Int, _ rhs: Int) -> Double {
        Double(max(lhs, rhs)) / Double(max(1, min(lhs, rhs)))
    }

    private func qualityReport(
        beads: [Bead], sourceVectors: [[Float]], translationVectors: [[Float]],
        sourceCount: Int, translationCount: Int, structuralAlignment: Bool, initialWarnings: [String]
    ) throws -> BilingualQualityReport {
        struct Report: Decodable {
            let sourceCoverage: Double
            let targetCoverage: Double
            let meanSimilarity: Double?
            let lowSimilarityFraction: Double?
            let warnings: [String]
        }
        guard sourceVectors.count == sourceCount, translationVectors.count == translationCount,
              let dimension = sourceVectors.first?.count, dimension > 0 else {
            throw BilingualConversionError.incompatibleEditions("Invalid quality input.")
        }
        let json = try JSONEncoder().encode(beads.map { RustAlignedPair(source: $0.source, target: $0.target) })
        let left = sourceVectors.flatMap { $0 }
        let right = translationVectors.flatMap { $0 }
        var length = 0
        let data: Data? = json.withUnsafeBytes { bytes in
            left.withUnsafeBufferPointer { a in
                right.withUnsafeBufferPointer { b in
                    guard let result = tavuQualityReport(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                        a.baseAddress, a.count, b.baseAddress, b.count, dimension, structuralAlignment ? 1 : 0, &length)
                    else { return nil }
                    defer { tavuCoreFreeAlignment(result, length) }
                    return Data(bytes: result, count: length)
                }
            }
        }
        guard let data else { throw BilingualConversionError.incompatibleEditions("Unable to assess alignment.") }
        let report = try JSONDecoder().decode(Report.self, from: data)
        var warnings = initialWarnings
        for warning in report.warnings where !warnings.contains(warning) { warnings.append(warning) }
        return .init(mode: structuralAlignment ? .structuralFallback : .semantic,
                     sourceCoverage: report.sourceCoverage, translationCoverage: report.targetCoverage,
                     meanSimilarity: report.meanSimilarity, lowSimilarityFraction: report.lowSimilarityFraction,
                     warnings: warnings)
    }

    private func groupBySourceParagraph(_ beads: [Bead], source: [Segment], target: [Segment]) -> [Bead] {
        var output: [Bead] = []
        for bead in beads {
            guard !bead.source.isEmpty else {
                if let previous = output.last, let a = previous.source.last,
                   let t = previous.target.last, let b = bead.target.first,
                   source[a].kind == .body, !source[a].isHeading,
                   target[b].kind == .body, target[t].kind == .body,
                   target[t].chapter == target[b].chapter,
                   target[t].paragraph == target[b].paragraph {
                    output[output.count - 1].target.append(contentsOf: bead.target)
                    continue
                }
                // An unmatched translation block (such as a contents list)
                // has no source paragraph. Keep it separate from its neighbors.
                if let previous = output.last, previous.source.isEmpty,
                   let a = previous.target.last, let b = bead.target.first,
                   target[a].chapter == target[b].chapter,
                   target[a].paragraph == target[b].paragraph {
                    output[output.count - 1].target.append(contentsOf: bead.target)
                } else {
                    output.append(bead)
                }
                continue
            }

            let first = source[bead.source[0]]
            let sameParagraphAsPrevious = output.last?.source.last.map {
                let previous = source[$0]
                return previous.chapter == first.chapter && previous.paragraph == first.paragraph
            } ?? false
            let withinReadingLength = options.readingBlocks == .paragraphs
                || !first.allowsShortBlocks
                || (output.last?.source.count ?? 0) + bead.source.count <= 3
            if sameParagraphAsPrevious && withinReadingLength {
                output[output.count - 1].source.append(contentsOf: bead.source)
                output[output.count - 1].target.append(contentsOf: bead.target)
            } else {
                output.append(bead)
            }
        }
        return output
    }

    private func canSplitProse(_ markup: String?) -> Bool {
        guard let markup else { return true }
        guard capture(markup, #"^<([a-z0-9]+)\b"#) == "p",
              !markup.contains("<ruby"), !markup.contains("<table") else { return false }
        let classes = (capture(markup, #"\bclass="([^"]+)""#) ?? "").lowercased().split(separator: " ")
        return Set(classes).isDisjoint(with: ["verse", "poem", "stanza", "source-list-item", "empty-line"])
    }

    private func originalMarkup(
        for items: [Segment], in book: NativeBook,
        cache: inout (key: String, value: ReadingParagraphMarkup)?
    ) -> String? {
        guard let first = items.first else { return nil }
        if items.contains(where: { $0.chapter != first.chapter || $0.paragraph != first.paragraph }) {
            var groups: [[Segment]] = []
            for item in items {
                if let last = groups.last?.last, last.chapter == item.chapter, last.paragraph == item.paragraph {
                    groups[groups.count - 1].append(item)
                } else {
                    groups.append([item])
                }
            }
            var blocks: [String] = []
            for group in groups {
                guard let block = originalMarkup(for: group, in: book, cache: &cache) else { return nil }
                blocks.append(block)
            }
            return blocks.joined()
        }
        guard
              book.chapters.indices.contains(first.chapter) else { return nil }
        let chapter = book.chapters[first.chapter]
        guard chapter.paragraphMarkup.indices.contains(first.paragraph),
              let markup = chapter.paragraphMarkup[first.paragraph] else { return nil }
        let text = chapter.paragraphs[first.paragraph]
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let range = first.textRange.lowerBound..<(items.last?.textRange.upperBound ?? text.count)
        if range == 0..<text.count { return markup }

        let key = "\(first.chapter):\(first.paragraph)"
        if cache?.key != key {
            guard let parsed = ReadingParagraphMarkup(markup, expectedText: text) else { return nil }
            cache = (key, parsed)
        }
        return cache?.value.render(range)
    }

    private static func originalStyle(_ markup: String, text: String) -> String? {
        let html = Data(markup.utf8), translated = Data(text.utf8)
        var length = 0
        return html.withUnsafeBytes { a in
            translated.withUnsafeBytes { b in
                guard let bytes = tavuMarkupWithText(a.bindMemory(to: UInt8.self).baseAddress, a.count,
                                                     b.bindMemory(to: UInt8.self).baseAddress, b.count, &length) else { return nil }
                defer { tavuCoreFreeAlignment(bytes, length) }
                return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
            }
        }
    }

    /// The Rust index uses grapheme offsets, matching Swift's Character ranges.
    private final class ReadingParagraphMarkup {
        private let handle: UnsafeMutableRawPointer

        init?(_ markup: String, expectedText: String) {
            let html = Data(markup.utf8)
            let expected = Data(expectedText.utf8)
            let result = html.withUnsafeBytes { a in
                expected.withUnsafeBytes { b in
                    tavuMarkupNew(a.bindMemory(to: UInt8.self).baseAddress, a.count,
                                  b.bindMemory(to: UInt8.self).baseAddress, b.count)
                }
            }
            guard let result else { return nil }
            handle = result
        }

        deinit { tavuMarkupFree(handle) }

        func render(_ range: Range<Int>) -> String? {
            var length = 0
            guard let bytes = tavuMarkupRender(handle, range.lowerBound, range.upperBound, &length) else { return nil }
            defer { tavuCoreFreeAlignment(bytes, length) }
            return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
        }
    }

    private func segments(
        _ book: NativeBook,
        progress: (Double, Int, Int) -> Void = { _, _, _ in }
    ) throws -> [Segment] {
        let total = book.chapters.reduce(0) { $0 + $1.paragraphs.count }
        var completed = 0
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(NLLanguage(rawValue: book.language))
        let result = try book.chapters.enumerated().flatMap { chapter, item in
            try item.paragraphs.enumerated().flatMap { paragraphIndex, paragraph -> [Segment] in
                if completed.isMultiple(of: 32) {
                    try Task.checkCancellation()
                    progress(Double(completed) / Double(max(1, total)), completed, total)
                }
                completed += 1
                // EPUB source often contains hard line wraps inside a paragraph.
                // NLTokenizer treats those as boundaries, so normalize them before
                // sentence segmentation or translations drift by physical lines.
                let cleaned = paragraph.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { return [] }
                let kind = item.paragraphKinds.indices.contains(paragraphIndex)
                    ? item.paragraphKinds[paragraphIndex]
                    : .body
                let ordinal = headingOrdinal(cleaned, explicitHeading: kind == .heading)
                let heading = kind == .heading || (kind == .body && (ordinal != nil || isProbableHeading(cleaned)))
                let markup = item.paragraphMarkup.indices.contains(paragraphIndex) ? item.paragraphMarkup[paragraphIndex] : nil
                let allowsShortBlocks = kind == .body && !heading && canSplitProse(markup)
                func segment(_ text: String, range: Range<String.Index>, heading: Bool = false, ordinal: Int? = nil) -> Segment {
                    .init(
                        chapter: chapter, paragraph: paragraphIndex, text: text, kind: kind,
                        isHeading: heading, headingOrdinal: ordinal,
                        textRange: cleaned.distance(from: cleaned.startIndex, to: range.lowerBound)..<cleaned.distance(from: cleaned.startIndex, to: range.upperBound),
                        allowsShortBlocks: allowsShortBlocks
                    )
                }
                // One edition may put quoted speech in its own paragraph while
                // the other keeps it after a colon in the narrator's paragraph.
                let dialogue = allowsShortBlocks && cleaned.contains(": ")
                    ? cleaned.range(of: #": (?=[‘“”«"—–])"#, options: .regularExpression)
                    : nil
                if heading && ordinal != nil {
                    return [segment(cleaned, range: cleaned.startIndex..<cleaned.endIndex, heading: true, ordinal: ordinal)]
                }
                if dialogue == nil, !cleaned.contains("»"), cleaned.count < 120,
                   cleaned.filter({ ".!?…".contains($0) }).count <= 1 {
                    return [segment(cleaned, range: cleaned.startIndex..<cleaned.endIndex, heading: heading, ordinal: ordinal)]
                }
                tokenizer.string = cleaned
                var parts: [Segment] = []
                tokenizer.enumerateTokens(in: cleaned.startIndex..<cleaned.endIndex) { token, _ in
                    func append(_ slice: Range<String.Index>) {
                        let ranges = book.language.lowercased().hasPrefix("ru")
                            ? quotedDialogueRanges(in: cleaned, within: slice) : [slice]
                        for range in ranges {
                            let text = String(cleaned[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !text.isEmpty, let trimmed = cleaned.range(of: text, range: range) {
                                parts.append(segment(text, range: trimmed))
                            }
                        }
                    }
                    if let split = dialogue?.upperBound, token.contains(split), split > token.lowerBound {
                        append(token.lowerBound..<split)
                        append(split..<token.upperBound)
                    } else {
                        append(token)
                    }
                    return true
                }
                return parts.isEmpty ? [segment(cleaned, range: cleaned.startIndex..<cleaned.endIndex, heading: heading, ordinal: ordinal)] : parts
            }
        }
        try Task.checkCancellation()
        progress(1, total, total)
        return result
    }

    private func isProbableHeading(_ text: String) -> Bool {
        guard text.count <= 80, text.split(separator: " ").count <= 10 else { return false }
        let letters = text.filter(\.isLetter)
        guard !letters.isEmpty else { return false }
        let uppercase = letters.filter(\.isUppercase).count
        return Double(uppercase) / Double(letters.count) >= 0.72
    }

    func headingOrdinal(_ text: String, explicitHeading: Bool = false) -> Int? {
        guard text.count <= 60 else { return nil }
        let bytes = Data(text.utf8)
        let value = bytes.withUnsafeBytes {
            tavuHeadingOrdinal($0.bindMemory(to: UInt8.self).baseAddress, $0.count, explicitHeading ? 1 : 0)
        }
        return value > 0 ? Int(value) : nil
    }

    private func align(
        source: [Segment], target: [Segment], sourceVectors: [[Float]], targetVectors: [[Float]],
        structural: Bool, progress: (Double) -> Void
    ) throws -> [Bead] {
        try Task.checkCancellation()
        guard let dimension = sourceVectors.first?.count, dimension > 0,
              sourceVectors.count == source.count, targetVectors.count == target.count,
              sourceVectors.allSatisfy({ $0.count == dimension }),
              targetVectors.allSatisfy({ $0.count == dimension }) else {
            throw BilingualConversionError.incompatibleEditions("Invalid sentence embeddings.")
        }
        func metadata(_ segment: Segment) -> RustAlignmentSegment {
            let kind: UInt8
            switch segment.kind {
            case .body: kind = segment.isHeading ? 1 : 0
            case .heading: kind = 1
            case .tableOfContentsEntry: kind = 2
            case .dedication: kind = 3
            case .centered: kind = 4
            case .frontMatter: kind = 5
            }
            return .init(chapter: segment.chapter, paragraph: segment.paragraph, kind: kind, ordinal: segment.headingOrdinal, heading: kind == 1 ? segment.text : nil)
        }
        let request = RustAlignmentRequest(source: source.map(metadata), target: target.map(metadata),
                                           structural: structural)
        let json = try JSONEncoder().encode(request)
        let left = sourceVectors.flatMap { $0 }
        let right = targetVectors.flatMap { $0 }
        let data = withoutActuallyEscaping(progress) { callback -> Data? in
            let state = RustAlignmentProgress(callback)
            let context = Unmanaged.passUnretained(state).toOpaque()
            var length = 0
            return withExtendedLifetime(state) {
                json.withUnsafeBytes { bytes in
                    left.withUnsafeBufferPointer { a in
                        right.withUnsafeBufferPointer { b in
                            guard let result = tavuCoreAlign(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                                             a.baseAddress, a.count, b.baseAddress, b.count, dimension,
                                                             rustAlignmentProgress, context, &length) else { return nil }
                            defer { tavuCoreFreeAlignment(result, length) }
                            return Data(bytes: result, count: length)
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard let data else { throw BilingualConversionError.incompatibleEditions("Unable to align all passages.") }
        let pairs = try JSONDecoder().decode([RustAlignedPair].self, from: data)
        progress(1)
        return pairs.map { Bead(source: $0.source, target: $0.target) }
    }

    private func alignmentVectors(_ segments: [Segment], semantic: [[Float]]? = nil) throws -> [[Float]] {
        struct Passage: Encodable {
            let text: String
            let chapter: Int
            let heading: Bool
            let ordinal: Int?
        }
        let dim = semantic?.first?.count ?? 0
        if let semantic {
            guard dim > 0, dim <= 2048, semantic.count == segments.count,
                  semantic.allSatisfy({ $0.count == dim }) else {
                throw BilingualConversionError.incompatibleEditions("Invalid sentence embeddings.")
            }
        }
        let json = try JSONEncoder().encode(segments.map {
            Passage(text: $0.text, chapter: $0.chapter, heading: $0.isHeading, ordinal: $0.headingOrdinal)
        })
        let input = semantic?.flatMap { $0 } ?? []
        let width = dim + 96
        var output = [Float](repeating: 0, count: segments.count * width)
        let success = json.withUnsafeBytes { bytes in
            input.withUnsafeBufferPointer { source in
                output.withUnsafeMutableBufferPointer { target in
                    tavuFeatures(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                 source.baseAddress, source.count, dim, target.baseAddress, target.count)
                }
            }
        }
        guard success else { throw BilingualConversionError.incompatibleEditions("Unable to prepare passage features.") }
        return stride(from: 0, to: output.count, by: width).map { Array(output[$0..<($0 + width)]) }
    }


}

@_silgen_name("tavu_features")
private func tavuFeatures(_ json: UnsafePointer<UInt8>?, _ length: Int,
                          _ semantic: UnsafePointer<Float>?, _ count: Int, _ dimension: Int,
                          _ output: UnsafeMutablePointer<Float>?, _ outputCount: Int) -> Bool

private struct RustAlignmentSegment: Encodable {
    let chapter: Int
    let paragraph: Int
    let kind: UInt8
    let ordinal: Int?
    let heading: String?
}

private struct RustAlignmentRequest: Encodable {
    let source: [RustAlignmentSegment]
    let target: [RustAlignmentSegment]
    let structural: Bool
}

private struct RustAlignedPair: Codable {
    let source: [Int]
    let target: [Int]
}

private final class RustAlignmentProgress {
    let update: (Double) -> Void
    init(_ update: @escaping (Double) -> Void) { self.update = update }
}

private let rustAlignmentProgress: @convention(c) (UnsafeMutableRawPointer?, Double) -> UInt8 = { context, fraction in
    guard !Task.isCancelled, let context else { return 0 }
    Unmanaged<RustAlignmentProgress>.fromOpaque(context).takeUnretainedValue().update(fraction)
    return 1
}

@_silgen_name("tavu_core_align_json")
private func tavuCoreAlign(_ json: UnsafePointer<UInt8>?, _ jsonLength: Int,
                           _ source: UnsafePointer<Float>?, _ sourceLength: Int,
                           _ target: UnsafePointer<Float>?, _ targetLength: Int, _ dimension: Int,
                           _ progress: @convention(c) (UnsafeMutableRawPointer?, Double) -> UInt8,
                           _ context: UnsafeMutableRawPointer?, _ outputLength: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("tavu_heading_ordinal")
private func tavuHeadingOrdinal(_ text: UnsafePointer<UInt8>?, _ length: Int, _ explicit: UInt8) -> Int32
@_silgen_name("tavu_quality_report")
private func tavuQualityReport(_ json: UnsafePointer<UInt8>?, _ jsonLength: Int,
    _ source: UnsafePointer<Float>?, _ sourceLength: Int,
    _ target: UnsafePointer<Float>?, _ targetLength: Int, _ dimension: Int,
    _ structural: UInt8, _ outputLength: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("tavu_core_free")
private func tavuCoreFreeAlignment(_ pointer: UnsafeMutablePointer<UInt8>, _ length: Int)

@_silgen_name("tavu_markup_new")
private func tavuMarkupNew(_ html: UnsafePointer<UInt8>?, _ htmlLength: Int,
                           _ expected: UnsafePointer<UInt8>?, _ expectedLength: Int) -> UnsafeMutableRawPointer?
@_silgen_name("tavu_markup_with_text")
private func tavuMarkupWithText(_ html: UnsafePointer<UInt8>?, _ htmlLength: Int,
                                _ text: UnsafePointer<UInt8>?, _ textLength: Int,
                                _ length: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("tavu_markup_render")
private func tavuMarkupRender(_ handle: UnsafeMutableRawPointer, _ start: Int, _ end: Int,
                              _ length: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("tavu_markup_free")
private func tavuMarkupFree(_ handle: UnsafeMutableRawPointer)

// Keep speech tags with their dialogue and split only at a completed quotation.
func quotedDialogueRanges(in text: String, within range: Range<String.Index>) -> [Range<String.Index>] {
    var start = range.lowerBound
    var result: [Range<String.Index>] = []
    let terminal: Set<Character> = [".", "!", "?", "…"]
    for index in text[range].indices where text[index] == "—" || text[index] == "–" {
        let after = text[text.index(after: index)..<range.upperBound].drop(while: { $0.isWhitespace })
        guard after.first == "«" else { continue }
        let before = text[start..<index].reversed().drop(while: { $0.isWhitespace })
        var ending = before.makeIterator()
        guard let last = ending.next() else { continue }
        let finished = (last == "»" && ending.next().map { terminal.contains($0) } == true)
            || (terminal.contains(last) && ending.next() == "»")
        if finished {
            result.append(start..<index)
            start = index
        }
    }
    result.append(start..<range.upperBound)
    return result
}
