// The sheet edit of ADR-0012 §1: a rule and the counts it must give, never byte offsets or a list of cells.
// `SheetCutter` applies it at dry-run, at write time and in L1. It holds addresses of the workbook, so it
// never goes into a report or a JSON export.

/// The last row and column with content (RANGE-001 §2.1); 0 = no content.
public struct DataBoundary: Codable, Sendable, Hashable {
    public let maxRow: Int
    public let maxColumn: Int

    public init(maxRow: Int, maxColumn: Int) {
        self.maxRow = maxRow
        self.maxColumn = maxColumn
    }
}

/// Why an empty cell past the data stays (RANGE-001).
public enum KeptReason: String, Codable, Sendable, Hashable, CaseIterable {
    case fill, border, alignment, protection, unknownStyle  // visible key differs from the fallback
    case merge, hyperlink, comment, table, pivot  // protected areas
    case formatReference  // CELL() reads its format (§2.8)
    case formulaRange  // an array formula or a data table writes its results there
    case otherMarkup
    case rowHeight  // its font may hold up the row (§2.3a)
}

/// What the font of a `cellXfs` entry does to the height of a row (RANGE-001 §2.3a): Excel measures the rows by the
/// fonts of their cells, the empty ones too, when it opens a book.
public struct StyleFont: Codable, Sendable, Hashable {
    /// Equal numbers: the same name and everything else that may change the line but the size.
    public let face: UInt32
    /// In hundredths of a point.
    public let size: UInt32
    /// 0: a cell of this style makes the row as high as the font asks. Else the number of an alignment that may leave
    /// the row lower, because its text is turned, or wrapped, or nobody has measured it. Such a cell holds up the row
    /// for nothing but empty cells just like it, and if it is empty itself. A turned style has a face of its own.
    public let manner: UInt32
    /// The face of the base font, but smaller: it raises no row either, yet a row where every place has such a font is
    /// lower than one of the base font.
    public let isLower: Bool

    public init(face: UInt32, size: UInt32, manner: UInt32 = 0, isLower: Bool = false) {
        self.face = face
        self.size = size
        self.manner = manner
        self.isLower = isLower
    }

    /// The base font: of the Normal style and of `cellXfs[0]`, which are the same as a rule.
    public static let quiet = StyleFont(face: 0, size: 0)
    /// The base face in a size below the base font. Also in the size of the smaller one where the Normal style and
    /// `cellXfs[0]` differ in size: then no font is the base font for sure.
    public static func lower(_ size: UInt32) -> StyleFont { StyleFont(face: 0, size: size, isLower: true) }

    /// It raises no row above the base font.
    var raisesNothing: Bool { self == .quiet || isLower }
    /// Equal to nothing, itself included.
    public static let unknown = StyleFont(face: .max, size: .max)
}

/// A rectangle of cells, 1-based, both corners included. Ordered by first row, then first column, then the end.
public struct CellArea: Codable, Sendable, Hashable, Comparable {
    public let firstRow, firstColumn, lastRow, lastColumn: Int

    public init(firstRow: Int, firstColumn: Int, lastRow: Int, lastColumn: Int) {
        self.firstRow = firstRow
        self.firstColumn = firstColumn
        self.lastRow = lastRow
        self.lastColumn = lastColumn
    }

    public static func < (lhs: CellArea, rhs: CellArea) -> Bool {
        (lhs.firstRow, lhs.firstColumn, lhs.lastRow, lhs.lastColumn)
            < (rhs.firstRow, rhs.firstColumn, rhs.lastRow, rhs.lastColumn)
    }
}

public struct KeepArea: Codable, Sendable, Hashable, Comparable {
    public let area: CellArea
    public let reason: KeptReason

    public init(area: CellArea, reason: KeptReason) {
        self.area = area
        self.reason = reason
    }

    public static func < (lhs: KeepArea, rhs: KeepArea) -> Bool {
        if lhs.area != rhs.area { return lhs.area < rhs.area }
        return lhs.reason.rawValue < rhs.reason.rawValue
    }
}

/// What both range operations rely on. Two opportunities on one sheet must carry equal bases.
public struct SheetBasis: Codable, Sendable, Hashable {
    public let boundary: DataBoundary
    /// `cellXfs` index → class of the visible key; `UInt32.max` = unknown.
    public let styleClasses: [UInt32]
    /// By `cellXfs` index; an index past the end is `.unknown`.
    public let fonts: [StyleFont]
    /// Merges, links, comments, tables, pivots, format references; sorted.
    public let keep: [KeepArea]
    /// The merges of more than one row, those inside the data too: Excel measures no row by their cells (§2.3a);
    /// sorted.
    public let merged: [CellArea]

