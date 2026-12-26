import XLCore
import XLPackage

/// Both modules that correct content, for one list and one copy. A workbook may have causes of both kinds, and either
/// module alone would leave a cause in its copy, so there would be none (design 7.1, section 1.3).
///
/// - `.adapt`: everything either module finds.
/// - `.repair`: the changes of GSHEET-002 only where a formula of Google keeps Excel from opening the workbook.
///
/// The changes stay those of their modules: no fix is made of two. A cell that both want is the one's or the other's
/// by the rules of `joined`, or it is a leftover.
public struct WorkbookFixer: ContentFixer {
    public let id: ModuleID
    public let mode: ContentMode
    public let modes: Set<ContentMode> = [.repair, .adapt]

    public init(mode: ContentMode) {
        self.mode = mode
        id = mode == .repair ? RepairFixer().id : GoogleContentFixer().id
    }

    public func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal {
        if mode == .repair {
            let alone = try await RepairFixer().propose(package, context: context, answers: answers)
            guard alone.leftovers.contains(where: { Self.googleCauses.contains($0.cause) }) else { return alone }
        }
        let google = try await GoogleContentFixer().propose(package, context: context, answers: answers)
        var run = RepairRun(package: package, context: context)
        run.company = RepairCompany(google)
        let repair = try await run.proposal(answers)
        guard !google.fixes.isEmpty || !google.leftovers.isEmpty else {
            return ContentProposal(fixes: repair.fixes, leftovers: repair.leftovers, notes: google.notes)
        }
        let report = try await OpeningAnalyzer().analyze(package, context: context).report
        let known = Set(context.sheets.entries.compactMap(\.part))
        return Self.joined(repair, google, report, known: known)
    }

    /// What REPAIR-001 only finds and GSHEET-002 may correct.
    private static let mayNotOpen = FindingCode(rawValue: "GSHEET-001.mayNotOpen")
    private static let googleCauses: Set<FindingCode> = [
        mayNotOpen, .opening(.missingArgument), .opening(.argumentCount),
    ]

    // MARK: one list of two

    /// The rules for a cell that both want, by its formula:
    /// 1. The repair only wants the arguments of FLOOR or CEILING, and what Google's change leaves there has no cause:
    ///    the change of Google stays, it knows what the author meant.
    /// 2. The repair puts the saved value in place of a formula with a lost address: the repair stays, no new text of
    ///    such a formula would help.
    /// 3. Anything else, and any group of cells that only one of them would take apart: a leftover.
    static func joined(
        _ repair: ContentProposal, _ google: ContentProposal, _ report: OpeningReport, known: Set<PartName>
    ) -> ContentProposal {
        let cells = ChangedCells(google.fixes)
        var droppedRepairs: Set<FixID> = []
        var droppedChanges: Set<FixID> = []
        var leftovers: [ContentLeftover] = []

        for fix in repair.fixes {
            let own = Set(fix.edits.compactMap({ $0.cell }))
            let met = cells.changes(of: own)
            guard !met.isEmpty else { continue }
            let changes = met.map { google.fixes[$0] }
            if fix.kind == .argumentCount, own.isSubset(of: cells.written), changes.allSatisfy(\.leavesNoCause) {
                droppedRepairs.insert(fix.id)
            } else if fix.kind == .badAddress,
                changes.allSatisfy({
                    !$0.isError && $0.isOfPlainCells && Set($0.edits.compactMap({ $0.cell })).isSubset(of: own)
                })
            {
                droppedChanges.formUnion(changes.map(\.id))
            } else {
                let cause = fix.kind.causes.first ?? mayNotOpen
                leftovers += changes.map { ContentLeftover(cause: cause, reason: .ambiguous, place: $0.place) }
            }
        }

        let kept = google.fixes.filter { !droppedChanges.contains($0.id) }
        for leftover in repair.leftovers {
            if isAnswered(leftover, by: kept, google, report, known) { continue }
            leftovers.append(leftover)
        }
        leftovers += google.leftovers
        var seen: Set<ContentLeftover> = []
        return ContentProposal(
            fixes: repair.fixes.filter { !droppedRepairs.contains($0.id) } + kept,
            leftovers: leftovers.filter { seen.insert($0).inserted }, notes: google.notes)
    }

