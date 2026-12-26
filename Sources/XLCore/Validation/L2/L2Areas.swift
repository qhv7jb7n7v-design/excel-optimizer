import XLPackage

// What L2 reads with its own code instead of taking it from a module: start tags, references, and the areas of a
// sheet where nothing may go. None of it is shared with XLModules: a mistake there must not be repeated here.

// MARK: - a start tag

/// One attribute of a start tag, as offsets in the bytes of the tag.
struct L2Attribute {
    /// The white space before the name to the closing quote: what goes when the attribute is cut.
    let range: Range<Int>
    /// With its prefix.
    let name: Range<Int>
    /// After the prefix and its colon; the same as `name` without one.
    let local: Range<Int>
    /// Between the quotes.
    let value: Range<Int>

    var hasPrefix: Bool { name.lowerBound != local.lowerBound }
}

enum L2Tag {
    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// The name of the tag at the start of `bytes` (`<x:row …`), prefix and all; empty for anything else.
    static func name(_ bytes: UnsafeBufferPointer<UInt8>) -> Range<Int> {
        guard bytes.first == UInt8(ascii: "<") else { return 0..<0 }
        var index = 1
        while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: "/"),
            bytes[index] != UInt8(ascii: ">")
        {
            index += 1
        }
        return 1..<index
    }

    static func local(_ name: Range<Int>, in bytes: UnsafeBufferPointer<UInt8>) -> Range<Int> {
        var index = name.lowerBound
        while index < name.upperBound {
            if bytes[index] == UInt8(ascii: ":") { return (index + 1)..<name.upperBound }
            index += 1
        }
        return name
    }

    /// The attributes of a whole start tag, in order. False: the bytes are not a start tag as this scanner knows
    /// it; libxml2 already took the tag, so that is a refusal and not an error of the file.
    static func scan(_ bytes: UnsafeBufferPointer<UInt8>, into attributes: inout [L2Attribute]) -> Bool {
        attributes.removeAll(keepingCapacity: true)
        let tag = name(bytes)
        guard !tag.isEmpty else { return false }
        var index = tag.upperBound
        while true {
            let start = index
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return false }
            if bytes[index] == UInt8(ascii: ">") { return index == bytes.count - 1 }
            if bytes[index] == UInt8(ascii: "/") {
                return index == bytes.count - 2 && bytes[index + 1] == UInt8(ascii: ">")
            }
            guard index > start else { return false }  // white space separates attributes
            let first = index
            while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: "=") { index += 1 }
            let name = first..<index
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { return false }
            index += 1
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return false }
            let quote = bytes[index]
            guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return false }
            index += 1
            let value = index
            while index < bytes.count, bytes[index] != quote { index += 1 }
            guard index < bytes.count else { return false }
            attributes.append(
                L2Attribute(range: start..<(index + 1), name: name, local: local(name, in: bytes), value: value..<index)
            )
            index += 1
        }
    }

    static func equals(_ range: Range<Int>, in bytes: UnsafeBufferPointer<UInt8>, _ text: StaticString) -> Bool {
        guard range.count == text.utf8CodeUnitCount else { return false }
        for offset in 0..<range.count where bytes[range.lowerBound + offset] != text.utf8Start[offset] { return false }
        return true
    }

    /// A non-negative whole number of at most ten digits; nil for anything else, a reference among them.
    static func integer(_ range: Range<Int>, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var range = range
        while let first = range.first, bytes[first] == 0x20 { range = (first + 1)..<range.upperBound }
        while let last = range.last, bytes[last] == 0x20 { range = range.lowerBound..<last }
        guard !range.isEmpty, range.count <= 10 else { return nil }
        var value = 0
        for index in range {
            let digit = bytes[index] &- UInt8(ascii: "0")
            guard digit <= 9 else { return nil }
            value = value * 10 + Int(digit)
        }
        return value
    }

    /// `xsd:boolean`; nil for anything else.
    static func boolean(_ range: Range<Int>, in bytes: UnsafeBufferPointer<UInt8>) -> Bool? {
        if equals(range, in: bytes, "1") || equals(range, in: bytes, "true") { return true }
        if equals(range, in: bytes, "0") || equals(range, in: bytes, "false") { return false }
        return nil
    }
}

// MARK: - references

enum L2Reference {
    static let lastRow = 1_048_576
    static let lastColumn = 16_384

    /// `A1`, `A1:B2`, `A:C`, `3:5`, with or without "$", several separated by white space. nil: some piece is
    /// anything else, or off the sheet, and nobody may guess which cells it means.
    static func areas(_ text: [UInt8]) -> [CellArea]? {
        var result: [CellArea] = []
        for piece in text.split(whereSeparator: { L2Tag.isSpace($0) }) {
            guard let area = area(piece) else { return nil }
            result.append(area)
        }
        return result
    }

