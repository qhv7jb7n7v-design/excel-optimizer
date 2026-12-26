import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// Rules K1–K10 of card A-09 where a fixture would say little: what is not certain is not said.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let types = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

/// A sheet with the table A1:B3, whose columns are "Name" and "Qty\nsold", and what else a test puts in.
private struct Book {
    var rows = "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"B1\" t=\"s\"><v>1</v></c></row>"
    var before = ""
    var strings = "<si><t>NAME</t></si><si><t>Qty sold</t></si><si><t/></si><si><t>Other</t></si>"
    var table = "displayName=\"Table1\" ref=\"A1:B3\""
    var columns = "<tableColumn id=\"1\" name=\"Name\"/><tableColumn id=\"2\" name=\"Qty_x000a_sold\"/>"
    var link = "t1"
    var styles: String?
    var chain: String?

    func output() async throws -> AnalyzerOutput<OpeningReport> {
        func relationships(_ items: [(String, String, String)]) -> String {
            let list = items.map { "<Relationship Id=\"\($0.0)\" Type=\"\(types)/\($0.1)\" Target=\"\($0.2)\"/>" }
            return "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "\(list.joined())</Relationships>"
        }
        let sheet =
            "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(types)\">\(before)<sheetData>\(rows)</sheetData>"
            + "<tableParts count=\"1\"><tablePart r:id=\"\(link)\"/></tableParts></worksheet>"
        var links = [("r1", "worksheet", "worksheets/sheet1.xml"), ("r2", "sharedStrings", "sharedStrings.xml")]
        var parts = [
            PackagePart("xl/sharedStrings.xml", "<sst xmlns=\"\(main)\">\(strings)</sst>"),
            PackagePart(
                "xl/worksheets/_rels/sheet1.xml.rels",
                relationships([("t1", "table", "../t1.xml"), ("t2", "hyperlink", "../t1.xml")])),
            PackagePart(
                "xl/t1.xml",
                "<table xmlns=\"\(main)\" id=\"1\" \(table)><tableColumns>\(columns)</tableColumns></table>"),
        ]
        if let styles {
            links.append(("r3", "styles", "styles.xml"))
            parts.append(PackagePart("xl/styles.xml", "<styleSheet xmlns=\"\(main)\">\(styles)</styleSheet>"))
        }
        if let chain {
            links.append(("r4", "calcChain", "calcChain.xml"))
            parts.append(PackagePart("xl/calcChain.xml", "<calcChain xmlns=\"\(main)\">\(chain)</calcChain>"))
        }
        let list = "xl/_rels/workbook.xml.rels"
        let book =
            smallWorkbook(sheet: sheet).filter { $0.name != list } + [PackagePart(list, relationships(links))] + parts
        return try await withFile(zip(book), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let context = try #require(gate.context)
            return try await OpeningAnalyzer().analyze(try #require(gate.package), context: context)
        }
    }

    /// "rule count places" of every entry.
    func lines() async throws -> [String] {
        try await output().report.entries.map {
            "\($0.rule.rawValue) \($0.count) \($0.first.joined(separator: ","))"
        }
    }

    func with(_ change: (inout Book) -> Void) -> Book {
        var copy = self
        change(&copy)
        return copy
    }
}

@Suite struct OpeningTableTests {
    /// The case, spaces and line breaks do not count, and what Excel was not seen to refuse is not told.
    @Test func headingsThatAreNoFault() async throws {
        #expect(try await Book().lines().isEmpty)
        let second = "<c r=\"B1\" t=\"inlineStr\"><is><t> qty_x000A_</t><rPh sb=\"0\" eb=\"1\"><t>x</t></rPh></is></c>"
        for first in [
            "<c r=\"A1\" t=\"str\"><v>name</v></c>",
            "<c r=\"A1\" t=\"str\"><f>\"x\"</f><v>name</v></c>", "<c r=\"A1\" t=\"b\"><v>1</v></c>",
            "<c r=\"A1\" t=\"e\"><v>#N/A</v></c>",
        ] {
            let book = Book(
                rows: "<row r=\"1\">\(first)\(second)</row>",
                columns: "<tableColumn id=\"1\" name=\"Name\"/><tableColumn id=\"2\" name=\"QTY\"/>")
            #expect(try await book.lines().isEmpty, "\(first)")
        }
        let year = Book(
            rows: "<row r=\"1\"><c r=\"A1\"><v>2026</v></c><c r=\"B1\"><v>2027</v></c></row>",
            columns: "<tableColumn id=\"1\" name=\"2026\"/><tableColumn id=\"2\" name=\"2027\"/>")
        #expect(try await year.lines() == ["otherHeading 2 A1,B1"])  // a number is no text, though it looks the same
        // it is not certain what the cells of the row are
        for rows in [
            "<row r=\"1\"><x xmlns=\"urn:x\"><c xmlns=\"\(main)\" r=\"A1\"/></x></row>", "<row r=\"x\"/>",
            "<row r=\"1\"><c r=\"?\"/></row>",
        ] {
            #expect(try await Book(rows: rows).lines().isEmpty, "\(rows)")
        }
        #expect(try await Book(table: "displayName=\"T1\" ref=\"A1:B3\"", link: "t9").lines().isEmpty)
        #expect(
            try await Book(rows: "", table: "displayName=\"T_\" ref=\"A1:B3\" headerRowCount=\"0\"").lines().isEmpty)
    }

