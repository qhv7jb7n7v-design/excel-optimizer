import Foundation
import XLPackage

/// How much a confirmed fix loses (design 7.1, section 5; techcard REPAIR-001, section 2). Every rule starts from the
/// strictest answer the place allows, and only what it proves with the source itself makes it milder. The words of the
/// module, its reasons and its helpers are not asked.
///
/// That the copy says what the fix does, and nothing else, is not the matter of this file: `ContentL2` has compared it.
final class ContentRules {
    /// One edit of an element, with the elements it stands in: the root, or the cell, first; the element itself last.
    struct Site {
        let edit: ContentEdit
        let chain: [ObservedElement]

        var element: ObservedElement { chain[chain.count - 1] }
        var parent: ObservedElement? { chain.count > 1 ? chain[chain.count - 2] : nil }
    }

    enum Verdict {
        case loses(ContentLoss)
        /// It is not what this kind of fix does, whatever was shown.
        case wrong
        /// It does more to the workbook than the person was told.
        case hides
    }

    let source: ContentBook
    private let lines: ContentLines
    let renames: SheetRenames
    /// Of all sheets, as the copy calls them.
    let sheetNames: [String]
    private var sites: [Int: [Site]] = [:]
    private var merged: [PartName: [String: Int]] = [:]
    /// What an edit leaves behind for another one: by the part of the merges, and by the path of a part that is lost.
    private var mergeCounts: [PartName: (fix: Int, isWritten: Bool, count: Int)] = [:]
    private var lostPaths: [String: Int] = [:]
    private var lostTypes: Set<String> = []
    /// Lists of the styles, and what comes first in them: one of each is enough.
    private var newLists: Set<String> = []

    /// `names`: the new name by the place in `sheets`.
    init(_ source: ContentBook, _ lines: ContentLines, names: [Int: String]) {
        self.source = source
        self.lines = lines
        renames = SheetRenames(
            pairs: source.sheets.compactMap { sheet in
                names[sheet.index].map { SheetRenames.Pair(old: sheet.name, new: $0) }
            })
        sheetNames = source.sheets.map { names[$0.index] ?? $0.name }
    }

    /// No rule holds. The person was shown less than this place can lose, or agreed to a loss that is not the one of this
    /// kind: a refusal either way, so an unknown change never hides behind a heavy word.
    static func unproven(_ fix: ContentFix, _ loss: ContentLoss) -> Verdict { loss > fix.loss ? .loses(loss) : .wrong }

    private static func worst(_ verdicts: [Verdict]) -> Verdict {
        var worst = ContentLoss.none
        for verdict in verdicts {
            guard case .loses(let loss) = verdict else { return .wrong }
            worst = max(worst, loss)
        }
        return .loses(worst)
    }

    // MARK: cells

    /// `old` nil: the cell is new. Only the edits of this fix are asked about, though others may change the same cell.
    func cell(
        _ fix: ContentFix, _ edits: [ContentEdit], at address: CellAddress, of sheet: PartName, _ old: ObservedCell?,
        _ new: ObservedCell
    ) -> Verdict {
        let isLost = old.map(isLostString) ?? false
        switch fix.kind {
        case .longSheetName:
            guard let before = old?.formula, let after = new.formula, before.attributes == after.attributes,
                changesFormulaAlone(edits)
            else {
                return .wrong
            }
            return renamed(before.text, after.text)
        case .emptyHeading, .otherHeading:
            guard isHeading(edits), let text = new.inline.map(Self.text), old?.formula == nil,
                heading(address, of: sheet).contains(where: { Self.isSameHeading($0, text) })
            else { return .wrong }
            let isEmpty = isLost || old.map(Self.isEmpty) ?? true
            return isEmpty == (fix.kind == .emptyHeading) ? .loses(.noticeable) : .wrong
        case .longText:
            guard let before = old?.inline.map(Self.text), let after = new.inline.map(Self.text), isHeading(edits)
            else { return .wrong }
            return cut(before, after)
        case .notNumber:
            guard let old, old.formula == nil, Self.isNotNumber(old), new.formula == nil, new.type == "e",
                new.value == "#NUM!"
            else {
                return .wrong
            }
            return .loses(.data)
        case .badAddress:
            guard let old, let formula = old.formula, Self.isPlain(formula), new.formula == nil,
                WrittenFormula(formula.text).hasBadAddress, Self.isNumber(old), changesFormulaAlone(edits)
            else { return .wrong }
            return .loses(.formula)
        case .argumentCount:
            guard let before = old?.formula, let after = new.formula, Self.isPlain(before), Self.isPlain(after),
                isRounding(before.text, after.text),
                changesFormulaAlone(edits) || new.value == nil && clearsValue(edits)
            else { return .wrong }
            return .loses(.formula)
        case .functionPrefix, .missingArgument, .sortOrder, .arrayLiteral, .unsupportedFormula, .frozenResult,
            .frozenFormula, .frozenError:
            return google(fix, edits, at: address, of: sheet, old, new)
        default: break
        }
        // the rest: no rule of its own, so the place decides
        guard let old else { return Self.unproven(fix, .data) }
        let isRepair = fix.kind.mode == .repair
        // the line tells the person why the value goes
        if isRepair, let reason = reason(old), reason != fix.kind { return .wrong }
        // a new formula in the same cell is the matter of the fix that asked for it
        let isFormula = edits.contains {
            if case .cell(_, let field) = $0.site { field == .formula || field == .content } else { true }
        }
        if new.formula != nil, let before = old.formula, let after = new.formula {
            guard !isFormula || before.attributes == after.attributes && isUntouched(before.text, after.text)
            else {
                return Self.unproven(fix, .formula)
            }
            let isUseless = isLost || Self.isNotNumber(old) || !isRepair && old.type == "e" && old.value == "#NAME?"
            // the values of an array are of all its cells, not of the first one alone
            let isShared = isLost && ["array", "dataTable"].contains(before.attributes["t"])
            if new.value == nil, new.inline == nil, old.inline == nil, isUseless, !isShared { return .loses(.none) }
            return Self.unproven(fix, .data)
        }
        if old.formula != nil { return Self.unproven(fix, isSameText(old.value, new.value) ? .formula : .data) }
        if isLost, Self.isEmpty(new) { return .loses(.alreadyLost) }
        return Self.unproven(fix, .data)
    }

