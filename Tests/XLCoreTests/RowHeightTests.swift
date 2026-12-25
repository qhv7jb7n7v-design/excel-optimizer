import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

/// Empty cells, row styles and column styles hold up the rows by their fonts (RANGE-001 §2.3a). Random sheets are cut
/// and compared with a model that knows nothing of the plan.
@Suite struct RowHeightTests {
    /// Fonts of `cellXfs`: Normal, smaller, larger, much larger, another name, bold, two that cannot be told, much
    /// larger and turned, larger and wrapped.
    private static let fonts = [
        "<sz val=\"11\"/><name val=\"A\"/>", "<name val=\"A\"/><sz val=\"8\"/><color rgb=\"FFFF0000\"/>",
        "<sz val=\"20\"/><name val=\"A\"/>", "<sz val=\"28\"/><name val=\"A\"/>", "<sz val=\"11\"/><name val=\"B\"/>",
        "<b/><sz val=\"11\"/><name val=\"A\"/>", "<sz val=\"8\"/><name val=\"A\"/><any/>",
        "<b val=\"maybe\"/><sz val=\"8\"/><name val=\"A\"/>", "<sz val=\"28\"/><name val=\"A\"/>",
        "<sz val=\"20\"/><name val=\"A\"/>",
    ]
    private static let plan: [StyleFont] = [
        .quiet, .lower(800), StyleFont(face: 0, size: 2000), StyleFont(face: 0, size: 2800),
        StyleFont(face: 2, size: 1100),
        StyleFont(face: 3, size: 1100), .unknown, .unknown,
        StyleFont(face: 4, size: 2800, manner: 1), StyleFont(face: 0, size: 2000, manner: 2),
    ]
    private static let alignments = [8: "textRotation=\"90\"", 9: "wrapText=\"1\""]
    private static let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")

    private static func styles() throws -> L2Styles {
        let fonts = fonts.map { "<font>\($0)</font>" }.joined()
        let formats = Self.fonts.indices.map { index in
            let alignment = alignments[index].map { "<alignment \($0)/>" } ?? ""
            return "<xf fontId=\"\(index)\">\(alignment)</xf>"
        }.joined()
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
        func height(_ cells: [L2Styles.Line]) -> [UInt8] {
            var heights = L2RowHeights(styles)
            _ = heights.finishColumns()
            heights.startRow(isFixed: false, line: nil)
            for line in cells { heights.add(cell: line, isAside: false, isEmpty: true, slot: nil) }
            return heights.endRow()
        }
        #expect(height([0]) == [])
        // a smaller size of a face counts for nothing beside a larger one
        #expect(height([0, lines[3], lines[2]]) == height([lines[3]]))
        #expect(height([lines[2]]) != height([lines[3]]))
        #expect(height([lines[4], lines[3]]) != height([lines[3]]))
        #expect(height([lines[6]]) != height([lines[7]]) && height([lines[6]]) != [])
    }

