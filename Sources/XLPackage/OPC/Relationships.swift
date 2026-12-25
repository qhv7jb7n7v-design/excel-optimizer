/// Normalized relationship type: "worksheet", "pkg:metadata/core-properties", "ms:vbaProject",
/// "unknown:<uri>". Transitional and Strict types of one pair give the same value (`norm_rel` of the
/// A-01 reference).
public struct RelationshipKind: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(typeURI: String) {
        rawValue = Self.normalize(typeURI).kind
    }

    public static let officeDocument = RelationshipKind(rawValue: "officeDocument")
    public static let worksheet = RelationshipKind(rawValue: "worksheet")
    public static let chartsheet = RelationshipKind(rawValue: "chartsheet")
    public static let dialogsheet = RelationshipKind(rawValue: "dialogsheet")
    public static let xlMacrosheet = RelationshipKind(rawValue: "ms:xlMacrosheet")
    public static let xlIntlMacrosheet = RelationshipKind(rawValue: "ms:xlIntlMacrosheet")
    public static let pivotCacheDefinition = RelationshipKind(rawValue: "pivotCacheDefinition")
    public static let digitalSignatureOrigin = RelationshipKind(rawValue: "pkg:digital-signature/origin")

    private static let sheetKinds: Set<RelationshipKind> = [
        worksheet, chartsheet, dialogsheet, xlMacrosheet, xlIntlMacrosheet,
    ]

    public var isSheet: Bool { Self.sheetKinds.contains(self) }

    /// False for "unknown:…": such a type is never treated as a known one.
    public var isKnown: Bool { !rawValue.hasPrefix("unknown:") }

    public static func < (lhs: RelationshipKind, rhs: RelationshipKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    private static let prefixes: [(uri: String, short: String, conformance: Conformance?)] = [
        ("http://schemas.openxmlformats.org/officeDocument/2006/relationships/", "", .transitional),
        ("http://purl.oclc.org/ooxml/officeDocument/relationships/", "", .strict),
        ("http://schemas.openxmlformats.org/package/2006/relationships/", "pkg:", nil),
    ]
    /// Misspelled types seen in real files, mapped to the type the writer meant.
    private static let aliases: [(uri: String, kind: String)] = [
        (
            "http://schemas.openxmlformats.org/officedocument/2006/relationships/metadata/core-properties",
            "pkg:metadata/core-properties"
        )
    ]
    private static let microsoft = "http://schemas.microsoft.com/office/"
    /// Microsoft types whose path goes on below "relationships/". Only whole URIs are listed: taking the last
    /// segment of any Microsoft URI would let an unrelated type pose as a known one.
    private static let nested: [(path: String, kind: String)] = [
        ("2006/relationships/ui/userCustomization", "ms:userCustomization"),  // [MS-CUSTOMUI] 2.1.1
        // not verified against a specification
        ("2006/relationships/ui/extensibility", "ms:extensibility"),
        ("2007/relationships/ui/extensibility", "ms:extensibility"),
        // seen in real files, not verified against a specification
        ("2006/relationships/xlExternalLinkPath/xlPathMissing", "ms:xlPathMissing"),
        ("2006/relationships/xlExternalLinkPath/xlStartup", "ms:xlStartup"),
    ]

    /// Byte comparison: `String` equality would accept canonically equivalent spellings.
    static func normalize(_ uri: String) -> (kind: String, conformance: Conformance?) {
        for alias in aliases where alias.uri.utf8.elementsEqual(uri.utf8) {
            return (alias.kind, nil)
        }
        for prefix in prefixes where uri.utf8.starts(with: prefix.uri.utf8) {
            let rest = String(decoding: uri.utf8.dropFirst(prefix.uri.utf8.count), as: UTF8.self)
            // a ":" in the rest could pose as a type of another namespace ("ms:vbaProject")
            if rest.isEmpty || rest.contains(":") { break }
            return (prefix.short + rest, prefix.conformance)
        }
        if uri.utf8.starts(with: microsoft.utf8) {
            let path = uri.utf8.dropFirst(microsoft.utf8.count)
            for entry in nested where path.elementsEqual(entry.path.utf8) {
                return (entry.kind, nil)
            }
            let segments = uri.split(separator: "/")
            if segments.count >= 2, segments[segments.count - 2] == "relationships", let last = segments.last {
                return ("ms:" + last, nil)
            }
        }
        return ("unknown:" + uri, nil)
    }
}

public enum RelationshipTarget: Sendable, Hashable {
    case part(PartName)  // resolved; spelled exactly as the ZIP entry
    case missingPart(PartName)  // resolved, not in the package: a broken relationship
    case external(String)  // TargetMode="External"; an address: modules wrap it in SensitiveText(.address)
    case fragment  // starts with "#": a location inside the workbook, not a part (A-01 §2.4)

