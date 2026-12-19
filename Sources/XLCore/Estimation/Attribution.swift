// Savings per opportunity (design 2.2, 6.2; Р-2). Pure functions of the plan and what the writer did to each part.
//
// - A deleted part: its whole footprint (A-01 §2.2) goes to the opportunity that deleted it.
// - A recompressed part: old − new goes to PKG-001 (the opportunity that asked for `recompressIfSmaller`).
// - An edited part: old − r(edit). If PKG-001 asked for the part too, it gets max(0, old − r(orig)) and the
//   rest goes to the editors; otherwise the editors get all of it. The editors share by the number of elements
//   they cut (`expectedMatches`); the remainder, to the byte, goes to the first by `OpportunityID`.
// - What no part explains (descriptors dropped from replaced entries, unaccounted bytes of the source, the
//   directory and end records, ZIP64) is the "service" line: `overhead`.

public enum SavingVerdict: String, Codable, Sendable {
    /// Real saving above zero.
    case saves
    /// The dry run found nothing to gain: "not offered" (T9: `propose` cannot know it, only compression can).
    case nothingToGain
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
        savings.filter { $0.verdict == .saves }.map(\.id)
    }
}

/// Savings per opportunity and the "service" line: what `DryRun` and `Executor` both report (design 2.2, 6.2).
struct AttributedSavings: Sendable, Equatable {
    /// One per selected opportunity, sorted by id.
    let savings: [OpportunitySaving]
    /// `sourceSize − resultSize − Σ savings`.
    let overhead: Int64
}

enum Attribution {
    /// The one place where the figures of a plan are made: the estimate and the write give the same ones.
    static func summarize(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64], sourceSize: Int64,
        resultSize: Int64
    ) -> AttributedSavings {
        let shares = attribute(plan: plan, outcomes: outcomes, originals: originals)
        let savings = plan.selected.map { id -> OpportunitySaving in
            let bytes = shares[id] ?? 0
            return OpportunitySaving(id: id, bytes: bytes, verdict: bytes > 0 ? .saves : .nothingToGain)
        }
        return AttributedSavings(
            savings: savings, overhead: sourceSize - resultSize - savings.reduce(0) { $0 + $1.bytes })
    }

    /// - Parameter originals: for edited parts that PKG-001 also asked for: the compressed size of the
    ///   unchanged content with our codec, `r(orig)`, by `asciiLowercased` part name.
    static func attribute(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64]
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
                give(outcome.footprintBefore, to: changers.map { ($0.opportunity, 1) }, in: &shares)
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
                give(rest, to: changers.map { ($0.opportunity, cuts(of: $0.action)) }, in: &shares)
            }
        }
        return shares
    }

    /// Elements an opportunity cuts from a part: the weight of its share.
    private static func cuts(of action: PartAction) -> Int {
        guard case .edit(let edits) = action else { return 1 }
        return max(1, edits.reduce(0) { $0 + $1.expectedMatches })
    }

    /// Splits `amount` by weight; the remainder of the integer division goes to the first (weights come in
    /// opportunity order). Nobody to give to: the amount stays in "service".
    private static func give(
        _ amount: Int64, to weights: [(OpportunityID, Int)], in shares: inout [OpportunityID: Int64]
    ) {
        let sorted = weights.sorted { $0.0 < $1.0 }
        let sum = Int64(sorted.reduce(0) { $0 + $1.1 })
        guard sum > 0 else { return }
        var given: Int64 = 0
        var parts: [(OpportunityID, Int64)] = []
        for (id, weight) in sorted {
            let part = amount * Int64(weight) / sum
            parts.append((id, part))
            given += part
        }
        if let first = parts.indices.first { parts[first].1 += amount - given }
        for (id, part) in parts { shares[id, default: 0] += part }
    }
}
