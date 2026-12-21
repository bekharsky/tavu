import Foundation

enum PDFStructuralVocabulary {
    /// Common publishing structure, supplied to OCR as recognition hints. This
    /// is intentionally document-agnostic and multilingual.
    static let ocrCustomWords = [
        "CONTENTS", "Contents", "PREFACE", "Preface", "FOREWORD", "Foreword",
        "INTRODUCTION", "Introduction", "INDEX", "Index", "APPENDIX", "Appendix",
        "BIBLIOGRAPHY", "Bibliography", "ACKNOWLEDGMENTS", "Acknowledgments",
        "ОГЛАВЛЕНИЕ", "СОДЕРЖАНИЕ", "ПРЕДИСЛОВИЕ", "ВВЕДЕНИЕ", "УКАЗАТЕЛЬ",
        "SOMMAIRE", "PRÉFACE", "AVANT-PROPOS", "INTRODUCTION", "INDEX",
        "INHALTSVERZEICHNIS", "VORWORT", "EINLEITUNG", "REGISTER",
        "ÍNDICE", "PRÓLOGO", "INTRODUCCIÓN", "INDICE", "PREFAZIONE",
    ]

    private static let canonicalByKey: [String: String] = {
        Dictionary(ocrCustomWords.map { (key($0), $0.uppercased()) }, uniquingKeysWith: { first, _ in first })
    }()

    /// Selects an exact structural term from OCR alternatives, but only for a
    /// short display line in the normal heading region. Prose occurrences are
    /// deliberately left alone even if a lower-ranked candidate is a keyword.
    static func preferredHeading(from candidates: [String], box: CGRect) -> String? {
        guard box.width < 0.72, box.height >= 0.018, box.midY > 0.52 else { return nil }
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.split(whereSeparator: \.isWhitespace).count <= 3 else { continue }
            if let canonical = canonicalByKey[key(trimmed)] { return canonical }
        }
        return nil
    }

    private static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
            .uppercased()
    }
}

enum PDFSemanticPageRole: Equatable {
    case omitted
    case title
    case copyright
    case contents
    case index
    case preface
    case body
}

/// Classifies page function from layout and document-level continuity. Lexical
/// cues only identify conventional section types; the body/front-matter
/// boundary is driven primarily by density, alignment and typography.
struct PDFPageSemanticClassifier {
    func classify(_ pages: [AnalyzedPDFPage]) -> [PDFSemanticPageRole] {
        var roles: [PDFSemanticPageRole] = []
        var bodySeen = false
        var bodyPageCount = 0
        for page in pages {
            let features = Features(page)
            let previous = roles.last(where: { $0 != .omitted })
            let role: PDFSemanticPageRole

            if features.isBlank || features.isScanProvenance {
                role = .omitted
            } else if features.isCopyright {
                role = .copyright
            } else if features.isContentsHeading || (previous == .contents && features.isContentsContinuation) {
                role = .contents
            } else if features.isIndexHeading || (previous == .index && features.isIndexContinuation) {
                role = .index
            } else if features.isPrefaceHeading || features.isPrefaceRunningHead {
                role = .preface
            } else if features.isTitleLike && (!bodySeen || (bodyPageCount <= 1 && features.isStrongTitleLike)) {
                role = .title
            } else {
                // Ambiguous pages are body pages by default. This conservative
                // fallback prevents novels without explicit chapter headings
                // from being swallowed as front matter.
                role = .body
                bodySeen = true
            }
            roles.append(role)
            if ProcessInfo.processInfo.environment["TAVU_PDF_DIAGNOSTICS"] == "1" {
                print(
                    "PDFROLE page=\(page.physicalPage) role=\(role) lines=\(features.lineCount) words=\(features.wordCount) "
                        + "centered=\(String(format: "%.2f", features.centeredRatio)) uppercase=\(String(format: "%.2f", features.uppercaseRatio)) "
                        + "prose=\(features.proseLineCount) toc=\(features.contentsEntryCount)/\(features.contentsSectionCount) "
                        + "index=\(features.indexEntryCount)/\(features.alphabetHeadingCount) "
                        + "ink=\(String(format: "%.4f", features.inkRatio)) confidence=\(String(format: "%.2f", features.averageConfidence))"
                )
            }
            if role == .body {
                bodyPageCount += 1
            }
        }
        // A damaged or nearly blank leaf can lose all local TOC/index cues.
        // If it is the only interruption between two pages of the same
        // structural run, continuity is stronger evidence than its fallback
        // body label. Never bridge pages containing detected media.
        if roles.count >= 3 {
            for index in 1..<(roles.count - 1)
            where roles[index] == .body || roles[index] == .title {
                guard roles[index - 1] == roles[index + 1],
                      roles[index - 1] == .contents || roles[index - 1] == .index,
                      Features(pages[index]).mediaCount == 0 else { continue }
                roles[index] = roles[index - 1]
            }
        }
        return roles
    }

