import XLPackage

// L1-7, what may be cut besides the parts: a relationship or an `Override` only together with the part it is about,
// and a `r:id` of `pageSetup` only together with its relationship. The two packages say what is gone; that it was
// in the plan is no excuse.

extension L1Run {
    func checkLostDeclarations(
        source: PackageGraph, sourceIndex: PackageIndex, result: PackageGraph?, index: PackageIndex
    ) {
        guard let result else { return }  // `checkOPC` has said it
        func isGone(_ part: PartName) -> Bool { index.entry(for: part)?.part == nil }

        let kept = Set(result.relationships.map(RelationshipKey.init))
        let relationships = source.relationships.filter { relationship in
            guard !kept.contains(RelationshipKey(relationship)) else { return false }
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
                case .delete, .recompressIfSmaller: []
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
