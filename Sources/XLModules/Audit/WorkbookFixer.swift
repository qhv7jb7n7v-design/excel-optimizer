import XLCore
import XLPackage

/// Both modules that correct content, for one list and one copy. A workbook may have causes of both kinds, and either
/// module alone would leave a cause in its copy, so there would be none (design 7.1, section 1.3).
///
/// - `.adapt`: everything either module finds.
/// - `.repair`: of GSHEET-002 only the changes of formulas that keep Excel from opening the workbook, and none at all
///   when the diagnosis names no such formula.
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
        let google = try await GoogleContentFixer(isRepair: mode == .repair).propose(
            package, context: context, answers: answers)
        var run = RepairRun(package: package, context: context)
        run.company = RepairCompany(google)
        let repair = try await run.proposal(answers)
        guard !google.fixes.isEmpty || !google.leftovers.isEmpty else {
            return ContentProposal(fixes: repair.fixes, leftovers: repair.leftovers, notes: google.notes)
        }
        let report = try await OpeningAnalyzer().analyze(package, context: context).report
        let known = Set(context.sheets.entries.compactMap(\.part))
        return try Self.joined(repair, google, report, known: known)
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
    ///
    /// Either list may have a hundred thousand rows, so each is gone through once.
    static func joined(
        _ repair: ContentProposal, _ google: ContentProposal, _ report: OpeningReport, known: Set<PartName>
    ) throws -> ContentProposal {
        let cells = try ChangedCells(google.fixes)
        var droppedRepairs: Set<FixID> = []
        var droppedChanges: Set<FixID> = []
        var leftovers: [ContentLeftover] = []

        for (number, fix) in repair.fixes.enumerated() {
            if number.isMultiple(of: 256) { try Task.checkCancellation() }
            let own = Set(fix.edits.compactMap({ $0.cell }))
            let met = cells.changes(of: own)
            guard !met.isEmpty else { continue }
            let changes = met.keys.sorted()
            if fix.kind == .argumentCount, met.values.reduce(0, +) == own.count,
                changes.allSatisfy({ cells.changes[$0].leavesNoCause })
            {
                droppedRepairs.insert(fix.id)
            } else if fix.kind == .badAddress,
                changes.allSatisfy({
                    google.fixes[$0].kind != .frozenError && cells.changes[$0].isOfPlainCells
                        && met[$0] == cells.changes[$0].count
                })
            {
                droppedChanges.formUnion(changes.map { google.fixes[$0].id })
            } else {
                let cause = fix.kind.causes.first ?? mayNotOpen
                // the new name of a sheet cannot go into a formula that Google's change writes anew: the person is told
                // to shorten the name, not that there are several ways
                let reason: ContentLeftover.Reason = fix.kind == .longSheetName ? .unknownMention : .ambiguous
                leftovers += changes.map {
                    ContentLeftover(cause: cause, reason: reason, place: google.fixes[$0].place)
                }
            }
        }

        let kept = google.fixes.indices.filter { !droppedChanges.contains(google.fixes[$0].id) }
        if !repair.leftovers.isEmpty {
            let answers = try Answers(kept.map { (google.fixes[$0], cells.changes[$0]) }, google, report)
            for (number, leftover) in repair.leftovers.enumerated() {
                if number.isMultiple(of: 256) { try Task.checkCancellation() }
                if let sheet = leftover.place.sheet, known.contains(sheet), answers.answer(leftover, on: sheet) {
                    continue
                }
                leftovers.append(leftover)
            }
        }
        leftovers += google.leftovers
        var seen: Set<ContentLeftover> = []
        return ContentProposal(
            fixes: repair.fixes.filter { !droppedRepairs.contains($0.id) } + kept.map { google.fixes[$0] },
            leftovers: leftovers.filter { seen.insert($0).inserted }, notes: google.notes)
    }

    /// Whether the changes of Google take away what the repair only found.
    private struct Answers {
        private struct Sheet {
            var changed = ColumnAreas()
            var left = ColumnAreas()
            /// The module of Google gives up on something of the sheet, in no certain cells.
            var isLeftSomewhere = false
            var hasLeftovers = false
            /// By the rule: the formulas it found, less those that are changed so that it finds them no more.
            var open: [OpeningRule: Int] = [:]
        }

        private var sheets: [PartName: Sheet] = [:]

        init(
            _ changes: [(fix: ContentFix, facts: ChangedCells.Change)], _ google: ContentProposal,
            _ report: OpeningReport
        ) throws {
            // The rule counts formulas, and lists only the first of them. So do the changes: one for a formula, its
            // text in `before`. Of a frozen formula that is another text, which the rule did not read.
            for entry in report.entries where [.missingArgument, .argumentCount].contains(entry.rule) {
                sheets[entry.part, default: Sheet()].open[entry.rule, default: 0] += entry.count
            }
            for (number, (fix, facts)) in changes.enumerated() {
                if number.isMultiple(of: 256) { try Task.checkCancellation() }
                guard let sheet = fix.place.sheet else { continue }
                if let area = fix.place.area { sheets[sheet, default: Sheet()].changed.add(area, number) }
                guard facts.leavesNoCause, fix.kind != .frozenFormula, fix.kind != .frozenError,
                    let before = fix.before
                else { continue }
                let formula = OpeningFormula(before.value)
                if formula.lacksArgument { sheets[sheet, default: Sheet()].open[.missingArgument, default: 0] -= 1 }
                if formula.hasWrongArguments { sheets[sheet, default: Sheet()].open[.argumentCount, default: 0] -= 1 }
            }
            for (number, leftover) in google.leftovers.enumerated() {
                guard let sheet = leftover.place.sheet else { continue }
                sheets[sheet, default: Sheet()].hasLeftovers = true
                if let area = leftover.place.area {
                    sheets[sheet, default: Sheet()].left.add(area, number)
                } else {
                    sheets[sheet, default: Sheet()].isLeftSomewhere = true
                }
            }
            for part in Array(sheets.keys) {
                try Task.checkCancellation()
                sheets[part]?.changed.sort()
                sheets[part]?.left.sort()
            }
        }

        func answer(_ leftover: ContentLeftover, on part: PartName) -> Bool {
            guard googleCauses.contains(leftover.cause) else { return false }
            let sheet = sheets[part] ?? Sheet()
            let area = leftover.place.area
            // the module of Google says of the same cells why they stay
            if leftover.cause == mayNotOpen, area == nil ? sheet.hasLeftovers : sheet.isLeftSomewhere { return true }
            if let area, sheet.left.intersects(area) { return true }
            switch leftover.cause {
            case mayNotOpen: return area.map(sheet.changed.intersects) ?? false
            case .opening(.missingArgument): return sheet.open[.missingArgument, default: 0] == 0
            default: return sheet.open[.argumentCount, default: 0] == 0
            }
        }
    }
}

