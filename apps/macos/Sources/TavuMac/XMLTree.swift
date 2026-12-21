import Foundation

final class XMLTreeNode {
    enum Content {
        case text(String)
        case element(XMLTreeNode)
    }

    let name: String
    let qualifiedName: String
    let attributes: [String: String]
    var content: [Content] = []

    init(name: String, qualifiedName: String?, attributes: [String: String]) {
        self.name = name.lowercased()
        self.qualifiedName = (qualifiedName ?? name).lowercased()
        self.attributes = attributes
    }

    var textContent: String {
        // EPUB headings and verse often use line breaks without surrounding
        // whitespace. Preserve the word boundary for sentence and chapter detection.
        if name == "br" { return " " }
        return content.map { item in
            switch item {
            case .text(let text): text
            case .element(let node): node.textContent
            }
        }.joined()
    }

    var childElements: [XMLTreeNode] {
        content.compactMap {
            if case .element(let node) = $0 { return node }
            return nil
        }
    }

    func attribute(_ localName: String) -> String? {
        let wanted = localName.lowercased()
        return attributes.first { key, _ in
            let normalized = key.lowercased()
            return normalized == wanted || normalized.split(separator: ":").last == Substring(wanted)
        }?.value
    }

    func firstDescendant(named wanted: String) -> XMLTreeNode? {
        let wanted = wanted.lowercased()
        if name == wanted || qualifiedName == wanted || qualifiedName.hasSuffix(":\(wanted)") { return self }
        for child in childElements {
            if let match = child.firstDescendant(named: wanted) { return match }
        }
        return nil
    }

    func descendants(named wanted: String) -> [XMLTreeNode] {
        let wanted = wanted.lowercased()
        var result: [XMLTreeNode] = []
        if name == wanted || qualifiedName == wanted || qualifiedName.hasSuffix(":\(wanted)") { result.append(self) }
        for child in childElements { result.append(contentsOf: child.descendants(named: wanted)) }
        return result
    }

    var elementTree: [XMLTreeNode] {
        [self] + childElements.flatMap(\.elementTree)
    }
}

enum XMLTreeDocument {
    static func parse(_ data: Data, label: String) throws -> XMLTreeNode {
        let delegate = XMLTreeParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), let root = delegate.root else {
            let detail = parser.parserError?.localizedDescription ?? "malformed XML"
            throw ZipError.invalidArchive("\(label): \(detail)")
        }
        return root
    }

    static func parseXHTML(_ source: String, label: String) throws -> XMLTreeNode {
        try parse(Data(xmlCompatibleEntities(in: source).utf8), label: label)
    }

    private static func xmlCompatibleEntities(in source: String) -> String {
        HTMLCharacterReferences.decode(source, preservingXMLSyntax: true)
    }
}

