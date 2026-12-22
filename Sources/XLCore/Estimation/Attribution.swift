// Savings per opportunity (design 2.2, 6.2; Р-2). Pure functions of the plan and what the writer did to each part.
//
// - A deleted part: its whole footprint (A-01 §2.2) goes to the opportunity that deleted it. An edit of the same
//   sheet (ADR-0012 §3) went with the part and gets nothing.
// - A recompressed part: old − new goes to PKG-001 (the opportunity that asked for `recompressIfSmaller`).
// - An edited part: old − r(edit). If PKG-001 asked for the part too, it gets max(0, old − r(orig)) and the
//   rest goes to the editors; otherwise the editors get all of it. The editors share by the number of elements
//   they cut (`expectedMatches`); the remainder, to the byte, goes to the first by `OpportunityID`.
// - A sheet edited by rule (`editSheet`, ADR-0012 §5): the same, but the editors share by the source bytes each of
//   them cut before compression, as `SheetCutter` counted them, one at least. A share may be negative: RANGE-003
//   can make a sheet longer.
// - What no part explains (descriptors dropped from replaced entries, unaccounted bytes of the source, the
//   directory and end records, ZIP64) is the "service" line: `overhead`.

public enum SavingVerdict: String, Codable, Sendable {
    /// Real saving above zero.
    case saves
    /// The dry run found nothing to gain: "not offered" (T9: `propose` cannot know it, only compression can).
    case nothingToGain
    /// `tidy` (ADR-0012 §4): it takes no byte off, but it changes the workbook as promised, so it is written.
    case applies
}

extension Sequence<OpportunitySaving> {
    /// The one condition for a copy (design 3.2, 4.3): something saves, or something tidies.
    public var isWorthWriting: Bool { contains { $0.verdict != .nothingToGain } }
}

extension SavingsEstimate {
    /// What `requireSaving` of the write decides for the same selection, whatever `saved` is.
    public var isWorthWriting: Bool { savings.isWorthWriting }
}

public struct OpportunitySaving: Codable, Sendable, Hashable {
    public let id: OpportunityID
    /// Bytes of the result this opportunity takes off (may be 0; negative only if an edit made a part larger).
    public let bytes: Int64
    public let verdict: SavingVerdict
}

/// The exact result of a dry run for one selection (design 2.2, 6.1): the same bytes the write would give.
public struct SavingsEstimate: Codable, Sendable, Hashable {
    /// Sorted.
    public let selected: [OpportunityID]
    public let sourceSize: Int64
    /// Equal to the size of the file `Executor` writes for the same selection.
    public let resultSize: Int64
    /// One per selected opportunity, sorted by id.
    public let savings: [OpportunitySaving]
    /// "Service": `saved` minus the sum of `savings` (descriptors, unaccounted bytes, directory records, ZIP64).
    public let overhead: Int64
    /// What happened to every planned part, as in `ExecutionReport.parts`.
    public let parts: [PartOutcome]
    public let becameZip64: Bool

    public var saved: Int64 { sourceSize - resultSize }

    /// Selected opportunities that save nothing: to be shown as "not offered" and left out.
    public var nothingToGain: [OpportunityID] {
        savings.filter { $0.verdict == .nothingToGain }.map(\.id)
    }

    /// The opportunities worth offering, sorted.
    public var offered: [OpportunityID] {
        savings.filter { $0.verdict != .nothingToGain }.map(\.id)
    }
}

/// Savings per opportunity and the "service" line: what `DryRun` and `Executor` both report (design 2.2, 6.2).
struct AttributedSavings: Sendable, Equatable {
    /// One per selected opportunity, sorted by id.
    let savings: [OpportunitySaving]
    /// `sourceSize − resultSize − Σ savings`.
    let overhead: Int64
}

extension PlannedChange {
    /// PKG-001 asked for the part too: its share needs `r(orig)`, the size of the unchanged content with our codec.
    var isMeasuredTwice: Bool {
        guard recompressionRequested else { return false }
        return switch action {
        case .edit, .editSheet: true
        case .delete, .recompressIfSmaller: false
        }
    }
}

