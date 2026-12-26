/// A relationship to a worksheet as it is going to be written.
package struct RestoredLink: Sendable {
    let source: PartName
    let id: String
    let sheet: PartName

    package init(source: PartName, id: String, sheet: PartName) {
        (self.source, self.id, self.sheet) = (source, id, sheet)
    }

    /// Instead of the one of this `Id`, and of any other that leads to the sheet.
    fileprivate func added(to found: [Relationship]) -> [Relationship] {
        let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
        let link = Relationship(
            source: source, id: id, typeURI: type, kind: .worksheet, conformance: .transitional, target: .part(sheet))
        return found.filter { $0.id != id && $0.target != link.target } + [link]
    }
}

/// Reads the metadata parts of a package and builds its graph (F-03).
public enum PackageGraphBuilder {
    /// Real packages hold a few megabytes of relationships. All `.rels` together may take this many times
    /// `maxMetadataPartBytes`; their number is bounded separately, by `ReadLimits.maxRelationships`.
    private static let relationshipBytesFactor: Int64 = 8

    /// Breadth-first from `/_rels/.rels`; every reachable `.rels` is read whole. A part that cannot be read
    /// does not stop the walk: it is listed and its source gets no outgoing relationships (R-11).
    public static func build(_ package: ZipPackage, contentTypes: ContentTypes, limits: ReadLimits) -> PackageGraph {
        build(package, contentTypes: contentTypes, limits: limits, restoring: nil)
    }

    package static func build(
        _ package: ZipPackage, contentTypes: ContentTypes, limits: ReadLimits, restoring link: RestoredLink?
    ) -> PackageGraph {
        let index = package.index
        var relationships: [Relationship] = []
        var unreadable: [UnreadablePart] = []
        var hollow: [(part: PartName, owner: PartName)] = []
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
                let owner = try ownerOfRelationships(part, in: package)
                var (found, isHollow) = try Relationship.parseAllowingHollow(
                    metadata(part, of: package, limits: limits), source: owner, index: index, limits: limits)
                if isHollow {
                    guard let owner, try mayHaveHollow(owner, package, contentTypes, limits: limits) else {
                        throw PartReadError.xml(line: 0, column: 0, offset: 0)
                    }
                    hollow.append((part, owner))
                }
                // the part is taken whole or not at all
                guard found.count <= limits.maxRelationships - relationships.count else {
                    throw PartReadError.limitExceeded(.total)
                }
                if let link, source == link.source { found = link.added(to: found) }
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

        // who leads to the owner is known only now
        for (part, owner) in hollow
        where relationships.contains(where: { $0.target == .part(owner) && $0.kind != .pivotCacheDefinition }) {
            unreadable.append(UnreadablePart(part: part, error: .xml(line: 0, column: 0, offset: 0)))
        }
        let refused = Set(unreadable.map(\.part))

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
            contentTypes: contentTypes, inFileOrder: relationships, unreadable: unreadable,
            hollow: hollow.map(\.part).filter { !refused.contains($0) }, reachable: live, parts: parts,
            cleaned: cleanedTrash(of: package, limits: limits))
    }

    /// A definition of a pivot cache that itself names no relationship: Google writes no records, so there is nothing
    /// to name, and a name here would be of a relationship that is not there.
    private static func mayHaveHollow(
        _ owner: PartName, _ package: ZipPackage, _ contentTypes: ContentTypes, limits: ReadLimits
    ) throws(PartReadError) -> Bool {
        let type = "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotcachedefinition+xml"
        guard contentTypes.contentType(of: owner)?.lowercased() == type else { return false }
        let handler = RelationshipNameHandler()
        let reader = XMLReader(vocabulary: XMLVocabulary([]), limits: limits, stopsOnCancellation: false)
        do throws(PartReadError) {
            _ = try reader.parse(package.stream(owner), handler: handler)
        } catch {
            // a failing disk is told of; otherwise it is the list that may not stand, not its bytes that are damaged
            if case .io = error { throw error }
            return false
        }
        return !handler.isFound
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
        let source = try ownerOfRelationships(part, in: package)
        let bytes = try metadata(part, of: package, limits: limits)
        return try Relationship.parse(bytes, source: source, index: package.index, limits: limits)
    }

    /// nil: the package itself.
    private static func ownerOfRelationships(
        _ part: PartName, in package: ZipPackage
    ) throws(PartReadError) -> PartName? {
        guard let owner = part.relationshipsSource else { throw PartReadError.missing }
        return switch owner {
        case .packageRoot: nil
        // spelled as the ZIP entry, like every other part name of the graph
        case .part(let name): package.index.entry(for: name)?.part ?? name
        }
    }

    /// A whole metadata part, size and CRC checked before any XML is looked at.
    private static func metadata(
        _ part: PartName, of package: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> [UInt8] {
        try package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes)
    }
}

/// Any attribute of the relationships namespace, whatever its name.
private final class RelationshipNameHandler: XMLEventHandler {
    private(set) var isFound = false

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if !element.attributes(in: .officeRelationships).isEmpty { isFound = true }
        return isFound ? .stop : .proceed
    }
}
