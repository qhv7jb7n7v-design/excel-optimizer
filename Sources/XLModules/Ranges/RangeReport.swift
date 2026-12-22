/// What A-05 found on the sheets: facts about their structure. How much an operation saves is not said here, that
/// takes the dry run.
public struct RangeReport: AnalyzerReport {
    public static let schemaVersion = 1
    /// The worksheets, in tab order.
    public let sheets: [RangeSheet]
    /// Why the formats past the data cannot be cleaned in this workbook; nil: nothing stands in the way, or there
    /// is nothing to clean.
    public let formatBlock: RangeFormatBlock?

    public init(sheets: [RangeSheet] = [], formatBlock: RangeFormatBlock? = nil) {
        self.sheets = sheets
        self.formatBlock = formatBlock
    }
}

/// Why one half of a sheet (its cells, or its rules of conditional formatting) was not checked.
public enum RangeCheck: String, Codable, Sendable, CaseIterable {
    case checked
    /// A binary sheet of .xlsb.
    case binaryPart
    /// The part, or the one needed to judge it, cannot be read.
    case unreadable
    /// Not UTF-8.
    case unsupportedEncoding
    /// Read, but the markup is not what the rules of the operations expect.
    case unexpectedMarkup
    /// The workbook holds more than the analysis keeps.
    case limitExceeded
}

/// Why `CELL` or XLM formulas keep the formats past the data (RANGE-001, 2.8).
public enum RangeFormatBlock: String, Codable, Sendable, CaseIterable {
    case xlm, unresolvedReference, unreadableFormula, outsideCells, unreadablePart
}

public struct RangeSheet: Codable, Sendable {
    public let part: PartName
    public let name: Observed<SensitiveText>
    /// The cells, rows and columns.
    public let cells: RangeCheck
    /// The last row and column with content, 0 = no content; nil when `cells` is not `checked`.
    public let lastRow, lastColumn: Int?
    public let tail: RangeTail?
    /// The rules of conditional formatting.
    public let formatting: RangeCheck
    public let rules: RangeRules?

    public init(
        part: PartName, name: Observed<SensitiveText>, cells: RangeCheck, lastRow: Int? = nil, lastColumn: Int? = nil,
        tail: RangeTail? = nil, formatting: RangeCheck, rules: RangeRules? = nil
    ) {
        self.part = part
        self.name = name
        self.cells = cells
        self.lastRow = lastRow
        self.lastColumn = lastColumn
        self.tail = tail
        self.formatting = formatting
        self.rules = rules
    }

    /// The last cell of the data in `A1` form; nil: no data, or the cells were not checked.
    public var dataEnd: String? {
        guard let lastRow, var column = lastColumn, lastRow > 0 else { return nil }
        var letters = ""
        while column > 0 {
            letters = String(UnicodeScalar(UInt8(ascii: "A") + UInt8((column - 1) % 26))) + letters
            column = (column - 1) / 26
        }
        return letters + String(lastRow)
    }
}

/// Past the data. Whether any of it can go is decided by the operations.
public struct RangeTail: Codable, Sendable, Equatable {
    /// Empty cells past the last row or column with content.
    public let emptyCells: Int64
    /// The uncompressed bytes of their elements.
    public let emptyCellBytes: Int64
    /// Rows below the data that carry a format of their own.
    public let formattedRows: Int64
    /// `col` elements right of the data that carry a style.
    public let formattedColumns: Int

    public init(emptyCells: Int64, emptyCellBytes: Int64, formattedRows: Int64, formattedColumns: Int) {
        self.emptyCells = emptyCells
        self.emptyCellBytes = emptyCellBytes
        self.formattedRows = formattedRows
        self.formattedColumns = formattedColumns
    }
}

public struct RangeRules: Codable, Sendable, Equatable {
    public let total: Int
    /// Rules that repeat an earlier rule of the sheet; nil: the formats could not be compared. Not all of them can
    /// be merged: the order of the rules may forbid it.
    public let repeated: Int?
    /// Rules with `#REF!` in a formula.
    public let brokenReferences: Int

    public init(total: Int, repeated: Int?, brokenReferences: Int) {
        self.total = total
        self.repeated = repeated
        self.brokenReferences = brokenReferences
    }
}
