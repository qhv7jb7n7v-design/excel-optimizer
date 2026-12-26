import XLCore
import XLPackage

/// What pass 1 learns from one worksheet, for A-05 and the three range operations (design 3.2, section 3.1).
///
/// It holds addresses and texts of the workbook: never print it, never put it into a report as it is.
struct SheetScan: Sendable {
    /// Why no operation may edit the sheet. What the scan read is still good for the other sheets: its formulas
    /// may look at them.
    enum Refusal: Sendable, Equatable {
        /// Not UTF-8 (`unsupportedEncoding`).
        case encoding
        /// The byte offsets of the tags could not be confirmed.
        case offsets
        /// The root is not `worksheet`.
        case notWorksheet
    }

    /// Why RANGE-001 and RANGE-002 leave the sheet alone (`RANGE-001.unreadableSheet`). RANGE-003 does not need cells.
    enum CellProblem: Sendable, Equatable {
        /// A row number that is not a number, is off the sheet, or does not grow.
        case rowOrder
        /// A cell that repeats or steps back within its row.
        case cellOrder
        /// An address that cannot be read, belongs to another row, or cannot be worked out.
        case cellAddress
        /// `sheetData`, `cols` or `sheetFormatPr` in an unexpected place, or something other than rows in `sheetData`.
        case unexpectedMarkup
        /// Column elements that cannot be read or overlap.
        case columns
        /// A merge, a hyperlink, an array formula or a data table whose range cannot be read.
        case protectedArea
    }

    var refusal: Refusal?
    /// The first one found. With a problem `boundary`, `tail` and the counts say nothing.
    var cellProblem: CellProblem?

    /// The last row and column with content (RANGE-001, 2.1).
    var boundary = DataBoundary(maxRow: 0, maxColumn: 0)
    var tail = SheetTail()
    var rowCount: Int64 = 0
    var cellCount: Int64 = 0
    var contentCount: Int64 = 0

    /// `dimension/@ref` as written.
    var dimension: String?
    /// `sheetFormatPr/@defaultColWidth` as written.
    var defaultColumnWidth: String?
    /// `zeroHeight`, `thickTop`, `thickBottom` or `customHeight` is set: a missing row would not look like an empty
    /// one (RANGE-001, 2.6).
    var keepsBareRows = false
    /// Sorted, disjoint.
    var columns: [SheetColumn] = []

    /// Merges, hyperlinks, and the ranges of array formulas and data tables. Tables, comments and pivots are in other parts (pass 0).
    var protected: [KeepArea] = []
    /// Data validation, main and x14: input fields for RANGE-002.
    var input: [CellArea] = []
    /// Some validation has a range that cannot be read: RANGE-002 cannot know what to keep.
    var inputIsUnreadable = false

    /// Formulas of cells that may read a format, in document order. Calls are not judged here (RANGE-001, 2.8).
    var formatFormulas: [FormatFormula] = []
    /// The same for conditional formatting and data validation, main and x14: distinct texts, sorted.
    var formatFormulasOutsideCells: [String] = []

    var formats = SheetFormats()

    /// The `cellXfs` numbers that cells, rows and columns are written with. Partial when `isOverLimit`.
    var usedStyles = StyleNumberSet()

    /// What the bytes of the sheet may say about named styles (design 5.2, 4.1). nil: the workbook has nothing to
    /// look for, or the sheet was not read to its end.
    var styleMentions: StyleMentionHits?

    /// The `dxfId` of rules and filters of the main namespace (design 5.2, 6.1). Partial when `isOverLimit`.
    var dxfUses = DxfUses()
    /// How often `dxfid` stands in the bytes: more than `dxfUses` holds, and the sheet has other references or the
    /// word in a text. nil: the sheet was not read to its end.
    var dxfWords: Int?

    /// The names and the links the sheet mentions (design 4.2, 4.2). nil: the workbook has neither, or the sheet was
    /// not read to its end (`notWorksheet`, `isOverLimit`): what it mentions is not known then.
    var words: WordUse?

    /// What its formulas say (A-08). nil: they were not judged, or the sheet was not read to its end.
    var formulas: SheetFormulaFacts?

    /// What may keep Excel from opening the workbook (A-09). nil: it was not looked for, or the sheet was not read to
    /// its end.
    var opening: OpeningFacts?

    /// Relationships the sheet names, without those of hyperlinks.
    var relationships: Set<String> = []

    /// What the lists above hold; over a limit when `isOverLimit`.
    var cost = MemoCost.zero
    /// The sheet holds more than the limits of a workbook: the lists are empty, the rest was not read.
    var isOverLimit = false

    /// Whether the cells and rows of the sheet can be decided on.
    var hasReadableCells: Bool { refusal == nil && cellProblem == nil && !isOverLimit }
}

/// A set of `cellXfs` numbers. Excel holds fewer than `limit` of them; a larger one names no format.
struct StyleNumberSet: Sendable, Equatable {
    static let limit = 1 << 16
    static let wordCount = limit >> 6

