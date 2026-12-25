import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// L2 of one sheet (design 3.2, sections 5.1–5.3; T26). The copies are made here from `expected.json`, which was
// written from the descriptions of the fixtures: neither the product's cutter nor its modules take part.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")

// MARK: - a sheet as the tests see it

/// Finds elements by their local names, enough for the markup of the fixtures.
struct Markup {
    struct Element {
        let range: Range<Int>
        let tag: Range<Int>  // of the start tag
        var content: Range<Int>
    }

    let bytes: [UInt8]

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    private func isNameEnd(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D, 0x2F, 0x3E].contains(byte) }

    func elements(_ local: String, in range: Range<Int>? = nil) -> [Element] {
        let range = range ?? 0..<bytes.count
        var found: [Element] = []
        var index = range.lowerBound
        while index < range.upperBound {
            guard bytes[index] == UInt8(ascii: "<"), index + 1 < range.upperBound,
                ![UInt8(ascii: "/"), UInt8(ascii: "?"), UInt8(ascii: "!")].contains(bytes[index + 1])
            else {
                index += 1
                continue
            }
            var end = index + 1
            while !isNameEnd(bytes[end]) { end += 1 }
            let name = String(decoding: bytes[(index + 1)..<end], as: UTF8.self)
            var quote: UInt8?
            while quote != nil || bytes[end] != UInt8(ascii: ">") {
                if quote == bytes[end] {
                    quote = nil
                } else if quote == nil, [0x22, 0x27].contains(bytes[end]) {
                    quote = bytes[end]
                }
                end += 1
            }
            end += 1
            guard name.split(separator: ":").last.map(String.init) == local else {
                index = end
                continue
            }
            if bytes[end - 2] == UInt8(ascii: "/") {
                found.append(Element(range: index..<end, tag: index..<end, content: end..<end))
                index = end
                continue
            }
            let closing = Array("</\(name)>".utf8)
            var close = end
            while !bytes[close...].starts(with: closing) { close += 1 }
            found.append(Element(range: index..<(close + closing.count), tag: index..<end, content: end..<close))
            index = close + closing.count
        }
        return found
    }

    /// The attribute with the white space before it, and its value.
    func attribute(_ name: String, of element: Element) -> (range: Range<Int>, value: Range<Int>)? {
        var attributes: [L2Attribute] = []
        return bytes[element.tag].withUnsafeBufferPointer { tag in
            guard L2Tag.scan(tag, into: &attributes) else { return nil }
            return attributes.first { tag[$0.name].elementsEqual(name.utf8) }.map {
                let shift = element.tag.lowerBound
                return (
                    ($0.range.lowerBound + shift)..<($0.range.upperBound + shift),
                    ($0.value.lowerBound + shift)..<($0.value.upperBound + shift)
                )
            }
        }
    }

    func value(_ name: String, of element: Element) -> String? {
        attribute(name, of: element).map { String(decoding: bytes[$0.value], as: UTF8.self) }
    }

    struct Cell {
        let row: Int
        let column: Int
        let element: Element
        let hasContent: Bool
        var name: String { "\(columnName(column))\(row)" }
    }

    func rows() -> [(number: Int, element: Element)] {
        var number = 0
        return elements("sheetData").flatMap { elements("row", in: $0.content) }.map { row in
            number = value("r", of: row).flatMap(Int.init) ?? number + 1
            return (number, row)
        }
    }

    func cells() -> [Cell] {
        rows().flatMap { row -> [Cell] in
            var column = 0
            return elements("c", in: row.element.content).map { cell in
                column =
                    value("r", of: cell).flatMap { L2Reference.areas(Array($0.utf8))?.first?.firstColumn } ?? column + 1
                let hasContent =
                    ["v", "f", "is"].contains { !elements($0, in: cell.content).isEmpty }
                    || value("cm", of: cell) != nil || value("vm", of: cell) != nil
                return Cell(row: row.number, column: column, element: cell, hasContent: hasContent)
            }
        }
    }

    func replacing(_ edits: [(Range<Int>, String)]) -> [UInt8] {
        var result = bytes
        for (range, text) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            result.replaceSubrange(range, with: Array(text.utf8))
        }
        return result
    }
}

private func columnName(_ number: Int) -> String {
    var (rest, name) = (number, "")
    while rest > 0 {
        name = String(UnicodeScalar(UInt8(65 + (rest - 1) % 26))) + name
        rest = (rest - 1) / 26
    }
    return name
}

private func edited(_ source: [UInt8], _ edits: [(find: String, put: String)]) throws -> [UInt8] {
    var text = String(decoding: source, as: UTF8.self)
    for edit in edits {
        let range = try #require(text.range(of: edit.find), "no \(edit.find)")
        text.replaceSubrange(range, with: edit.put)
    }
    return Array(text.utf8)
}

// MARK: - what a fixture should become

private struct Outcome: Decodable {
    var removedCells: [String]?
    var removedRows: [Int]?
    var keptCells: [[String]]?
    var newDimension: String?
    // RANGE-002
    var rows: [Int]?
    var rowsRemoved: [Int]?
    var cols: [String]?
    var colsDropped: [String]?
    var rowsKept: Lenient?

    /// A list of [row, reason] in RANGE-002, an object in RANGE-001.
    struct Lenient: Decodable {
        var formatReferenceRows: [Int] = []
        init(from decoder: any Decoder) throws {
            guard var list = try? decoder.unkeyedContainer() else { return }
            while !list.isAtEnd {
                var item = try list.nestedUnkeyedContainer()
                let row = try item.decode(Int.self)
                if try item.decode(String.self) == "formatReference" { formatReferenceRows.append(row) }
            }
        }
    }
}

private struct Expectation: Decodable {
    let offered: Bool
    var sheets: [String: Outcome]?
    var alone: Outcome?
    var both: Outcome?
}

private struct Case: Sendable {
    let part: PartName
    let source: [UInt8]
    let copy: [UInt8]
    let edit: SheetEdit
    let styles: L2Styles
    let related: [CellArea]
}

private func area(_ text: String) -> CellArea? { L2Reference.areas(Array(text.utf8))?.first }

private func basis(_ source: Markup, styles: L2Styles, formatReferences: [CellArea]) -> SheetBasis {
    let content = source.cells().filter(\.hasContent)
    // the classes a module would give: any numbers that are equal for equal looks
    let classes = (0..<64).map { index -> UInt32 in
        let look = styles.look(index)
        return look < 0 ? .max : UInt32(look + 7)
    }
    let faces = Array(Set(styles.fonts.dropFirst().map(\.face)))
    let manners = Array(Set(styles.fonts.map(\.manner)))
    let base = (0..<64).first { styles.baseSize($0) != nil && styles.line($0) > 0 }.map {
        styles.fonts[styles.line($0)].face
    }
    let fonts = (0..<64).map { index -> StyleFont in
        let line = styles.line(index)
        guard line > 0 else {
            if line < 0 { return .unknown }
            let size = styles.baseSize(index) ?? 0
            return styles.baseIsCertain && size == styles.baseSize ? .quiet : .lower(size)
        }
        let font = styles.fonts[line]
        return StyleFont(
            face: font.face == base ? 0 : UInt32((faces.firstIndex(of: font.face) ?? 0) + 1), size: font.size,
            manner: font.manner.isEmpty ? 0 : UInt32((manners.firstIndex(of: font.manner) ?? 0) + 1))
    }
    return SheetBasis(
        boundary: DataBoundary(
            maxRow: content.map(\.row).max() ?? 0, maxColumn: content.map(\.column).max() ?? 0),
        styleClasses: classes, fonts: fonts, keep: formatReferences.map { KeepArea(area: $0, reason: .formatReference) }
    )
}