    /// Card GSHEET-002. The kind is a matter of the check too: the words of the checkbox depend on it.
    private func google(
        _ fix: ContentFix, _ edits: [ContentEdit], at address: CellAddress, of sheet: PartName, _ old: ObservedCell?,
        _ new: ObservedCell
    ) -> Verdict {
        guard let old, let before = old.formula,
            ["normal", "array", "shared"].contains(before.attributes["t"] ?? "normal")
        else { return .wrong }
        let group = before.attributes["t"] == "shared" ? source.sharedFormula(at: address, of: sheet) : nil
        guard before.attributes["t"] != "shared" || group != nil else { return .wrong }
        // the line names the cells of the array: the one that is changed has to be the first of them
        if before.attributes["t"] == "array", ContentBook.arrayArea(before.attributes["ref"], at: address) == nil {
            return .wrong
        }
        if let after = new.formula {
            guard changesFormulaAlone(edits),
                let rewrite = GoogleFormulaCheck.rewrite(from: before.text, to: after.text), let step = rewrite.step
            else { return .wrong }
            // Google lets the result grow, an array formula of Excel keeps its cells
            var isFixed = before.attributes["t"] == "array"
            if isFixed {
                guard before.attributes == after.attributes else { return .wrong }
            } else {
                // an ordinary formula would answer with the first item where Google took them all
                switch GoogleArrayCheck.need(of: after.text) {
                case .none: guard before.attributes == after.attributes else { return .wrong }
                case .array(let isWide):
                    guard Self.isPlain(before), after.attributes == ["t": "array", "ref": address.description] else {
                        return .wrong
                    }
                    isFixed = isWide
                case .unknown: return .wrong
                }
            }
            // the ranges of the other cells may be of another size: `{$A$1:A1;B1}`
            if step == .braces, group.map({ $0.count > 1 }) == true { return .wrong }
            let kind: FixKind =
                switch step {
                case .prefix: .functionPrefix
                case .argument: .missingArgument
                case .order: .sortOrder
                case .braces: .arrayLiteral
                }
            guard kind == fix.kind else { return .wrong }
            var consequences = rewrite.consequences
            if isFixed { consequences.insert(.fixedArea) }
            return consequences.isSubset(of: fix.consequences) ? .loses(rewrite.loss) : .hides
        }
        // the other cells of an array keep what is written in them, so it has to be there
        if before.attributes["t"] == "array", source.array(at: address, of: sheet)?.isWhole != true { return .wrong }
        let text = group?.text ?? before.text
        let stand = GoogleFormulaCheck.standIn(text)
        // Google writes no stand-in for more than one cell
        guard stand == nil || Self.isPlain(before), let saved = Self.saved(old), let value = Self.saved(new),
            let loss = GoogleFormulaCheck.loss(from: text, saved: saved, to: value)
        else { return .wrong }
        let isError = if case .error = value { true } else { false }
        let kind: FixKind =
            switch stand {
            case nil: .unsupportedFormula
            case _? where isError: .frozenError
            case let stand?: stand.isRest ? .frozenResult : .frozenFormula
            }
        return kind == fix.kind ? .loses(loss) : .wrong
    }

    /// The text of a formula stands in the cell itself.
    private static func saved(_ cell: ObservedCell) -> GoogleFormulaCheck.Saved? {
        guard let value = cell.value, cell.inline == nil else { return nil }
        return switch cell.type {
        case nil, "n": isNumber(cell) ? .number(value) : nil
        case "str": .text(value)
        case "b": .boolean(ContentBook.isTrue(WrittenText.trimmed(value)))
        case "e": .error(value)
        default: nil
        }
    }

    private func isHeading(_ edits: [ContentEdit]) -> Bool {
        edits.allSatisfy { if case .cell(_, .content) = $0.site { true } else { false } }
    }

    /// What the cell shows stays.
    private func changesFormulaAlone(_ edits: [ContentEdit]) -> Bool {
        edits.allSatisfy { if case .cell(_, .formula) = $0.site { true } else { false } }
    }

    /// The value goes with the change of the formula, and no other comes for it.
    private func clearsValue(_ edits: [ContentEdit]) -> Bool {
        edits.allSatisfy { edit in
            switch edit.site {
            case .cell(_, .formula): true
            case .cell(_, .value), .cell(_, .type): edit.operation == .remove
            default: false
            }
        }
    }

    /// The names the tables of the sheet have for the heading in this cell.
    private func heading(_ address: CellAddress, of sheet: PartName) -> [String] {
        source.tables.filter { $0.sheet == sheet }.compactMap { table in
            let index = address.column - table.area.first.column
            guard address.row == table.area.first.row, table.columns.indices.contains(index),
                address.column <= table.area.last.column, table.element.attribute("headerRowCount") != "0"
            else { return nil }
            return table.columns[index]
        }
    }

    private static func isSameHeading(_ column: String, _ text: String) -> Bool {
        isSameText(column, text) || isSameText(WrittenText.decoded(column), WrittenText.decoded(text))
    }

    private static func isEmpty(_ cell: ObservedCell) -> Bool {
        cell.formula == nil && cell.value ?? "" == "" && cell.inline.map(text) ?? "" == ""
    }

    /// Its text is a number of a list that is shorter.
    func isLostString(_ cell: ObservedCell) -> Bool {
        guard cell.type == "s", let count = source.sharedStrings, let index = Int(WrittenText.trimmed(cell.value ?? ""))
        else {
            return false
        }
        return index < 0 || index >= count && !source.mayHold(.sharedStrings)
    }

    private static func isNumber(_ cell: ObservedCell) -> Bool {
        guard cell.type == nil || cell.type == "n", let value = cell.value else { return false }
        return Double(WrittenText.trimmed(value)) != nil && !isNotNumber(cell)
    }

    /// Words other programs write for what is no number.
    static func isNotNumber(_ cell: ObservedCell) -> Bool {
        guard cell.type == nil || cell.type == "n", let value = cell.value else { return false }
        var word = WrittenText.trimmed(value).lowercased()
        if word.hasPrefix("-") || word.hasPrefix("+") { word.removeFirst() }
        return ["nan", "inf", "infinity"].contains(word)
    }

    /// Why this cell has no value of its own, in the words of the repair; nil: it has one.
    private func reason(_ cell: ObservedCell) -> FixKind? {
        if isLostString(cell) { return cell.formula == nil ? .missingString : .missingStringFormula }
        if Self.isNotNumber(cell) { return cell.formula == nil ? .notNumber : .notNumberFormula }
        return nil
    }

    /// A value that goes for a reason of its own has a line with that reason, whatever else changes in the cell. A
    /// formula of Google Sheets gets another one and says so itself.
    func isReasonTold(_ old: ObservedCell, _ new: ObservedCell, _ kinds: [FixKind]) -> Bool {
        guard old.formula != nil, new.formula != nil, old.value != nil, new.value == nil,
            kinds.allSatisfy({ $0.mode == .repair }), let reason = reason(old)
        else { return true }
        return kinds.contains(reason)
    }

    private static func isPlain(_ formula: ObservedCell.Formula) -> Bool {
        formula.attributes["t"] ?? "normal" == "normal" && formula.attributes["ref"] == nil
            && formula.attributes["si"] == nil
    }

    // MARK: formulas

    /// The same but for the new names of sheets, which belong to another fix.
    private func isUntouched(_ old: String, _ new: String) -> Bool {
        isSameText(renames.restored(new, toward: old).text, old)
    }

    /// Nothing but names of sheets has changed, and at least one has.
    private func renamed(_ old: String, _ new: String) -> Verdict {
        let (text, count) = renames.restored(new, toward: old)
        return count > 0 && isSameText(text, old) ? .loses(.noticeable) : .wrong
    }

    /// `FLOOR(a,b,c)` became `_xlfn.FLOOR.MATH(a,b,c)`, and nothing else: only calls with one argument or three.
    private func isRounding(_ old: String, _ new: String) -> Bool {
        let before = WrittenFormula(old).pieces
        let after = WrittenFormula(renames.restored(new, toward: old).text).pieces
        guard before.count == after.count else { return false }
        var isChanged = false
        for (index, (a, b)) in zip(before, after).enumerated() where !a.bytes.elementsEqual(b.bytes) {
            let name = a.string.uppercased()
            guard name == "FLOOR" || name == "CEILING", b.string == "_xlfn.\(name).MATH",
                [1, 3].contains(Self.arguments(before, after: index))
            else { return false }
            isChanged = true
        }
        return isChanged
    }

