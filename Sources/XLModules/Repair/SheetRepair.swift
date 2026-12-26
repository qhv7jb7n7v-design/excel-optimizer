// Causes of one sheet and its tables, drawings and pivot caches, in the order a person meets them.

import XLCore
import XLPackage

extension RepairRun {
    /// Rules with places in the part of the sheet itself, and those of its tables.
    private static let rulesOfSheets: Set<String> = [
        "missingRuleFormat", "notNumber", "emptyList", "longHeader", "frozenPane", "validationTable",
        "emptyFilterValue", "filterOrder", "totalsRow", "mergeOverlap", "elementOrder", "emptyRules",
        "validationLostSheet", "cellOrder", "lostString", "emptyHeading", "otherHeading", "sectionOrder",
        "badAddress", "argumentCount", "longText",
    ]

    mutating func repairSheets() async throws {
        var seen: Set<PartName> = []
        for entry in context.sheets.entries {
            guard let part = entry.part, seen.insert(part).inserted else { continue }
            try Task.checkCancellation()
            if entry.kind == .worksheet { try await repairSheet(part) }
            for drawing in context.graph.parts(of: part, "drawing") { try repairDrawing(drawing, on: part) }
            for table in context.graph.parts(of: part, "pivotTable") {
                for cache in context.graph.parts(of: table, "pivotCacheDefinition") {
                    try repairPivotCache(cache, table: table)
                }
            }
        }
        // no sheet shows them
        for part in Set(causes.map(\.part)).sorted() {
            try repairDrawing(part, on: nil)
            try repairPivotCache(part, table: nil)
        }
    }

    private mutating func repairSheet(_ part: PartName) async throws {
        var taken = take(Self.rulesOfSheets, of: part)
        guard !taken.isEmpty else { return }
        var questions = RepairQuestions()
        if let cause = taken["missingRuleFormat"] {
            let formats = try await formatCount()
            questions.formatCount = formats.count
            if formats.count == nil {
                leaveAll(cause, formats.reason)
                taken["missingRuleFormat"] = nil
            }
        }
        if let cause = taken["lostString"] {
            let strings = try stringCount()
            questions.stringCount = strings.count
            if strings.count == nil {
                leaveAll(cause, strings.reason)
                taken["lostString"] = nil
            }
        }
        let rules = Set(taken.keys)
        let hasHeadings = !rules.isDisjoint(with: ["emptyHeading", "otherHeading", "lostString", "notNumber"])
        let needsTables = hasHeadings || !rules.isDisjoint(with: ["totalsRow", "emptyFilterValue", "filterOrder"])
        let tables = needsTables ? try self.tables(of: part) : []

        questions.rules = rules
        for table in tables {
            if hasHeadings { questions.watched.formUnion(headings(of: table).map(\.at)) }
            guard rules.contains("totalsRow"), table.hasTotals, let row = table.area?.lastRow else { continue }
            questions.watched.formUnion(
                table.columns.indices.compactMap { table.column($0) }.compactMap { CellAddress(row: row, column: $0) })
        }
        let pass = SheetRepairPass(part: part, questions)
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        // where a cell stands is not sure, and an edit names it by its address
        guard !pass.isMalformed else {
            for cause in taken.values { leaveAll(cause, .ambiguous) }
            return
        }

        var counts = Counts(rules: rules)
        var isTaken: Set<CellAddress> = []
        if hasHeadings {
            for table in tables where isListed(table, on: part, pass.tableLinks) {
                try repairHeadings(of: table, on: part, pass, &counts, &isTaken)
            }
        }
        for (at, cell) in pass.cells.sorted(by: { $0.key < $1.key }) where !isTaken.contains(at) {
            pass.judge(cell, at)
        }
        for hit in pass.found where rules.contains(hit.rule) {
            let place = hit.area.map { self.place($0, on: part) } ?? self.place(of: part)
            guard let edits = hit.edits else {
                found.leave(.opening(hit.rule), .ambiguous, [place])
                continue
            }
            found.add(
                RepairDraft(
                    kind: hit.kind, place: place, before: hit.before.map { .content($0) },
                    after: hit.after.map { .content($0) }, loss: hit.loss,
                    recalculates: hit.recalculates, edits: edits))
        }
        for (rule, reason, area) in pass.leftovers where rules.contains(rule) {
            found.leave(.opening(rule), reason, [area.map { place($0, on: part) } ?? place(of: part)])
        }
        for text in pass.longTexts {
            counts.add("longText")
            // the heading got the name of its column instead
            guard let cell = text.cell, !isTaken.contains(cell) else { continue }
            let place = place(cell.area, on: part)
            guard let draft = text.draft(at: place, in: part) else {
                found.leave(.opening("longText"), .ambiguous, [place])
                continue
            }
            found.add(draft)
        }
        counts.add(pass.seen)
        try repairValidations(pass.validations, on: part, &counts)
        for table in tables {
            repairFilters(of: table, &counts)
            if rules.contains("totalsRow") { repairTotals(of: table, on: part, pass, &counts) }
        }
        settle(taken, seen: counts.seen)
    }

