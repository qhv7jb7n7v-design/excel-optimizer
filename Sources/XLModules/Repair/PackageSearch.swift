// Whether something is gone from the workbook. A relationship that is lost proves nothing: the part it led to may still
// be in the file, with everything a person wrote. So it is looked for among all entries: by name, by content type and by
// the root element. A copy without it would lose what nobody has lost yet.

import XLCore
import XLPackage

/// What a repair says is no longer there.
enum LostPart {
    case strings, styles, theme, link, customXML, coreProperties, appProperties, ownProperties, thumbnail, worksheet

    init?(_ kind: RelationshipKind) {
        switch kind.rawValue {
        case "theme": self = .theme
        case "customXml": self = .customXML
        case "pkg:metadata/core-properties": self = .coreProperties
        case "extended-properties": self = .appProperties
        case "custom-properties": self = .ownProperties
        case "pkg:metadata/thumbnail": self = .thumbnail
        default: return nil
        }
    }

    /// `RelationshipKind` of those that lead to such a part.
    fileprivate var kind: String {
        switch self {
        case .strings: "sharedStrings"
        case .styles: "styles"
        case .theme: "theme"
        case .link: "externalLink"
        case .customXML: "customXml"
        case .coreProperties: "pkg:metadata/core-properties"
        case .appProperties: "extended-properties"
        case .ownProperties: "custom-properties"
        case .thumbnail: "pkg:metadata/thumbnail"
        case .worksheet: "worksheet"
        }
    }

    /// The local name of its root, whatever the namespace. nil: it may have any, or is no XML.
    fileprivate var root: String? {
        switch self {
        case .strings: "sst"
        case .styles: "styleSheet"
        case .theme: "theme"
        case .link: "externalLink"
        case .coreProperties: "coreProperties"
        case .appProperties, .ownProperties: "Properties"
        case .worksheet: "worksheet"
        case .customXML, .thumbnail: nil
        }
    }

    /// The end of its content type, in lower case.
    fileprivate var type: String? {
        switch self {
        case .strings: "sharedstrings+xml"
        case .styles: "spreadsheetml.styles+xml"
        case .theme: "officedocument.theme+xml"
        case .link: "externallink+xml"
        case .coreProperties: "core-properties+xml"
        case .appProperties: "extended-properties+xml"
        case .ownProperties: "custom-properties+xml"
        case .worksheet: "spreadsheetml.worksheet+xml"
        case .customXML, .thumbnail: nil
        }
    }

    /// The name programs give it, in lower case, without the folder, the number and the extension.
    fileprivate var stem: String? {
        switch self {
        case .strings: "sharedstrings"
        case .styles: "styles"
        case .theme: "theme"
        case .link: "externallink"
        case .coreProperties: "core"
        case .appProperties: "app"
        case .ownProperties: "custom"
        case .thumbnail: "thumbnail"
        case .worksheet: "sheet"
        case .customXML: nil
        }
    }
}

/// All entries of the file, looked into once and only when something is said to be gone.
final class PackageSearch {
    enum Answer: Equatable {
        case gone
        /// There, or something that may be it.
        case present
        /// Something nobody can look into, which may be it.
        case unreadable

        /// Why the repair leaves the cause; nil: it is proved that nothing is lost by the correction.
        var reason: ContentLeftover.Reason? {
            switch self {
            case .gone: nil
            case .present: .notLinked
            case .unreadable: .unreadable
            }
        }
    }

    private enum Root: Equatable {
        case element(String)
        case notXML
        case unreadable
    }

    private struct Entry {
        let part: PartName
        let type: String
        let root: Root
        /// In lower case, with `%20` and the like put back.
        let path: String
        let isReachable: Bool
        /// Of all relationships that lead to it.
        let kinds: Set<String>

        /// `theme` of `/xl/theme/theme1.xml`; empty for a list of relationships.
        var stem: String {
            guard part.relationshipsSource == nil else { return "" }
            let name = path.split(separator: "/").last ?? ""
            var stem = name.lastIndex(of: ".").map { name[..<$0] } ?? name
            while let last = stem.last, ("0"..."9").contains(last) { stem.removeLast() }
            return String(stem)
        }
    }

    private static let prefixLength = 64 << 10

    private let package: any ReadOnlyPackage
    private let context: AnalysisContext
    private var entries: [Entry]?

    init(_ package: any ReadOnlyPackage, _ context: AnalysisContext) {
        self.package = package
        self.context = context
    }

    /// - Parameters:
    ///   - used: the parts the workbook does use as such; what is not in them was not found there either.
    ///   - target: where the lost relationship leads.
    func look(for lost: LostPart, besides used: Set<PartName>, target: PartName? = nil) throws -> Answer {
        let found = try parts(like: lost, besides: used, target: target)
        if !found.parts.isEmpty { return .present }
        return found.hasUnreadable ? .unreadable : .gone
    }

    /// As `look`, and which ones.
    func parts(
        like lost: LostPart, besides used: Set<PartName>, target: PartName? = nil
    ) throws -> (parts: [PartName], hasUnreadable: Bool) {
        let name = target.map { Self.path($0).split(separator: "/").last.map(String.init) ?? "" }
        var found: [PartName] = []
        var hasUnreadable = false
        for entry in try all() where !used.contains(entry.part) {
            if Self.isLike(lost, entry) || name.map({ entry.path.hasSuffix("/" + $0) && !entry.isReachable }) == true {
                found.append(entry.part)
            } else if entry.root == .unreadable {
                hasUnreadable = true
            }
        }
        return (found, hasUnreadable)
    }