    /// Of a call whose name is here; 0: it is no call.
    private static func arguments(_ pieces: [WrittenFormula.Piece], after index: Int) -> Int {
        var (depth, count) = (0, 1)
        for piece in pieces[(index + 1)...] {
            if piece.isByte("(") {
                depth += 1
            } else if piece.isByte(")") {
                depth -= 1
                if depth == 0 { return count }
            } else if depth == 0 {
                return 0
            } else if depth == 1, piece.isByte(",") {
                count += 1
            }
        }
        return 0
    }

    /// Something in the text still leads somewhere: a sheet, another workbook, a table. Then `#REF!` in its place is a
    /// loss of our own.
    private func isAlive(_ text: String) -> Bool {
        let formula = WrittenFormula(text)
        for (index, piece) in formula.pieces.enumerated() {
            if let sheet = WrittenFormula.sheet(piece) {
                let isDead = index + 1 < formula.pieces.count && formula.pieces[index + 1].kind == .error
                if let book = sheet.book {
                    if let number = Int(book.dropFirst().dropLast()), isLostLink(number) { continue }
                    if !isDead { return true }
                } else if !isDead,
                    sheet.names.contains(where: { name in
                        source.sheets.contains { SheetRenames.isSame($0.name, name) }
                    })
                {
                    return true
                }
            } else if piece.kind == .word, index + 1 < formula.pieces.count,
                formula.pieces[index + 1].kind == .bracket,
                source.mayHold(.table)
                    || source.tables.contains(where: {
                        SheetRenames.isSame($0.element.attribute("displayName") ?? "", piece.string)
                    })
            {
                return true
            }
        }
        return !formula.bareReferences.isEmpty
    }

    private func leadsToLostLink(_ text: String) -> Bool {
        WrittenFormula(text).sheets.contains { sheet in
            guard let book = sheet.book, let number = Int(book.dropFirst().dropLast()) else { return false }
            return isLostLink(number)
        }
    }

    private func isLostLink(_ number: Int) -> Bool {
        number > source.externalLinks && !source.mayHold(.externalLink)
    }

    // MARK: elements

    /// The loss of one edit. Fixes that only make sense as a whole are asked about in `whole`.
    func node(_ fix: ContentFix, _ number: Int, _ site: Site) -> Verdict {
        switch fix.kind {
        case .nameWithoutSheet, .emptyFilterValue, .lostSheetLink, .pivotTypes, .totalsRow, .longText:
            sites[number, default: []].append(site)
            return .loses(.none)
        default: break
        }
        remember(number, site)
        let isProven = proof(fix, site)
        guard let isProven else { return .wrong }
        return isProven ? .loses(Self.mildest(fix.kind)) : Self.unproven(fix, Self.strictest(site))
    }

    private func remember(_ number: Int, _ site: Site) {
        let element = site.element
        switch (element.name, site.edit.operation) {
        case ("mergeCell", .remove):
            guard let list = site.parent else { return }
            let known = mergeCounts[site.edit.part]
            let count = known?.count ?? list.children.count
            let old = list.attribute("count")
            mergeCounts[site.edit.part] = (number, known?.isWritten ?? (old != nil), count - 1)
        case ("Relationship", .remove):
            guard let owner = ContentBook.owner(of: site.edit.part), let target = element.attribute("Target"),
                let path = ContentBook.path(target, from: owner)
            else { return }
            lostPaths[ContentBook.key(path)] = number
        case ("Override", .remove): lostTypes.insert(ContentBook.key(element.attribute("PartName") ?? ""))
        default: break
        }
    }

    /// Fixes that leave something of what they take away: the type of a part that is lost, the number of the merges.
    /// `copy`: the numbers there.
    func unfinished(mergeCounts copy: [PartName: String]) -> [Int] {
        let types = lostPaths.filter { source.hasType($0.key) && !lostTypes.contains($0.key) }.map(\.value)
        let counts = mergeCounts.filter { part, merges in
            merges.isWritten && merges.count > 0 && copy[part] != String(merges.count)
        }
        return Set(types + counts.map(\.value.fix)).sorted()
    }

    /// What is left to lose when the rule of the kind holds.
    private static func mildest(_ kind: FixKind) -> ContentLoss {
        switch kind {
        case .missingRuleFormat, .emptyName, .emptyAnchor, .nameLostSheet, .nameLostLink, .validationLostSheet,
            .customPartLost, .themeLost:
            .alreadyLost
        case .numberFormat, .longFontName, .fontSize, .validationTable, .longSheetName, .cellFont: .noticeable
        case .longHeader: .data
        default: .none
        }
    }

    /// The most a change of this place can lose.
    private static func strictest(_ site: Site) -> ContentLoss {
        let names = site.chain.map(\.name)
        let own = site.element.name
        if names.contains(where: { ["c", "si", "is", "sheetData", "sheets", "Relationship", "Override"].contains($0) })
        {
            return .data
        }
        if names.contains("sharedItems") || own == "sst" || own == "Types" || own == "Relationships" { return .data }
        if case .setAttribute(let name, _) = site.edit.operation {
            let formulas = ["location", "textlink", "fmlaLink", "fmlaRange", "sheet"]
            return formulas.contains(name.localName) ? .formula : .noticeable
        }
        if formulas.contains(own) || own == "definedNames" { return .formula }
        if case .remove = site.edit.operation, holds(site.element, formulas.union(["t", "v"])) { return .data }
        return .noticeable
    }

    private static let formulas: Set<String> = [
        "f", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula", "definedName",
        "FmlaLink",
        "FmlaRange", "FmlaPict", "FmlaMacro", "FmlaGroup", "FmlaTxbx",
    ]

    private static func holds(_ element: ObservedElement, _ names: Set<String>) -> Bool {
        element.children.contains { names.contains($0.name) || holds($0, names) }
    }