    /// A row remembers a bounded number of faces; past them its cells stay.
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
        #expect(try await check(columns, columns, SheetEdit()) == [])
    }

    /// The names of the fonts are not in the form of a row, and a very long one makes the font unknown: what a row
    /// takes does not grow with them.
    @Test func aRowTakesFewBytes() throws {
        func styles(nameLength: Int) throws -> L2Styles {
            let names = (0..<40).map { String(repeating: "n", count: nameLength - 2) + String(10 + $0) }
            let fonts = names.map { "<font><sz val=\"11\"/><name val=\"\($0)\"/></font>" }.joined()
            let formats = names.indices.map { "<xf fontId=\"\($0)\"/>" }.joined()
            let text =
                "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>\(fonts)</fonts>"
                + "<cellXfs>\(formats)</cellXfs></styleSheet>"
            return try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
        }
        for (length, isKnown) in [(10, true), (255, true), (256, false), (50_000, false)] {
            let styles = try styles(nameLength: length)
            #expect((1..<40).allSatisfy { (styles.line($0) > 0) == isKnown }, "\(length)")
            var heights = L2RowHeights(styles)
            _ = heights.finishColumns()
            heights.startRow(isFixed: false, line: nil)
            for index in 1..<40 {
                heights.add(cell: styles.line(index), isAside: false, isEmpty: true, slot: nil)
            }
            let bytes = heights.endRow()
            #expect(bytes.count > 39 && bytes.count <= 1 + 39 * 25, "\(length)")
        }
    }

    /// Nor does it grow with an alignment nobody knows. Equal ones stay equal, others differ.
    @Test func aRowTakesFewBytesOfAnAlignment() throws {
        func rows(_ values: [String]) throws -> [[UInt8]] {
            let formats = values.map { "<xf fontId=\"1\"><alignment vertical=\"\($0)\"/></xf>" }.joined()
            let text =
                "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts><font>"
                + "<sz val=\"11\"/><name val=\"A\"/></font><font><sz val=\"20\"/><name val=\"A\"/></font></fonts>"
                + "<cellXfs><xf/>\(formats)</cellXfs></styleSheet>"
            let styles = try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
            return values.indices.map { index in
                var heights = L2RowHeights(styles)
                _ = heights.finishColumns()
                heights.startRow(isFixed: false, line: nil)
                heights.add(cell: styles.line(index + 1), isAside: false, isEmpty: true, slot: nil)
                return heights.endRow()
            }
        }
        let long = String(repeating: "q", count: 100_000)
        let found = try rows([long, long, long + "r", "justify", "distributed", "center"])
        #expect(found.allSatisfy { !$0.isEmpty && $0.count < 120 }, "\(found.map(\.count))")
        #expect(found[0] == found[1] && Set(found).count == 5)
        #expect(try rows([long])[0] == found[0])
    }

    /// Many fonts of columns: a row costs what its own cells cost. The steps are counted, not the time.
    @Test func rowsDoNotPayForTheColumns() throws {
        let count = 1_000
        let fonts = (0..<count).map { "<font><sz val=\"11\"/><name val=\"N\($0)\"/></font>" }.joined()
        let formats = (0..<count).map { "<xf fontId=\"\($0)\"/>" }.joined()
        let text =
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>\(fonts)</fonts>"
            + "<cellXfs>\(formats)</cellXfs></styleSheet>"
        let styles = try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
        var heights = L2RowHeights(styles)
        let slots = (1..<count).map { heights.add(columns: 1, line: styles.line($0)) }
        #expect(!heights.finishColumns().isEmpty)
        let rows = 5_000
        for row in 0..<rows {
            let style = row % 3 == 0 ? styles.line(1 + row % 999) : nil
            heights.startRow(isFixed: false, line: style)
            // covers two columns, each time others
            for index in [row % 999, (row * 7 + 1) % 999] {
                heights.add(cell: 0, isAside: false, isEmpty: true, slot: slots[index])
            }
            #expect(!heights.endRow().isEmpty)
        }
        #expect(heights.steps <= rows * 8, "\(heights.steps)")
    }

    /// 10.005 and 10.009 points are one size for the plan and for the check.
    @Test func sizesAreRoundedAlike() throws {
        let sizes = ["10", "10.001", "10.005", "10.009", "10.01", "10.02"]
        let fonts = sizes.map { "<font><sz val=\"\($0)\"/><name val=\"A\"/></font>" }.joined()
        let formats = sizes.indices.map { "<xf fontId=\"\($0)\"/>" }.joined()
        let text =
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>\(fonts)</fonts>"
            + "<cellXfs>\(formats)</cellXfs></styleSheet>"
        let styles = try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
        let lines = sizes.indices.map(styles.line)
        #expect(lines[0] == 0 && lines[1] > 0 && Set(lines[1...4]).count == 1 && lines[5] != lines[4])
        #expect(styles.size(of: lines[5]) == 1_002)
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

    private static func sheet(
        _ columns: [(column: Int, style: Int)], others: Int? = nil, fixed: Bool, _ rows: String,
        merged: [CellArea] = []
    ) -> [UInt8] {
        let merges = merged.map { area in
            let first = String(UnicodeScalar(UInt8(64 + area.firstColumn))) + String(area.firstRow)
            let last = String(UnicodeScalar(UInt8(64 + area.lastColumn))) + String(area.lastRow)
            return "<mergeCell ref=\"\(first):\(last)\"/>"
        }
        let after = merges.isEmpty ? "" : "<mergeCells>" + merges.joined() + "</mergeCells>"
        var cols = columns.map { "<col min=\"\($0.column)\" max=\"\($0.column)\" width=\"9\" style=\"\($0.style)\"/>" }
        if let others { cols.append("<col min=\"10\" max=\"16384\" width=\"9\" style=\"\(others)\"/>") }
        return Array(
            ("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
                + "<sheetFormatPr defaultRowHeight=\"15\"\(fixed ? " customHeight=\"1\"" : "")/><cols>\(cols.joined())"
                + "</cols><sheetData>\(rows)</sheetData>\(after)</worksheet>").utf8)
    }

    /// The largest size of each face that a row of `text` holds, by row number; key 0: the columns alone.
    /// Excel does not measure a row by cells merged over rows.
    private static func heights(of text: String, fixed: Bool, merged: [CellArea] = []) throws -> [Int: [Int: Int]] {
        func values(_ pattern: String, _ text: Substring) throws -> [[String]] {
            try text.matches(of: Regex(pattern)).map { match in
                match.output.dropFirst().map { $0.substring.map(String.init) ?? "" }
            }
        }
        // one of the columns no cell stands in
        var columns: [String: Int] = ["others": 0]
        for name in "ABCDEFGHI" { columns[String(name)] = 0 }
        for column in try values("<col min=\"([0-9]+)\"[^>]*?(?: style=\"([0-9])\")?/>", text[...]) {
            let first = Int(column[0]) ?? 0
            let name = first > 9 ? "others" : String(UnicodeScalar(UInt8(64 + first)))
            columns[name] = Int(column[1]) ?? 0
        }
        // the largest size of each face; and the places that hold up nothing, where the row is lower than they ask
        func height(_ styles: [Int], content: [Int] = [], merged: [Int] = []) -> [Int: Int] {
            // face by style, unknown ones are faces of their own
            let faces = [0, 0, 1, 1, 2, 3, 4, 5, 6, 1]
            let sizes = [0, 0, 20, 28, 1, 1, 1, 1, 28, 20]
            var result = Dictionary(
                (styles + content).filter { (2...7).contains($0) }.map { (faces[$0], sizes[$0]) }, uniquingKeysWith: max
            )
            let held = result
            for (kind, places) in [styles.filter { $0 > 7 }, content.filter { $0 > 7 }, merged].enumerated() {
                for style in places where style > 1 {
                    let isUnknown = style == 6 || style == 7
                    if isUnknown || held[faces[style], default: 0] < sizes[style] {
                        result[1_000 + style * 10 + kind] = 1
                    }
                }
            }
            // the base font, a smaller one if nothing has it, or nothing of that face
            result[2_000] = (styles + content).map { [11, 8, 11, 11][safe: $0] ?? 0 }.max() ?? 0
            return result
        }
        // `customHeight` of the sheet is the height of the rows without cells, and like none of the others; whether it
        // counts for a row with nothing but a style is not known
        var result = [0: height(Array(columns.values))]
        if fixed { result[-2] = [-2: 0] }
        // a larger font of another column may hide them now and leave them bare in a row that covers it
        result[-1] = Dictionary(columns.values.filter { $0 > 7 }.map { ($0, 1) }, uniquingKeysWith: max)
        for row in try values("<row r=\"([0-9]+)\"([^>]*)(?:/>|>(.*?)</row>)", text[...]) {
            let number = try #require(Int(row[0]))
            let isFixed = row[1].contains(" ht=") && row[1].contains("customHeight=\"1\"")
            if isFixed {
                result[number] = [-1: 0]
                continue
            }
            var styles: [Int] = []
            var aside: [Int] = []
            var open = columns
            var content: [Int] = []
            for cell in try values("<c r=\"([A-Z])[0-9]+\" s=\"([0-9])\"(/?)", row[2][...]) {
                let column = Int(cell[0].utf8.first ?? 64) - 64
                let isMerged = merged.contains {
                    $0.firstRow < $0.lastRow && ($0.firstRow...$0.lastRow).contains(number)
                        && ($0.firstColumn...$0.lastColumn).contains(column)
                }
                let own = Int(cell[1]) ?? 0
                if isMerged {
                    aside.append(own)
                } else if cell[2] == "/" {
                    styles.append(own)
                } else {
                    content.append(own)
                }
                open[cell[0]] = nil
            }
            let style = try values(" s=\"([0-9])\"", row[1][...]).first.flatMap { Int($0[0]) }
            result[number] = height(
                styles + (style.map { [$0] } ?? Array(open.values)), content: content, merged: aside)
            if fixed { result[number]?[-3] = !row[2].isEmpty ? 1 : style == nil ? 0 : 2 }
        }
        return result
    }

    private static func cut(
        _ source: [UInt8], fonts: [StyleFont], keep: [CellArea] = [], merged: [CellArea] = []
    ) throws -> (edit: SheetEdit, copy: [UInt8]) {
        let basis = SheetBasis(
            boundary: DataBoundary(maxRow: 2, maxColumn: 2), styleClasses: fonts.map { _ in 0 }, fonts: fonts,
            keep: keep.map { KeepArea(area: $0, reason: .merge) }, merged: merged)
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
        var (cells, changed, columns, unnamed) = (Int64(0), 0, 0, 0)
        for round in 0..<600 {
            // in a third of the sheets no column has the base font for sure
            let others = round % 3 == 0 ? [1, 4].randomElement(using: &numbers) : nil
            let looks = (1...9).compactMap { column -> (column: Int, style: Int)? in
                if others != nil, Int.random(in: 0..<8, using: &numbers) > 0 {
                    return (column, [1, 1, 4].randomElement(using: &numbers) ?? 1)
                }
                guard (3...8).contains(column) else { return others.map { (column, $0) } }
                return Int.random(in: 0..<4, using: &numbers) == 0
                    ? (column, Int.random(in: 0..<Self.fonts.count, using: &numbers)) : nil
            }
            let isFixed = Int.random(in: 0..<4, using: &numbers) == 0
            var rows = ""
            for number in 1...9 {
                var row = Row(number: number)
                if Int.random(in: 0..<4, using: &numbers) == 0 {
                    row.style = Int.random(in: 0..<Self.fonts.count, using: &numbers)
                    if Bool.random(using: &numbers) { row.style = 1 }
                }
                row.attributes =
                    ["", "", "", " ht=\"30\"", " ht=\"30\" customHeight=\"1\"", " customHeight=\"1\""]
                    .randomElement(using: &numbers) ?? ""
                for column in 1...9 where number <= 2 && column <= 2 || Bool.random(using: &numbers) {
                    var style = Int.random(in: 0..<Self.fonts.count, using: &numbers)
                    if number % 3 == 0 { style = style % 2 }
                    row.cells.append((column, style, number <= 2 && column <= 2))
                }
                rows += row.text
            }
            var merged: [CellArea] = []
            for row in [1, 4, 7] where round % 2 == 1 && Bool.random(using: &numbers) {
                let column = Int.random(in: 1...8, using: &numbers)
                merged.append(
                    CellArea(
                        firstRow: row, firstColumn: column, lastRow: row + Int.random(in: 0...2, using: &numbers),
                        lastColumn: column + 1))
            }
            let source = Self.sheet(looks, others: others, fixed: isFixed, rows, merged: merged)
            let before = try Self.heights(
                of: String(decoding: source, as: UTF8.self), fixed: isFixed, merged: merged)
            func compare(_ fonts: [StyleFont], names: Bool = true) async throws -> (
                rows: [Int], columns: Bool, found: [L2Difference]
            ) {
                let (edit, copy) = try Self.cut(
                    source, fonts: fonts, keep: merged, merged: names ? merged.filter { $0.firstRow < $0.lastRow } : [])
                let after = try Self.heights(
                    of: String(decoding: copy, as: UTF8.self), fixed: isFixed, merged: merged)
                let bare = after[-2] ?? after[0]
                let found = try await DeclaredChanges.check(
                    Self.part, source: memory(source), copy: memory(copy), sourceStyles: styles, copyStyles: styles,
                    related: L2Related(), edit: edit, limits: ReadLimits())
                // without a plan the merges are read from the sheet as well
                let forms = try await DeclaredChanges.check(
                    Self.part, source: memory(source), copy: memory(copy), sourceStyles: styles, copyStyles: styles,
                    related: L2Related(), edit: nil, limits: ReadLimits())
                let rows = (1...9).filter { before[$0] != after[$0] ?? bare }
                // other columns are another base to compare with
                if before[0] == after[0], before[-1] == after[-1] {
                    #expect(Set(forms.compactMap(\.row)).isSuperset(of: rows), "\(round)")
                } else {
                    #expect(!forms.isEmpty, "\(round)")
                }
                cells += edit.cells?.expected.cells ?? 0
                return (rows, before[0] != after[0] || before[-1] != after[-1], found)
            }
            let honest = try await compare(Self.plan)
            #expect(honest.rows.isEmpty && !honest.columns && honest.found.isEmpty, "\(round): \(honest)")
            // a plan that says nothing of the merges takes their cells for ones that hold up the row
            let silent = try await compare(Self.plan, names: false)
            #expect(Set(silent.found.compactMap(\.row)).isSuperset(of: silent.rows), "\(round)")
            unnamed += silent.rows.count
            // a plan that takes every font for the one of the Normal style
            let wrong = try await compare(Self.plan.map { _ in .quiet })
            if wrong.columns {
                #expect(!wrong.found.isEmpty, "\(round)")
                columns += 1
            } else {
                // where the base font is lost the check keeps the cells, whatever the plan says: that is seen as well
                #expect(wrong.found.filter { $0.check == .rowAttributes }.map(\.row) == wrong.rows, "\(round)")
                changed += wrong.rows.count
            }
        }
        #expect(
            cells > 10_000 && changed > 500 && columns > 100 && unnamed > 20,
            "\(cells) \(changed) \(columns) \(unnamed)")
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

