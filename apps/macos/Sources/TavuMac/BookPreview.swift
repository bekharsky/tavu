import Foundation
import NaturalLanguage

/// The preview is a separate EPUB. Never hide full chapters with CSS or ship
/// their illustrations as unused entries in the smaller archive.
struct BookPreview: Sendable {
    static let wordLimit = 3_000
    let data: Data
    let wordCount: Int

    /// Limit the parsed editions before embedding and alignment. The translation
    /// gets the same fraction of its words as the original.
    static func limitedEditions(source: NativeBook, translation: NativeBook) -> (NativeBook, NativeBook) {
        func count(_ book: NativeBook) -> Int {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.setLanguage(NLLanguage(rawValue: book.language))
            var total = 0
            for chapter in book.chapters {
                for paragraph in chapter.paragraphs {
                    tokenizer.string = paragraph
                    tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { _, _ in
                        total += 1
                        return true
                    }
                }
            }
            return total
        }
        func prefix(_ book: NativeBook, words: Int) -> NativeBook {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.setLanguage(NLLanguage(rawValue: book.language))
            var result = book
            var chapters: [NativeBook.Chapter] = []
            var remaining = words
            for chapter in book.chapters {
                guard remaining > 0 else { break }
                var copy = chapter
                copy.paragraphs = []
                copy.paragraphKinds = []
                copy.paragraphMarkup = []
                copy.bodyHTML = nil
                for (index, paragraph) in chapter.paragraphs.enumerated() {
                    guard remaining > 0 else { break }
                    tokenizer.string = paragraph
                    var end = paragraph.endIndex
                    tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
                        if remaining == 0 { end = range.lowerBound; return false }
                        remaining -= 1
                        return true
                    }
                    copy.paragraphs.append(String(paragraph[..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
                    copy.paragraphKinds.append(chapter.paragraphKinds.indices.contains(index) ? chapter.paragraphKinds[index] : .body)
                    copy.paragraphMarkup.append(end == paragraph.endIndex && chapter.paragraphMarkup.indices.contains(index) ? chapter.paragraphMarkup[index] : nil)
                }
                copy.inlineAssets.removeAll { $0.beforeParagraph >= copy.paragraphs.count }
                if !copy.paragraphs.isEmpty { chapters.append(copy) }
            }
            result.chapters = chapters
            let usedAssets = Set(chapters.flatMap { $0.inlineAssets.map(\.assetID) })
            result.assets.removeAll { !usedAssets.contains($0.id) }
            return result
        }
        let sourceWords = count(source)
        guard sourceWords > wordLimit else { return (source, translation) }
        let translationWords = count(translation)
        let targetLimit = max(1, Int(ceil(Double(translationWords) * Double(wordLimit) / Double(sourceWords))))
        return (prefix(source, words: wordLimit), prefix(translation, words: targetLimit))
    }

    struct Budget {
        private let tokenizer = NLTokenizer(unit: .word)
        private(set) var words = 0

        init(language: String) {
            tokenizer.setLanguage(NLLanguage(rawValue: language))
        }

        mutating func add(_ text: String) {
            guard words <= wordLimit else { return }
            tokenizer.string = text
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { _, _ in
                words += 1
                return words <= wordLimit
            }
        }
    }

    static func excerpt(_ text: String, language: String) -> String {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language))
        tokenizer.string = text
        var count = 0
        var end = text.endIndex
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            count += 1
            if count == wordLimit { end = range.upperBound }
            return count < wordLimit
        }
        return String(text[..<end])
    }

    static func makeBook(from full: NativeBook, chapters: [NativeBook.Chapter],
                         assets: Set<String>) -> NativeBook {
        var book = full
        book.title += " — Preview"
        book.assets.removeAll { !assets.contains($0.id) }
        book.chapters = chapters.filter { !$0.paragraphs.isEmpty }.map { chapter in
            var copy = chapter
            // A note target in the cut chapter might be beyond the preview.
            copy.bodyHTML = chapter.paragraphs.joined()
                .replacingOccurrences(of: ##" href="#[^"]*""##, with: "", options: .regularExpression)
            copy.paragraphs.removeAll()
            return copy
        }
        return book
    }
}
