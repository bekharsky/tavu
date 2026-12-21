import Foundation

struct NativeFB2Converter {
    var bookBuilder: any NativeBookBuilding = NativeEPUBBookBuilder()

    func convert(url: URL) throws -> Data {
        let document = try XMLTreeDocument.parse(try Data(contentsOf: url), label: "FB2 document")
        guard document.name == "fictionbook" else {
            throw NSError(domain: "Tavu", code: 20, userInfo: [NSLocalizedDescriptionKey: "The file is not a valid FB2 document."])
        }
        let titleInfo = document.firstDescendant(named: "title-info")
        let parsedTitle = titleInfo?.firstDescendant(named: "book-title")?.normalizedText ?? ""
        let title = parsedTitle.isEmpty ? url.deletingPathExtension().lastPathComponent : parsedTitle
        let authors = titleInfo?.descendants(named: "author").compactMap(authorName) ?? []
        let language = titleInfo?.firstDescendant(named: "lang")?.normalizedText.nonEmpty ?? "und"
        let publisher = document.firstDescendant(named: "publish-info")?
            .firstDescendant(named: "publisher")?.normalizedText.nonEmpty

        let binaryAssets = extractAssets(document)
        let coverSourceID = titleInfo?.firstDescendant(named: "coverpage")?
            .firstDescendant(named: "image")?.attribute("href")?.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let coverAsset = coverSourceID.flatMap { binaryAssets[$0] }
        let assets = binaryAssets.filter { $0.key != coverSourceID }.map(\.value).sorted { $0.id < $1.id }

        var chapters: [NativeBook.Chapter] = []
        for body in document.descendants(named: "body") {
            let sections = body.childElements.filter { $0.name == "section" }
            if sections.isEmpty {
                let html = renderChildren(body, assets: binaryAssets, excludingSections: true)
                if !cleanHTML(html).isEmpty || html.contains("<img") {
                    chapters.append(.init(title: "", paragraphs: [], bodyHTML: html, includeInNavigation: false))
                }
            } else {
                for section in sections { append(section: section, assets: binaryAssets, to: &chapters) }
            }
        }
        guard !chapters.isEmpty else {
            throw NSError(domain: "Tavu", code: 21, userInfo: [NSLocalizedDescriptionKey: "No readable text was found in the FB2 file."])
        }
        return try bookBuilder.build(book: NativeBook(
            title: title,
            author: authors.isEmpty ? nil : authors.joined(separator: ", "),
            language: language,
            chapters: chapters,
            coverAsset: coverAsset,
            publisher: publisher,
            assets: assets
        ))
    }

    private func authorName(_ node: XMLTreeNode) -> String? {
        let first = node.firstDescendant(named: "first-name")?.normalizedText ?? ""
        let middle = node.firstDescendant(named: "middle-name")?.normalizedText ?? ""
        let last = node.firstDescendant(named: "last-name")?.normalizedText ?? ""
        let nickname = node.firstDescendant(named: "nickname")?.normalizedText ?? ""
        let parts = [first, middle, last].filter { !$0.isEmpty }
        return (parts.isEmpty ? nickname : parts.joined(separator: " ")).nonEmpty
    }

    private func extractAssets(_ document: XMLTreeNode) -> [String: NativeBook.Asset] {
        var result: [String: NativeBook.Asset] = [:]
        var sequence = 0
        for binary in document.descendants(named: "binary") {
            guard let sourceID = binary.attribute("id"), !sourceID.isEmpty,
                  let data = Data(base64Encoded: binary.textContent.components(separatedBy: .whitespacesAndNewlines).joined()) else { continue }
            let mediaType = binary.attribute("content-type")?.lowercased() ?? "application/octet-stream"
            guard mediaType.hasPrefix("image/") else { continue }
            sequence += 1
            result[sourceID] = NativeBook.Asset(
                id: "fb2-image-\(sequence)",
                href: "images/fb2-image-\(sequence).\(extensionForFB2MediaType(mediaType))",
                mediaType: mediaType,
                data: data
            )
        }
        return result
    }

