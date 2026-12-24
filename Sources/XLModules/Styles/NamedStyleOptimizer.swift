// STYLE-003 — unused named styles (techcard STYLE-003, design 5.2, ADR-0014).
//
// Detection only: `StyleGraph` says which names nothing uses, and the Planner turns that into an edit of `styles.xml`.

import XLCore
import XLPackage

/// Offers to cut the named styles no cell format and no table uses, with the samples that lose their last name. LOW;
/// MEDIUM in a workbook with macros, since a macro may call a style by its name.
public struct NamedStyleOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "STYLE-003")
    public static let opportunityID = OpportunityID(rawValue: moduleID.rawValue)
    public var id: ModuleID { Self.moduleID }

    /// From here on Excel saves the workbook noticeably slower for the styles alone (STYLE-003, "Быстродействие").
    public static let manyStyles = 1_000

    /// Confirmations the user has refused.
    private let declined: Set<WriteConfirmation>
    private let factory = FindingFactory(module: NamedStyleOptimizer.moduleID)

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope != .none, context.policy.writeBlockers.isEmpty else {
            return OptimizerOutput()
        }
        let graph = try await StyleGraph.load(from: package, context: context)
        if let refusal = graph.refusal { return OptimizerOutput(findings: [finding(refusal)]) }
        let unused = graph.removed
        guard context.policy.writeScope == .full, !unused.isEmpty, let basis = graph.basis else {
            return OptimizerOutput()
        }

        let holdsMacros = MacroPresence.isLikely(in: context)
        let confirmations: [WriteConfirmation] = holdsMacros ? [.macrosMayUseStyleNames] : []
        func opportunity(_ heuristic: SizeEstimate?) -> OptimizationOpportunity {
            OptimizationOpportunity(
                id: Self.opportunityID, module: id, risk: holdsMacros ? .medium : .low, confirmations: confirmations,
                heuristic: heuristic,
                changeSet: ChangeSet([], styles: StyleChange(basis: basis, part: .unusedNames)))
        }

        // what the write would refuse is not offered: it would take the other operations with it
        let plan = try Planner(policy: context.policy, opportunities: [opportunity(nil)])
            .plan(selection: [Self.opportunityID])
        var bytes: Int64 = 0
        for change in plan.changes {
            guard case .editStyles(let edit) = change.action else { continue }
            switch try StyleCutCheck.locate(edit, in: change.part, package, context.limits, outcome: plan.styles) {
            case .success(let tally): bytes += tally.names.reduce(0, +) + tally.samples.reduce(0, +)
            case .failure(let refusal): return OptimizerOutput(findings: [finding(refusal)])
            }
        }
        let saved = StyleCutCheck.compressed(bytes, of: basis.part, context)
        guard declined.isDisjoint(with: confirmations) else {
            let isHeavy = unused.count >= Self.manyStyles || saved * 100 >= packedSize(context)
            return OptimizerOutput(findings: [
                factory.finding(
                    "unusedNamedStyles", isHeavy ? .warning : .info,
                    arguments: [.integer(Int64(unused.count)), .integer(Int64(graph.scan.styles.count))],
                    subjects: [.part(basis.part)])
            ])
        }
        return OptimizerOutput(
            opportunities: [opportunity(SizeEstimate(bytes: saved, confidence: Fixed1(rounding: 0.5)))],
            findings: graph.macroFindings(factory),
            examples: [
                Self.opportunityID: unused.prefix(OperationExample.limit).map { OperationExample(name: $0.name) }
            ])
    }

    private func finding(_ refusal: StyleRefusal) -> Finding {
        let isOrdinary = refusal == .binaryWorkbook || refusal == .noStyleSheet
        return factory.finding(refusal.rawValue, isOrdinary ? .info : .warning)
    }

    private func packedSize(_ context: AnalysisContext) -> Int64 {
        context.index.parts.reduce(0) { $0 + (context.index.entry(for: $1)?.compressedSize ?? 0) }
    }
}

/// What STYLE-003 and STYLE-002 ask before they offer a cut.
enum StyleCutCheck {
    enum Outcome {
        case success(StyleSheetTally)
        case failure(StyleRefusal)
    }

    /// Whether the cutter takes the edit and L2 the result: both answer here as they will at the write. Throws `PartReadError.io` and
    /// `CancellationError` only.
    static func locate(
        _ edit: StyleSheetEdit, in part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits,
        outcome: StyleOutcome?
    ) throws -> Outcome {
        guard let outcome else { return .failure(.unexpectedMarkup) }
        do {
            let cut = try StyleSheetCutter.locate(edit, in: package.stream(part), limits: limits)
            let isAccepted = try StyleSheetRehearsal.accepts(cut, outcome: outcome, limits: limits) {
                () throws(PartReadError) in
                try package.stream(part)
            }
            try Task.checkCancellation()
            return isAccepted ? .success(cut.tally) : .failure(.unexpectedMarkup)
        } catch let error as StyleSheetCutError {
            switch error {
            case .splice(.cancelled): throw CancellationError()
            case .splice(.read(.io(let code))): throw PartReadError.io(errno: code)
            case .splice(.unsupportedEncoding): return .failure(.unsupportedEncoding)
            case .splice(.read(.limitExceeded)), .tooManyPatches: return .failure(.limitExceeded)
            case .invalidNumber: return .failure(.invalidReference)
            default: return .failure(.unexpectedMarkup)
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return .failure(.unreadableTable)
        }
    }

    /// `bytes` of the text of a part at the compression of the whole part: a figure to show before the dry run.
    static func compressed(_ bytes: Int64, of part: PartName, _ context: AnalysisContext) -> Int64 {
        guard bytes > 0, let entry = context.index.entry(for: part), entry.uncompressedSize > 0 else { return 0 }
        return Int64(Double(bytes) * Double(entry.compressedSize) / Double(entry.uncompressedSize))
    }
}