    /// How many places of each rule the repair has seen. Only the rules that found something count: the repair looks
    /// for no causes of its own.
    private struct Counts {
        let rules: Set<String>
        private(set) var seen: [String: Int] = [:]

        init(rules: Set<String>) { self.rules = rules }

        mutating func add(_ rule: String, _ count: Int = 1) { seen[rule, default: 0] += count }
        mutating func add(_ counts: [String: Int]) { seen.merge(counts, uniquingKeysWith: +) }
    }

    // MARK: 17, 29

    private mutating func repairValidations(
        _ validations: [SheetRepairPass.Validation], on part: PartName, _ counts: inout Counts
    ) throws {
        guard !counts.rules.isDisjoint(with: ["validationTable", "validationLostSheet"]) else { return }
        var known: [[UInt8]: Set<[UInt8]>]?
        for validation in validations {
            let formula = OpeningFormula(validation.formula)
            guard formula.hasTableReference || formula.hasLostSheet else { continue }
            let place = validation.area.map { self.place($0, on: part) } ?? self.place(of: part)
            var better: (kind: FixKind, text: String, loss: ContentLoss)?
            if formula.hasLostSheet {
                counts.add("validationLostSheet")
                if formula.hasTableReference { counts.add("validationTable") }
                if RepairTexts.isLostArea(validation.formula) {
                    better = (.validationLostSheet, "#REF!", .alreadyLost)
                }
            } else {
                counts.add("validationTable")
                if known == nil { known = try columnsOfTables() }
                if validation.isList, let names = RepairTexts.column(validation.formula),
                    known?[NameKey.of(names.table)]?.contains(RepairTexts.columnKey(names.column)) == true
                {
                    let quoted = validation.formula.replacing("\"", with: "\"\"")
                    better = (.validationTable, "INDIRECT(\"\(quoted)\")", .noticeable)
                }
            }
            guard let better, let site = validation.site else {
                let rule = formula.hasLostSheet ? "validationLostSheet" : "validationTable"
                found.leave(.opening(rule), .ambiguous, [place])
                continue
            }
            found.add(
                RepairDraft(
                    kind: better.kind, place: place, before: .content(validation.formula),
                    after: .content(better.text), loss: better.loss,
                    edits: [ContentEdit(part: part, site: .node(site), operation: .setText(better.text))]))
        }
    }

    // MARK: tables

    private mutating func repairFilters(of table: RepairTable, _ counts: inout Counts) {
        for hit in table.filters.found {
            let rule = hit.kind == .filterOrder ? "filterOrder" : "emptyFilterValue"
            counts.add(rule)
            let place = ContentPlace.table(.userName(table.name))
            guard let operations = hit.operations else {
                found.leave(.opening(rule), .ambiguous, [place])
                continue
            }
            found.add(
                RepairDraft(
                    kind: hit.kind, place: place, loss: .none,
                    edits: operations.map {
                        ContentEdit(part: table.part, site: .node($0.site), operation: $0.operation)
                    }))
        }
    }

    private mutating func repairTotals(
        of table: RepairTable, on part: PartName, _ pass: SheetRepairPass, _ counts: inout Counts
    ) {
        let totals = repairTotals(table, on: part, formulas: pass.cells)
        counts.add("totalsRow", totals.seen)
        found.add(totals.drafts)
        found.leave(.opening("totalsRow"), .ambiguous, totals.leftovers.map { place($0.area, on: part) })
    }

