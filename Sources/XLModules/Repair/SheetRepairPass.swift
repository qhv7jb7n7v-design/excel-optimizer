// The one reading a sheet with causes gets. It says where each cause is and how it is corrected; what needs the tables
// or the shared strings is put together in SheetRepair.swift.

import XLCore
import XLPackage

/// A cell that a rule needs as a whole. It holds texts of the workbook: never print it.
struct RepairCell {
    var type = ""
    /// Whether the attribute and the element are there at all: only those can be taken away.
    var hasType = false
    var hasValue = false
    var hasFormula = false
    /// Of a shared formula, an array or a data table.
    var isGroup = false
    /// The value is a part of an array or a data table: the formula of its first cell works out all of them.
    var isPartOfArray = false
    var formula = ""
    var value = ""
    var hasLostString = false
    var isNoNumber = false

    /// The edits of its formula, by the rules that all corrections of formulas share. nil: not possible.
    func edits(_ change: FormulaChange, at address: CellAddress, in part: PartName) -> FormulaEdits? {
        let cell = FormulaCell(
            address, type: hasType ? type : nil, value: hasValue ? value : nil, isLostString: hasLostString)
        return FormulaEdits(change, of: .ordinary(cell), in: part)
    }
}

/// What is looked for in the sheet.
struct RepairQuestions {
    var rules: Set<String> = []
    /// `dxf` in the styles.
    var formatCount: Int?
    var stringCount: Int?
    /// Cells of headings and totals.
    var watched: Set<CellAddress> = []
}

final class SheetRepairPass: RepairPass {
    struct Found {
        let rule: String
        let kind: FixKind
        var area: CellArea?
        var before: String?
        var after: String?
        let loss: ContentLoss
        var recalculates = false
        /// nil: an element on the way has a name we do not know.
        let edits: [ContentEdit]?
    }

    struct Validation {
        let area: CellArea?
        let isList: Bool
        let formula: String
        let site: [NodeStep]?
    }

    /// The children of `worksheet` in their order (ECMA-376 Part 1, 18.3.1.99).
    private static let sections = [
        "sheetPr", "dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData", "sheetCalcPr", "sheetProtection",
        "protectedRanges", "scenarios", "autoFilter", "sortState", "dataConsolidate", "customSheetViews", "mergeCells",
        "phoneticPr", "conditionalFormatting", "dataValidations", "hyperlinks", "printOptions", "pageMargins",
        "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties", "cellWatches", "ignoredErrors",
        "smartTags", "drawing", "legacyDrawing", "legacyDrawingHF", "drawingHF", "picture", "oleObjects", "controls",
        "webPublishItems", "tableParts", "extLst",
    ]
    private static let headers = ["oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter"]
    private static let properties = ["tabColor", "outlinePr", "pageSetUpPr"]
    private static let wrappers: Set<String> = ["ext", "extLst", "mc:Choice", "mc:AlternateContent"]
    private static let shared = RepairNames(
        ["worksheet"] + sections + headers + properties + FilterRepair.names.filter { $0 != "autoFilter" }
            + [
                "sheetView", "pane", "row", "c", "f", "v", "is", "t", "r", "mergeCell", "cfRule", "formula",
                "dataValidation",
                "formula1", "formula2", "tablePart", "ext", "x14:sparklineGroups", "mc:AlternateContent", "mc:Choice",
                "@r", "@t", "@ref", "@sqref", "@dxfId", "@type", "@state", "@xSplit", "@ySplit", "@topLeftCell",
                "@count", "@r:id",
            ])

    private let part: PartName
    private let questions: RepairQuestions

    private(set) var found: [Found] = []
    private(set) var leftovers: [(rule: String, reason: ContentLeftover.Reason, area: CellArea?)] = []
    private(set) var longTexts: [LongText] = []
    private(set) var seen: [String: Int] = [:]
    private(set) var validations: [Validation] = []
    private(set) var cells: [CellAddress: RepairCell] = [:]
    /// Cells of the watched ones that the sheet has twice.
    private(set) var repeated: Set<CellAddress> = []
    /// There is a list of rows to put a cell into.
    private(set) var hasData = false
    /// A cell inside another one, or an address or a number of a row that is none.
    private(set) var isMalformed = false
    /// `tablePart/@r:id`.
    private(set) var tableLinks: Set<String> = []

