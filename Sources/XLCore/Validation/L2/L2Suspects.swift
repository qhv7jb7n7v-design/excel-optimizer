/// Which operations a difference may come from (О-5): a hint for people and no part of the check. It is made of the
/// differences already found, and neither `L2Report.passed` nor any comparison asks it. If it is wrong, a new write
/// without the named operations is refused like the first one.
enum L2Suspects {
    /// Sorted. Empty if something could not be read, which is no operation's doing, or if nothing in the plan fits.
    static func find(for differences: [L2Difference], in plan: ExecutionPlan) -> [OpportunityID] {
        guard !differences.isEmpty, !differences.contains(where: { $0.check == .unreadable }) else { return [] }
        var changers: [String: Set<OpportunityID>] = [:]
        for change in plan.changes { changers[change.part.asciiLowercased, default: []].formUnion(change.changedBy) }
        let everyone = changers.values.reduce(into: Set<OpportunityID>()) { $0.formUnion($1) }

        var found: Set<OpportunityID> = []
        for difference in Set(differences.map { L2Difference(part: $0.part, check: $0.check) }) {
            let here = changers[difference.part.asciiLowercased] ?? []
            let likely: Set<OpportunityID> =
                switch difference.check {
                // these stand anywhere in the workbook, also in a part the plan does not touch
                case .definedNames: everyone.filter { $0.module.rawValue == "NAME-001" }
                case .externalLinks, .linkTargets: everyone.filter { $0.module.rawValue == "LINK-001" }
                case .styles: everyone.filter { ["STYLE-002", "STYLE-003"].contains($0.module.rawValue) }
                // new numbers of links and a cut `r:id` change a sheet too
                case .content, .otherElements, .undeclaredChange, .counts: here
                case .visibleStyle, .rowAttributes, .columnAttributes, .boundary, .dimension, .formatRules:
                    here.filter { $0.module.rawValue.hasPrefix("RANGE-") }
                case .unreadable: []
                }
            found.formUnion(likely.isEmpty ? here : likely)
        }
        return found.sorted()
    }
}