/// Areas of one sheet by column: areas that do not overlap, as formulas are, are found by halving, however
/// many of them lie side by side. `AreaIndex` would look at all of a row.
private struct ColumnAreas {
    private struct Column {
        var areas: [(first: Int, last: Int, number: Int)] = []
        /// The last row of this area and of all before it.
        var reach: [Int] = []

        /// The areas that begin no later than in this row.
        func count(upTo row: Int) -> Int {
            var (low, high) = (0, areas.count)
            while low < high {
                let middle = (low + high) / 2
                if areas[middle].first <= row { low = middle + 1 } else { high = middle }
            }
            return low
        }
    }

    private var columns: [Int: Column] = [:]
    private var size = 0
    /// Areas of a file that was made to be slow, one over the other: not looked at one by one.
    private(set) var beyond: [Int] = []

    mutating func add(_ area: CellArea, _ number: Int) {
        guard area.firstColumn <= area.lastColumn else { return }
        size += area.lastColumn - area.firstColumn + 1
        guard size <= 4 << 20 else {
            if beyond.isEmpty { beyond.append(number) }
            return
        }
        for column in area.firstColumn...area.lastColumn {
            columns[column, default: Column()].areas.append((area.firstRow, area.lastRow, number))
        }
    }

    /// After the last area, before the first question.
    mutating func sort() {
        columns = columns.mapValues { column in
            var column = column
            column.areas.sort { ($0.first, $0.number) < ($1.first, $1.number) }
            var reach = 0
            column.reach = column.areas.map { area in
                reach = max(reach, area.last)
                return reach
            }
            return column
        }
    }

