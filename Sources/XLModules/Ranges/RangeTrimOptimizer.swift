// RANGE-001 — invisible formatting past the data (techcard RANGE-001, design 3.2, ADR-0012).
//
// Detection only: the plan holds the rule and the numbers it must give, `SheetCutter` applies it.

import XLCore
import XLPackage

/// Offers to remove empty cells past the data whose format nobody sees. LOW; MEDIUM with `usedRangeChange` in a
/// workbook that can hold macros (decision Р-3).
///
/// A sheet without data is most likely a blank form, and the formats set in advance are all it has. The same cells
/// there are an operation of its own, `RANGE-001.noData`: MEDIUM, with a confirmation that nothing else asks for.
///
/// What A-05 has already said is not repeated: the tail itself, formulas that read formats, a sheet pass 1 could not
/// judge. The limits of the workbook are an exception.
public struct RangeTrimOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "RANGE-001")
    public var id: ModuleID { Self.moduleID }
    public static let noDataID = OpportunityID(rawValue: "RANGE-001.noData")

    /// Confirmations the user has refused: the finding of A-05 is all that is left then.
    private let declined: Set<WriteConfirmation>

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    /// Rough until the dry run: half of the workbooks measured are within 12 % (techcard, 5–6).
    static let heuristicConfidence = Fixed1(rounding: 0.5)

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        let holdsMacros = context.format.kind == .xlsm || context.format.kind == .xltm
        guard context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty,
            context.format.kind != .xlsb, !(holdsMacros && declined.contains(.usedRangeChange))
        else { return OptimizerOutput() }

        let tallies = try await RangeTallies.load(from: package, context: context)
        let findings =
            Self.limit(tallies) + [tallies.unreadableStyles?.finding].compactMap { $0 } + Self.skipped(tallies)
            + Self.kept(tallies)
        let usedRange: [WriteConfirmation] = holdsMacros ? [.usedRangeChange] : []
        var offered = [Self.opportunity(OpportunityID(rawValue: id.rawValue), tallies, usedRange, context)]
        if !declined.contains(.blankSheetFormats) {
            offered.append(Self.opportunity(Self.noDataID, tallies, [.blankSheetFormats] + usedRange, context))
        }
        return OptimizerOutput(opportunities: offered.compactMap { $0 }, findings: findings)
    }

    /// The cells of the sheets with data, or for `noDataID` of those without. nil: none goes.
    private static func opportunity(
        _ id: OpportunityID, _ tallies: RangeTallies, _ confirmations: [WriteConfirmation], _ context: AnalysisContext
    ) -> OptimizationOpportunity? {
        let clears = id == noDataID
        let changes = tallies.sheets.filter { $0.tally.cells > 0 && $0.hasData != clears }
        guard !changes.isEmpty else { return nil }
        let bytes = changes.reduce(Int64(0)) { $0 + savedBytes($1, context) }
        return OptimizationOpportunity(
            id: id, module: moduleID, risk: confirmations.isEmpty ? .low : .medium, confirmations: confirmations,
            heuristic: SizeEstimate(bytes: bytes, confidence: heuristicConfidence),
            changeSet: ChangeSet(
                changes.map { sheet in
                    let cells = CellTrim(expected: sheet.tally.cellCounts, clearsSheetWithoutData: clears)
                    return PartChange(part: sheet.part, action: .editSheet(SheetEdit(basis: sheet.basis, cells: cells)))
                }))
    }

    /// The bytes that go at the compression of their sheet (`h1`, decision Р-9).
    private static func savedBytes(_ sheet: RangeTallies.Sheet, _ context: AnalysisContext) -> Int64 {
        guard let entry = context.index.entry(for: sheet.part), entry.uncompressedSize > 0 else { return 0 }
        return Int64(Double(sheet.tally.cellBytes) * Double(entry.compressedSize) / Double(entry.uncompressedSize))
    }

    // MARK: findings

    /// One limit serves all of the workbook: too many rules of conditional formatting stop this operation as well.
    /// The finding of A-05 is not in the report of an optimization, so the reason is said here.
    private static func limit(_ tallies: RangeTallies) -> [Finding] {
        guard let figure = tallies.limit else { return [] }
        return [
            FindingFactory(module: moduleID).finding(
                "limitExceeded", .warning, arguments: [.literal(figure.rawValue)])
        ]
    }

    /// Sheets with a tail that are left alone, with the codes and texts A-05 has for the same reasons.
    private static func skipped(_ tallies: RangeTallies) -> [Finding] {
        let factory = FindingFactory(module: moduleID)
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

    /// Empty cells past the data that stay, one finding for each reason: the reason, cells, sheets. Not of the sheets
    /// without data: A-05 names those.
    private static func kept(_ tallies: RangeTallies) -> [Finding] {
        var cells: [KeptReason: Int64] = [:]
        var sheets: [KeptReason: [PartName]] = [:]
        for sheet in tallies.sheets where sheet.hasData {
            for (reason, count) in reasons(of: sheet.tally.keptCells, tallies.visible) {
                cells[reason, default: 0] += count
                sheets[reason, default: []].append(sheet.part)
            }
        }
        let factory = FindingFactory(module: moduleID)
        return KeptReason.allCases.compactMap { reason in
            guard let count = cells[reason], let parts = sheets[reason] else { return nil }
            return factory.finding(
                isVisible(reason) ? "keptVisible" : "keptProtected", .info,
                arguments: [.literal(reason.rawValue), .integer(count), .integer(Int64(parts.count))],
                subjects: parts.map { .sheet(.part($0)) })
        }
    }

    /// The cells stay for how they look, not for where they are.
    private static func isVisible(_ reason: KeptReason) -> Bool {
        switch reason {
        case .fill, .border, .alignment, .protection, .unknownStyle, .rowHeight: true
        case .merge, .hyperlink, .comment, .table, .pivot, .formatReference, .formulaRange, .otherMarkup: false
        }
    }

    /// Areas and looks in one table. Also for the rows and columns of RANGE-002.
    static func reasons(of kept: SheetTally.Kept, _ visible: VisibleStyles) -> [KeptReason: Int64] {
        var found = kept.reasons
        for pair in kept.styles {
            found[visible.whyKept(style: pair.style, insteadOf: pair.fallback) ?? .unknownStyle, default: 0] +=
                pair.count
        }
        return found
    }
}
