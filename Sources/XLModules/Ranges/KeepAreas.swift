// Pass 0 of A-05 (design 3.2, 3): what the parts related to a sheet protect — tables, pivot tables, comments
// (RANGE-001, 2.5). Merges, hyperlinks, data validation and conditional formatting are in the sheet itself and are
// read by the pass over it. A part that cannot be read protects the whole sheet.

import XLCore
import XLPackage

struct KeepAreas: Sendable, Equatable {
    /// Reasons `table`, `pivot` and `comment`; sorted.
    var areas: [KeepArea] = []
    /// `priority` of the rules the pivot tables of the sheet name (RANGE-003, 2.2).
    var pivotPriorities: Set<Int> = []
    /// Some pivot table could not be read: no rule of the sheet is known to be free of them.
    var pivotPrioritiesUnknown = false
    /// Formulas of table columns and totals that may read formatting (RANGE-001, 2.8, item 6).
    var tableFormulas: [String] = []
    /// Some table could not be read: its formulas are not known.
    var tableFormulasUnknown = false

    static let wholeSheet = CellArea(firstRow: 1, firstColumn: 1, lastRow: 1_048_576, lastColumn: 16_384)

    private enum Source: CaseIterable {
        case table, pivot, comment, threadedComment

        var relationship: String {
            switch self {
            case .table: "table"
            case .pivot: "pivotTable"
            case .comment: "comments"
            case .threadedComment: "ms:threadedComment"
            }
        }

        var root: String {
            switch self {
            case .table: "table"
            case .pivot: "pivotTableDefinition"
            case .comment: "comments"
            case .threadedComment: "ThreadedComments"
            }
        }

        static func named(by relationship: Relationship) -> Source? {
            allCases.first { $0.relationship == relationship.kind.rawValue }
        }

        var reason: KeptReason {
            switch self {
            case .table: .table
            case .pivot: .pivot
            case .comment, .threadedComment: .comment
            }
        }
    }

    static func memoKey(_ sheet: PartName) -> MemoKey<KeepAreas> {
        MemoKey<KeepAreas>("RANGE.keepAreas", part: sheet)
    }

