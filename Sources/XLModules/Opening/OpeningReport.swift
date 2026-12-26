import XLCore
import XLPackage

/// Why Excel may not open a workbook (card A-09, 2.1). The raw value is the code after `A-09.`; the order is that of
/// the card.
public enum OpeningRule: String, Codable, Sendable, CaseIterable {
    case missingRuleFormat, emptyName, numberFormat, notNumber, emptyAnchor, pivotTypes, emptyList, longSheetName
    case longFontName, fontSize, longHeader, longText, nameWithoutSheet, argumentCount, badAddress, frozenPane
    case validationTable, emptyFilterValue, filterOrder, totalsRow, pivotError, mergeOverlap, elementOrder, emptyRun
    case emptyRules, shapeGroup, validationLostSheet, nameSeparator, cellOrder, damagedPart
    // since 1.2: K1–K5, K8–K10 of the card, and functions without an argument they need
    case lostString, emptyHeading, otherHeading, sectionOrder, lostFormatPart, lostCellFormat, calcChain, tableName
    case sharedFormula, missingArgument
    case noSheets
    // the place of a pivot table, and the sheet its data come from
    case pivotHeader, longPivotSource
}

/// Report of A-09. The other causes are findings of A-01, A-02, A-08 and GSHEET-001: see the topic `opening` of
/// "Problems".
public struct OpeningReport: AnalyzerReport {
    /// One entry for a rule and a place: a sheet, another part, or the workbook.
    public struct Entry: Codable, Sendable, Equatable {
        public let rule: OpeningRule
        /// The sheet of a problem of a table; the part itself for the rest.
        public let part: PartName
        /// Places, not capped.
        public let count: Int
        /// Up to five addresses of cells or ranges; empty where a place has none.
        public let first: [String]
    }

    public static let schemaVersion = 1

    /// Sorted by rule, then by the order of the sheets.
    public internal(set) var entries: [Entry] = []
    /// A binary workbook, or a part that could not be read: there may be more.
    public internal(set) var isPartial = false
}

/// The places of one rule in one part: how many, and the first of them.
struct OpeningHits: Sendable, Equatable {
    static let kept = 5

    private(set) var count: Int
    private(set) var first: [String] = []

    init(count: Int = 0) { self.count = count }

    /// - Parameter place: an address in our own spelling; nil: the place has none.
    mutating func add(_ place: @autoclosure () -> String? = nil) {
        count += 1
        if first.count < Self.kept, let place = place() { first.append(place) }
    }

    static func + (left: OpeningHits, right: OpeningHits) -> OpeningHits {
        var sum = left
        sum.count += right.count
        sum.first = Array((left.first + right.first).prefix(kept))
        return sum
    }
}
