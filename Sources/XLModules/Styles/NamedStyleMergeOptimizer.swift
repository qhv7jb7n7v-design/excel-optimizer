// STYLE-002 — named styles of one look become one (techcard O-06, 2.4; design 5.2, section 5, ADR-0014).
//
// Detection only: `StyleGraph` says which names look alike and which of them may go, and the Planner turns that into an
// edit of `styles.xml`.

import XLCore
import XLPackage

/// Offers to merge the named styles that look the same: the names go, the cell formats on them move to the sample of
/// the name that stays. Cells look the same, but they have another style name, and an edit of that style changes all of
/// them: MEDIUM.
public struct NamedStyleMergeOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "STYLE-002")
    public static let opportunityID = OpportunityID(rawValue: moduleID.rawValue)
    public var id: ModuleID { Self.moduleID }

    /// Confirmations the user has refused.
    private let declined: Set<WriteConfirmation>
    private let factory = FindingFactory(module: NamedStyleMergeOptimizer.moduleID)

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope != .none, context.policy.writeBlockers.isEmpty else {
            return OptimizerOutput()
        }
        let graph = try await StyleGraph.load(from: package, context: context)
        if let refusal = graph.refusal { return OptimizerOutput(findings: [finding(refusal.rawValue)]) }
        let merged = graph.mergeable
        guard context.policy.writeScope == .full, !merged.isEmpty, let basis = graph.basis else {
            return OptimizerOutput()
        }
        let subjects: [ObjectRef] = [.part(basis.part)]
        if graph.readsStyleNames {
            return OptimizerOutput(findings: [finding("macroFunction", subjects)])
        }

        let holdsMacros = MacroPresence.isLikely(in: context)
        var confirmations: [WriteConfirmation] =
            [.namedStyleMerge] + (holdsMacros ? [.macrosMayUseStyleNames] : [])
        func opportunity(_ id: OpportunityID, _ part: StyleChangePart, _ heuristic: SizeEstimate?)
            -> OptimizationOpportunity
        {
            OptimizationOpportunity(
                id: id, module: self.id, risk: part == .equalNames ? .medium : .low,
                confirmations: part == .equalNames ? confirmations : [], heuristic: heuristic,
                changeSet: ChangeSet([], styles: StyleChange(basis: basis, part: part)),
                benefit: part == .equalNames ? .tidy : .size)
        }

        // what the write would refuse is not offered: alone, and with the unused names gone before it
        let merge = opportunity(Self.opportunityID, .equalNames, nil)
        let unused = opportunity(NamedStyleOptimizer.opportunityID, .unusedNames, nil)
        var bytes: Int64 = 0
        var mergesIntoNormal = false
        for selection in [[merge], graph.removed.isEmpty ? [] : [merge, unused]] where !selection.isEmpty {
            let plan = try Planner(policy: context.policy, opportunities: selection)
                .plan(selection: Set(selection.map(\.id)))
            if plan.styles?.mergesIntoNormal == true { mergesIntoNormal = true }
            for change in plan.changes {
                guard case .editStyles(let edit) = change.action else { continue }
                switch try StyleCutCheck.locate(edit, in: change.part, package, context.limits, outcome: plan.styles) {
                case .success(let tally):
                    if selection.count == 1 { bytes = tally.names.reduce(0, +) + tally.samples.reduce(0, +) }
                case .failure(let refusal): return OptimizerOutput(findings: [finding(refusal.rawValue)])
                }
            }
        }
        // Excel drops the empty cells that now look like Normal, and macros may go through fewer rows
        if holdsMacros, mergesIntoNormal { confirmations.append(.usedRangeChange) }
        let arguments: [TextArgument] = [.integer(Int64(merged.count))]
        guard declined.isDisjoint(with: confirmations) else {
            return OptimizerOutput(findings: [
                factory.finding("duplicateNamedStyles", .info, arguments: arguments, subjects: subjects)
            ])
        }
        let saved = StyleCutCheck.compressed(bytes, of: basis.part, context)
        return OptimizerOutput(
            opportunities: [
                opportunity(
                    Self.opportunityID, .equalNames,
                    SizeEstimate(bytes: saved, confidence: Fixed1(rounding: 0.5)))
            ],
            findings: graph.macroFindings(factory),
            examples: [
                Self.opportunityID: merged.prefix(OperationExample.limit).map {
                    OperationExample(name: graph.scan.styles[$0].name)
                }
            ])
    }

    private func finding(_ code: String, _ subjects: [ObjectRef] = []) -> Finding {
        let isOrdinary = code == StyleRefusal.binaryWorkbook.rawValue || code == StyleRefusal.noStyleSheet.rawValue
        return factory.finding(code, isOrdinary ? .info : .warning, subjects: subjects)
    }
}
