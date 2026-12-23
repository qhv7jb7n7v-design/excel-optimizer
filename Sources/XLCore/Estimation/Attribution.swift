// Savings per opportunity (design 2.2, 6.2; Р-2). Pure functions of the plan and what the writer did to each part.
//
// - A deleted part: its whole footprint (A-01 §2.2) goes to the opportunity that deleted it. An edit of the same
//   sheet (ADR-0012 §3) went with the part and gets nothing.
// - A recompressed part: old − new goes to PKG-001 (the opportunity that asked for `recompressIfSmaller`).
// - An edited part: old − r(edit). If PKG-001 asked for the part too, it gets max(0, old − r(orig)) and the
//   rest goes to the editors; otherwise the editors get all of it. The editors share by the number of elements
//   they cut (`expectedMatches`); the remainder, to the byte, goes to the first by `OpportunityID`.
// - A sheet edited by rule (`editSheet`, ADR-0012 §5): the same, but the editors share by the source bytes each of
//   them cut before compression, as `SheetCutter` counted them, one at least.
// - An editor that made the sheet longer (RANGE-003, more ranges than its rules gave) pays for it alone: the others
//   get the bytes they cut at the compression of the new sheet, or all of the saving if that is more, and the rest,
//   zero or less, is its share. Otherwise a LOW operation that did cut would look like one with nothing to gain.
// - A part with formulas (`editFormulas`, ADR-0013): the editors share by the source bytes too, as `FormulaPartCutter`
//   counted them: a group of names by its `definedName` elements, the links by their `externalReference` elements and
//   the digits that went with the new numbers, on a sheet too. The frame of an emptied list of names is nobody's.
// - The styles (`editStyles`, ADR-0014): the source bytes again, as `StyleSheetCutter` counted them: the names and samples
//   the opportunity took out, and the digits its new numbers saved. Numbers that lead to another sample may be longer,
//   and an opportunity whose numbers cost more than it cut pays for it alone, as RANGE-003 does.
// - What no part explains (descriptors dropped from replaced entries, unaccounted bytes of the source, the
//   directory and end records, ZIP64) is the "service" line: `overhead`.

public enum SavingVerdict: String, Codable, Sendable {
    /// Real saving above zero.
    case saves
    /// The dry run found nothing to gain: "not offered" (T9: `propose` cannot know it, only compression can).
    case nothingToGain
    /// `tidy` (ADR-0012 §4): it takes no byte off, but it changes the workbook as promised, so it is written.
    case applies
    /// The links are held by names: they would go with the names (design 4.2, section 6). No copy for it alone.
    case waits

    var isWorthWriting: Bool {
        switch self {
        case .saves, .applies: true
        case .nothingToGain, .waits: false
        }
    }
}

extension Sequence<OpportunitySaving> {
    /// The one condition for a copy (design 3.2, 4.3): something saves, or something tidies.
    public var isWorthWriting: Bool { contains { $0.verdict.isWorthWriting } }
}

extension SavingsEstimate {
    /// What `requireSaving` of the write decides for the same selection, whatever `saved` is.
    public var isWorthWriting: Bool { savings.isWorthWriting }
}

public struct OpportunitySaving: Codable, Sendable, Hashable {
    public let id: OpportunityID
    /// Bytes of the result this opportunity takes off (may be 0; negative if its edit made a part larger).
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
    /// What became of the names and links; nil when neither is selected.
    public let book: BookOutcome?
    /// nil when no link waits for names.
    public let waiting: WaitingLinks?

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

/// The links that would go if every unused name went, and how much they take (design 4.2, section 6).
public struct WaitingLinks: Codable, Sendable, Hashable {
    public let count: Int
    /// The footprints of their parts, `.rels` included: what deleting them takes off, to the byte. The entries for them
    /// in the workbook, its relationships and the content types are not counted.
    public let bytes: Int64

    public init(count: Int, bytes: Int64) {
        self.count = count
        self.bytes = bytes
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
        case .edit, .editSheet, .editFormulas, .editStyles: true
        case .delete, .recompressIfSmaller: false
        }
    }
}

