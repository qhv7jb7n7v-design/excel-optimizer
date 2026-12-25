/// Reads the metadata parts of a package and builds its graph (F-03).
public enum PackageGraphBuilder {
    /// Real packages hold a few megabytes of relationships. All `.rels` together may take this many times
    /// `maxMetadataPartBytes`; their number is bounded separately, by `ReadLimits.maxRelationships`.
    private static let relationshipBytesFactor: Int64 = 8

    /// Breadth-first from `/_rels/.rels`; every reachable `.rels` is read whole. A part that cannot be read
    /// does not stop the walk: it is listed and its source gets no outgoing relationships (R-11).
    public static func build(_ package: ZipPackage, contentTypes: ContentTypes, limits: ReadLimits) -> PackageGraph {
        let index = package.index
        var relationships: [Relationship] = []
        var unreadable: [UnreadablePart] = []
        var reached: Set<String> = []
        var (allowance, overflow) = limits.maxMetadataPartBytes.multipliedReportingOverflow(
            by: relationshipBytesFactor)
        if overflow { allowance = .max }

        var queue: [PartName?] = [nil]  // nil = the package root
        var next = 0
        var visited: Set<String> = []
        while next < queue.count {
            let source = queue[next]
            next += 1
            let name = source?.relationshipsPart ?? .rootRelationships
            guard let entry = index.entry(for: name), let part = entry.part else { continue }
            do throws(PartReadError) {
                guard entry.uncompressedSize <= allowance else { throw PartReadError.limitExceeded(.total) }
                allowance -= entry.uncompressedSize
                let found = try readRelationships(package, part: part, limits: limits)
                // the part is taken whole or not at all
                guard found.count <= limits.maxRelationships - relationships.count else {
                    throw PartReadError.limitExceeded(.total)
                }
                for relationship in found {
                    relationships.append(relationship)
                    guard case .part(let target) = relationship.target,
                        visited.insert(PackageIndex.key(target.rawValue)).inserted
                    else { continue }
                    reached.insert(PackageIndex.key(target.rawValue))
                    queue.append(target)
                }
            } catch {
                unreadable.append(UnreadablePart(part: part, error: error))
            }
        }

        let parts = index.parts
        // a relationship part is live if and only if its source part is
        var live = reached
        for part in parts {
            switch part.relationshipsSource {
            case .packageRoot: live.insert(PackageIndex.key(part.rawValue))
            case .part(let source):
                if reached.contains(PackageIndex.key(source.rawValue)) {
                    live.insert(PackageIndex.key(part.rawValue))
                } else {
                    live.remove(PackageIndex.key(part.rawValue))
                }
            case nil: break
            }
        }
        live.insert(PackageIndex.key(PartName.contentTypes.rawValue))
        return PackageGraph(
            contentTypes: contentTypes, inFileOrder: relationships, unreadable: unreadable, reachable: live,
            parts: parts, cleaned: cleanedTrash(of: package, limits: limits))
    }

    /// The items of "/[trash]" whose bytes hold nothing, as `PackageGraph.trashItems` needs them.
    private static func cleanedTrash(of package: ZipPackage, limits: ReadLimits) -> Set<PartName> {
        var found: Set<PartName> = []
        var allowance = limits.maxMetadataPartBytes  // for all of them
        for entry in package.index.entries {
            guard let part = entry.part, part.isTrashItem, entry.uncompressedSize <= allowance else { continue }
            allowance -= entry.uncompressedSize
            guard let bytes = try? metadata(part, of: package, limits: limits), bytes.count >= 4,
                bytes.prefix(4).allSatisfy({ $0 == 0xFF }), bytes.dropFirst(4).allSatisfy({ $0 == 0 })
            else { continue }
            found.insert(part)
        }
        return found
    }

    public static func readContentTypes(
        _ package: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> ContentTypes {
        let bytes = try metadata(.contentTypes, of: package, limits: limits)
        return try ContentTypes.parse(bytes, index: package.index, limits: limits)
    }

    /// The relationships held by the `.rels` part `part`, in file order.
    public static func readRelationships(
        _ package: ZipPackage, part: PartName, limits: ReadLimits
    ) throws(PartReadError) -> [Relationship] {
        guard let owner = part.relationshipsSource else { throw PartReadError.missing }
        let source: PartName?
        switch owner {
        case .packageRoot: source = nil
        // spelled as the ZIP entry, like every other part name of the graph
        case .part(let name): source = package.index.entry(for: name)?.part ?? name
        }
        let bytes = try metadata(part, of: package, limits: limits)
        return try Relationship.parse(bytes, source: source, index: package.index, limits: limits)
    }

    /// A whole metadata part, size and CRC checked before any XML is looked at.
    private static func metadata(
        _ part: PartName, of package: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> [UInt8] {
        try package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes)
    }
}