    var words: [UInt64] = []

    func contains(_ number: Int) -> Bool {
        number >= 0 && number >> 6 < words.count && words[number >> 6] & (1 << UInt64(number & 63)) != 0
    }

    mutating func formUnion(_ other: StyleNumberSet) {
        if words.count < other.words.count { words += repeatElement(0, count: other.words.count - words.count) }
        for (index, word) in other.words.enumerated() { words[index] |= word }
    }
}

/// Past the data: rows below the last row with content, and cells to the right of the last column with content.
struct SheetTail: Sendable, Equatable {
    /// Empty cells with no attributes but `r`, `s`, `t` and no children (RANGE-001, 2.2, items 1 and 2).
    var cells: Int64 = 0
    /// The uncompressed bytes of their elements; nil if the byte offsets are not known.
    var bytes: Int64? = 0
    /// Rows below the data whose style is in force (`customFormat`).
    var styledRows: Int64 = 0
}

/// One `col` element.
struct SheetColumn: Sendable, Equatable {
    let first, last: Int
    /// nil: no `style` attribute.
    let style: Int?
    /// As written.
    let width: String?
    /// Attributes besides `min`, `max`, `style` and `width`.
    let hasOtherAttributes: Bool
}

/// A formula of a cell with `CELL` or `GET.` in it.
struct FormatFormula: Sendable, Equatable {
    /// `f/@t`.
    enum Kind: Sendable, Equatable { case normal, shared, array, dataTable, unknown }

    /// nil if the address of the cell is not known.
    let cell: XMLCellAddress?
    let kind: Kind
    /// `f/@ref` as written.
    let reference: String?
    let text: String
    /// The rectangle around the cells that use this shared formula by its `si`, wherever they stand.
    var users: CellArea?
    /// Not every user of a shared formula could be found, or its `si` is declared twice.
    var usersAreUnclear = false
}

/// Conditional formatting of one sheet, for RANGE-003.
struct SheetFormats: Sendable, Equatable {
    enum Problem: Sendable, Equatable {
        /// `conditionalFormatting` or `cfRule` in an unexpected place (RANGE-003, 2.6).
        case unexpectedMarkup
        /// A range or a priority that cannot be read.
        case unreadable
    }

    /// The first one found: the sheet is not edited, the rules are there to be counted.
    var problem: Problem?
    /// The children of `worksheet`; the index is `FormatBlockEdit.block`.
    var blocks: [ConditionalBlock] = []
    /// The rules in `extLst`.
    var extended: [ExtendedRule] = []

    var ruleCount: Int { blocks.reduce(0) { $0 + $1.rules.count } }
}

struct ConditionalBlock: Sendable, Equatable {
    /// `sqref`, in the order it is written.
    var areas: [CellArea]
    let isPivot: Bool
    /// `extLst`, or an attribute or a child nobody knows.
    var hasExtension: Bool
    /// The index is the one of `FormatGroup.rules`.
    var rules: [ConditionalRule] = []

    /// The cell the relative references of the formulas are written for: the corner of the box around all ranges
    /// (RANGE-003, 2.2).
    var base: XMLCellAddress? {
        guard let row = areas.map(\.firstRow).min(), let column = areas.map(\.firstColumn).min() else { return nil }
        return XMLCellAddress(row: row, column: column)
    }
}

struct ConditionalRule: Sendable, Equatable {
    struct Attribute: Sendable, Hashable {
        let name: String
        let value: String
    }

    /// Empty if the attribute is missing.
    let type: String
    /// 0 when it cannot be read; `SheetFormats.problem` is set then.
    let priority: Int
    /// All but `type` and `priority`, as written, in an order that does not depend on the file.
    let attributes: [Attribute]
    var formulas: [String] = []
    /// `colorScale`, `dataBar`, `iconSet`: equal texts are equal elements.
    var children = ""
    /// `extLst`, or an attribute or a child nobody knows: such a rule is never compared.
    var hasExtension: Bool
    /// `x14:id`: the rules of `SheetFormats.extended` that belong to this one.
    var extensionIDs: [String] = []
}

/// `x14:cfRule`: it only stands in the way of other rules.
struct ExtendedRule: Sendable, Equatable {
    let id: String?
    let priority: Int?
    /// nil: the range cannot be read, the rule may apply to any cell.
    var areas: [CellArea]?
}

/// `ST_Sqref` (ECMA-376 Part 1, §18.18.76): ranges as `KeepAreas.area` reads them, with white space between.
enum SheetRangeText {
    /// nil if any range cannot be read, and for an empty list.
    static func areas(_ text: String) -> [CellArea]? {
        var result: [CellArea] = []
        for piece in text.split(whereSeparator: \.isWhitespace) {
            guard let area = KeepAreas.area(String(piece)) else { return nil }
            result.append(area)
        }
        return result.isEmpty ? nil : result
    }
}