enum Attribution {
    /// The one place where the figures of a plan are made: the estimate and the write give the same ones.
    static func summarize(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64],
        sheets: [String: SheetCounts], formulas: [String: FormulaPartTally],
        styles: [String: StyleSheetTally] = [:], sourceSize: Int64, resultSize: Int64
    ) -> AttributedSavings {
        let shares = attribute(
            plan: plan, outcomes: outcomes, originals: originals, sheets: sheets, formulas: formulas,
            styles: styles)
        let tidied = tidied(by: plan)
        let savings = plan.selected.map { id -> OpportunitySaving in
            let bytes = shares[id] ?? 0
            let waits = plan.book.map { $0.linkOpportunity == id && !$0.waitingLinks.isEmpty } ?? false
            let verdict: SavingVerdict =
                bytes > 0 ? .saves : tidied.contains(id) ? .applies : waits ? .waits : .nothingToGain
            return OpportunitySaving(id: id, bytes: bytes, verdict: verdict)
        }
        return AttributedSavings(
            savings: savings, overhead: sourceSize - resultSize - savings.reduce(0) { $0 + $1.bytes })
    }

    /// The `tidy` opportunities that change something in this plan. A part that another operation deletes is not
    /// tidied, and to compress a part again tidies nothing.
    private static func tidied(by plan: ExecutionPlan) -> Set<OpportunityID> {
        var result: Set<OpportunityID> = []
        for change in plan.changes {
            for contribution in change.contributions
            where contribution.benefit == .tidy && contribution.action != .recompressIfSmaller {
                if change.action != .delete || contribution.action == .delete {
                    result.insert(contribution.opportunity)
                }
            }
        }
        return result
    }

    /// - Parameters:
    ///   - originals: for edited parts that PKG-001 also asked for: the compressed size of the unchanged content
    ///     with our codec, `r(orig)`, by `asciiLowercased` part name.
    ///   - sheets: for sheets edited by rule: what the cutter counted, by the same key.
    ///   - formulas: the same for the other parts with formulas.
    ///   - styles: the same for the styles.
    static func attribute(
        plan: ExecutionPlan, outcomes: [PartOutcome], originals: [String: Int64], sheets: [String: SheetCounts] = [:],
        formulas: [String: FormulaPartTally] = [:], styles: [String: StyleSheetTally] = [:]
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
                let styleTally = styles[change.part.asciiLowercased]
                let growers = changers.compactMap { changer in
                    let bytes =
                        if case .editStyles(let whole) = change.action {
                            cutBytes(of: changer.action, in: whole, styleTally).flatMap { $0 < 0 ? -$0 : nil }
                        } else {
                            growth(by: changer.action, counts)
                        }
                    return bytes.map { (changer.opportunity, $0) }
                }
                let tally = formulas[change.part.asciiLowercased]
                let cutters = changers.filter { changer in !growers.contains { $0.0 == changer.opportunity } }
                    .map { changer in
                        let weight =
                            if case .editFormulas(let whole) = change.action {
                                weight(of: changer.action, in: whole, tally, outcome)
                            } else if case .editStyles(let whole) = change.action {
                                max(1, cutBytes(of: changer.action, in: whole, styleTally) ?? 1)
                            } else {
                                weight(of: changer.action, in: change.action, counts)
                            }
                        return (changer.opportunity, weight)
                    }
                if !growers.isEmpty, !cutters.isEmpty {
                    let cut = cutters.map { ($0.0, compressed($0.1, as: outcome)) }
                    let sum = cut.reduce(Int64(0)) { $0 + $1.1 }
                    if sum >= rest {
                        for (id, bytes) in cut { shares[id, default: 0] += bytes }
                        rest -= sum
                    } else {
                        give(rest, to: cutters, in: &shares)
                        rest = 0
                    }
                }
                give(rest, to: growers.isEmpty ? cutters : growers, in: &shares)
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
            // new numbers are lower, so their digits are fewer or as many
            if own.numbers != nil { bytes += max(0, -counts.tally.linkNumberGrowth) }
        case .delete, .recompressIfSmaller, .editFormulas, .editStyles: break
        }
        return max(1, bytes)
    }

    /// The same on another part with formulas: the source bytes the opportunity cut.
    private static func weight(
        of action: PartAction, in whole: FormulaPartEdit, _ tally: FormulaPartTally?, _ outcome: PartOutcome
    ) -> Int64 {
        guard let tally else { return 1 }
        var bytes: Int64 = 0
        switch action {
        case .edit(let edits):
            for (element, cut) in zip(whole.elements, tally.elements) where edits.contains(element) { bytes += cut }
        case .editFormulas(let own):
            bytes += cut(own.names, of: whole.names, tally.names) + cut(own.links, of: whole.links, tally.links)
            if own.links != nil { bytes += tally.linksFrame }
            if own.numbers != nil {
                // the tally counts the numbers, not their digits: what the cuts do not explain
                let cuts = (tally.names + tally.links + tally.elements).reduce(tally.namesFrame + tally.linksFrame, +)
                bytes += max(0, outcome.uncompressedBefore - outcome.uncompressedAfter - cuts)
            }
        case .delete, .recompressIfSmaller, .editSheet, .editStyles: break
        }
        return max(1, bytes)
    }

    /// The source bytes the opportunity took from the styles, less what its new numbers added; nil: nobody counted.
    private static func cutBytes(
        of action: PartAction, in whole: StyleSheetEdit, _ tally: StyleSheetTally?
    ) -> Int64? {
        guard case .editStyles(let own) = action, let tally else { return nil }
        var bytes = cut(own.names, of: whole.names, tally.names) + cut(own.samples, of: whole.samples, tally.samples)
        let moves = own.sampleMoves?.moves ?? []
        if moves.contains(where: { !$0.isMerge }) { bytes -= tally.shiftGrowth }
        if moves.contains(where: \.isMerge) { bytes -= tally.mergeGrowth }
        return bytes
    }

    /// The bytes of the elements of `own` among those of the joined cut. Both are sorted.
    private static func cut(_ own: IndexedCut?, of whole: IndexedCut?, _ bytes: [Int64]) -> Int64 {
        guard let own, let whole else { return 0 }
        var sum: Int64 = 0
        var next = own.indices.startIndex
        for (index, size) in zip(whole.indices, bytes) {
            guard next < own.indices.endIndex else { break }
            if own.indices[next] == index {
                sum += size
                next += 1
            }
        }
        return sum
    }

    /// How much longer the edit made the sheet; nil if it did not. Only new ranges of rules and new numbers can.
    private static func growth(by action: PartAction, _ counts: SheetCounts?) -> Int64? {
        guard case .editSheet(let own) = action, let counts else { return nil }
        var bytes = own.formats.isEmpty ? 0 : counts.formats.sizeChange
        if own.numbers != nil { bytes += counts.tally.linkNumberGrowth }
        return bytes > 0 ? bytes : nil
    }

    /// Source bytes at the compression of the new part, rounded up: what was cut is never worth nothing.
    private static func compressed(_ bytes: Int64, as outcome: PartOutcome) -> Int64 {
        let size = outcome.uncompressedAfter
        guard size > 0, outcome.compressedAfter < size else { return bytes }
        let (quotient, remainder) = size.dividingFullWidth(bytes.multipliedFullWidth(by: outcome.compressedAfter))
        return remainder > 0 ? quotient + 1 : quotient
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
