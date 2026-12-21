import Foundation

struct NativeBook {
    struct Chapter {
        enum ParagraphKind: Hashable {
            case body
            case heading
            case tableOfContentsEntry
            case dedication
            case centered
            case frontMatter
        }

        struct InlineAsset {
            var beforeParagraph: Int
            var assetID: String
            var alt: String
        }
        var title: String
        var paragraphs: [String]
        var paragraphKinds: [ParagraphKind] = []
        var paragraphMarkup: [String?] = []
        var bodyHTML: String? = nil
        var includeInNavigation = true
        var inlineAssets: [InlineAsset] = []
        var containsParallelPairs = false
        var isFrontMatter = false
    }
    struct Asset {
        var id: String
        var href: String
        var mediaType: String
        var data: Data
    }
    var title: String
    var author: String?
    var language: String
    var chapters: [Chapter]
    var coverJPEG: Data? = nil
    var coverAsset: Asset? = nil
    var publisher: String? = nil
    var assets: [Asset] = []
    var additionalStylesheet = ""
    var translationLanguage: String? = nil
}

struct NativeEPUBParser {
    func parse(url: URL) throws -> NativeBook {
        try parse(url: url, progress: { _, _ in })
    }

    func parse(url: URL, progress: (Double, String) -> Void) throws -> NativeBook {
        try Task.checkCancellation()
        progress(0, "Opening EPUB…")
        let zip = try ZipArchiveReader(data: Data(contentsOf: url))
        let container = try XMLTreeDocument.parse(try zip.read("META-INF/container.xml"), label: "container.xml")
        guard let opfPath = container.firstDescendant(named: "rootfile")?.attribute("full-path") else {
            throw ZipError.invalidArchive("package document is missing")
        }
        let opf = try XMLTreeDocument.parse(try zip.read(opfPath), label: "package document")
        let parsedTitle = opf.firstDescendant(named: "title")?.normalizedText ?? ""
        let title = parsedTitle.isEmpty ? url.deletingPathExtension().lastPathComponent : parsedTitle
        let parsedAuthor = opf.firstDescendant(named: "creator")?.normalizedText ?? ""
        let author = parsedAuthor.isEmpty ? nil : parsedAuthor
        let parsedLanguage = opf.firstDescendant(named: "language")?.normalizedText ?? ""
        let language = parsedLanguage.isEmpty ? "und" : parsedLanguage
        let directory = (opfPath as NSString).deletingLastPathComponent
        struct ManifestItem {
            let id: String
            let href: String
            let path: String
            let mediaType: String
            let properties: String
        }
        let manifests = opf.firstDescendant(named: "manifest")?.descendants(named: "item").compactMap { node -> ManifestItem? in
            guard let id = node.attribute("id"), let href = node.attribute("href") else { return nil }
            return ManifestItem(
                id: id,
                href: href,
                path: resolve(directory: directory, href: href),
                mediaType: node.attribute("media-type") ?? "application/octet-stream",
                properties: node.attribute("properties") ?? ""
            )
        } ?? []
        var byID: [String: ManifestItem] = [:]
        for item in manifests {
            guard byID.updateValue(item, forKey: item.id) == nil else {
                throw ZipError.invalidArchive("duplicate item identifier in the EPUB manifest")
            }
        }
        let parsedPublisher = opf.firstDescendant(named: "publisher")?.normalizedText ?? ""
        let publisher = parsedPublisher.isEmpty ? nil : parsedPublisher
        let coverID = manifests.first(where: { $0.properties.split(separator: " ").contains("cover-image") })?.id
            ?? opf.descendants(named: "meta").first(where: { $0.attribute("name")?.lowercased() == "cover" })?.attribute("content")
        let imageItems = manifests.filter { $0.mediaType.hasPrefix("image/") }
        var assets: [NativeBook.Asset] = []
        var assetBySourcePath: [String: NativeBook.Asset] = [:]
        var coverAsset: NativeBook.Asset?
        progress(0.02, "Reading metadata…")
        for (index, item) in imageItems.enumerated() {
            try Task.checkCancellation()
            progress(0.02 + 0.08 * Double(index) / Double(imageItems.count), "Illustration \(index + 1) of \(imageItems.count)…")
            guard zip.entries[item.path] != nil, let data = try? zip.read(item.path) else { continue }
            let ext = (item.href as NSString).pathExtension.lowercased()
            let safeExtension = ext.isEmpty ? extensionForMediaType(item.mediaType) : ext
            let asset = NativeBook.Asset(
                id: "source-image-\(index + 1)",
                href: "images/source-image-\(index + 1).\(safeExtension)",
                mediaType: item.mediaType,
                data: data
            )
            assetBySourcePath[item.path] = asset
            if item.id == coverID { coverAsset = asset } else { assets.append(asset) }
        }

        var navigationTitles: [String: String] = [:]
        if let navItem = manifests.first(where: { $0.properties.split(separator: " ").contains("nav") }),
           zip.entries[navItem.path] != nil,
           let navDocument = try? XMLTreeDocument.parse(try zip.read(navItem.path), label: "navigation document") {
            let navDirectory = (navItem.path as NSString).deletingLastPathComponent
            for anchor in navDocument.descendants(named: "a") {
                guard let href = anchor.attribute("href") else { continue }
                let label = anchor.normalizedText
                let path = resolve(directory: navDirectory, href: href.components(separatedBy: "#")[0])
                if !label.isEmpty, navigationTitles[path] == nil { navigationTitles[path] = label }
            }
        } else if let ncxItem = manifests.first(where: { $0.mediaType == "application/x-dtbncx+xml" }),
                  zip.entries[ncxItem.path] != nil,
                  let ncx = try? XMLTreeDocument.parse(try zip.read(ncxItem.path), label: "NCX navigation") {
            let ncxDirectory = (ncxItem.path as NSString).deletingLastPathComponent
            for point in ncx.descendants(named: "navpoint") {
                guard let href = point.firstDescendant(named: "content")?.attribute("src") else { continue }
                let label = point.firstDescendant(named: "navlabel")?.normalizedText ?? ""
                let path = resolve(directory: ncxDirectory, href: href.components(separatedBy: "#")[0])
                if !label.isEmpty, navigationTitles[path] == nil { navigationTitles[path] = label }
            }
        }
        let spine = opf.firstDescendant(named: "spine")?.descendants(named: "itemref").compactMap { $0.attribute("idref") } ?? []
        let chapterItems = spine.compactMap { id -> ManifestItem? in
            guard let item = byID[id], item.mediaType == "application/xhtml+xml", zip.entries[item.path] != nil else { return nil }
            return item
        }
        let totalBytes = max(1, chapterItems.reduce(0) { $0 + (zip.entries[$1.path]?.size ?? 0) })
        var completedBytes = 0
        var chapters: [NativeBook.Chapter] = []
        // EPUBs often express bold and italic with a class instead of <strong>
        // or <em>. Read only typography from their stylesheets.
        let stylesheets = manifests.filter { $0.mediaType == "text/css" }
        let typography = stylesheets.compactMap { try? zip.read($0.path) }
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        let typographyRules = Self.typographyRules(typography)
        for (index, item) in chapterItems.enumerated() {
            try Task.checkCancellation()
            let message = "Chapter \(index + 1) of \(chapterItems.count)…"
            progress(0.1 + 0.9 * Double(completedBytes) / Double(totalBytes), message)
            let xhtml = String(decoding: try zip.read(item.path), as: UTF8.self)
            if let chapter = parseChapter(
                xhtml,
                path: item.path,
                bookTitle: title,
                navigationTitle: navigationTitles[item.path],
                assetBySourcePath: assetBySourcePath,
                typographyRules: typographyRules
            ) {
                chapters.append(chapter)
            }
            completedBytes += zip.entries[item.path]?.size ?? 0
            progress(0.1 + 0.9 * Double(completedBytes) / Double(totalBytes), message)
        }
        try Task.checkCancellation()
        guard !chapters.isEmpty else { throw ZipError.invalidArchive("spine is empty") }
        progress(1, "EPUB opened.")
        return NativeBook(
            title: title,
            author: author,
            language: language,
            chapters: chapters,
            coverAsset: coverAsset,
            publisher: publisher,
            assets: assets
        )
    }