    /// Whether the change is what the kind says and the source needs it. nil: it is, but done in a wrong way.
    private func proof(_ fix: ContentFix, _ site: Site) -> Bool? {
        let element = site.element
        switch (fix.kind, site.edit.operation) {
        // 1: the colour the rule points to is not there
        case (.missingRuleFormat, .setAttribute(let name, nil)):
            guard element.name == "cfRule", name == XMLName(nil, "dxfId"),
                let index = element.attribute("dxfId").flatMap({ Int($0) })
            else { return false }
            return isBeyond(index, "dxfs")
        // 2, 15, 37: a name that leads nowhere
        case (.emptyName, .setText("#REF!")):
            return element.name == "definedName" && WrittenText.trimmed(element.text).isEmpty
        case (.nameLostSheet, .setText("#REF!")):
            return element.name == "definedName" && WrittenFormula(element.text).hasBadAddress && !isAlive(element.text)
        case (.nameLostLink, .setText("#REF!")):
            return element.name == "definedName" && leadsToLostLink(element.text) && !isAlive(element.text)
        // 29: `#REF!!$A$1:$A$3` and nothing else
        case (.validationLostSheet, .setText("#REF!")):
            guard ["formula1", "formula2", "f"].contains(element.name), element.text.hasPrefix("#REF!!") else {
                return false
            }
            return WrittenFormula.isArea(WrittenFormula(String(element.text.dropFirst(6))).pieces)
        // 5
        case (.emptyAnchor, .remove):
            return ["twoCellAnchor", "oneCellAnchor", "absoluteAnchor"].contains(element.name)
                && element.children.allSatisfy { ["from", "to", "ext", "pos", "clientData"].contains($0.name) }
        // 7, 26: nothing but wrappers
        case (.emptyList, .remove):
            return Self.isExtension(site)
                && Self.isHollow(
                    element,
                    [
                        "controls", "sparklineGroups", "AlternateContent", "Choice", "Fallback", "ext", "extLst",
                        "oleObjects",
                    ])
        case (.emptyRules, .remove):
            return element.name != "sqref" && Self.isExtension(site)
                && Self.isHollow(
                    element, ["conditionalFormatting", "conditionalFormattings", "ext", "extLst"], besides: "sqref")
        // 16
        case (.frozenPane, .setAttribute(let name, let value?)):
            return name == XMLName(nil, "topLeftCell") && isBelowPane(element, value)
        // 17
        case (.validationTable, .setText(let text)):
            guard ["formula1", "f"].contains(element.name) else { return false }
            let quoted = element.text.replacing("\"", with: "\"\"")
            return isSameText(text, "INDIRECT(\"\(quoted)\")") && isColumnOfTable(element.text)
        // 19, 23, 25, K3, 35: `ContentL2` saw the same children; those of one name keep their order
        case (.filterOrder, .reorder(let order)):
            return element.name == "filters" && Self.keepsOrder(element, order) && SchemaOrder.isRight(element, order)
        case (.elementOrder, .reorder(let order)):
            return ["worksheet", "sheetPr", "dxf", "workbook", "styleSheet", "table", "font", "chartsheet"]
                .contains(element.name) && Self.keepsOrder(element, order) && SchemaOrder.isRight(element, order)
        // 21
        case (.pivotError, .setAttribute(let name, let value?)):
            guard element.name == "e", name == XMLName(nil, "v"), let old = element.attribute("v") else { return false }
            return Self.errors[old.uppercased()] == value
        // 22: an equal one stands before it
        case (.mergeOverlap, .remove):
            guard element.name == "mergeCell", let area = element.attribute("ref"), let index = Self.index(site),
                let list = site.parent
            else { return false }
            return firstPlaces(of: list, in: site.edit.part)[area].map { $0 < index } == true
        case (.mergeOverlap, .setAttribute(let name, let value?)):
            // a right number that is written as the source has it is not corrected
            let areas = Set(element.children.compactMap { $0.attribute("ref") })
            return element.name == "mergeCells" && areas.count < element.children.count && name == XMLName(nil, "count")
                && value == String(areas.count)
        // 24
        case (.emptyRun, .remove):
            return element.name == "r" && Self.text(of: element, runs: ["t"]).isEmpty
                && element.children.allSatisfy { ["rPr", "t"].contains($0.name) }
        // 27: the wrapper of a group of shapes, never what it holds
        case (.shapeGroup, .setNamespace(let uri)):
            return ["nvGrpSpPr", "cNvPr", "cNvGrpSpPr", "grpSpPr"].contains(element.name)
                && XMLNamespace.resolve(uri).0 == .spreadsheetDrawing
                && XMLNamespace.resolve(element.uri).0 == .drawingML
                && site.chain.dropLast().suffix(2).contains { $0.name == "grpSp" }
        // 30
        case (.nameSeparator, .setText(let text)):
            guard element.name == "definedName" else { return false }
            let areas = WrittenFormula(element.text).split(at: ";")
            let old = areas.map(WrittenFormula.text).joined(separator: ",")
            return areas.count > 1 && areas.allSatisfy(WrittenFormula.isArea) && isUntouched(old, text)
        // 32
        case (.emptyLinkID, .setAttribute(let name, let value?)):
            return name == XMLName(nil, "Id") && isNamed(site, value)
        case (.themeLost, .remove), (.customPartLost, .remove), (.propertiesLost, .remove):
            return isDeadLink(fix.kind, site)
        // 3, 9, 10, K4
        case (.numberFormat, .setAttribute(let name, let value?)):
            guard name == XMLName(nil, "formatCode"), let old = element.attribute("formatCode") else { return false }
            return Self.quotes(old) % 2 == 1 && Self.quotes(value) % 2 == 0 && Self.isOneQuoteLess(old, value)
        case (.longFontName, .setAttribute(let name, let value?)):
            guard ["name", "rFont"].contains(element.name), name == XMLName(nil, "val"),
                let old = element.attribute("val"), WrittenText.length(old) > 31
            else { return false }
            let first = WrittenText.trimmed(
                String(old.split(separator: ";", omittingEmptySubsequences: false).first ?? ""))
            return !value.isEmpty && WrittenText.length(value) <= 31
                && (isSameText(value, first) || isSameText(value, WrittenText.start(of: old, limit: 31)))
        case (.fontSize, .setAttribute(let name, let value?)):
            guard element.name == "sz", name == XMLName(nil, "val"), !Self.isFontSize(element.attribute("val")) else {
                return false
            }
            return Self.isFontSize(value) && value == source.mainFontSize
        case (.cellFont, let operation): return isFontRepaired(site, operation)
        // 11
        case (.longHeader, .setText(let text)):
            let headers = ["oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter"]
            guard headers.contains(element.name), WrittenText.length(element.text) > 255 else { return nil }
            return isSameText(text, WrittenText.startOfHeader(element.text, limit: 255)) ? true : nil
        // 8
        case (.longSheetName, let operation): return isRenamed(fix, site, operation)
        default: return false
        }
    }

    /// Where each area stands first. There may be as many fixes as merges, so the list is read once.
    private func firstPlaces(of merges: ObservedElement, in part: PartName) -> [String: Int] {
        if let known = merged[part] { return known }
        let areas = merges.children.enumerated().compactMap { index, merge in merge.attribute("ref").map { ($0, index) }
        }
        let places = Dictionary(areas, uniquingKeysWith: { first, _ in first })
        merged[part] = places
        return places
    }

    private static func index(_ site: Site) -> Int? {
        guard case .node(let path) = site.edit.site else { return nil }
        return path.last?.index
    }

    private static func keepsOrder(_ element: ObservedElement, _ order: [Int]) -> Bool {
        let children = element.children
        var last: [String: Int] = [:]
        for index in order {
            guard children.indices.contains(index) else { return false }
            let name = children[index].name
            if let before = last[name], before > index { return false }
            last[name] = index
        }
        return true
    }

    /// If it is called `ext`, one of a list of extensions: `a:ext` is the size of a shape.
    private static func isExtension(_ site: Site) -> Bool {
        site.element.name != "ext" || site.parent?.name == "extLst"
    }

    /// Only these elements, no text, and none of them with something inside but them.
    private static func isHollow(_ element: ObservedElement, _ names: Set<String>, besides: String? = nil) -> Bool {
        if element.name == besides { return element.children.isEmpty }
        if element.name == "ext", element.attribute("uri") == nil { return false }
        return names.contains(element.name) && WrittenText.trimmed(element.text).isEmpty
            && element.children.allSatisfy { isHollow($0, names, besides: besides) }
    }