    /// The numbers of the areas around the cell.
    func numbers(at cell: CellAddress) -> [Int] {
        guard let column = columns[cell.column] else { return beyond }
        var found = beyond
        var index = column.count(upTo: cell.row) - 1
        while index >= 0, column.reach[index] >= cell.row {
            if column.areas[index].last >= cell.row { found.append(column.areas[index].number) }
            index -= 1
        }
        return found
    }

    /// Of those beyond the limit it does not know.
    func intersects(_ area: CellArea) -> Bool {
        func meets(_ column: Column) -> Bool {
            let count = column.count(upTo: area.lastRow)
            return count > 0 && column.reach[count - 1] >= area.firstRow
        }
        guard area.firstColumn <= area.lastColumn else { return false }
        if area.lastColumn - area.firstColumn < columns.count {
            return (area.firstColumn...area.lastColumn).contains { columns[$0].map(meets) ?? false }
        }
        return columns.contains { area.firstColumn...area.lastColumn ~= $0.key && meets($0.value) }
    }
}

/// The cells that the changes of Google Sheets touch.
private struct ChangedCells {
    struct Change {
        /// The cells with an edit.
        let count: Int
        /// Every cell of the place has an edit of its own.
        let isOfPlainCells: Bool
        /// The formula is gone, or Excel opens a workbook with the new one.
        let leavesNoCause: Bool
    }

    /// In the order of the list.
    private(set) var changes: [Change] = []
    /// By cell, the number of the change.
    private var owners: [ContentFix.Cell: Int] = [:]
    /// The changes of one cell that are the formula of a whole area.
    private var groups: [PartName: ColumnAreas] = [:]

    init(_ fixes: [ContentFix]) throws {
        for (number, fix) in fixes.enumerated() {
            if number.isMultiple(of: 256) { try Task.checkCancellation() }
            let cells = Set(fix.edits.compactMap({ $0.cell }))
            for cell in cells { owners[cell] = number }
            var isPlain = false
            if case .cells(_, _, _, let count) = fix.place { isPlain = cells.count == count }
            changes.append(Change(count: cells.count, isOfPlainCells: isPlain, leavesNoCause: fix.leavesNoCause))
            if !isPlain, let sheet = fix.place.sheet, let area = fix.place.area {
                groups[sheet, default: ColumnAreas()].add(area, number)
            }
        }
        for part in Array(groups.keys) { groups[part]?.sort() }
    }

    /// The changes that touch these cells, each with the number of the cells it edits itself.
    func changes(of cells: Set<ContentFix.Cell>) -> [Int: Int] {
        guard !owners.isEmpty else { return [:] }
        var found: [Int: Int] = [:]
        for cell in cells {
            if let owner = owners[cell] { found[owner, default: 0] += 1 }
            for group in groups[cell.part]?.numbers(at: cell.address) ?? [] { found[group, default: 0] += 0 }
        }
        return found
    }
}

extension ContentFix {
    fileprivate struct Cell: Hashable {
        let part: PartName
        let address: CellAddress
    }

    fileprivate var leavesNoCause: Bool {
        edits.allSatisfy { edit in
            guard case .cell(_, .formula) = edit.site else { return true }
            let formula: OpeningFormula
            switch edit.operation {
            case .setText(let text), .setArrayFormula(let text): formula = OpeningFormula(text)
            default: return edit.operation == .remove
            }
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