enum Attribution {
    /// The one place where the figures of a plan are made: the estimate and the write give the same ones.
    static func summarize(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64],
        sheets: [String: SheetCounts], sourceSize: Int64, resultSize: Int64
    ) -> AttributedSavings {
        let shares = attribute(plan: plan, outcomes: outcomes, originals: originals, sheets: sheets)
        let tidied = tidied(by: plan)
        let savings = plan.selected.map { id -> OpportunitySaving in
            let bytes = shares[id] ?? 0
            let verdict: SavingVerdict = bytes > 0 ? .saves : tidied.contains(id) ? .applies : .nothingToGain
            return OpportunitySaving(id: id, bytes: bytes, verdict: verdict)
        }
        return AttributedSavings(
            savings: savings, overhead: sourceSize - resultSize - savings.reduce(0) { $0 + $1.bytes })
    }

    /// The `tidy` opportunities that change something in this plan. The plan does not carry `Benefit`, but which
    /// fields of a sheet edit are tidy is fixed (ADR-0012 §4): line styles and conditional formatting, not cells.
    /// A sheet that another operation deletes is not tidied.
    private static func tidied(by plan: ExecutionPlan) -> Set<OpportunityID> {
        var result: Set<OpportunityID> = []
        for change in plan.changes {
            guard case .editSheet = change.action else { continue }
            for contribution in change.contributions {
                guard case .editSheet(let sheet) = contribution.action, sheet.cells == nil else { continue }
                if sheet.lines != nil || !sheet.formats.isEmpty { result.insert(contribution.opportunity) }
            }
        }
        return result
    }

    /// - Parameters:
    ///   - originals: for edited parts that PKG-001 also asked for: the compressed size of the unchanged content
    ///     with our codec, `r(orig)`, by `asciiLowercased` part name.
    ///   - sheets: for sheets edited by rule: what the cutter counted, by the same key.
    static func attribute(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64], sheets: [String: SheetCounts] = [:]
    ) -> [OpportunityID: Int64] {
        var shares: [OpportunityID: Int64] = [:]
        for id in plan.selected { shares[id] = 0 }
        let byPart = Dictionary(outcomes.map { ($0.part.asciiLowercased, $0) }, uniquingKeysWith: { first, _ in first })

        for change in plan.changes {
            guard let outcome = byPart[change.part.asciiLowercased] else { continue }
            let requesters = change.contributions.filter { $0.action == .recompressIfSmaller }.map(\.opportunity)
            let changers = change.contributions.filter { $0.action != .recompressIfSmaller }
            switch outcome.kind {
            case .deleted:
                let deleters = changers.filter { $0.action == .delete }
                give(outcome.footprintBefore, to: deleters.map { ($0.opportunity, 1) }, in: &shares)
            case .recompressed, .notSmaller:
                let saved = outcome.compressedBefore - outcome.compressedAfter
                give(saved, to: requesters.map { ($0, 1) }, in: &shares)
            case .edited:
                let saved = outcome.compressedBefore - outcome.compressedAfter
                var rest = saved
                if !requesters.isEmpty, let original = originals[change.part.asciiLowercased] {
                    let recompression = max(0, outcome.compressedBefore - original)
                    give(recompression, to: requesters.map { ($0, 1) }, in: &shares)
                    rest -= recompression
                }
                let counts = sheets[change.part.asciiLowercased]
                let weights = changers.map { ($0.opportunity, weight(of: $0.action, in: change.action, counts)) }
                give(rest, to: weights, in: &shares)
            }
        }
        return shares
    }

    /// The weight of an opportunity's share: the elements it cuts from a part, or on a sheet edited by rule the
    /// source bytes.
    private static func weight(of action: PartAction, in merged: PartAction, _ counts: SheetCounts?) -> Int64 {
        guard case .editSheet(let sheet) = merged else {
            guard case .edit(let edits) = action else { return 1 }
            return max(1, edits.reduce(Int64(0)) { $0 + Int64($1.expectedMatches) })
        }
        guard let counts else { return 1 }
        var bytes: Int64 = 0
        switch action {
        case .edit(let edits):
            // the planner put them among the elements of the sheet; no two of those are equal
            for (element, cut) in zip(sheet.elements, counts.tally.elementBytes) where edits.contains(element) {
                bytes += cut
            }
        case .editSheet(let own):
            if own.cells != nil { bytes += counts.tally.cellBytes }
            if own.lines != nil {
                // the shell of a row that only both remove counts for the line styles, its cells for RANGE-001
                bytes += sheet.cells == nil ? counts.tally.lineBytesAlone : counts.tally.lineBytesTogether
            }
            if !own.formats.isEmpty { bytes += counts.formats.cutBytes }
        case .delete, .recompressIfSmaller: break
        }
        return max(1, bytes)
    }

    /// Splits `amount` by weight; the remainder of the integer division goes to the first (weights come in
    /// opportunity order). Nobody to give to: the amount stays in "service".
    private static func give(
        _ amount: Int64, to weights: [(OpportunityID, Int64)], in shares: inout [OpportunityID: Int64]
    ) {
        let sorted = weights.sorted { $0.0 < $1.0 }
        let sum = sorted.reduce(Int64(0)) { $0 + $1.1 }
        guard sum > 0 else { return }
        var given: Int64 = 0
        var parts: [(OpportunityID, Int64)] = []
        for (id, weight) in sorted {
            // two sizes of a large sheet multiplied may not fit in 64 bits; the quotient does, as weight ≤ sum
            let part = sum.dividingFullWidth(amount.multipliedFullWidth(by: weight)).quotient
            parts.append((id, part))
            given += part
        }
        if let first = parts.indices.first { parts[first].1 += amount - given }
        for (id, part) in parts { shares[id, default: 0] += part }
    }
}