    private var section = ""
    private var order = RepairOrder(sections)
    private var properties = RepairOrder([])
    private var filters = FilterRepair()
    /// Of the open filter, block or validation.
    private var area: CellArea?
    private var isList = false
    private var hasRules = false
    /// Empty lists, or what holds nothing else: the outermost element so far.
    private var empty: [(depth: Int, key: String, site: [NodeStep]?)] = []
    private var merges: [(area: CellArea, site: [NodeStep]?)] = []
    /// A sheet may have one; with more, whose number is to be written is not sure.
    private var mergeBlocks = 0
    private var mergeCount: (written: String?, site: [NodeStep]?, children: Int) = (nil, nil, 0)

    // the open row
    private let ids: (address: XMLNameID?, type: XMLNameID?)
    private let watchedRows: Set<Int>
    private let readsAllCells: Bool
    private let readsOrder: Bool
    private let readsFormulas: Bool
    private let readsTexts: Bool
    private var row = 0
    private var lastRow = 0
    private var columns: [Int?] = []
    private var column = 0
    private var isRowWrong = false
    private var isRowClear = true
    // the open cell
    private var address: CellAddress?
    private var cell = RepairCell()
    private var isWatched = false
    /// Arrays and data tables of more than one cell that reach the open row.
    private var arrays: [CellArea] = []
    private var texts: [LongText.Piece] = []

    init(part: PartName, _ questions: RepairQuestions) {
        self.part = part
        self.questions = questions
        ids = (Self.shared.id("@r"), Self.shared.id("@t"))
        watchedRows = Set(questions.watched.map(\.row))
        readsFormulas = !questions.rules.isDisjoint(with: ["badAddress", "argumentCount"])
        readsTexts = questions.rules.contains("longText")
        readsAllCells =
            readsFormulas || readsTexts || !questions.rules.isDisjoint(with: ["notNumber", "lostString"])
        readsOrder = questions.rules.contains("cellOrder")
        super.init(Self.shared)
    }