extension RowHeightTests {
    /// Excel gives a row without an element the height of the sheet and measures the others: neither may turn into the
    /// other, whatever the plan says.
    @Test(arguments: ["1", "true", "0"]) func aRowThatIsNotInTheFileIsAnotherRow(custom: String) async throws {
        func sheet(_ rows: String) -> [UInt8] {
            Array(
                ("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
                    + "<sheetFormatPr defaultRowHeight=\"30\" customHeight=\"\(custom)\"/><sheetData>"
                    + "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>\(rows)</sheetData></worksheet>").utf8)
        }
        let styles = try Self.styles()
        func differences(_ source: String, _ copy: String) async throws -> [L2Difference] {
            try await DeclaredChanges.check(
                Self.part, source: memory(sheet(source)), copy: memory(sheet(copy)), sourceStyles: styles,
                copyStyles: styles, related: L2Related(), edit: nil, limits: ReadLimits())
        }
        let isFixed = custom != "0"
        #expect(try await differences("<row r=\"5\"/>", "").map(\.row) == (isFixed ? [5] : []))
        #expect(try await differences("", "<row r=\"5\"/>").map(\.row) == (isFixed ? [5] : []))
        // a row that loses its last cell takes the height of the sheet; one of two may go
        let cell = "<c r=\"G5\"/>"
        #expect(
            try await differences("<row r=\"5\">\(cell)</row>", "<row r=\"5\"/>").map(\.check)
                == (isFixed ? [.rowAttributes] : []))
        #expect(try await differences("<row r=\"5\">\(cell)<c r=\"H5\"/></row>", "<row r=\"5\">\(cell)</row>").isEmpty)
        // the style of a row counts only where no cell is left; a height of its own makes both the same
        let style = "s=\"0\" customFormat=\"1\""
        for (attributes, isMeasured) in [
            ("", isFixed), (" ht=\"20\"", isFixed), (" ht=\"20\" customHeight=\"1\"", false),
        ] {
            func row(_ style: String, _ cells: String) -> String { "<row r=\"5\"\(attributes) \(style)>\(cells)</row>" }
            let expected: [L2Check] = isMeasured ? [.rowAttributes] : []
            #expect(try await differences(row(style, cell), row("", cell)).isEmpty)
            #expect(try await differences(row(style, cell), row(style, "")).map(\.check) == expected)
            #expect(try await differences(row(style, ""), row("", "")).map(\.check) == expected)
        }
        // a font that raises the row
        let raised = "<row r=\"5\"><c r=\"G5\" s=\"3\"/></row>"
        #expect(try await differences(raised, "<row r=\"5\"/>").map(\.check) == [.rowAttributes])
        #expect(try await differences(raised, "").map(\.row) == [5])
    }
}

