import Foundation

/// Renders semantic front matter after page classification. Source geometry is
/// used only for reading order and modest alignment; physical page decoration
/// and columns never leak into the reflowable EPUB.
struct PDFSemanticFrontMatterRenderer {
    let inline: (String) -> String

    func render(
        pages: [AnalyzedPDFPage],
        role: PDFSemanticPageRole,
        metadataAuthor: String?
    ) -> String {
        if role == .index { return renderIndex(pages) }
        if role == .contents { return renderContents(pages) }

        var output: [String] = []
        var unordered: [String] = []
        var previousWasByline = false
        func flushUnordered() {
            guard !unordered.isEmpty else { return }
            output.append("<ul>" + unordered.map { "<li>\(inline($0))</li>" }.joined() + "</ul>")
            unordered = []
        }
        for page in pages {
            for block in page.blocks {
                guard var text = block.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                if previousWasByline, let metadataAuthor, !metadataAuthor.isEmpty {
                    text = metadataAuthor
                    previousWasByline = false
                }
                let uppercase = text == text.uppercased()
                    && text.range(of: #"\p{L}"#, options: .regularExpression) != nil
                // Body-like front matter (prefaces, introductions, dedications)
                // is reflowable prose. A centered physical text frame does not
                // mean every wrapped source line should be centered in EPUB.
                // Preserve geometric centering only on genuinely display-driven
                // title/copyright leaves; headings can still retain it below.
                let sourceCentered = abs(block.box.midX - 0.5) < 0.13 && block.box.width < 0.72
                let centered = role == .title || role == .copyright ? sourceCentered : false
                let byline = text.caseInsensitiveCompare("BY") == .orderedSame
                previousWasByline = byline
                if isLikelyNoise(text) { continue }
                if block.kind == .unorderedItem {
                    let item = text.replacingOccurrences(
                        of: #"^\s*(?:[•●▪◦*+\-–—]|»+|›+|≫+|❯+)\s*"#,
                        with: "", options: .regularExpression
                    )
                    if !item.isEmpty { unordered.append(item) }
                    continue
                }
                flushUnordered()
                if block.kind == .heading {
                    output.append("<h2\(sourceCentered ? " class=\"centered\"" : "")>\(inline(text))</h2>")
                    continue
                }
                let classes = [
                    centered ? "centered" : nil,
                    uppercase && centered && text.count <= 100 ? "display-line" : nil,
                    byline ? "byline" : nil,
                    block.startsWithDropCap ? "drop-cap" : nil,
                ].compactMap { $0 }.joined(separator: " ")
                output.append("<p\(classes.isEmpty ? "" : " class=\"\(classes)\"")>\(inline(text))</p>")
            }
        }
        flushUnordered()
        let rendered = output.joined()
        let centeredLayout = role == .title || role == .copyright
        return #"<section class="source-front-matter\#(centeredLayout ? " centered-layout" : "")">\#(rendered)</section>"#
    }

    /// Contents pages use source columns only to establish input order. The
    /// EPUB always emits one reflowable stream and splits PDF text-layer rows
    /// that contain several visual entries joined by dot leaders.
    private func renderContents(_ pages: [AnalyzedPDFPage]) -> String {
        var output: [String] = ["<section class=\"source-contents\"><h1>Contents</h1>"]
        var entryCount = 0
        for page in pages {
            let blocks = page.blocks.filter { $0.text != nil }
            for block in blocks {
                guard let source = block.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !source.isEmpty else { continue }
                if isContentsRunningHead(source) { continue }
                let entries = contentsEntries(in: source)
                if !entries.isEmpty {
                    for entry in entries {
                        output.append(contentsEntryHTML(entry.title, locator: entry.locator))
                        entryCount += 1
                    }
                    continue
                }
                if let title = titleBeforeLeader(in: source) {
                    output.append(contentsEntryHTML(title, locator: nil))
                    entryCount += 1
                    continue
                }
                // Short display labels such as "PART II" can have no locator.
                // Keep them as hierarchy, but never pour broken prose into the
                // contents merely because it occurred on the same leaf.
                let words = source.split(whereSeparator: \.isWhitespace)
                if words.count <= 12,
                   source.range(of: structuralContentsLabel, options: [.regularExpression, .caseInsensitive]) != nil {
                    output.append(contentsEntryHTML(source, locator: nil))
                    entryCount += 1
                }
            }
        }
        output.append("</section>")
        guard entryCount > 0 else {
            return #"<section class="source-contents"><h1>Contents</h1></section>"#
        }
        return output.joined()
    }

    private struct ContentsEntry {
        let title: String
        let locator: String?
    }

    private func contentsEntries(in source: String) -> [ContentsEntry] {
        var output: [ContentsEntry] = []
        var titleStart = source.startIndex
        var cursor = source.startIndex
        while let leader = nextDotLeader(in: source, from: cursor) {
            var locatorStart = leader.upperBound
            while locatorStart < source.endIndex, source[locatorStart].isWhitespace {
                locatorStart = source.index(after: locatorStart)
            }
            var locatorEnd = locatorStart
            while locatorEnd < source.endIndex, source[locatorEnd].isLetter || source[locatorEnd].isNumber {
                locatorEnd = source.index(after: locatorEnd)
            }
            let locator = String(source[locatorStart..<locatorEnd])
            let decimal = !locator.isEmpty && locator.count <= 4 && locator.allSatisfy(\.isNumber)
            let roman = !locator.isEmpty && locator.count <= 12
                && locator.lowercased().allSatisfy { "ivxlcdm".contains($0) }
            if decimal || roman {
                let title = cleanContentsTitle(String(source[titleStart..<leader.lowerBound]))
                if !title.isEmpty { output.append(.init(title: title, locator: locator)) }
                titleStart = locatorEnd
                while titleStart < source.endIndex, source[titleStart].isWhitespace {
                    titleStart = source.index(after: titleStart)
                }
                cursor = titleStart
            } else {
                var nextTitleStart = leader.upperBound
                while nextTitleStart < source.endIndex, source[nextTitleStart].isWhitespace {
                    nextTitleStart = source.index(after: nextTitleStart)
                }
                let title = cleanContentsTitle(String(source[titleStart..<leader.lowerBound]))
                // PDF text layers sometimes omit a locator at a column or
                // fragment boundary and immediately concatenate the next TOC
                // title. Treat that leader as an entry boundary when another
                // leader follows; otherwise the entire run, including dots,
                // leaks into the next valid entry.
                if !title.isEmpty,
                   nextTitleStart < source.endIndex,
                   source[nextTitleStart].isLetter,
                   nextDotLeader(in: source, from: nextTitleStart) != nil {
                    output.append(.init(title: title, locator: nil))
                    titleStart = nextTitleStart
                    cursor = nextTitleStart
                } else {
                    cursor = leader.upperBound
                }
            }
        }
        return output
    }

    private func titleBeforeLeader(in source: String) -> String? {
        guard let range = nextDotLeader(in: source, from: source.startIndex) else { return nil }
        let title = cleanContentsTitle(String(source[..<range.lowerBound]))
        return title.isEmpty ? nil : title
    }

    /// Finds a dot leader in one pass. A repeated-regex implementation can
    /// backtrack catastrophically on the very long rows produced by damaged PDF
    /// text layers, so this intentionally accepts only whitespace between dots.
    private func nextDotLeader(in source: String, from start: String.Index) -> Range<String.Index>? {
        var cursor = start
        while cursor < source.endIndex {
            guard source[cursor] == "." else {
                cursor = source.index(after: cursor)
                continue
            }
            let lower = cursor
            var periods = 0
            while cursor < source.endIndex {
                if source[cursor] == "." {
                    periods += 1
                    cursor = source.index(after: cursor)
                } else if source[cursor].isWhitespace {
                    cursor = source.index(after: cursor)
                } else {
                    break
                }
            }
            if periods >= 3 { return lower..<cursor }
            if cursor == lower { cursor = source.index(after: cursor) }
        }
        return nil
    }

    private func cleanContentsTitle(_ source: String) -> String {
        source
            .replacingOccurrences(of: #"^(?:table of contents|contents)\s+[ivxlcdm\d]+\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters.subtracting(CharacterSet(charactersIn: ":’'\""))))
    }

    private func contentsEntryHTML(_ title: String, locator: String?) -> String {
        let level: Int
        if title.range(of: #"^\s*(?:part|book|часть|livre|teil|parte)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            level = 1
        } else if title.range(of: structuralContentsLabel, options: [.regularExpression, .caseInsensitive]) != nil {
            level = 2
        } else {
            level = 3
        }
        let page = locator.map { #" <span class="toc-page">\#(inline($0))</span>"# } ?? ""
        return #"<p class="toc-entry toc-level-\#(level)"><span class="toc-label">\#(inline(title))</span>\#(page)</p>"#
    }

    private var structuralContentsLabel: String {
        #"^\s*(?:(?:chapter|part|section|book|appendix)\s+(?:\d+|[ivxlcdm]+)\b|introduction\b|index\b|(?:глава|часть|раздел|приложение)\s+(?:\d+|[ivxlcdm]+)\b)"#
    }

    private func isContentsRunningHead(_ source: String) -> Bool {
        source.range(
            of: #"^\s*(?:(?:table of )?contents(?: at a glance)?)(?:\s+[ivxlcdm\d]+)?\s*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private func renderIndex(_ pages: [AnalyzedPDFPage]) -> String {
        var currentLetter: Character?
        var renderedPages = ""
        for (offset, page) in pages.enumerated() {
            renderedPages += renderIndexPage(
                page, trimBeforeIndex: offset == 0,
                currentLetter: &currentLetter
            )
        }
        return #"<section><h1>Index</h1>\#(renderedPages)</section>"#
    }

    private func renderIndexPage(
        _ page: AnalyzedPDFPage,
        trimBeforeIndex: Bool,
        currentLetter: inout Character?
    ) -> String {
        var lines = page.sourceLines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if lines.isEmpty {
            lines = page.blocks.compactMap { block in
                block.text.map { OCRLine(text: $0, confidence: 1, box: block.box) }
            }
        }
        if trimBeforeIndex,
           let marker = lines.first(where: {
               $0.text.range(of: #"\bindex\b"#, options: [.regularExpression, .caseInsensitive]) != nil
           }) {
            lines = lines.filter { $0.box.maxY <= marker.box.maxY + 0.02 }
        }
        let firstEntryY = trimBeforeIndex
            ? lines.first(where: {
                $0.text.range(of: #"^\s*A[.:]?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil
            })?.box.maxY
            : nil
        let isWide: (OCRLine) -> Bool = { line in
            line.box.width > 0.58 || firstEntryY.map { line.box.maxY > $0 + 0.005 } == true
        }
        let wide = lines.filter(isWide).sorted { lhs, rhs in
            abs(lhs.box.maxY - rhs.box.maxY) > 0.008
                ? lhs.box.maxY > rhs.box.maxY : lhs.box.minX < rhs.box.minX
        }
        let columnLines = lines.filter { !isWide($0) }
        let left = columnLines.filter { $0.box.midX < 0.5 }.sorted { $0.box.maxY > $1.box.maxY }
        let right = columnLines.filter { $0.box.midX >= 0.5 }.sorted { $0.box.maxY > $1.box.maxY }
        // Columns determine input reading order only. Output is one stream.
        return (wide + left + right)
            .compactMap { indexLineHTML($0, currentLetter: &currentLetter) }
            .joined()
    }

    private func indexLineHTML(_ line: OCRLine, currentLetter: inout Character?) -> String? {
        var text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.range(of: #"\bindex\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            text = text.replacingOccurrences(
                of: #"^.*?((?:in this|in the)\s+index\b)"#, with: "$1",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        text = PDFNumericHeuristics.normalizedReferenceTokens(in: text)
        if text.range(of: #"^INDEX[.:]?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }
        if let letter = indexHeadingLetter(text) {
            guard letter != currentLetter else { return nil }
            currentLetter = letter
            return "<h2>\(letter).</h2>"
        }
        guard text.count > 1,
              text.range(of: #"^[|{}()\[\]~_—–-]+$"#, options: .regularExpression) == nil,
              text.range(of: #"^\d{1,3}[}\])]$"#, options: .regularExpression) == nil,
              text.range(of: #"^[a-z]{1,2}$"#, options: .regularExpression) == nil,
              !isLikelyNoise(text) else { return nil }
        var heading = ""
        if let inferred = inferredNextIndexLetter(from: text, after: currentLetter) {
            currentLetter = inferred
            heading = "<h2>\(inferred).</h2>"
        }
        return heading + "<p>\(inline(text))</p>"
    }

    private func indexHeadingLetter(_ text: String) -> Character? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^[A-Z][.:]?$"#, options: .regularExpression) != nil {
            return trimmed.first
        }
        if trimmed.range(of: #"^[A-Z][A-Za-z]$"#, options: .regularExpression) != nil {
            return trimmed.first
        }
        return nil
    }

    private func inferredNextIndexLetter(from text: String, after current: Character?) -> Character? {
        guard let current,
              let first = text.first,
              first.isUppercase,
              text.prefix(while: \.isLetter).count >= 3,
              let currentValue = current.asciiValue,
              let firstValue = Character(String(first).uppercased()).asciiValue,
              firstValue == currentValue + 1 else { return nil }
        return Character(UnicodeScalar(firstValue))
    }

    private func isLikelyNoise(_ text: String) -> Bool {
        if text.caseInsensitiveCompare("BY") == .orderedSame { return false }
        if text.range(of: #"\d"#, options: .regularExpression) != nil { return false }
        let words = text.split(whereSeparator: { !$0.isLetter })
        guard !words.isEmpty else { return true }
        let letterCount = text.filter(\.isLetter).count
        let ornamentCount = text.filter { !$0.isLetter && !$0.isWhitespace }.count
        if letterCount <= 4 && ornamentCount >= 3 && ornamentCount >= letterCount { return true }
        guard words.count >= 3 else { return text.count < 2 }
        let short = words.filter { $0.count <= 3 }.count
        return Double(short) / Double(words.count) >= 0.72
    }
}
