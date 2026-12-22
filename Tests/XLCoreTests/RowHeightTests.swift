import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

/// Empty cells, row styles and column styles hold up the rows by their fonts (RANGE-001 §2.3a). Random sheets are cut
/// and compared with a model that knows nothing of the plan.
@Suite struct RowHeightTests {
    /// Fonts of `cellXfs`: Normal, smaller, larger, much larger, another name, bold, two that cannot be told.
    private static let fonts = [
        "<sz val=\"11\"/><name val=\"A\"/>", "<name val=\"A\"/><sz val=\"8\"/><color rgb=\"FFFF0000\"/>",
        "<sz val=\"20\"/><name val=\"A\"/>", "<sz val=\"28\"/><name val=\"A\"/>", "<sz val=\"11\"/><name val=\"B\"/>",
        "<b/><sz val=\"11\"/><name val=\"A\"/>", "<sz val=\"8\"/><name val=\"A\"/><any/>",
        "<b val=\"maybe\"/><sz val=\"8\"/><name val=\"A\"/>",
    ]
    private static let plan: [StyleFont] = [
        .quiet, .quiet, StyleFont(face: 1, size: 2000), StyleFont(face: 1, size: 2800), StyleFont(face: 2, size: 1100),
        StyleFont(face: 3, size: 1100), .unknown, .unknown,
    ]
    private static let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")

    private static func styles() throws -> L2Styles {
        let fonts = fonts.map { "<font>\($0)</font>" }.joined()
        let formats = Self.fonts.indices.map { "<xf fontId=\"\($0)\"/>" }.joined()
        let text =
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>\(fonts)</fonts>"
            + "<cellStyleXfs><xf fontId=\"0\"/></cellStyleXfs><cellXfs>\(formats)</cellXfs>"
            + "<cellStyles><cellStyle name=\"n\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
        return try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
    }

    @Test func fontsOfTheStyles() throws {
        let styles = try Self.styles()
        let lines = Self.fonts.indices.map(styles.line)
        #expect(lines[0] == 0 && lines[1] == 0)
        #expect(lines[2...5].allSatisfy { $0 > 0 } && Set(lines[2...5]).count == 4)
        #expect(lines[6] < 0 && lines[7] < 0 && lines[6] != lines[7])
        // a smaller size of a face counts for nothing beside a larger one
        #expect(styles.height(of: [0, lines[3], lines[2]]) == styles.height(of: [lines[3]]))
        #expect(styles.height(of: [lines[2]]) != styles.height(of: [lines[3]]))
        #expect(styles.height(of: [lines[4], lines[3]]) != styles.height(of: [lines[3]]))
    }

    /// A row remembers a bounded number of faces and a sheet a bounded number of column fonts; past them the answer
    /// is the careful one.
    @Test func manyFonts() async throws {
        let count = 1_500
        let fonts = (0..<count).map { "<font><sz val=\"11\"/><name val=\"N\($0)\"/></font>" }.joined()
        let formats = (0..<count).map { "<xf fontId=\"\($0)\"/>" }.joined()
        let styles = try L2Styles.read(
            MemoryByteSource(
                Array(
                    ("<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>"
                        + "\(fonts)</fonts><cellXfs>\(formats)</cellXfs></styleSheet>").utf8)), limits: ReadLimits())
        let plan = [StyleFont.quiet] + (1..<count).map { StyleFont(face: UInt32($0), size: 1100) }
        // every font twice in one row: the second goes only for the first 64
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
        let names = letters.flatMap { first in letters.map { first + $0 } }
        let cells = (0..<200).map { "<c r=\"\(names[$0])5\" s=\"\($0 % 100 + 1)\"/>" }.joined()
        let source = Self.sheet(
            [(1, 0)], fixed: false, "<row r=\"2\"><c r=\"B2\"><v>1</v></c></row><row r=\"5\">\(cells)</row>")
        let (edit, copy) = try Self.cut(source, fonts: plan)
        #expect(edit.cells?.expected.cells == 64)
        func check(_ source: [UInt8], _ copy: [UInt8], _ edit: SheetEdit) async throws -> [L2Difference] {
            try await DeclaredChanges.check(
                Self.part, source: memory(source), copy: memory(copy), sourceStyles: styles, copyStyles: styles,
                related: L2Related(), edit: edit, limits: ReadLimits())
        }
        #expect(try await check(source, copy, edit) == [])

        let columns = Self.sheet((1..<count).map { ($0, $0) }, fixed: false, "<row r=\"1\"/>")
        #expect(try await check(columns, columns, SheetEdit()).map(\.check) == [.unreadable])
    }