extension RowHeightTests {
    /// On a sheet with a height of its own a row keeps the cell with the largest font. The plan, the cutter and L2
    /// find the same one, whatever stands around it.
    @Test(arguments: [
        ("<c r=\"D5\" s=\"0\"/><c r=\"E5\" s=\"1\"/>", "<c r=\"D5\" s=\"0\"/>"),
        // cells without an address: only the first would not move
        ("<c s=\"0\"/><c s=\"1\"/>", "<c s=\"0\"/>"),
        // the row style holds up both fonts of the row, and so the larger one stays
        ("<c r=\"D5\"/> <c r=\"E5\" s=\"2\"/>\n<c r=\"F5\" s=\"3\"/><c r=\"G5\" s=\"3\"/>", "<c r=\"F5\" s=\"3\"/>"),
        ("<c r=\"D5\"/><c s=\"3\"/><c r=\"F5\" s=\"2\"/>", "<c r=\"F5\" s=\"2\"/>"),
    ]) func theLastCellOfARowStays(cells: String, kept: String) async throws {
        let hasStyle = cells.contains("s=\"3\"")
        let row = "<row r=\"5\"\(hasStyle ? " s=\"3\" customFormat=\"1\"" : "")>"
        let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\"><c r=\"B2\"><v>1</v></c></row>"
        for isFixed in [true, false] {
            let source = Self.sheet([], fixed: isFixed, data + row + cells + "</row>")
            let (edit, copy) = try Self.cut(source, fonts: Self.plan)
            let text = String(decoding: copy, as: UTF8.self)
            #expect(text.contains(kept) == isFixed)
            #expect(text.contains("<row r=\"5\"") == (isFixed || hasStyle))
            #expect(text.components(separatedBy: "<c ").count == (isFixed ? 4 : 3))
            let count = cells.components(separatedBy: "<c ").count - 1
            #expect(edit.cells?.expected.cells == Int64(isFixed ? count - 1 : count))
            for edit in [edit, nil] {
                let found = try await DeclaredChanges.check(
                    Self.part, source: memory(source), copy: memory(copy), sourceStyles: Self.styles(),
                    copyStyles: Self.styles(), related: L2Related(), edit: edit, limits: ReadLimits())
                #expect(found.isEmpty, "\(found)")
            }
        }
    }
}

