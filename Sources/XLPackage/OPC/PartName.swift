/// Normalized OPC part name. Percent-encoding is not decoded anywhere yet: a target spelled with `%XX` does
/// not match an entry spelled without it. To be settled before orphan parts may be removed (PKG-002).
public struct PartName: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func < (lhs: PartName, rhs: PartName) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Whose relationships a `.rels` part holds.
public enum RelationshipsSource: Sendable, Hashable {
    case packageRoot
    case part(PartName)
}

extension PartName {
    /// The name of a ZIP entry as a part name: "\" → "/", leading "/".
    public init(zipEntryName: String) {
        self.init(rawValue: "/" + zipEntryName.replacing("\\", with: "/"))
    }

    /// "/[trash]/0000.dat": what a program leaves of an old item when it updates a package in place (ECMA-376,
    /// part 2). It is no part and has no content type by design; Excel opens workbooks with them (card A-09, 6).
    public var isTrashItem: Bool {
        let name = asciiLowercased
        guard name.utf8.count == 17, name.hasPrefix("/[trash]/"), name.hasSuffix(".dat") else { return false }
        return name.utf8.dropFirst(9).prefix(4).allSatisfy {
            0x30...0x39 ~= $0 || 0x61...0x66 ~= $0
        }
    }

    public static let contentTypes = PartName(rawValue: "/[Content_Types].xml")
    public static let rootRelationships = PartName(rawValue: "/_rels/.rels")

    /// `dir(P)/_rels/name(P).rels`.
    public var relationshipsPart: PartName {
        let slash = rawValue.lastIndex(of: "/")
        let directory = slash.map { String(rawValue[..<$0]) } ?? ""
        let name = slash.map { String(rawValue[rawValue.index(after: $0)...]) } ?? rawValue
        return PartName(rawValue: "\(directory)/_rels/\(name).rels")
    }

    /// The key of OPC part name equivalence: ASCII letters in lower case.
    public var asciiLowercased: String { PackageIndex.key(rawValue) }

    /// nil = not a relationship part.
    public var relationshipsSource: RelationshipsSource? {
        var segments = rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count >= 3, let file = segments.popLast(), let folder = segments.popLast(),
            PackageIndex.key(folder) == "_rels", PackageIndex.key(file).hasSuffix(".rels")
        else { return nil }
        let name = String(file.unicodeScalars.dropLast(5))
        if name.isEmpty { return segments == [""] ? .packageRoot : nil }
        return .part(PartName(rawValue: (segments + [name]).joined(separator: "/")))
    }

    /// OPC extension: the text after the last "." of the last segment, lower-cased ("/_rels/.rels" → "rels").
    public var opcExtension: String {
        let last = rawValue.split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        guard let dot = last.unicodeScalars.lastIndex(of: ".") else { return "" }
        return String(last.unicodeScalars[last.unicodeScalars.index(after: dot)...]).lowercased()
    }

    /// The merge of the reference prototypes, `posixpath.normpath(join(dir(source), target))`: a target that
    /// starts with "/" is absolute, ".." never leaves the root. `source` nil is the package root.
    public static func resolve(target: String, from source: PartName?) -> PartName {
        var path = target
        if !target.hasPrefix("/") {
            let base = source.map(\.rawValue) ?? "/"
            let slash = base.lastIndex(of: "/")
            path = (slash.map { String(base[..<$0]) } ?? "") + "/" + target
        }
        var segments: [Substring] = []
        for segment in path.split(separator: "/") {
            if segment == "." { continue }
            if segment == ".." {
                _ = segments.popLast()
            } else {
                segments.append(segment)
            }
        }
        // exactly two leading slashes keep their meaning (a network path), so such a target names no part
        let root = path.hasPrefix("//") && !path.hasPrefix("///") ? "//" : "/"
        return PartName(rawValue: root + segments.joined(separator: "/"))
    }
}