    @Test func headingsExcelDoesNotTake() async throws {
        #expect(try await Book(rows: "").lines() == ["emptyHeading 2 A1,B1"])
        func row(_ first: String) -> Book {
            Book(rows: "<row r=\"1\">\(first)<c r=\"B1\" t=\"s\"><v>1</v></c></row>")
        }
        for empty in [
            "<c/>", "<c r=\"A1\" t=\"s\"><v>2</v></c>", "<c r=\"A1\" t=\"str\"><v> </v></c>", "<c r=\"A1\"><v/></c>",
            "<c r=\"A1\"><f>\"Name\"</f></c>",
        ] {
            #expect(try await row(empty).lines() == ["emptyHeading 1 A1"], "\(empty)")
        }
        let long = String(repeating: "x", count: 5_000)
        for other in [
            "<c><v>1</v></c>", "<c r=\"A1\" t=\"str\"><f>\"Name\"</f><v>x</v></c>",
            "<c r=\"A1\" t=\"s\"><v>3</v></c>", "<c r=\"A1\" t=\"str\"><v>\(long)</v></c>",
            "<c r=\"A1\" t=\"inlineStr\"><is><r><t>Na</t></r><r><t>mes</t></r></is></c>",
        ] {
            #expect(try await row(other).lines() == ["otherHeading 1 A1"], "\(other.prefix(60))")
        }
        // the order of the parts of the finding: the text of a workbook is in none of them
        let output = try await row("<c r=\"A1\" t=\"s\"><v>3</v></c>").output()
        #expect(!String(decoding: try JSONEncoder().encode(output.report), as: UTF8.self).contains("Other"))
    }

