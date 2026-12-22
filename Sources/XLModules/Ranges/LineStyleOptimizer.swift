// RANGE-002 — formats of whole rows below the data and whole columns to the right of it (techcard RANGE-002,
// design 3.2, ADR-0012).
//
// Detection only, and no reading of its own: the numbers come from `RangeTallies`, the same ones RANGE-001 uses.

import XLCore
import XLPackage

/// Offers to take the format off empty rows and columns past the data where it cannot be seen. MEDIUM in every
/// format: what is typed there later gets the plain format (decision Р-8). Worth writing for the tidiness alone.
///
/// What A-05 and RANGE-001 have already said is not repeated: the styles past the data, a blocked workbook, a sheet
/// that is left as it is.
public struct LineStyleOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "RANGE-002")
    public var id: ModuleID { Self.moduleID }

    /// Confirmations the user has refused. Without `futureInputFormat` nothing is offered; without
    /// `usedRangeChange` RANGE-001 is silent, so the sheets left as they are are named here.
    private let declined: Set<WriteConfirmation>

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    /// Why a row or a `col` element past the data keeps its style (techcard, "Модель результата"): the raw values
    /// of the first argument of `keptVisible` and `keptProtected`. The others are those of `KeptReason`.
    static let validation = "validation"
    static let crossesData = "crossesData"

    /// Rough until the dry run, as for RANGE-001.
    private static let heuristicConfidence = Fixed1(rounding: 0.5)

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty,
            context.format.kind != .xlsb, !declined.contains(.futureInputFormat)
        else { return OptimizerOutput() }

        let tallies = try await RangeTallies.load(from: package, context: context)
        let holdsMacros = context.format.kind == .xlsm || context.format.kind == .xltm
        var findings = Self.kept(tallies)
        if holdsMacros, declined.contains(.usedRangeChange) { findings += Self.skipped(tallies) }
        // no `input`: the sheet has no data, or a validation range nobody can read
        let changes = tallies.sheets.compactMap { sheet -> (sheet: RangeTallies.Sheet, input: [CellArea])? in
            guard let input = sheet.input, sheet.tally.styledRows > 0 || sheet.tally.styledColumns > 0 else {
                return nil
            }
            return (sheet, input)
        }
        guard !changes.isEmpty else { return OptimizerOutput(findings: findings) }
        let bytes = changes.reduce(Int64(0)) { $0 + Self.savedBytes($1.sheet, context) }
        // `usedRangeChange` is the confirmation of RANGE-001: it is asked when the two are taken together
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: id.rawValue), module: id, risk: .medium,
            confirmations: [.futureInputFormat],
            heuristic: SizeEstimate(bytes: bytes, confidence: Self.heuristicConfidence),
            changeSet: ChangeSet(
                changes.map { sheet, input in
                    let lines = LineStyleTrim(input: input, expected: sheet.tally.lineCounts)
                    let edit = SheetEdit(basis: sheet.basis, lines: lines)
                    return PartChange(part: sheet.part, action: .editSheet(edit))
                }),
            benefit: .tidy)
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    /// The bytes that go at the compression of their sheet (`h1`, decision Р-9).
    private static func savedBytes(_ sheet: RangeTallies.Sheet, _ context: AnalysisContext) -> Int64 {
        guard let entry = context.index.entry(for: sheet.part), entry.uncompressedSize > 0 else { return 0 }
        return Int64(
            Double(sheet.tally.lineBytesAlone) * Double(entry.compressedSize) / Double(entry.uncompressedSize))
    }

    // MARK: findings

    /// Rows and `col` elements past the data that keep their style, one finding for each reason: the reason, rows,
    /// column elements, sheets.
    private static func kept(_ tallies: RangeTallies) -> [Finding] {
        struct Kept {
            var rows: Int64 = 0
            var columns: Int64 = 0
            var sheets: [PartName] = []
        }
        var found: [String: Kept] = [:]
        for sheet in tallies.sheets where sheet.input != nil {
            var here: [String: (rows: Int64, columns: Int64)] = [:]
            func add(_ kept: SheetTally.Kept, _ count: WritableKeyPath<(rows: Int64, columns: Int64), Int64>) {
                var reasons: [String: Int64] = [validation: kept.input, crossesData: kept.crossesData]
                for (reason, number) in RangeTrimOptimizer.reasons(of: kept, tallies.visible) {
                    reasons[reason.rawValue] = number
                }
                for (reason, number) in reasons where number > 0 {
                    here[reason, default: (0, 0)][keyPath: count] += number
                }
            }
            add(sheet.tally.keptRows, \.rows)
            add(sheet.tally.keptColumns, \.columns)
            for (reason, counts) in here {
                found[reason, default: Kept()].rows += counts.rows
                found[reason, default: Kept()].columns += counts.columns
                found[reason, default: Kept()].sheets.append(sheet.part)
            }
        }
        let factory = FindingFactory(module: moduleID)
        return found.sorted { $0.key < $1.key }.map { reason, kept in
            factory.finding(
                isVisible(reason) ? "keptVisible" : "keptProtected", .info,
                arguments: [
                    .literal(reason), .integer(kept.rows), .integer(kept.columns), .integer(Int64(kept.sheets.count)),
                ],
                subjects: kept.sheets.map { .sheet(.part($0)) })
        }
    }

    /// The style stays for how it looks, not for what it meets.
    private static func isVisible(_ reason: String) -> Bool {
        switch KeptReason(rawValue: reason) {
        case .fill, .border, .alignment, .protection, .unknownStyle, .rowHeight: true
        case .merge, .hyperlink, .comment, .table, .pivot, .formatReference, .formulaRange, .otherMarkup, nil: false
        }
    }

    /// The findings RANGE-001 gives for the sheets it cannot edit, when it is not there to give them.
    private static func skipped(_ tallies: RangeTallies) -> [Finding] {
        let factory = FindingFactory(module: RangeTrimOptimizer.moduleID)
        return tallies.skipped.map { sheet in
            switch sheet.reason {
            case .unexpectedMarkup:
                factory.finding(
                    "unreadableSheet", .warning, arguments: [sheet.name], subjects: [.sheet(.part(sheet.part))])
            case .unreadable(let error):
                FindingFactory(module: RangeAnalyzer().id).partUnreadable(sheet.part, error)
            }
        }
    }
}