    /// Whether there may be macros, linked or not: they can ask a cell for its formula.
    func mayHoldMacros() throws -> Bool {
        try all().contains {
            $0.root == .element("macrosheet") || $0.root == .unreadable || $0.stem == "vbaproject"
                || $0.type.hasSuffix("vbaproject") || $0.type.hasSuffix("macrosheet+xml")
        }
    }

    /// The parts that begin with a tag, without the lists of relationships.
    func markup() throws -> [PartName] {
        try all().filter { if case .element = $0.root { $0.part.relationshipsSource == nil } else { false } }.map(
            \.part)
    }

    /// The parts that relationships of its kind lead to.
    func linked(as lost: LostPart) -> Set<PartName> {
        Set(
            context.graph.relationships.compactMap {
                guard $0.kind.rawValue == lost.kind, case .part(let part) = $0.target else { return nil }
                return part
            })
    }

    /// Why a relationship that leads nowhere is not taken away; nil: its target is gone.
    func reason(for relationship: Relationship) throws -> ContentLeftover.Reason? {
        guard case .missingPart(let target) = relationship.target, let lost = LostPart(relationship.kind) else {
            return nil
        }
        return try look(for: lost, besides: linked(as: lost), target: target).reason
    }

    private static func isLike(_ lost: LostPart, _ entry: Entry) -> Bool {
        switch lost {
        case .customXML:
            // its own properties are no data, and neither are the relationships it had
            if entry.part.relationshipsSource != nil { return false }
            if case .element(let root) = entry.root, ["datastoreItem", "Types"].contains(root) { return false }
            if entry.type.contains("customxmlproperties") || entry.isReachable { return false }
            return entry.path.contains("customxml/") || ["", "application/xml", "text/xml"].contains(entry.type)
        case .thumbnail:
            return entry.stem == lost.stem || !entry.isReachable && entry.type.hasPrefix("image/")
        case .appProperties, .ownProperties:
            // both have a root of this name
            let other: LostPart = lost == .appProperties ? .ownProperties : .appProperties
            if entry.root == .element("Properties"), !entry.kinds.contains(other.kind) { return true }
        default:
            if case .element(let root) = entry.root, root == lost.root { return true }
        }
        return lost.type.map { entry.type.hasSuffix($0) } == true || entry.stem == lost.stem && lost != .worksheet
    }

    // MARK: entries

    private func all() throws -> [Entry] {
        if let entries { return entries }
        let graph = context.graph
        var found: [Entry] = []
        for part in context.index.parts where !graph.trashItems.contains(part) {
            try Task.checkCancellation()
            let type = graph.contentTypes.contentType(of: part)?.lowercased() ?? ""
            found.append(
                Entry(
                    part: part, type: type, root: try root(of: part, type), path: Self.path(part),
                    isReachable: graph.isReachable(part), kinds: Set(graph.incoming(to: part).map(\.kind.rawValue))))
        }
        entries = found
        return found
    }

    private static func path(_ part: PartName) -> String {
        let path = part.rawValue.replacing("\\", with: "/")
        return (path.removingPercentEncoding ?? path).lowercased()
    }

    /// Only the start of the part is read. Programs write binary parts under a type that says so; whatever else has no
    /// tag at its start cannot be told.
    private func root(of part: PartName, _ type: String) throws -> Root {
        var bytes: [UInt8] = []
        do {
            let stream = try package.prefix(part, upTo: Int64(Self.prefixLength))
            var chunk = [UInt8](repeating: 0, count: 8 << 10)
            while bytes.count < Self.prefixLength {
                let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
                guard count > 0 else { break }
                bytes += chunk[..<count]
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return .unreadable
        }
        if let name = Self.root(of: bytes) { return .element(name) }
        let isBinary = !type.isEmpty && !type.hasSuffix("+xml") && !type.hasSuffix("/xml")
        return isBinary ? .notXML : .unreadable
    }

    /// The local name in the first tag. The bytes of UTF-16 are read as if every other one was not there: the names we
    /// know are Latin.
    static func root(of bytes: [UInt8]) -> String? {
        let isWide =
            bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) || bytes.prefix(2).contains(0)
        var rest = (isWide ? bytes.filter { $0 != 0 } : bytes)[...]
        if rest.starts(with: [0xEF, 0xBB, 0xBF]) { rest = rest.dropFirst(3) }
        if rest.starts(with: [0xFF, 0xFE]) || rest.starts(with: [0xFE, 0xFF]) { rest = rest.dropFirst(2) }
        while true {
            rest = rest.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
            guard rest.first == UInt8(ascii: "<") else { return nil }
            if rest.starts(with: "<!--".utf8) {
                guard let end = rest.dropFirst(4).firstRange(of: Array("-->".utf8)) else { return nil }
                rest = rest[end.upperBound...]
            } else if rest.starts(with: "<?".utf8) {
                guard let end = rest.firstRange(of: Array("?>".utf8)) else { return nil }
                rest = rest[end.upperBound...]
            } else {
                break
            }
        }
        let stops = Set(" \t\r\n/>".utf8)
        let name = rest.dropFirst().prefix { !stops.contains($0) }
        guard let first = name.first, first != UInt8(ascii: "!"), name.endIndex < rest.endIndex else { return nil }
        let local = name.lastIndex(of: UInt8(ascii: ":")).map { name[name.index(after: $0)...] } ?? name
        return String(decoding: local, as: UTF8.self)
    }
}