    private func isBelowPane(_ pane: ObservedElement, _ value: String) -> Bool {
        guard pane.name == "pane", ["frozen", "frozenSplit"].contains(pane.attribute("state") ?? ""),
            let cell = ContentBook.address(value[...])
        else { return false }
        func size(_ name: String) -> Double { Double(pane.attribute(name) ?? "") ?? 0 }
        return Double(cell.column) > size("xSplit") && Double(cell.row) > size("ySplit")
    }

    /// `Table[Column]`, both there.
    private func isColumnOfTable(_ text: String) -> Bool {
        let pieces = WrittenFormula(text).pieces
        guard pieces.count == 2, pieces[0].kind == .word, pieces[1].kind == .bracket else { return false }
        let column = Self.columnName(pieces[1])
        return source.tables.contains { table in
            SheetRenames.isSame(table.element.attribute("displayName") ?? "", pieces[0].string)
                && table.columns.contains { SheetRenames.isSame(WrittenText.decoded($0), column) }
        }
    }

    /// `[Col'[umn]`: an apostrophe makes the next one a character.
    private static func columnName(_ bracket: WrittenFormula.Piece) -> String {
        var (name, isEscaped): ([UInt8], Bool) = ([], false)
        for byte in bracket.bytes.dropFirst().dropLast() {
            if byte == UInt8(ascii: "'"), !isEscaped {
                isEscaped = true
                continue
            }
            isEscaped = false
            name.append(byte)
        }
        return String(decoding: name, as: UTF8.self)
    }

    /// The words of Excel in other languages. An unknown one is no error to us, so its meaning would be a guess.
    private static let errors: [String: String] = [
        "#NV": "#N/A", "#Н/Д": "#N/A", "#N/D": "#N/A",
        "#BEZUG!": "#REF!", "#ССЫЛКА!": "#REF!", "#¡REF!": "#REF!", "#RIF!": "#REF!",
        "#ИМЯ?": "#NAME?", "#NOM?": "#NAME?", "#¿NOMBRE?": "#NAME?", "#NOME?": "#NAME?",
        "#ДЕЛ/0!": "#DIV/0!", "#¡DIV/0!": "#DIV/0!",
        "#ПУСТО!": "#NULL!", "#NUL!": "#NULL!", "#¡NULO!": "#NULL!", "#NULLO!": "#NULL!",
        "#ZAHL!": "#NUM!", "#ЧИСЛО!": "#NUM!", "#NOMBRE!": "#NUM!", "#¡NUM!": "#NUM!",
        "#WERT!": "#VALUE!", "#ЗНАЧ!": "#VALUE!", "#VALEUR!": "#VALUE!", "#¡VALOR!": "#VALUE!", "#VALORE!": "#VALUE!",
    ]

    /// Words about the file and its small picture: nothing in the workbook leads to them.
    private static let properties: Set = [
        "core-properties", "extended-properties", "custom-properties", "thumbnail",
    ]

    private func isDeadLink(_ kind: FixKind, _ site: Site) -> Bool {
        let element = site.element
        let kinds: Set<String>
        let strays: ContentStrays.Kind
        switch kind {
        case .themeLost: (kinds, strays) = (["theme"], .theme)
        case .customPartLost: (kinds, strays) = (["customXml"], .customXML)
        // of the package alone, and never the workbook itself
        case .propertiesLost: (kinds, strays) = (Self.properties, .properties)
        default: return false
        }
        if element.name == "Override" {
            // the type of a part goes with the relationship that led to it
            let name = element.attribute("PartName") ?? "/"
            let owner = kind == .propertiesLost ? nil : source.workbook
            return source.part(name) == nil && !source.mayHold(strays, target: name)
                && source.relationships(of: owner).contains {
                    kinds.contains(String($0.kind)) && !$0.isExternal
                        && ContentBook.isSamePath(ContentBook.path($0.target, from: owner), name)
                }
        }
        guard element.name == "Relationship", let owner = ContentBook.owner(of: site.edit.part) else { return false }
        let link = source.relationship(element, of: owner)
        return !link.isExternal && !link.target.hasPrefix("#") && link.part == nil
            && kinds.contains(String(link.kind)) && (kind != .propertiesLost || owner == nil)
            && !source.mayHold(strays, target: link.target)
    }

    private static func quotes(_ text: String) -> Int { text.utf8.count { $0 == UInt8(ascii: "\"") } }

    private static func isOneQuoteLess(_ old: String, _ new: String) -> Bool {
        let (a, b) = (Array(old.utf8), Array(new.utf8))
        guard a.count == b.count + 1 else { return false }
        let same = zip(a, b).prefix { $0 == $1 }.count
        // the pair ends where the texts part
        return same < a.count && a[same] == UInt8(ascii: "\"") || same == b.count && a[same] == UInt8(ascii: "\"")
            ? a[(same + 1)...].elementsEqual(b[same...]) && same > 0 && a[same - 1] == UInt8(ascii: "\"") : false
    }

    private static func isFontSize(_ value: String?) -> Bool {
        guard let size = value.flatMap({ Double($0) }) else { return false }
        return size >= 1 && size <= 409.55
    }

    /// Neither in this list of the styles nor in another part that may be the styles.
    private func isBeyond(_ index: Int, _ list: String) -> Bool {
        index >= source.styles(list) ?? 0 && !source.mayHold(.styles)
    }

    private func isFontRepaired(_ site: Site, _ operation: ContentOperation) -> Bool {
        let element = site.element
        let lists = ["fontId": "fonts", "fillId": "fills", "borderId": "borders"]
        switch operation {
        case .setAttribute(let name, "0"):
            guard element.name == "xf", name.namespace == nil, let list = lists[name.localName],
                let index = element.attribute(name.localName).flatMap({ Int($0) })
            else { return false }
            return isBeyond(index, list)
        case .insert(let new, let index):
            // a list the workbook does not have, or its first element
            let list = element.name == "styleSheet" ? new.name.localName : element.name
            return lists.values.contains(list) && isBeyond(0, list)
                && (element.name != "styleSheet" || SchemaOrder.isRight(new.name.localName, in: element, before: index))
                && newLists.insert("\(element.name) \(list)").inserted
        case .remove: return lists.values.contains(element.name) && element.children.isEmpty
        case .setAttribute(let name, _):
            return lists.values.contains(element.name) && element.children.isEmpty && name == XMLName(nil, "count")
        default: return false
        }
    }

    // MARK: a new name of a sheet

    private func isRenamed(_ fix: ContentFix, _ site: Site, _ operation: ContentOperation) -> Bool? {
        let element = site.element
        switch operation {
        case .setAttribute(let name, let value?):
            guard let old = element.attributes.first(where: { $0.name.isName(name) })?.value else { return nil }
            if site.parent?.name == "sheets", element.name == "sheet", name == XMLName(nil, "name") {
                return isGoodName(old, value) ? true : nil
            }
            if ["worksheetSource", "dataRef", "rangeSet"].contains(element.name), name == XMLName(nil, "sheet") {
                return ContentBook.relationship(of: element) == nil && renames.leads(old, to: value) ? true : nil
            }
            if element.name == "Relationship", name == XMLName(nil, "Target") {
                guard old.hasPrefix("#"), value.hasPrefix("#") else { return nil }
                return isProven(renamed(ContentBook.decoded(old), ContentBook.decoded(value)))
            }
            let formulas: Set = [
                "location", "textlink", "macro", "ref", "sheet", "fmlaLink", "fmlaRange", "fmlaMacro", "fmlaPict",
                "fmlaGroup", "fmlaTxbx",
            ]
            // a name, a tooltip or a value may look like an address
            guard formulas.contains(name.localName) else { return nil }
            return isProven(renamed(old, value))
        case .setText(let text):
            if element.name == "name", site.parent?.name == "pivotSource" {
                return isRenamedPivot(element.text, text) ? true : nil
            }
            guard Self.formulas.contains(element.name) else { return nil }
            return isProven(renamed(element.text, text))
        default: return nil
        }
    }