    private func append(section: XMLTreeNode, assets: [String: NativeBook.Asset], to chapters: inout [NativeBook.Chapter]) {
        let titleNode = section.childElements.first { $0.name == "title" }
        let title = titleNode?.normalizedText ?? ""
        let body = renderChildren(section, assets: assets, excludingSections: true)
        if !cleanHTML(body).isEmpty || body.contains("<img") {
            let sectionID = section.attribute("id")
            let heading = titleNode.map { "<h1\(idAttribute(sectionID))>\(renderInlineChildren($0))</h1>" } ?? ""
            let wrappedBody = titleNode == nil && sectionID != nil
                ? "<section\(idAttribute(sectionID))>\(body)</section>"
                : body
            chapters.append(.init(title: title, paragraphs: [], bodyHTML: heading + wrappedBody, includeInNavigation: !title.isEmpty))
        }
        for child in section.childElements where child.name == "section" {
            append(section: child, assets: assets, to: &chapters)
        }
    }

    private func renderChildren(_ node: XMLTreeNode, assets: [String: NativeBook.Asset], excludingSections: Bool) -> String {
        node.childElements.compactMap { child -> String? in
            if child.name == "title" || (excludingSections && child.name == "section") { return nil }
            return renderBlock(child, assets: assets)
        }.joined()
    }

    private func renderBlock(_ node: XMLTreeNode, assets: [String: NativeBook.Asset]) -> String {
        switch node.name {
        case "p": return "<p\(idAttribute(node.attribute("id")))>\(renderInlineChildren(node))</p>"
        case "subtitle": return "<h2\(idAttribute(node.attribute("id")))>\(renderInlineChildren(node))</h2>"
        case "empty-line": return #"<p class="empty-line">&#160;</p>"#
        case "cite": return #"<blockquote class="citation">\#(renderChildren(node, assets: assets, excludingSections: false))</blockquote>"#
        case "epigraph": return #"<blockquote class="epigraph">\#(renderChildren(node, assets: assets, excludingSections: false))</blockquote>"#
        case "poem": return #"<blockquote class="poem">\#(renderChildren(node, assets: assets, excludingSections: false))</blockquote>"#
        case "stanza": return #"<div class="stanza">\#(renderChildren(node, assets: assets, excludingSections: false))</div>"#
        case "v": return #"<p class="verse">\#(renderInlineChildren(node))</p>"#
        case "text-author": return #"<p class="text-author">\#(renderInlineChildren(node))</p>"#
        case "image":
            guard let sourceID = node.attribute("href")?.trimmingCharacters(in: CharacterSet(charactersIn: "#")),
                  let asset = assets[sourceID] else { return "" }
            let alt = node.attribute("alt")?.nonEmpty ?? "Illustration"
            return #"<figure><img src="../\#(escapeXML(asset.href))" alt="\#(escapeXML(alt))"/></figure>"#
        case "table": return "<div class=\"table-scroll\"><table>\(renderTableChildren(node))</table></div>"
        case "annotation": return #"<section class="annotation">\#(renderChildren(node, assets: assets, excludingSections: false))</section>"#
        default: return renderChildren(node, assets: assets, excludingSections: false)
        }
    }

    private func renderInlineChildren(_ node: XMLTreeNode) -> String {
        node.content.map { content in
            switch content {
            case .text(let text): return escapeXML(text)
            case .element(let child):
                let body = renderInlineChildren(child)
                switch child.name {
                case "emphasis": return "<em>\(body)</em>"
                case "strong": return "<strong>\(body)</strong>"
                case "strikethrough": return "<s>\(body)</s>"
                case "sub": return "<sub>\(body)</sub>"
                case "sup": return "<sup>\(body)</sup>"
                case "code": return "<code>\(body)</code>"
                case "a":
                    guard let href = child.attribute("href"), href.hasPrefix("#") else { return body }
                    return "<a href=\"\(escapeXML(href))\">\(body)</a>"
                case "style": return "<span>\(body)</span>"
                default: return body
                }
            }
        }.joined()
    }

    private func renderTableChildren(_ node: XMLTreeNode) -> String {
        node.childElements.map { child in
            switch child.name {
            case "tr": return "<tr>\(renderTableChildren(child))</tr>"
            case "td", "th":
                let colspan = child.attribute("colspan").map { " colspan=\"\(escapeXML($0))\"" } ?? ""
                let rowspan = child.attribute("rowspan").map { " rowspan=\"\(escapeXML($0))\"" } ?? ""
                return "<\(child.name)\(colspan)\(rowspan)>\(renderInlineChildren(child))</\(child.name)>"
            default: return renderTableChildren(child)
            }
        }.joined()
    }

    private func idAttribute(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "" }
        return " id=\"\(escapeXML(id))\""
    }
}

private func extensionForFB2MediaType(_ mediaType: String) -> String {
    switch mediaType {
    case "image/png": "png"
    case "image/gif": "gif"
    case "image/svg+xml": "svg"
    case "image/webp": "webp"
    default: "jpg"
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
