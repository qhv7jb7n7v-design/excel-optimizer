// Gross, Selected, Expected (E-02; design 3.2, section 6): the three figures of the plan screen.
//
// - Gross: the saving of every offered operation taken alone, summed; Selected: the same sum over the selection.
//   The operations share savings (two of them on one sheet), so the sum may be more than any write gives.
// - Expected: the dry run of the selection, equal to the write to the byte.
//
// "Alone" is a real dry run of one operation for `size`, through the same cache. A `tidy` operation (RANGE-002,
// RANGE-003) is not compressed alone: it takes the figure of its module (`heuristic`: the bytes cut × the ratio of the
// sheet). That figure is final, and does not change with what was compressed before: Gross depends on the workbook.

/// A sum for the screen.
public struct SavingsFigure: Sendable, Hashable {
    public let bytes: Int64
    /// Some of it is still a guess that the background replaces: shown with "≈".
    public let isApproximate: Bool
}

/// What one operation would save with nothing else selected; never below zero.
public struct SeparateSaving: Sendable, Hashable {
    public enum Basis: Sendable, Hashable {
        /// A dry run of this operation alone.
        case measured
        /// The module's figure for a `tidy` operation: nothing better will come.
        case heuristic
        /// The module's figure until the dry run of the operation answers.
        case pending
    }

    public let bytes: Int64
    public let basis: Basis
}

/// One state of the three figures for one selection (`OptimizationSession.figures`).
public struct SavingsFigures: Sendable, Equatable {
    public let selection: Set<OpportunityID>
    /// `estimate.saved` once it is there. For an empty selection zero, and exact.
    public let expected: SavingsFigure
    public let selected: SavingsFigure
    public let gross: SavingsFigure
    /// One per offered operation, selected or not.
    public let separate: [OpportunityID: SeparateSaving]
    /// The dry run of the selection: shares, verdicts, parts. nil until it answers, and for an empty selection.
    public let estimate: SavingsEstimate?
    /// The dry run failed (never `.cancelled`). The figures stay as they are and no more follow; the write may
    /// still work.
    public let failure: ExecutionError?

    /// All three figures are final.
    public var isComplete: Bool { !expected.isApproximate && !selected.isApproximate && !gross.isApproximate }

    /// - Parameters:
    ///   - measured: the dry runs of single operations that have answered.
    ///   - heuristic: of the selection, shown until `estimate` is there.
    init(
        selection: Set<OpportunityID>, opportunities: [OptimizationOpportunity], measured: [OpportunityID: Int64],
        estimate: SavingsEstimate?, heuristic: HeuristicEstimate, failure: ExecutionError?
    ) {
        var separate: [OpportunityID: SeparateSaving] = [:]
        for opportunity in opportunities {
            let guess = max(0, opportunity.heuristic?.bytes ?? 0)
            separate[opportunity.id] =
                if let bytes = measured[opportunity.id] {
                    SeparateSaving(bytes: bytes, basis: .measured)
                } else {
                    SeparateSaving(bytes: guess, basis: opportunity.benefit == .tidy ? .heuristic : .pending)
                }
        }
        func sum(_ savings: some Sequence<SeparateSaving>) -> SavingsFigure {
            savings.reduce(SavingsFigure(bytes: 0, isApproximate: false)) {
                SavingsFigure(bytes: $0.bytes + $1.bytes, isApproximate: $0.isApproximate || $1.basis == .pending)
            }
        }
        self.selection = selection
        self.separate = separate
        self.estimate = estimate
        self.failure = failure
        expected =
            if selection.isEmpty {
                SavingsFigure(bytes: 0, isApproximate: false)
            } else if let estimate {
                SavingsFigure(bytes: estimate.saved, isApproximate: false)
            } else {
                SavingsFigure(bytes: heuristic.bytes, isApproximate: true)
            }
        selected = sum(selection.compactMap { separate[$0] })
        gross = sum(separate.values)
    }
}

extension DryRun {
    /// The operations whose saving alone is measured, not taken from the module: in the order the background asks,
    /// the selected ones first.
    nonisolated static func toMeasure(
        _ opportunities: [OptimizationOpportunity], selection: Set<OpportunityID>
    ) -> [OpportunityID] {
        let measured = opportunities.filter { $0.benefit == .size }.map(\.id)
        return measured.filter(selection.contains) + measured.filter { !selection.contains($0) }
    }
}