    private func isProven(_ verdict: Verdict) -> Bool? {
        if case .loses = verdict { true } else { nil }
    }

    /// `[Book.xlsx]Two words!PivotTable1`: no quotes there.
    private func isRenamedPivot(_ old: String, _ new: String) -> Bool {
        func parts(_ text: String) -> (book: Substring, sheet: Substring, table: Substring)? {
            guard let end = text.lastIndex(of: "!") else { return nil }
            var start = text.startIndex
            if text.first == "[", let close = text[..<end].firstIndex(of: "]") { start = text.index(after: close) }
            return (text[..<start], text[start..<end], text[end...])
        }
        guard let a = parts(old), let b = parts(new) else { return false }
        return a.book == b.book && a.table == b.table && renames.leads(String(a.sheet), to: String(b.sheet))
    }

    private func isGoodName(_ old: String, _ new: String) -> Bool {
        let forbidden = Set(":\\/?*[]")
        return WrittenText.length(old) > 31 && 1...31 ~= WrittenText.length(new)
            && !new.contains(where: forbidden.contains) && new.utf8.first != 0x27 && new.utf8.last != 0x27
            && !new.unicodeScalars.contains { $0.value < 0x20 }
            && sheetNames.count { SheetRenames.isSame($0, new) } == 1
    }

    // MARK: fixes as a whole

    /// Call it when all sites of the fix are known.
    func whole(_ fix: ContentFix, _ number: Int) -> Verdict {
        guard let sites = sites[number], !sites.isEmpty else { return .loses(.none) }
        let isProven: Bool
        switch fix.kind {
        case .nameWithoutSheet: return isLocalized(sites, number) ? .loses(.noticeable) : .wrong
        case .longText:
            // one string at a time: its place in the tree that was read
            let strings = Dictionary(grouping: sites) { site in
                let string = site.chain.first { $0.name == "si" || $0.name == "is" }
                return "\(site.edit.part.rawValue) \(string.map { $0.node } ?? -1) \(Self.cell(of: site) ?? "")"
            }
            return Self.worst(strings.values.map { cutElement($0, number) })
        case .lostSheetLink: return isLinked(sites) ? .loses(.noticeable) : .wrong
        case .emptyFilterValue: isProven = isBlankFilter(sites)
        case .pivotTypes: isProven = areTypesRight(sites)
        case .totalsRow: isProven = areTotalsRight(sites, number)
        default: return .wrong
        }
        return isProven ? .loses(.none) : Self.unproven(fix, sites.map(Self.strictest).max() ?? .data)
    }

    /// The sheets that have a name of their own, by the name.
    private lazy var localNames: [String: [String]] = {
        let list = source.workbook.flatMap(source.root)?.children.first { $0.name == "definedNames" }?.children ?? []
        let names = list.compactMap { name in
            name.attribute("localSheetId").map { ((name.attribute("name") ?? "").lowercased(), [$0]) }
        }
        return Dictionary(names, uniquingKeysWith: +)
    }()

    /// 13. One name for every sheet, each with the old address on that sheet.
    private func isLocalized(_ sites: [Site], _ number: Int) -> Bool {
        guard let first = sites.first(where: { $0.element.name == "definedName" }) else { return false }
        let name = first.element
        let local = XMLName(nil, "localSheetId")
        func isAddress(_ text: String, _ sheet: String?) -> Bool {
            guard let index = sheet.flatMap({ Int($0) }), sheetNames.indices.contains(index) else { return false }
            return isOnSheet(name.text, text, sheetNames[index])
        }
        if let own = name.attribute("localSheetId") {
            guard sites.count == 1, case .setText(let text) = first.edit.operation else { return false }
            lines.note(number, before: .shown(name.text), after: .shown(text))
            return isAddress(text, own)
        }
        var ids: [String] = []
        var texts: [String: String] = [:]
        for site in sites {
            switch site.edit.operation {
            case .remove, .setText, .setAttribute:
                guard isSamePlace(site, first) else { return false }
            case .insert(let new, _):
                guard site.element.name == "definedNames", new.name == XMLName(.spreadsheetML, "definedName"),
                    new.children.isEmpty, let id = new.attributes.first(where: { $0.name == local })?.value
                else { return false }
                // everything else the name said is said again
                let others = new.attributes.filter { $0.name != local }
                guard others.count == name.attributes.count,
                    name.attributes.allSatisfy({ old in
                        others.contains { old.name.isName($0.name) && isSameText(old.value, $0.value) }
                    }), isAddress(new.text, id)
                else { return false }
                ids.append(id)
                texts[id] = new.text
            default: return false
            }
        }
        // the old one is gone, or it is one of the new ones itself
        let own = sites.filter { $0.element.name == "definedName" }
        if !own.contains(where: { $0.edit.operation == .remove }) {
            var (id, text): (String?, String?) = (nil, nil)
            for site in own {
                switch site.edit.operation {
                case .setText(let new): text = new
                case .setAttribute(local, let new?): id = new
                default: return false
                }
            }
            guard let id, let text, isAddress(text, id) else { return false }
            ids.append(id)
            texts[id] = text
        }
        let all = texts.sorted { Int($0.key) ?? 0 < Int($1.key) ?? 0 }.map(\.value).joined(separator: "\n")
        lines.note(number, before: .shown(name.text), after: .shown(all))
        let existing = localNames[(name.attribute("name") ?? "").lowercased()] ?? []
        return (ids + existing).compactMap { Int($0) }.sorted() == Array(sheetNames.indices)
            && ids.count + existing.count == sheetNames.count
    }

    private func isSamePlace(_ a: Site, _ b: Site) -> Bool { a.edit.part == b.edit.part && a.edit.site == b.edit.site }

    /// `new` is `old` with the sheet before every address that had none.
    private func isOnSheet(_ old: String, _ new: String, _ sheet: String) -> Bool {
        let (before, after) = (WrittenFormula(old), WrittenFormula(new))
        guard !before.bareReferences.isEmpty, after.bareReferences.isEmpty else { return false }
        let bare = Set(before.bareReferences)
        var rest = after.pieces[...]
        for (index, piece) in before.pieces.enumerated() {
            if bare.contains(index) {
                guard let name = rest.popFirst().flatMap(WrittenFormula.sheet), name.book == nil, name.names.count == 1,
                    [sheet, WrittenText.decoded(sheet)].contains(where: { isSameText($0, name.names[0]) }),
                    name.isQuoted || WrittenFormula.mayStandWithoutQuotes(name.names[0])
                else { return false }
            }
            guard let next = rest.popFirst() else { return false }
            guard
                next.bytes.elementsEqual(piece.bytes)
                    || isSameText(renames.restored(next.string, toward: piece.string).text, piece.string)
            else { return false }
        }
        return rest.isEmpty
    }