    // MARK: K2

    private func headings(of table: RepairTable) -> [(at: CellAddress, name: String)] {
        guard table.hasHeadings, let row = table.area?.firstRow else { return [] }
        return table.columns.enumerated().compactMap { number, column in
            guard !column.name.isEmpty, let place = table.column(number),
                let at = CellAddress(row: row, column: place)
            else { return nil }
            return (at, column.name)
        }
    }

    /// Only a table the sheet names in `tableParts` counts.
    private func isListed(_ table: RepairTable, on sheet: PartName, _ links: Set<String>) -> Bool {
        links.contains { context.graph.relationship(from: sheet, id: $0)?.target == .part(table.part) }
    }

    /// Every heading cell gets the name of its column as a text, when it holds something else. A lost string or a wrong
    /// number there is one place with it.
    private mutating func repairHeadings(
        of table: RepairTable, on part: PartName, _ pass: SheetRepairPass, _ counts: inout Counts,
        _ isTaken: inout Set<CellAddress>
    ) throws {
        let headings = headings(of: table)
        let cells = headings.map { pass.cells[$0.at] ?? RepairCell() }
        let numbers = cells.filter { $0.type == "s" && !$0.hasLostString }.compactMap { RepairTexts.index($0.value) }
        let texts = try strings(Set(numbers))
        // a new cell needs a list of rows, and a part that is a sheet by its type too
        let type = context.graph.contentTypes.contentType(of: part)?.lowercased()
        let mayWrite = pass.hasData && type == Self.worksheetType
        for (heading, cell) in zip(headings, cells) {
            // a formula that shows the name of its column is right, and whether another one may go is not for us to say
            if cell.hasFormula {
                let isRight =
                    cell.type == "str" && RepairTexts.columnKey(cell.value) == RepairTexts.columnKey(heading.name)
                guard !isRight else { continue }
                let rule = RepairTexts.columnKey(cell.value).isEmpty ? "emptyHeading" : "otherHeading"
                counts.add(rule)
                found.leave(.opening(rule), .notSupported, [place(heading.at.area, on: part)])
                continue
            }
            guard let text = Self.shownText(of: cell, texts) else { continue }
            // a number is no heading, not even that of the column "2026"
            let isNumber = cell.type == "n" && cell.hasValue
            let isWrong = isNumber || RepairTexts.columnKey(text) != RepairTexts.columnKey(heading.name)
            guard isWrong || cell.isNoNumber, isTaken.insert(heading.at).inserted else { continue }
            let isEmpty = RepairTexts.columnKey(text).isEmpty
            let rule = isEmpty ? "emptyHeading" : "otherHeading"
            counts.add(rule)
            if cell.hasLostString { counts.add("lostString") }
            if cell.isNoNumber { counts.add("notNumber") }
            let place = place(heading.at.area, on: part)
            guard mayWrite, !pass.repeated.contains(heading.at) else {
                found.leave(.opening(rule), .ambiguous, [place])
                continue
            }
            // a cell that shows a blank text does hold one
            let isBlank = cell.hasLostString || text.isEmpty && !cell.hasValue
            found.add(
                RepairDraft(
                    kind: isBlank ? .emptyHeading : .otherHeading,
                    place: place,
                    before: isBlank ? nil : .content(text), after: .content(heading.name),
                    loss: .noticeable,
                    edits: [
                        ContentEdit(
                            part: part, site: .cell(heading.at, .content), operation: .setInlineString(heading.name))
                    ]))
        }
    }

    /// nil: what Excel shows there is not known, so nothing is said of it (card A-09, K2).
    private static func shownText(of cell: RepairCell, _ strings: [Int: String]?) -> String? {
        if cell.hasLostString { return "" }
        switch cell.type {
        case "s": return cell.value.isEmpty ? "" : RepairTexts.index(cell.value).flatMap { strings?[$0] }
        case "n", "str", "inlineStr": return cell.value
        default: return cell.value.isEmpty ? "" : nil
        }
    }
}