    public init(
        boundary: DataBoundary, styleClasses: [UInt32], fonts: [StyleFont], keep: [KeepArea], merged: [CellArea] = []
    ) {
        self.boundary = boundary
        self.styleClasses = styleClasses
        self.fonts = fonts
        self.keep = keep.sorted()
        self.merged = merged.sorted()
    }
}

public struct CellTrimCounts: Codable, Sendable, Hashable {
    public let cells, rows: Int64

    public init(cells: Int64, rows: Int64) {
        self.cells = cells
        self.rows = rows
    }
}

/// RANGE-001 on one sheet.
public struct CellTrim: Codable, Sendable, Hashable {
    public let expected: CellTrimCounts
    /// `RANGE-001.noData`: the sheet has no data and the user has agreed to clear it. True exactly when the boundary
    /// is empty; `SheetCutter` and L2 refuse a plan where the two disagree, so no blank form is cleared by RANGE-001.
    public let clearsSheetWithoutData: Bool

    public init(expected: CellTrimCounts, clearsSheetWithoutData: Bool = false) {
        self.expected = expected
        self.clearsSheetWithoutData = clearsSheetWithoutData
    }
}

public struct LineStyleCounts: Codable, Sendable, Hashable {
    public let rows, columns, removedColumns: Int64
    /// Rows gone when RANGE-001 is not selected.
    public let removedRowsAlone: Int64
    /// All rows gone when both are selected.
    public let removedRowsWithCells: Int64

    public init(
        rows: Int64, columns: Int64, removedColumns: Int64, removedRowsAlone: Int64, removedRowsWithCells: Int64
    ) {
        self.rows = rows
        self.columns = columns
        self.removedColumns = removedColumns
        self.removedRowsAlone = removedRowsAlone
        self.removedRowsWithCells = removedRowsWithCells
    }
}

/// RANGE-002 on one sheet.
public struct LineStyleTrim: Codable, Sendable, Hashable {
    /// Data validation: keeps a line style, not a cell. Sorted.
    public let input: [CellArea]
    public let expected: LineStyleCounts

    public init(input: [CellArea], expected: LineStyleCounts) {
        self.input = input.sorted()
        self.expected = expected
    }
}

public struct FormatGroup: Codable, Sendable, Hashable {
    public let sqref: String
    public let rules: [Int]

    public init(sqref: String, rules: [Int]) {
        self.sqref = sqref
        self.rules = rules
    }
}

/// RANGE-003 on one `conditionalFormatting` element.
public struct FormatBlockEdit: Codable, Sendable, Hashable {
    /// Ordinal of the `conditionalFormatting` child of the worksheet.
    public let block: Int
    /// `cfRule` count in the source block, checked.
    public let rules: Int
    /// Empty = the block goes; one = `sqref` replaced; more = split.
    public let groups: [FormatGroup]

    public init(block: Int, rules: Int, groups: [FormatGroup]) {
        self.block = block
        self.rules = rules
        self.groups = groups
    }
}

public struct SheetEdit: Codable, Sendable, Hashable {
    /// Cuts by selector on the same sheet (META-001 `pageSetup`): filled by the Planner only.
    public let elements: [XMLEdit]
    /// Required by `cells` and `lines`.
    public let basis: SheetBasis?
    /// RANGE-001.
    public let cells: CellTrim?
    /// RANGE-002.
    public let lines: LineStyleTrim?
    /// RANGE-003, sorted by `block`.
    public let formats: [FormatBlockEdit]
    /// The new numbers of the external links (ADR-0013): filled by the Planner only.
    public let numbers: LinkNumbers?

    public init(
        elements: [XMLEdit] = [], basis: SheetBasis? = nil, cells: CellTrim? = nil, lines: LineStyleTrim? = nil,
        formats: [FormatBlockEdit] = [], numbers: LinkNumbers? = nil
    ) {
        self.elements = elements
        self.basis = basis
        self.cells = cells
        self.lines = lines
        self.formats = formats.sorted { $0.block < $1.block }
        self.numbers = numbers
    }
}