/// The copy that `outcome` describes, cut out of the source.
private func copy(of source: Markup, _ outcome: Outcome) -> [UInt8] {
    var edits: [(Range<Int>, String)] = []
    let removedRows = Set((outcome.removedRows ?? []) + (outcome.rowsRemoved ?? []))
    let removedCells = Set(outcome.removedCells ?? [])
    let strippedRows = Set(outcome.rows ?? [])
    for row in source.rows() {
        if removedRows.contains(row.number) {
            edits.append((row.element.range, ""))
        } else if strippedRows.contains(row.number) {
            for name in ["s", "customFormat"] {
                if let attribute = source.attribute(name, of: row.element) { edits.append((attribute.range, "")) }
            }
        }
    }
    for cell in source.cells() where removedCells.contains(cell.name) && !removedRows.contains(cell.row) {
        edits.append((cell.element.range, ""))
    }
    let columns = source.elements("cols").flatMap { source.elements("col", in: $0.content) }
    func name(_ column: Markup.Element) -> String {
        let ends = ["min", "max"].map { columnName(source.value($0, of: column).flatMap(Int.init) ?? 0) }
        return ends.joined(separator: ":")
    }
    let dropped = Set(outcome.colsDropped ?? [])
    if let all = source.elements("cols").first, columns.allSatisfy({ dropped.contains(name($0)) }) {
        edits.append((all.range, ""))
    } else {
        for column in columns where (outcome.cols ?? []).contains(name(column)) {
            if dropped.contains(name(column)) {
                edits.append((column.range, ""))
            } else if let style = source.attribute("style", of: column) {
                edits.append((style.range, ""))
            }
        }
    }
    if !removedCells.isEmpty, let dimension = source.elements("dimension").first,
        let reference = source.attribute("ref", of: dimension)
    {
        let left = source.cells().filter { !removedCells.contains($0.name) }
        let first = (left.map(\.column).min() ?? 1, left.map(\.row).min() ?? 1)
        let last = (left.map(\.column).max() ?? 1, left.map(\.row).max() ?? 1)
        let start = "\(columnName(first.0))\(first.1)"
        let end = "\(columnName(last.0))\(last.1)"
        edits.append((reference.value, start == end ? start : "\(start):\(end)"))
    }
    return source.replacing(edits)
}

private enum Mode: String, CaseIterable, Sendable { case cells, lines, both }

/// Every sheet of the RANGE-001 and RANGE-002 fixtures that an operation changes, in every mode `expected.json` has.
private func fixtureCases() async throws -> [(name: String, sheet: Case)] {
    var cases: [(name: String, sheet: Case)] = []
    for folder in ["RANGE-001", "RANGE-002"] {
        let data = try Data(contentsOf: Fixtures.url("\(folder)/expected.json"))
        let expected = try JSONDecoder().decode([String: Expectation].self, from: data)
        for (file, expectation) in expected.sorted(by: { $0.key < $1.key }) where expectation.offered {
            let result = await preflight(
                Fixtures.url("\(folder)/\(file)"), limits: ReadLimits(), log: SilentLog())
            let context = try #require(result.context)
            let package = try #require(result.package)
            let main = try #require(result.format.mainPart)
            let stylesPart = try L2Styles.part(graph: context.graph, mainPart: main)
            let styles = try L2Styles.read(try stylesPart.map { try package.stream($0) }, limits: ReadLimits())

            func add(_ name: String, _ path: String, _ mode: Mode, _ outcome: Outcome, _ other: Outcome?) throws {
                let part = PartName(rawValue: "/" + path)
                let bytes = try read(part, in: package)
                let source = Markup(bytes)
                var references = (outcome.keptCells ?? []).filter { $0.last == "formatReference" }
                    .compactMap { $0.first.flatMap(area) }
                references += (outcome.rowsKept?.formatReferenceRows ?? []).map {
                    CellArea(firstRow: $0, firstColumn: 1, lastRow: $0, lastColumn: 1)
                }
                let removedRows = outcome.removedRows ?? outcome.rowsRemoved ?? []
                let styled = outcome.rows ?? []
                let cells = CellTrim(
                    expected: CellTrimCounts(
                        cells: Int64(outcome.removedCells?.count ?? 0),
                        rows: Int64(removedRows.filter { !styled.contains($0) }.count)))
                let alone = (mode == .both ? other : outcome)?.rowsRemoved?.count ?? 0
                let lines = LineStyleTrim(
                    input: [],
                    expected: LineStyleCounts(
                        rows: Int64(styled.count), columns: Int64(outcome.cols?.count ?? 0),
                        removedColumns: Int64(outcome.colsDropped?.count ?? 0), removedRowsAlone: Int64(alone),
                        removedRowsWithCells: Int64((mode == .both ? outcome : other)?.rowsRemoved?.count ?? 0)))
                let edit = SheetEdit(
                    basis: basis(source, styles: styles, formatReferences: references),
                    cells: mode == .lines ? nil : cells, lines: mode == .cells ? nil : lines)
                let related = try L2Areas.related(
                    to: part, graph: context.graph, package: package, limits: ReadLimits()
                ).areas
                cases.append(
                    (
                        "\(folder)/\(name) \(path) \(mode.rawValue)",
                        Case(
                            part: part, source: bytes, copy: copy(of: source, outcome), edit: edit, styles: styles,
                            related: related)
                    ))
            }
            for (path, outcome) in (expectation.sheets ?? [:]).sorted(by: { $0.key < $1.key }) {
                try add(file, path, .cells, outcome, nil)
            }
            if let alone = expectation.alone, let both = expectation.both {
                try add(file, "xl/worksheets/sheet1.xml", .lines, alone, both)
                try add(file, "xl/worksheets/sheet1.xml", .both, both, alone)
            }
        }
    }
    return cases
}

private func read(_ part: PartName, in package: any ReadOnlyPackage) throws -> [UInt8] {
    let stream = try package.stream(part)
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while true {
        let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { return bytes }
        bytes += chunk[..<count]
    }
}

/// Hands out at most `size` bytes at a time, so that every tag is cut somewhere.
final class SmallChunks: ByteSource {
    private let source: MemoryByteSource
    private let size: Int
    init(_ bytes: [UInt8], size: Int) {
        source = MemoryByteSource(bytes)
        self.size = size
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(size, buffer.count)]))
    }
}

func memory(_ bytes: [UInt8], chunk: Int? = nil) -> L2SheetSource {
    L2SheetSource { () throws(PartReadError) -> any ByteSource in
        if let chunk { SmallChunks(bytes, size: chunk) } else { MemoryByteSource(bytes) }
    }
}

private func check(
    _ sheet: Case, copy: [UInt8]? = nil, edit: SheetEdit? = nil, chunk: Int? = nil
) async throws -> [L2Difference] {
    try await DeclaredChanges.check(
        sheet.part, source: memory(sheet.source, chunk: chunk), copy: memory(copy ?? sheet.copy, chunk: chunk),
        sourceStyles: sheet.styles, copyStyles: sheet.styles, related: L2Related(areas: sheet.related),
        edit: edit ?? sheet.edit,
        limits: ReadLimits())
}

/// The normal form alone, as `xlopt validate` compares two books.
private func compareForms(_ sheet: Case, copy: [UInt8]? = nil) async throws -> [L2Difference] {
    try await DeclaredChanges.check(
        sheet.part, source: memory(sheet.source), copy: memory(copy ?? sheet.copy), sourceStyles: sheet.styles,
        copyStyles: sheet.styles, related: L2Related(), edit: nil, limits: ReadLimits())
}

// MARK: - fixtures

@Suite struct L2FixtureTests {
    @Test func allowedEditsPassOnEveryFixture() async throws {
        let cases = try await fixtureCases()
        #expect(cases.count >= 40)
        for (name, sheet) in cases {
            #expect(try await check(sheet) == [], "\(name)")
            #expect(try await compareForms(sheet) == [], "\(name), form alone")
        }
    }