    /// 33. One sheet without a part, one part without a sheet, and the edits bring them together. That the copy finds
    /// the sheet is for `ContentLinks` to say.
    private func isLinked(_ sites: [Site]) -> Bool {
        let lost = source.sheets.filter { $0.part == nil }
        let owned = Set(source.sheets.compactMap(\.part))
        let orphans = source.worksheets.filter { !owned.contains($0) }
        guard lost.count == 1, orphans.count == 1, !source.mayHold(.worksheet), let id = lost[0].relationship,
            !ContentBook.decoded(orphans[0].rawValue).contains(" "), let workbook = source.workbook
        else { return false }
        let links = source.relationships(of: workbook)
        func leads(_ target: String) -> Bool { source.part(target: target, from: workbook) == orphans[0] }
        // the id the sheet asks for, and those of the relationships that lead to the part, after the edits
        var wanted = id
        var given = links.filter { $0.kind == "worksheet" && $0.part == orphans[0] }.map(\.id)
        var (isSheetDone, isLinkDone) = (false, false)
        for site in sites {
            let isOfWorkbook = isOfWorkbook(site.edit.part)
            switch site.edit.operation {
            case .setAttribute(let name, let value?) where site.element.name == "sheet":
                guard name == XMLName(.officeRelationships, "id"), !isSheetDone,
                    ContentBook.relationship(of: site.element) == id
                else { return false }
                (wanted, isSheetDone) = (value, true)
            case .setAttribute(let name, let value?) where site.element.name == "Relationship":
                let link = source.relationship(site.element, of: workbook)
                guard isOfWorkbook, !isLinkDone, link.kind == "worksheet" else { return false }
                if name == XMLName(nil, "Target") {
                    guard link.id == id, leads(value) else { return false }
                    given.append(id)
                } else {
                    // it had none, or another one has the same and nobody asks by it
                    guard name == XMLName(nil, "Id"), link.part == orphans[0], Self.isGoodID(value),
                        !links.contains(where: { $0.id == value }),
                        link.id.isEmpty || links.count(where: { $0.id == link.id }) > 1 && isUnused(link.id)
                    else { return false }
                    given.removeAll { $0 == link.id }
                    given.append(value)
                }
                isLinkDone = true
            case .insert(let new, _):
                func value(_ name: String) -> String? { new.attributes.first { $0.name == XMLName(nil, name) }?.value }
                guard isOfWorkbook, !isLinkDone, site.element.name == "Relationships",
                    new.name == XMLName(.packageRelationships, "Relationship"), new.attributes.count == 3,
                    let own = value("Id"), !links.contains(where: { $0.id == own }),
                    value("Type")?.hasSuffix("/relationships/worksheet") == true, leads(value("Target") ?? "")
                else { return false }
                given.append(own)
                isLinkDone = true
            default: return false
            }
        }
        return !wanted.isEmpty && given.count { $0 == wanted } == 1
    }

    /// Another relationship of the workbook gets an id because it had none, or that of its neighbour. Its type and
    /// target are not touched, and whoever asked by the old id still finds the same part.
    private func isNamed(_ site: Site, _ value: String) -> Bool {
        guard let workbook = source.workbook, isOfWorkbook(site.edit.part),
            site.element.name == "Relationship", Self.isGoodID(value)
        else { return false }
        let links = source.relationships(of: workbook)
        let old = site.element.attribute("Id") ?? ""
        let same = links.filter { $0.id == old }
        guard old.isEmpty || same.count > 1, !links.contains(where: { $0.id == value }) else { return false }
        if isUnused(old) { return true }
        return !old.isEmpty
            && same.allSatisfy { $0.type == same[0].type && $0.target == same[0].target && !$0.isExternal }
    }

    /// The relationships of the workbook; the two names may be written in letters of another size.
    private func isOfWorkbook(_ part: PartName) -> Bool {
        guard let owner = ContentBook.owner(of: part), let workbook = source.workbook else { return false }
        return owner?.asciiLowercased == workbook.asciiLowercased
    }

