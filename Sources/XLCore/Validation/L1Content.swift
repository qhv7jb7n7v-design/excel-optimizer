import XLPackage

// L1 of a copy with corrected content (ADR-0015; design 7.1, section 3). What a correction may do to the package is a
// closed list, and the two packages answer for it, not the plan:
// - only a calculation chain may be gone, together with its relationship and its `Override`;
// - an edited part is XML in both versions, with the same root;
// - a relationship may be cut or led elsewhere only if the source does not hold its target, and a new one may only bind
//   a sheet that nothing led to;
// - only an `Override` of a part that is not there may be cut, and none is added;
// - the copy has no write blocker, and the source none but `brokenRelationship`.
// Texts and places are for L2.

/// What a plan of corrections does to the parts, for L1 to hold against the copy.
public struct ContentL1Plan: Sendable, Hashable {
    /// Every part that is not copied as it is, `.rels` and `[Content_Types].xml` included; not the calculation chain.
    public let edited: Set<PartName>
    /// The deleted calculation chain. That it is one, L1 finds out itself.
    public let calculationChain: PartName?
    private let keys: Set<String>

    public init(edited: Set<PartName>, calculationChain: PartName?) {
        self.edited = edited
        self.calculationChain = calculationChain
        keys = Set(edited.map(\.asciiLowercased))
    }

    func edits(_ part: PartName) -> Bool { keys.contains(part.asciiLowercased) }
}

extension L1Run {
    /// The gates, and L1-3 of the deleted part: before any entry is compared.
    func checkContentPlan(
        _ plan: ContentL1Plan, source: PreflightResult, index: PackageIndex, result: PackageIndex, reader: ZipPackage,
        limits: ReadLimits
    ) {
        // such a source should not have got here: `.xlsb`, an add-in, a damaged archive
        if source.policy.writeScope != .full
            || source.policy.writeBlockers.contains(where: { $0 != .brokenRelationship })
        {
            fail(.packageReadable, .sourceUnavailable)
        }
        let chain = plan.calculationChain?.asciiLowercased
        let absent = plan.edited.filter { index.entry(for: $0)?.part == nil || $0.asciiLowercased == chain }
        if !absent.isEmpty { fail(.editedParts, .sourceUnreadable, absent.map { .part($0) }) }

        guard let chain = plan.calculationChain else { return }
        guard let part = index.entry(for: chain)?.part, let graph = source.context?.graph,
            RemovablePart.kind(
                of: part, in: graph, package: reader, witness: PartWitness(reader, limits: limits), limits: limits)
                == .calcChain
        else {
            fail(.entrySet, .partNotRemovable, [.part(chain)])
            return
        }
    }

