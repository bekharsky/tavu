import Foundation

enum NativeEPUBValidator {
    static func validate(_ data: Data) throws {
        let archive = try ZipArchiveReader(data: data)
        guard let mimetypeEntry = archive.entries["mimetype"], mimetypeEntry.localOffset == 0, mimetypeEntry.method == 0 else {
            throw ZipError.invalidArchive("mimetype must be the first uncompressed ZIP entry")
        }
        guard String(decoding: try archive.read("mimetype"), as: UTF8.self) == "application/epub+zip" else {
            throw ZipError.invalidArchive("invalid mimetype")
        }
        let container = try XMLTreeDocument.parse(try archive.read("META-INF/container.xml"), label: "container.xml")
        guard let packagePath = container.firstDescendant(named: "rootfile")?.attribute("full-path"),
              archive.entries[packagePath] != nil else {
            throw ZipError.invalidArchive("package document is missing")
        }
        let package = try XMLTreeDocument.parse(try archive.read(packagePath), label: "package document")
        guard package.name == "package" else { throw ZipError.invalidArchive("invalid package root") }
        let directory = (packagePath as NSString).deletingLastPathComponent

        struct ManifestEntry { let id: String; let path: String; let mediaType: String; let properties: Set<String> }
        var manifest: [String: ManifestEntry] = [:]
        for item in package.firstDescendant(named: "manifest")?.descendants(named: "item") ?? [] {
            guard let id = item.attribute("id"), !id.isEmpty,
                  let href = item.attribute("href"), !href.isEmpty,
                  let mediaType = item.attribute("media-type"), !mediaType.isEmpty else {
                throw ZipError.invalidArchive("incomplete manifest item")
            }
            guard manifest[id] == nil else { throw ZipError.invalidArchive("duplicate manifest id: \(id)") }
            guard !href.contains("://") else { throw ZipError.invalidArchive("remote manifest resource") }
            let path = resolveEPUBPath(directory: directory, href: href.components(separatedBy: "#")[0])
            guard archive.entries[path] != nil else { throw ZipError.invalidArchive("missing manifest resource: \(path)") }
            let properties = Set((item.attribute("properties") ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            manifest[id] = .init(id: id, path: path, mediaType: mediaType, properties: properties)
        }
        guard !manifest.isEmpty else { throw ZipError.invalidArchive("manifest is empty") }
        for cover in manifest.values where cover.properties.contains("cover-image") {
            guard cover.mediaType.hasPrefix("image/") else {
                throw ZipError.invalidArchive("cover-image is not an image")
            }
        }
        guard manifest.values.contains(where: { $0.properties.contains("nav") && $0.mediaType == "application/xhtml+xml" }) else {
            throw ZipError.invalidArchive("EPUB 3 navigation document is missing")
        }

        let spine = package.firstDescendant(named: "spine")?.descendants(named: "itemref") ?? []
        guard !spine.isEmpty else { throw ZipError.invalidArchive("spine is empty") }
        for item in spine {
            guard let id = item.attribute("idref"), let entry = manifest[id] else {
                throw ZipError.invalidArchive("spine references an unknown manifest item")
            }
            guard entry.mediaType == "application/xhtml+xml" else {
                throw ZipError.invalidArchive("spine item is not XHTML: \(entry.path)")
            }
        }

        var documents: [String: XMLTreeNode] = [:]
        for entry in manifest.values where entry.mediaType == "application/xhtml+xml" {
            let source = String(decoding: try archive.read(entry.path), as: UTF8.self)
            let document = try XMLTreeDocument.parseXHTML(source, label: entry.path)
            guard document.firstDescendant(named: "html") != nil,
                  document.firstDescendant(named: "body") != nil else {
                throw ZipError.invalidArchive("invalid XHTML document: \(entry.path)")
            }
            guard document.descendants(named: "script").isEmpty else {
                throw ZipError.invalidArchive("active content is not allowed: \(entry.path)")
            }
            documents[entry.path] = document
        }

        for (path, document) in documents {
            let entry = manifest.values.first { $0.path == path }!
            let base = (entry.path as NSString).deletingLastPathComponent
            for image in document.descendants(named: "img") {
                guard let source = image.attribute("src"), !source.isEmpty else {
                    throw ZipError.invalidArchive("image without a source: \(entry.path)")
                }
                try validateReference(source, from: base, archive: archive, documents: documents, label: entry.path, externalAllowed: false)
            }
            for anchor in document.descendants(named: "a") {
                guard let href = anchor.attribute("href"), !href.isEmpty else { continue }
                try validateReference(href, from: base, archive: archive, documents: documents, label: entry.path, externalAllowed: true)
            }
            for stylesheet in document.descendants(named: "link") where stylesheet.attribute("rel")?.lowercased() == "stylesheet" {
                guard let href = stylesheet.attribute("href"), !href.isEmpty else {
                    throw ZipError.invalidArchive("stylesheet without a reference: \(entry.path)")
                }
                try validateReference(href, from: base, archive: archive, documents: documents, label: entry.path, externalAllowed: false)
            }
        }
    }
}

private func validateReference(
    _ reference: String,
    from directory: String,
    archive: ZipArchiveReader,
    documents: [String: XMLTreeNode],
    label: String,
    externalAllowed: Bool
) throws {
    if let scheme = URLComponents(string: reference)?.scheme, !scheme.isEmpty {
        if externalAllowed && ["http", "https", "mailto"].contains(scheme.lowercased()) { return }
        throw ZipError.invalidArchive("unsupported external resource in \(label)")
    }
    let parts = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
    let resource = String(parts[0])
    let path = resource.isEmpty ? label : resolveEPUBPath(directory: directory, href: resource)
    guard archive.entries[path] != nil else {
        throw ZipError.invalidArchive("broken resource reference in \(label): \(path)")
    }
    if parts.count == 2, let fragment = String(parts[1]).removingPercentEncoding, !fragment.isEmpty,
       let document = documents[path], !document.elementTree.contains(where: { $0.attribute("id") == fragment }) {
        throw ZipError.invalidArchive("broken anchor reference in \(label): #\(fragment)")
    }
}

private func resolveEPUBPath(directory: String, href: String) -> String {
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
