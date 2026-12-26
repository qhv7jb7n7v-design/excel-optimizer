// What a repair needs of a table: its names and columns (17, 20, K2), and its own causes: 18, 19.

import XLCore
import XLPackage

/// One table as its part says. It holds names of the workbook: never print it.
struct RepairTable: Sendable {
    struct Column: Sendable {
        let name: String
        let site: [NodeStep]?
        var hasFunction = false
        var totalsFormula: String?
        /// Where a formula of the total goes: after the formula of the column.
        var totalsIndex = 0
    }

    let part: PartName
    var name = ""
    var area: CellArea?
    var hasHeadings = true
    var hasTotals = false
    var columns: [Column] = []
    var filters = FilterRepair()

    /// The column of the sheet a column of the table stands in; nil: past the range.
    func column(_ index: Int) -> Int? {
        guard let area, area.firstColumn + index <= area.lastColumn else { return nil }
        return area.firstColumn + index
    }
}

extension RepairRun {
    /// The tables of a sheet in the order of its relationships. A table that cannot be read is a cause already.
    func tables(of sheet: PartName) throws -> [RepairTable] {
        try context.graph.parts(of: sheet, "table").compactMap { part in
            try Task.checkCancellation()
            let pass = TablePass(part)
            return try read(part, pass) ? pass.table : nil
        }
    }

    /// The tables of the whole workbook, by the keys of their names and columns.
    func columnsOfTables() throws -> [[UInt8]: Set<[UInt8]>] {
        var known: [[UInt8]: Set<[UInt8]>] = [:]
        var seen: Set<PartName> = []
        for sheet in context.sheets.entries where sheet.kind == .worksheet {
            guard let part = sheet.part, seen.insert(part).inserted else { continue }
            for table in try tables(of: part) {
                known[NameKey.of(table.name)] = Set(table.columns.map { RepairTexts.columnKey($0.name) })
            }
        }
        return known
    }

    /// 20: a formula in the totals row that its column says nothing of. `formulas` are those of the row.
    func repairTotals(
        _ table: RepairTable, on sheet: PartName, formulas: [CellAddress: RepairCell]
    ) -> (drafts: [RepairDraft], leftovers: [CellAddress], seen: Int) {
        var drafts: [RepairDraft] = []
        var leftovers: [CellAddress] = []
        var seen = 0
        guard table.hasTotals, let row = table.area?.lastRow else { return ([], [], 0) }
        for (number, column) in table.columns.enumerated() where !column.hasFunction {
            guard let at = table.column(number).flatMap({ CellAddress(row: row, column: $0) }),
                let cell = formulas[at], cell.hasFormula
            else { continue }
            seen += 1
            guard let site = column.site, !cell.isGroup, !cell.formula.isEmpty,
                column.totalsFormula == nil || column.totalsFormula == cell.formula
            else {
                leftovers.append(at)
                continue
            }
            let function = RepairTexts.totalsFunction(cell.formula, table: table.name, column: column.name)
            var edits = [
                ContentEdit(
                    part: table.part, site: .node(site),
                    operation: .setAttribute(XMLName(nil, "totalsRowFunction"), function ?? "custom"))
            ]
            if function == nil, column.totalsFormula == nil {
                guard let element = SmallElement(XMLName(.spreadsheetML, "totalsRowFormula"), text: cell.formula) else {
                    continue
                }
                edits.append(
                    ContentEdit(
                        part: table.part, site: .node(site), operation: .insert(element, before: column.totalsIndex)))
            }
            drafts.append(
                RepairDraft(
                    kind: .totalsRow, place: place(at.area, on: sheet), after: .content(cell.formula), loss: .none,
                    edits: edits))
        }
        return (drafts, leftovers, seen)
    }
}

extension CellAddress {
    var area: CellArea { CellArea(firstRow: row, firstColumn: column, lastRow: row, lastColumn: column) }
}