    private struct Row {
        let number: Int
        var style: Int?
        var attributes = ""
        var isFixed = false
        var cells: [(column: Int, style: Int, hasContent: Bool)] = []

        var text: String {
            let style = style.map { " s=\"\($0)\" customFormat=\"1\"" } ?? ""
            let cells = cells.map { cell in
                let name = String(UnicodeScalar(UInt8(64 + cell.column))) + String(number)
                return "<c r=\"\(name)\" s=\"\(cell.style)\"\(cell.hasContent ? "><v>1</v></c>" : "/>")"
            }
            return "<row r=\"\(number)\"\(style)\(attributes)>\(cells.joined())</row>"
        }
    }

    private static func sheet(_ columns: [(column: Int, style: Int)], fixed: Bool, _ rows: String) -> [UInt8] {
        let cols = columns.map { "<col min=\"\($0.column)\" max=\"\($0.column)\" width=\"9\" style=\"\($0.style)\"/>" }
        return Array(
            ("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
                + "<sheetFormatPr defaultRowHeight=\"15\"\(fixed ? " customHeight=\"1\"" : "")/><cols>\(cols.joined())"
                + "</cols><sheetData>\(rows)</sheetData></worksheet>").utf8)
    }

    /// The largest size of each face that a row of `text` holds, by row number; key 0: the columns alone.
    private static func heights(of text: String, fixed: Bool) throws -> [Int: [Int: Int]] {
        func values(_ pattern: String, _ text: Substring) throws -> [[String]] {
            try text.matches(of: Regex(pattern)).map { match in
                match.output.dropFirst().map { $0.substring.map(String.init) ?? "" }
            }
        }
        var columns: [String: Int] = [:]
        for column in try values("<col min=\"([0-9]+)\"[^>]*?(?: style=\"([0-9])\")?/>", text[...]) {
            columns[String(UnicodeScalar(UInt8(64 + (Int(column[0]) ?? 0))))] = Int(column[1]) ?? 0
        }
        func height(_ styles: [Int]) -> [Int: Int] {
            // face by style, unknown ones are faces of their own
            let faces = [0, 0, 1, 1, 2, 3, 4, 5]
            let sizes = [0, 0, 20, 28, 1, 1, 1, 1]
            return Dictionary(styles.filter { $0 > 1 }.map { (faces[$0], sizes[$0]) }, uniquingKeysWith: max)
        }
        var result = [0: height(Array(columns.values))]
        for row in try values("<row r=\"([0-9]+)\"([^>]*)(?:/>|>(.*?)</row>)", text[...]) {
            let number = try #require(Int(row[0]))
            let isFixed = row[1].contains(" ht=") ? row[1].contains("customHeight=\"1\"") : fixed
            if isFixed {
                result[number] = [-1: 0]
                continue
            }
            var styles: [Int] = []
            var open = columns
            for cell in try values("<c r=\"([A-Z])[0-9]+\" s=\"([0-9])\"", row[2][...]) {
                styles.append(Int(cell[1]) ?? 0)
                open[cell[0]] = nil
            }
            let style = try values(" s=\"([0-9])\"", row[1][...]).first.flatMap { Int($0[0]) }
            result[number] = height(styles + (style.map { [$0] } ?? Array(open.values)))
        }
        return result
    }

    private static func cut(_ source: [UInt8], fonts: [StyleFont]) throws -> (edit: SheetEdit, copy: [UInt8]) {
        let basis = SheetBasis(
            boundary: DataBoundary(maxRow: 2, maxColumn: 2), styleClasses: fonts.map { _ in 0 }, fonts: fonts, keep: [])
        let tally = try SheetCutter.count(
            basis: basis, input: [], in: MemoryByteSource(source), limits: ReadLimits())
        let edit = SheetEdit(
            basis: basis, cells: CellTrim(expected: tally.cellCounts),
            lines: LineStyleTrim(input: [], expected: tally.lineCounts))
        let found = try SheetCutter.locate(edit, in: MemoryByteSource(source), limits: ReadLimits())
        let patched = PatchedSource(MemoryByteSource(source), patches: found.patches)
        var copy = [UInt8](repeating: 0, count: source.count)
        var filled = 0
        while true {
            let count = try copy[filled...].withUnsafeMutableBytes { try patched.read(into: $0) }
            if count == 0 { return (edit, Array(copy[..<filled])) }
            filled += count
        }
    }

    @Test func randomRowsStayAsHighAsTheyAre() async throws {
        var numbers = SeededNumbers(state: 20_261_222)
        let styles = try Self.styles()
        var (cells, changed, columns) = (Int64(0), 0, 0)
        for round in 0..<600 {
            let looks = (3...8).compactMap { column -> (column: Int, style: Int)? in
                Int.random(in: 0..<4, using: &numbers) == 0
                    ? (column, Int.random(in: 0..<Self.fonts.count, using: &numbers)) : nil
            }
            let isFixed = Int.random(in: 0..<8, using: &numbers) == 0
            var rows = ""
            for number in 1...9 {
                var row = Row(number: number)
                if Int.random(in: 0..<4, using: &numbers) == 0 {
                    row.style = Int.random(in: 0..<Self.fonts.count, using: &numbers)
                }
                row.attributes =
                    ["", "", "", " ht=\"30\"", " ht=\"30\" customHeight=\"1\"", " customHeight=\"1\""]
                    .randomElement(using: &numbers) ?? ""
                for column in 1...9 where number <= 2 && column <= 2 || Bool.random(using: &numbers) {
                    let style = Int.random(in: 0..<Self.fonts.count, using: &numbers)
                    row.cells.append((column, style, number <= 2 && column <= 2))
                }
                rows += row.text
            }
            let source = Self.sheet(looks, fixed: isFixed, rows)
            let before = try Self.heights(of: String(decoding: source, as: UTF8.self), fixed: isFixed)
            func compare(_ fonts: [StyleFont]) async throws -> (rows: [Int], columns: Bool, found: [L2Difference]) {
                let (edit, copy) = try Self.cut(source, fonts: fonts)
                let after = try Self.heights(of: String(decoding: copy, as: UTF8.self), fixed: isFixed)
                let bare = isFixed ? [-1: 0] : after[0]
                let found = try await DeclaredChanges.check(
                    Self.part, source: memory(source), copy: memory(copy), sourceStyles: styles, copyStyles: styles,
                    related: L2Related(), edit: edit, limits: ReadLimits())
                cells += edit.cells?.expected.cells ?? 0
                return ((1...9).filter { before[$0] != after[$0] ?? bare }, before[0] != after[0], found)
            }
            let honest = try await compare(Self.plan)
            #expect(honest.rows.isEmpty && !honest.columns && honest.found.isEmpty, "\(round): \(honest)")
            // a plan that takes every font for the one of the Normal style
            let wrong = try await compare(Self.plan.map { _ in .quiet })
            if wrong.columns {
                #expect(!wrong.found.isEmpty, "\(round)")
                columns += 1
            } else {
                #expect(wrong.found.map(\.row) == wrong.rows, "\(round)")
                #expect(wrong.found.allSatisfy { $0.check == .rowAttributes }, "\(round)")
                changed += wrong.rows.count
            }
        }
        #expect(cells > 10_000 && changed > 500 && columns > 100, "\(cells) \(changed) \(columns)")
    }
}

/// SplitMix64: the same sheets on every run.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
