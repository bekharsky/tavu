import Foundation

/// Decodes short OCR tokens only in positions where document structure expects
/// a number. The scoring deliberately favours digits without applying global
/// text replacements that could corrupt ordinary prose.
enum PDFNumericHeuristics {
    enum Marker: Equatable {
        case single(Int)
        case group([Int])

        var first: Int {
            switch self {
            case let .single(value): value
            case let .group(values): values[0]
            }
        }
    }

    struct LeadingMarker: Equatable {
        let marker: Marker
        let printed: String
    }

    private struct Substitution {
        let digit: Character
        let cost: Double
        let strong: Bool
    }

    static func normalizedLeadingMarker(in text: String) -> String? {
        guard let parsed = leadingMarker(in: text), case let .single(number) = parsed.marker else { return nil }
        return replacingLeadingMarker(in: text, with: number)
    }

    /// A deliberately broader decoder for a position already proven to be a
    /// numbered sequence by neighbouring markers. Unlike `leadingMarker`, this
    /// may interpret an all-letter OCR token such as `lig.` as 119. Callers must
    /// never use it without sequence context.
    static func candidateLeadingMarker(in text: String) -> LeadingMarker? {
        if let marker = leadingMarker(in: text) { return marker }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let punctuation = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        let after = trimmed.index(after: punctuation)
        guard after < trimmed.endIndex, trimmed[after].isWhitespace else { return nil }
        let body = String(trimmed[..<punctuation]).replacingOccurrences(
            of: #"^[|!]+\s*"#, with: "", options: .regularExpression
        )
        guard (1...4).contains(body.count),
              body.allSatisfy({ $0.isLetter || "|!".contains($0) }),
              let value = decodeToken(body, allowGlyphOnly: true, contextual: true) else { return nil }
        return .init(marker: .single(value), printed: String(trimmed[...punctuation]))
    }

    static func normalizedCandidateLeadingMarker(in text: String) -> String? {
        guard let parsed = candidateLeadingMarker(in: text), case let .single(number) = parsed.marker else { return nil }
        return replacingLeadingMarker(in: text, with: number)
    }

    private static func replacingLeadingMarker(in text: String, with number: Int) -> String? {
        let leading = text.prefix(while: { $0.isWhitespace })
        let trimmed = text.dropFirst(leading.count)
        guard let punctuation = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        return String(leading) + String(number) + trimmed[punctuation...]
    }

    static func leadingMarker(in text: String) -> LeadingMarker? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let punctuation = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        let after = trimmed.index(after: punctuation)
        guard after < trimmed.endIndex, trimmed[after].isWhitespace else { return nil }
        let body = String(trimmed[..<punctuation]).replacingOccurrences(
            of: #"^[|!]+\s*"#, with: "", options: .regularExpression
        )
        guard body.count <= 48 else { return nil }

        let rawTokens = body.components(separatedBy: CharacterSet.decimalDigits.inverted)
            .filter { !$0.isEmpty }
        if rawTokens.count >= 2, isRangeSyntax(body),
           rawTokens.allSatisfy({ Int($0) != nil }) {
            let values = rawTokens.compactMap(Int.init)
            return .init(marker: .group(values), printed: String(trimmed[...punctuation]))
        }
        guard !body.contains(","), body.range(of: #"\b(?:and|&)\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
              let value = decodeToken(body, allowGlyphOnly: true) else { return nil }
        return .init(marker: .single(value), printed: String(trimmed[...punctuation]))
    }

    static func isolatedNumber(in text: String) -> Int? {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4).contains(token.count) else { return nil }
        return decodeToken(token, allowGlyphOnly: true)
    }

    /// In an index/reference-list context, a short token containing at least
    /// one real digit is overwhelmingly likely to be numeric. Correct the same
    /// glyph confusions used for list markers without touching ordinary prose.
    static func normalizedReferenceTokens(in text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<!\p{L})[0-9OoОоIiLlІіıSs]{1,4}(?!\p{L})"#
        ) else { return text }
        let ns = text as NSString
        var value = text
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let token = ns.substring(with: match.range)
            guard token.contains(where: \.isNumber),
                  let number = decodeToken(token, allowGlyphOnly: false),
                  let range = Range(match.range, in: value) else { continue }
            value.replaceSubrange(range, with: String(number))
        }
        return value
    }

    static func isLikelyWrappedReference(_ number: Int, after previous: Int, before next: Int) -> Bool {
        number <= previous && next == previous + 1
    }

    static func isDenseRun(_ numbers: [Int], minimumCoverage: Double = 0.70) -> Bool {
        guard numbers.count >= 4, Set(numbers).count == numbers.count,
              let first = numbers.min(), let last = numbers.max() else { return false }
        return Double(numbers.count) / Double(max(1, last - first + 1)) >= minimumCoverage
    }

    private static func decodeToken(_ token: String, allowGlyphOnly: Bool, contextual: Bool = false) -> Int? {
        guard (1...4).contains(token.count) else { return nil }
        var output = ""
        var cost = 0.0
        var actualDigits = 0
        var allStrong = true
        for character in token {
            if character.isNumber {
                output.append(character)
                actualDigits += 1
                continue
            }
            guard let substitution = substitution(for: character) else { return nil }
            output.append(substitution.digit)
            cost += substitution.cost
            allStrong = allStrong && substitution.strong
        }
        // Pure glyph tokens are accepted only for the very strong 0/1 shapes
        // and remain short (I, II, O). Ambiguous letters need a real digit as
        // an anchor, so `1S` may be 15 but a prose list item `S.` stays a letter.
        guard actualDigits > 0 || (allowGlyphOnly && (contextual || (allStrong && token.count <= 2))) else { return nil }
        let allowedCost = contextual ? 0.75 : (actualDigits > 0 ? 0.65 : 0.22)
        guard cost <= allowedCost else { return nil }
        guard let value = Int(output), value > 0 else { return nil }
        return value
    }

    private static func substitution(for character: Character) -> Substitution? {
        switch character {
        case "O", "o", "О", "о": .init(digit: "0", cost: 0.08, strong: true)
        case "I", "i", "l", "L", "|", "!", "І", "і", "ı": .init(digit: "1", cost: 0.08, strong: true)
        case "Z", "z": .init(digit: "2", cost: 0.28, strong: false)
        case "S", "s": .init(digit: "5", cost: 0.28, strong: false)
        case "G": .init(digit: "6", cost: 0.32, strong: false)
        case "g", "q": .init(digit: "9", cost: 0.32, strong: false)
        case "B": .init(digit: "8", cost: 0.28, strong: false)
        default: nil
        }
    }

    private static func isRangeSyntax(_ body: String) -> Bool {
        let residue = body
            .replacingOccurrences(of: #"\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\band\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"[\s,&]+"#, with: "", options: .regularExpression)
        return residue.isEmpty
    }
}