    private struct Features {
        let text: String
        let lineCount: Int
        let wordCount: Int
        let centeredRatio: Double
        let uppercaseRatio: Double
        let proseLineCount: Int
        let narrativeProseLineCount: Int
        let mediaCount: Int
        let referenceRunCount: Int
        let contentsEntryCount: Int
        let contentsSectionCount: Int
        let indexEntryCount: Int
        let alphabetHeadingCount: Int
        let averageConfidence: Double
        let inkRatio: Double

        init(_ page: AnalyzedPDFPage) {
            let lines = page.sourceLines.isEmpty
                ? page.blocks.compactMap { block in block.text.map { OCRLine(text: $0, confidence: 1, box: block.box) } }
                : page.sourceLines
            text = lines.map(\.text).joined(separator: "\n")
            lineCount = lines.count
            wordCount = text.split(whereSeparator: \.isWhitespace).count
            let nonempty = max(1, lines.count)
            centeredRatio = Double(lines.filter { abs($0.box.midX - 0.5) < 0.13 && $0.box.width < 0.78 }.count) / Double(nonempty)
            uppercaseRatio = Double(lines.filter { line in
                let letters = line.text.filter(\.isLetter)
                return !letters.isEmpty && letters.allSatisfy(\.isUppercase)
            }.count) / Double(nonempty)
            proseLineCount = lines.filter {
                $0.text.split(whereSeparator: \.isWhitespace).count >= 6 && $0.box.width >= 0.32
            }.count
            narrativeProseLineCount = lines.filter { line in
                let letters = line.text.filter(\.isLetter)
                let uppercaseLetters = letters.filter(\.isUppercase).count
                let uppercaseShare = letters.isEmpty ? 0 : Double(uppercaseLetters) / Double(letters.count)
                return line.text.split(whereSeparator: \.isWhitespace).count >= 6
                    && line.box.width >= 0.32 && uppercaseShare < 0.72
            }.count
            mediaCount = page.blocks.filter { block in
                switch block.kind {
                case .figure, .captionedFigure, .tableImage, .formula: true
                default: false
                }
            }.count
            referenceRunCount = Self.matchCount(#"\b\d{1,4}(?:\s*[,;]\s*\d{1,4}){2,}"#, in: text)
            // Count across the full extraction because some PDF text layers
            // collapse several visual TOC rows into one very long source line.
            contentsEntryCount = Self.matchCount(
                #"(?:\.\s*){3,}\s*(?:[ivxlcdm]+|\d{1,4})\b"#, in: text
            )
            contentsSectionCount = Self.matchCount(
                #"\b(?:(?:chapter|part|section|book|appendix)\s+(?:\d+|[ivxlcdm]+)\b|(?:глава|часть|раздел|приложение)\s+(?:\d+|[ivxlcdm]+)\b)"#,
                in: text
            )
            indexEntryCount = lines.filter { Self.looksLikeIndexEntry($0.text) }.count
            alphabetHeadingCount = lines.filter { line in
                line.text.trimmingCharacters(in: .whitespacesAndNewlines).range(
                    of: #"^\p{L}[.:]?$"#, options: .regularExpression
                ) != nil
            }.count
            averageConfidence = lines.isEmpty ? 0 : Double(lines.map(\.confidence).reduce(0, +)) / Double(lines.count)
            inkRatio = page.sourceInkRatio
        }

        var isBlank: Bool {
            let alphanumerics = text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            return alphanumerics == 0
                || (inkRatio < 0.015 && proseLineCount == 0 && (averageConfidence < 0.82 || wordCount < 30))
        }

        var isScanProvenance: Bool {
            contains(#"digitized by|scanned by|digitization (?:funded|sponsored)|archive\.org/details|books\.google\.|scan (?:operator|date)"#)
                && wordCount < 100
        }

        var isCopyright: Bool {
            let copyrightMark = contains(#"\bcopyright\b|©"#)
            let legalSignals = [
                #"all rights reserved"#, #"\bisbn(?:-1[03])?\b"#, #"library of congress"#,
                #"no part of this publication"#, #"permissions? department"#,
                #"manufactured in|printed (?:in|by)"#, #"\bimpressum\b|\bcolophon\b"#,
            ].filter { contains($0) }.count
            let sparseCenteredNotice = copyrightMark && wordCount < 80 && centeredRatio >= 0.45
            let publicationMetadata = legalSignals >= 2 && wordCount < 900
            return sparseCenteredNotice || publicationMetadata
        }

        var isContentsHeading: Bool {
            contains(#"\b(?:table of contents|contents at a glance)\b"#)
                || containsLine(#"contents|оглавление|содержание|sommaire|inhaltsverzeichnis|indice"#)
                || (contentsEntryCount >= 4 && referenceRunCount == 0)
        }

        var isContentsContinuation: Bool {
            let leaderEntries = contentsEntryCount >= 3
            let labeledSections = contentsSectionCount >= 2
                && contentsSectionCount * 4 >= max(4, lineCount)
            return leaderEntries || (labeledSections
                && narrativeProseLineCount < max(6, lineCount / 2))
        }

        var isIndexHeading: Bool {
            let alphabetized = alphabetHeadingCount >= 1
                && indexEntryCount >= 6 && proseLineCount <= 3
            let ultraDenseEntries = indexEntryCount >= 12
                && indexEntryCount * 2 >= max(12, lineCount)
                && proseLineCount <= max(3, lineCount / 20)
            return containsLine(#"(?:general |subject |name |alphabetical )?index|указатель|register"#)
                || contains(#"\bindex\b.{0,120}\b(?:entries|references|numerals|pages)\b"#)
                || alphabetized || ultraDenseEntries
        }

        var isIndexContinuation: Bool {
            let denseReferenceRuns = referenceRunCount >= 3
                && referenceRunCount * 2 >= max(3, proseLineCount)
            let denseEntries = indexEntryCount >= 4
                && indexEntryCount * 5 >= max(5, lineCount)
            // A dense entry page may itself trigger a false illustration or
            // table candidate. Once an index run has started, the entry shape
            // is stronger evidence than that local media false positive.
            return (denseEntries || (mediaCount == 0 && denseReferenceRuns))
                && narrativeProseLineCount < max(8, lineCount / 2)
        }

        var isPrefaceHeading: Bool {
            containsLine(#"preface|foreword|introduction|предисловие|введение|avant-propos|vorwort|prologo|prólogo"#)
        }

        var isPrefaceRunningHead: Bool {
            // Continued introductory leaves commonly carry only a running head
            // plus folio ("Introduction 2"), not a repeated section heading.
            // Recognize the structural form, independent of book title or page
            // number, so the continuation is not split into a body chapter.
            containsLine(#"(?:preface|foreword|introduction|предисловие|введение|avant-propos|vorwort|prologo|prólogo)\s+(?:\d+|[ivxlcdm]+)"#)
        }

        var isTitleLike: Bool {
            let sparse = lineCount <= 28 && wordCount <= 150 && narrativeProseLineCount <= 2
            let displayTypography = centeredRatio >= 0.42 || uppercaseRatio >= 0.35
            // Logos, rules and small ornaments on title leaves are frequently
            // (and harmlessly) proposed as figures. They must not force a
            // sparse display page into body flow, where the decoration would
            // then become a visible EPUB illustration.
            return sparse && displayTypography && mediaCount <= 2
        }

        var isStrongTitleLike: Bool {
            isTitleLike && lineCount >= 2
                && ((centeredRatio >= 0.55 && uppercaseRatio >= 0.35) || uppercaseRatio >= 0.55)
        }

        private func contains(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }

        private func containsLine(_ pattern: String) -> Bool {
            contains(#"(?m)^\s*(?:"# + pattern + #")\s*[.:]?\s*$"#)
        }

        private static func matchCount(_ pattern: String, in text: String) -> Int {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return 0 }
            return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        }

        /// Index pages are usually dominated by short terms ending in one or
        /// more locators. This deliberately recognizes the shape rather than
        /// any book-specific vocabulary, and is only used while an existing
        /// index section is being continued.
        private static func looksLikeIndexEntry(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if trimmed.range(
                of: #"^(?:see|see also|см\.?|siehe|voir|véase)\b"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil {
                return true
            }
            if trimmed.range(
                of: #"^\s*(?:\d{1,4}|[ivxlcdm]+)(?:\s*[-–—,;]\s*(?:\d{1,4}|[ivxlcdm]+))+[.:-]?\s*$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil {
                return true
            }
            guard trimmed.range(of: #"\p{L}"#, options: .regularExpression) != nil else { return false }
            return trimmed.range(
                of: #"(?:[,;:]\s*|\s{2,})(?:\d{1,4}|[ivxlcdm]+)(?:\s*[-–—,;]\s*(?:\d{1,4}|[ivxlcdm]+))*[.:-]?\s*$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }
    }
}