    /// The gap of the prototype (design 3.2, section 8.2): the form alone misses cells that show nothing.
    @Test func everyCellRemovedTooManyIsCaught() async throws {
        var (tried, caughtByForm) = (0, 0)
        for (name, sheet) in try await fixtureCases() {
            let copy = Markup(sheet.copy)
            for cell in copy.cells() {
                let mutant = copy.replacing([(cell.element.range, "")])
                let found = try await check(sheet, copy: mutant)
                #expect(found.contains { $0.check == .undeclaredChange && $0.row == cell.row }, "\(name) \(cell.name)")
                if cell.hasContent { #expect(found.contains { $0.check == .content }, "\(name) \(cell.name)") }
                tried += 1
                if try await !compareForms(sheet, copy: mutant).isEmpty { caughtByForm += 1 }
            }
        }
        #expect(tried > 500)
        // otherwise this test no longer covers the cells that only the declared comparison catches
        #expect(caughtByForm < tried)
        print("L2: \(tried) cells removed one too many, all caught; the form alone caught \(caughtByForm)")
    }

    @Test func everyRowRemovedOrChangedIsCaught() async throws {
        for (name, sheet) in try await fixtureCases() {
            let copy = Markup(sheet.copy)
            for row in copy.rows() {
                #expect(
                    try await !check(sheet, copy: copy.replacing([(row.element.range, "")])).isEmpty,
                    "\(name) row \(row.number)")
                let end = row.element.tag.lowerBound + 1 + copy.nameLength(at: row.element.tag.lowerBound + 1)
                let found = try await check(sheet, copy: copy.replacing([(end..<end, " ht=\"99\"")]))
                #expect(
                    // a second `ht` in one tag is no XML at all
                    found.contains { $0.check == .rowAttributes && $0.row == row.number }
                        || copy.value("ht", of: row.element) != nil && found.map(\.check) == [.unreadable],
                    "\(name) row \(row.number)")
            }
        }
    }

    /// One byte of the copy replaced, at every place: nothing outside `dimension/@ref` may pass.
    @Test(arguments: ["RANGE-001/pos_tail_rows.xlsx", "RANGE-002/pos_column_style.xlsx"])
    func everyChangedByteIsCaught(file: String) async throws {
        let sheet = try #require(try await fixtureCases().last { $0.name.hasPrefix(file) }?.sheet)
        for index in sheet.copy.indices {
            var mutant = sheet.copy
            mutant[index] = mutant[index] == UInt8(ascii: "1") ? UInt8(ascii: "2") : UInt8(ascii: "1")
            #expect(try await !check(sheet, copy: mutant).isEmpty, "byte \(index)")
        }
    }

    /// Any chunk size gives the same form: no tag, attribute or row depends on where a chunk ends.
    @Test(arguments: [1, 2, 7, 64])
    func chunksDoNotMatter(size: Int) async throws {
        for (name, sheet) in try await fixtureCases() {
            #expect(try await check(sheet, chunk: size) == [], "\(name)")
        }
    }

    @Test func theUneditedSourceIsNotTheDeclaredCopy() async throws {
        for (name, sheet) in try await fixtureCases() where sheet.copy != sheet.source {
            let found = try await check(sheet, copy: sheet.source)
            #expect(found.contains { [.undeclaredChange, .dimension].contains($0.check) }, "\(name)")
        }
    }
}

extension Markup {
    fileprivate func nameLength(at index: Int) -> Int {
        var end = index
        while !isNameEnd(bytes[end]) { end += 1 }
        return end - index
    }
}

// MARK: - one sheet with everything on it

private let stylesXML = """
    <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
    <fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>\
    <fill><patternFill patternType="solid"><fgColor rgb="FFFFFF00"/><bgColor indexed="64"/></patternFill></fill></fills>\
    <borders count="2"><border><left/><right/></border><border><left style="thin"/><right/></border></borders>\
    <cellXfs count="8"><xf fillId="0" borderId="0"/><xf numFmtId="14" fillId="0" borderId="0"/>\
    <xf fontId="1" fillId="0" borderId="0"/><xf fillId="2" borderId="0"/><xf fillId="0" borderId="1"/>\
    <xf fillId="0"><alignment horizontal="centerContinuous"/></xf><xf><protection locked="0"/></xf>\
    <xf fillId="9"/></cellXfs></styleSheet>
    """

private func styles(_ text: String = stylesXML) throws -> L2Styles {
    try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
}