    /// `xsd:ID`, of the characters everybody writes.
    private static func isGoodID(_ id: String) -> Bool {
        func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) || byte == UInt8(ascii: "_") }
        return id.utf8.first.map(isLetter) == true
            && id.utf8.allSatisfy { isLetter($0) || (0x30...0x39).contains($0) || [0x2D, 0x2E].contains($0) }
    }

    /// Nothing in the workbook part asks for a relationship by this id.
    private func isUnused(_ id: String) -> Bool {
        func asks(_ element: ObservedElement) -> Bool {
            element.attributes.contains { attribute in
                attribute.value == id
                    && ["id", "embed", "link", "pict"].contains {
                        attribute.name.isName(XMLName(.officeRelationships, $0))
                    }
            } || element.children.contains(where: asks)
        }
        return source.workbook.flatMap(source.root).map { !asks($0) } ?? false
    }

    /// 18. `<filter val=""/>` is "blank", and the list has its own word for that.
    private func isBlankFilter(_ sites: [Site]) -> Bool {
        /// Of every list on its own: a word in one says nothing about another.
        var lists: [ContentSite: (isRemoved: Bool, isBlank: Bool)] = [:]
        for site in sites {
            guard case .node(let path) = site.edit.site else { return false }
            switch site.edit.operation {
            case .remove:
                guard site.element.name == "filter", let list = site.parent, list.name == "filters",
                    WrittenText.trimmed(site.element.attribute("val") ?? "").isEmpty
                else { return false }
                let place = ContentSite.node(path.dropLast())
                lists[place, default: (false, false)].isRemoved = true
                if ContentBook.isTrue(list.attribute("blank")) { lists[place]?.isBlank = true }
            case .setAttribute(let name, let value):
                guard site.element.name == "filters", name == XMLName(nil, "blank"), ContentBook.isTrue(value) else {
                    return false
                }
                lists[site.edit.site, default: (false, false)].isBlank = true
            default: return false
            }
        }
        return lists.values.allSatisfy { $0.isRemoved && $0.isBlank }
    }

    /// 6. The words about a list of values against the values.
    private func areTypesRight(_ sites: [Site]) -> Bool {
        var lists: [ContentSite: (element: ObservedElement, attributes: [String: String])] = [:]
        for site in sites {
            guard site.element.name == "sharedItems", case .setAttribute(let name, let value) = site.edit.operation,
                name.namespace == nil
            else { return false }
            let own = Dictionary(
                site.element.attributes.map { ($0.name.local, $0.value) }, uniquingKeysWith: { first, _ in first })
            // no word but those about the values, and a boolean that Excel reads
            switch name.localName {
            case "minValue", "maxValue": break
            case let word where word.hasPrefix("contains"):
                guard value.map(["0", "1", "true", "false"].contains) ?? true else { return false }
            case "count": guard value == String(site.element.children.count) else { return false }
            default: return false
            }
            lists[site.edit.site, default: (site.element, own)].attributes[name.localName] = value
        }
        return lists.values.allSatisfy { Self.areTypesRight($0.element, $0.attributes) }
    }

    /// Dates that are also called numbers: Excel does not open such a field, with a list or without. Only the words about
    /// numbers go; the values are the same, and if there are others among the dates, the field has to say so.
    private static func areOnlyDates(_ list: ObservedElement, _ attributes: [String: String]) -> Bool {
        let aboutNumbers: Set = ["containsNumber", "containsInteger", "minValue", "maxValue"]
        let old = Dictionary(
            list.attributes.map { ($0.name.local, $0.value) }, uniquingKeysWith: { first, _ in first })
        let kinds = Set(list.children.map(\.name)).subtracting(["m"])
        guard ContentBook.isTrue(old["containsDate"]), ContentBook.isTrue(old["containsNumber"]),
            old["minValue"] != nil || old["maxValue"] != nil, list.children.isEmpty || kinds.contains("d")
        else { return false }
        return attributes == old.filter { !aboutNumbers.contains($0.key) }
            && (kinds.subtracting(["d"]).isEmpty || ContentBook.isTrue(old["containsMixedTypes"]))
    }

    private static func areTypesRight(_ list: ObservedElement, _ attributes: [String: String]) -> Bool {
        if areOnlyDates(list, attributes) { return true }
        let values = list.children
        guard !values.isEmpty, values.allSatisfy({ ["s", "n", "m"].contains($0.name) }) else { return false }
        let numbers = values.filter { $0.name == "n" }.map { $0.attribute("v").flatMap { Double($0) } }
        let known = numbers.compactMap { $0 }
        guard known.count == numbers.count else { return false }
        let (hasText, hasBlank) = (values.contains { $0.name == "s" }, values.contains { $0.name == "m" })
        func says(_ name: String, _ fallback: Bool) -> Bool {
            attributes[name].map { ContentBook.isTrue($0) } ?? fallback
        }
        func bound(_ name: String, _ value: Double?) -> Bool {
            guard let text = attributes[name] else { return value == nil }
            return value != nil && Double(text) == value
        }
        return says("containsString", true) == hasText && says("containsBlank", false) == hasBlank
            && says("containsNumber", false) == !known.isEmpty && !says("containsDate", false)
            && says("containsInteger", false) == (!known.isEmpty && known.allSatisfy { $0 == $0.rounded() })
            && says("containsMixedTypes", false) == (hasText && !known.isEmpty)
            && says("containsSemiMixedTypes", true) == (hasText || hasBlank)
            && bound("minValue", known.min()) && bound("maxValue", known.max())
    }

    /// 20. The table says of its last row what the cell there does.
    private func areTotalsRight(_ sites: [Site], _ number: Int) -> Bool {
        var (function, formula): (String?, String?) = (nil, nil)
        for site in sites {
            let column = site.chain.last { $0.name == "tableColumn" }
            guard column != nil, isSameColumn(site, sites[0]) else { return false }
            switch site.edit.operation {
            case .setAttribute(let name, let value?) where site.element.name == "tableColumn":
                guard name == XMLName(nil, "totalsRowFunction") else { return false }
                function = value
            case .insert(let new, _) where site.element.name == "tableColumn":
                guard new.name == XMLName(.spreadsheetML, "totalsRowFormula"), new.attributes.isEmpty else {
                    return false
                }
                formula = new.text
            case .setText(let text) where site.element.name == "totalsRowFormula": formula = text
            default: return false
            }
        }
        guard case .node(let path) = sites[0].edit.site, path.count >= 2,
            let table = source.tables.first(where: { $0.part == sites[0].edit.part }),
            let address = CellAddress(row: table.area.last.row, column: table.area.first.column + path[1].index),
            let cell = source.cell(address, of: table.sheet)?.formula, Self.isPlain(cell), !cell.text.isEmpty
        else { return false }
        lines.note(number, before: .nothing, after: .shown(cell.text) { self.isUntouched(cell.text, $0) })
        if function == "custom" { return formula.map { isUntouched(cell.text, $0) } ?? false }
        guard formula == nil, let function, let code = Self.subtotals[function] else { return false }
        let pieces = WrittenFormula(cell.text).pieces.filter { !$0.isByte(" ") }
        guard pieces.count >= 6, pieces[0].string.uppercased() == "SUBTOTAL", pieces[1].isByte("("),
            pieces[2].string == code, pieces[3].isByte(","), pieces[pieces.count - 1].isByte(")")
        else { return false }
        let argument = pieces[4..<(pieces.count - 1)]
        if argument.count == 2, isColumnOfTable(WrittenFormula.text(Array(argument))) {
            return SheetRenames.isSame(argument[4].string, table.element.attribute("displayName") ?? "")
                && SheetRenames.isSame(Self.columnName(argument[5]), WrittenText.decoded(table.columns[path[1].index]))
        }
        guard let area = ContentBook.area(WrittenFormula.text(Array(argument))) else { return false }
        return area.first.column == address.column && area.last.column == address.column
            && area.first.row == table.area.first.row + 1 && area.last.row == table.area.last.row - 1
    }

    private func isSameColumn(_ a: Site, _ b: Site) -> Bool {
        guard case .node(let one) = a.edit.site, case .node(let other) = b.edit.site else { return false }
        return a.edit.part == b.edit.part && one.count >= 2 && one.prefix(2).elementsEqual(other.prefix(2))
    }

    private static let subtotals = [
        "average": "101", "countNums": "102", "count": "103", "max": "104", "min": "105", "stdDev": "107", "sum": "109",
        "var": "110",
    ]

    // MARK: long texts

    /// The cell a site is inside of, by its place.
    private static func cell(of site: Site) -> String? {
        guard case .node(let path) = site.edit.site, site.chain.first?.name == "c" else { return nil }
        return path.prefix(3).map { String($0.index) }.joined(separator: " ")
    }

    /// 12, in the list of strings or by pieces in a cell: some runs shorter, some gone.
    private func cutElement(_ sites: [Site], _ number: Int) -> Verdict {
        guard let depth = sites[0].chain.firstIndex(where: { $0.name == "si" || $0.name == "is" }) else {
            return .wrong
        }
        let element = sites[0].chain[depth]
        var edits: [ElementShape.Edit] = []
        for (index, site) in sites.enumerated() {
            guard case .node(let path) = site.edit.site, site.chain.indices.contains(depth),
                site.chain[depth].node == element.node, site.edit.part == sites[0].edit.part
            else { return .wrong }
            switch (site.element.name, site.edit.operation) {
            case ("t", .setText), ("r", .remove), ("rPh", .remove), ("phoneticPr", .remove): break
            default: return .wrong
            }
            edits.append(
                ElementShape.Edit(
                    path: path.suffix(site.chain.count - 1 - depth), operation: site.edit.operation, id: index))
        }
        guard let shape = try? ElementShape.expected(element, edits) else { return .wrong }
        let (old, new) = (Self.text(element), shape.visibleText)
        lines.note(number, before: .shown(old), after: .shown(new))
        return cut(old, new)
    }

    /// The start of the old text, as long as a cell can hold.
    private func cut(_ old: String, _ new: String) -> Verdict {
        guard WrittenText.length(old) > 32_767, isSameText(new, WrittenText.start(of: old, limit: 32_767))
        else { return .wrong }
        return .loses(.data)
    }

    /// What the person sees: without the reading aids of Japanese.
    static func text(_ element: ObservedElement) -> String { text(of: element, runs: ["t", "r"]) }

    private static func text(of element: ObservedElement, runs: Set<String>) -> String {
        element.children.filter { runs.contains($0.name) }
            .map { $0.name == "t" ? $0.text : text(of: $0, runs: ["t"]) }.joined()
    }
}
