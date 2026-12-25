import XLPackage

/// Who names a part that is gone, for the checks of what a copy may lack. The plan was made with `PackageGraph` and the
/// lookup of `PackageIndex`; a mistake there would be repeated by a check that asks them too. So this reads
/// `[Content_Types].xml` and every `.rels` again, reachable or not, and compares names by a rule of its own, wider than
/// that of Excel, which takes a name as it is written ("sheet 1.xml" is not "sheet%201.xml"): whatever may mean the part
/// counts as naming it, unless it is the very name of another entry. So more is refused here, never less.
struct PartWitness {
    private struct Mention {
        let isOfPackage: Bool
        let type: String
        /// The name as written, without unescaping.
        let literal: [UInt8]
    }

    private var mentions: [[UInt8]: [Mention]] = [:]
    private var types: [[UInt8]: [Mention]] = [:]
    private var entries: Set<[UInt8]> = []
    /// False: something that may name a part could not be read.
    private var isComplete = true

    init(_ package: ZipPackage, limits: ReadLimits) {
        for part in package.index.entries.compactMap(\.part) {
            let name = Self.path(Array(part.rawValue.utf8))
            entries.insert(Self.key(name))
            let isTypes = name.count == 1 && Self.key(name) == Array("/[content_types].xml".utf8)
            let isRelationships = name.count > 1 && Self.key([name[name.count - 2]]) == Array("/_rels".utf8)
            guard isTypes || isRelationships else { continue }
            let handler = WitnessHandler()
            do throws(PartReadError) {
                let bytes = try package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes)
                _ = try XMLReader(vocabulary: WitnessHandler.vocabulary, limits: limits)
                    .parse(MemoryByteSource(bytes), handler: handler)
            } catch {
                // a file of another kind in such a folder names nothing
                if isTypes || Self.key(name).suffix(5) == Array(".rels".utf8)[...] { isComplete = false }
                continue
            }
            if isTypes {
                for (name, type) in handler.overrides {
                    add(name, in: [], type: type.lowercased(), isOfPackage: false, to: \.types)
                }
            } else {
                let folder = Array(name.dropLast(2))
                let isOfPackage = folder.isEmpty && Self.key(name) == Array("/_rels/.rels".utf8)
                for (target, type) in handler.targets {
                    add(
                        target, in: target.first == "/" ? [] : folder, type: type, isOfPackage: isOfPackage,
                        to: \.mentions)
                }
            }
        }
    }

    private mutating func add(
        _ name: String, in folder: [[UInt8]], type: String, isOfPackage: Bool,
        to table: WritableKeyPath<PartWitness, [[UInt8]: [Mention]]>
    ) {
        let bytes = Array(name.utf8)
        let literal = Self.key(Self.path(bytes, in: folder))
        self[keyPath: table][Self.key(Self.path(Self.unescaped(bytes), in: folder)), default: []]
            .append(Mention(isOfPackage: isOfPackage, type: type, literal: literal))
    }

    /// No `Override` of another type, and nothing but relationships of `type` lead to the part.
    func agrees(_ part: PartName, is type: String, contentType: String, ofPackage: Bool = false) -> Bool {
        let name = Array(part.rawValue.utf8)
        let own = Self.key(Self.path(name))
        let key = Self.key(Self.path(Self.unescaped(name)))
        func mayMean(_ mention: Mention) -> Bool { mention.literal == own || !entries.contains(mention.literal) }
        let found = mentions[key, default: []].filter(mayMean)
        return isComplete && !found.isEmpty
            && types[key, default: []].filter(mayMean).allSatisfy { $0.type == contentType }
            && found.allSatisfy { $0.type.hasSuffix("/" + type) && $0.isOfPackage == ofPackage }
    }

    // MARK: names

    /// The segments of a name. `%XX` is replaced before, once: then an escaped "/" is a "/".
    private static func path(_ name: [UInt8], in folder: [[UInt8]] = []) -> [[UInt8]] {
        var segments = folder
        for segment in name.split(whereSeparator: { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }) {
            switch Array(segment) {
            case [UInt8(ascii: ".")]: continue
            case [UInt8(ascii: "."), UInt8(ascii: ".")]: _ = segments.popLast()
            case let other: segments.append(other)
            }
        }
        return segments
    }

    private static func key(_ path: [[UInt8]]) -> [UInt8] {
        path.flatMap { [UInt8(ascii: "/")] + $0.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 } }
    }

    private static func unescaped(_ name: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = []
        var rest = name[...]
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "%"), rest.count >= 2,
                let value = UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16)
            {
                bytes.append(value)
                rest = rest.dropFirst(2)
            } else {
                bytes.append(byte)
            }
        }
        return bytes
    }
}

private final class WitnessHandler: XMLEventHandler {
    private static let relationship = XMLName(.packageRelationships, "Relationship")
    private static let override = XMLName(.contentTypes, "Override")
    private static let names = ["Target", "Type", "TargetMode", "PartName", "ContentType"].map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary([relationship, override] + names)

    private let relationshipID = vocabulary.id(of: relationship)
    private let overrideID = vocabulary.id(of: override)
    private let ids = names.map { vocabulary.id(of: $0) }

    private(set) var targets: [(target: String, type: String)] = []
    private(set) var overrides: [(name: String, type: String)] = []

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        func value(_ position: Int) -> String? { ids[position].flatMap { element.attribute($0) } }
        if name == relationshipID, value(2) != "External", let target = value(0), !target.hasPrefix("#") {
            targets.append((target, value(1) ?? ""))
        } else if name == overrideID, let part = value(3) {
            overrides.append((part, value(4) ?? ""))
        }
        return .proceed
    }
}