private final class XMLTreeParserDelegate: NSObject, XMLParserDelegate {
    var root: XMLTreeNode?
    private var stack: [XMLTreeNode] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = XMLTreeNode(name: elementName, qualifiedName: qName, attributes: attributeDict)
        if let parent = stack.last { parent.content.append(.element(node)) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last, !string.isEmpty else { return }
        if case .text(let existing) = node.content.last {
            node.content[node.content.count - 1] = .text(existing + string)
        } else {
            node.content.append(.text(string))
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if !stack.isEmpty { stack.removeLast() }
    }
}

extension XMLTreeNode {
    var normalizedText: String {
        textContent.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Decode character references in one pass, without invoking AppKit's HTML
/// importer for every accented letter in an EPUB. HTML names are case sensitive.
enum HTMLCharacterReferences {
    private static let pattern = try! NSRegularExpression(pattern: #"&(#(?:[xX][0-9A-Fa-f]+|[0-9]+)|[A-Za-z][A-Za-z0-9]+);"#)
    private static let xmlNames: Set<String> = ["amp", "lt", "gt", "quot", "apos"]

    // HTML 4 named references used by EPUB 2, plus XML's apostrophe reference.
    private static let named: [String: UInt32] = [
        "AElig": 198, "Aacute": 193, "Acirc": 194, "Agrave": 192, "Alpha": 913,
        "Aring": 197, "Atilde": 195, "Auml": 196, "Beta": 914, "Ccedil": 199,
        "Chi": 935, "Dagger": 8225, "Delta": 916, "ETH": 208, "Eacute": 201,
        "Ecirc": 202, "Egrave": 200, "Epsilon": 917, "Eta": 919, "Euml": 203,
        "Gamma": 915, "Iacute": 205, "Icirc": 206, "Igrave": 204, "Iota": 921,
        "Iuml": 207, "Kappa": 922, "Lambda": 923, "Mu": 924, "Ntilde": 209,
        "Nu": 925, "OElig": 338, "Oacute": 211, "Ocirc": 212, "Ograve": 210,
        "Omega": 937, "Omicron": 927, "Oslash": 216, "Otilde": 213, "Ouml": 214,
        "Phi": 934, "Pi": 928, "Prime": 8243, "Psi": 936, "Rho": 929,
        "Scaron": 352, "Sigma": 931, "THORN": 222, "Tau": 932, "Theta": 920,
        "Uacute": 218, "Ucirc": 219, "Ugrave": 217, "Upsilon": 933, "Uuml": 220,
        "Xi": 926, "Yacute": 221, "Yuml": 376, "Zeta": 918, "aacute": 225,
        "acirc": 226, "acute": 180, "aelig": 230, "agrave": 224, "alefsym": 8501,
        "alpha": 945, "amp": 38, "and": 8743, "ang": 8736, "apos": 39,
        "aring": 229, "asymp": 8776, "atilde": 227, "auml": 228, "bdquo": 8222,
        "beta": 946, "brvbar": 166, "bull": 8226, "cap": 8745, "ccedil": 231,
        "cedil": 184, "cent": 162, "chi": 967, "circ": 710, "clubs": 9827,
        "cong": 8773, "copy": 169, "crarr": 8629, "cup": 8746, "curren": 164,
        "dArr": 8659, "dagger": 8224, "darr": 8595, "deg": 176, "delta": 948,
        "diams": 9830, "divide": 247, "eacute": 233, "ecirc": 234, "egrave": 232,
        "empty": 8709, "emsp": 8195, "ensp": 8194, "epsilon": 949, "equiv": 8801,
        "eta": 951, "eth": 240, "euml": 235, "euro": 8364, "exist": 8707,
        "fnof": 402, "forall": 8704, "frac12": 189, "frac14": 188, "frac34": 190,
        "frasl": 8260, "gamma": 947, "ge": 8805, "gt": 62, "hArr": 8660,
        "harr": 8596, "hearts": 9829, "hellip": 8230, "iacute": 237, "icirc": 238,
        "iexcl": 161, "igrave": 236, "image": 8465, "infin": 8734, "int": 8747,
        "iota": 953, "iquest": 191, "isin": 8712, "iuml": 239, "kappa": 954,
        "lArr": 8656, "lambda": 955, "lang": 9001, "laquo": 171, "larr": 8592,
        "lceil": 8968, "ldquo": 8220, "le": 8804, "lfloor": 8970, "lowast": 8727,
        "loz": 9674, "lrm": 8206, "lsaquo": 8249, "lsquo": 8216, "lt": 60,
        "macr": 175, "mdash": 8212, "micro": 181, "middot": 183, "minus": 8722,
        "mu": 956, "nabla": 8711, "nbsp": 160, "ndash": 8211, "ne": 8800,
        "ni": 8715, "not": 172, "notin": 8713, "nsub": 8836, "ntilde": 241,
        "nu": 957, "oacute": 243, "ocirc": 244, "oelig": 339, "ograve": 242,
        "oline": 8254, "omega": 969, "omicron": 959, "oplus": 8853, "or": 8744,
        "ordf": 170, "ordm": 186, "oslash": 248, "otilde": 245, "otimes": 8855,
        "ouml": 246, "para": 182, "part": 8706, "permil": 8240, "perp": 8869,
        "phi": 966, "pi": 960, "piv": 982, "plusmn": 177, "pound": 163,
        "prime": 8242, "prod": 8719, "prop": 8733, "psi": 968, "quot": 34,
        "rArr": 8658, "radic": 8730, "rang": 9002, "raquo": 187, "rarr": 8594,
        "rceil": 8969, "rdquo": 8221, "real": 8476, "reg": 174, "rfloor": 8971,
        "rho": 961, "rlm": 8207, "rsaquo": 8250, "rsquo": 8217, "sbquo": 8218,
        "scaron": 353, "sdot": 8901, "sect": 167, "shy": 173, "sigma": 963,
        "sigmaf": 962, "sim": 8764, "spades": 9824, "sub": 8834, "sube": 8838,
        "sum": 8721, "sup": 8835, "sup1": 185, "sup2": 178, "sup3": 179,
        "supe": 8839, "szlig": 223, "tau": 964, "there4": 8756, "theta": 952,
        "thetasym": 977, "thinsp": 8201, "thorn": 254, "tilde": 732, "times": 215,
        "trade": 8482, "uArr": 8657, "uacute": 250, "uarr": 8593, "ucirc": 251,
        "ugrave": 249, "uml": 168, "upsih": 978, "upsilon": 965, "uuml": 252,
        "weierp": 8472, "xi": 958, "yacute": 253, "yen": 165, "yuml": 255,
        "zeta": 950, "zwj": 8205, "zwnj": 8204,
    ]

    static func decode(_ source: String, preservingXMLSyntax: Bool = false) -> String {
        guard source.contains("&") else { return source }
        let ns = source as NSString
        let matches = pattern.matches(in: source, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return source }
        var parts: [String] = []
        parts.reserveCapacity(matches.count * 2 + 1)
        var cursor = 0
        for match in matches {
            parts.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            let name = ns.substring(with: match.range(at: 1))
            let value: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                value = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                value = UInt32(name.dropFirst())
            } else {
                value = named[name]
            }
            if preservingXMLSyntax && (name.hasPrefix("#") || xmlNames.contains(name)) {
                parts.append(ns.substring(with: match.range))
            } else if let value, value != 0, let scalar = UnicodeScalar(value) {
                // Numeric references keep characters safe inside XHTML attributes
                // and prevent newly decoded ampersands from being decoded twice.
                parts.append(preservingXMLSyntax ? "&#\(value);" : String(scalar))
            } else {
                parts.append(ns.substring(with: match.range))
            }
            cursor = NSMaxRange(match.range)
        }
        parts.append(ns.substring(from: cursor))
        return parts.joined()
    }
}