    private struct Corner {
        var column: Int?
        var row: Int?
    }

    private static func area(_ piece: ArraySlice<UInt8>) -> CellArea? {
        let ends = piece.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        guard ends.count <= 2, let first = ends.first, let last = ends.last, let start = corner(first),
            let end = corner(last)
        else { return nil }
        // a whole column or row needs both ends (`A:A`): "A" or "5" alone is no reference
        switch (start.row, start.column, end.row, end.column) {
        case (let row?, let column?, let lastRow?, let lastColumn?):
            return CellArea(
                firstRow: min(row, lastRow), firstColumn: min(column, lastColumn), lastRow: max(row, lastRow),
                lastColumn: max(column, lastColumn))
        case (nil, let column?, nil, let last?) where ends.count == 2:
            return CellArea(
                firstRow: 1, firstColumn: min(column, last), lastRow: lastRow, lastColumn: max(column, last))
        case (let row?, nil, let last?, nil) where ends.count == 2:
            return CellArea(firstRow: min(row, last), firstColumn: 1, lastRow: max(row, last), lastColumn: lastColumn)
        default: return nil
        }
    }

    private static func corner(_ text: ArraySlice<UInt8>) -> Corner? {
        var bytes = text
        func dollar() {
            if bytes.first == UInt8(ascii: "$") { bytes = bytes.dropFirst() }
        }
        var corner = Corner()
        dollar()
        while let byte = bytes.first, case let letter = byte & 0xDF, letter >= 0x41, letter <= 0x5A {
            corner.column = (corner.column ?? 0) * 26 + Int(letter) - 0x40
            guard corner.column ?? 0 <= lastColumn else { return nil }
            bytes = bytes.dropFirst()
        }
        if corner.column != nil { dollar() }
        while let byte = bytes.first {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            corner.row = (corner.row ?? 0) * 10 + Int(byte) - 0x30
            guard corner.row ?? 0 <= lastRow else { return nil }
            bytes = bytes.dropFirst()
        }
        guard corner.row != 0, corner.row != nil || corner.column != nil else { return nil }
        return corner
    }
}

// MARK: - areas row by row

/// The columns that areas cover in one row, for rows asked in ascending order: for each column the last row it is
/// covered to. An area costs its width once, a row and a cell nothing, however the areas overlap.
struct L2AreaCursor {
    private let areas: [CellArea]  // sorted by first row
    private var next = 0
    private var row = 0
    /// By column; empty until the first area is reached.
    private var lastRows: [Int32] = []
    /// By 128 columns, for areas that hold all of them: many wide areas cost no more than their text.
    private var lastRowsOfBlocks: [Int32] = []
    private static let blockShift = 7
    private var lastRowOfAll = 0
    /// Columns and blocks written so far: what the areas cost.
    private(set) var steps = 0

    init(_ areas: [CellArea]) {
        self.areas = areas.sorted()
    }

    /// `row` must be larger than in the call before.
    mutating func move(to row: Int) {
        self.row = row
        while next < areas.count, areas[next].firstRow <= row {
            if areas[next].lastRow >= row { cover(areas[next]) }
            next += 1
        }
    }

    private mutating func cover(_ area: CellArea) {
        let first = max(area.firstColumn, 1)
        let last = min(area.lastColumn, L2Reference.lastColumn)
        guard first <= last else { return }
        if lastRows.isEmpty {
            lastRows = [Int32](repeating: 0, count: L2Reference.lastColumn + 1)
            lastRowsOfBlocks = [Int32](repeating: 0, count: L2Reference.lastColumn >> Self.blockShift + 1)
        }
        let end = Int32(clamping: area.lastRow)
        // the blocks from the first that begins inside the area to the last that ends inside it
        let firstBlock = (first + (1 << Self.blockShift) - 1) >> Self.blockShift
        let endBlock = (last + 1) >> Self.blockShift
        if firstBlock < endBlock {
            write(end, first..<firstBlock << Self.blockShift)
            for block in firstBlock..<endBlock { lastRowsOfBlocks[block] = max(lastRowsOfBlocks[block], end) }
            write(end, endBlock << Self.blockShift..<last + 1)
            steps += endBlock - firstBlock
        } else {
            write(end, first..<last + 1)
        }
        lastRowOfAll = max(lastRowOfAll, Int(end))
    }

    private mutating func write(_ end: Int32, _ columns: Range<Int>) {
        for column in columns { lastRows[column] = max(lastRows[column], end) }
        steps += columns.count
    }

    /// Nothing is covered in the row.
    var isEmpty: Bool { lastRowOfAll < row }