    /// Whether the changes of Google take away what the repair only found.
    private static func isAnswered(
        _ leftover: ContentLeftover, by changes: [ContentFix], _ google: ContentProposal, _ report: OpeningReport,
        _ known: Set<PartName>
    ) -> Bool {
        guard googleCauses.contains(leftover.cause), let sheet = leftover.place.sheet, known.contains(sheet) else {
            return false
        }
        let own = changes.filter { $0.place.sheet == sheet }
        let area = leftover.place.area
        // the module of Google says of the same cells why they stay
        let isLeft = google.leftovers.contains { other in
            guard other.place.sheet == sheet else { return false }
            guard let area, let its = other.place.area else { return leftover.cause == mayNotOpen }
            return its.intersects(area)
        }
        if isLeft { return true }
        switch leftover.cause {
        case mayNotOpen:
            guard let area else { return false }
            return own.contains { $0.place.area?.intersects(area) == true }
        case .opening(.missingArgument):
            return covers(own, .missingArgument, sheet, report) { $0.lacksArgument }
        default:
            return covers(own, .argumentCount, sheet, report) { $0.hasWrongArguments }
        }
    }

    /// The rule counts formulas, and lists only the first of them. So do the changes: one for a formula, its text in
    /// `before`. Of a frozen formula that is another text, which the rule did not read.
    private static func covers(
        _ changes: [ContentFix], _ rule: OpeningRule, _ sheet: PartName, _ report: OpeningReport,
        _ isCause: (OpeningFormula) -> Bool
    ) -> Bool {
        let found = report.entries.filter { $0.rule == rule && $0.part == sheet }.reduce(0) { $0 + $1.count }
        let answered = changes.filter { fix in
            guard fix.kind != .frozenFormula, fix.kind != .frozenError, let before = fix.before else { return false }
            return isCause(OpeningFormula(before.value)) && fix.leavesNoCause
        }
        return answered.count == found
    }
}

/// The cells that the changes of Google Sheets touch.
private struct ChangedCells {
    /// By cell, the number of the change.
    private var owners: [ContentFix.Cell: Int] = [:]
    /// The changes of one cell that are the formula of a whole area.
    private var groups: [PartName: [(area: CellArea, change: Int)]] = [:]
    var written: Set<ContentFix.Cell> { Set(owners.keys) }

    init(_ fixes: [ContentFix]) {
        for (number, fix) in fixes.enumerated() {
            for cell in fix.edits.compactMap({ $0.cell }) { owners[cell] = number }
            if !fix.isOfPlainCells, let sheet = fix.place.sheet, let area = fix.place.area {
                groups[sheet, default: []].append((area, number))
            }
        }
    }

    func changes(of cells: Set<ContentFix.Cell>) -> [Int] {
        guard !owners.isEmpty else { return [] }
        var found: Set<Int> = []
        for cell in cells {
            if let owner = owners[cell] { found.insert(owner) }
            for group in groups[cell.part] ?? [] where group.area.contains(cell.address) { found.insert(group.change) }
        }
        return found.sorted()
    }
}

extension ContentFix {
    fileprivate struct Cell: Hashable {
        let part: PartName
        let address: CellAddress
    }

    /// Every cell of the place has an edit of its own.
    fileprivate var isOfPlainCells: Bool {
        guard case .cells(_, _, _, let count) = place else { return false }
        return Set(edits.compactMap({ $0.cell })).count == count
    }

    fileprivate var isError: Bool { kind == .frozenError }

    /// The formula is gone, or Excel opens a workbook with the new one.
    fileprivate var leavesNoCause: Bool {
        edits.allSatisfy { edit in
            guard case .cell(_, .formula) = edit.site else { return true }
            guard case .setText(let text) = edit.operation else { return edit.operation == .remove }
            let formula = OpeningFormula(text)
            return !formula.hasBadAddress && !formula.hasWrongArguments && !formula.lacksArgument
        }
    }
}

extension ContentEdit {
    fileprivate var cell: ContentFix.Cell? {
        if case .cell(let address, _) = site { ContentFix.Cell(part: part, address: address) } else { nil }
    }
}

extension ContentPlace {
    fileprivate var sheet: PartName? {
        switch self {
        case .cells(.part(let part), _, _, _), .sheet(.part(let part), _): part
        default: nil
        }
    }

    fileprivate var area: CellArea? {
        if case .cells(_, _, let area, _) = self { area } else { nil }
    }
}

extension CellArea {
    fileprivate func contains(_ cell: CellAddress) -> Bool {
        firstRow...lastRow ~= cell.row && firstColumn...lastColumn ~= cell.column
    }
}
