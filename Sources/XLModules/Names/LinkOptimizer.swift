// LINK-001 — unused external links (techcard LINK-001, design 4.2, ADR-0013).
//
// Detection only. Which links go depends on the names selected with them, so the operation carries the graph and the
// Planner answers; this module asks the same Planner and never counts links itself.

import XLCore
import XLPackage

/// Offers to delete the external links no formula refers to, with the saved data of their workbooks, and to renumber
/// the ones that stay. MEDIUM.
public struct LinkOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "LINK-001")
    public var id: ModuleID { Self.moduleID }

    /// Confirmations the user has refused.
    private let declined: Set<WriteConfirmation>
    private let factory = FindingFactory(module: LinkOptimizer.moduleID)

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    private static let opportunityID = OpportunityID(rawValue: moduleID.rawValue)

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty,
            !declined.contains(.externalLinkRemoval),
            let use = try await BookUse.load(from: package, context: context), use.linkCount > 0
        else { return OptimizerOutput() }
        guard let basis = use.basis else { return OptimizerOutput(findings: use.obstacleFindings(factory)) }

        let count = TextArgument.integer(Int64(use.linkCount))
        let kept = use.linksWithParts.first.map { first in
            [
                factory.finding(
                    "linkHasParts", .warning, arguments: [.part(first), .integer(Int64(use.linksWithParts.count))],
                    subjects: use.linksWithParts.prefix(BookUse.subjectLimit).map { .part($0) })
            ]
        }
        let plan: ExecutionPlan
        switch try Self.firstRemoval(basis, context.policy) {
        case .plan(let found): plan = found
        case .refused(let refusal):
            return OptimizerOutput(
                findings: [factory.finding(refusal.rawValue, .warning, arguments: [count])] + (kept ?? []))
        case .nothing:
            return OptimizerOutput(findings: kept ?? [factory.finding("nothingUnused", .info, arguments: [count])])
        }
        if let problem = try problem(basis, plan, package, context) { return OptimizerOutput(findings: [problem]) }

        let bytes = plan.changes.reduce(Int64(0)) { sum, change in
            guard case .delete = change.action else { return sum }
            return sum + (context.index.entry(for: change.part)?.footprint ?? 0)
        }
        let opportunity = OptimizationOpportunity(
            id: Self.opportunityID, module: id, risk: .medium, confirmations: [.externalLinkRemoval],
            heuristic: SizeEstimate(bytes: bytes, confidence: Fixed1(rounding: 0.5)),
            changeSet: ChangeSet([], book: BookChange(basis: basis, part: .links)))
        return OptimizerOutput(
            opportunities: [opportunity],
            findings: (kept ?? []) + use.warningFindings(factory, [.vba, .vbaUnreadable, .activeXBinary]))
    }

    private enum Removal {
        case plan(ExecutionPlan)
        /// Links could go, but not with any choice of names: a number that has to change stands where we do not edit.
        case refused(LinkRefusal)
        case nothing
    }

    /// The first choice of names that lets a link go: those ticked by default, all, none, then any other. More names
    /// do not always help: another link may go with them, and its going may move a number that cannot be moved.
    private static func firstRemoval(_ basis: BookBasis, _ policy: FormatPolicy) throws -> Removal {
        let present = Set(basis.candidates.map(\.group))
        let groups = NameGroup.allCases.filter(present.contains)
        let names = groups.map { group in
            OptimizationOpportunity(
                id: NameOptimizer.opportunityID(of: group), risk: .medium,
                confirmations: NameOptimizer.confirmations(of: group),
                changeSet: ChangeSet([], book: BookChange(basis: basis, part: .names(group))))
        }
        let links = OptimizationOpportunity(
            id: opportunityID, risk: .medium, confirmations: [.externalLinkRemoval],
            changeSet: ChangeSet([], book: BookChange(basis: basis, part: .links)))
        let planner = try Planner(policy: policy, opportunities: names + [links])

        var choices: [Set<NameGroup>] = [present.intersection(NameOptimizer.groupsTickedByDefault), present, []]
        for bits in 0..<(1 << groups.count) {
            choices.append(Set(groups.indices.filter { bits & 1 << $0 != 0 }.map { groups[$0] }))
        }
        var seen: Set<Set<NameGroup>> = []
        var refusal: LinkRefusal?
        for choice in choices where seen.insert(choice).inserted {
            try Task.checkCancellation()
            let plan = try planner.plan(selection: Set(choice.map(NameOptimizer.opportunityID) + [opportunityID]))
            if plan.book?.removedLinks.isEmpty == false { return .plan(plan) }
            refusal = refusal ?? plan.book?.linkRefusal
            // without a refusal more names only free more links, so what all of them do not free stays
            if choice == present, refusal == nil { return .nothing }
        }
        return refusal.map { .refused($0) } ?? .nothing
    }

    // MARK: whether the links can be cut (design 4.2, К-4)

    /// Of any link that may go with some choice of names. What the write or L1 would refuse is not offered: it would
    /// take the other operations with it.
    private func problem(
        _ basis: BookBasis, _ plan: ExecutionPlan, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Finding? {
        let links = basis.links.filter { !$0.isHeld }
        for link in links {
            try Task.checkCancellation()
            guard try DeletedPartCheck.isExternalLink(link.part, of: basis.workbook, package, context) else {
                return factory.finding(
                    "notExternalLink", .warning, arguments: [.part(link.part)], subjects: [.part(link.part)])
            }
        }
        let ids = Set(links.map(\.relationship))
        let isUsed: Bool?
        do {
            isUsed = try Self.isUsedElsewhere(ids, in: basis.workbook, package, context.limits)
        } catch let error as PartReadError {
            if case .io = error { throw error }
            isUsed = nil
        }
        switch isUsed {
        case false?: break
        case true?:
            return factory.finding(
                "relationshipUsed", .warning, arguments: [.part(basis.workbook)], subjects: [.part(basis.workbook)])
        case nil: return factory.partUnreadable(basis.workbook, .malformed)
        }

        guard let overrides = try ContentTypeOverrides.read(package, limits: context.limits) else {
            return factory.partUnreadable(.contentTypes, .malformed)
        }
        let parts = Set(links.map(\.part)).sorted()
        if let problem = try PackageEdits.problem(cuttingOverridesOf: parts, overrides, package, context.limits) {
            return factory.partUnreadable(.contentTypes, problem)
        }
        let rels = basis.workbook.relationshipsPart
        let relationshipsPart = context.index.entry(for: rels)?.part ?? rels
        if let problem = try PackageEdits.problem(
            cutting: ids.sorted(), from: relationshipsPart, package, context.limits)
        {
            return factory.partUnreadable(relationshipsPart, problem)
        }
        for change in plan.changes where change.part == basis.workbook {
            guard case .editFormulas(let edit) = change.action else { continue }
            if case .failure(let problem) = try BookEdits.locate(edit, in: change.part, package, context.limits) {
                return factory.partUnreadable(change.part, problem)
            }
        }
        return nil
    }

    /// Whether the workbook names one of the relationships anywhere but in its list of links.
    private static func isUsedElsewhere(
        _ ids: Set<String>, in workbook: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Bool {
        let handler = OtherUses(ids)
        _ = try readXML(package.stream(workbook), vocabulary: OtherUses.vocabulary, limits: limits, handler: handler)
        return handler.found
    }

    private final class OtherUses: XMLEventHandler {
        private static let reference = XMLName(.spreadsheetML, "externalReference")
        static let vocabulary = XMLVocabulary([reference])
        private static let referenceID = vocabulary.id(of: reference)

        private let ids: Set<String>
        private(set) var found = false

        init(_ ids: Set<String>) { self.ids = ids }

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            // `BookUse` has seen that the links are in their list
            if element.name != nil, element.name == Self.referenceID { return .proceed }
            found = element.attributes(in: .officeRelationships).contains { ids.contains($0.value) }
            return found ? .stop : .proceed
        }
    }
}