extension RowHeightTests {
    private static func styles(_ fonts: [(size: String, name: String, more: String)], normal: Int) throws -> L2Styles {
        let list = fonts.map { "<font>\($0.more)<sz val=\"\($0.size)\"/><name val=\"\($0.name)\"/></font>" }.joined()
        let formats = fonts.indices.map { "<xf fontId=\"\($0)\"/>" }.joined()
        let text =
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><fonts>\(list)</fonts>"
            + "<cellStyleXfs><xf fontId=\"\(normal)\"/></cellStyleXfs><cellXfs>\(formats)</cellXfs>"
            + "<cellStyles><cellStyle name=\"n\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
        return try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
    }

    /// Two sheets that differ in row 5, checked without a plan: L2 has to see by itself that the height may differ.
    private static func rowsOfOtherHeight(
        _ source: String, _ copy: String, frame: String = "<sheetFormatPr defaultRowHeight=\"15\"/>", styles: L2Styles
    ) async throws -> [Int?] {
        func sheet(_ row: String) -> [UInt8] {
            Array(
                ("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">\(frame)<sheetData>"
                    + "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>\(row)</sheetData></worksheet>").utf8)
        }
        return try await DeclaredChanges.check(
            part, source: memory(sheet(source)), copy: memory(sheet(copy)), sourceStyles: styles, copyStyles: styles,
            related: L2Related(), edit: nil, limits: ReadLimits()
        ).map(\.row)
    }

