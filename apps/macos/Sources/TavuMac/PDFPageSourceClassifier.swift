import CoreGraphics
import Foundation

/// Chooses the text path from source evidence rather than from a book or
/// publisher signature. A document may freely mix born-digital pages, scanned
/// inserts and searchable scans; classification is deliberately per page.
struct PDFPageSourceClassifier {
    func classify(lines: [OCRLine], composition: PDFPageComposition) -> PDFPageSourceProfile {
        let score = nativeTextScore(lines)
        let hasUsableNativeText = score >= 0.72
        let hasPageRaster = composition.largestImageCoverage >= 0.72
        let hasNativeDrawing = composition.textOperatorCount > 0 || composition.vectorPaintCount > 0
        let visibleTextOperators = composition.textOperatorCount - composition.invisibleTextOperatorCount
        let textLayerIsMostlyInvisible = composition.invisibleTextOperatorCount >= max(1, visibleTextOperators)

        if hasPageRaster {
            return .init(
                kind: hasUsableNativeText ? .searchableScan : .scanned,
                textStrategy: hasUsableNativeText && !textLayerIsMostlyInvisible ? .native : .ocr,
                nativeTextScore: score,
                composition: composition
            )
        }
        if hasUsableNativeText {
            return .init(
                kind: .bornDigital,
                textStrategy: .native,
                nativeTextScore: score,
                composition: composition
            )
        }
        if composition.imagePaintCount > 0 && !hasNativeDrawing {
            return .init(kind: .imageOnly, textStrategy: .ocr, nativeTextScore: score, composition: composition)
        }
        return .init(
            kind: hasNativeDrawing ? .bornDigital : .unknown,
            textStrategy: .ocr,
            nativeTextScore: score,
            composition: composition
        )
    }

    /// Scores only corruption evidence that is language-independent. Layout
    /// variation, short lines, sidebars and multiple columns are not damage.
    func nativeTextScore(_ lines: [OCRLine]) -> Double {
        let text = lines.map(\.text).joined(separator: " ")
        let scalars = Array(text.unicodeScalars)
        let letterCount = scalars.filter { CharacterSet.letters.contains($0) }.count
        guard !lines.isEmpty, letterCount >= 3, !scalars.isEmpty else { return 0 }

        // Sparse title pages and chapter openers are legitimate native pages.
        // Their shortness reduces certainty but is not itself corruption.
        var score = lines.count >= 2 && letterCount >= 40 ? 1.0 : (letterCount >= 12 ? 0.78 : (letterCount >= 6 ? 0.74 : 0.68))
        let replacementCount = text.filter { $0 == "�" }.count
        if replacementCount > max(1, text.count / 100) { score -= 0.55 }
        if lines.contains(where: { $0.text.range(of: #"\p{L}{24,}"#, options: .regularExpression) != nil }) {
            score -= 0.48
        }
        if hasBrokenUppercaseWordAcrossLines(lines) { score -= 0.42 }
        if hasNonLinguisticSymbolInsideWord(lines) { score -= 0.42 }

        let printable = scalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
                && scalar.properties.generalCategory != .privateUse
                && scalar.properties.generalCategory != .unassigned
        }.count
        if Double(printable) / Double(scalars.count) < 0.985 { score -= 0.35 }
        return max(0, min(1, score))
    }

    private func hasBrokenUppercaseWordAcrossLines(_ lines: [OCRLine]) -> Bool {
        let ordered = lines.sorted { lhs, rhs in
            abs(lhs.box.midY - rhs.box.midY) > 0.01
                ? lhs.box.midY > rhs.box.midY : lhs.box.minX < rhs.box.minX
        }
        return zip(ordered, ordered.dropFirst()).contains { current, next in
            let closeRows = current.box.minY - next.box.maxY < 0.06
            return closeRows
                && current.text.range(of: #"\b\p{Lu}{2,5}-$"#, options: .regularExpression) != nil
                && next.text.range(of: #"^\s*\p{Lu}{3,}"#, options: .regularExpression) != nil
        }
    }

    private func hasNonLinguisticSymbolInsideWord(_ lines: [OCRLine]) -> Bool {
        lines.contains { line in
            let scalars = Array(line.text.unicodeScalars)
            return scalars.indices.contains { index in
                let category = scalars[index].properties.generalCategory
                let before = index > scalars.startIndex && CharacterSet.letters.contains(scalars[index - 1])
                let after = index + 1 < scalars.endIndex && CharacterSet.letters.contains(scalars[index + 1])
                if category == .currencySymbol { return before || after }
                let suspicious = category == .mathSymbol || category == .modifierSymbol
                    || category == .otherSymbol || category == .control || category == .format
                    || category == .privateUse || category == .unassigned
                return suspicious && before && after
            }
        }
    }
}