    func covers(_ column: Int) -> Bool {
        lastRows.indices.contains(column)
            && (Int(lastRows[column]) >= row || Int(lastRowsOfBlocks[column >> Self.blockShift]) >= row)
    }

    /// The columns of all areas, sorted and disjoint, whatever their rows.
    static func columns(of areas: [CellArea]) -> [ClosedRange<Int>] {
        var merged: [ClosedRange<Int>] = []
        for area in areas.sorted(by: { $0.firstColumn < $1.firstColumn }) where area.firstColumn <= area.lastColumn {
            if let last = merged.last, area.firstColumn <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, area.lastColumn)
            } else {
                merged.append(area.firstColumn...area.lastColumn)
            }
        }
        return merged
    }
}

// MARK: - areas that other parts put on a sheet

/// What the parts related to a sheet say about it.
struct L2Related: Sendable {
    var areas: [CellArea] = []
    /// Priorities by which pivot tables find their rules on the sheet ([MS-OI29500] 18.10.1.18).
    var pivotPriorities: Set<Int> = []
}

enum L2Areas {
    /// Notes, comment threads, tables and pivot tables of `sheet` (RANGE-001 §2.5), read from the source. Merges,
    /// links and data validation are on the sheet itself: `SheetFormReader` collects them.
    /// A part that cannot be read, or that names no area, throws: a cell it protects could go unnoticed.
    static func related(
        to sheet: PartName, graph: PackageGraph, package: any ReadOnlyPackage, limits: ReadLimits
    ) throws(PartReadError) -> L2Related {
        var related = L2Related()
        for relationship in graph.relationships(from: sheet) {
            let named = L2AreaHandler.elements[relationship.kind.rawValue]
            guard case .part(let part) = relationship.target else {
                if named == nil { continue }
                if case .external = relationship.target { continue }
                throw .missing
            }
            // a wrong type of the relationship must not hide a table: its first element tells
            guard let element = try L2RootHandler.element(of: part, package, limits) ?? named else { continue }
            let handler = try read(part, element, package, limits)
            related.areas += handler.areas + handler.filterAreas
            related.pivotPriorities.formUnion(handler.priorities)
        }
        return related
    }

    /// Whatever part of the source has the first element of notes, a table or a pivot table, or of a sheet, and no way
    /// to its sheet or to the workbook: a damaged book may have lost the relationship and kept the part. Neither its
    /// name nor its type is asked.
    static func strays(
        workbook: PartName, graph: PackageGraph, package: L2Package, limits: ReadLimits
    ) throws(PartReadError) -> L2Strays {
        func targets(of owner: PartName) -> [String] {
            graph.relationships(from: owner).compactMap { relationship in
                if case .part(let part) = relationship.target { part.asciiLowercased } else { nil }
            }
        }
        let listed = Set(targets(of: workbook))
        var strays = L2Strays()
        var attached: Set<String> = []
        var found: [(part: PartName, element: XMLName)] = []
        for part in package.index.parts {
            guard let kind = try L2RootHandler.kind(of: part, package, limits) else { continue }
            if let element = L2AreaHandler.elements[kind] {
                found.append((part, element))
            } else if listed.contains(part.asciiLowercased) {
                attached.formUnion(targets(of: part))
            } else {
                strays.sheets.append(part)
            }
        }
        for (part, element) in found where !attached.contains(part.asciiLowercased) {
            let handler = try read(part, element, package, limits)
            strays.areas += handler.areas + handler.filterAreas
        }
        return strays
    }

    private static func read(
        _ part: PartName, _ element: XMLName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws(PartReadError) -> L2AreaHandler {
        let handler = L2AreaHandler(element)
        let summary = try XMLReader(vocabulary: handler.vocabulary, limits: limits)
            .parse(try package.stream(part), handler: handler)
        guard !summary.cancelled, !summary.stoppedEarly else { throw .xml(line: 0, column: 0, offset: 0) }
        return handler
    }
}

/// What nothing leads to any more.
struct L2Strays: Sendable {
    /// Nobody knows on which sheet, so on each.
    var areas: [CellArea] = []
    /// Their formulas may read the format of any cell (RANGE-001, 2.8), so no cell and no style of a line may go.
    var sheets: [PartName] = []
}

/// What a part is by its first element; nil: another part, or unreadable.
private final class L2RootHandler: XMLEventHandler {
    private static let kinds = [
        (root: XMLName(.spreadsheetML, "comments"), kind: "comments"),
        (root: XMLName(.spreadsheetML, "table"), kind: "table"),
        (root: XMLName(.spreadsheetML, "pivotTableDefinition"), kind: "pivotTable"),
        (root: XMLName(.threadedComments, "ThreadedComments"), kind: "ms:threadedComment"),
        // sheets with formulas in their cells
        (root: XMLName(.spreadsheetML, "worksheet"), kind: "worksheet"),
        (root: XMLName(.spreadsheetML, "dialogsheet"), kind: "worksheet"),
        (root: XMLName(.excel2006, "macrosheet"), kind: "worksheet"),
    ]
    private static let vocabulary = XMLVocabulary(kinds.map(\.root))
    private var kind: String?