private let head = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
    xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" \
    xmlns:x14ac="http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac">
    """

/// Data in A1:C3; the tail: E2 and row 6 go, F2 (fill), row 7 (merge) and H3 (read by CELL) stay; row 8 has a
/// style and a height, row 9 only a style; column J:K has a style and a width, L:L only a style
/// and the default width, M:M no width: Excel hides it.
private let sourceText =
    head + """
        <dimension ref="A1:H9"/><sheetFormatPr defaultColWidth="9" defaultRowHeight="15" x14ac:dyDescent="0.25"/>\
        <cols><col min="1" max="1" width="12" style="1" customWidth="1"/><col min="10" max="11" width="20" style="1"/>\
        <col min="12" max="12" width="9" style="1"/><col min="13" max="13" style="1"/></cols><sheetData>
        <row r="1" spans="1:3" x14ac:dyDescent="0.25"><c r="A1" t="s"><v>0</v></c><c r="B1" s="1"/><c r="C1" s="4"/></row>
        <row r="2" ht="30" customHeight="1"><c r="A2"><v>10</v></c><c r="B2" s="1"><f>A2*2</f><v>20</v></c>\
        <c r="E2" s="1"/><c r="F2" s="3"/></row>
        <row r="3"><c r="C3" t="inlineStr"><is><t>x &amp; y</t></is></c><c r="H3" s="2"/></row>
        <row r="6" x14ac:dyDescent="0.25"><c r="A6" s="1"/><c r="B6" s="1"/></row>
        <row r="7"><c r="A7" s="1"/><c r="B7" s="1"/></row>
        <row r="8" s="1" customFormat="1" ht="40"/>
        <row r="9" s="1" customFormat="1"/>
        </sheetData><mergeCells count="1"><mergeCell ref="A7:B7"/></mergeCells>\
        <conditionalFormatting sqref="A1:A3"><cfRule type="expression" priority="1"><formula>A1&gt;5</formula></cfRule>\
        </conditionalFormatting><conditionalFormatting sqref="B1:B3"><cfRule type="expression" priority="2">\
        <formula>B1&gt;5</formula></cfRule></conditionalFormatting>\
        <pageSetup orientation="landscape" r:id="rId1"/></worksheet>
        """

private let copyText =
    head + """
        <dimension ref="A1:H7"/><sheetFormatPr defaultColWidth="9" defaultRowHeight="15" x14ac:dyDescent="0.25"/>\
        <cols><col min="1" max="1" width="12" style="1" customWidth="1"/><col min="10" max="11" width="20"/>\
        <col min="13" max="13" style="1"/></cols><sheetData>
        <row r="1" spans="1:3" x14ac:dyDescent="0.25"><c r="A1" t="s"><v>0</v></c><c r="B1" s="1"/><c r="C1" s="4"/></row>
        <row r="2" ht="30" customHeight="1"><c r="A2"><v>10</v></c><c r="B2" s="1"><f>A2*2</f><v>20</v></c>\
        <c r="F2" s="3"/></row>
        <row r="3"><c r="C3" t="inlineStr"><is><t>x &amp; y</t></is></c><c r="H3" s="2"/></row>
        \n<row r="7"><c r="A7" s="1"/><c r="B7" s="1"/></row>
        <row r="8" ht="40"/>
        \n</sheetData><mergeCells count="1"><mergeCell ref="A7:B7"/></mergeCells>\
        <conditionalFormatting sqref="A1:B3"><cfRule type="expression" priority="1"><formula>A1&gt;5</formula></cfRule>\
        </conditionalFormatting>\
        <pageSetup orientation="landscape"/></worksheet>
        """

private struct Knobs {
    var cells: Int64 = 3
    var rowsOfCells: Int64 = 1
    var rows: Int64 = 2
    var columns: Int64 = 2
    var removedColumns: Int64 = 1
    var alone: Int64 = 1
    var together: Int64 = 2
    var boundary = DataBoundary(maxRow: 3, maxColumn: 3)
    var pageSetups = 1
    var formats = [
        FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:B3", rules: [0])]),
        FormatBlockEdit(block: 1, rules: 1, groups: []),
    ]
}

private func everything(_ knobs: Knobs = Knobs()) throws -> Case {
    let source = Array(sourceText.utf8)
    let styles = try styles()
    let known = basis(Markup(source), styles: styles, formatReferences: ["H3"].compactMap(area))
    let edit = SheetEdit(
        elements: [
            XMLEdit(
                selector: .pageSetup(relationshipIds: ["rId1"]),
                removal: .attribute(XMLName(.officeRelationships, "id")), expectedMatches: knobs.pageSetups)
        ],
        basis: SheetBasis(
            boundary: knobs.boundary, styleClasses: known.styleClasses, fonts: known.fonts, keep: known.keep),
        cells: CellTrim(expected: CellTrimCounts(cells: knobs.cells, rows: knobs.rowsOfCells)),
        lines: LineStyleTrim(
            input: [],
            expected: LineStyleCounts(
                rows: knobs.rows, columns: knobs.columns, removedColumns: knobs.removedColumns,
                removedRowsAlone: knobs.alone, removedRowsWithCells: knobs.together)),
        formats: knobs.formats)
    return Case(
        part: sheetPart, source: source, copy: Array(copyText.utf8), edit: edit, styles: styles, related: [])
}

@Suite struct L2SheetTests {
    @Test func allFourOperationsTogetherPass() async throws {
        #expect(try await check(everything()) == [])
    }

    struct Tampering: Sendable, CustomTestStringConvertible {
        let name: String
        let find: String
        let put: String
        let expected: L2Check
        var row: Int?
        var testDescription: String { name }
    }

    static let tamperings: [Tampering] = [
        .init(name: "value", find: "<v>10</v>", put: "<v>11</v>", expected: .content, row: 2),
        .init(name: "shared string", find: "<v>0</v>", put: "<v>1</v>", expected: .content, row: 1),
        .init(name: "inline text", find: "x &amp; y", put: "x &amp; z", expected: .content, row: 3),
        .init(name: "cell type", find: "t=\"s\"", put: "t=\"n\"", expected: .content, row: 1),
        .init(name: "formula", find: "A2*2", put: "A2*3", expected: .content, row: 2),
        .init(name: "cached value of a formula", find: "<v>20</v>", put: "", expected: .content, row: 2),
        .init(name: "style of a value", find: "<c r=\"A2\">", put: "<c r=\"A2\" s=\"1\">", expected: .content, row: 2),
        .init(name: "address of a value", find: "\"C3\"", put: "\"D3\"", expected: .content, row: 3),
        .init(
            name: "visible style lost", find: "<c r=\"F2\" s=\"3\"/>", put: "", expected: .visibleStyle, row: 2),
        .init(name: "visible style changed", find: "s=\"3\"", put: "s=\"4\"", expected: .visibleStyle, row: 2),
        .init(name: "border inside the data", find: "s=\"4\"", put: "s=\"0\"", expected: .visibleStyle, row: 1),
        .init(
            name: "style that shows nothing", find: "\"B1\" s=\"1\"", put: "\"B1\" s=\"2\"",
            expected: .undeclaredChange, row: 1),
        .init(
            name: "invisible cell inside the data", find: "<c r=\"B1\" s=\"1\"/>", put: "",
            expected: .undeclaredChange, row: 1),
        .init(
            name: "invisible cell of a merge", find: "<c r=\"B7\" s=\"1\"/>", put: "",
            expected: .undeclaredChange, row: 7),
        .init(
            name: "invisible cell read by CELL", find: "<c r=\"H3\" s=\"2\"/>", put: "",
            expected: .undeclaredChange, row: 3),
        .init(
            name: "new empty cell", find: "<c r=\"F2\"", put: "<c r=\"E2\" s=\"2\"/><c r=\"F2\"",
            expected: .undeclaredChange, row: 2),
        .init(name: "row height", find: "ht=\"30\"", put: "ht=\"31\"", expected: .rowAttributes, row: 2),
        .init(name: "height of an empty row", find: "ht=\"40\"", put: "ht=\"41\"", expected: .rowAttributes, row: 8),
        .init(
            name: "row hidden", find: "<row r=\"7\"", put: "<row r=\"7\" hidden=\"1\"",
            expected: .rowAttributes, row: 7),
        .init(
            name: "row spacing", find: "<row r=\"1\" spans=\"1:3\" x14ac:dyDescent=\"0.25\"",
            put: "<row r=\"1\" spans=\"1:3\" x14ac:dyDescent=\"0.35\"", expected: .rowAttributes, row: 1),
        .init(name: "spans", find: "spans=\"1:3\"", put: "spans=\"1:4\"", expected: .undeclaredChange, row: 1),
        .init(
            name: "style of a row", find: "<row r=\"7\"", put: "<row r=\"7\" s=\"3\" customFormat=\"1\"",
            expected: .visibleStyle, row: 7),
        .init(
            name: "new row", find: "</sheetData>", put: "<row r=\"20\"/></sheetData>",
            expected: .undeclaredChange, row: 20),
        .init(name: "column width", find: "width=\"12\"", put: "width=\"13\"", expected: .columnAttributes),
        .init(name: "width of an empty column", find: "width=\"20\"", put: "width=\"21\"", expected: .columnAttributes),
        .init(
            name: "column without a width", find: "<col min=\"13\" max=\"13\" style=\"1\"/>", put: "",
            expected: .columnAttributes),
        .init(
            name: "style of a column without a width", find: "max=\"13\" style=\"1\"", put: "max=\"13\"",
            expected: .undeclaredChange),
        .init(name: "column range", find: "max=\"11\"", put: "max=\"12\"", expected: .columnAttributes),
        .init(name: "column fill", find: "width=\"20\"", put: "width=\"20\" style=\"3\"", expected: .visibleStyle),
        .init(
            name: "invisible column style of the data", find: "width=\"12\" style=\"1\"", put: "width=\"12\"",
            expected: .undeclaredChange),
        .init(name: "merge", find: "A7:B7", put: "A7:C7", expected: .otherElements),
        .init(
            name: "sheet defaults", find: "defaultRowHeight=\"15\"", put: "defaultRowHeight=\"16\"",
            expected: .otherElements),
        .init(name: "page setup", find: "landscape", put: "portrait", expected: .otherElements),
        .init(
            name: "printer settings still there", find: "orientation=\"landscape\"",
            put: "orientation=\"landscape\" r:id=\"rId1\"", expected: .undeclaredChange),
        .init(
            name: "other printer settings", find: "orientation=\"landscape\"",
            put: "orientation=\"landscape\" r:id=\"rId2\"", expected: .otherElements),
        .init(name: "root attribute", find: "<worksheet ", put: "<worksheet x=\"1\" ", expected: .otherElements),
        .init(name: "new element", find: "<pageSetup", put: "<printOptions/><pageSetup", expected: .otherElements),
        .init(
            name: "white space between rows", find: "</row>\n<row r=\"2\"", put: "</row><row r=\"2\"",
            expected: .undeclaredChange),
        .init(
            name: "comment before the root", find: "<worksheet", put: "<!-- --><worksheet",
            expected: .undeclaredChange),
        .init(
            name: "comment after the root", find: "</worksheet>", put: "</worksheet><!-- -->",
            expected: .undeclaredChange),
        .init(
            name: "comment inside a row", find: "<c r=\"F2\"", put: "<!-- --><c r=\"F2\"",
            expected: .undeclaredChange, row: 2),
        .init(name: "dimension too large", find: "A1:H7", put: "A1:H8", expected: .dimension),
        .init(name: "dimension too small", find: "A1:H7", put: "A1:C3", expected: .dimension),
        .init(name: "no dimension", find: "<dimension ref=\"A1:H7\"/>", put: "", expected: .undeclaredChange),
        .init(
            name: "last value lost", find: "<c r=\"C3\" t=\"inlineStr\"><is><t>x &amp; y</t></is></c>", put: "",
            expected: .boundary),
        .init(name: "formatting range", find: "sqref=\"A1:B3\"", put: "sqref=\"A1:B4\"", expected: .formatRules),
        .init(
            name: "formatting block lost",
            find: "<conditionalFormatting sqref=\"A1:B3\">"
                + "<cfRule type=\"expression\" priority=\"1\"><formula>A1&gt;5</formula></cfRule></conditionalFormatting>",
            put: "", expected: .formatRules),
        .init(name: "broken markup", find: "</sheetData>", put: "</sheet>", expected: .unreadable),
        .init(name: "rows out of order", find: "<row r=\"7\">", put: "<row r=\"2\">", expected: .unreadable),
        .init(name: "address of another row", find: "\"A7\"", put: "\"A8\"", expected: .unreadable),
    ]

    @Test(arguments: tamperings)
    func aChangeNobodyDeclaredIsCaught(tampering: Tampering) async throws {
        let sheet = try everything()
        let found = try await check(sheet, copy: edited(sheet.copy, [(tampering.find, tampering.put)]))
        #expect(
            found.contains { $0.check == tampering.expected && (tampering.row == nil || $0.row == tampering.row) },
            "\(found.map { "\($0.check) \($0.row ?? 0)" })")
    }

    @Test func everyNumberOfThePlanIsChecked() async throws {
        let changes: [@Sendable (inout Knobs) -> Void] = [
            { $0.cells = 4 }, { $0.rowsOfCells = 2 }, { $0.rows = 1 }, { $0.columns = 1 }, { $0.removedColumns = 0 },
            { $0.alone = 2 }, { $0.together = 1 }, { $0.pageSetups = 2 },
        ]
        for (index, change) in changes.enumerated() {
            var knobs = Knobs()
            change(&knobs)
            #expect(try await check(everything(knobs)).map(\.check) == [.counts], "\(index)")
        }
    }

    /// A plan with a wrong boundary, and a copy cut by that plan.
    @Test func aWrongBoundaryIsCaughtEvenIfTheCopyFollowsIt() async throws {
        var knobs = Knobs()
        knobs.boundary = DataBoundary(maxRow: 3, maxColumn: 2)
        #expect(try await check(everything(knobs)).contains { $0.check == .boundary })
        // C1 has a border; an invisible cell there would be lost without a trace in the form
        let source = Array(
            (head
                + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\" s=\"1\"/>"
                + "</row><row r=\"3\"><c r=\"A3\"><v>1</v></c></row></sheetData></worksheet>").utf8)
        let copy = try edited(source, [("<row r=\"2\"><c r=\"A2\" s=\"1\"/></row>", "")])
        let edit = SheetEdit(
            basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: []),
            cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 1)))
        let sheet = Case(part: sheetPart, source: source, copy: copy, edit: edit, styles: try styles(), related: [])
        #expect(try await compareForms(sheet) == [])
        #expect(try await check(sheet) == [L2Difference(part: sheetPart, check: .boundary)])
    }

    /// The module forgot an area and the copy lost cells there; the plan, its numbers and the copy agree.
    @Test(arguments: ["merge", "note"])
    func anAreaThePlanDoesNotNameIsCaught(kind: String) async throws {
        let merge = kind == "merge" ? "<mergeCells count=\"1\"><mergeCell ref=\"A5:B5\"/></mergeCells>" : ""
        let source = Array(
            (head
                + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"5\"><c r=\"A5\" s=\"1\"/></row>"
                + "</sheetData>\(merge)</worksheet>").utf8)
        let copy = try edited(source, [("<row r=\"5\"><c r=\"A5\" s=\"1\"/></row>", "")])
        let edit = SheetEdit(
            basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: []),
            cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 1)))
        let sheet = Case(
            part: sheetPart, source: source, copy: copy, edit: edit, styles: try styles(),
            related: kind == "note" ? ["A5"].compactMap(area) : [])
        #expect(try await compareForms(sheet) == [])
        let found = try await check(sheet)
        #expect(found.contains(L2Difference(part: sheetPart, check: .undeclaredChange, row: 5)))
        #expect(found.contains(L2Difference(part: sheetPart, check: .counts)))
    }

    /// Data validation keeps the style of a line (RANGE-002 §2.3), the x14 kind too.
    @Test(arguments: [
        "<dataValidations count=\"1\"><dataValidation type=\"whole\" sqref=\"A5:A6 C9\"/></dataValidations>",
        "<extLst><ext xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\" uri=\"{0}\">"
            + "<x14:dataValidations xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\">"
            + "<x14:dataValidation><x14:formula1><xm:f>A1</xm:f></x14:formula1><xm:sqref>A5</xm:sqref>"
            + "</x14:dataValidation></x14:dataValidations></ext></extLst>",
    ])
    func anInputAreaThePlanDoesNotNameIsCaught(validation: String) async throws {
        let source = Array(
            (head
                + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"5\" s=\"1\" customFormat=\"1\"/>"
                + "</sheetData>\(validation)</worksheet>").utf8)
        let copy = try edited(source, [("<row r=\"5\" s=\"1\" customFormat=\"1\"/>", "")])
        let edit = SheetEdit(
            basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: []),
            lines: LineStyleTrim(
                input: [],
                expected: LineStyleCounts(
                    rows: 1, columns: 0, removedColumns: 0, removedRowsAlone: 1, removedRowsWithCells: 1)))
        let sheet = Case(part: sheetPart, source: source, copy: copy, edit: edit, styles: try styles(), related: [])
        #expect(try await compareForms(sheet) == [])
        #expect(try await check(sheet).contains(L2Difference(part: sheetPart, check: .undeclaredChange, row: 5)))
    }

    /// The plan claims that a fill looks like nothing, and the copy follows the plan.
    @Test func aWrongStyleClassIsCaughtByTheForm() async throws {
        let source = Array(
            (head
                + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"5\"><c r=\"B5\" s=\"3\"/></row>"
                + "</sheetData></worksheet>").utf8)
        let copy = try edited(source, [("<row r=\"5\"><c r=\"B5\" s=\"3\"/></row>", "")])
        for style in [3, 4, 5, 6, 7, 60] {
            let edit = SheetEdit(
                basis: SheetBasis(
                    boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: Array(repeating: 0, count: 64),
                    keep: []),
                cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 1)))
            let sheet = Case(
                part: sheetPart, source: try edited(source, [("s=\"3\"", "s=\"\(style)\"")]), copy: copy, edit: edit,
                styles: try styles(), related: [])
            // of a style that is not there the font is not known either
            let checks: [L2Check] = style == 60 ? [.visibleStyle, .rowAttributes] : [.visibleStyle]
            #expect(
                try await check(sheet) == checks.map { L2Difference(part: sheetPart, check: $0, row: 5) }, "\(style)")
        }
    }

    @Test func aMissingRowIsNotAnEmptyOneWhenRowsAreHiddenByDefault() async throws {
        let source = Array(
            (head
                + "<sheetFormatPr defaultRowHeight=\"15\" zeroHeight=\"1\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v>"
                + "</c></row><row r=\"5\"/></sheetData></worksheet>").utf8)
        let sheet = Case(
            part: sheetPart, source: source, copy: try edited(source, [("<row r=\"5\"/>", "")]), edit: SheetEdit(),
            styles: try styles(), related: [])
        #expect(try await compareForms(sheet) == [L2Difference(part: sheetPart, check: .rowAttributes, row: 5)])
    }

    @Test func whatCannotBeReadIsADifference() async throws {
        let sheet = try everything()
        let sources: [[UInt8]] = [
            [], Array("<a/>".utf8), Array(sourceText.utf8.dropLast(5)),
            try edited(sheet.source, [("ref=\"A7:B7\"", "ref=\"#REF!\"")]),
            try edited(sheet.source, [("min=\"10\"", "min=\"1\"")]),
            try edited(sheet.source, [("s=\"4\"", "s=\"-4\"")]),
            [0xFF, 0xFE]
                + sourceText.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] },
        ]
        for (index, source) in sources.enumerated() {
            let broken = Case(
                part: sheet.part, source: source, copy: sheet.copy, edit: sheet.edit, styles: sheet.styles, related: [])
            #expect(try await check(broken).contains { $0.check == .unreadable }, "\(index)")
        }
        let missing = L2SheetSource { () throws(PartReadError) -> any ByteSource in throw .crcMismatch }
        let found = try await DeclaredChanges.check(
            sheetPart, source: memory(sheet.source), copy: missing, sourceStyles: sheet.styles,
            copyStyles: sheet.styles, related: L2Related(), edit: sheet.edit, limits: ReadLimits())
        #expect(found == [L2Difference(part: sheetPart, check: .unreadable)])
    }

    @Test func aPlanThisCheckDoesNotKnowIsRefused() async throws {
        let sheet = try everything()
        let edits = [
            SheetEdit(cells: CellTrim(expected: CellTrimCounts(cells: 0, rows: 0))),  // no basis
            SheetEdit(elements: [
                XMLEdit(selector: .relationship(id: "rId1"), removal: .element, expectedMatches: 1)
            ]),
            SheetEdit(elements: [
                XMLEdit(selector: .pageSetup(relationshipIds: ["rId1"]), removal: .element, expectedMatches: 1)
            ]),
        ]
        for edit in edits {
            #expect(
                try await check(sheet, edit: edit) == [L2Difference(part: sheetPart, check: .undeclaredChange)])
        }
    }

    @Test func cancellationIsNotADifference() async throws {
        let sheet = try everything()
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await check(sheet)
                return false
            } catch {
                return (error as? L2Error) == .cancelled
            }
        }
        #expect(await task.value)
    }

    /// Differences in many blocks of rows: rows by name first, then one entry per block.
    @Test func manyDifferencesAreCounted() async throws {
        let rows = (1...40_000).map { "<row r=\"\($0)\"><c r=\"A\($0)\"><v>1</v></c></row>" }.joined()
        let source = Array(
            (head + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(rows)</sheetData></worksheet>").utf8)
        let copy = Array(String(decoding: source, as: UTF8.self).replacing("<v>1</v>", with: "<v>2</v>").utf8)
        let sheet = Case(
            part: sheetPart, source: source, copy: copy, edit: SheetEdit(), styles: try styles(), related: [])
        let found = try await compareForms(sheet)
        let blocks = (40_000 + SheetForm.blockRows - 1) / SheetForm.blockRows
        let detailed = DeclaredChanges.detailedBlocks
        #expect(found.count == detailed * SheetForm.blockRows + blocks - detailed)
        let report = L2Report(sheetsChecked: 1, differences: found)
        #expect(report.differences.count == 100)
        #expect(report.differenceCount == found.count)
        #expect(!report.passed)
        let decoded = try JSONDecoder().decode(L2Report.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
    }
}

// MARK: - parts

@Suite struct L2PartTests {
    /// The looks of L2 are read by code of its own: the same table as for the visible keys of the module.
    @Test func looksOfAlignments() throws {
        let alignments = [
            "horizontal=\"general\"", "horizontal=\"right\" vertical=\"top\" wrapText=\"1\" indent=\"2\"",
            "textRotation=\"45\"", "horizontal=\"centerContinuous\"", "horizontal=\"fill\"", "horizontal=\"wide\"",
            "textRotation=\"up\"",
        ]
        let bordered = ["", "textRotation=\"0\"", "textRotation=\"45\"", "textRotation=\"90\""]
        let formats =
            alignments.map { "<xf><alignment \($0)/></xf>" }
            + bordered.map { "<xf borderId=\"1\"><alignment \($0)/></xf>" }
        let styles = try styles(
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fills><fill/></fills>"
                + "<borders><border/><border><left style=\"thin\"/></border></borders><cellXfs>"
                + "\(formats.joined())</cellXfs></styleSheet>")
        let looks = formats.indices.map(styles.look)
        #expect(looks[1] == looks[0] && looks[2] == looks[0])
        #expect(looks[5] < 0 && looks[6] < 0)  // unknown
        #expect(looks[8] == looks[7])
        #expect(Set([0, 3, 4, 7, 9, 10].map { looks[$0] }).count == 6)
    }

    /// A module that forgets the range of a formula, or the filters of a pivot table, plans to empty it. Every count
    /// agrees with the plan; the look is the same as well, but the cells wait for values.
    @Test(arguments: ["array", "dataTable", "new", "shared"])
    func aForgottenRangeOfAFormulaIsFound(type: String) async throws {
        let styles = try styles()
        let data = "<row r=\"1\"><c r=\"A1\"><f t=\"\(type)\" ref=\"A1:A3\" si=\"0\">1</f><v>7</v></c></row>"
        func check(_ row: String, _ copy: String, cells: Int64?, lines: Int64?) async throws -> [L2Difference] {
            let edit = SheetEdit(
                basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: []),
                cells: cells.map { CellTrim(expected: CellTrimCounts(cells: $0, rows: $0)) },
                lines: lines.map {
                    LineStyleTrim(
                        input: [],
                        expected: LineStyleCounts(
                            rows: $0, columns: 0, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 0))
                })
            let texts = [row, copy].map {
                Array(
                    (head + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(data)\($0)</sheetData></worksheet>")
                        .utf8)
            }
            return try await XLCoreTests.check(
                Case(part: sheetPart, source: texts[0], copy: texts[1], edit: edit, styles: styles, related: []))
        }
        let isFound = type != "shared"  // its cells have an `f` each: an empty one gets nothing
        let cell = try await check("<row r=\"3\"><c r=\"A3\" s=\"1\"/></row>", "", cells: 1, lines: nil)
        #expect(cell.contains { $0.check == .undeclaredChange } == isFound && cell.isEmpty != isFound)
        let line = try await check(
            "<row r=\"3\" s=\"1\" customFormat=\"1\" ht=\"9\"/>", "<row r=\"3\" ht=\"9\"/>", cells: nil, lines: 1)
        #expect(line.contains { $0.check == .undeclaredChange } == isFound && line.isEmpty != isFound)
        // below the range nothing is protected
        #expect(try await check("<row r=\"4\"><c r=\"A4\" s=\"1\"/></row>", "", cells: 1, lines: nil) == [])
    }

    /// A range that cannot be read: nobody knows which cells wait for values.
    @Test func anUnreadableRangeOfAFormulaIsRefused() async throws {
        let data = "<row r=\"1\"><c r=\"A1\"><f t=\"array\">1</f><v>7</v></c></row>"
        let edit = SheetEdit(
            basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: []),
            cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 1)))
        let source =
            head
            + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(data)<row r=\"3\"><c r=\"A3\" s=\"1\"/></row></sheetData></worksheet>"
        let copy = head + "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(data)</sheetData></worksheet>"
        let found = try await check(
            Case(
                part: sheetPart, source: Array(source.utf8), copy: Array(copy.utf8), edit: edit, styles: styles(),
                related: []))
        #expect(found.map(\.check) == [.unreadable])
    }

    /// Fills 0 and 1 with contents Excel does not respect ([MS-OI29500], 18.8.21 b): each is itself only, and a
    /// module that believes the file is found out though every count agrees with its plan.
    @Test(arguments: [
        // fills, the number of the fill of the empty cell
        (["<patternFill patternType=\"solid\"/>", "<patternFill patternType=\"gray125\"/>"], 2),
        (["<patternFill patternType=\"none\"/>", "<patternFill patternType=\"none\"/>"], 1), (["", ""], 1),
        (["", "<patternFill patternType=\"gray125\"><fgColor rgb=\"FFFF0000\"/></patternFill>"], 1),
    ])
    func reservedFills(first: [String], fill: Int) async throws {
        let fills = (first + [first[0]]).map { "<fill>\($0)</fill>" }.joined()
        let styles = try styles(
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts><font/><font><color rgb=\"FFFF0000\"/></font></fonts>"
                + "<fills>\(fills)</fills>"
                + "<cellXfs><xf/><xf fillId=\"\(fill)\"/><xf fillId=\"0\" fontId=\"1\"/></cellXfs></styleSheet>")
        #expect(styles.look(1) != styles.look(0) && styles.look(1) >= 0)
        #expect(styles.look(2) == styles.look(0))
        let data = "<row r=\"1\"><c r=\"A1\"><v>7</v></c>"
        let edit = SheetEdit(
            basis: SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0, 0], keep: []),
            cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 0)))
        let copy = Array((head + "<sheetData>\(data)</row></sheetData></worksheet>").utf8)
        for (style, expected) in [(1, [L2Difference(part: sheetPart, check: .visibleStyle, row: 1)]), (2, [])] {
            let source = head + "<sheetData>\(data)<c r=\"B1\" s=\"\(style)\"/></row></sheetData></worksheet>"
            let found = try await check(
                Case(part: sheetPart, source: Array(source.utf8), copy: copy, edit: edit, styles: styles, related: []))
            #expect(found == expected, "\(style)")
        }
    }

    /// Two reserved fills of one text are two fills; the usual ones are like any other of their text.
    @Test func looksOfReservedFills() throws {
        func looks(_ fills: [String]) throws -> [Int] {
            let styles = try styles(
                "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fills>"
                    + fills.map { "<fill>\($0)</fill>" }.joined() + "</fills><cellXfs>"
                    + fills.indices.map { "<xf fillId=\"\($0)\"/>" }.joined() + "</cellXfs></styleSheet>")
            return fills.indices.map(styles.look)
        }
        let gray = "<patternFill patternType=\"gray125\"/>"
        let usual = try looks(["<patternFill/>", gray, gray, ""])
        #expect(usual[1] == usual[2] && usual[0] == usual[3] && usual[0] != usual[1])
        let solid = "<patternFill patternType=\"solid\"/>"
        #expect(try Set(looks([solid, solid, solid])).count == 3)
        #expect(try Set(looks(["", gray + gray, gray])).count == 3)
    }

    /// A module that takes `style` for the default format plans to remove such a cell, a row style and a column
    /// style. Every count agrees with the plan, and the change of the look is still found.
    @Test(arguments: [
        "<alignment horizontal=\"fill\"/>", "<alignment horizontal=\"centerContinuous\"/>",
        "<extLst><ext uri=\"u\"/></extLst>", "<alignment new=\"1\"/>", "pivotButton",
    ])
    func aMistakeOfTheModuleAboutAStyleIsFound(content: String) async throws {
        let styles = try styles(
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><cellXfs><xf/>"
                + (content == "pivotButton" ? "<xf pivotButton=\"1\"/>" : "<xf>\(content)</xf>")
                + "</cellXfs></styleSheet>")
        let data = "<row r=\"1\"><c r=\"A1\" s=\"1\"><v>7</v></c>"
        let wrong = SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: [])
        func found(_ source: String, _ copy: String, _ cells: CellTrimCounts?, _ lines: LineStyleCounts?) async throws
            -> [L2Difference]
        {
            let edit = SheetEdit(
                basis: wrong, cells: cells.map { CellTrim(expected: $0) },
                lines: lines.map { LineStyleTrim(input: [], expected: $0) })
            return try await check(
                Case(
                    part: sheetPart, source: Array((head + source + "</worksheet>").utf8),
                    copy: Array((head + copy + "</worksheet>").utf8), edit: edit, styles: styles, related: []))
        }
        let cell = try await found(
            "<sheetData>\(data)<c r=\"B1\" s=\"1\"/></row></sheetData>", "<sheetData>\(data)</row></sheetData>",
            CellTrimCounts(cells: 1, rows: 0), nil)
        #expect(cell == [L2Difference(part: sheetPart, check: .visibleStyle, row: 1)])
        let row = try await found(
            "<sheetData>\(data)</row><row r=\"2\" s=\"1\" customFormat=\"1\" ht=\"9\"/></sheetData>",
            "<sheetData>\(data)</row><row r=\"2\" ht=\"9\"/></sheetData>", nil,
            LineStyleCounts(rows: 1, columns: 0, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 0))
        #expect(row == [L2Difference(part: sheetPart, check: .visibleStyle, row: 2)])
        let column = try await found(
            "<cols><col min=\"2\" max=\"2\" width=\"9\" style=\"1\"/></cols><sheetData>\(data)</row></sheetData>",
            "<cols><col min=\"2\" max=\"2\" width=\"9\"/></cols><sheetData>\(data)</row></sheetData>", nil,
            LineStyleCounts(rows: 0, columns: 1, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 0))
        #expect(column.map(\.check) == [.visibleStyle])
    }

    /// НФТ-3: what the standard does not name may show anything. The names it has are ordinary.
    @Test func looksOfUnknownMarkup() throws {
        func looks(_ fills: String, _ borders: String, _ formats: [String]) throws -> [Int] {
            let styles = try styles(
                "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:v=\"urn:any\"><fills>"
                    + "<fill/>\(fills)</fills><borders><border/>\(borders)</borders><cellXfs><xf/>"
                    + "\(formats.joined())</cellXfs></styleSheet>")
            return (0...formats.count).map(styles.look)
        }
        let ordinary = try looks(
            "", "",
            [
                "<xf numFmtId=\"1\" fontId=\"1\" xfId=\"1\" quotePrefix=\"1\" pivotButton=\"0\"/>",
                "<xf applyNumberFormat=\"1\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\" "
                    + "applyProtection=\"1\" xmlns:w=\"urn:w\"/>",
                "<xf><alignment readingOrder=\"1\"/><protection/></xf>",
            ])
        #expect(Set(ordinary).count == 1)
        let unknown = [
            "<xf new=\"1\"/>", "<xf v:fillId=\"0\"/>", "<xf><extLst/></xf>", "<xf><alignment new=\"1\"/></xf>",
            "<xf><alignment><extLst/></alignment></xf>", "<xf><protection new=\"1\"/></xf>", "<xf><v:any/></xf>",
        ]
        let found = try looks("", "", unknown)
        #expect(found.dropFirst().allSatisfy { $0 < 0 } && Set(found).count == unknown.count + 1)
        for fill in [
            "<fill new=\"1\"/>", "<fill><patternFill patternType=\"none\" new=\"1\"/></fill>", "<fill><extLst/></fill>",
            "<fill><patternFill patternType=\"none\"><bgColor new=\"1\"/></patternFill></fill>",
        ] {
            let found = try looks(fill + fill, "", ["<xf fillId=\"1\"/>", "<xf fillId=\"2\"/>", "<xf fillId=\"1\"/>"])
            #expect(Set(found).count == 3 && found[1] == found[3], "\(fill)")
        }
        for border in ["<border new=\"1\"/>", "<border><left new=\"1\"/></border>", "<border><extLst/></border>"] {
            let found = try looks(
                "", border + border, ["<xf borderId=\"1\"/>", "<xf borderId=\"2\"/>", "<xf borderId=\"1\"/>"])
            #expect(Set(found).count == 3 && found[1] == found[3], "\(border)")
        }
    }

    @Test func looksOfStyles() throws {
        let styles = try styles()
        #expect(styles.look(1) == styles.look(0))
        #expect(styles.look(2) == styles.look(0))
        let visible = [3, 4, 5, 6, 7, 8].map(styles.look)
        #expect(Set(visible + [styles.look(0)]).count == 7)
        #expect(styles.look(7) < 0 && styles.look(8) < 0)  // no such fill, no such format
        #expect(L2Styles.none.look(0) >= 0 && L2Styles.none.look(1) < 0)
    }

    /// The order of attributes, quotes and an explicit end tag do not make another fill.
    @Test func equalFillsAreOneLook() throws {
        func fill(_ text: String) -> String { "<fill>\(text)</fill>" }
        let text =
            "<x:styleSheet xmlns:x=\"http://purl.oclc.org/ooxml/spreadsheetml/main\"><x:fills>"
            + "<x:fill/><x:fill><x:patternFill patternType='gray125'/></x:fill>"  // 0 and 1 are Excel's own
            + "<x:fill><x:patternFill patternType='solid'><x:fgColor rgb='FF00FF00' tint='0'/></x:patternFill></x:fill>"
            + "<x:fill>\n<x:patternFill patternType=\"solid\"><x:fgColor tint=\"0\" rgb=\"FF00FF00\"></x:fgColor>"
            + "</x:patternFill></x:fill><x:fill><x:patternFill><x:fgColor/></x:patternFill></x:fill>"
            + "<x:fill><x:patternFill/></x:fill><x:fill><x:gradientFill/></x:fill></x:fills><x:cellXfs>"
            + (2..<7).map { "<x:xf fillId='\($0)'/>" }.joined() + "</x:cellXfs></x:styleSheet>"
        let styles = try styles(text)
        #expect(styles.look(0) == styles.look(1))
        #expect(Set([0, 2, 3, 4].map(styles.look)).count == 4)
    }

    @Test(arguments: [
        "<a/>", stylesXML.replacing("<fill><patternFill patternType=\"gray125\"/></fill>", with: "<other/>"),
        stylesXML.replacing("<borders", with: "<fills/><borders"), String(stylesXML.dropLast(3)),
    ])
    func unclearStylesAreRefused(text: String) {
        #expect(throws: PartReadError.self) { try styles(text) }
    }

    @Test func references() {
        func parse(_ text: String) -> [CellArea]? { L2Reference.areas(Array(text.utf8)) }
        #expect(
            parse("$B$3:A1 d4")
                == [
                    CellArea(firstRow: 1, firstColumn: 1, lastRow: 3, lastColumn: 2),
                    CellArea(firstRow: 4, firstColumn: 4, lastRow: 4, lastColumn: 4),
                ])
        #expect(parse("XFD:C") == [CellArea(firstRow: 1, firstColumn: 3, lastRow: 1_048_576, lastColumn: 16_384)])
        #expect(parse("7:5") == [CellArea(firstRow: 5, firstColumn: 1, lastRow: 7, lastColumn: 16_384)])
        #expect(parse("") == [])
        for text in ["A", "5", "A0", "XFE1", "A1048577", "A1:", ":A1", "A1:B2:C3", "#REF!", "S!A1", "A1:B", "A1B"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func areasRowByRow() {
        var cursor = L2AreaCursor(["B2:C4", "D3:D3", "A9:A9", "F1:F20"].compactMap(area))
        var seen: [Int: [ClosedRange<Int>]] = [:]
        for row in [1, 2, 3, 4, 5, 9, 21] {
            cursor.move(to: row)
            let covered = (1...16_384).filter { cursor.covers($0) }
            seen[row] = covered.reduce(into: []) { ranges, column in
                if let last = ranges.last, last.upperBound == column - 1 {
                    ranges[ranges.count - 1] = last.lowerBound...column
                } else {
                    ranges.append(column...column)
                }
            }
            #expect(cursor.isEmpty == covered.isEmpty)
        }
        #expect(
            seen == [
                1: [6...6], 2: [2...3, 6...6], 3: [2...4, 6...6], 4: [2...3, 6...6], 5: [6...6], 9: [1...1, 6...6],
                21: [],
            ])
    }

    /// Areas with a common start, each a row longer than the one before: every row ends one. The columns written are
    /// counted, not the time.
    @Test func overlappingAreasCostTheirWidthOnce() {
        let count = 50_000
        var cursor = L2AreaCursor(
            (1...count).map { CellArea(firstRow: 1, firstColumn: 2, lastRow: $0, lastColumn: 2 + $0 % 3) })
        for row in 1...count {
            cursor.move(to: row)
            if row % 5_000 == 0 { #expect(cursor.covers(2) && !cursor.covers(1) && !cursor.covers(5)) }
        }
        #expect(cursor.steps == (1...count).reduce(0) { $0 + 1 + $1 % 3 })
        cursor.move(to: count + 1)
        #expect(cursor.isEmpty && !cursor.covers(2))
    }

    /// Areas as wide as the sheet are written by blocks of columns.
    @Test func wideAreasCostNoMoreThanNarrowOnes() {
        let count = 50_000
        var cursor = L2AreaCursor(
            (1...count).map { CellArea(firstRow: 1, firstColumn: 2, lastRow: $0, lastColumn: 16_383) })
        for row in 1...count {
            cursor.move(to: row)
            if row % 5_000 == 0 {
                #expect([2, 127, 128, 8_000, 16_383].allSatisfy(cursor.covers))
                #expect(!cursor.covers(1) && !cursor.covers(16_384))
            }
        }
        #expect(cursor.steps <= count * 384)
    }

    /// Against a check of every area, across the edges of the blocks; the cover of the cutter with all areas written
    /// out, some or none.
    @Test func randomWideAreas() {
        var numbers = SystemRandomNumberGenerator()
        let columns = [1, 2, 126, 127, 128, 129, 255, 256, 257, 300, 16_255, 16_256, 16_383, 16_384]
        for _ in 0..<200 {
            let areas = (0..<Int.random(in: 0...12, using: &numbers)).map { _ in
                let row = Int.random(in: 1...12, using: &numbers)
                let ends = [columns, columns].map { $0.randomElement(using: &numbers) ?? 1 }.sorted()
                return CellArea(
                    firstRow: row, firstColumn: ends[0], lastRow: row + Int.random(in: 0...9, using: &numbers),
                    lastColumn: ends[1])
            }.sorted()
            var cursor = L2AreaCursor(areas)
            var covers = [AreaCover.columnLimit, 20_000, 0].map { AreaCover(count: 16_385, columnLimit: $0) }
            var next = 0
            for row in 1...22 {
                cursor.move(to: row)
                while next < areas.count, areas[next].firstRow <= row {
                    let area = areas[next]
                    for index in covers.indices {
                        covers[index].cover(
                            area.firstColumn...area.lastColumn, from: row, to: area.lastRow, code: UInt8(next))
                    }
                    next += 1
                }
                for column in columns {
                    let here = areas.indices.filter {
                        areas[$0].firstRow <= row && row <= areas[$0].lastRow && areas[$0].firstColumn <= column
                            && column <= areas[$0].lastColumn
                    }
                    #expect(cursor.covers(column) == !here.isEmpty, "\(areas) \(row) \(column)")
                    for cover in covers {
                        let code = cover.code(at: column, row: row).map(Int.init)
                        #expect(code.map(here.contains) ?? here.isEmpty, "\(areas) \(row) \(column)")
                    }
                }
            }
        }
    }

    @Test func freeColumnsAreGivenOnce() {
        var free = FreeColumns(count: 21)
        var given: [Int] = []
        for range in [5...7, 6...10, 5...10, 1...20, 1...20] { free.take(range) { given.append($0) } }
        #expect(given == [5, 6, 7, 8, 9, 10, 1, 2, 3, 4] + Array(11...20))
    }

    /// The same by a check against every area, for areas of any shape.
    @Test func randomAreasRowByRow() {
        var numbers = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let areas = (0..<Int.random(in: 0...12, using: &numbers)).map { _ in
                let row = Int.random(in: 1...12, using: &numbers)
                let column = Int.random(in: 1...8, using: &numbers)
                return CellArea(
                    firstRow: row, firstColumn: column, lastRow: row + Int.random(in: 0...9, using: &numbers),
                    lastColumn: column + Int.random(in: 0...4, using: &numbers))
            }
            var cursor = L2AreaCursor(areas)
            for row in (1...22).filter({ _ in Bool.random(using: &numbers) }) {
                cursor.move(to: row)
                let here = areas.filter { $0.firstRow <= row && row <= $0.lastRow }
                #expect(cursor.isEmpty == here.isEmpty, "\(areas) \(row)")
                for column in 1...14 {
                    let isCovered = here.contains { $0.firstColumn <= column && column <= $0.lastColumn }
                    #expect(cursor.covers(column) == isCovered, "\(areas) \(row) \(column)")
                }
            }
        }
    }

    @Test func aReportThatHidesDifferencesIsNotDecoded() {
        let json =
            "{\"sheetsChecked\":1,\"differenceCount\":0,\"differences\":[{\"part\":\"/a\",\"check\":\"content\"}]}"
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(L2Report.self, from: Data(json.utf8)) }
    }
}

// MARK: - speed

/// `XLOPT_L2_BENCH=<MiB>` in a release build: a sheet with a tail of empty cells, both versions, wall time and the
/// growth of the resident memory above the bytes themselves.
@Suite struct L2SpeedTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_L2_BENCH"] != nil))
    func aLargeSheet() async throws {
        let megabytes = ProcessInfo.processInfo.environment["XLOPT_L2_BENCH"].flatMap(Int.init) ?? 100
        for share in [0, 10] {  // empty cells beyond the data per row of ten with values
            let sheet = try large(bytes: megabytes << 20, tail: share)
            let peak = Mutex(residentBytes())
            let before = peak.withLock { $0 }
            let watch = Task.detached {
                while !Task.isCancelled {
                    let now = residentBytes()
                    peak.withLock { $0 = max($0, now) }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            let clock = ContinuousClock()
            var found: [L2Difference] = []
            let time = try await clock.measure { found = try await check(sheet) }
            watch.cancel()
            let growth = peak.withLock { $0 } - before
            print(
                "L2 bench: source \(sheet.source.count >> 20) MiB, copy \(sheet.copy.count >> 20) MiB, \(time), "
                    + "+\(growth >> 20) MiB")
            #expect(found == [])
        }
    }

    private func large(bytes: Int, tail: Int) throws -> Case {
        var source = Array((head + "<sheetData>").utf8)
        var copy = source
        var row = 0
        var cells: Int64 = 0
        source.reserveCapacity(bytes + 4_096)
        while source.count < bytes {
            row += 1
            var kept = "<row r=\"\(row)\" spans=\"1:20\" ht=\"15\">"
            for column in 1...10 { kept += "<c r=\"\(columnName(column))\(row)\" s=\"1\"><v>\(row * column)</v></c>" }
            var gone = ""
            for column in 0..<tail { gone += "<c r=\"\(columnName(11 + column))\(row)\" s=\"\(column % 2)\"/>" }
            cells += Int64(tail)
            source += (kept + gone + "</row>").utf8
            copy += (kept + "</row>").utf8
        }
        let end = Array("</sheetData></worksheet>".utf8)
        let edit = SheetEdit(
            basis: SheetBasis(
                boundary: DataBoundary(maxRow: row, maxColumn: 10), styleClasses: [0, 0, 0], keep: []),
            cells: CellTrim(expected: CellTrimCounts(cells: cells, rows: 0)))
        return Case(
            part: sheetPart, source: source + end, copy: copy + end, edit: edit, styles: try styles(), related: [])
    }
}

private func residentBytes() -> Int {
    #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.resident_size) : 0
    #else
        return 0
    #endif
}
