import Foundation

/// Output preferences are separate from model inference. Dictionary enrichment
/// can be added to the rendering pipeline without changing sentence alignment.
struct ParallelBookOptions: Codable, Equatable, Sendable {
    enum ReadingBlocks: String, Codable, CaseIterable, Identifiable, Sendable {
        case paragraphs
        case short

        var id: Self { self }
        var title: String { self == .paragraphs ? "Original paragraphs" : "Short blocks" }
        var detail: String {
            self == .paragraphs
                ? "Keep the paragraph lengths of the original edition."
                : "Split prose into matched blocks of about 1–3 sentences. Headings and verse stay together."
        }
    }

    enum FontSize: String, Codable, CaseIterable, Identifiable, Sendable {
        case small
        case regular
        case large
        case extraLarge

        var id: Self { self }
        var title: String {
            switch self {
            case .small: "Small"
            case .regular: "Regular"
            case .large: "Large"
            case .extraLarge: "Extra large"
            }
        }
        var percentage: Int {
            switch self {
            case .small: 90
            case .regular: 100
            case .large: 115
            case .extraLarge: 130
            }
        }
    }

    enum Layout: String, Codable, CaseIterable, Identifiable, Sendable {
        case sequential
        case table

        var id: Self { self }
        var title: String { self == .sequential ? "One after another" : "Two columns" }
        var detail: String {
            self == .sequential
                ? "Each original block is followed by its translation."
                : "A table with the original on the left and translation on the right."
        }
    }

    enum TranslationStyle: String, Codable, CaseIterable, Identifiable, Sendable {
        case subtle
        case equal

        var id: Self { self }
        var title: String { self == .subtle ? "Subtle" : "Equal emphasis" }
        var detail: String {
            self == .subtle
                ? "A smaller, italic translation keeps the original in focus."
                : "Both languages use the same text size and emphasis."
        }
        var stylesheet: String {
            self == .subtle ? "" : ".translation{color:inherit;font-size:1em;font-style:normal}"
        }
    }

    var readingBlocks: ReadingBlocks = .paragraphs
    var translationStyle: TranslationStyle = .subtle
    var fontSize: FontSize = .regular
    var layout: Layout = .sequential

    init(
        readingBlocks: ReadingBlocks = .paragraphs,
        translationStyle: TranslationStyle = .subtle,
        fontSize: FontSize = .regular,
        layout: Layout = .sequential
    ) {
        self.readingBlocks = readingBlocks
        self.translationStyle = translationStyle
        self.fontSize = fontSize
        self.layout = layout
    }

    private enum CodingKeys: String, CodingKey {
        case readingBlocks, translationStyle, fontSize, layout
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        readingBlocks = try values.decodeIfPresent(ReadingBlocks.self, forKey: .readingBlocks) ?? .paragraphs
        translationStyle = try values.decodeIfPresent(TranslationStyle.self, forKey: .translationStyle) ?? .subtle
        fontSize = try values.decodeIfPresent(FontSize.self, forKey: .fontSize) ?? .regular
        layout = try values.decodeIfPresent(Layout.self, forKey: .layout) ?? .sequential
    }

    var stylesheet: String {
        var rules = [translationStyle.stylesheet]
        if fontSize != .regular {
            rules.append("body{font-size:\(fontSize.percentage)%}")
        }
        if layout == .table {
            rules.append("""
            table.parallel-table{border:0;border-collapse:collapse;table-layout:fixed;width:100%;margin:0 0 .9em}
            table.parallel-table>tbody>tr>td{border:0;padding:0 .8em 0 0;width:50%;vertical-align:top;overflow-wrap:break-word;word-wrap:break-word;hyphens:auto}
            table.parallel-table>tbody>tr>td+td{border-left:1px solid #c9d5cc;padding:0 0 0 .8em}
            table.parallel-table>tbody>tr>td>:first-child{margin-top:0}
            table.parallel-table>tbody>tr>td>:last-child{margin-bottom:0}
            """)
        }
        return rules.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: "parallelBookOptions.v1"),
              let options = try? JSONDecoder().decode(Self.self, from: data) else { return .init() }
        return options
    }

    func store() throws {
        let data = try JSONEncoder().encode(self)
        let key = "parallelBookOptions.v1"
        UserDefaults.standard.set(data, forKey: key)
        guard UserDefaults.standard.data(forKey: key) == data else {
            throw NSError(domain: "Tavu.Settings", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Settings could not be saved. Please try again."
            ])
        }
    }
}

/// Small protocol boundaries keep format parsing, semantic alignment and EPUB
/// serialization replaceable without coupling them to the SwiftUI application.
protocol NativeBookParsing {
    func parse(url: URL) throws -> NativeBook
    func parse(url: URL, progress: (Double, String) -> Void) throws -> NativeBook
}

extension NativeBookParsing {
    func parse(url: URL, progress: (Double, String) -> Void) throws -> NativeBook {
        try Task.checkCancellation()
        progress(0, "Opening EPUB…")
        let book = try parse(url: url)
        try Task.checkCancellation()
        progress(1, "EPUB opened.")
        return book
    }
}

protocol NativeBookBuilding {
    func build(book: NativeBook) throws -> Data
}

protocol SentenceEmbeddingProviderLoading: Sendable {
    func load() async throws -> any SentenceEmbeddingProvider
}

extension NativeEPUBParser: NativeBookParsing {}

struct NativeEPUBBookBuilder: NativeBookBuilding {
    func build(book: NativeBook) throws -> Data {
        try NativeEPUBBuilder.build(book: book)
    }
}

struct MLXSentenceEmbeddingProviderLoader: SentenceEmbeddingProviderLoading {
    func load() async throws -> any SentenceEmbeddingProvider {
        try await MLXSentenceEmbeddingProvider.load()
    }
}

struct NativeConversionComponents {
    var bookParser: any NativeBookParsing
    var bookBuilder: any NativeBookBuilding
    var embeddingLoader: any SentenceEmbeddingProviderLoading

    static var production: Self {
        .init(
            bookParser: NativeEPUBParser(),
            bookBuilder: NativeEPUBBookBuilder(),
            embeddingLoader: MLXSentenceEmbeddingProviderLoader()
        )
    }
}