    /// The areas of `sheet`, read once per `context`.
    static func load(
        sheet: PartName, from package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> KeepAreas {
        try await context.memo.value(
            for: memoKey(sheet),
            cost: { MemoCost(areas: $0.areas.count, formatFormulas: $0.tableFormulas.count) },
            compute: {
                let orphans = try await OrphanParts.load(from: package, context: context)
                return try read(sheet: sheet, orphans, from: package, context: context)
            })
    }

    private static func read(
        sheet: PartName, _ orphans: OrphanParts, from package: any ReadOnlyPackage, context: AnalysisContext
    ) throws -> KeepAreas {
        var found = KeepAreas()
        let relationshipsPart = sheet.relationshipsPart.asciiLowercased
        if context.graph.unreadableRelationshipParts.contains(where: {
            $0.part.asciiLowercased == relationshipsPart
        }) {
            // which parts the sheet has is not known
            found.protectAll()
        }
        // a table that lost its sheet may be of any
        for source in Source.allCases where orphans.contains(root: [source.root]) { found.protectAll(source) }
        var read: Set<PartName> = []
        for relationship in context.graph.relationships(from: sheet) {
            let named = Source.named(by: relationship)
            guard case .part(let part) = relationship.target else {
                if let named { found.protectAll(named) }
                continue
            }
            // the part says what it is; the type of the relationship may be wrong
            guard !read.contains(part) else { continue }
            let root: Source?
            do {
                root = try Self.source(of: part, package, context.limits)
            } catch PartReadError.limitExceeded(_) {
                read.insert(part)
                found.protectAll()
                continue
            }
            guard let source = root ?? named else { continue }
            read.insert(part)
            try Task.checkCancellation()
            try found.add(source, part: part, package: package, limits: context.limits)
        }
        found.areas = Set(found.areas).sorted()
        return found
    }

    /// The same answer for everyone who reads the pivot tables of a sheet. Throws `limitExceeded` if there is none.
    static func isPivotTable(
        _ relationship: Relationship, _ part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Bool {
        try source(of: part, package, limits) ?? Source.named(by: relationship) == .pivot
    }

    private static func source(
        of part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Source? {
        do {
            switch try PartRoot.read(part, package, limits: limits) {
            case .table: return .table
            case .pivotTable: return .pivot
            case .comments: return .comment
            case .threadedComments: return .threadedComment
            case .calcChain, .chartsheet, .dialogsheet, nil: return nil
            }
        } catch let error as PartReadError {
            if case .limitExceeded = error { throw error }
            return nil
        }
    }

    /// Something of the sheet is not known.
    private mutating func protectAll() {
        for source in [Source.table, .pivot, .comment] { protectAll(source) }
    }

    private mutating func protectAll(_ source: Source) {
        areas.append(KeepArea(area: Self.wholeSheet, reason: source.reason))
        if source == .pivot { pivotPrioritiesUnknown = true }
        if source == .table { tableFormulasUnknown = true }
    }

    private mutating func add(
        _ source: Source, part: PartName, package: any ReadOnlyPackage, limits: ReadLimits
    ) throws {
        let handler = SidePartHandler()
        do {
            _ = try readXML(
                package.stream(part), vocabulary: SidePartHandler.vocabulary, limits: limits, handler: handler)
        } catch is PartReadError {
            protectAll(source)
            return
        }
        let refs: [String]
        switch source {
        case .table: refs = handler.tables
        case .pivot: refs = handler.locations
        case .comment: refs = handler.comments
        case .threadedComment: refs = handler.threadedComments
        }
        let parsed = refs.compactMap(Self.area)
        // a table or a pivot table without its range, a range nobody can read
        let needsOne = source == .table || source == .pivot
        if handler.isIncomplete || parsed.count != refs.count || (needsOne && parsed.isEmpty) {
            protectAll(source)
            return
        }
        areas += parsed.map { KeepArea(area: $0, reason: source.reason) }
        if source == .pivot {
            areas += parsed.compactMap(handler.filterArea).map { KeepArea(area: $0, reason: .pivot) }
        }
        switch source {
        case .table:
            tableFormulas += handler.formulas
        case .pivot:
            pivotPriorities.formUnion(handler.priorities)
            if handler.hasUnreadablePriority { pivotPrioritiesUnknown = true }
        case .comment, .threadedComment:
            break
        }
    }

    // MARK: references

    /// `A1`, `A1:B3`, whole columns `A:C`, whole rows `3:5`, `$` allowed. nil: anything else or off the sheet.
    static func area(_ ref: String) -> CellArea? {
        let ends = ref.split(separator: ":", omittingEmptySubsequences: false)
        guard ends.count == 1 || ends.count == 2, let first = end(ends[0]), let last = end(ends[ends.count - 1]),
            (first.row == nil) == (last.row == nil), (first.column == nil) == (last.column == nil),
            ends.count == 2 || (first.row != nil && first.column != nil)
        else { return nil }
        let rows = [first.row ?? 1, last.row ?? wholeSheet.lastRow].sorted()
        let columns = [first.column ?? 1, last.column ?? wholeSheet.lastColumn].sorted()
        return CellArea(firstRow: rows[0], firstColumn: columns[0], lastRow: rows[1], lastColumn: columns[1])
    }

    private static func end(_ text: Substring) -> (row: Int?, column: Int?)? {
        var bytes = Array(text.utf8)[...]
        func dollar() {
            if bytes.first == UInt8(ascii: "$") { bytes.removeFirst() }
        }
        dollar()
        var column = 0
        var letters = 0
        while let byte = bytes.first, (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte & 0xDF) {
            column = column * 26 + Int((byte & 0xDF) - UInt8(ascii: "A")) + 1
            letters += 1
            guard letters <= 3 else { return nil }
            bytes.removeFirst()
        }
        if letters > 0 { dollar() }
        var row = 0
        var digits = 0
        while let byte = bytes.first, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) {
            row = row * 10 + Int(byte - UInt8(ascii: "0"))
            digits += 1
            guard digits <= 7 else { return nil }
            bytes.removeFirst()
        }
        guard bytes.isEmpty, letters > 0 || digits > 0, column <= wholeSheet.lastColumn,
            digits == 0 || (1...wholeSheet.lastRow).contains(row)
        else { return nil }
        return (digits > 0 ? row : nil, letters > 0 ? column : nil)
    }
}

/// The ranges of one related part. Every branch of `mc:AlternateContent` is read: one area too many keeps cells,
/// one too few would lose them.
private final class SidePartHandler: XMLEventHandler {
    private static let table = XMLName(.spreadsheetML, "table")
    private static let location = XMLName(.spreadsheetML, "location")
    private static let comment = XMLName(.spreadsheetML, "comment")
    private static let threadedComment = XMLName(.threadedComments, "threadedComment")
    private static let conditionalFormat = XMLName(.spreadsheetML, "conditionalFormat")
    private static let conditionalFormat2009 = XMLName(.spreadsheetML2009, "conditionalFormat")
    private static let columnFormula = XMLName(.spreadsheetML, "calculatedColumnFormula")
    private static let totalsFormula = XMLName(.spreadsheetML, "totalsRowFormula")
    private static let pageField = XMLName(.spreadsheetML, "pageField")
    private static let ref = XMLName(nil, "ref")
    private static let pageRows = XMLName(nil, "rowPageCount")
    private static let pageColumns = XMLName(nil, "colPageCount")
    private static let priority = XMLName(nil, "priority")
    static let vocabulary = XMLVocabulary([
        table, location, comment, threadedComment, conditionalFormat, conditionalFormat2009, columnFormula,
        totalsFormula, pageField, ref, pageRows, pageColumns, priority,
    ])

    private(set) var tables: [String] = []
    private(set) var locations: [String] = []
    private(set) var comments: [String] = []
    private(set) var threadedComments: [String] = []
    private(set) var priorities: Set<Int> = []
    private(set) var hasUnreadablePriority = false
    private(set) var formulas: [String] = []
    /// A range is missing, or there are more than a part may hold.
    private(set) var isIncomplete = false
    private var held = Kept()
    /// Report filters: how many there are, and how `location` says they stand; nil: not said, or no number.
    private var filters = 0
    private var filterRows: Int?
    private var filterColumns: Int?
    private var saysFilters = false

    /// The report filters stand above the table and are not in `location/@ref` ([MS-OI29500], 18.10.1.49 b): a label
    /// and a value side by side, a free column between two pairs, a free row before the table (not checked in Excel).
    /// When the counts do not tell, everything above the table is taken. nil: there are no filters.
    func filterArea(above table: CellArea) -> CellArea? {
        guard filters > 0 || saysFilters, table.firstRow > 1 else { return nil }
        let whole = KeepAreas.wholeSheet
        guard let rows = filterRows, let columns = filterColumns, (1...whole.lastRow).contains(rows),
            (1...whole.lastColumn).contains(columns), rows * columns >= filters
        else {
            return CellArea(
                firstRow: 1, firstColumn: 1, lastRow: table.firstRow - 1, lastColumn: whole.lastColumn)
        }
        return CellArea(
            firstRow: max(table.firstRow - rows - 1, 1), firstColumn: table.firstColumn, lastRow: table.firstRow - 1,
            lastColumn: min(table.firstColumn + 3 * columns - 1, whole.lastColumn))
    }

    private func id(_ name: XMLName) -> XMLNameID? { Self.vocabulary.id(of: name) }

    private func take(_ element: borrowing XMLStartElement, into list: inout [String]) -> XMLDirective {
        guard let value = id(Self.ref).flatMap({ element.attribute($0) }) else {
            isIncomplete = true
            return .proceed
        }
        return hold(value) { list.append(value) }
    }

    private func hold(_ value: String, _ keep: () -> Void) -> XMLDirective {
        held.add(value)
        guard !held.exceeds(KeptLimits.cellRefs) else {
            isIncomplete = true
            return .stop
        }
        keep()
        return .proceed
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        if name == id(Self.table), element.depth == 0 { return take(element, into: &tables) }
        if name == id(Self.location) {
            let rows = id(Self.pageRows).flatMap { element.attribute($0) }
            let columns = id(Self.pageColumns).flatMap { element.attribute($0) }
            filterRows = rows.flatMap(XMLValues.uint32).map { Int($0) }
            filterColumns = columns.flatMap(XMLValues.uint32).map { Int($0) }
            // zero is the default of both
            saysFilters = (rows != nil && filterRows != 0) || (columns != nil && filterColumns != 0)
            return take(element, into: &locations)
        }
        if name == id(Self.pageField) { filters += 1 }
        if name == id(Self.comment) { return take(element, into: &comments) }
        if name == id(Self.threadedComment) { return take(element, into: &threadedComments) }
        if name == id(Self.conditionalFormat) || name == id(Self.conditionalFormat2009) {
            guard let value = id(Self.priority).flatMap({ element.attribute($0) }) else { return .proceed }
            guard let number = XMLValues.int(value) else {
                hasUnreadablePriority = true
                return .proceed
            }
            return hold(value) { priorities.insert(number) }
        }
        if name == id(Self.columnFormula) || name == id(Self.totalsFormula) { return .collectText }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        guard WorkbookNames.mayReadFormatting(value) else { return .proceed }
        return hold(value) { formulas.append(value) }
    }
}
