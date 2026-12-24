// The report of GSHEET-001 (the model of its card): counts, the first addresses, names of functions. No text of a
// formula: an address of somebody's spreadsheet may stand in it.

import XLCore

public enum GoogleKind: String, Codable, Sendable, CaseIterable {
    /// `SORT` or `FILTER` without `_xlfn._xlws.`, a parameter called `r`, `c` or `r1c1`, a parameter without `_xlpm.`,
    /// something else than constants in `{…}`: Excel does not open the workbook.
    case xlwsNoPrefix, parameterName, parameterNoPrefix, rangeInBraces
    /// A newer function of Excel without `_xlfn.`: `#NAME?`.
    case noPrefix
    /// A formula of Google with its saved value, and the other cells of its result.
    case frozen, frozenRest
    /// A code of `TEXT` that a Russian Excel shows as it is, fails on, or silently reads in another way.
    case textLetters, textError, textSilent
    /// A function of Google itself.
    case googleOnly
    /// A function Excel did not know when it saved the workbook.
    case unknownSaved

    /// The functions are the reason and are told.
    var namesFunctions: Bool {
        switch self {
        case .rangeInBraces, .frozenRest, .textLetters, .textError, .textSilent: false
        default: true
        }
    }
}

public enum GoogleOrigin: String, Codable, Sendable {
    /// As Google wrote it.
    case export
    /// Frozen formulas are there, but another program has saved the workbook since.
    case trace
}

public struct GoogleCells: Codable, Sendable, Equatable {
    public let kind: GoogleKind
    public let count: Int
    /// The first five, in the order of the file.
    public let first: [String]
}

public struct GoogleFunction: Codable, Sendable, Equatable {
    /// A name of Excel or Google, or `other`.
    public let name: String
    public let cells: Int
}

public struct SheetGoogleForms: Codable, Sendable {
    public let part: PartName
    public let name: Observed<SensitiveText>
    /// In the order of `GoogleKind`, those that occur only.
    public let kinds: [GoogleCells]
    /// Errors that Google saved as texts.
    public let frozenErrors: Int
}

public struct PlaceGoogleForms: Codable, Sendable, Equatable {
    public let place: FormulaPlace
    /// nil: it belongs to the workbook or to several sheets.
    public let sheet: PartName?
    public let kind: GoogleKind
    public let count: Int
}

public struct GoogleSheetsReport: AnalyzerReport {
    public static let schemaVersion = 1

    /// nil: nothing says that the workbook comes from Google Sheets.
    public var origin: GoogleOrigin?
    /// In tab order, those with something to say only.
    public var sheets: [SheetGoogleForms] = []
    public var places: [PlaceGoogleForms] = []
    /// Functions of the frozen formulas, the most frequent first.
    public var frozenFunctions: [GoogleFunction] = []
    /// Functions that give `#NAME?` or keep the workbook from opening.
    public var unknownFunctions: [GoogleFunction] = []
    public var unavailable: FormulaUnavailable?

    public init() {}

    public func total(_ kind: GoogleKind) -> (cells: Int, sheets: Int) {
        let counts = sheets.compactMap { sheet in sheet.kinds.first { $0.kind == kind }?.count }
        return (counts.reduce(0, +), counts.count)
    }

    public var frozenErrors: Int { sheets.reduce(0) { $0 + $1.frozenErrors } }
}