    /// The element that holds the areas; nil: a part without them.
    static func element(
        of part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws(PartReadError) -> XMLName? {
        try kind(of: part, package, limits).flatMap { L2AreaHandler.elements[$0] }
    }

    /// Throws `limitExceeded`: a part we stopped reading ourselves may well be a table that Excel reads.
    static func kind(
        of part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws(PartReadError) -> String? {
        let handler = L2RootHandler()
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: vocabulary, limits: limits).parse(try package.stream(part), handler: handler)
        } catch {
            if case .limitExceeded = error { throw error }
            return nil
        }
        return handler.kind
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        kind = Self.kinds.first { element.name != nil && element.name == Self.vocabulary.id(of: $0.root) }?.kind
        return .stop
    }
}

private final class L2AreaHandler: XMLEventHandler {
    static let elements: [String: XMLName] = [
        "comments": XMLName(.spreadsheetML, "comment"),
        "table": XMLName(.spreadsheetML, "table"),
        "pivotTable": XMLName(.spreadsheetML, "location"),
        "ms:threadedComment": XMLName(.threadedComments, "threadedComment"),
    ]

    let vocabulary: XMLVocabulary
    private let element: XMLNameID?
    private let reference: XMLNameID?
    private let formatName: XMLNameID?
    private let priority: XMLNameID?
    private(set) var areas: [CellArea] = []
    private(set) var priorities: Set<Int> = []
    private let pageField: XMLNameID?
    private let pageRows: XMLNameID?
    private let pageColumns: XMLNameID?
    private var pages = (rows: XMLAttributeValueOf<Int>.absent, columns: XMLAttributeValueOf<Int>.absent)
    private var pageFields = 0

    /// Where the report filters of a pivot table are: `location/@ref` leaves them out ([MS-OI29500], 18.10.1.49 b).
    /// They fill `rowPageCount` rows by `colPageCount` pairs of cells from the first column of the table on, with a
    /// free column after each pair and a free row before the table. Counts that cannot hold them: all rows above.
    var filterAreas: [CellArea] {
        func isNothing(_ count: XMLAttributeValueOf<Int>) -> Bool { count == .absent || count == .value(0) }
        if pageFields == 0, isNothing(pages.rows), isNothing(pages.columns) { return [] }
        var height = L2Reference.lastRow
        var width: Int?
        if case .value(let rows) = pages.rows, case .value(let columns) = pages.columns, rows > 0, columns > 0,
            rows <= L2Reference.lastRow, columns <= L2Reference.lastColumn, rows * columns >= pageFields
        {
            height = rows + 1
            width = columns * 3
        }
        return areas.filter { $0.firstRow > 1 }.map { table in
            let first = width == nil ? 1 : table.firstColumn
            return CellArea(
                firstRow: max(1, table.firstRow - height), firstColumn: first, lastRow: table.firstRow - 1,
                lastColumn: min(L2Reference.lastColumn, first + (width ?? L2Reference.lastColumn) - 1))
        }
    }

    init(_ name: XMLName) {
        let format = XMLName(.spreadsheetML, "conditionalFormat")
        let field = XMLName(.spreadsheetML, "pageField")
        let plain = ["ref", "priority", "rowPageCount", "colPageCount"].map { XMLName(nil, $0) }
        vocabulary = XMLVocabulary([name, format, field] + plain)
        pageField = name.localName == "location" ? vocabulary.id(of: field) : nil
        pageRows = vocabulary.id(of: XMLName(nil, "rowPageCount"))
        pageColumns = vocabulary.id(of: XMLName(nil, "colPageCount"))
        formatName = vocabulary.id(of: format)
        priority = vocabulary.id(of: XMLName(nil, "priority"))
        element = vocabulary.id(of: name)
        reference = vocabulary.id(of: XMLName(nil, "ref"))
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil else { return .proceed }
        if element.name == formatName {
            guard let priority, let number = element.integer(priority).value else { return .stop }
            priorities.insert(number)
            return .proceed
        }
        if element.name == pageField { pageFields += 1 }
        guard element.name == self.element else { return .proceed }
        if pageField != nil, let pageRows, let pageColumns {
            pages = (element.integer(pageRows), element.integer(pageColumns))
        }
        guard let reference, let text = element.attribute(reference), let found = L2Reference.areas(Array(text.utf8)),
            !found.isEmpty
        else { return .stop }
        areas += found
        return .proceed
    }
}