    @Test func stringsOutOfTheList() async throws {
        func cell(_ value: String) async throws -> [String] {
            let row = "<row r=\"2\"><c r=\"C2\" t=\"s\"><v>\(value)</v></c></row>"
            return try await Book().with { $0.rows += row }.lines()
        }
        for value in ["3", "", "x", "-1", "1.5"] { #expect(try await cell(value).isEmpty, "\(value)") }
        for value in ["4", "99999999999999999999"].prefix(1) { #expect(try await cell(value) == ["lostString 1 C2"]) }
        // a list that cannot be read tells nothing of the cells
        let broken = try await Book(strings: "<si>").with { $0.rows += "<row r=\"2\"><c t=\"s\"><v>9</v></c></row>" }
            .output()
        #expect(broken.report.entries.map(\.rule) == [.damagedPart])
    }

    @Test func formatsOutOfTheList() async throws {
        let lists = "<fonts><font/></fonts><fills><fill/></fills><borders><border/></borders>"
        let formats = "<cellXfs><xf/><xf fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellXfs>"
        let row = "<row r=\"2\" s=\"9\" customFormat=\"1\"><c r=\"C2\" s=\"1\"/><c r=\"D2\" s=\"2\"/></row>"
        let book = Book().with { $0.rows += row }
        #expect(try await book.with { $0.styles = lists + formats }.lines() == ["lostCellFormat 1 D2"])
        #expect(try await book.lines().isEmpty)  // no styles at all
        #expect(try await book.with { $0.styles = lists }.lines().isEmpty)
        let good = "<cellXfs><xf/><xf/><xf/></cellXfs>"
        func styles(_ text: String) async throws -> [String] { try await book.with { $0.styles = text }.lines() }
        #expect(try await styles(good) == ["lostFormatPart 3 "])
        #expect(try await styles("<fonts/><fills/><borders/>" + good) == ["lostFormatPart 3 "])
        #expect(
            try await styles(lists + "<cellStyleXfs><xf borderId=\"1\"/></cellStyleXfs>" + good) == [
                "lostFormatPart 1 "
            ])
        // lists after the formats, and one with something unknown in it, are not judged
        #expect(try await styles(good + lists).isEmpty)
        #expect(try await styles(lists.replacing("<font/>", with: "<x xmlns=\"urn:x\"/>") + good).isEmpty)
    }

    @Test func theCalculationChain() async throws {
        let rows =
            "<row r=\"5\"><c r=\"A5\"><f>1</f></c><c r=\"B5\"><f t=\"array\" ref=\"B5:C9\">1</f></c>"
            + "<c r=\"D5\"><f t=\"shared\" si=\"0\"/></c></row><row r=\"9\"><c r=\"C9\"><v>1</v></c></row>"
        func chain(_ cells: String, _ rows: String) async throws -> AnalyzerOutput<OpeningReport> {
            try await Book().with { ($0.rows, $0.chain) = ($0.rows + rows, cells) }.output()
        }
        func places(_ cells: String, _ rows: String) async throws -> [String] {
            let output = try await chain(cells, rows)
            #expect(!output.report.isPartial)
            #expect(output.report.entries.allSatisfy { $0.rule == .calcChain })
            return output.report.entries.flatMap(\.first)
        }
        let good = "<c r=\"D5\" i=\"1\"/><c r=\"C9\"/><c r=\"A5\"/><c r=\"A5\"/><c r=\"B5\" l=\"1\"/>"
        #expect(try await places(good, rows).isEmpty)
        #expect(try await places(good + "<c r=\"C10\"/><c r=\"A1\"/><c r=\"A6\"/>", rows) == ["A1", "A6", "C10"])
        // another sheet, no sheet and no address are not judged; the order of the cells does not matter
        #expect(try await places("<c r=\"A1\"/><c r=\"A1\" i=\"7\"/><c r=\"A1\"/><c r=\"x\" i=\"1\"/>", rows).isEmpty)
        let swapped = "<row r=\"5\"><c r=\"B5\"><f>1</f></c><c r=\"A5\"><f>1</f></c></row>"
        let output = try await chain("<c r=\"A5\" i=\"1\"/><c r=\"B5\"/>", swapped)
        #expect(output.report.entries.map(\.rule) == [.cellOrder])
        // a chain that cannot be read leaves the answer open
        let broken = try await chain("<c", rows)
        #expect(broken.findings.isEmpty && broken.report.isPartial)
    }

    @Test func theOrderOfTheSections() async throws {
        let (defaults, columns) = ("<sheetFormatPr/>", "<cols><col min=\"1\" max=\"1\" width=\"9\"/></cols>")
        #expect(try await Book(before: defaults + columns).lines().isEmpty)
        #expect(try await Book(before: defaults + "<x xmlns=\"urn:x\"/>" + columns).lines().isEmpty)
        #expect(try await Book(before: columns + defaults).lines() == ["sectionOrder 1 "])
    }

    @Test func namesOfTables() throws {
        for name in [
            "T1", "t1", "XFD1048576", "T01", "A0000000001", "C", "RC", "R", "r1", "C1", "R1C1", "RC16384", "R1048576C",
        ] {
            #expect(TableHeadings.isAddress(name), "\(name)")
        }
        for name in [
            "", "Table1", "XFE1", "A1048577", "A0", "T_1", "T", "R0", "R1C16385", "R1048577C1", "CR", "R1C1x", "T1.",
            "Т1",
            "A99999999999999999999", "Rate",
        ] {
            #expect(!TableHeadings.isAddress(name), "\(name)")
        }
    }

    /// Of many array formulas, some side by side.
    @Test func theFirstWordIsTheOneOfTheKey() {
        let pieces = [
            "A", "z", "7", "Ж", "ё", "Й", " ", "  ", "\n", "\u{A0}", "\u{2003}", "№", "é", "\u{301}", "_x000a_", "_",
            "«",
        ]
        var random = SystemRandomNumberGenerator()
        var told = 0
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 0...6, using: &random)).compactMap { _ in
                pieces.randomElement(using: &random)
            }
            let bytes = Array(text.joined().utf8)
            bytes.withUnsafeBufferPointer { bytes in
                guard let word = HeadingText.firstWord(bytes) else { return }
                told += 1
                var key: [UInt8] = []
                NameKey.append(word, to: &key)
                #expect(key == Array(HeadingText.key(bytes).prefix { $0 != 0x20 }), "\(text)")
            }
        }
        #expect(told > 1_000)
    }

    @Test func cellsOutsideOfRanges() throws {
        func area(_ row: Int, _ column: Int, _ last: Int, _ end: Int) -> CellArea {
            CellArea(firstRow: row, firstColumn: column, lastRow: last, lastColumn: end)
        }
        let areas = [area(1, 1, 3, 2), area(4, 1, 4, 5), area(2, 4, 3, 6), area(9, 1, 9, 9)]
        let cells = (1...10).flatMap { row in (1...7).map { XMLCellAddress(row: row, column: $0) } }
        let wanted = cells.filter { cell in
            !areas.contains {
                $0.firstRow...$0.lastRow ~= cell.row && $0.firstColumn...$0.lastColumn ~= cell.column
            }
        }
        func uncovered(_ areas: [CellArea]) throws -> [XMLCellAddress]? {
            guard var search = try UncoveredCells(areas) else { return nil }
            return cells.filter { search.isUncovered($0) }
        }
        #expect(try uncovered(areas) == wanted)
        #expect(try uncovered([]) == cells)
        #expect(try uncovered(areas + [area(3, 2, 5, 5)]) == nil)
    }

    /// Any order of the chain and of the sheet, cells named twice, two sheets.
    @Test func blocksOfTheChain() throws {
        var generator = SystemRandomNumberGenerator()
        for size in [1, 40, 400, 200_000] {
            var list = ChainBlockList()
            var chain: Set<XMLCellAddress> = []
            for _ in 0..<size {
                let cell = XMLCellAddress(
                    row: .random(in: 1...(size + 100), using: &generator), column: .random(in: 1...9, using: &generator)
                )
                chain.insert(cell)
                list.add(sheet: 7, row: cell.row, column: cell.column)
                list.add(sheet: 8, row: cell.row, column: 9)
            }
            let blocks = list.finish()
            #expect(blocks.map(\.key) == blocks.map(\.key).sorted() && Set(blocks.map(\.key)).count == blocks.count)
            let own = blocks.filter { $0.key >> 32 == 7 }
            #expect(own.reduce(0) { $0 + $1.rows.nonzeroBitCount } == chain.count)
            var check = ChainCheck(own[...])
            let formulas = chain.filter { $0.row % 10 != 0 }
            for cell in formulas { check.formula(row: cell.row, column: cell.column) }
            check.formula(row: 5, column: 12)
            var facts = OpeningFacts()
            try check.finish(into: &facts)
            #expect(facts.hits[.calcChain]?.count ?? 0 == chain.count - formulas.count)
        }
    }
}