    /// Excel: a row whose style has 9 points stands 9 or 11 points high, without the style 16.
    @Test func theStyleOfARowMayMakeItLower() async throws {
        // 0 base, 1 smaller, 2 the base font again, 3 another name, 4 the font of the theme
        let styles = try Self.styles(
            [
                ("11", "A", ""), ("8", "A", ""), ("11", "A", "<color/>"), ("11", "B", ""),
                ("11", "A", "<scheme val=\"minor\"/>"),
            ],
            normal: 0)
        func row(_ style: Int?, _ cells: String = "", _ more: String = "") -> String {
            "<row r=\"5\"\(style.map { " s=\"\($0)\" customFormat=\"1\"" } ?? "")\(more)>\(cells)</row>"
        }
        for style in 1...4 {
            let isSame = style == 2
            #expect(
                try await Self.rowsOfOtherHeight(row(style), row(nil), styles: styles) == (isSame ? [] : [5]),
                "\(style)")
            #expect(try await Self.rowsOfOtherHeight(row(style), "", styles: styles) == (isSame ? [] : [5]), "\(style)")
            // a cell of the base font makes such a row as high as others
            let cell = "<c r=\"G5\" s=\"2\"/>"
            #expect(
                try await Self.rowsOfOtherHeight(row(style, cell), row(style), styles: styles) == (isSame ? [] : [5]),
                "\(style)")
            #expect(
                try await Self.rowsOfOtherHeight(
                    row(style, cell + "<c r=\"H5\" s=\"0\"/>"), row(style, cell), styles: styles)
                    == [], "\(style)")
            let fixed = " ht=\"20\" customHeight=\"1\""
            #expect(
                try await Self.rowsOfOtherHeight(row(style, cell, fixed), row(nil, "", fixed), styles: styles) == [],
                "\(style)")
        }
        // smaller fonts of cells under the base font count for nothing
        #expect(try await Self.rowsOfOtherHeight(row(nil, "<c r=\"G5\" s=\"1\"/>"), "", styles: styles) == [])
    }

    /// Excel: a row that is not in a file without `sheetFormatPr` stands 16 points high, an empty one by the font.
    @Test func aSheetWithoutDefaultsKeepsItsRows() async throws {
        let styles = try Self.styles([("11", "A", ""), ("8", "A", "")], normal: 0)
        for row in ["<row r=\"5\"/>", "<row r=\"5\"><c r=\"G5\"/></row>", "<row r=\"5\" ht=\"20\"/>"] {
            #expect(try await Self.rowsOfOtherHeight(row, "", frame: "", styles: styles) == [5], "\(row)")
        }
        #expect(
            try await Self.rowsOfOtherHeight(
                "<row r=\"5\"><c r=\"G5\"/></row>", "<row r=\"5\"/>", frame: "", styles: styles)
                == [])
        for frame in ["<sheetFormatPr/>", "<sheetFormatPr defaultRowHeight=\"15\"/>"] {
            #expect(try await Self.rowsOfOtherHeight("<row r=\"5\"/>", "", frame: frame, styles: styles) == [])
        }
    }

    /// Excel for Mac measures by the font of `cellXfs[0]`, the plan used to go by the one of the Normal style.
    @Test func theFontsOfNormalAndOfTheFirstFormatDiffer() async throws {
        func cell(_ style: Int) -> String { "<row r=\"5\"><c r=\"G5\" s=\"\(style)\"/></row>" }
        // Normal, cellXfs[0], and the styles whose cells may go
        for (normal, fonts, quiet) in [
            (1, ["6", "11", "5", "7"], [0, 2]), (1, ["11", "20", "8", "12"], [0, 2]),
            (0, ["11", "11", "8", "12"], [0, 1, 2]),
        ] {
            // style 4 has the font of the first format once more
            let styles = try Self.styles((fonts + [fonts[0]]).map { ($0, "A", "") }, normal: normal)
            for style in 0..<4 {
                #expect(
                    try await Self.rowsOfOtherHeight(cell(style), "", styles: styles)
                        == (quiet.contains(style) ? [] : [5]),
                    "\(fonts) \(style)")
            }
            // which of the two measures a row with a style is not known
            for style in [2, 4] {
                let row = "<row r=\"5\" s=\"\(style)\" customFormat=\"1\"/>"
                #expect(
                    try await Self.rowsOfOtherHeight(row, "<row r=\"5\"/>", styles: styles)
                        == (normal == 0 && style == 4 ? [] : [5]), "\(fonts) \(style)")
            }
        }
        let names = try Self.styles([("11", "A", ""), ("11", "B", ""), ("8", "A", "")], normal: 1)
        // no base font; the smaller one of the first format still counts for nothing beside it
        #expect(try await Self.rowsOfOtherHeight(cell(1), "", styles: names) == [5])
        #expect(try await Self.rowsOfOtherHeight(cell(2), "", styles: names) == [])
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
