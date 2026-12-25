// Gross, Selected, Expected (E-02; design 3.2, section 6): the three figures of the plan screen.
//
// - Gross: the saving of every offered operation taken alone, summed; Selected: the same sum over the selection.
//   The operations share savings (two of them on one sheet), so the sum may be more than any write gives.
//   What a new compression alone would give is not shared: with PKG-001 selected the others count what they add to it.
// - Expected: the dry run of the selection, equal to the write to the byte.
//
// "Alone" is a real dry run of one operation for `size`, through the same cache. A `tidy` operation (RANGE-002,
// RANGE-003, names) takes the figure of its module (`heuristic`: the bytes cut × the ratio of the part), and that is
// final: a few bytes are not worth another compression of its sheets. Only a figure that would be seen in the size of
// the file (`tidyWorthMeasuring`) is measured too: the elements such an operation cuts are all alike, and compress much
// better than the rest of the part.
//
// The removal of links (LINK-001) is the exception: hardly a link is free while the names that mention it stay, so
// "alone" is what it adds to the groups of names selected now (design 4.2, section 6). Names and links never count one
// byte twice. So Gross depends on the workbook, on PKG-001 and on the groups of names selected, and on no other tick.
//
// The merge of styles (STYLE-002) alone takes unused names too, those STYLE-003 is for. With STYLE-003 selected its
// figure is what is left to merge; Gross always takes that one, or the unused names would be in it twice.

/// A sum for the screen.
public struct SavingsFigure: Sendable, Hashable {
    public let bytes: Int64
    /// Some of it is still a guess that the background replaces: shown with "≈".
    public let isApproximate: Bool
}

/// What one operation would save with nothing else selected but PKG-001, if that is; never below zero.
public struct SeparateSaving: Sendable, Hashable {
    public enum Basis: Sendable, Hashable {
        /// A dry run of this operation alone.
        case measured
        /// Of a `tidy` operation: the module's figure, or a dry run if that is large. Nothing better will come, and
        /// zero does not mean that there is nothing to do.
        case heuristic
        /// The module's figure until the dry run of the operation answers.
        case pending
    }

    public let bytes: Int64
    public let basis: Basis
    /// Of the removal of links: what waits for names that are not selected.
    public let waiting: WaitingLinks?
    /// What to multiply a figure of the module by: its parts may be smaller already (`DryRun.guessScales`).
    public let guessScale: Double

    init(bytes: Int64, basis: Basis, waiting: WaitingLinks? = nil, guessScale: Double = 1) {
        self.guessScale = guessScale
        self.bytes = bytes
        self.basis = basis
        self.waiting = waiting
    }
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
    ///   - measured: the dry runs of single operations that have answered, those that hold for this selection.
    ///   - heuristic: of the selection, shown until `estimate` is there.
    init(
        selection: Set<OpportunityID>, opportunities: [OptimizationOpportunity], sourceSize: Int64 = .max,
        measured: [OpportunityID: MeasuredSaving], scales: [OpportunityID: Double] = [:],
        estimate: SavingsEstimate?, heuristic: HeuristicEstimate, failure: ExecutionError?
    ) {
        var separate: [OpportunityID: SeparateSaving] = [:]
        let asked = Set(DryRun.toMeasure(opportunities, selection: selection, sourceSize: sourceSize))
        for opportunity in opportunities {
            let scale = scales[opportunity.id]
            let guess = opportunity.guess(with: selection, scale: scale)
            separate[opportunity.id] =
                if let known = measured[opportunity.id] {
                    SeparateSaving(
                        bytes: known.bytes, basis: opportunity.isMeasured ? .measured : .heuristic,
                        waiting: known.waiting, guessScale: scale ?? 1)
                } else {
                    SeparateSaving(
                        bytes: guess, basis: asked.contains(opportunity.id) ? .pending : .heuristic,
                        guessScale: scale ?? 1)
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
        let offered = Set(opportunities.map(\.id))
        gross = sum(
            opportunities.compactMap { opportunity in
                guard let alone = separate[opportunity.id], measured[opportunity.id] == nil else {
                    return separate[opportunity.id]
                }
                return SeparateSaving(
                    bytes: opportunity.guess(with: offered, scale: scales[opportunity.id]), basis: alone.basis)
            })
    }
}

extension DryRun {
    /// The figure of a `tidy` operation from which it is measured: 100 KB, or a percent of the file and 10 KB. The
    /// simple view asks about nothing smaller for its size.
    nonisolated static func tidyWorthMeasuring(sourceSize: Int64) -> Int64 {
        min(100_000, max(10_000, sourceSize / 100))
    }

    /// The operations whose saving alone is measured, not taken from the module: in the order the background asks,
    /// the selected ones first, and the `tidy` ones after the others.
    nonisolated static func toMeasure(
        _ opportunities: [OptimizationOpportunity], selection: Set<OpportunityID>, sourceSize: Int64
    ) -> [OpportunityID] {
        let large = tidyWorthMeasuring(sourceSize: sourceSize)
        // the merge of styles is told apart from the unused names by its module, not by a measurement
        let tidy = opportunities.filter {
            !$0.isMeasured && $0.heuristicAfter == nil && $0.heuristic?.bytes ?? 0 >= large
        }
        let measured = (opportunities.filter(\.isMeasured) + tidy).map(\.id)
        return measured.filter(selection.contains) + measured.filter { !selection.contains($0) }
    }
}

extension OptimizationOpportunity {
    /// LINK-001: the one operation whose saving hangs on the names selected with it.
    var removesLinks: Bool { changeSet.book?.part == .links }

    /// PKG-001: it asks to compress parts again and for nothing else.
    var onlyRecompresses: Bool {
        !changeSet.changes.isEmpty
            && changeSet.changes.allSatisfy {
                if case .recompressIfSmaller = $0.action { true } else { false }
            }
    }

    /// The parts it edits or deletes, those of the names and links too.
    var touchedParts: Set<PartName> {
        var parts = Set(changeSet.changes.map(\.part))
        if let book = changeSet.book {
            if case .links = book.part {
                parts.formUnion(book.basis.links.map(\.part))
            } else {
                parts.insert(book.basis.workbook)
            }
        }
        if let styles = changeSet.styles { parts.insert(styles.basis.part) }
        return parts
    }

    /// The figure of the module at what is left of its parts; zero without one.
    func guess(with selection: Set<OpportunityID>, scale: Double?) -> Int64 {
        let bytes = max(0, heuristic(with: selection)?.bytes ?? 0)
        return scale.map { Int64(Double(bytes) * $0) } ?? bytes
    }

    /// Its saving alone comes from a dry run. No module can know that of the links, whatever their benefit.
    var isMeasured: Bool { benefit == .size || removesLinks }
}