/// 18, 19: a list of values with an empty one, or with a date before a plain value.
struct FilterRepair: Sendable {
    private struct List {
        let depth: Int
        let site: [NodeStep]?
        let hasBlank: Bool
        var order = RepairOrder(["filter", "dateGroupItem"])
        var empty: [[NodeStep]?] = []
    }

    struct Found {
        let kind: FixKind
        /// nil: an element on the way has a name we do not know.
        let operations: [(site: [NodeStep], operation: ContentOperation)]?
    }

    private var list: List?
    private(set) var found: [Found] = []

    mutating func start(_ element: borrowing XMLStartElement, _ key: String, _ pass: RepairPass) {
        if let depth = list?.depth {
            guard element.depth == depth + 1 else { return }
            list?.order.add(key)
            if key == "filter", element.text(pass.names.id("@val"))?.isEmpty ?? true {
                list?.empty.append(pass.site())
            }
        } else if key == "filters" {
            list = List(
                depth: element.depth, site: pass.site(),
                hasBlank: ["1", "true"].contains(element.text(pass.names.id("@blank"))))
        }
    }

    mutating func end(depth: Int) {
        guard let list, list.depth == depth else { return }
        self.list = nil
        if let sorted = list.order.sorted {
            found.append(Found(kind: .filterOrder, operations: list.site.map { [($0, .reorder(sorted))] }))
        }
        guard !list.empty.isEmpty else { return }
        let sites = list.empty.compactMap { $0 }
        guard let site = list.site, sites.count == list.empty.count else {
            found.append(Found(kind: .emptyFilterValue, operations: nil))
            return
        }
        // `blank` says what the empty value meant; it may say so already
        let blank = list.hasBlank ? [] : [(site, ContentOperation.setAttribute(XMLName(nil, "blank"), "1"))]
        found.append(
            Found(
                kind: .emptyFilterValue,
                operations: blank + sites.map { ($0, .remove) }))
    }

    static let names = ["autoFilter", "filterColumn", "filters", "filter", "dateGroupItem", "@val", "@blank"]
}

private final class TablePass: RepairPass {
    private static let shared = RepairNames(
        [
            "table", "tableColumns", "tableColumn", "calculatedColumnFormula", "totalsRowFormula", "@name",
            "@displayName", "@ref", "@headerRowCount", "@totalsRowCount", "@totalsRowFunction",
        ] + FilterRepair.names)

    private(set) var table: RepairTable

    init(_ part: PartName) {
        table = RepairTable(part: part)
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        func number(_ key: String) -> Double? { OpeningText.number(element.text(names.id(key))) }
        table.filters.start(element, key, self)
        switch (element.depth, key) {
        case (0, "table"):
            table.name = element.text(names.id("@displayName")) ?? ""
            table.area = element.text(names.id("@ref")).flatMap(KeepAreas.area)
            table.hasHeadings = number("@headerRowCount") ?? 1 > 0
            table.hasTotals = number("@totalsRowCount") ?? 0 > 0
        case (2, "tableColumn"):
            table.columns.append(RepairTable.Column(name: element.text(names.id("@name")) ?? "", site: site()))
            let last = table.columns.count - 1
            table.columns[last].hasFunction = element.text(names.id("@totalsRowFunction"))?.isEmpty == false
        case (3, "calculatedColumnFormula") where !table.columns.isEmpty:
            table.columns[table.columns.count - 1].totalsIndex = index + 1
        case (3, "totalsRowFormula") where !table.columns.isEmpty:
            table.columns[table.columns.count - 1].totalsFormula = ""
            return .collectText
        default: break
        }
        return .proceed
    }

    override func read(_ text: String, _ key: String, depth: Int) {
        if !table.columns.isEmpty { table.columns[table.columns.count - 1].totalsFormula = text }
    }

    override func closed(_ key: String, depth: Int) { table.filters.end(depth: depth) }
}
