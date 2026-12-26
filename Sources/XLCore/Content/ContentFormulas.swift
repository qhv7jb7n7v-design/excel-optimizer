import XLPackage

// What happens to the saved result and to the type of a cell when its formula is corrected (design 7.1, section 3).
// The modules take the edits from here, so that no module forgets that a result goes with the formula it came from.
// Whether a list tears a group apart is seen by the planner: `FormulaTouch` reads the sheet itself.

/// A cell with a formula, as the source has it. It holds texts of the workbook: never print it.
package struct FormulaCell: Sendable, Hashable {
    package let address: CellAddress
    /// The attribute `t`; nil: not there.
    package let type: String?
    /// The text of `v`; nil: there is none.
    package let value: String?
    /// The number of a text that the list of strings does not hold (K1): only who has read the list knows.
    package let isLostString: Bool

    package init(_ address: CellAddress, type: String?, value: String?, isLostString: Bool = false) {
        self.address = address
        self.type = type
        self.value = value
        self.isLostString = isLostString
    }

    /// False: Excel does not take the result, so it may not stay in the file.
    package var isReadable: Bool {
        guard let value, !value.isEmpty else { return true }
        switch type ?? "n" {
        case "n":
            var word = value.lowercased()[...]
            while let last = word.unicodeScalars.last, Self.blanks.contains(last) { word.unicodeScalars.removeLast() }
            word = word.drop { $0.unicodeScalars.allSatisfy(Self.blanks.contains) }
            if word.hasPrefix("-") || word.hasPrefix("+") { word.removeFirst() }
            return !["nan", "inf", "infinity"].contains(word)
        case "s": return !isLostString
        default: return true
        }
    }

    private static let blanks: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r"]
}

package enum FormulaChange: Sendable, Hashable {
    /// The same formula written differently: another name of a sheet, a name with its sheet. The result stays.
    case respelled(String)
    /// Another formula, or one that Excel did not know before (`#NAME?`): the result is of the old one.
    case replaced(String)
    /// The formula is right and its result is not: `NaN`, a text that is not in the list.
    case recalculated
    /// The formula goes, the saved result stays as a value. An error is a result only where the module says so.
    case frozen(allowingErrors: Bool)
}

/// What stands or falls together. The cells of a shared formula are all of them: the planner refuses a group of which
/// one was forgotten.
package enum FormulaUnit: Sendable, Hashable {
    case ordinary(FormulaCell)
    /// `t="array"`: the other cells of its area hold values and no formula.
    case array(FormulaCell)
    /// The text stands in the master alone.
    case shared(master: FormulaCell, others: [FormulaCell])
    // A data table is not here: it is never corrected.

    fileprivate var master: FormulaCell {
        switch self {
        case .ordinary(let cell), .array(let cell), .shared(let cell, _): cell
        }
    }

    fileprivate var cells: [FormulaCell] {
        if case .shared(let master, let others) = self { [master] + others } else { [master] }
    }
}

package struct FormulaEdits: Sendable, Hashable {
    package let edits: [ContentEdit]
    /// For `ContentFix.recalculates`: true exactly when a result is taken away.
    package let recalculates: Bool

    /// nil: the change is not possible, so the cause stays (`ContentLeftover`): an empty formula, no result to keep, or
    /// nothing to calculate again.
    package init?(_ change: FormulaChange, of unit: FormulaUnit, in part: PartName) {
        var edits: [ContentEdit] = []
        func add(_ cell: FormulaCell, _ field: CellField, _ operation: ContentOperation) {
            edits.append(ContentEdit(part: part, site: .cell(cell.address, field), operation: operation))
        }
        var stale: [FormulaCell] = []
        switch change {
        case .respelled(let text), .replaced(let text):
            guard !text.isEmpty else { return nil }
            add(unit.master, .formula, .setText(text))
            let isOther = if case .replaced = change { true } else { false }
            stale = unit.cells.filter { $0.value != nil && (isOther || !$0.isReadable) }
        case .recalculated:
            stale = unit.cells.filter { !$0.isReadable }
            guard !stale.isEmpty else { return nil }
        case .frozen(let allowingErrors):
            for cell in unit.cells {
                guard cell.value?.isEmpty == false, cell.isReadable, allowingErrors || cell.type != "e" else {
                    return nil
                }
                add(cell, .formula, .remove)
            }
        }
        for cell in stale {
            add(cell, .value, .remove)
            // the type says what the result was; without it an attribute that is not there cannot be removed
            if cell.type != nil { add(cell, .type, .remove) }
        }
        self.edits = edits
        recalculates = !stale.isEmpty
    }
}

// MARK: - The check of a list