    // MARK: events

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        let depth = element.depth
        if depth == 1 {
            section = key
            order.add(key)
            openSection(element, key)
        }
        switch section {
        case "sheetData" where depth > 1: return openInData(element, key)
        case "sheetPr" where depth == 2: properties.add(key)
        case "sheetViews" where key == "pane": check(pane: element)
        case "headerFooter" where depth == 2: return .collectText
        case "mergeCells" where depth == 2 && key == "mergeCell":
            if let area = element.text(names.id("@ref")).flatMap(KeepAreas.area) { merges.append((area, site())) }
        case "conditionalFormatting" where depth == 2 && key == "cfRule": check(rule: element)
        case "conditionalFormatting" where key == "formula" && readsFormulas: return .collectText
        case "dataValidations" where key == "dataValidation":
            area = Self.firstArea(element.text(names.id("@sqref")))
            isList = element.text(names.id("@type")) == "list"
        case "dataValidations" where key == "formula1" || key == "formula2": return .collectText
        case "autoFilter": filters.start(element, key, self)
        case "tableParts" where key == "tablePart":
            if let id = element.text(names.id("@r:id")) { tableLinks.insert(id) }
        default: break
        }
        return .proceed
    }

    private func openSection(_ element: borrowing XMLStartElement, _ key: String) {
        switch key {
        case "sheetPr": properties = RepairOrder(Self.properties)
        case "conditionalFormatting":
            area = Self.firstArea(element.text(names.id("@sqref")))
            hasRules = false
        case "autoFilter": area = element.text(names.id("@ref")).flatMap(KeepAreas.area)
        case "sheetData": hasData = true
        case "mergeCells":
            mergeBlocks += 1
            mergeCount = (element.text(names.id("@count")), site(), 0)
        default: break
        }
    }

    override func read(_ text: String, _ key: String, depth: Int) {
        switch section {
        case "sheetData": readInCell(text, key)
        case "headerFooter": check(header: text)
        case "conditionalFormatting": check(outside: text)
        case "dataValidations":
            check(outside: text)
            validations.append(Validation(area: area, isList: isList, formula: text, site: site()))
        default: break
        }
    }

    override func closed(_ key: String, depth: Int) {
        if section == "sheetData" {
            closeInData(key, depth: depth)
        } else {
            closeList(key, depth: depth)
        }
        if section == "autoFilter" { filters.end(depth: depth) }
        if depth == 1 {
            closeSection()
            section = ""
            area = nil
        }
        if depth == 0 { finish() }
    }

    private func closeSection() {
        switch section {
        case "sheetPr":
            if let sorted = properties.sorted {
                add("elementOrder", .elementOrder, loss: .none, site().map { [edit($0, .reorder(sorted))] })
            }
        case "conditionalFormatting" where !hasRules:
            if childCount == 0 {
                add("emptyRules", .emptyRules, area: area, loss: .none, site().map { [edit($0, .remove)] })
            } else {
                leave("emptyRules", area)
            }
        case "mergeCells": mergeCount.children = childCount
        case "autoFilter":
            for hit in filters.found {
                add(
                    hit.kind == .filterOrder ? "filterOrder" : "emptyFilterValue", hit.kind, area: area, loss: .none,
                    hit.operations?.map { edit($0.site, $0.operation) })
            }
            filters = FilterRepair()
        default: break
        }
    }

    private func finish() {
        if let sorted = order.sorted {
            add("sectionOrder", .elementOrder, loss: .none, [edit([], .reorder(sorted))])
        }
        checkMerges()
    }

    // MARK: results

    private func edit(_ site: [NodeStep], _ operation: ContentOperation) -> ContentEdit {
        ContentEdit(part: part, site: .node(site), operation: operation)
    }

    private func add(
        _ rule: String, _ kind: FixKind, area: CellArea? = nil, before: String? = nil, after: String? = nil,
        loss: ContentLoss, recalculates: Bool = false, _ edits: [ContentEdit]?
    ) {
        seen[rule, default: 0] += 1
        found.append(
            Found(
                rule: rule, kind: kind, area: area, before: before, after: after, loss: loss,
                recalculates: recalculates, edits: edits))
    }

    private func leave(_ rule: String, _ area: CellArea?, _ reason: ContentLeftover.Reason = .ambiguous) {
        seen[rule, default: 0] += 1
        leftovers.append((rule, reason, area))
    }

    private static func firstArea(_ sqref: String?) -> CellArea? {
        sqref?.split(whereSeparator: \.isWhitespace).first.flatMap { KeepAreas.area(String($0)) }
    }

    // MARK: around the cells

    /// 16: the first cell under and to the right of what is frozen.
    private func check(pane: borrowing XMLStartElement) {
        guard pane.text(names.id("@state"))?.hasPrefix("frozen") == true, let topLeft = names.id("@topLeftCell"),
            let cell = pane.cellAddress(topLeft).value
        else { return }
        let columns = OpeningText.number(pane.text(names.id("@xSplit"))) ?? 0
        let rows = OpeningText.number(pane.text(names.id("@ySplit"))) ?? 0
        guard Double(cell.column) <= columns || Double(cell.row) <= rows else { return }
        guard let column = Int(exactly: max(columns, 0).rounded(.down)),
            let row = Int(exactly: max(rows, 0).rounded(.down)),
            let better = CellAddress(row: row + 1, column: column + 1)
        else { return leave("frozenPane", nil) }
        add(
            "frozenPane", .frozenPane, loss: .none,
            site().map { [edit($0, .setAttribute(XMLName(nil, "topLeftCell"), better.description))] })
    }

    /// 11
    private func check(header text: String) {
        guard OpeningText.length(of: text) > 255 else { return }
        let better = RepairTexts.header(text)
        add(
            "longHeader", .longHeader, before: text, after: better, loss: .data,
            site().map { [edit($0, .setText(better))] })
    }

    /// 1
    private func check(rule: borrowing XMLStartElement) {
        hasRules = true
        guard let count = questions.formatCount, let number = OpeningText.number(rule.text(names.id("@dxfId"))),
            number >= Double(count), !["colorScale", "dataBar", "iconSet"].contains(rule.text(names.id("@type")) ?? "")
        else { return }
        add(
            "missingRuleFormat", .missingRuleFormat, area: area, loss: .alreadyLost,
            site().map { [edit($0, .setAttribute(XMLName(nil, "dxfId"), nil))] })
    }

    /// 7: an empty list goes with everything that holds nothing but it.
    private func closeList(_ key: String, depth: Int) {
        if key == "controls" || key == "x14:sparklineGroups", childCount == 0 {
            empty.append((depth, key, site()))
            return
        }
        guard let last = empty.last, last.depth == depth + 1 else { return }
        if Self.wrappers.contains(key), childCount == 1 {
            empty[empty.count - 1] = (depth, key, site())
            return
        }
        while let list = empty.last, list.depth == depth + 1 {
            empty.removeLast()
            // `mc:AlternateContent` has to keep its first choice
            if list.key == "mc:Choice" {
                leave("emptyList", nil)
            } else {
                add("emptyList", .emptyList, loss: .none, list.site.map { [edit($0, .remove)] })
            }
        }
    }

    /// 22: only what repeats another merge exactly goes.
    private func checkMerges() {
        var kept: Set<CellArea> = []
        var removed: [(area: CellArea, site: [NodeStep]?)] = []
        for merge in merges where !kept.insert(merge.area).inserted { removed.append(merge) }
        for (number, merge) in removed.enumerated() {
            guard mergeBlocks == 1 else {
                leave("mergeOverlap", merge.area)
                continue
            }
            var edits = merge.site.map { [edit($0, .remove)] }
            let count = String(mergeCount.children - removed.count)
            if number == 0, let written = mergeCount.written, written != count, let site = mergeCount.site {
                edits?.append(edit(site, .setAttribute(XMLName(nil, "count"), count)))
            }
            add("mergeOverlap", .mergeOverlap, area: merge.area, loss: .none, edits)
        }
        // cancelled: the parse has stopped with the same task, and the pass is not used
        for area in (try? MergeOverlap.ranges(Array(kept))) ?? [] { leave("mergeOverlap", area) }
    }

    // MARK: rows

    private func openInData(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        let depth = element.depth
        if depth == 2 {
            openRow(element, key)
        } else if self.key(at: 2) == "row" {
            if depth > 3, key == "c" || key == "row" { isMalformed = true }
            if depth == 3 { openCell(element, key) }
            if key == "f" { return openFormula(element, depth: depth) }
            if key == "v", depth == 4, address != nil {
                cell.hasValue = true
                return .collectText
            }
            if key == "t", isWatched || address != nil && readsTexts, depth == 5 || depth == 6, self.key(at: 4) == "is",
                depth == 5 || self.key(at: 5) == "r"
            {
                return .collectText
            }
        }
        return .proceed
    }

    private func openRow(_ element: borrowing XMLStartElement, _ key: String) {
        columns.removeAll(keepingCapacity: true)
        column = 0
        (isRowWrong, isRowClear) = (false, true)
        guard key == "row" else {
            if key == "c" { isMalformed = true }
            return
        }
        let written = ids.address.map { element.integer($0) } ?? .absent
        if written == .invalid { isMalformed = true }
        row = written.value ?? lastRow + 1
        if row <= lastRow, readsOrder { leave("cellOrder", Self.wholeRow(row)) }
        lastRow = min(max(lastRow, row), XMLCellAddress.maxRow)
        if !arrays.isEmpty { arrays.removeAll { $0.lastRow < row } }
    }

    /// nil: no sheet has such a row.
    private static func wholeRow(_ row: Int) -> CellArea? {
        guard (1...XMLCellAddress.maxRow).contains(row) else { return nil }
        return CellArea(firstRow: row, firstColumn: 1, lastRow: row, lastColumn: XMLCellAddress.maxColumn)
    }

    private func closeRow() {
        guard isRowWrong else { return }
        let known = columns.compactMap { $0 }
        guard isRowClear, Set(known).count == known.count, let sorted = RepairOrder.sorted(columns) else {
            return leave("cellOrder", Self.wholeRow(row))
        }
        // what is no cell stays behind the cell before it
        add(
            "cellOrder", .cellOrder, area: Self.wholeRow(row), loss: .none, site().map { [edit($0, .reorder(sorted))] })
    }

    // MARK: cells

    private func openCell(_ element: borrowing XMLStartElement, _ key: String) {
        address = nil
        isWatched = false
        guard key == "c" else {
            columns.append(nil)
            return
        }
        let written = ids.address.map { element.cellAddress($0) } ?? .absent
        if written == .invalid { isMalformed = true }
        let last = column
        column = written.value?.column ?? column + 1
        if readsOrder {
            columns.append(column)
            if written.value?.row != row { isRowClear = false }
            if written.value != nil, column <= last,
                element.text(ids.address)?.utf8.contains(where: { $0 > 0x60 }) == false
            {
                isRowWrong = true
            }
        }
        guard readsAllCells || watchedRows.contains(row), let found = written.value,
            let at = CellAddress(row: found.row, column: found.column)
        else { return }
        isWatched = questions.watched.contains(at)
        guard isWatched || readsAllCells else { return }
        address = at
        cell = RepairCell()
        texts.removeAll(keepingCapacity: true)
        cell.hasType = ids.type.map { element.hasAttribute($0) } ?? false
        cell.type = element.text(ids.type) ?? "n"
    }

    private func openFormula(_ element: borrowing XMLStartElement, depth: Int) -> XMLDirective {
        guard depth == 4 else { return .proceed }
        let type = element.text(ids.type) ?? ""
        let isGroup = !type.isEmpty && type != "normal"
        if isGroup { isRowClear = false }
        guard address != nil else { return .proceed }
        cell.hasFormula = true
        cell.isGroup = isGroup
        if isGroup, type != "shared" {
            cell.isPartOfArray = true
            if let area = element.text(names.id("@ref")).flatMap(KeepAreas.area),
                area.firstRow < area.lastRow || area.firstColumn < area.lastColumn
            {
                arrays.append(area)
            }
        }
        return isWatched || readsFormulas ? .collectText : .proceed
    }

    private func readInCell(_ text: String, _ key: String) {
        switch key {
        case "f": cell.formula = text
        case "v": cell.value = text
        case "t":
            cell.value += text
            if readsTexts { texts.append(LongText.Piece(text: text, site: site())) }
        default: break
        }
    }

    private func closeInData(_ key: String, depth: Int) {
        if depth == 2, key == "row" { closeRow() }
        guard depth == 3, let at = address else { return }
        address = nil
        if cell.type == "n", !cell.value.isEmpty {
            var number = NumberCheck()
            number.start()
            cell.value.withUTF8 { number.read($0) }
            cell.isNoNumber = number.isFault
        } else if cell.type == "s", let count = questions.stringCount, let number = RepairTexts.index(cell.value) {
            cell.hasLostString = number >= count
            if cell.hasLostString, arrays.contains(where: { $0.intersects(at.area) }) { cell.isPartOfArray = true }
        }
        // the limit of a text the cell itself holds
        if cell.type == "inlineStr", texts.count > 0, cell.value.utf8.count > InlineTextCheck.limit,
            OpeningText.length(of: cell.value) > InlineTextCheck.limit
        {
            longTexts.append(LongText(text: cell.value, pieces: texts, cell: at))
        }
        if isWatched {
            if cells.updateValue(cell, forKey: at) != nil { repeated.insert(at) }
        } else {
            judge(cell, at)
        }
    }

    /// 4, 14, 15 and K1. A watched cell comes here when its table did not take it.
    func judge(_ cell: RepairCell, _ at: CellAddress) {
        func edit(_ field: CellField, _ operation: ContentOperation) -> ContentEdit {
            ContentEdit(part: part, site: .cell(at, field), operation: operation)
        }
        var cell = cell
        if cell.hasLostString {
            judge(lostStringOf: cell, at)
            // the formula may have a cause of its own, and there is no value for it
            (cell.hasLostString, cell.hasValue, cell.hasType, cell.value, cell.type) = (false, false, false, "", "n")
        }
        if readsFormulas, cell.hasFormula, OpeningFormula.mayTell(cell.formula) {
            let formula = OpeningFormula(cell.formula)
            if formula.hasBadAddress || formula.hasWrongArguments { return judge(formula, of: cell, at) }
        }
        guard cell.isNoNumber else { return }
        guard RepairTexts.isNoNumber(cell.value) else { return leave("notNumber", at.area) }
        if cell.hasFormula {
            guard let better = cell.edits(.recalculated, at: at, in: part) else { return leave("notNumber", at.area) }
            add(
                "notNumber", .notNumberFormula, area: at.area, before: cell.value, loss: .none,
                recalculates: better.recalculates, better.edits)
        } else {
            add(
                "notNumber", .notNumber, area: at.area, before: cell.value, after: "#NUM!", loss: .data,
                [edit(.type, .setText("e")), edit(.value, .setText("#NUM!"))])
        }
    }

    /// K1. A formula is not lost with its value: it stays, and Excel calculates it when it opens the copy.
    private func judge(lostStringOf cell: RepairCell, _ at: CellAddress) {
        if cell.isPartOfArray {
            leave("lostString", at.area, .notSupported)
        } else if cell.hasFormula {
            guard let better = cell.edits(.recalculated, at: at, in: part) else { return leave("lostString", at.area) }
            add(
                "lostString", .missingStringFormula, area: at.area, loss: .none, recalculates: better.recalculates,
                better.edits)
        } else {
            add(
                "lostString", .missingString, area: at.area, loss: .alreadyLost,
                [ContentEdit(part: part, site: .cell(at, .content), operation: .remove)])
        }
    }

    // MARK: 14, 15

    /// The saved value goes with the formula it belongs to, or takes its place: a value that is wrong itself has its
    /// answer here too.
    private func judge(_ formula: OpeningFormula, of cell: RepairCell, _ at: CellAddress) {
        func leaveAll(_ reason: ContentLeftover.Reason) {
            if formula.hasBadAddress { leave("badAddress", at.area, reason) }
            if formula.hasWrongArguments { leave("argumentCount", at.area, reason) }
            if cell.isNoNumber { leave("notNumber", at.area, reason) }
        }
        // one edit would change every cell of the group, and their values with it
        guard !cell.isGroup else { return leaveAll(.notSupported) }
        if formula.hasBadAddress {
            guard let better = cell.edits(.frozen(allowingErrors: false), at: at, in: part) else {
                return leaveAll(.noSavedValue)
            }
            // a number in the list of strings is no text to show
            guard cell.type != "s" else { return leaveAll(.ambiguous) }
            if formula.hasWrongArguments { seen["argumentCount", default: 0] += 1 }
            add(
                "badAddress", .badAddress, area: at.area, before: cell.formula, after: cell.value, loss: .formula,
                better.edits)
        } else {
            guard case .better(let text) = RepairFormula(cell.formula).rounding,
                let better = cell.edits(.replaced(text), at: at, in: part)
            else { return leaveAll(.ambiguous) }
            if cell.isNoNumber { seen["notNumber", default: 0] += 1 }
            // with no value at all Excel has to work the cell out just as well
            add(
                "argumentCount", .argumentCount, area: at.area, before: cell.formula, after: text, loss: .formula,
                recalculates: true, better.edits)
        }
    }

    /// The formula of a rule or a validation has no value of its own, but what it gives shows elsewhere.
    private func check(outside text: String) {
        guard readsFormulas else { return }
        let formula = OpeningFormula(text)
        if formula.hasBadAddress { leave("badAddress", area, .notSupported) }
        if formula.hasWrongArguments { leave("argumentCount", area, .notSupported) }
    }
}
