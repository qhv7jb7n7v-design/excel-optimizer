public struct UnreadablePart: Sendable, Equatable {
    public let part: PartName
    public let error: PartReadError
}

/// Content types, relationships, reachability and orphans of one package (F-03).
/// Never Encodable: it holds external addresses in clear.
public struct PackageGraph: Sendable {
    public let contentTypes: ContentTypes
    public let relationships: [Relationship]  // sorted by (source, id), the package root first
    public let unreadableRelationshipParts: [UnreadablePart]
    /// Relationship parts of pivot caches from Google Sheets whose one relationship has no `Id` and no `Target`; sorted.
    /// Excel opens such a workbook. The relationship is no edge and stands in no list here; the part must be copied as
    /// it is, so whoever wants to edit it has to refuse (F-01, section 13).
    public let hollowRelationshipParts: [PartName]
    public let duplicateRelationshipIds: [Relationship]  // second and later occurrences
    public let orphans: [PartName]  // sorted
    public let partsWithoutContentType: [PartName]  // sorted
    /// What is left of old items of the package, "/[trash]/HHHH.dat": no part, so it has no content type by design.
    /// Excel opens a workbook with such items only when they are cleaned: four bytes FF, then zeros or nothing. An item
    /// that a relationship leads to is a part.
    public let trashItems: Set<PartName>

    private let bySource: [PartName?: [Relationship]]
    private let byTarget: [PartName: [Relationship]]
    private let sharedTargets: Set<PartName>
    private let byId: [PartName?: [[UInt8]: Int]]  // position in the source's list; -1 if the id is repeated
    private let reachable: Set<String>  // ASCII-lower-cased part names

    init(
        contentTypes: ContentTypes, inFileOrder: [Relationship], unreadable: [UnreadablePart],
        hollow: [PartName], reachable: Set<String>, parts: [PartName], cleaned: Set<PartName>
    ) {
        self.contentTypes = contentTypes
        self.reachable = reachable
        unreadableRelationshipParts = unreadable.sorted { $0.part < $1.part }
        hollowRelationshipParts = hollow.sorted()
        // ids are ordered by their bytes, as they are compared; the position keeps repeated ids in file order
        relationships = inFileOrder.enumerated()
            .sorted { lhs, rhs in
                let (left, right) = (lhs.element.source?.rawValue ?? "", rhs.element.source?.rawValue ?? "")
                if left != right { return left < right }
                if lhs.element.id.utf8.elementsEqual(rhs.element.id.utf8) { return lhs.offset < rhs.offset }
                return lhs.element.id.utf8.lexicographicallyPrecedes(rhs.element.id.utf8)
            }
            .map(\.element)

        var bySource: [PartName?: [Relationship]] = [:]
        var byTarget: [PartName: [Relationship]] = [:]
        var sharedTargets: Set<PartName> = []
        var duplicates: [Relationship] = []
        var byId: [PartName?: [[UInt8]: Int]] = [:]
        var previous: Relationship?
        for relationship in relationships {
            let id = Array(relationship.id.utf8)
            let position = byId[relationship.source]?[id] == nil ? bySource[relationship.source]?.count ?? 0 : -1
            byId[relationship.source, default: [:]][id] = position
            bySource[relationship.source, default: []].append(relationship)
            if case .part(let target) = relationship.target {
                if let first = byTarget[target]?.first,
                    first.source != relationship.source || !first.id.utf8.elementsEqual(relationship.id.utf8)
                {
                    sharedTargets.insert(target)
                }
                byTarget[target, default: []].append(relationship)
            }
            if let previous, previous.source == relationship.source,
                previous.id.utf8.elementsEqual(relationship.id.utf8)
            {
                duplicates.append(relationship)
            }
            previous = relationship
        }
        self.bySource = bySource
        self.byTarget = byTarget
        self.sharedTargets = sharedTargets
        self.byId = byId
        duplicateRelationshipIds = duplicates
        orphans = parts.filter { !reachable.contains(PackageIndex.key($0.rawValue)) }
        partsWithoutContentType = parts.filter {
            PackageIndex.key($0.rawValue) != PackageIndex.key(PartName.contentTypes.rawValue)
                && contentTypes.contentType(of: $0) == nil
        }
        trashItems = Set(partsWithoutContentType.filter { cleaned.contains($0) && byTarget[$0] == nil })
    }

    public func relationships(from source: PartName?) -> [Relationship] {
        bySource[source] ?? []
    }

    /// nil also if the id is repeated: which relationship is meant is not guessed.
    /// Ids are compared by their bytes, never as Unicode strings. Constant time.
    public func relationship(from source: PartName?, id: String) -> Relationship? {
        guard let position = byId[source]?[Array(id.utf8)], position >= 0 else { return nil }
        return relationships(from: source)[position]
    }

    /// Also true for a repeated id. Constant time.
    public func hasRelationship(from source: PartName?, id: String) -> Bool {
        byId[source]?[Array(id.utf8)] != nil
    }

    public func incoming(to part: PartName) -> [Relationship] {
        byTarget[part] ?? []
    }

    /// Whether relationships of different sources or ids lead to the part; repeats of one id count once. Constant
    /// time, however many there are.
    public func isSharedTarget(_ part: PartName) -> Bool {
        sharedTargets.contains(part)
    }

    /// `[Content_Types].xml`, `/_rels/.rels` and the `.rels` of a reachable part are reachable.
    public func isReachable(_ part: PartName) -> Bool {
        reachable.contains(PackageIndex.key(part.rawValue))
    }

    public var brokenRelationships: [Relationship] {
        relationships.filter {
            if case .missingPart = $0.target { true } else { false }
        }
    }
}
