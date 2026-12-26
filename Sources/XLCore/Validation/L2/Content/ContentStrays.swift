import XLPackage

/// Parts of the archive that may be what a relationship no longer leads to.
///
/// "It is not in the file any more" is a milder loss than any other, so it has to be proven with the archive: every
/// entry is asked for its name, its type and its root element, and none for how it is linked. Whatever cannot be read
/// may be the very part.
final class ContentStrays {
    /// What a rule may call lost.
    enum Kind {
        case sharedStrings, styles, theme, externalLink, table, worksheet, customXML, properties, macros

        /// Local names: in another namespace the content is still there.
        fileprivate var roots: Set<String> {
            switch self {
            case .sharedStrings: ["sst"]
            case .styles: ["styleSheet"]
            case .theme: ["theme"]
            case .externalLink: ["externalLink"]
            case .table: ["table"]
            case .worksheet: ["worksheet"]
            case .customXML: []
            case .properties: ["coreProperties", "Properties"]
            case .macros: ["macrosheet"]
            }
        }

        fileprivate var types: [String] {
            switch self {
            case .sharedStrings: ["sharedstrings+xml"]
            case .styles: [".styles+xml"]
            case .theme: [".theme+xml"]
            case .externalLink: ["externallink+xml"]
            case .table: [".table+xml"]
            case .worksheet: ["worksheet+xml"]
            case .customXML: []
            case .properties: ["core-properties+xml", "extended-properties+xml", "custom-properties+xml"]
            case .macros: ["vbaproject", "macrosheet+xml"]
            }
        }

        /// The names Excel gives, without the number.
        fileprivate var names: Set<String> {
            switch self {
            case .sharedStrings: ["sharedstrings"]
            case .styles: ["styles"]
            case .theme: ["theme"]
            case .externalLink: ["externallink"]
            case .table: ["table"]
            case .worksheet: []
            case .customXML: ["item"]
            case .properties: ["core", "app", "custom", "thumbnail"]
            case .macros: ["vbaproject"]
            }
        }
    }

    private struct Entry {
        let part: PartName?
        /// "Item1.XML" is "item1.xml".
        let file: String
        /// "item".
        let name: String
        let type: String
        let root: Root

        /// Markup of no kind Office has a name for: the data of a person may have any root, name and place.
        func isCustom(_ root: String) -> Bool {
            if type.hasSuffix("customxmlproperties+xml") { return true }
            return !type.contains("openxmlformats") && !type.contains("vnd.ms-")
                && !["Types", "Relationships"].contains(root)
        }
    }

    /// "Text/XML; charset=utf-8" is "text/xml".
    private static func essence(_ type: String) -> String {
        WrittenText.trimmed(String(type.prefix { $0 != ";" })).lowercased()
    }

    private enum Root {
        case element(String)
        /// No markup at all: a picture, a macro.
        case other
        case unreadable
    }

    private let entries: [Entry]

    init(_ package: L2Package, type: (PartName) -> String?) {
        entries = package.index.entries.compactMap { entry in
            guard let part = entry.part else {
                // the name of a folder, and yet something in it
                return entry.uncompressedSize == 0
                    ? nil : Entry(part: nil, file: "", name: "", type: "", root: .unreadable)
            }
            let file = Self.file(part.rawValue)
            let type = Self.essence(type(part) ?? "")
            let stem = file.split(separator: ".", omittingEmptySubsequences: false).first ?? ""
            let name = stem.reversed().drop { $0.isNumber }.reversed()
            // `openxmlformats` is in the types of printer settings and of embedded workbooks too
            let isMarkup =
                type.hasSuffix("+xml") || type.hasSuffix("/xml") || file.hasSuffix(".xml") || file.hasSuffix(".rels")
            return Entry(
                part: part, file: file, name: String(name), type: type,
                root: Self.root(of: part, in: package, isMarkup: isMarkup))
        }
    }

    /// All parts that begin with an element, whatever leads to them; nil: one cannot be read.
    var markup: [PartName]? {
        var parts: [PartName] = []
        for entry in entries {
            switch entry.root {
            case .unreadable: return nil
            case .element: if let part = entry.part { parts.append(part) }
            case .other: break
            }
        }
        return parts
    }

    /// Whether there may be one besides these, which are accounted for.
    func mayHold(_ kind: Kind, besides known: Set<PartName>) -> Bool {
        entries.contains { entry in
            if let part = entry.part, known.contains(part) { return false }
            switch entry.root {
            case .unreadable: return true
            case .element(let root) where kind.roots.contains(root) || kind == .customXML && entry.isCustom(root):
                return true
            case .element, .other:
                return kind.names.contains(entry.name) || kind.types.contains { entry.type.hasSuffix($0) }
            }
        }
    }

    /// A part with the name of the file this path ends with.
    func mayHold(fileOf path: String, besides known: Set<PartName>) -> Bool {
        let file = Self.file(path)
        return entries.contains { $0.file == file && $0.part.map(known.contains) != true }
    }

    private static func file(_ path: String) -> String {
        let last = path.replacing("\\", with: "/").split(separator: "/").last ?? ""
        return ContentBook.decoded(String(last)).lowercased()
    }

    // MARK: the root element

    private static let longestStart = 64 << 10

    private static func root(of part: PartName, in package: L2Package, isMarkup: Bool) -> Root {
        guard let raw = try? package.stream(part), let bytes = try? start(of: raw) else { return .unreadable }
        let blanks: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var isWritten = isMarkup
        if let first = bytes.first(where: { !blanks.contains($0) && ![0, 0xEF, 0xBB, 0xBF, 0xFE, 0xFF].contains($0) }) {
            isWritten = isWritten || first == UInt8(ascii: "<")
        }
        guard isWritten else { return .other }
        guard let again = try? package.stream(part), let text = try? start(of: XMLUTF8View(again)) else {
            return .unreadable
        }
        return name(text[...]).map { .element($0) } ?? .unreadable
    }

    private static func start(of stream: any ByteSource) throws(PartReadError) -> [UInt8] {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: longestStart)
        while bytes.count < longestStart {
            let count = try stream.fill(&buffer)
            if count == 0 { break }
            bytes += buffer[..<count]
        }
        return bytes
    }

    /// nil: something else stands before the first tag, or there is none this near.
    private static func name(_ text: ArraySlice<UInt8>) -> String? {
        var text = text
        if text.starts(with: [0xEF, 0xBB, 0xBF]) { text = text.dropFirst(3) }
        while true {
            text = text.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
            let end: [UInt8]
            if text.starts(with: "<?".utf8) {
                end = Array("?>".utf8)
            } else if text.starts(with: "<!--".utf8) {
                end = Array("-->".utf8)
            } else {
                break
            }
            guard let found = text.firstRange(of: end) else { return nil }
            text = text[found.upperBound...]
        }
        guard text.popFirst() == UInt8(ascii: "<") else { return nil }
        let name = text.prefix { ![0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "/"), UInt8(ascii: ">")].contains($0) }
        guard let first = name.first, first != UInt8(ascii: "!"), name.count < text.count else { return nil }
        return ElementTree.split(name).local
    }
}