    /// Of a part, be it in the package or not.
    public var partName: PartName? {
        switch self {
        case .part(let name), .missingPart(let name): name
        case .external, .fragment: nil
        }
    }
}

/// Never Encodable: it holds external addresses in clear.
public struct Relationship: Sendable, Hashable {
    public let source: PartName?  // nil = package root
    public let id: String
    public let typeURI: String
    public let kind: RelationshipKind
    public let conformance: Conformance?  // by URI prefix; nil for package-level and Microsoft types
    public let target: RelationshipTarget

    /// The relationships of one `.rels` part in file order. A `Relationship` element without `Id`, `Type` or
    /// `Target`, or with an unknown `TargetMode`, refuses the whole part: guessing an edge is not safe.
    static func parse(
        _ bytes: [UInt8], source: PartName?, index: PackageIndex, limits: ReadLimits
    ) throws(PartReadError) -> [Relationship] {
        let parsed = try parseAllowingHollow(bytes, source: source, index: index, limits: limits)
        guard !parsed.isHollow else { throw PartReadError.xml(line: 0, column: 0, offset: 0) }
        return parsed.relationships
    }

    /// As `parse`, but tells of a part that holds nothing but the one relationship Google Sheets writes for the cache of
    /// a pivot table: `externalLinkPath`, external, without `Id` and `Target`. Nothing can refer to it and it leads
    /// nowhere, so it is no edge. Whether its owner is such a cache is for the caller to ask.
    static func parseAllowingHollow(
        _ bytes: [UInt8], source: PartName?, index: PackageIndex, limits: ReadLimits
    ) throws(PartReadError) -> (relationships: [Relationship], isHollow: Bool) {
        let handler = RelationshipsHandler()
        let reader = XMLReader(vocabulary: RelationshipsHandler.vocabulary, limits: limits, stopsOnCancellation: false)
        _ = try reader.parse(MemoryByteSource(bytes), handler: handler)
        let isHollow = handler.hollowCount == 1 && handler.childCount == 1
        guard !handler.isInvalid, isHollow || handler.hollowCount == 0 else {
            throw PartReadError.xml(line: 0, column: 0, offset: 0)
        }
        let relationships = handler.items.map { item in
            let type = RelationshipKind.normalize(item.type)
            let target: RelationshipTarget
            if item.isExternal {
                target = .external(item.target)
            } else if item.target.hasPrefix("#") {
                target = .fragment
            } else {
                let resolved = PartName.resolve(target: item.target, from: source)
                if let part = index.entry(for: resolved)?.part {
                    target = .part(part)
                } else {
                    target = .missingPart(resolved)
                }
            }
            return Relationship(
                source: source, id: item.id, typeURI: item.type, kind: RelationshipKind(rawValue: type.kind),
                conformance: type.conformance, target: target)
        }
        return (relationships, isHollow)
    }
}

private final class RelationshipsHandler: XMLEventHandler {
    private static let element = XMLName(.packageRelationships, "Relationship")
    private static let idAttribute = XMLName(nil, "Id")
    private static let typeAttribute = XMLName(nil, "Type")
    private static let targetAttribute = XMLName(nil, "Target")
    private static let modeAttribute = XMLName(nil, "TargetMode")
    static let vocabulary = XMLVocabulary([element, idAttribute, typeAttribute, targetAttribute, modeAttribute])

    private let elementID = vocabulary.id(of: element)
    private let idID = vocabulary.id(of: idAttribute)
    private let typeID = vocabulary.id(of: typeAttribute)
    private let targetID = vocabulary.id(of: targetAttribute)
    private let modeID = vocabulary.id(of: modeAttribute)

    private(set) var items: [(id: String, type: String, target: String, isExternal: Bool)] = []
    private(set) var isInvalid = false
    private(set) var hollowCount = 0
    private(set) var childCount = 0

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.depth > 0 else { return .proceed }
        childCount += 1
        guard element.name == elementID, let idID, let typeID, let targetID, let modeID else { return .skipChildren }
        let mode = element.attribute(modeID) ?? "Internal"
        guard let id = element.attribute(idID), let type = element.attribute(typeID),
            let target = element.attribute(targetID), mode == "Internal" || mode == "External"
        else {
            if Self.isHollow(element) {
                hollowCount += 1
                return .skipChildren
            }
            isInvalid = true
            return .stop
        }
        items.append((id, type, target, mode == "External"))
        return .skipChildren
    }

    /// Two attributes and no other.
    private static func isHollow(_ element: borrowing XMLStartElement) -> Bool {
        let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/externalLinkPath"
        var found: [String] = []
        element.forEachNamedAttribute { name, namespace, value in
            found.append(namespace == nil ? "\(name)=\(value)" : "")
        }
        return found.count == 2
            && Set(found.map { Array($0.utf8) })
                == [Array("Type=\(type)".utf8), Array("TargetMode=External".utf8)]
    }
}
