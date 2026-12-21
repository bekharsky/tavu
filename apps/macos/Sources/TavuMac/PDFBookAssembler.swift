import Foundation

struct PDFBookAssembler {
    func assemble(
        pages: [AnalyzedPDFPage],
        fallbackTitle: String,
        metadataAuthor: String?,
        language: String,
        coverJPEG: Data?
    ) -> NativeBook {
        guard !pages.isEmpty else {
            return .init(title: cleanFallbackTitle(fallbackTitle), author: metadataAuthor, language: language, chapters: [], coverJPEG: coverJPEG)
        }
        // A single-page document cannot establish a front-matter sequence.
        // Keep it reflowable even when its raster is mostly white (letters,
        // certificates and forms are common one-page inputs).
        if pages.count > 1, pages.contains(where: { $0.sourcePageAsset != nil }) {
            return assembleSourceAware(
                pages: pages, fallbackTitle: fallbackTitle, metadataAuthor: metadataAuthor,
                language: language, coverJPEG: coverJPEG
            )
        }
        var pages = repairPageContinuations(pages)
        let titlePage = pages.first.map(isLikelyTitlePage) == true ? pages.removeFirst() : nil
        let identity = titlePage.map { inferIdentity(from: $0, fallback: fallbackTitle, metadataAuthor: metadataAuthor) }
            ?? Identity(title: cleanFallbackTitle(fallbackTitle), author: metadataAuthor, publisher: nil)
        var chapters: [NativeBook.Chapter] = []
        if let titlePage {
            chapters.append(.init(title: "Title page", paragraphs: [], bodyHTML: renderTitlePage(titlePage, identity: identity), includeInNavigation: false))
        }
        var currentTitle: String?
        var currentBlocks: [PDFContentBlock] = []
        var contentsIndex: Int?
        var usedAssets: Set<String> = titlePage.map { figureIDs(in: $0.blocks) } ?? []

        func flushCurrent() {
            guard let title = currentTitle, !currentBlocks.isEmpty else { return }
            chapters.append(.init(title: title, paragraphs: [], bodyHTML: renderBlocks(currentBlocks, chapterTitle: title), includeInNavigation: isNavigationTitle(title)))
            usedAssets.formUnion(figureIDs(in: currentBlocks))
            currentTitle = nil
            currentBlocks = []
        }

        for page in pages {
            let pageText = page.blocks.compactMap(\.text).joined(separator: "\n")
            if isAdvertisement(pageText) { break }
            if isCopyright(pageText) && currentTitle == nil {
                flushCurrent()
                chapters.append(.init(title: "Copyright", paragraphs: [], bodyHTML: #"<section class="copyright-page">\#(renderBlocks(page.blocks, chapterTitle: "Copyright"))</section>"#, includeInNavigation: false))
                usedAssets.formUnion(figureIDs(in: page.blocks))
                continue
            }
            if isContents(pageText) && currentTitle == nil {
                flushCurrent()
                contentsIndex = chapters.count
                chapters.append(.init(title: "Contents", paragraphs: [], bodyHTML: "", includeInNavigation: false))
                continue
            }
            var blocks = mergeWrappedChapterHeading(page.blocks)
            if let boundary = blocks.firstIndex(where: { block in
                block.kind == .heading && block.text.map(isChapterHeading) == true
            }) {
                flushCurrent()
                currentTitle = normalizedChapterTitle(blocks[boundary].text ?? "")
                blocks.remove(at: boundary)
            } else if currentTitle == nil {
                currentTitle = firstHeading(in: blocks) ?? identity.title
            }
            currentBlocks.append(contentsOf: blocks)
        }
        flushCurrent()

        if let contentsIndex {
            chapters[contentsIndex].bodyHTML = renderContents(chapters)
        }
        let allAssets = pages.flatMap(\.assets) + (titlePage?.assets ?? [])
        let assets = allAssets.filter { usedAssets.contains($0.id) }
        return NativeBook(
            title: identity.title,
            author: identity.author,
            language: language,
            chapters: chapters,
            coverJPEG: coverJPEG,
            publisher: identity.publisher,
            assets: assets
        )
    }

    private struct Identity { let title: String; let author: String?; let publisher: String? }

    /// Preserve semantically classified page groups in source order. Decorative
    /// front matter uses layout-aware XHTML; ordinary pages return to the normal
    /// reflowable block pipeline.
    private func assembleSourceAware(
        pages: [AnalyzedPDFPage], fallbackTitle: String, metadataAuthor: String?,
        language: String, coverJPEG: Data?
    ) -> NativeBook {
        var chapters: [NativeBook.Chapter] = []
        var assets: [NativeBook.Asset] = []
        let roles = PDFPageSemanticClassifier().classify(pages)
        var segments: [(role: PDFSemanticPageRole, pages: [AnalyzedPDFPage])] = []
        for (page, role) in zip(pages, roles) where role != .omitted {
            if segments.last?.role == role {
                segments[segments.count - 1].pages.append(page)
            } else {
                segments.append((role, [page]))
            }
        }

        for segment in segments {
            if segment.role == .body {
                let reflowable = segment.pages.map { page -> AnalyzedPDFPage in
                    var page = page
                    page.sourcePageAsset = nil
                    return page
                }
                let body = assemble(
                    pages: reflowable, fallbackTitle: fallbackTitle, metadataAuthor: metadataAuthor,
                    language: language, coverJPEG: nil
                )
                chapters.append(contentsOf: body.chapters)
                assets.append(contentsOf: body.assets)
            } else {
                let title = semanticTitle(segment.role)
                chapters.append(.init(
                    title: title,
                    paragraphs: [],
                    bodyHTML: PDFSemanticFrontMatterRenderer(inline: inline).render(
                        pages: segment.pages, role: segment.role,
                        metadataAuthor: metadataAuthor
                    ),
                    includeInNavigation: segment.role == .contents || segment.role == .index || segment.role == .preface
                ))
            }
        }
        return .init(
            title: cleanFallbackTitle(fallbackTitle), author: metadataAuthor,
            language: language, chapters: chapters, coverJPEG: coverJPEG,
            assets: assets
        )
    }

    private func semanticTitle(_ role: PDFSemanticPageRole) -> String {
        switch role {
        case .title: "Front matter"
        case .copyright: "Copyright"
        case .contents: "Contents"
        case .index: "Index"
        case .preface: "Preface"
        case .body, .omitted: ""
        }
    }

    private func isLikelyTitlePage(_ page: AnalyzedPDFPage) -> Bool {
        let textBlocks = page.blocks.filter { $0.text != nil }
        let text = textBlocks.compactMap(\.text).joined(separator: " ")
        guard textBlocks.count <= 16, text.count <= 700 else { return false }
        let headings = textBlocks.filter { $0.kind == .heading }.compactMap(\.text)
        return headings.contains { heading in
            !isChapterHeading(heading)
                && heading.range(of: #"copyright|contents|isbn"#, options: [.regularExpression, .caseInsensitive]) == nil
                && heading.count <= 120
        }
    }

    private func inferIdentity(from page: AnalyzedPDFPage, fallback: String, metadataAuthor: String?) -> Identity {
        let lines = page.blocks.compactMap(\.text).filter { !$0.isEmpty }
        let excluded = #"(?i)^(?:level\s+\w+|series editor:|copyright|contents|isbn)"#
        let candidates = lines.filter { $0.range(of: excluded, options: .regularExpression) == nil }
        let title = candidates.first(where: isProbableTitle) ?? cleanFallbackTitle(fallback)
        let author = metadataAuthor?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? candidates.drop(while: { $0 != title }).dropFirst().first(where: isProbablePersonName)
        let publisher = lines.first(where: {
            $0.range(of: #"\b(?:university press|publishing|publishers?|press)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        })
        return .init(title: title, author: author, publisher: publisher)
    }

    private func renderTitlePage(_ page: AnalyzedPDFPage, identity: Identity) -> String {
        let lines = page.blocks.compactMap(\.text)
        let series = lines.first { $0.range(of: #"\bseries\b"#, options: [.regularExpression, .caseInsensitive]) != nil && $0.caseInsensitiveCompare(identity.title) != .orderedSame }
        let level = lines.first { $0.range(of: #"^level\s+\w+"#, options: [.regularExpression, .caseInsensitive]) != nil }
        let editor = lines.first { $0.range(of: #"editor\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil }
        return #"<section class="title-page">\#(series.map { "<p class=\"series\">\(escapeXML($0))</p>" } ?? "")\#(level.map { "<p class=\"level\">\(escapeXML($0))</p>" } ?? "")\#(editor.map { "<p class=\"editor\">\(escapeXML($0))</p>" } ?? "")<h1 class="book-title">\#(escapeXML(identity.title))</h1>\#(identity.author.map { "<p class=\"author\">\(escapeXML($0))</p>" } ?? "")\#(identity.publisher.map { "<p class=\"publisher\">\(escapeXML($0))</p>" } ?? "")</section>"#
    }

    private func renderContents(_ chapters: [NativeBook.Chapter]) -> String {
        let items = chapters.enumerated().compactMap { index, chapter -> String? in
            guard isChapterHeading(chapter.title) else { return nil }
            let href = "chapter-\(index + 1).xhtml"
            if let parts = chapterParts(chapter.title) {
                return #"<li><span class="chapter-number">Chapter \#(escapeXML(parts.number))</span><a href="\#(href)">\#(escapeXML(parts.subtitle))</a></li>"#
            }
            return #"<li><a href="\#(href)">\#(escapeXML(chapter.title))</a></li>"#
        }
        return #"<section class="source-contents"><h1>Contents</h1><ol>\#(items.joined())</ol></section>"#
    }

    private func renderBlocks(_ blocks: [PDFContentBlock], chapterTitle: String, includeChapterTitle: Bool = true) -> String {
        let blocks = attachFigureCaptions(in: blocks)
        struct OrderedEntry { let number: Int?; let text: String }
        var output: [String] = [], unordered: [String] = [], ordered: [OrderedEntry] = []
        func flushUnordered() {
            if !unordered.isEmpty { output.append("<ul>" + unordered.map { "<li>\(inline(cleanListText($0)))</li>" }.joined() + "</ul>"); unordered = [] }
        }
        func flushOrdered() {
            guard !ordered.isEmpty else { return }
            let start = ordered.first?.number.map { " start=\"\($0)\"" } ?? ""
            output.append("<ol\(start)>" + ordered.map { "<li>\(inline($0.text))</li>" }.joined() + "</ol>")
            ordered = []
        }
        func flushLists() {
            flushUnordered(); flushOrdered()
        }
        var blockIndex = 0
        while blockIndex < blocks.count {
            let block = blocks[blockIndex]
            // Margin icons are semantic furniture for the adjacent paragraph,
            // not independent illustrations. Keep the pair in one wrapper so
            // reflow cannot strand the icon, split a list marker from its text,
            // or enlarge the icon to figure width on a small screen.
            if case let .icon(assetID) = block.kind,
               blockIndex + 1 < blocks.count,
               blocks[blockIndex + 1].kind == .paragraph,
               let text = blocks[blockIndex + 1].text,
               icon(block.box, belongsTo: blocks[blockIndex + 1].box) {
                flushLists()
                let paragraph = blocks[blockIndex + 1]
                output.append(#"<div class="icon-callout"><img src="../images/\#(assetFilename(assetID))" alt="Callout icon"/><p\#(paragraph.startsWithDropCap ? " class=\"drop-cap\"" : "")>\#(inline(text))</p></div>"#)
                blockIndex += 2
                continue
            }
            switch block.kind {
            case .heading:
                flushLists()
                guard let text = block.text, !isChapterHeading(text) else { continue }
                output.append("<h2>\(inline(text))</h2>")
            case .paragraph:
                flushLists()
                if let text = block.text {
                    output.append("<p\(block.startsWithDropCap ? " class=\"drop-cap\"" : "")>\(inline(text))</p>")
                }
            case .unorderedItem:
                flushOrdered()
                if let text = block.text { unordered.append(stripListMarker(text)) }
            case let .orderedItem(number):
                flushUnordered()
                if let text = block.text {
                    // A new explicit number that is not the successor belongs
                    // to a distinct source list. Keep its original start value
                    // instead of letting HTML restart from 1.
                    if let number, let previous = ordered.last?.number, number != previous + 1 {
                        flushOrdered()
                    }
                    ordered.append(.init(number: number, text: stripListMarker(text)))
                }
            case let .definition(term, description):
                flushLists()
                output.append("<p class=\"no-indent\"><strong>\(escapeXML(term)):</strong> \(inline(description))</p>")
            case let .figure(assetID):
                flushLists()
                output.append(#"<figure><img src="../images/\#(assetFilename(assetID))" alt="Illustration in \#(escapeXML(chapterTitle))"/></figure>"#)
            case let .icon(assetID):
                flushLists()
                output.append(#"<figure class="semantic-icon"><img src="../images/\#(assetFilename(assetID))" alt="Section icon"/></figure>"#)
            case let .captionedFigure(assetID, caption):
                flushLists()
                output.append(#"<figure><img src="../images/\#(assetFilename(assetID))" alt="\#(escapeXML(caption))"/><figcaption>\#(inline(caption))</figcaption></figure>"#)
            case let .tableImage(assetID):
                flushLists()
                output.append(#"<figure class="table-figure" role="group"><img src="../images/\#(assetFilename(assetID))" alt="Table in \#(escapeXML(chapterTitle))"/></figure>"#)
            case let .table(rows, hasHeader):
                flushLists()
                output.append(renderTable(rows, hasHeader: hasHeader))
            case let .formula(assetID):
                flushLists()
                output.append(#"<figure class="formula" role="math"><img src="../images/\#(assetFilename(assetID))" alt="Formula in \#(escapeXML(chapterTitle))"/></figure>"#)
            case let .aside(title, nested):
                flushLists()
                let heading = title.map { "<h3>\(inline($0))</h3>" } ?? ""
                let body = renderBlocks(nested, chapterTitle: chapterTitle, includeChapterTitle: false)
                output.append("<aside>\(heading)\(body)</aside>")
            }
            blockIndex += 1
        }
        flushLists()
        let body = output.joined()
        guard includeChapterTitle, isChapterHeading(chapterTitle) else { return body }
        guard let parts = chapterParts(chapterTitle) else {
            return #"<h1 class="chapter-title">\#(inline(chapterTitle))</h1>\#(body)"#
        }
        return #"<h1 class="chapter-title"><span class="chapter-number">Chapter \#(escapeXML(parts.number))</span>\#(parts.subtitle.isEmpty ? "" : "<em>\(escapeXML(parts.subtitle))</em>")</h1>\#(body)"#
    }

    private func icon(_ icon: CGRect, belongsTo text: CGRect) -> Bool {
        let verticalGap = max(0, max(icon.minY, text.minY) - min(icon.maxY, text.maxY))
        let horizontalGap = max(0, text.minX - icon.maxX)
        return icon.midX < text.midX
            && horizontalGap <= 0.16
            && verticalGap <= 0.045
    }

    private func repairPageContinuations(_ pages: [AnalyzedPDFPage]) -> [AnalyzedPDFPage] {
        var result: [AnalyzedPDFPage] = []
        for var page in pages {
            page.blocks = repairFigureInterruptions(page.blocks)
            if let first = page.blocks.firstIndex(where: { $0.kind == .paragraph }),
               (page.continuesPrevious || page.blocks[..<first].allSatisfy(\.kind.isMedia)),
               let previousPage = result.indices.last,
               let previous = result[previousPage].blocks.lastIndex(where: { $0.kind == .paragraph }),
               let before = result[previousPage].blocks[previous].text,
               let after = page.blocks[first].text,
               isContinuation(before: before, after: after) {
                result[previousPage].blocks[previous].text = before + " " + continuationText(after, following: before)
                result[previousPage].blocks[previous].box = result[previousPage].blocks[previous].box.union(page.blocks[first].box)
                page.blocks.remove(at: first)
            }
            result.append(page)
        }
        return result
    }

    private func repairFigureInterruptions(_ source: [PDFContentBlock]) -> [PDFContentBlock] {
        var blocks = source
        var index = 1
        while index + 1 < blocks.count {
            guard blocks[index].kind.isMedia,
                  blocks[index - 1].kind == .paragraph,
                  blocks[index + 1].kind == .paragraph,
                  let before = blocks[index - 1].text,
                  let after = blocks[index + 1].text,
                  isContinuation(before: before, after: after) else {
                index += 1
                continue
            }
            blocks[index - 1].text = before + " " + after
            blocks[index - 1].box = blocks[index - 1].box.union(blocks[index + 1].box)
            blocks.remove(at: index + 1)
            index += 1
        }
        return blocks
    }

    private func mergeWrappedChapterHeading(_ blocks: [PDFContentBlock]) -> [PDFContentBlock] {
        var blocks = blocks
        guard let index = blocks.firstIndex(where: {
            $0.kind == .heading && $0.text.map(isChapterHeading) == true
        }) else { return blocks }
        var suffixes: [String] = []
        var end = index
        while end + 1 < blocks.count, end - index < 2, let suffix = blocks[end + 1].text {
            let clean = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            guard blocks[end + 1].kind == .heading,
                  clean.count <= 60,
                  clean.range(of: #"[.!?][\"”’']?$"#, options: .regularExpression) == nil,
                  !isChapterHeading(clean),
                  blocks[end + 1].box.maxY > 0.72 else { break }
            suffixes.append(clean)
            end += 1
        }
        guard !suffixes.isEmpty else { return blocks }
        blocks[index].text = (blocks[index].text ?? "") + ": " + suffixes.joined(separator: " ")
        blocks[index].box = blocks[index].box.union(blocks[end].box)
        blocks.removeSubrange((index + 1)...end)
        return blocks
    }

    private func isContinuation(before: String, after: String) -> Bool {
        if hasOpenDialogue(before) { return true }
        if before.range(of: #"[.!?…][\"”’']*$"#, options: .regularExpression) != nil { return false }
        if after.first?.isLowercase == true { return true }
        return before.range(of: #"\b(?:a|an|and|are|as|at|but|by|for|from|her|his|in|into|is|of|on|or|the|their|to|was|were|with)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func hasOpenDialogue(_ text: String) -> Bool {
        let characters = Array(text)
        var single = 0, double = 0
        for index in characters.indices {
            let character = characters[index]
            if character == "\"" || character == "“" || character == "”" {
                double += 1
            } else if character == "'" || character == "‘" || character == "’" {
                let previousIsLetter = index > characters.startIndex && characters[index - 1].isLetter
                let nextIsLetter = index + 1 < characters.endIndex && characters[index + 1].isLetter
                if !(previousIsLetter && nextIsLetter) { single += 1 }
            }
        }
        return single % 2 == 1 || double % 2 == 1
    }

    private func continuationText(_ text: String, following previous: String) -> String {
        guard hasOpenDialogue(previous),
              let first = text.first,
              "'‘“\"".contains(first) else { return text }
        let remainder = text.dropFirst()
        return remainder.first?.isLowercase == true ? String(remainder) : text
    }

    private func inline(_ text: String) -> String {
        escapeXML(text).replacingOccurrences(of: #"\*([^*]+)\*"#, with: "<em>$1</em>", options: .regularExpression)
    }

    private func stripListMarker(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*(?:[•●▪◦*+\-–—]|»+|›+|≫+|❯+|\d+(?:\s+(?:and|&)\s+\d+)?[.)]|\([A-Za-z0-9ivxlcdm]+\)|[A-Za-z][.)])\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    private func cleanListText(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?:\s*[»›≫❯]\s*[\p{L}\d]?\s*){2,}$"#,
            with: "", options: .regularExpression
        ).replacingOccurrences(
            of: #"\s+[»›≫❯]\s*$"#, with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func attachFigureCaptions(in source: [PDFContentBlock]) -> [PDFContentBlock] {
        var blocks = source
        var consumed: Set<Int> = []
        for figureIndex in blocks.indices {
            guard case let .figure(assetID) = blocks[figureIndex].kind else { continue }
            let candidates = blocks.indices.filter { index in
                guard index != figureIndex, abs(index - figureIndex) <= 8,
                      case let .definition(term, _) = blocks[index].kind else { return false }
                let normalized = term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard normalized.range(
                    of: #"^\p{L}[\p{L}\s.\-–—]{0,24}\d+(?:\s*[-–—]\s*\d+)?$"#,
                    options: [.regularExpression, .caseInsensitive]
                ) != nil else { return false }
                let figure = blocks[figureIndex].box, caption = blocks[index].box
                let horizontalGap = max(0, max(figure.minX, caption.minX) - min(figure.maxX, caption.maxX))
                let verticalGap = max(0, max(figure.minY, caption.minY) - min(figure.maxY, caption.maxY))
                return horizontalGap <= 0.14 && verticalGap <= 0.14
            }
            guard let captionIndex = candidates.min(by: { abs($0 - figureIndex) < abs($1 - figureIndex) }),
                  case let .definition(term, description) = blocks[captionIndex].kind else { continue }
            blocks[figureIndex].kind = .captionedFigure(
                assetID: assetID,
                caption: description.isEmpty ? term : "\(term): \(description)"
            )
            consumed.insert(captionIndex)
        }
        return blocks.indices.filter { !consumed.contains($0) }.map { blocks[$0] }
    }

    private func renderTable(_ rows: [[String]], hasHeader: Bool) -> String {
        let rendered = rows.enumerated().map { rowIndex, row in
            let cell = hasHeader && rowIndex == 0 ? "th" : "td"
            let scope = cell == "th" ? " scope=\"col\"" : ""
            return "<tr>" + row.map { "<\(cell)\(scope)>\(inline($0))</\(cell)>" }.joined() + "</tr>"
        }.joined()
        return "<div class=\"table-scroll\"><table><tbody>\(rendered)</tbody></table></div>"
    }

    private func figureIDs(in blocks: [PDFContentBlock]) -> Set<String> {
        Set(blocks.flatMap { block -> [String] in
            if let id = block.kind.assetID { return [id] }
            if case let .aside(_, nested) = block.kind { return Array(figureIDs(in: nested)) }
            return []
        })
    }

    private func assetFilename(_ id: String) -> String {
        let number = Int(id.split(separator: "-").last ?? "0") ?? 0
        return "illustration-\(String(format: "%04d", number)).jpg"
    }

    private func isChapterHeading(_ text: String) -> Bool {
        text.range(of: #"^(?:chapter|глава|розділ|chapitre|kapitel|cap[ií]tulo|capitolo|hoofdstuk|rozdzia[lł]|kapitola|luku)\s+(?:\d+|[ivxlcdm]+)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func normalizedChapterTitle(_ text: String) -> String {
        guard let parts = chapterParts(text) else {
            return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let subtitle = parts.subtitle.replacingOccurrences(of: #"\s*:\s*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "Chapter \(parts.number)\(subtitle.isEmpty ? "" : ": \(subtitle)")"
    }

    private func chapterParts(_ text: String) -> (number: String, subtitle: String)? {
        guard let number = capture(text, #"^Chapter\s+(\d+)"#) else { return nil }
        let subtitle = text.replacingOccurrences(of: #"^Chapter\s+\d+\s*:?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        return (number, subtitle)
    }

    private func isNavigationTitle(_ text: String) -> Bool { isChapterHeading(text) }
    private func isCopyright(_ text: String) -> Bool { text.range(of: #"publication is in copyright|isbn(?:-1[03])?|©\s*\d{4}"#, options: [.regularExpression, .caseInsensitive]) != nil }
    private func isContents(_ text: String) -> Bool { text.range(of: #"(?m)^contents$"#, options: [.regularExpression, .caseInsensitive]) != nil }
    private func isAdvertisement(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).count
        guard words < 160 else { return false }
        let signals = [
            #"\bother titles (?:by|from)\b"#,
            #"\b(?:available|order) (?:now|today|at)\b"#,
            #"\bfor more information\b"#,
            #"\bvisit (?:us |our website )?(?:at )?(?:www\.|https?://)"#,
            #"\blook out for\b"#,
            #"\bcoming soon\b"#,
        ].filter { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }.count
        return signals >= 2
    }
    private func firstHeading(in blocks: [PDFContentBlock]) -> String? { blocks.first { $0.kind == .heading }?.text }

    private func isProbableTitle(_ text: String) -> Bool {
        text.count >= 2 && text.count <= 100 && text.range(of: #"\b(?:university press|publishing|publisher|contents)\b|chapter\s+\d+"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    private func isProbablePersonName(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        return (2...4).contains(words.count) && words.allSatisfy { $0.first?.isUppercase == true } && text.range(of: #"university|press|publishing|publisher|chapter"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    private func cleanFallbackTitle(_ value: String) -> String {
        value.components(separatedBy: " -- ").first?.replacingOccurrences(of: #"[_]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) ?? value
    }
}

private extension PDFBlockKind {
    var isMedia: Bool {
        switch self {
        case .figure, .icon, .captionedFigure, .tableImage, .formula: return true
        default: return false
        }
    }

    var assetID: String? {
        switch self {
        case let .figure(id), let .icon(id), let .captionedFigure(id, _), let .tableImage(id), let .formula(id): return id
        default: return nil
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