    /// L1-6 of an edited part. L2 compares it to the byte; here it must only still be the part it was.
    func checkCorrected(
        _ sourcePart: PartName, _ resultPart: PartName, plan: ContentL1Plan, source: PreflightResult,
        sourceReader: ZipPackage, resultReader: ZipPackage, limits: ReadLimits
    ) throws(L1ValidationError) {
        let subject = ObjectRef.part(sourcePart)
        let before = XMLModel.read(sourcePart, from: sourceReader, limits: limits)
        if Task.isCancelled { throw .cancelled }
        let after = XMLModel.read(resultPart, from: resultReader, limits: limits)
        if Task.isCancelled { throw .cancelled }
        guard case .success(let old) = before else {
            // a part that cannot be read whole is copied as it is
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        let new: XMLModel
        switch after {
        case .success(let model): new = model
        case .failure(.xml), .failure(.dtdForbidden):
            fail(.editedParts, .malformedXML, [subject])
            return
        case .failure:
            fail(.editedParts, .resultUnreadable, [subject])
            return
        }
        if old.root != new.root || old.conformance != new.conformance { fail(.editedParts, .rootChanged, [subject]) }

        if sourcePart.asciiLowercased == PartName.contentTypes.asciiLowercased {
            checkTypes(old, new, plan: plan, names: EntryNames(sourceReader.index), subject: subject)
        } else if sourcePart.relationshipsSource != nil {
            guard
                let before = try? PackageGraphBuilder.readRelationships(sourceReader, part: sourcePart, limits: limits)
            else {
                fail(.editedParts, .sourceUnreadable, [subject])
                return
            }
            guard
                let after = try? PackageGraphBuilder.readRelationships(resultReader, part: resultPart, limits: limits)
            else {
                fail(.editedParts, .resultUnreadable, [subject])
                return
            }
            checkRelationships(
                before, after, plan: plan, source: source, names: EntryNames(sourceReader.index), subject: subject)
        }
    }

    /// The `Override`s are the source's, in order, without some that name no part or the chain.
    private func checkTypes(
        _ old: XMLModel, _ new: XMLModel, plan: ContentL1Plan, names: EntryNames, subject: ObjectRef
    ) {
        if old.defaults != new.defaults { fail(.editedParts, .modelDiffers, [subject]) }
        var kept = new.overrides[...]
        var isLost = false
        for item in old.overrides {
            if kept.first == item {
                kept.removeFirst()
                continue
            }
            let name = item.first.flatMap { $0 }.map { PartName(rawValue: String(decoding: $0, as: UTF8.self)) }
            let mayGo = name.map { isChain($0, plan) || !names.mayHold($0) } ?? false
            if !mayGo { isLost = true }
        }
        if isLost { fail(.opcIntegrity, .declarationLost, [subject]) }
        // new, changed or in another order
        if !kept.isEmpty { fail(.editedParts, .modelDiffers, [subject]) }
    }

    private func checkRelationships(
        _ before: [Relationship], _ after: [Relationship], plan: ContentL1Plan, source: PreflightResult,
        names: EntryNames, subject: ObjectRef
    ) {
        var left: [Edge: Int] = [:]
        for relationship in after { left[Edge(relationship), default: 0] += 1 }
        let renamed = Self.renamed(before, after)
        var isLost = false
        for relationship in before {
            let edge = Edge(relationship)
            if let count = left[edge], count > 0 {
                left[edge] = count - 1
                continue
            }
            if let better = renamed[edge]?.first(where: { left[$0, default: 0] > 0 }) {
                left[better] = 0
                continue
            }
            let mayGo =
                switch relationship.target {
                case .part(let target): isChain(target, plan)
                case .missingPart(let target): !names.mayHold(target)
                case .external, .fragment: false
                }
            if !mayGo { isLost = true }
        }
        if isLost { fail(.opcIntegrity, .declarationLost, [subject]) }

        var ids: [[UInt8]: Int] = [:]
        for relationship in after { ids[Array(relationship.id.utf8), default: 0] += 1 }
        let isForged = after.contains { relationship in
            guard left[Edge(relationship), default: 0] > 0 else { return false }
            // the only relationship a correction may write: of the workbook, to a sheet nobody had
            guard relationship.kind.isSheet, case .part(let target) = relationship.target,
                let owner = relationship.source, owner.asciiLowercased == source.format.mainPart?.asciiLowercased,
                let graph = source.context?.graph
            else { return true }
            return graph.isReachable(target) || ids[Array(relationship.id.utf8)] != 1
        }
        if isForged { fail(.editedParts, .modelDiffers, [subject]) }
    }

    /// For a relationship whose `Id` was empty or stood twice, those that may be it under an `Id` of its own: it leads
    /// to the same place, and nobody had this `Id`. Whether the owner names one of the two is not seen here.
    private static func renamed(_ before: [Relationship], _ after: [Relationship]) -> [Edge: [Edge]] {
        let old = Dictionary(before.map { (Edge($0).id, 1) }, uniquingKeysWith: +)
        let new = Dictionary(after.map { (Edge($0).id, 1) }, uniquingKeysWith: +)
        let own = after.map(Edge.init).filter { !$0.id.isEmpty && new[$0.id] == 1 && old[$0.id] == nil }
        guard !own.isEmpty else { return [:] }
        let places = Dictionary(grouping: own, by: \.place)
        var found: [Edge: [Edge]] = [:]
        for edge in before.map(Edge.init) where edge.id.isEmpty || old[edge.id, default: 0] > 1 {
            found[edge] = places[edge.place]
        }
        return found
    }

    private func isChain(_ part: PartName, _ plan: ContentL1Plan) -> Bool {
        part.asciiLowercased == plan.calculationChain?.asciiLowercased
    }
}

/// A relationship by its bytes: `String` equality would accept canonically equivalent spellings. An internal target is
/// the part it means, however it is written.
private struct Edge: Hashable {
    struct Place: Hashable {
        let type, target: [UInt8]
        let kind: Int
    }

    let id, type, target: [UInt8]
    let kind: Int
    /// All but the `Id`.
    var place: Place { Place(type: type, target: target, kind: kind) }

    init(_ relationship: Relationship) {
        id = Array(relationship.id.utf8)
        type = Array(relationship.typeURI.utf8)
        switch relationship.target {
        // both the same: the chain is there in one package and not in the other
        case .part(let name), .missingPart(let name): (kind, target) = (0, Array(name.asciiLowercased.utf8))
        case .external(let address): (kind, target) = (1, Array(address.utf8))
        case .fragment: (kind, target) = (2, [])
        }
    }
}

/// The names of the entries, read more loosely than Excel does. A target the graph calls missing may still be in the
/// file under another spelling ("sheet%201.xml" and "sheet 1.xml"): then its content is not lost, and what leads to it
/// must stay (ADR-0015, section 5).
private struct EntryNames {
    private let names: Set<String>

    init(_ index: PackageIndex) {
        names = Set(index.entries.compactMap(\.part).map(Self.loose))
    }

    func mayHold(_ part: PartName) -> Bool { names.contains(Self.loose(part)) }

    private static func loose(_ part: PartName) -> String {
        let bytes = L1Run.unescaped(Array(part.rawValue.utf8)).prefix { $0 != UInt8(ascii: "#") }
        let path = String(decoding: bytes, as: UTF8.self).replacing("\\", with: "/")
        return PartName.resolve(target: path, from: nil).rawValue.lowercased()
    }
}
