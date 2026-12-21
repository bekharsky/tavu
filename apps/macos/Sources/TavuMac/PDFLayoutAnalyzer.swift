import CoreGraphics
import Foundation

struct PDFLayoutAnalyzer {
    var illustrationDetector = PDFIllustrationDetector()

    func analyze(_ pages: [RecognizedPDFPage]) -> [AnalyzedPDFPage] {
        let repeatedMarginTokens = repeatedMarginTokens(in: pages)
        let tableDetector = PDFStructuredTableDetector()
        var assetSequence = 0
        return pages.map { recognized in
            // Restore list numbers before any layout grouping. On old scans
            // Vision commonly reads 60/61 as `6o`/`6i`; if those observations
            // stop looking structural, they get swallowed by the preceding
            // paragraph and can move to the wrong side of a two-column page.
            let repairedLines = recognized.lines.map(repairStructuralHeading)
            let recurringHeaderLines = repairedLines.filter { line in
                isInVerticalMargin(line)
                    && isRepeatedMarginLine(line.text, repeatedTokens: repeatedMarginTokens)
            }
            let filteredLines = repairedLines
                .filter { $0.confidence >= 0.15 && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .filter { line in
                    guard isInVerticalMargin(line) else { return true }
                    let repeats = isRepeatedMarginLine(line.text, repeatedTokens: repeatedMarginTokens)
                    let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let residueBesideRepeatedHeader = trimmed.count <= 32
                        && trimmed.split(whereSeparator: \.isWhitespace).count <= 2
                        && recurringHeaderLines.contains { header in
                            abs(header.box.midY - line.box.midY) <= max(0.025, max(header.box.height, line.box.height))
                        }
                    return !repeats && !residueBesideRepeatedHeader
                }
                .filter { !isPageNumber($0) }
            let shadedRegions = PDFShadedRegionDetector().detect(
                in: recognized.page.image, lines: filteredLines
            )
            let tables = tableDetector.detect(in: filteredLines)
            let proseLines = filteredLines.filter { line in !tables.contains { $0.box.contains(CGPoint(x: line.box.midX, y: line.box.midY)) } }
            let detectedIllustrations = illustrationDetector.detect(
                in: recognized.page.image,
                excluding: filteredLines,
                contentArea: contentArea(for: filteredLines),
                excludingRegions: shadedRegions
            )
            // Many digitised technical books alternate a full engraved plate with
            // a prose page. A plate is one meaningful illustration, not a group
            // of cropped cells: retain the complete original page so no drawing,
            // label, or neighbouring mechanism is lost.
            let hasPlateSizedGraphic = detectedIllustrations.contains { illustration in
                illustration.box.area >= 0.24
                    && illustration.box.width >= 0.46
                    && illustration.box.height >= 0.42
            }
            let isPlate = isIllustrationPlate(filteredLines) && hasPlateSizedGraphic
            let illustrations = isPlate
                ? (illustrationDetector.fullPagePlate(in: recognized.page.image).map { [$0] } ?? [])
                : detectedIllustrations
            // A damaged text layer may be unusable as text while still carrying
            // trustworthy line geometry. In particular, several OCR fragments
            // on alternating sides of a one-column page can resemble columns.
            // Reuse the native full-width lines as a veto so those fragments
            // remain in top-to-bottom order.
            let columns = verifiedColumnLayout(
                for: proseLines,
                nativeLines: recognized.page.textLines
            )
            if ProcessInfo.processInfo.environment["TAVU_PDF_DIAGNOSTICS"] == "1",
               Int(ProcessInfo.processInfo.environment["TAVU_PDF_DIAGNOSTIC_PAGE"] ?? "") == recognized.page.physicalPage {
                let splitDescription = columns.map { String(format: "%.3f", $0.split) } ?? "none"
                print("PDFLAYOUT page=\(recognized.page.physicalPage) columnSplit=\(splitDescription)")
                for line in readingSequence(proseLines, columns: columns) {
                    let x = String(format: "%.3f", line.box.minX)
                    let y = String(format: "%.3f", line.box.midY)
                    let width = String(format: "%.3f", line.box.width)
                    print("PDFLINE x=\(x) y=\(y) w=\(width) text=\(line.text.debugDescription)")
                }
                for illustration in illustrations {
                    print("PDFMEDIA role=\(illustration.role) box=\(illustration.box)")
                }
                for region in shadedRegions { print("PDFSHADED box=\(region)") }
            }
            // Broader digit/glyph substitutions are safe only after layout has
            // established reading order and several neighbouring markers prove
            // an actual numeric run. This repairs `lig.` -> 119 without ever
            // rewriting an ordinary word that happens to resemble digits.
            let structurallyRepaired = repairLeadingListMarkers(
                in: readingSequence(proseLines, columns: columns)
            )
            let cleanLines = isPlate ? [] : coalesceVisualLines(structurallyRepaired, columns: columns)
            var assets: [NativeBook.Asset] = []
            var regions: [(box: CGRect, id: String, role: PDFMediaRole)] = []
            for illustration in illustrations {
                assetSequence += 1
                let id = "illustration-\(assetSequence)"
                assets.append(.init(id: id, href: "images/illustration-\(String(format: "%04d", assetSequence)).jpg", mediaType: "image/jpeg", data: illustration.data))
                regions.append((illustration.box, id, illustration.role))
            }
            var page = analyzePage(
                lines: cleanLines, figures: regions, tables: tables,
                assets: assets, columns: columns
            )
            page.blocks = wrapShadedRegions(page.blocks, regions: shadedRegions)
            let sideSuffix: String
            switch recognized.page.side {
            case .full: sideSuffix = ""
            case .left: sideSuffix = "-left"
            case .right: sideSuffix = "-right"
            }
            if let data = PDFImageCodec.jpeg(recognized.page.image, quality: 0.9) {
                let stem = "source-page-\(String(format: "%04d", recognized.page.physicalPage))\(sideSuffix)"
                page.sourcePageAsset = .init(id: stem, href: "images/\(stem).jpg", mediaType: "image/jpeg", data: data)
            }
            page.physicalPage = recognized.page.physicalPage
            page.sourceInkRatio = sampledInkRatio(recognized.page.image)
            page.sourceLines = filteredLines
            return page
        }
    }

    private func wrapShadedRegions(_ source: [PDFContentBlock], regions: [CGRect]) -> [PDFContentBlock] {
        var blocks = source
        for region in regions.sorted(by: { $0.maxY > $1.maxY }) {
            let indices = blocks.indices.filter { index in
                let block = blocks[index]
                let textual: Bool
                switch block.kind {
                case .heading, .paragraph, .unorderedItem, .orderedItem, .definition, .table:
                    textual = true
                default:
                    textual = false
                }
                guard textual else { return false }
                return region.insetBy(dx: -0.012, dy: -0.012)
                    .contains(CGPoint(x: block.box.midX, y: block.box.midY))
            }
            guard indices.count >= 2, let first = indices.first else { continue }
            var nested = indices.map { blocks[$0] }
            let titleIndex = nested.firstIndex { block in
                block.kind == .heading && (block.text?.count ?? 121) <= 120
            }
            let title = titleIndex.flatMap { nested[$0].text }
            if let titleIndex { nested.remove(at: titleIndex) }
            guard !nested.isEmpty else { continue }
            for index in indices.reversed() { blocks.remove(at: index) }
            blocks.insert(.init(kind: .aside(title: title, blocks: nested), text: nil, box: region), at: first)
        }
        return blocks
    }

    private func sampledInkRatio(_ image: CGImage) -> Double {
        guard let pixels = PDFPixelBuffer(image) else { return 0 }
        let stride = max(4, min(image.width, image.height) / 240)
        var ink = 0, samples = 0
        for y in Swift.stride(from: 0, to: image.height, by: stride) {
            for x in Swift.stride(from: 0, to: image.width, by: stride) {
                samples += 1
                if pixels.luminance(x: x, y: y) < 232 { ink += 1 }
            }
        }
        return Double(ink) / Double(max(1, samples))
    }

    private func coalesceVisualLines(_ source: [OCRLine], columns: ColumnLayout?) -> [OCRLine] {
        var rows: [[OCRLine]] = []
        for line in source.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let index = rows.firstIndex(where: { row in
                guard let representative = row.first else { return false }
                // PDFKit selection boxes often include font ascenders/descenders
                // and are taller than the actual baseline spacing. Using half
                // that height merged consecutive printed lines into one visual
                // row; x-sorting then moved short final lines into the middle of
                // a paragraph. True fragments share an almost identical baseline.
                let tolerance = min(0.007, max(representative.box.height, line.box.height) * 0.22)
                return abs(representative.box.midY - line.box.midY) <= tolerance
            }) {
                rows[index].append(line)
            } else { rows.append([line]) }
        }
        return rows.flatMap { row in
            let ordered = row.sorted { $0.box.minX < $1.box.minX }
            guard ordered.count > 1 else { return ordered }

            // Vision reports one observation per text line. PDFKit can report
            // neighbouring fragments of the same visual line, which we merge;
            // do not merge observations across a column gutter simply because
            // they share the same baseline.
            var fragments: [[OCRLine]] = [[ordered[0]]]
            for line in ordered.dropFirst() {
                let previous = fragments[fragments.count - 1].last!
                let gap = line.box.minX - previous.box.maxX
                let crossesColumnGutter = columns.map {
                    previous.box.midX < $0.split && line.box.midX >= $0.split
                } ?? false
                // A narrow book gutter can be only a few percent of page width,
                // so merge only touching fragments from one PDF text line. OCR
                // observations are already complete lines and must stay separate.
                if gap <= 0.015 && !crossesColumnGutter {
                    fragments[fragments.count - 1].append(line)
                } else {
                    fragments.append([line])
                }
            }
            return fragments.map { fragment in
                guard fragment.count > 1 else { return fragment[0] }
                let box = fragment.dropFirst().reduce(fragment[0].box) { $0.union($1.box) }
                let confidence = fragment.map(\.confidence).reduce(0, +) / Float(fragment.count)
                let initial = fragment[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let dropCap = initial.count == 1 && initial.first?.isLetter == true
                    && fragment.count >= 2
                    && fragment[0].box.height >= fragment[1].box.height * 1.55
                    && fragment[0].box.minX <= fragment[1].box.minX
                let text = dropCap
                    ? initial + fragment.dropFirst().map(\.text).joined(separator: " ")
                    : fragment.map(\.text).joined(separator: " ")
                return OCRLine(text: text, confidence: confidence, box: box, startsWithDropCap: dropCap)
            }
        }
    }

    private func analyzePage(
        lines: [OCRLine], figures: [(box: CGRect, id: String, role: PDFMediaRole)],
        tables: [PDFStructuredTable], assets: [NativeBook.Asset], columns: ColumnLayout?
    ) -> AnalyzedPDFPage {
        let lines = readingSequence(
            lines.filter { line in
                isStructuralText(line.text)
                    || !figures.contains { line.box.overlapRatio(with: $0.box) > 0.42 }
            },
            columns: columns
        )
        guard !lines.isEmpty else {
            var blocks = figures.map { PDFContentBlock(kind: mediaKind($0.role, id: $0.id), text: nil, box: $0.box) }
            blocks += tables.map { PDFContentBlock(kind: .table(rows: $0.rows, hasHeader: $0.hasHeader), text: nil, box: $0.box) }
            blocks.sort { $0.box.maxY > $1.box.maxY }
            return .init(blocks: blocks, continuesPrevious: false, assets: assets)
        }
        let heights = lines.map(\.box.height).sorted()
        let medianHeight = heights[heights.count / 2]
        let longOffsets = lines.filter { $0.text.count >= 18 }.map(\.box.minX).sorted()
        let bodyLeft = longOffsets.isEmpty ? lines.map(\.box.minX).min()! : longOffsets[max(0, Int(Double(longOffsets.count) * 0.2) - 1)]
        var groups: [[OCRLine]] = []
        var groupIsHeading: [Bool] = []

        for line in lines {
            let heading = isHeading(line, medianHeight: medianHeight)
            guard let previousLine = groups.last?.last else {
                groups.append([line]); groupIsHeading.append(heading); continue
            }
            let gap = previousLine.box.minY - line.box.maxY
            let indented = line.box.minX > bodyLeft + 0.025
            let structural = isList(line.text) || isDefinition(line.text)
            let dialogue = beginsDialogue(line.text) && endsSentence(previousLine.text)
            // A continuation of an ordered/bulleted item is normally indented
            // relative to its marker. Treating that indentation as a paragraph
            // boundary was splitting one item into a list entry plus a loose
            // paragraph (and destroying the source formatting).
            let continuingListItem = groups.last.map { isList($0.first?.text ?? "") } ?? false
            if heading || groupIsHeading.last == true || structural || (indented && !continuingListItem) || dialogue || gap > max(0.018, medianHeight * 0.9) {
                groups.append([line]); groupIsHeading.append(heading)
            } else {
                groups[groups.count - 1].append(line)
            }
        }

        var blocks: [PDFContentBlock] = []
        for (index, group) in groups.enumerated() {
            let text = joinLines(group.map(\.text))
            let box = group.dropFirst().reduce(group[0].box) { $0.union($1.box) }
            let numericMarker = PDFNumericHeuristics.leadingMarker(in: text)
            let kind: PDFBlockKind
            if groupIsHeading[index] { kind = .heading }
            else if let definition = definitionParts(text) { kind = .definition(term: definition.0, description: definition.1) }
            else if text.range(of: #"^\s*(?:[•●▪◦*+\-–—]|»+|›+|≫+|❯+)\s+"#, options: .regularExpression) != nil { kind = .unorderedItem }
            // Some technical catalogues assign one description to several
            // figures ("16 and 17." or "19, 20, 21, and 22."). HTML ordered
            // lists cannot represent that faithfully; keep the printed range
            // visible as paragraph text instead of silently dropping numbers.
            else if case .group? = numericMarker?.marker { kind = .paragraph }
            else if case let .single(number)? = numericMarker?.marker {
                kind = .orderedItem(number: number)
            }
            else if text.range(of: #"^\s*(?:\([A-Za-z0-9ivxlcdm]+\)|[A-Za-z][.)])\s+"#, options: [.regularExpression, .caseInsensitive]) != nil { kind = .orderedItem(number: nil) }
            else { kind = .paragraph }
            blocks.append(.init(
                kind: kind, text: cleanOCR(text), box: box,
                startsWithDropCap: group.first?.startsWithDropCap == true
            ))
        }
        blocks += figures.map { .init(kind: mediaKind($0.role, id: $0.id), text: nil, box: $0.box) }
        blocks += tables.map { .init(kind: .table(rows: $0.rows, hasHeader: $0.hasHeader), text: nil, box: $0.box) }
        // Text groups already inherit the verified line reading order. Sorting
        // their union boxes again is destructive when an item starts at the
        // bottom of the left column and continues at the top of the right: its
        // union spans both columns and used to jump ahead of every left block.
        blocks = figures.isEmpty && tables.isEmpty
            ? repairNumberedSequence(blocks)
            : repairNumberedSequence(readingSequence(blocks, columns: columns))

        let firstText = blocks.first { $0.text != nil }
        let figureBeforeText = figures.contains { $0.box.maxY >= (firstText?.box.maxY ?? 1) }
        let continues = firstText?.kind == .paragraph && !figureBeforeText && (firstText?.box.minX ?? 1) <= bodyLeft + 0.014
        return .init(blocks: blocks, continuesPrevious: continues, assets: assets)
    }

    private func mediaKind(_ role: PDFMediaRole, id: String) -> PDFBlockKind {
        switch role {
        case .figure: return .figure(assetID: id)
        case .icon: return .icon(assetID: id)
        case .table: return .tableImage(assetID: id)
        case .formula: return .formula(assetID: id)
        }
    }

    private func repeatedMarginTokens(in pages: [RecognizedPDFPage]) -> Set<String> {
        var counts: [String: Int] = [:]
        for page in pages {
            var seen: Set<String> = []
            for line in page.lines where isInVerticalMargin(line) && isRunningFurnitureCandidate(line.text) {
                seen.formUnion(marginTokens(in: line.text))
            }
            for value in seen { counts[value, default: 0] += 1 }
        }
        // Running heads can belong to a short preface or chapter and therefore
        // repeat on only three leaves of a long book. A fixed three-page quorum
        // is enough evidence inside the vertical margin; scaling the threshold
        // with total book length let local section heads and folios leak back
        // into EPUB prose.
        return Set(counts.filter { $0.value >= 3 }.map(\.key))
    }

    private func marginTokens(in text: String) -> [String] {
        normalize(text).split { !$0.isLetter }.compactMap { token in
            let value = String(token)
            return value.count >= 5 ? value : nil
        }
    }

    private func isRunningFurnitureCandidate(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= 100
            && trimmed.split(whereSeparator: \.isWhitespace).count <= 10
    }

    private func isRepeatedMarginLine(_ text: String, repeatedTokens: Set<String>) -> Bool {
        let tokens = marginTokens(in: text)
        guard !tokens.isEmpty else { return false }
        let matches = tokens.filter(repeatedTokens.contains).count
        // A long content line near the top or bottom can mention one word from
        // the running head (a title, author, publisher, or URL). Do not discard
        // that whole sentence. Short furniture may be identified by one or two
        // tokens; longer lines need both multiple matches and majority support.
        if tokens.count <= 2 { return matches == tokens.count }
        return matches >= 2 && matches * 2 >= tokens.count
    }

    private func isInVerticalMargin(_ line: OCRLine) -> Bool {
        line.box.maxY > 0.80 || line.box.minY < 0.16
    }

    private func isPageNumber(_ line: OCRLine) -> Bool {
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PDFNumericHeuristics.isolatedNumber(in: text) != nil else { return false }
        let inVerticalMargin = line.box.maxY > 0.80 || line.box.minY < 0.16
        let nearOuterEdge = line.box.midX < 0.16 || line.box.midX > 0.84
        return inVerticalMargin && nearOuterEdge
    }

    private func contentArea(for lines: [OCRLine]) -> CGRect {
        // Text bounds are not page bounds: a figure may deliberately sit in
        // the empty half of a page or above/below a short caption. Search the
        // complete safe print area and let local text/aside checks reject
        // false positives. The fixed inset still excludes trim marks and most
        // page frames without making assumptions about a book's columns.
        _ = lines
        return CGRect(x: 0.055, y: 0.06, width: 0.89, height: 0.88)
    }

    private func isIllustrationPlate(_ lines: [OCRLine]) -> Bool {
        let prose = lines.filter { line in
            let words = line.text.split(whereSeparator: \.isWhitespace)
            let letters = line.text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
            return words.count >= 3 && letters >= 16 && line.box.width >= 0.18
        }
        return prose.count < 4
    }

    private func isHeading(_ line: OCRLine, medianHeight: CGFloat) -> Bool {
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: \.isWhitespace)
        let centered = abs(line.box.midX - 0.5) < 0.1
        if text.range(of: chapterPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            let displayLike = words.count <= 12 && text.count <= 100
                && (line.box.height >= medianHeight * 1.50
                    || (centered && line.box.width < 0.50 && words.count <= 8))
                && text.range(of: #"[.!?]\s+\p{L}"#, options: .regularExpression) == nil
            return displayLike
        }
        if text.range(of: #"^(?:contents|people in the story|places in the story|introduction|preface)$"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        // A tall OCR union assembled from neighbouring columns is not a
        // heading. Real display headings are concise; long sentence fragments
        // must remain body text even when their union box is large and centred.
        return words.count <= 10 && text.count <= 90
            && text.last.map({ !".,;:".contains($0) }) == true
            && line.box.height >= medianHeight * 1.5 && centered
    }

    private func isChapterText(_ text: String) -> Bool {
        text.range(of: chapterPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private var chapterPattern: String {
        #"^(?:chapter|глава|розділ|chapitre|kapitel|cap[ií]tulo|capitolo|hoofdstuk|rozdzia[lł]|kapitola|luku)\s+(?:\d+|[ivxlcdm]+)\b"#
    }

    private func isStructuralText(_ text: String) -> Bool {
        if isChapterText(text) { return true }
        if text.range(of: #"^(?:contents|people in the story|places in the story)$"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        return text.range(of: #"^[^:]{1,60}:\s+\S"#, options: .regularExpression) != nil
    }

    private func readingOrder(_ lhs: OCRLine, _ rhs: OCRLine) -> Bool {
        let vertical = rhs.box.maxY - lhs.box.maxY
        return abs(vertical) > 0.008 ? vertical < 0 : lhs.box.minX < rhs.box.minX
    }

    private struct ColumnLayout {
        let split: CGFloat
        let top: CGFloat
        let bottom: CGFloat
    }

    private func readingSequence(_ lines: [OCRLine], columns: ColumnLayout?) -> [OCRLine] {
        guard let layout = columns else { return lines.sorted(by: readingOrder) }
        return lines.sorted { lhs, rhs in
            let lhsRank = readingRank(for: lhs.box, layout: layout)
            let rhsRank = readingRank(for: rhs.box, layout: layout)
            return lhsRank == rhsRank ? readingOrder(lhs, rhs) : lhsRank < rhsRank
        }
    }

    private func readingSequence(_ blocks: [PDFContentBlock], columns: ColumnLayout?) -> [PDFContentBlock] {
        guard let layout = columns else {
            return blocks.sorted { lhs, rhs in
                abs(lhs.box.maxY - rhs.box.maxY) > 0.01 ? lhs.box.maxY > rhs.box.maxY : lhs.box.minX < rhs.box.minX
            }
        }
        return blocks.sorted { lhs, rhs in
            let lhsRank = readingRank(for: lhs.box, layout: layout)
            let rhsRank = readingRank(for: rhs.box, layout: layout)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            let vertical = rhs.box.maxY - lhs.box.maxY
            return abs(vertical) > 0.01 ? vertical < 0 : lhs.box.minX < rhs.box.minX
        }
    }

    private func columnLayout(for boxes: [CGRect]) -> ColumnLayout? {
        let candidates = boxes.filter { (0.18...0.58).contains($0.width) && $0.height > 0.008 }
        let left = candidates.filter { $0.midX < 0.5 }
        let right = candidates.filter { $0.midX >= 0.5 }
        guard left.count >= 3, right.count >= 3 else { return nil }

        // OCR boxes from faded scans frequently bleed a little into the gutter,
        // so their edges may overlap even though their centers form two very
        // stable clusters. Center separation is the reliable column signal.
        let leftCenter = left.map(\.midX).sorted()[left.count / 2]
        let rightCenter = right.map(\.midX).sorted()[right.count / 2]
        guard rightCenter - leftCenter >= 0.18 else { return nil }
        let split = (leftCenter + rightCenter) / 2
        // A one-column page with centered/indented short lines also produces
        // two clusters of line centres. Real columns, however, leave most line
        // boxes on their own side of the gutter. Requiring that geometric
        // separation prevents a short final line from being read before the
        // middle of its paragraph.
        let separatedLeft = left.filter { $0.maxX <= split + 0.035 }.count
        let separatedRight = right.filter { $0.minX >= split - 0.035 }.count
        guard separatedLeft * 4 >= left.count * 3,
              separatedRight * 4 >= right.count * 3 else { return nil }
        return .init(
            split: split,
            top: candidates.map(\.maxY).max() ?? 1,
            bottom: candidates.map(\.minY).min() ?? 0
        )
    }

    private func verifiedColumnLayout(
        for recognizedLines: [OCRLine],
        nativeLines: [OCRLine]
    ) -> ColumnLayout? {
        // Numbered catalogues provide especially strong layout anchors. Two
        // separated marker clusters mean two columns even when PDFKit also
        // reports misleading full-width selections that span both columns.
        // This is content-agnostic: it relies only on geometry and a locally
        // coherent numeric structure, not on any title or known number range.
        let markerBoxes = recognizedLines.compactMap { line -> CGRect? in
            guard PDFNumericHeuristics.candidateLeadingMarker(in: line.text) != nil else { return nil }
            return line.box
        }
        if let anchored = columnLayout(for: markerBoxes), markerBoxes.count >= 4 {
            return anchored
        }

        let nativeBodyLines = nativeLines.filter { line in
            line.text.count >= 20 && line.box.height > 0.008
        }
        let nativeWideLines = nativeBodyLines.filter { $0.box.width >= 0.68 }

        // Several full-width source lines are strong evidence of a single
        // reflow column. This remains useful when the Unicode mapping is bad:
        // PDF selection boxes and rendered glyph positions are independent.
        if nativeWideLines.count >= 4,
           nativeWideLines.count * 2 >= max(4, nativeBodyLines.count) {
            return nil
        }

        // Prefer a source-confirmed split. Otherwise fall back to OCR geometry
        // for image-only PDFs, where no embedded selection boxes are available.
        return columnLayout(for: nativeLines.map(\.box))
            ?? columnLayout(for: recognizedLines.map(\.box))
    }

    private func readingRank(for box: CGRect, layout: ColumnLayout) -> Int {
        let spansColumns = box.minX < layout.split - 0.05 && box.maxX > layout.split + 0.05
        if spansColumns {
            if box.maxY > layout.top + 0.012 { return 0 }
            if box.minY < layout.bottom - 0.012 { return 3 }
            return 0
        }
        return box.midX < layout.split ? 1 : 2
    }

    private func joinLines(_ lines: [String]) -> String {
        lines.reduce("") { result, line in
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.hasSuffix("-") {
                let trailing = result.dropLast().split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
                let leading = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                let uppercaseContinuation = trailing.count >= 2 && trailing.count <= 5
                    && trailing == trailing.uppercased()
                    && leading.count >= 3 && leading == leading.uppercased()
                if line.first?.isLowercase == true || uppercaseContinuation {
                    return String(result.dropLast()) + line
                }
            }
            return result.isEmpty ? line : result + " " + line
        }
    }

    private func isList(_ text: String) -> Bool {
        if PDFNumericHeuristics.leadingMarker(in: text) != nil { return true }
        return text.range(of: #"^\s*(?:[•●▪◦*+\-–—]|»+|›+|≫+|❯+|\([A-Za-z0-9ivxlcdm]+\)|[A-Za-z][.)])\s+\S"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func repairNumberedSequence(_ blocks: [PDFContentBlock]) -> [PDFContentBlock] {
        guard blocks.count >= 4, blocks.allSatisfy({ $0.text != nil }) else { return blocks }
        var merged: [PDFContentBlock] = []
        for (index, block) in blocks.enumerated() {
            let number: Int? = {
                guard case let .orderedItem(number) = block.kind else { return nil }
                return number
            }()
            let previousNumber: Int? = merged.last.flatMap {
                guard case let .orderedItem(number) = $0.kind else { return nil }
                return number
            }
            let nextNumber: Int? = blocks.dropFirst(index + 1).first.flatMap {
                guard case let .orderedItem(number) = $0.kind else { return nil }
                return number
            }
            let nextExplicitNumber: Int? = blocks.dropFirst(index + 1).compactMap {
                guard case let .orderedItem(number) = $0.kind else { return nil }
                return number
            }.first
            // A backward number at the beginning of a wrapped line is often a
            // reference in the preceding sentence, e.g. item 9 ending with
            // "same purpose as 8. This motion..." before genuine item 10.
            if let number, let previousNumber, let nextNumber,
               PDFNumericHeuristics.isLikelyWrappedReference(number, after: previousNumber, before: nextNumber),
               let text = block.text, !merged.isEmpty {
                merged[merged.count - 1].text = (merged.last?.text ?? "") + " " + text
                merged[merged.count - 1].box = merged[merged.count - 1].box.union(block.box)
            } else if number == nil,
                      let previousNumber,
                      nextExplicitNumber == previousNumber + 1,
                      case .paragraph = block.kind,
                      let text = block.text, !merged.isEmpty {
                // OCR may split a long list item at a column/page transition.
                // Plain paragraphs between N and N+1 are continuations of N,
                // regardless of the book's subject or the absolute numbers.
                merged[merged.count - 1].text = (merged.last?.text ?? "") + " " + text
                merged[merged.count - 1].box = merged[merged.count - 1].box.union(block.box)
            } else {
                merged.append(block)
            }
        }
        let numbered = merged.compactMap { block -> (number: Int, block: PDFContentBlock)? in
            guard case let .orderedItem(number) = block.kind, let number else { return nil }
            return (number, block)
        }
        guard numbered.count == merged.count else { return blocks }
        // Only trust the numbering when it describes a dense run. This avoids
        // reordering unrelated numbered sections or intentionally sparse lists.
        guard PDFNumericHeuristics.isDenseRun(numbered.map(\.number)) else { return blocks }
        return numbered.sorted { $0.number < $1.number }.map(\.block)
    }

    private func repairLeadingListMarker(_ line: OCRLine) -> OCRLine {
        guard let text = PDFNumericHeuristics.normalizedLeadingMarker(in: line.text) else { return line }
        return OCRLine(
            text: text, confidence: line.confidence, box: line.box,
            alternatives: line.alternatives, startsWithDropCap: line.startsWithDropCap
        )
    }

    private func repairLeadingListMarkers(in lines: [OCRLine]) -> [OCRLine] {
        struct Observation {
            let index: Int
            let number: Int
            let strict: Bool
        }
        let observations: [Observation] = lines.indices.compactMap { index in
            if let marker = PDFNumericHeuristics.leadingMarker(in: lines[index].text),
               case let .single(number) = marker.marker {
                return .init(index: index, number: number, strict: true)
            }
            if let marker = PDFNumericHeuristics.candidateLeadingMarker(in: lines[index].text),
               case let .single(number) = marker.marker {
                return .init(index: index, number: number, strict: false)
            }
            return nil
        }
        guard observations.count >= 4 else { return lines.map(repairLeadingListMarker) }

        var trustedIndices: Set<Int> = []
        var start = 0
        while start < observations.count {
            var end = start
            while end + 1 < observations.count,
                  observations[end + 1].number == observations[end].number + 1 {
                end += 1
            }
            let run = observations[start...end]
            let strictCount = run.filter(\.strict).count
            if run.count >= 4 && strictCount >= 2 {
                trustedIndices.formUnion(run.map(\.index))
            }
            start = end + 1
        }

        return lines.indices.map { index in
            let line = lines[index]
            guard trustedIndices.contains(index),
                  let text = PDFNumericHeuristics.normalizedCandidateLeadingMarker(in: line.text) else {
                return repairLeadingListMarker(line)
            }
            return OCRLine(
                text: text, confidence: line.confidence, box: line.box,
                alternatives: line.alternatives, startsWithDropCap: line.startsWithDropCap
            )
        }
    }

    private func repairStructuralHeading(_ line: OCRLine) -> OCRLine {
        guard let text = PDFStructuralVocabulary.preferredHeading(
            from: [line.text] + line.alternatives,
            box: line.box
        ), text != line.text else { return line }
        return OCRLine(
            text: text, confidence: line.confidence, box: line.box,
            alternatives: line.alternatives, startsWithDropCap: line.startsWithDropCap
        )
    }

    private func isDefinition(_ text: String) -> Bool { definitionParts(text) != nil }

    private func definitionParts(_ text: String) -> (String, String)? {
        guard let range = text.range(of: #"^[^:]{1,60}:\s+\S"#, options: .regularExpression),
              let colon = text[range].firstIndex(of: ":") else { return nil }
        let term = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
        guard term.split(separator: " ").count <= 5,
              term.first?.isUppercase == true,
              term.range(of: #"\b(?:said|spoke|asked|replied)$"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return (term, String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
    }

    private func beginsDialogue(_ text: String) -> Bool {
        text.range(of: #"^[‘'“\"—–-]"#, options: .regularExpression) != nil
    }

    private func endsSentence(_ text: String) -> Bool {
        text.range(of: #"[.!?…][\"”’']?$"#, options: .regularExpression) != nil
    }

    private func cleanOCR(_ text: String) -> String {
        var value = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\p{L})\s+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // OCR can decompose a decorated list arrow into alternating copies of
        // the marker and one incidental glyph: `» h » h » h »`, `» . » . » . »`.
        // A repeated marker/single-grapheme pair has no useful linguistic
        // interpretation, while a real list item (`» Read the charts`) contains
        // a multi-character payload and is left untouched. Keep this generic to
        // any language and any of the common right-pointing print markers.
        value = value.replacingOccurrences(
            of: #"(?:\s*[»›≫❯]\s*([\p{L}\p{N}\p{P}]))(?:\s*[»›≫❯]\s*\1){1,}\s*[»›≫❯]?"#,
            with: "", options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"(?:\s*[»›≫❯]){2,}(?=\s+\S)"#,
            with: " »", options: .regularExpression
        )
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.replacingOccurrences(of: #"^\s*[\"*](?=\p{Lu})"#, with: "'", options: .regularExpression)
        // OCR engines frequently confuse opening/closing curly quotes or switch
        // between single and double marks within one quotation. Normalize only
        // pairs whose role is unambiguous, preserving genuine nested quotations.
        value = value.replacingOccurrences(of: #"\"([^\"\n]{2,100})'"#, with: "'$1'", options: .regularExpression)
        if value.hasPrefix("'") || value.contains(" '") {
            value = value.replacingOccurrences(of: #"([,.!?])\"(?=\s+(?:(?:(?:he|she)|\p{Lu}[\p{L}'-]*)\s+)?(?:asked|said|replied)\b|\s+\p{Lu}|$)"#, with: "$1'", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"([,!?])\s+((?:he|she)\s+(?:asked|said|replied)\b|(?:asked|said|replied)\s+\p{Lu})"#, with: "$1' $2", options: [.regularExpression, .caseInsensitive])
            if value.hasSuffix("\"") { value.removeLast(); value.append("'") }
        }
        if value.filter({ $0 == "*" }).count == 1, value.hasSuffix("*") { value.removeLast() }
        value = balanceDialogue(in: value)
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func balanceDialogue(in source: String) -> String {
        var value = source
        if let first = firstDialogueMark(in: value) {
            let prefix = value[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
            let next = value.index(after: first)
            let followedBySpace = next < value.endIndex && value[next].isWhitespace
            if followedBySpace, prefix.last.map({ ",.!?".contains($0) }) == true {
                value.insert("'", at: value.startIndex)
                return value
            }
        }
        let marks = dialogueMarkCount(value)
        if marks == 0,
           value.range(of: #"^.+[,!?]\s+(?:(?:he|she)|\p{Lu}[\p{L}'-]*)\s+(?:said|asked|replied)\.?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return value.replacingOccurrences(
                of: #"^(.+)([,!?])(\s+(?:(?:he|she)|\p{Lu}[\p{L}'-]*)\s+(?:said|asked|replied)\.?$)"#,
                with: "'$1$2'$3", options: [.regularExpression, .caseInsensitive]
            )
        }
        guard marks % 2 == 1 else { return value }

        // A closing mark before narration with no opening mark at the start.
        // Put the missing closing mark before a trailing speech attribution.
        if value.range(of: #"[,!?]\s+(?:(?:he|she)|\p{Lu}[\p{L}'-]*)\s+(?:said|asked|replied)\.?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            value = value.replacingOccurrences(
                of: #"([,!?])(\s+(?:(?:he|she)|\p{Lu}[\p{L}'-]*)\s+(?:said|asked|replied)\.?$)"#,
                with: "$1'$2", options: [.regularExpression, .caseInsensitive]
            )
            return value
        }

        if value.range(of: #"[.!?]$"#, options: .regularExpression) != nil { value.append("'") }
        return value
    }

    private func dialogueMarkCount(_ text: String) -> Int {
        let characters = Array(text)
        return characters.indices.reduce(0) { count, index in
            let character = characters[index]
            guard character == "'" || character == "‘" || character == "’" else { return count }
            let previousIsLetter = index > characters.startIndex && characters[index - 1].isLetter
            let nextIsLetter = index + 1 < characters.endIndex && characters[index + 1].isLetter
            return count + ((previousIsLetter && nextIsLetter) ? 0 : 1)
        }
    }

    private func firstDialogueMark(in text: String) -> String.Index? {
        let characters = Array(text)
        for index in characters.indices {
            let character = characters[index]
            guard character == "'" || character == "‘" || character == "’" else { continue }
            let previousIsLetter = index > characters.startIndex && characters[index - 1].isLetter
            let nextIsLetter = index + 1 < characters.endIndex && characters[index + 1].isLetter
            if !(previousIsLetter && nextIsLetter) { return text.index(text.startIndex, offsetBy: index) }
        }
        return nil
    }

    private func normalize(_ text: String) -> String {
        text.lowercased()
            // Running heads often prefix the same title with a Roman page
            // number, itself commonly OCRed with `1`, `|`, or lowercase `l`.
            // Strip that volatile prefix before counting repeated margin text.
            .replacingOccurrences(of: #"^[|1ivxlcdm]{1,6}\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
