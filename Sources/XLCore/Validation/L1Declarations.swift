import XLPackage

// L1-7, what may be cut besides the parts: a relationship only together with the part it leads to or the part it
// belongs to, an `Override` only together with its part, and a `r:id` of `pageSetup` or an `externalReference` only
// together with its relationship. The two packages say what is gone; that it was in the plan is no excuse.

extension L1Run {
    func checkLostDeclarations(
        source: PackageGraph, sourceIndex: PackageIndex, result: PackageGraph?, index: PackageIndex
    ) {
        guard let result else { return }  // `checkOPC` has said it
        func isGone(_ part: PartName) -> Bool { index.entry(for: part)?.part == nil }

        let kept = Set(result.relationships.map(RelationshipKey.init))
        let relationships = source.relationships.filter { relationship in
            guard !kept.contains(RelationshipKey(relationship)) else { return false }
            // what a part that is gone referred to went with it: the address of the workbook of a link
            if let owner = relationship.source, isGone(owner) { return false }
            guard case .part(let target) = relationship.target else { return true }
            return !isGone(target)
        }
        var subjects = Set(
            relationships.map { ObjectRef.part(($0.source ?? PartName(rawValue: "/")).relationshipsPart) })

        let dangling = Set(result.contentTypes.overridesWithoutPart.map { PartName(rawValue: $0).asciiLowercased })
        let types =
            sourceIndex.parts.contains {
                source.contentTypes.hasOverride(for: $0) && !result.contentTypes.hasOverride(for: $0) && !isGone($0)
            }
            || source.contentTypes.overridesWithoutPart.contains {
                !dangling.contains(PartName(rawValue: $0).asciiLowercased)
            }
        if types { subjects.insert(.part(.contentTypes)) }

        var lost: [String: Set<[UInt8]>] = [:]
        for (owner, ids) in Self.lost(source: source, result: result) {
            lost[owner.asciiLowercased, default: []].formUnion(ids)
        }
        let reference = Removal.attribute(XMLName(.officeRelationships, "id"))
        for change in plan.changes {
            let edits: [XMLEdit] =
                switch change.action {
                case .edit(let edits): edits
                case .editSheet(let sheet): sheet.elements
                case .editFormulas(let formulas): formulas.elements
                case .delete, .recompressIfSmaller, .editStyles: []
                }
            for edit in edits {
                guard case .pageSetup(let ids) = edit.selector else { continue }
                let gone = lost[change.part.asciiLowercased] ?? []
                // the settings of the page themselves stay
                if edit.removal != reference || !ids.allSatisfy({ gone.contains(Array($0.utf8)) }) {
                    subjects.insert(.part(change.part))
                }
            }
        }
        for (part, ids) in cutLinks where !ids.isSubset(of: lost[part.asciiLowercased] ?? []) {
            subjects.insert(.part(part))
        }
        for subject in subjects.sorted() { fail(.opcIntegrity, .declarationLost, [subject]) }
    }
}

private struct RelationshipKey: Hashable {
    let owner: String?
    let id: [UInt8]

    init(_ relationship: Relationship) {
        owner = relationship.source?.asciiLowercased
        id = Array(relationship.id.utf8)
    }
}
