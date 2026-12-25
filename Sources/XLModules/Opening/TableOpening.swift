// The rules of card A-09 for the tables of a sheet: 18, 19, and what rules 20, K2 and K9 need before the cells are read.

import XLCore
import XLPackage

/// All tables of one sheet. It holds names of columns: never print it.
struct TableOpening: Sendable {
    var facts = OpeningFacts()
    /// The cells of totals rows whose column has no `totalsRowFunction`, by row.
    var totals: [Int: ColumnSet] = [:]
    var failures: [PartFailure] = []
    /// With what leads to each from the sheet; of one table read by itself, nothing.
    var tables: [HeadingCheck.Table] = []

    /// Each table is read once, however many sheets lead to it. Throws `PartReadError.io` and `CancellationError` only.
    static func load(
        for sheet: PartName, of package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> TableOpening {
        var found = TableOpening()
        let links = context.graph.relationships(from: sheet).filter { $0.kind.rawValue == "table" }
        for part in context.graph.parts(of: sheet, "table") {
            try Task.checkCancellation()
            let limits = context.limits
            let table = try await context.memo.value(for: MemoKey<TableOpening>("OPENING.table", part: part)) {
                do {
                    let pass = TablePass()
                    _ = try readXML(
                        package.stream(part), vocabulary: TablePass.vocabulary, limits: limits, handler: pass)
                    return pass.finish()
                } catch let error as PartReadError {
                    if case .io = error { throw error }
                    return TableOpening(failures: [PartFailure(part: part, error: error)])
                }
            }
            found.facts.merge(table.facts)
            for (row, columns) in table.totals { found.totals[row, default: ColumnSet()].formUnion(columns) }
            found.failures += table.failures
            let ids = links.filter { $0.target == .part(part) }.map(\.id)
            found.tables += table.tables.map { HeadingCheck.Table(ids: Set(ids), headings: $0.headings) }
        }
        return found
    }
}

/// Columns of a sheet as bits: many tables of one row are put together at no cost.
struct ColumnSet: Sendable, Equatable {
    private var words: [UInt64] = []

    var isEmpty: Bool { words.isEmpty }

    func contains(_ column: Int) -> Bool {
        column >= 0 && column >> 6 < words.count && words[column >> 6] >> UInt64(column & 63) & 1 != 0
    }

    /// A column past the last one of a sheet is left out.
    mutating func insert(_ column: Int) {
        guard 1...XMLCellAddress.maxColumn ~= column else { return }
        while words.count <= column >> 6 { words.append(0) }
        words[column >> 6] |= 1 << UInt64(column & 63)
    }

    mutating func formUnion(_ other: ColumnSet) {
        if words.isEmpty { words = other.words }
        while words.count < other.words.count { words.append(0) }
        for index in other.words.indices { words[index] |= other.words[index] }
    }
}

/// A part that could not be read to its end.
struct PartFailure: Sendable {
    let part: PartName
    let error: PartReadError

    /// The part itself is broken. A limit of ours, a part that is not there and one with a DTD are something else.
    var isDamage: Bool {
        switch error {
        case .crcMismatch, .sizeMismatch, .inflate, .xml: true
        case .missing, .limitExceeded, .dtdForbidden, .io: false
        }
    }
}

extension SheetOpeningSetup {
    static func load(
        for sheet: PartName, of package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> SheetOpeningSetup {
        let styles = try await StyleOpening.load(from: package, context: context)
        let tables = try await TableOpening.load(for: sheet, of: package, context: context)
        let strings = try await StringOpening.load(from: package, context: context)
        let chain = try await CalcChainOpening.load(from: package, context: context)
        return SheetOpeningSetup(
            formatCount: styles.formatCount, totals: tables.totals, tables: tables.tables,
            strings: strings.failure == nil ? strings : nil, cellFormatCount: styles.cellFormatCount,
            chain: chain.cells(of: sheet))
    }
}

private final class TablePass: XMLEventHandler {
    private static let table = XMLName(.spreadsheetML, "table")
    private static let column = XMLName(.spreadsheetML, "tableColumn")
    private static let filters = XMLName(.spreadsheetML, "filters")
    private static let filter = XMLName(.spreadsheetML, "filter")
    private static let dateGroup = XMLName(.spreadsheetML, "dateGroupItem")
    private static let ref = XMLName(nil, "ref")
    private static let totalsRowCount = XMLName(nil, "totalsRowCount")
    private static let totalsRowFunction = XMLName(nil, "totalsRowFunction")
    private static let value = XMLName(nil, "val")
    private static let name = XMLName(nil, "name")
    private static let shownName = XMLName(nil, "displayName")
    private static let headerRowCount = XMLName(nil, "headerRowCount")
    static let vocabulary = XMLVocabulary([
        table, column, filters, filter, dateGroup, ref, totalsRowCount, totalsRowFunction, value, name,
        shownName, headerRowCount,
    ])
    private static func id(_ name: XMLName) -> XMLNameID? { vocabulary.id(of: name) }

    private let table = id(table)
    private let column = id(column)
    private let filters = id(filters)
    private let filter = id(filter)
    private let dateGroup = id(dateGroup)
    private let ref = id(ref)
    private let totalsRowCount = id(totalsRowCount)
    private let totalsRowFunction = id(totalsRowFunction)
    private let value = id(value)
    private let name = id(name)
    private let shownName = id(shownName)
    private let headerRowCount = id(headerRowCount)

    private var facts = OpeningFacts()
    private var list = FilterListCheck()
    /// Of a table with a totals row.
    private var area: CellArea?
    /// Columns so far, and the numbers of those without a function.
    private var columns = 0
    private var undescribed = ColumnSet()
    private var headings = TableHeadings()
    private var lastColumn = 0

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        switch name {
        case table where element.depth == 0:
            if OpeningText.number(element.text(totalsRowCount)) ?? 0 > 0 {
                area = element.text(ref).flatMap(KeepAreas.area)
            }
            startHeadings(element)
        case column:
            let isDescribed = element.text(totalsRowFunction)?.isEmpty == false
            if let area, !isDescribed, area.firstColumn + columns <= area.lastColumn {
                undescribed.insert(area.firstColumn + columns)
            }
            if headings.row != nil, headings.firstColumn + columns <= lastColumn {
                headings.names.append(element.text(self.name).map(HeadingText.key))
            }
            columns += 1
        case filters: list.open(at: element.depth)
        case filter: list.value(element.text(value), at: element.depth)
        case dateGroup: list.date(at: element.depth)
        default: break
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        list.close(at: depth, into: &facts)
        return .proceed
    }

    private func startHeadings(_ table: borrowing XMLStartElement) {
        let place = table.text(ref).flatMap(KeepAreas.area)
        headings.place = place?.reference
        headings.isMisnamed = table.text(shownName).map(TableHeadings.isAddress) ?? false
        // anything but 0 and nothing is not read as a number of rows: then the headings are not judged
        guard let place, OpeningText.number(table.text(headerRowCount) ?? "1") == 1 else { return }
        headings.row = place.firstRow
        headings.firstColumn = place.firstColumn
        lastColumn = min(place.lastColumn, XMLCellAddress.maxColumn)
    }

    func finish() -> TableOpening {
        var found = TableOpening(facts: facts, tables: [HeadingCheck.Table(ids: [], headings: headings)])
        if let area, !undescribed.isEmpty { found.totals[area.lastRow] = undescribed }
        return found
    }
}
