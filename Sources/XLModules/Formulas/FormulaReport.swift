// The report of A-08 (the model of its card): counts and the first addresses. The text of a formula may hold data of the
// user, so none is here.

import XLCore

public enum FormulaKind: String, Codable, Sendable, CaseIterable {
    /// `#REF!` in the formula, or a data table whose input cell was deleted.
    case brokenRef
    /// A name with `#REF!`, directly or through other names.
    case brokenName
    /// `[N]` without a link of that number, or a link without its part: Excel does not open the workbook when it stands
    /// in a cell or a name; a chart shows its saved values.
    case lostLink
    /// `Table1[#REF!]`: Excel does not open a workbook with it, and does not write it itself.
    case lostColumn
    /// A formula on another workbook, and the same through a name.
    case link, linkName
    /// Another workbook by its path, not by its number.
    case linkByPath
    /// An error without a formula.
    case errorConstant
    /// Longer or deeper than Excel allows: not judged.
    case unchecked
}

/// Formulas outside the cells.
public enum FormulaPlace: String, Codable, Sendable, CaseIterable {
    case rule, validation, chart, sparkline, table, shape, control, pivot
    /// The body of a defined name. Only what keeps the workbook from opening: A-02 tells of the other broken names.
    case name
}

/// The value of a cell of type `e`, as the file writes it.
public enum CellError: String, Codable, Sendable, CaseIterable {
    case ref = "#REF!"
    case name = "#NAME?"
    case notAvailable = "#N/A"
    case value = "#VALUE!"
    /// `#VALUE!` in a cell with value metadata: Excel writes its newer errors so (card A-08, 2.5).
    case valueOrNewer = "#VALUE! or newer"
    case division = "#DIV/0!"
    case number = "#NUM!"
    case null = "#NULL!"
    case gettingData = "#GETTING_DATA"
    case spill = "#SPILL!"
    case calculation = "#CALC!"
    case field = "#FIELD!"
    case blocked = "#BLOCKED!"
    case connection = "#CONNECT!"
    case unknown = "#UNKNOWN!"
    case busy = "#BUSY!"
    /// Something else: the text itself is not repeated.
    case other

    init(_ text: String, hasMetadata: Bool = false) {
        let known = Self(rawValue: String(text.drop(while: \.isWhitespace).prefix { !$0.isWhitespace })) ?? .other
        self = known == .value && hasMetadata ? .valueOrNewer : known
    }

    /// Errors Excel knows and that nobody has seen saved in a cell.
    private static let others: Set<String> = ["#EXTERNAL!", "#PYTHON!"]

    /// The one list of errors, for the rule about pivot caches too (A-09, rule 21): a new one of Excel goes here.
    static func isUnknown(_ text: String) -> Bool {
        if others.contains(text) { return false }
        guard let error = Self(rawValue: text) else { return true }
        return error == .other || error == .valueOrNewer
    }

    /// Not the way anybody returns "no data": something the formula needs is gone.
    public var isLoss: Bool { self == .ref || self == .name }
}

public struct FormulaCells: Codable, Sendable, Equatable {
    public let kind: FormulaKind
    public let count: Int
    /// The first five, in the order of the file.
    public let first: [String]
}

public struct SavedErrorCells: Codable, Sendable, Equatable {
    public let error: CellError
    /// Cells whose own formula is broken, and the others.
    public let own, computed: Int
    /// The first five of both.
    public let first: [String]
}

public struct SheetFormulas: Codable, Sendable {
    public let part: PartName
    public let name: Observed<SensitiveText>
    public let formulas: Int
    public let withoutValue: Int
    /// In the order of `FormulaKind`, those that occur only.
    public let kinds: [FormulaCells]
    /// In the order of `CellError`, those that occur only.
    public let saved: [SavedErrorCells]
}

public struct PlaceFormulas: Codable, Sendable, Equatable {
    public let place: FormulaPlace
    /// The sheet it belongs to; nil: it belongs to the workbook or to several sheets.
    public let sheet: PartName?
    public let kind: FormulaKind
    public let count: Int
}

public struct LinkFormulas: Codable, Sendable, Equatable {
    /// `N` of `[N]`; the address of the link is in the report of A-07.
    public let number: UInt32
    public let cells: Int
}

/// Why nothing was checked.
public enum FormulaUnavailable: String, Codable, Sendable {
    case binaryWorkbook, limitExceeded
}

public struct FormulaReport: AnalyzerReport {
    public static let schemaVersion = 1

    public var formulas = 0
    /// Formulas without a saved value: whether they give an error is not known.
    public var withoutValue = 0
    /// In tab order, those with something to say only.
    public var sheets: [SheetFormulas] = []
    /// By sheet, then in the order of `FormulaPlace` and `FormulaKind`.
    public var places: [PlaceFormulas] = []
    /// By number.
    public var links: [LinkFormulas] = []
    /// Parts that could not be read.
    public var unreadable: [PartName] = []
    public var unavailable: FormulaUnavailable?

    public init() {}

    /// Cells of one kind on all sheets, and the number of these sheets.
    public func total(_ kind: FormulaKind) -> (cells: Int, sheets: Int) {
        let counts = sheets.compactMap { sheet in sheet.kinds.first { $0.kind == kind }?.count }
        return (counts.reduce(0, +), counts.count)
    }
}