    private func parseChapter(
        _ html: String,
        path: String,
        bookTitle: String,
        navigationTitle: String?,
        assetBySourcePath: [String: NativeBook.Asset],
        typographyRules: [String: [String]]
    ) -> NativeBook.Chapter? {
        let withoutNoise = html
            .replacingOccurrences(of: #"<script\b[\s\S]*?</script>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<style\b[\s\S]*?</style>"#, with: "", options: [.regularExpression, .caseInsensitive])
        let tree = try? XMLTreeDocument.parseXHTML(withoutNoise, label: path)
        let structured = tree.flatMap { parseStructuredChapter($0, path: path, bookTitle: bookTitle, assetBySourcePath: assetBySourcePath, typographyRules: typographyRules) }
        let heading = structured?.heading
            ?? captures(withoutNoise, #"<h[1-3]\b[^>]*>([\s\S]*?)</h[1-3]>"#).map(cleanHTML).first { !$0.isEmpty }
        let flowBlocks = structured == nil ? htmlFlowBlocks(withoutNoise) : []
        var paragraphs: [String] = []
        var paragraphKinds: [NativeBook.Chapter.ParagraphKind] = []
        var paragraphMarkup: [String?] = []
        if let structured {
            paragraphs = structured.paragraphs
            paragraphKinds = structured.kinds
            paragraphMarkup = structured.markup.map(Optional.some)
        } else {
            for block in flowBlocks {
                let text = cleanHTML(block.body)
                guard !text.isEmpty else { continue }
                paragraphs.append(text)
                paragraphKinds.append(paragraphKind(tag: block.tag, attributes: block.attributes))
                paragraphMarkup.append(nil)
            }
        }
        if paragraphs.isEmpty {
            let body = capture(withoutNoise, #"<body\b[^>]*>([\s\S]*?)</body>"#).map(cleanHTML) ?? ""
            paragraphs = body.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            paragraphKinds = Array(repeating: .body, count: paragraphs.count)
            paragraphMarkup = Array(repeating: nil, count: paragraphs.count)
        }
        let chapterDirectory = (path as NSString).deletingLastPathComponent
        let imagePattern = #"<(?:img|image)\b([^>]*)/?>"#
        var inlineAssets = structured?.assets ?? []
        if structured == nil, let regex = try? NSRegularExpression(pattern: imagePattern, options: [.caseInsensitive]) {
            let ns = withoutNoise as NSString
            for match in regex.matches(in: withoutNoise, range: NSRange(location: 0, length: ns.length)) {
                let attrs = ns.substring(with: match.range(at: 1))
                guard let href = capture(attrs, #"(?:src|xlink:href)\s*=\s*["']([^"']+)["']"#) else { continue }
                let sourcePath = resolve(directory: chapterDirectory, href: decodeXML(href).components(separatedBy: "#")[0])
                guard let asset = assetBySourcePath[sourcePath] else { continue }
                let before = flowBlocks.filter { $0.range.location < match.range.location }.count
                let alt = capture(attrs, #"\balt\s*=\s*["']([^"']*)["']"#).map(decodeXML) ?? "Illustration"
                if !inlineAssets.contains(where: { $0.assetID == asset.id && $0.beforeParagraph == before }) {
                    inlineAssets.append(.init(beforeParagraph: before, assetID: asset.id, alt: alt))
                }
            }
        }
        guard !paragraphs.isEmpty || !inlineAssets.isEmpty else { return nil }
        return .init(
            title: navigationTitle ?? heading ?? "",
            paragraphs: paragraphs,
            paragraphKinds: paragraphKinds,
            paragraphMarkup: paragraphMarkup,
            includeInNavigation: navigationTitle != nil || heading != nil,
            inlineAssets: inlineAssets,
            containsParallelPairs: structured?.containsParallelPairs ?? false,
            isFrontMatter: isFrontMatter(tree, path: path)
        )
    }

    private func isFrontMatter(_ tree: XMLTreeNode?, path: String) -> Bool {
        let roles: Set<String> = ["cover", "titlepage", "halftitlepage", "copyright-page", "copyright",
                                  "toc", "contents", "dedication", "frontmatter", "imprint", "colophon"]
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        if roles.contains(stem) { return true }
        guard let body = tree?.firstDescendant(named: "body") else { return false }
        func marked(_ node: XMLTreeNode) -> Bool {
            let tokens = (node.attribute("type") ?? "").lowercased().split(whereSeparator: { $0.isWhitespace })
            return tokens.contains { roles.contains(String($0)) }
        }
        let children = body.childElements
        return marked(body) || (!children.isEmpty && children.allSatisfy(marked))
    }

    private struct StructuredChapter {
        var containsParallelPairs: Bool
        var heading: String?
        var paragraphs: [String]
        var kinds: [NativeBook.Chapter.ParagraphKind]
        var markup: [String]
        var assets: [NativeBook.Chapter.InlineAsset]
    }

    private struct StructuredBlock {
        var node: XMLTreeNode
        var replacementTag: String?
        var prefix: String
    }

    private func parseStructuredChapter(
        _ document: XMLTreeNode,
        path: String,
        bookTitle: String,
        assetBySourcePath: [String: NativeBook.Asset],
        typographyRules: [String: [String]]
    ) -> StructuredChapter? {
        guard let body = document.firstDescendant(named: "body") else { return nil }
        var blocks: [StructuredBlock] = []
        var imageNodes: [(before: Int, node: XMLTreeNode)] = []
        collectStructuredContent(body, blocks: &blocks, images: &imageNodes)

        var paragraphs: [String] = []
        var kinds: [NativeBook.Chapter.ParagraphKind] = []
        var markup: [String] = []
        var blockIndexMap: [Int: Int] = [:]
        var inContents = false
        var titleArea = false
        let gutenberg = body.firstDescendant(named: "header")?.attribute("id") == "pg-header"
        for (index, block) in blocks.enumerated() {
            let text = ([block.prefix, block.node.normalizedText].filter { !$0.isEmpty }).joined(separator: " ")
            guard !text.isEmpty, !(gutenberg && text.hasPrefix("Produced by ")) else { continue }
            let kind = paragraphKind(tag: block.replacementTag ?? block.node.name, attributes: serializedClassAttributes(block.node))
            if isContentsHeading(text) {
                inContents = true
                titleArea = false
            } else if kind == .heading {
                inContents = false
                titleArea = text.caseInsensitiveCompare(bookTitle) == .orderedSame
            }
            blockIndexMap[index] = paragraphs.count
            paragraphs.append(text)
            kinds.append(inContents ? .tableOfContentsEntry : titleArea && kind != .heading ? .frontMatter : kind)
            markup.append(sanitizedMarkup(block.node, replacementTag: block.replacementTag, prefix: block.prefix, typographyRules: typographyRules))
        }
        guard !paragraphs.isEmpty || !imageNodes.isEmpty else { return nil }

        let chapterDirectory = (path as NSString).deletingLastPathComponent
        var assets: [NativeBook.Chapter.InlineAsset] = []
        for image in imageNodes {
            guard let href = image.node.attribute("src") ?? image.node.attribute("href") else { continue }
            let sourcePath = resolve(directory: chapterDirectory, href: href.components(separatedBy: "#")[0])
            guard let asset = assetBySourcePath[sourcePath] else { continue }
            let before = blockIndexMap[image.before]
                ?? blockIndexMap.keys.sorted().first(where: { $0 >= image.before }).flatMap { blockIndexMap[$0] }
                ?? paragraphs.count
            let rawAlt = image.node.attribute("alt")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let alt = rawAlt.isEmpty ? "Illustration" : rawAlt
            if !assets.contains(where: { $0.assetID == asset.id && $0.beforeParagraph == before }) {
                assets.append(.init(beforeParagraph: before, assetID: asset.id, alt: alt))
            }
        }
        let heading = zip(paragraphs, kinds).first(where: { $0.1 == .heading })?.0
        // Both layouts emit pair wrappers directly under <body>. Older Sovinto
        // exports only declared the original language in the package metadata.
        let containsParallelPairs = body.childElements.contains { node in
            guard node.name == "div" || node.name == "table",
                  let id = node.attribute("id"),
                  id.hasPrefix("tavu-pair-") || id.hasPrefix("razvorot-pair-") || id.hasPrefix("sovinto-pair-") else { return false }
            return node.attribute("class")?.split(whereSeparator: { $0.isWhitespace }).contains("pair") == true
        }
        return .init(containsParallelPairs: containsParallelPairs, heading: heading, paragraphs: paragraphs,
                     kinds: kinds, markup: markup, assets: assets)
    }

    private func collectStructuredContent(
        _ node: XMLTreeNode,
        blocks: inout [StructuredBlock],
        images: inout [(before: Int, node: XMLTreeNode)]
    ) {
        if ["pg-header", "pg-footer"].contains(node.attribute("id") ?? "") { return }
        if node.name == "img" || node.name == "image" {
            images.append((blocks.count, node))
            return
        }
        if node.name == "ul" || node.name == "ol" {
            var item = 0
            for child in node.childElements {
                if child.name == "li" {
                    item += 1
                    scanImages(child, before: blocks.count, images: &images)
                    blocks.append(.init(node: child, replacementTag: "p", prefix: node.name == "ol" ? "\(item)." : "•"))
                } else {
                    collectStructuredContent(child, blocks: &blocks, images: &images)
                }
            }
            return
        }
        let blockNames = Set(["h1", "h2", "h3", "h4", "h5", "h6", "p", "blockquote", "pre", "table", "figcaption", "dt", "dd"])
        if blockNames.contains(node.name) {
            scanImages(node, before: blocks.count, images: &images)
            let replacement: String?
            switch node.name {
            case "figcaption", "dt", "dd": replacement = "p"
            default: replacement = nil
            }
            blocks.append(.init(node: node, replacementTag: replacement, prefix: ""))
            return
        }
        for child in node.childElements {
            collectStructuredContent(child, blocks: &blocks, images: &images)
        }
    }

    private func scanImages(
        _ node: XMLTreeNode,
        before: Int,
        images: inout [(before: Int, node: XMLTreeNode)]
    ) {
        for image in node.descendants(named: "img") + node.descendants(named: "image") {
            images.append((before, image))
        }
    }

    private func serializedClassAttributes(_ node: XMLTreeNode) -> String {
        node.attribute("class").map { " class=\"\(escapeXML($0))\"" } ?? ""
    }

    private static func typographyRules(_ css: String) -> [String: [String]] {
        let clean = css.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        var result: [String: [String]] = [:]
        // Support simple class selectors commonly used in EPUBs. Only the
        // typography whitelist in sanitizedAttributes can reach the output.
        for rule in clean.components(separatedBy: "}") {
            let parts = rule.components(separatedBy: "{")
            guard parts.count == 2 else { continue }
            for selector in parts[0].components(separatedBy: ",") {
                let name = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                guard name.range(of: #"^\.[a-zA-Z_][\w-]*$"#, options: .regularExpression) != nil else { continue }
                result[String(name.dropFirst()), default: []].append(parts[1])
            }
        }
        return result
    }

    private func sanitizedMarkup(_ node: XMLTreeNode, replacementTag: String?, prefix: String,
                                 typographyRules: [String: [String]]) -> String {
        let sourceTag = replacementTag ?? node.name
        let tag = sourceTag
        let kind = paragraphKind(tag: sourceTag, attributes: serializedClassAttributes(node))
        let semanticClass: String?
        switch kind {
        case .tableOfContentsEntry: semanticClass = "toc-entry"
        case .dedication: semanticClass = "dedication"
        case .centered: semanticClass = "centered"
        default: semanticClass = nil
        }
        let attributes = sanitizedAttributes(node, tag: tag, classOverride: semanticClass, typographyRules: typographyRules)
        let marker = prefix.isEmpty ? "" : "<span class=\"list-marker\">\(escapeXML(prefix))</span> "
        let content = marker + node.content.map { sanitizedContent($0, typographyRules: typographyRules) }.joined()
        return "<\(tag)\(attributes)>\(content)</\(tag)>"
    }

    private func sanitizedContent(_ content: XMLTreeNode.Content, typographyRules: [String: [String]]) -> String {
        switch content {
        case .text(let text): return escapeXML(text)
        case .element(let node):
            if ["img", "image", "script", "style"].contains(node.name) { return "" }
            if node.name == "br" { return "<br/>" }
            let allowed = Set([
                "a", "abbr", "b", "bdi", "bdo", "caption", "cite", "code", "col", "colgroup", "em", "i", "kbd", "mark", "q",
                "rp", "rt", "ruby", "s", "samp", "small", "span", "strong", "sub", "sup", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "u", "var"
            ])
            let children = node.content.map { sanitizedContent($0, typographyRules: typographyRules) }.joined()
            guard allowed.contains(node.name) else { return children }
            return "<\(node.name)\(sanitizedAttributes(node, tag: node.name, typographyRules: typographyRules))>\(children)</\(node.name)>"
        }
    }

    private func sanitizedAttributes(_ node: XMLTreeNode, tag: String, classOverride: String? = nil,
                                     typographyRules: [String: [String]]) -> String {
        var output: [String] = []
        for name in ["id", "lang", "title", "colspan", "rowspan", "scope"] {
            if let value = node.attribute(name), !value.isEmpty {
                output.append("\(name)=\"\(escapeXML(value))\"")
            }
        }
        if let className = classOverride ?? node.attribute("class"), !className.isEmpty {
            output.append("class=\"\(escapeXML(className))\"")
        }
        // Keep typography from inline EPUB styles without importing URLs,
        // positioning, scripts or other active content from the source.
        let classes = (node.attribute("class") ?? "").lowercased().split(whereSeparator: { $0.isWhitespace })
        var typography: [String] = []
        if classes.contains(where: { ["bold", "boldface", "strong", "b"].contains(String($0)) }) {
            typography.append("font-weight:bold")
        }
        if classes.contains(where: { ["italic", "italics", "emphasis", "em", "i"].contains(String($0)) }) {
            typography.append("font-style:italic")
        }
        let sourceClasses = (node.attribute("class") ?? "").split(whereSeparator: { $0.isWhitespace })
        let styles = sourceClasses.flatMap { typographyRules[String($0)] ?? [] } + [node.attribute("style") ?? ""]
        for style in styles {
            let declarations = style.split(separator: ";").compactMap { declaration -> String? in
                let parts = declaration.split(separator: ":", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                guard parts.count == 2 else { return nil }
                let value = parts[1].replacingOccurrences(of: #"\s*!important\s*$"#, with: "", options: .regularExpression)
                let allowed: [String: String] = [
                    "font-weight": #"^(normal|bold|bolder|lighter|[1-9]00)$"#,
                    "font-style": #"^(normal|italic|oblique)$"#,
                    "font-variant": #"^(normal|small-caps)$"#,
                    "font-size": #"^(?:[0-9]{1,3}(?:\.[0-9]{1,2})?(?:em|rem|%|pt|px)|small|large|x-large|xx-large|smaller|larger)$"#,
                    "text-indent": #"^(?:0|[0-9]{1,2}(?:\.[0-9]{1,2})?(?:em|rem|%|pt|px))$"#,
                    "text-decoration": #"^(none|underline|line-through|overline)$"#,
                    "text-align": #"^(start|end|left|right|center|justify)$"#
                ]
                guard let pattern = allowed[parts[0]], value.range(of: pattern, options: .regularExpression) != nil else { return nil }
                return "\(parts[0]):\(value)"
            }
            typography.append(contentsOf: declarations)
        }
        if !typography.isEmpty { output.append("style=\"\(escapeXML(typography.joined(separator: ";")))\"") }
        if tag == "a", let href = node.attribute("href"), href.hasPrefix("#") {
            output.append("href=\"\(escapeXML(href))\"")
        }
        return output.isEmpty ? "" : " " + output.joined(separator: " ")
    }
}

private func htmlFlowBlocks(_ html: String) -> [(tag: String, attributes: String, body: String, range: NSRange)] {
    let pattern = #"<(h[1-6]|p|li|blockquote)\b([^>]*)>([\s\S]*?)</\1>"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = html as NSString
    return regex.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap { match in
        guard match.numberOfRanges >= 4,
              match.range(at: 1).location != NSNotFound,
              match.range(at: 2).location != NSNotFound,
              match.range(at: 3).location != NSNotFound else { return nil }
        return (
            ns.substring(with: match.range(at: 1)).lowercased(),
            ns.substring(with: match.range(at: 2)),
            ns.substring(with: match.range(at: 3)),
            match.range
        )
    }
}

private func isContentsHeading(_ text: String) -> Bool {
    let normalized = text.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
    return ["contents", "table of contents", "sommaire", "table des matières",
            "índice", "indice", "inhalt", "inhaltsverzeichnis", "оглавление",
            "содержание", "sisällys", "sisällysluettelo", "目次"].contains(normalized)
}

private func paragraphKind(tag: String, attributes: String) -> NativeBook.Chapter.ParagraphKind {
    if tag.hasPrefix("h") { return .heading }
    let classes = (capture(attributes, #"\bclass\s*=\s*["']([^"']+)["']"#) ?? "")
        .lowercased()
        .split(whereSeparator: { $0.isWhitespace })
    if classes.contains(where: { ["fronthead", "chapnum", "chaptitle", "chapter-title"].contains(String($0)) }) {
        return .heading
    }
    if classes.contains(where: { ["toc", "contents", "tocentry", "toc-entry"].contains(String($0)) }) {
        return .tableOfContentsEntry
    }
    if classes.contains(where: { String($0).contains("dedication") }) { return .dedication }
    if classes.contains(where: { String($0).contains("center") }) { return .centered }
    return .body
}

private func extensionForMediaType(_ mediaType: String) -> String {
    switch mediaType.lowercased() {
    case "image/png": "png"
    case "image/gif": "gif"
    case "image/svg+xml": "svg"
    case "image/webp": "webp"
    default: "jpg"
    }
}

enum NativeEPUBBuilder {
    static func build(book: NativeBook) throws -> Data {
        let css = """
        body{font-family:serif;line-height:1.55;margin:5%;orphans:2;widows:2}
        h1,h2,h3{break-after:avoid-page;line-height:1.18;page-break-after:avoid}
        h1.chapter-title{margin:0 0 2.5em}
        h1.chapter-title .chapter-number{font-style:normal;font-weight:400;margin-right:.7em}
        h1.chapter-title em{font-weight:400}
        p{margin:.25em 0;text-indent:1.2em}
        h1+p,h2+p,h3+p,.no-indent,.title-page p,.copyright-page p{ text-indent:0}
        ul,ol{box-sizing:border-box;margin:1em 0;padding-inline-start:3em}li{break-inside:avoid;margin:.2em 0}
        img{display:block;height:auto;margin:1.4em auto;max-width:100%}
        figure{-webkit-column-break-inside:avoid;break-inside:avoid-page;margin:1.5em 0;page-break-inside:avoid}h1+figure,h2+figure,h3+figure{break-before:avoid-page;page-break-before:avoid}figcaption{font-size:.9em;font-style:italic;text-align:center}
        .semantic-icon{margin:.75em 0 .25em;text-align:start}.semantic-icon img{display:block;height:auto;margin:0;max-height:5.5em;max-width:5.5em;width:auto}
        .icon-callout{align-items:start;break-inside:avoid-page;display:grid;gap:.7em;grid-template-columns:minmax(3.2em,5em) minmax(0,1fr);margin:.75em 0}.icon-callout img{height:auto;margin:0;max-height:5em;max-width:5em;width:auto}.icon-callout p{margin:0;text-indent:0}
        blockquote{margin:1em 6%}
        .poem{font-style:normal}.stanza{margin:1em 0}.verse{margin:0;text-indent:0}.text-author{text-align:right;text-indent:0}.epigraph{font-size:.95em}.empty-line{min-height:1em;text-indent:0}
        .title-page{box-sizing:border-box;break-after:page;min-height:82vh;padding:4vh 4%;text-align:center}
        .title-page .series{font-size:1.1em;font-weight:700;margin:0}
        .title-page .level{font-weight:700;margin:.4em 0 0}
        .title-page .editor{margin:3em 0 0}
        .title-page .book-title{font-size:2.25em;font-style:italic;font-weight:400;margin:18vh 0 0}
        .title-page .author{font-size:1.35em;margin:9vh 0 0}
        .title-page .publisher{font-size:.95em;font-weight:700;letter-spacing:.04em;margin:20vh 0 0}
        .source-contents ol{list-style:none;margin:2em 0;padding:0}.source-contents li{display:flex;gap:.65em}
        .source-contents .chapter-number{font-weight:700;white-space:nowrap}.source-contents a{color:inherit;text-decoration:none}
        .front-matter.places{-webkit-column-break-inside:avoid;break-inside:avoid-page;display:inline-block;page-break-inside:avoid;width:100%}.front-matter.places h2{margin-top:1.7em}.front-matter.places figure{margin-bottom:0}
        dl.people>div{break-inside:avoid;display:grid;grid-template-columns:max-content 1fr;gap:.15em .35em;margin:.2em 0}
        dl.people dt{font-weight:700}dl.people dd{margin:0}
        aside{background:#eee;border-radius:.2em;break-inside:avoid-page;margin:1.25em 0;padding:1em 1.15em}aside h3{margin-top:0}aside>:last-child{margin-bottom:0}.table-scroll{max-width:100%;overflow-x:auto}table{border-collapse:collapse;break-inside:avoid-page;margin:1.2em 0;width:100%}td,th{border:1px solid #999;padding:.35em;text-align:start;vertical-align:top}th{font-weight:700}.table-figure img{image-rendering:auto}.formula img{margin-left:auto;margin-right:auto;max-height:45vh;width:auto}
        .translation{color:inherit;font-style:italic;font-size:.92em;margin:.15em 0 .9em}
        .pair{page-break-inside:avoid;break-inside:avoid;margin:0 0 .9em}
        .toc-entry{font-size:1em;font-weight:400;margin:.35em 0;text-align:start;text-indent:0}.source-contents .toc-level-1{font-weight:700;margin-top:1em}.source-contents .toc-level-2{font-weight:600;margin-left:.8em}.source-contents .toc-level-3{margin-left:1.8em}.source-contents .toc-page{font-variant-numeric:tabular-nums;white-space:nowrap}.source-list-item{text-indent:0}.list-marker{display:inline-block;min-width:1.5em}
        .dedication{font-style:italic;margin:1em auto;max-width:34em;text-align:center;text-indent:0}
        .centered{text-align:center;text-indent:0}
        .source-front-matter h2{font-size:1.15em;letter-spacing:.015em;margin:1em 0 .45em}
        .source-front-matter p{margin:.55em 0}.source-front-matter.centered-layout{text-align:center}.source-front-matter.centered-layout p{text-indent:0}.source-front-matter .display-line{font-size:1em;font-weight:600;letter-spacing:.01em}.source-front-matter .byline{font-weight:600;margin-top:1em}
        .drop-cap::first-letter{float:left;font-size:3em;line-height:.82;margin:.08em .08em 0 0}
        """
        + (book.additionalStylesheet.isEmpty ? "" : "\n" + book.additionalStylesheet)
        let cover = book.coverAsset ?? book.coverJPEG.map {
            NativeBook.Asset(id: "cover-image", href: "images/cover.jpg", mediaType: "image/jpeg", data: $0)
        }
        let chapters = book.chapters.map { chapter in
            let body = chapter.bodyHTML ?? chapter.paragraphs.map {
                $0.hasPrefix("<") ? $0 : "<p>\(escapeXML($0))</p>"
            }.joined()
            let heading = chapter.bodyHTML == nil && !chapter.title.isEmpty ? "<h1>\(escapeXML(chapter.title))</h1>" : ""
            return RustEPUBChapter(title: chapter.title, html: heading + body,
                                   includeInNavigation: chapter.includeInNavigation)
        }
        let request = RustEPUBPackage(
            title: book.title, language: book.language, author: book.author, publisher: book.publisher,
            translationLanguage: book.translationLanguage, identifier: "urn:uuid:\(UUID().uuidString)",
            modified: ISO8601DateFormatter().string(from: Date()), stylesheet: css, chapters: chapters,
            assets: book.assets.map(RustEPUBAsset.init), cover: cover.map(RustEPUBAsset.init)
        )
        let json = try JSONEncoder().encode(request)
        var length = 0
        let result = json.withUnsafeBytes { bytes in
            tavuCorePack(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &length)
        }
        guard let result, length > 0 else {
            throw NSError(domain: "Tavu", code: 30, userInfo: [
                NSLocalizedDescriptionKey: "The EPUB package could not be created. Check its image resources."
            ])
        }
        defer { tavuCoreFree(result, length) }
        return Data(bytes: result, count: length)
    }
}

private struct RustEPUBAsset: Encodable {
    let id: String
    let href: String
    let mediaType: String
    let data: Data

    init(_ asset: NativeBook.Asset) {
        id = asset.id
        href = asset.href
        mediaType = asset.mediaType
        data = asset.data
    }
}

private struct RustEPUBChapter: Encodable {
    let title: String
    let html: String
    let includeInNavigation: Bool
}

private struct RustEPUBPackage: Encodable {
    let title: String
    let language: String
    let author: String?
    let publisher: String?
    let translationLanguage: String?
    let identifier: String
    let modified: String
    let stylesheet: String
    let chapters: [RustEPUBChapter]
    let assets: [RustEPUBAsset]
    let cover: RustEPUBAsset?
}

// The Rust library owns the returned buffer until tavu_core_free is called.
@_silgen_name("tavu_core_pack_json")
private func tavuCorePack(_ input: UnsafePointer<UInt8>?, _ length: Int,
                          _ outputLength: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("tavu_core_free")
private func tavuCoreFree(_ pointer: UnsafeMutablePointer<UInt8>, _ length: Int)


func capture(_ text: String, _ pattern: String) -> String? { captures(text, pattern).first }
func captures(_ text: String, _ pattern: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = text as NSString
    return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
        guard match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}
func cleanHTML(_ value: String) -> String {
    decodeXML(value.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression))
        .replacingOccurrences(of: #"[\t ]+"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"\s*\n\s*"#, with: "\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
}
func decodeXML(_ value: String) -> String {
    HTMLCharacterReferences.decode(value)
}
func escapeXML(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}
private func resolve(directory: String, href: String) -> String {
    let joined = directory.isEmpty ? href : "\(directory)/\(href)"
    var components: [Substring] = []
    for component in joined.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
        if component == "." { continue }
        if component == ".." {
            if !components.isEmpty { components.removeLast() }
        } else {
            components.append(component)
        }
    }
    return components.joined(separator: "/").removingPercentEncoding ?? components.joined(separator: "/")
}