@Suite struct OpeningFormulaCallTests {
    @Test(arguments: [
        ("Data!A1", true), ("'My data'!$A$1:B2", true), ("First:Last!A1", true), ("data!a1*2", true),
        ("[1]Data!A1", true),
        ("SUM(Data!A:B)", true), ("Data!$1:$2", true), ("Лист1!A1", true), ("A1+B2", false), ("\"Data!A1\"", false),
        ("#REF!", false), ("#REF!A1", false), ("Data!#REF!", false), ("Rate", false), ("[1]!Rate", false),
        ("Data!Rate", false), ("Data!Tax", false), ("Table1[Data!A1]", false), ("A1:B2", false), ("'x", false),
    ])
    func referencesToSheets(formula: String, isOne: Bool) {
        #expect(OpeningFormula(formula).hasSheetReference == isOne)
    }

    @Test(arguments: [
        ("ROUND(A1)", true), ("round(A1)", true), ("1+ROUNDUP(SUM(A1,2))", true), ("ROUNDDOWN((A1,A2))", true),
        ("IFERROR(INDEX(A1:A2,1))", true), ("INDEX(A1:A2)", true), ("ROUND(\"a,b\")", true), ("ROUND('a,b'!A1)", true),
        ("ROUND(T[[#All],[x]])", true), ("ROUND({1,2})", true), ("ROUND(T['],'[,])", true), ("ROUND()", true),
        ("_xlfn.IFNA(A1)", true), ("1+_XLFN.ifna(SUM(A1,2))", true), ("_xlfn.NORM.S.DIST(0)", true),
        ("_xlfn.IFNA(A1,\"\")", false), ("_xlfn.NORM.S.DIST(0,TRUE)", false), ("IFNA(A1)", false),
        ("NORM.S.DIST(0)", false), ("_xlfn.NORM.S.INV(0)", false), ("_xlfn.CHISQ.DIST(0)", false),
        ("ROUND(A1,0)", false), ("ROUND(A1,)", false), ("INDEX(A1:C3,1,2)", false),
        ("IFERROR(ROUND(A1,0),\"\")", false),
        ("MROUND(A1)", false), ("ISERROR(A1)", false), ("X.ROUND(A1)", false), ("TRUNC(A1)", false),
        ("\"ROUND(A1)\"", false), ("ROUND (A1)", false), ("ROUND(A1", false), ("MYINDEX(A1)+INDEX(A1,2)", false),
    ])
    func callsWithOneArgument(formula: String, isOne: Bool) {
        #expect(OpeningFormula(formula).lacksArgument == isOne)
        if isOne { #expect(OpeningFormula.mayTell(formula)) }
    }

    /// The quick look never says no to what the full one finds, however deep the brackets go.
    @Test func theQuickLookMissesNothing() {
        var generator = SystemRandomNumberGenerator()
        let pieces = [
            "ROUND(", "INDEX(", "SUM(", "(", ")", ")", ",", "{", "}", "[", "]", "'", "\"", "$A$1", "A1", "#REF!", ";",
            "FLOOR(", "IFERROR(", "_xlfn.IFNA(", "_xlfn.NORM.S.DIST(",
        ]
        for _ in 0..<20_000 {
            let formula = (0..<Int.random(in: 1...14, using: &generator)).map { _ in
                pieces.randomElement(using: &generator) ?? ""
            }.joined()
            let full = OpeningFormula(formula)
            if full.lacksArgument || full.hasBadAddress || full.hasWrongArguments {
                #expect(OpeningFormula.mayTell(formula), "\(formula)")
            }
        }
        let deep = String(repeating: "(", count: 100_000)
        #expect(OpeningFormula(deep + "ROUND(1)" + deep).lacksArgument)
        #expect(OpeningFormula.mayTell(deep + "ROUND(1)" + deep))
    }
}