/// What the edits of one sheet do to its formulas: whether a cell loses one, and the first edit that may not be made:
/// a master goes while others read it, a new text for a cell that has none of its own, a data table.
final class FormulaTouch: XMLEventHandler {
    private static let row = XMLName(.spreadsheetML, "row")
    private static let cell = XMLName(.spreadsheetML, "c")
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let reference = XMLName(nil, "r")
    private static let type = XMLName(nil, "t")
    private static let group = XMLName(nil, "si")
    private static let area = XMLName(nil, "ref")
    static let vocabulary = XMLVocabulary([row, cell, formula, reference, type, group, area])

    private let rowID = vocabulary.id(of: row)
    private let cellID = vocabulary.id(of: cell)
    private let formulaID = vocabulary.id(of: formula)
    private let referenceID = vocabulary.id(of: reference)
    private let typeID = vocabulary.id(of: type)
    private let groupID = vocabulary.id(of: group)
    private let areaID = vocabulary.id(of: area)

    private enum Touch {
        case lost, written, reworded  // no formula, one of its own, another text with the attributes of the old one
    }

    private var cells: [CellAddress: (touch: Touch, fix: FixID?)] = [:]
    private var nodes: [[Int]: FixID?] = [:]
    private(set) var losesFormula = false
    /// Not nil: the list is refused.
    private(set) var problem: (fix: FixID?, site: CellAddress?)?
    /// By `si`: whose edit took the master, and the groups that somebody still reads.
    private var lostMasters: [String: (fix: FixID?, site: CellAddress?)] = [:]
    private var read: Set<String> = []

    /// The number of each open element among the children of its parent; the root has none.
    private var path: [Int] = []
    /// How many children each open element has had, the root first.
    private var counts: [Int] = []
    private var rowNumber = 0
    private var columnNumber = 0
    private var cellDepth: Int?

    init(_ edits: [PlannedContentEdit]) {
        for edit in edits {
            switch (edit.site, edit.operation) {
            case (.cell(let address, .content), _), (.cell(let address, .formula), .remove):
                cells[address] = (.lost, edit.fix)
            case (.cell(let address, .formula), .setFormula), (.cell(let address, .formula), .setArrayFormula):
                cells[address] = (.written, edit.fix)
            case (.cell(let address, .formula), _): cells[address] = (.reworded, edit.fix)
            // a new text takes the place of all children; the cells are nowhere but in `sheetData`
            case (.node(let path), .remove), (.node(let path), .setText):
                if path.isEmpty || path.first?.name == "sheetData" {
                    nodes.updateValue(edit.fix, forKey: path.map(\.index))
                }
            default: continue
            }
        }
    }

    /// Nothing to read the sheet for.
    var isEmpty: Bool { cells.isEmpty && nodes.isEmpty }

    /// After the sheet is read.
    func finish() {
        guard problem == nil else { return }
        problem = lostMasters.filter { read.contains($0.key) }.min { $0.key < $1.key }?.value
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        path.removeSubrange(max(depth - 1, 0)...)
        counts.removeSubrange(depth...)
        if depth > 0 {
            path.append(counts[depth - 1])
            counts[depth - 1] += 1
        }
        counts.append(0)
        if let open = cellDepth, depth <= open { cellDepth = nil }
        guard let name = element.name else { return .proceed }
        if name == rowID {
            // a row or a cell without an address follows the one before it
            rowNumber = referenceID.flatMap { element.integer($0).value } ?? rowNumber + 1
            columnNumber = 0
        } else if name == cellID {
            let address = referenceID.flatMap { element.cellAddress($0).value }
            columnNumber = address?.column ?? columnNumber + 1
            rowNumber = address?.row ?? rowNumber
            cellDepth = depth
        } else if name == formulaID, let open = cellDepth, depth == open + 1 {
            check(
                type: typeID.flatMap { element.attribute($0) }, group: groupID.flatMap { element.attribute($0) } ?? "",
                isMaster: areaID.flatMap { element.attribute($0) } != nil)
        }
        return problem == nil ? .proceed : .stop
    }

    /// The formula at `path`.
    private func check(type: String?, group: String, isMaster: Bool) {
        let address = CellAddress(row: rowNumber, column: columnNumber)
        var found = address.flatMap { cells[$0] }
        if found == nil, !nodes.isEmpty {
            for index in path.indices {
                if let fix = nodes[Array(path[...index])] {
                    found = (.lost, fix)
                    break
                }
            }
        }
        if found?.touch == .lost { losesFormula = true }
        if type == "dataTable", let found { problem = (found.fix, address) }
        guard type == "shared" else { return }
        switch found?.touch {
        case .lost, .written:
            if isMaster { lostMasters[group] = (found?.fix, address) }
        case .reworded:
            if !isMaster { problem = (found?.fix, address) }
        case nil:
            if !isMaster { read.insert(group) }
        }
    }
}
