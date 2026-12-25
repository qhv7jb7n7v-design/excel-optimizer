import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let extensionSpaces =
    "xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\" "
    + "xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\" "
    + "xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\""

/// Gives at most `step` bytes at a time.
private final class SlowSource: ByteSource {
    private let source: MemoryByteSource
    private let step: Int

    init(_ bytes: [UInt8], step: Int) {
        source = MemoryByteSource(bytes)
        self.step = step
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(step, buffer.count)]))
    }
}

private func scan(_ bytes: [UInt8], limit: MemoCost = .bookLimit, step: Int = .max) throws -> SheetScan {
    try SheetScanner.scan(limits: ReadLimits(), limit: limit) { SlowSource(bytes, step: step) }
}

private func sheet(before: String = "", _ rows: String, after: String = "") -> String {
    "<worksheet xmlns=\"\(main)\" \(extensionSpaces)>\(before)<sheetData>\(rows)</sheetData>\(after)</worksheet>"
}

private func scan(before: String = "", _ rows: String, after: String = "") throws -> SheetScan {
    try scan(Array(sheet(before: before, rows, after: after).utf8))
}

private func area(_ text: String) throws -> CellArea {
    try #require(SheetRangeText.areas(text)?.first)
}

private func utf16(_ text: String) -> [UInt8] {
    [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
}

@Suite struct SheetScannerCellTests {
    @Test func boundaryIsTheLastRowAndColumnWithContent() throws {
        let scan = try scan(
            "<row r=\"1\"><c r=\"A1\"><v>1</v></c><c r=\"D1\" s=\"2\"/></row>"
                + "<row r=\"3\"><c r=\"A3\" s=\"1\"/><c r=\"B3\"><f>A1</f></c><c r=\"C3\" s=\"1\"/></row>"
                + "<row r=\"5\"><c r=\"A5\" s=\"1\"/></row>")
        #expect(scan.boundary == DataBoundary(maxRow: 3, maxColumn: 2))
        #expect(scan.tail.cells == 3)  // D1, C3, A5; A3 is a hole in the data
        #expect(scan.cellCount == 6)
        #expect(scan.contentCount == 2)
        #expect(scan.rowCount == 3)
        #expect(scan.hasReadableCells)
    }

    /// Every column of a row, the last one too; empty rows join the data when a later row has content.
    @Test func tailUpToTheLastColumn() throws {
        let cells = String(repeating: "<c/>", count: XMLCellAddress.maxColumn)
        let empty = "<row>\(cells)</row>"
        let data = "<row><c r=\"B4\"><v>1</v></c></row>"
        let all = Int64(XMLCellAddress.maxColumn)
        #expect(try scan(empty + empty + empty).tail == SheetTail(cells: 3 * all, bytes: 12 * all))
        let within = try scan(empty + empty + empty + data)
        #expect(within.boundary == DataBoundary(maxRow: 4, maxColumn: 2))
        #expect(within.tail == SheetTail(cells: 3 * (all - 2), bytes: 12 * (all - 2)))
        #expect(try scan(empty + empty + empty + data + empty).tail.cells == 3 * (all - 2) + all)
    }

    /// The exact bytes of the elements, however they are written.
    @Test func tailBytesAreTheBytesOfTheElements() throws {
        let cells = ["<c r=\"A9\" s=\"1\"/>", "<c  r = 'B9'\r\n s='12' ></c >", "<c r=\"C9\" t=\"n\"/>"]
        let scan = try scan(
            "<row r=\"1\"><c r=\"C1\"><v>1</v></c></row><row r=\"9\">\(cells.joined(separator: " "))</row>")
        #expect(scan.tail.cells == 3)
        #expect(scan.tail.bytes == Int64(cells.joined().utf8.count))
    }

    @Test(arguments: [
        ("<v/>", ""), ("<f>1</f>", ""), ("<is><t>x</t></is>", ""), ("", "cm=\"1\""), ("", "vm=\"1\""),
    ])
    func contentOfACell(children: String, attributes: String) throws {
        let scan = try scan("<row r=\"7\"><c r=\"E7\" \(attributes)>\(children)</c></row>")
        #expect(scan.boundary == DataBoundary(maxRow: 7, maxColumn: 5))
        #expect(scan.tail.cells == 0)
    }

    /// Kept by pass 2 as `otherMarkup`: neither content nor a candidate.
    @Test(arguments: ["ph=\"1\"/>", "x14:s=\"1\"/>", "><extLst/></c>", "><x14:v/></c>"])
    func otherMarkupOfACell(rest: String) throws {
        let scan = try scan("<row r=\"7\"><c r=\"E7\" \(rest)</row>")
        #expect(scan.boundary == DataBoundary(maxRow: 0, maxColumn: 0))
        #expect(scan.tail.cells == 0)
        #expect(scan.cellCount == 1)
        #expect(scan.hasReadableCells)
    }

    @Test func missingAddressesAreCounted() throws {
        let scan = try scan("<row><c/><c r=\"D1\"/><c><v>1</v></c></row><row r=\"4\"/><row><c><v>1</v></c><c/></row>")
        #expect(scan.boundary == DataBoundary(maxRow: 5, maxColumn: 5))
        #expect(scan.cellProblem == nil)
    }

    @Test(arguments: [
        ("<row r=\"2\"/><row r=\"2\"/>", SheetScan.CellProblem.rowOrder), ("<row r=\"2\"/><row r=\"1\"/>", .rowOrder),
        ("<row r=\"x\"/>", .rowOrder), ("<row r=\"0\"/>", .rowOrder), ("<row r=\"1048577\"/>", .rowOrder),
        ("<row r=\"1048576\"/><row/>", .rowOrder),
        ("<row r=\"1\"><c r=\"B1\"/><c r=\"B1\"/></row>", .cellOrder),
        ("<row r=\"1\"><c r=\"B1\"/><c r=\"A1\"/></row>", .cellOrder),
        ("<row r=\"1\"><c r=\"A2\"/></row>", .cellAddress), ("<row r=\"1\"><c r=\"1\"/></row>", .cellAddress),
        ("<row r=\"1\"><c r=\"XFE1\"/></row>", .cellAddress), ("<row r=\"1\"><c r=\"XFD1\"/><c/></row>", .cellAddress),
        ("<mc:AlternateContent/>", .unexpectedMarkup), ("<c r=\"A1\"/>", .unexpectedMarkup),
        ("<row r=\"1\"><mc:Fallback><c><v>1</v></c></mc:Fallback></row>", .unexpectedMarkup),
        ("<row r=\"1\"><mc:Fallback><c r=\"A1\"/></mc:Fallback></row>", .unexpectedMarkup),
        ("<row r=\"1\"><c r=\"A1\"><mc:Choice><v>1</v></mc:Choice></c></row>", .unexpectedMarkup),
        ("<row r=\"1\"><c r=\"A1\"><mc:Choice><f>1</f></mc:Choice></c></row>", .unexpectedMarkup),
    ])
    func unreadableSheet(rows: String, problem: SheetScan.CellProblem) throws {
        let scan = try scan(rows)
        #expect(scan.cellProblem == problem)
        #expect(!scan.hasReadableCells)
    }

    /// Without cells in it such markup says nothing about the data.
    @Test func markupWithoutCellsBetweenThem() throws {
        let scan = try scan("<row r=\"2\"><c r=\"A2\"/><extLst><ext uri=\"u\"/></extLst><c/></row>")
        #expect(scan.cellProblem == nil)
        #expect(scan.tail.cells == 2)
    }

    @Test func styledRowsBelowTheData() throws {
        let scan = try scan(
            "<row r=\"1\" s=\"1\" customFormat=\"1\"/><row r=\"2\"><c r=\"A2\"><v>1</v></c></row>"
                + "<row r=\"3\" s=\"1\" customFormat=\"true\"/><row r=\"4\" s=\"1\"/><row r=\"5\" customFormat=\"0\"/>")
        #expect(scan.tail.styledRows == 1)
    }

    /// Any cut of the input gives the same scan.
    @Test func chunksDoNotMatter() throws {
        let bytes = Array(
            sheet(
                before: "<cols><col min=\"1\" max=\"2\" style=\"3\"/></cols>",
                "<row r=\"1\"><c r=\"A1\"><f>CELL(&quot;format&quot;,B1)</f></c><c r=\"B1\" s=\"1\"/></row>",
                after: "<conditionalFormatting sqref=\"A1:B2\"><cfRule type=\"expression\" priority=\"1\">"
                    + "<formula>A1&gt;1</formula></cfRule></conditionalFormatting>"
            ).utf8)
        let whole = try scan(bytes)
        for step in [1, 2, 3, 7] {
            let other = try scan(bytes, step: step)
            #expect(other.boundary == whole.boundary && other.tail == whole.tail)
            #expect(other.columns == whole.columns && other.formatFormulas == whole.formatFormulas)
            #expect(other.formats == whole.formats && other.cost == whole.cost)
        }
        #expect(whole.formatFormulas.count == 1 && whole.formats.ruleCount == 1 && whole.tail.cells == 1)
    }

    /// Whether L2 reads the sheet at all.
    private func isReadByL2(_ rows: String) -> Bool {
        let source = MemoryByteSource(Array(sheet(rows).utf8))
        let form = try? SheetFormReader.read(source, styles: .none, options: .init(), limits: ReadLimits())
        return form != nil
    }

    /// The styles L2 refuses, and the ones it reads, in the data and past it, are the ones the scan does.
    @Test(arguments: [
        ("1", true), ("0", true), (" 1 ", true), ("007", true), ("", false), (" ", false), ("x", false), ("-1", false),
        ("+1", false), ("1.0", false), ("1 2", false), ("99999999999999999999", false),
    ])
    func stylesOfL2(style: String, isReadable: Bool) throws {
        let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"
        let variants = [
            "<row r=\"1\"><c r=\"A1\" s=\"\(style)\"><v>1</v></c></row>",
            data + "<row r=\"2\"><c r=\"A2\" s=\"\(style)\"/></row>",
            "<row r=\"1\" s=\"\(style)\"><c r=\"A1\"><v>1</v></c></row>",
            "<row r=\"1\" s=\"\(style)\" customFormat=\"1\"><c r=\"A1\"><v>1</v></c></row>",
            data + "<row r=\"2\" s=\"\(style)\" customFormat=\"0\"/>",
        ]
        for rows in variants {
            #expect(isReadByL2(rows) == isReadable, "\(rows)")
            let scan = try scan(rows)
            #expect(scan.hasReadableCells == isReadable, "\(rows)")
            #expect(scan.cellProblem == (isReadable ? nil : .unexpectedMarkup), "\(rows)")
        }
    }

    /// More than ten digits: L2 refuses them on a row.
    @Test func longStyleNumbers() throws {
        for (digits, isReadable) in [(10, true), (11, false)] {
            let rows = "<row r=\"1\" s=\"\(String(repeating: "0", count: digits))\"/>"
            #expect(isReadByL2(rows) == isReadable)
            #expect(try scan(rows).hasReadableCells == isReadable)
        }
    }

    @Test(arguments: [
        ("1", true), ("0", true), ("true", true), ("false", true), ("TRUE", false), ("yes", false), ("", false),
        (" 1", false), ("2", false),
    ])
    func customFormatOfL2(value: String, isReadable: Bool) throws {
        for rows in [
            "<row r=\"1\" customFormat=\"\(value)\"><c r=\"A1\"><v>1</v></c></row>",
            "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\" s=\"1\" customFormat=\"\(value)\"/>",
        ] {
            #expect(isReadByL2(rows) == isReadable, "\(rows)")
            #expect(try scan(rows).hasReadableCells == isReadable, "\(rows)")
        }
    }

    @Test func brokenPartIsAnError() {
        #expect(throws: PartReadError.self) { try scan(Array("<worksheet xmlns=\"\(main)\"><sheetData>".utf8)) }
    }

    @Test func utf16SheetIsReadButNotEdited() throws {
        let scan = try scan(utf16(sheet("<row r=\"2\"><c r=\"A2\"><f>CELL(\"format\",B9)</f></c><c r=\"B2\"/></row>")))
        #expect(scan.refusal == .encoding)
        #expect(!scan.hasReadableCells)
        #expect(scan.tail == SheetTail(cells: 1, bytes: nil))
        #expect(scan.formatFormulas.map(\.text) == ["CELL(\"format\",B9)"])
    }

    @Test func anotherRootIsRefused() throws {
        #expect(try scan(Array("<chartsheet xmlns=\"\(main)\"/>".utf8)).refusal == .notWorksheet)
    }
}

@Suite struct SheetScannerFrameTests {
    @Test(arguments: [("1", true), ("true", true), ("x", true), ("0", false), ("false", false)])
    func aHeightOfTheSheetKeepsBareRows(value: String, keeps: Bool) throws {
        #expect(try scan(before: "<sheetFormatPr customHeight=\"\(value)\"/>", "").keepsBareRows == keeps)
    }

    @Test func defaultsAndColumns() throws {
        let scan = try scan(
            before: "<dimension ref=\"A1:Z9\"/><sheetFormatPr defaultColWidth=\"9.5\" zeroHeight=\"1\"/>"
                + "<cols><col min=\"3\" max=\"16384\" style=\"2\" width=\"9.5\"/><col min=\"1\" max=\"2\" hidden=\"1\"/></cols>",
            "")
        #expect(scan.dimension == "A1:Z9")
        #expect(scan.defaultColumnWidth == "9.5")
        #expect(scan.keepsBareRows)
        #expect(
            scan.columns == [
                SheetColumn(first: 1, last: 2, style: nil, width: nil, hasOtherAttributes: true),
                SheetColumn(first: 3, last: 16384, style: 2, width: "9.5", hasOtherAttributes: false),
            ])
    }

    @Test(arguments: [
        "<col min=\"1\" max=\"3\"/><col min=\"3\" max=\"4\"/>", "<col min=\"2\" max=\"1\"/>", "<col min=\"1\"/>",
        "<col min=\"1\" max=\"16385\"/>", "<col min=\"1\" max=\"1\" style=\"-1\"/>",
    ])
    func unreadableColumns(columns: String) throws {
        #expect(try scan(before: "<cols>\(columns)</cols>", "").cellProblem == .columns)
    }

    @Test func frameInUnexpectedPlace() throws {
        let inside = "<mc:AlternateContent><mc:Fallback>%</mc:Fallback></mc:AlternateContent>"
        for element in ["<cols><col min=\"1\" max=\"1\"/></cols>", "<sheetData/>", "<sheetFormatPr/>"] {
            let scan = try scan(before: inside.replacingOccurrences(of: "%", with: element), "")
            #expect(scan.cellProblem == .unexpectedMarkup)
        }
    }

    @Test func areas() throws {
        let scan = try scan(
            "",
            after: "<mergeCells><mergeCell ref=\"A1:B2\"/></mergeCells><hyperlinks><hyperlink ref=\"C9\"/></hyperlinks>"
                + "<dataValidations><dataValidation sqref=\"D1:D5 $F$1\"/></dataValidations><extLst><ext uri=\"u\">"
                + "<x14:dataValidations><x14:dataValidation><x14:formula1><xm:f>CELL(\"color\",A1)</xm:f></x14:formula1>"
                + "<xm:sqref>H1:H3</xm:sqref></x14:dataValidation></x14:dataValidations></ext></extLst>")
        #expect(
            try scan.protected == [
                KeepArea(area: area("A1:B2"), reason: .merge), KeepArea(area: area("C9"), reason: .hyperlink),
            ])
        #expect(try scan.input == [area("D1:D5"), area("F1"), area("H1:H3")])
        #expect(!scan.inputIsUnreadable)
        #expect(scan.formatFormulasOutsideCells == ["CELL(\"color\",A1)"])
        #expect(scan.cost.areas == 5)
    }

    /// `f/@ref` of a formula that fills a range (§18.3.1.40). It is no data: the boundary is that of the cells.
    @Test func rangesOfFormulas() throws {
        func scanned(_ formula: String) throws -> SheetScan {
            try scan("<row r=\"2\"><c r=\"B2\"><f \(formula)</c><c r=\"C2\" s=\"1\"/></row>")
        }
        for type in ["array", "dataTable", "new"] {
            let found = try scanned("t=\"\(type)\" ref=\"B2:D9\"/>")
            #expect(try found.protected == [KeepArea(area: area("B2:D9"), reason: .formulaRange)])
            #expect(found.boundary == DataBoundary(maxRow: 2, maxColumn: 2) && found.hasReadableCells)
            #expect(found.cost.areas == 1)
            // its own cell is data already: nothing to hold, however many there are
            #expect(try scanned("t=\"\(type)\" ref=\"B2\">1</f>").protected.isEmpty)
            #expect(try scanned("t=\"\(type)\" ref=\"B2\">1</f>").cost == .zero)
            for unreadable in ["", "ref=\"\"", "ref=\"#REF!\"", "ref=\"B2 B4\"", "ref=\"B2:XFE3\""] {
                #expect(try scanned("t=\"\(type)\" \(unreadable)>1</f>").cellProblem == .protectedArea, "\(unreadable)")
            }
        }
        for ordinary in [
            "t=\"shared\" si=\"0\" ref=\"B2:B9\">1</f>", "t=\"normal\">1</f>", ">1</f>", "t=\"shared\" si=\"0\"/>",
        ] {
            let found = try scanned(ordinary)
            #expect(found.protected.isEmpty && found.hasReadableCells, "\(ordinary)")
        }
    }

    @Test func unreadableAreas() throws {
        #expect(
            try scan("", after: "<mergeCells><mergeCell ref=\"#REF!\"/></mergeCells>").cellProblem == .protectedArea)
        #expect(try scan("", after: "<dataValidations><dataValidation/></dataValidations>").inputIsUnreadable)
        let noRange = "<extLst><ext><x14:dataValidation/></ext></extLst>"
        #expect(try scan("", after: noRange).inputIsUnreadable)
    }

    @Test func rangeTexts() throws {
        #expect(try area("B:D") == CellArea(firstRow: 1, firstColumn: 2, lastRow: 1_048_576, lastColumn: 4))
        #expect(try area("$5:3") == CellArea(firstRow: 3, firstColumn: 1, lastRow: 5, lastColumn: 16_384))
        #expect(try area("C3:$A$1") == CellArea(firstRow: 1, firstColumn: 1, lastRow: 3, lastColumn: 3))
        #expect(SheetRangeText.areas("A1\n B2 ")?.count == 2)
        for text in ["", " ", "A", "5", "A1:", ":", "A:5", "A1:B", "A0", "XFE1", "A1:B2:C3", "A1,B2"] {
            #expect(SheetRangeText.areas(text) == nil, "\(text)")
        }
    }
}

@Suite struct SheetScannerFormulaTests {
    @Test(arguments: [
        ("CELL(\"format\",A1)", true), ("1+cell (\"filename\")", true), ("_xlfn.CELL(A1,B1)", true),
        ("GET.CELL(6,A1)", true),
        ("_XLFN._xlws.Cell(A1,B1)", true), ("MAP(A1:A3,B1:B3,_xleta.CELL)", true), ("MAP(A1,_XlEta.cell)", true),
        ("MAP(A1,_xlfn._xleta.CELL)", true), ("MAP(A1,_xleta.GET.CELL)", true), ("_xlfn.get.cell(6,A1)", true),
        ("MAP(A1,_xleta.SUM)+Cells!A1", false), ("_xlfn.XCELL(1)", false), ("_xlpm.cell+1", true),
        ("IF(A1,\"CELL(\",2)", false), ("SUM(Cells!A1)", false), ("SUM('CELL'!A1)", false), ("XCELL(1)", false),
        ("\"CELL(", true), ("CELL'(1)", true), ("SUM(A1:B2)", false), ("", false), ("CEL", false), ("TARGET.X", false),
    ])
    func formulasThatMayReadAFormat(formula: String, expected: Bool) {
        #expect(FormatFormulaTest.mayReadFormat(formula) == expected)
    }

    private func shared(_ cells: [(cell: String, attributes: String, text: String)]) throws -> [FormatFormula] {
        let rows = cells.map { cell in
            let row = cell.cell.drop { $0.isLetter }
            return
                "<row r=\"\(row)\"><c r=\"\(cell.cell)\"><f t=\"shared\" \(cell.attributes)>\(cell.text)</f></c></row>"
        }
        return try scan(rows.joined()).formatFormulas
    }

    @Test func usersOfASharedFormula() throws {
        let reader = "CELL(&quot;format&quot;,F1)"
        let found = try shared([
            ("B1", "si=\"7\"", ""), ("C2", "si=\"1\" ref=\"C2:C4\"", "A1+1"), ("D3", "si=\"7\" ref=\"D3:D5\"", reader),
            ("C4", "si=\"1\"", ""), ("E5", "si=\"7\"", ""),
        ])
        #expect(found.count == 1)
        #expect(found.first?.cell == XMLCellAddress(row: 3, column: 4))
        #expect(found.first?.kind == .shared && found.first?.reference == "D3:D5")
        #expect(try found.first?.users == area("B1:E5"))
        #expect(found.first?.usersAreUnclear == false)
    }

    @Test func unclearUsers() throws {
        let reader = "CELL(&quot;format&quot;,F1)"
        for other in [("A9", "si=\"7\" ref=\"A9\"", "1"), ("A9", "", ""), ("A9", "si=\"x\"", "")] {
            #expect(try shared([("D3", "si=\"7\" ref=\"D3\"", reader), other]).first?.usersAreUnclear == true)
        }
        #expect(
            try shared([("A1", "si=\"7\" ref=\"A1\"", "1"), ("D3", "si=\"7\" ref=\"D3\"", reader)]).first?
                .usersAreUnclear
                == true)
        #expect(try shared([("D3", "ref=\"D3\"", reader)]).first?.usersAreUnclear == true)
    }
}

@Suite struct SheetScannerFormattingTests {
    @Test func blocksAndRules() throws {
        let scan = try scan(
            "",
            after: "<conditionalFormatting sqref=\"C4:C6 B1:B3\" pivot=\"1\">"
                + "<cfRule type=\"cellIs\" dxfId=\"3\" priority=\"2\" operator=\"equal\"><formula>1</formula></cfRule>"
                + "<cfRule priority=\"1\" type=\"colorScale\"><colorScale><cfvo type=\"min\"/><cfvo val=\"5\" type=\"num\"/>"
                + "<color rgb=\"FF0000FF\"/></colorScale></cfRule></conditionalFormatting>")
        #expect(scan.formats.problem == nil)
        let block = try #require(scan.formats.blocks.first)
        #expect(block.isPivot && !block.hasExtension)
        #expect(block.base == XMLCellAddress(row: 1, column: 2))
        #expect(
            block.rules == [
                ConditionalRule(
                    type: "cellIs", priority: 2,
                    attributes: [.init(name: "dxfId", value: "3"), .init(name: "operator", value: "equal")],
                    formulas: ["1"], hasExtension: false),
                ConditionalRule(
                    type: "colorScale", priority: 1, attributes: [],
                    children: "(colorScale(cfvo type:3:min)(cfvo type:3:num val:1:5)(color rgb:8:FF0000FF))",
                    hasExtension: false),
            ])
    }

    /// The formula of a threshold stands in an attribute, and counts in a rule nobody edits too.
    @Test(arguments: ["colorScale", "dataBar", "iconSet"]) func thresholdsThatReadAFormat(rule: String) throws {
        func outside(_ formula: String, _ wrapper: (String) -> String = { $0 }) throws -> [String] {
            let block =
                "<conditionalFormatting sqref=\"A1\"><cfRule type=\"\(rule)\" priority=\"1\"><\(rule)>"
                + "<cfvo type=\"min\"/><cfvo type=\"formula\" val=\"\(formula)\"/></\(rule)></cfRule></conditionalFormatting>"
            return try Array(scan("", after: wrapper(block)).formatFormulasOutsideCells)
        }
        let formula = "CELL(&quot;format&quot;,B5)"
        #expect(try outside(formula) == ["CELL(\"format\",B5)"])
        #expect(try outside("B5") == [])
        #expect(
            try outside(formula) {
                "<mc:AlternateContent><mc:Choice Requires=\"x\">\($0)</mc:Choice></mc:AlternateContent>"
            }
                == ["CELL(\"format\",B5)"])
    }

    @Test func pairWithAnExtendedRule() throws {
        let scan = try scan(
            "",
            after: "<conditionalFormatting sqref=\"A1\"><cfRule type=\"dataBar\" priority=\"1\"><dataBar/><extLst><ext>"
                + "<x14:id> {G} </x14:id></ext></extLst></cfRule></conditionalFormatting><extLst><ext>"
                + "<x14:conditionalFormattings><x14:conditionalFormatting><x14:cfRule type=\"dataBar\" id=\"{G}\"/>"
                + "<x14:cfRule type=\"expression\" priority=\"4\" id=\"{H}\"><xm:f>CELL(\"type\",A1)</xm:f></x14:cfRule>"
                + "<xm:sqref>A1:A3 C1</xm:sqref></x14:conditionalFormatting><x14:conditionalFormatting>"
                + "<x14:cfRule priority=\"5\" id=\"{I}\"/></x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>"
        )
        let rule = try #require(scan.formats.blocks.first?.rules.first)
        #expect(rule.hasExtension && rule.extensionIDs == ["{G}"])
        let areas = try [area("A1:A3"), area("C1")]
        #expect(
            scan.formats.extended == [
                ExtendedRule(id: "{G}", priority: nil, areas: areas),
                ExtendedRule(id: "{H}", priority: 4, areas: areas),
                ExtendedRule(id: "{I}", priority: 5, areas: nil),
            ])
        #expect(scan.formatFormulasOutsideCells == ["CELL(\"type\",A1)"])
        #expect(scan.cost.rules == 4)
    }

    /// What nobody knows is never compared.
    @Test(arguments: [
        ("new=\"1\"", ""), ("", "<extLst/>"), ("", "<x14:any/>"), ("", "<iconSet new=\"1\"/>"),
        ("", "<dataBar><extLst/></dataBar>"), ("", "<dataBar>text</dataBar>"),
    ])
    func unknownMarkupOfARule(attributes: String, children: String) throws {
        let scan = try scan(
            "",
            after: "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\" \(attributes)>"
                + "\(children)</cfRule></conditionalFormatting>")
        #expect(scan.formats.blocks.first?.rules.first?.hasExtension == true)
        #expect(scan.formats.problem == nil)
    }

    @Test func problems() throws {
        let block = "<conditionalFormatting sqref=\"A1\"><cfRule priority=\"1\"/></conditionalFormatting>"
        let wrapped = "<mc:AlternateContent><mc:Choice Requires=\"x14\">\(block)</mc:Choice></mc:AlternateContent>"
        #expect(try scan("", after: block + wrapped).formats.problem == .unexpectedMarkup)
        #expect(try scan("", after: block + wrapped).formats.ruleCount == 1)
        for (from, to) in [
            ("sqref=\"A1\"", ""), ("sqref=\"A1\"", "sqref=\"?\""), ("priority=\"1\"", ""), ("\"1\"", "\"a\""),
        ] {
            let broken = block.replacingOccurrences(of: from, with: to)
            #expect(try scan("", after: broken).formats.problem == .unreadable)
        }
        // cells that cannot be read do not stop RANGE-003
        #expect(try scan("<row r=\"0\"/>", after: block).formats.problem == nil)
    }
}

@Suite struct SheetScannerLimitTests {
    private static let rules = String(
        repeating:
            "<conditionalFormatting sqref=\"A1 B2\"><cfRule type=\"expression\" priority=\"1\"><formula>A1</formula>"
            + "</cfRule></conditionalFormatting>", count: 20)

    @Test(arguments: [
        MemoCost(rules: 19), MemoCost(ruleTextBytes: 100), MemoCost(areas: 39), MemoCost(formatFormulas: 0),
    ])
    func overTheLimit(tight: MemoCost) throws {
        // the one figure under test is tight, the others are not
        func open(_ value: Int, _ wide: Int) -> Int { value > 0 ? value : wide }
        let isFormula = tight == .zero
        let limit = MemoCost(
            rules: open(tight.rules, 1000), ruleTextBytes: open(tight.ruleTextBytes, 1 << 20),
            areas: open(tight.areas, 1000), formatFormulas: isFormula ? 0 : 10)
        let text = sheet("<row><c><f>CELL(A1,A1)</f></c></row>", after: Self.rules)
        let scan = try scan(Array(text.utf8), limit: limit)
        #expect(scan.isOverLimit && !scan.hasReadableCells)
        #expect(!scan.cost.fits(in: limit))
        #expect(scan.formats == SheetFormats() && scan.formatFormulas.isEmpty)
        #expect(try !Self.fits(text).isOverLimit)
    }

    private static func fits(_ text: String) throws -> SheetScan { try XLModulesTests.scan(Array(text.utf8)) }

    /// Users of ordinary shared formulas are not held, however many there are.
    @Test func sharedFormulasCostNothing() throws {
        let rows = (1...2_000).map {
            "<row><c><f t=\"shared\" si=\"\($0)\" ref=\"A\($0)\">1</f></c><c><f t=\"shared\" si=\"\($0)\"/></c></row>"
        }
        #expect(try scan(rows.joined()).cost == .zero)
    }
}

// MARK: - fixtures against the reference

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Every worksheet of a fixture, through the memo; nil for a workbook with binary sheets.
private func scans(_ fixture: String) async throws -> [String: SheetScan]? {
    let gate = await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    var result: [String: SheetScan] = [:]
    for entry in context.sheets.entries where entry.kind == .worksheet {
        guard let part = entry.part else { continue }
        guard part.rawValue.hasSuffix(".xml") else { return nil }
        result[part.rawValue.hasPrefix("/") ? String(part.rawValue.dropFirst()) : part.rawValue] =
            try await SheetScanner.scan(part, of: package, context: context)
    }
    #expect(await !context.memo.isLimitExceeded)
    return result
}

@Suite struct SheetScannerFixtureTests {
    @Test func range001() async throws {
        var compared = 0
        var boundaries = 0
        for (file, expected) in try expectations("RANGE-001") {
            guard let sheets = expected["sheets"]?.object else { continue }
            let scans = try #require(try await scans("RANGE-001/\(file)"))
            for (part, sheet) in sheets {
                let scan = try #require(scans[part], "\(file) \(part)")
                #expect(scan.hasReadableCells && scan.formats.problem == nil, "\(file)")
                // only some fixtures name the boundary; for the others the size of the tail speaks
                if let boundary = sheet["boundary"]?.string.flatMap({ SheetRangeText.areas($0)?.first }) {
                    #expect(scan.boundary.maxRow == boundary.lastRow, "\(file) \(part)")
                    #expect(scan.boundary.maxColumn == boundary.lastColumn, "\(file) \(part)")
                    boundaries += 1
                }
                let kept = sheet["keptCells"]?.array?.filter { $0.array?.last?.string != "otherMarkup" } ?? []
                let removed = sheet["removedCells"]?.array ?? []
                // the tail of a sheet without data is counted, and left alone
                if scan.boundary.maxRow == 0 {
                    #expect(scan.tail.cells > 0 && removed.isEmpty, "\(file) \(part)")
                } else {
                    #expect(scan.tail.cells == Int64(kept.count + removed.count), "\(file) \(part)")
                }
                compared += 1
            }
        }
        #expect(compared >= 25 && boundaries >= 6)
    }

    /// A workbook blocked for its formulas gives the resolver something to look at.
    @Test func blockedByFormulas() async throws {
        for (file, expected) in try expectations("RANGE-001") where file.hasPrefix("neg_cell_") {
            #expect(expected["blockers"]?.strings == ["formatDependentFormulas"])
            // here the sheet with the formula is the one nobody scans
            if file.hasPrefix("neg_cell_sheet_as_") { continue }
            // the relative name holds its `CELL` or its reference in workbook.xml, the call is in a cell all the same
            let scans = try #require(try await scans("RANGE-001/\(file)"))
            #expect(
                scans.values.contains { !$0.formatFormulas.isEmpty || !$0.formatFormulasOutsideCells.isEmpty },
                "\(file)")
        }
        let outside = try #require(try await scans("RANGE-001/neg_cell_shared_outside.xlsx"))
        let formula = try #require(outside.values.flatMap(\.formatFormulas).first)
        let range = try #require(formula.reference.flatMap { SheetRangeText.areas($0)?.first })
        let users = try #require(formula.users)
        #expect(
            users.lastRow > range.lastRow || users.lastColumn > range.lastColumn || users.firstRow < range.firstRow
                || users.firstColumn < range.firstColumn)
    }

    @Test func range002() async throws {
        let withoutWidth = [
            "pos_column_style.xlsx 7", "neg_column_without_width.xlsx 5", "neg_column_without_width.xlsx 7",
        ]
        var compared = 0
        for (file, expected) in try expectations("RANGE-002") {
            guard let alone = expected["alone"], file != "neg_no_data.xlsx" else { continue }
            let scan = try #require(try await scans("RANGE-002/\(file)")?.values.first)
            let rows = (alone["rows"]?.array?.count ?? 0) + (alone["rowsKept"]?.array?.count ?? 0)
            #expect(scan.tail.styledRows == Int64(rows), "\(file)")
            // a `col` without a width is no candidate: Excel hides it
            let columns = scan.columns.filter {
                ($0.style ?? 0) > 0 && $0.last > scan.boundary.maxColumn
                    && !withoutWidth.contains("\(file) \($0.first)")
            }
            #expect(
                columns.count == (alone["cols"]?.array?.count ?? 0) + (alone["colsKept"]?.array?.count ?? 0), "\(file)")
            compared += 1
        }
        #expect(compared >= 14)
    }

    @Test func range003() async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-003") {
            guard let sheet = expected["sheet"] else { continue }
            let scan = try #require(try await scans("RANGE-003/\(file)")?.values.first)
            let isOdd = file == "neg_alternate_content.xlsx"
            #expect(scan.formats.problem == (isOdd ? .unexpectedMarkup : nil), "\(file)")
            let rules = scan.formats.blocks.flatMap(\.rules)
            let priorities = Set(rules.map(\.priority))
            for row in (sheet["removed"]?.array ?? []) + (sheet["kept"]?.array ?? []) {
                let priority = try #require(row.array?.first?.int)
                #expect(priorities.contains(priority), "\(file) \(priority)")
            }
            let broken = rules.filter { $0.formulas.contains { $0.contains("#REF!") } }
            #expect(broken.count == sheet["brokenReferences"]?.int, "\(file)")
            #expect(scan.cost.rules == rules.count + scan.formats.extended.count, "\(file)")
            compared += 1
        }
        #expect(compared >= 27)
    }
}

// MARK: - names and links (NAME-001, LINK-001; design 4.2, 4.2)

private struct Mentioned: Equatable, CustomStringConvertible {
    var names: [String] = []
    var held: [UInt32] = []
    var fixed: [UInt32] = []
    var counts: [UInt32: Int] = [:]
    var indirect = ""

    init(
        _ names: [String] = [], held: [UInt32] = [], fixed: [UInt32] = [], counts: [UInt32: Int] = [:],
        indirect: String = ""
    ) {
        (self.names, self.held, self.fixed, self.counts, self.indirect) = (names, held, fixed, counts, indirect)
    }

    init(_ use: WordUse, _ table: NameTable?) {
        use.texts.visit { text in
            #expect(use.texts.contains(text))
            if let table { names.append(String(decoding: table.key(ofText: text), as: UTF8.self)) }
        }
        names.sort()
        held = use.links.held
        fixed = use.links.fixed
        counts = Dictionary(uniqueKeysWithValues: use.links.counts.map { ($0.number, $0.count) })
        indirect = use.computesIndirect ? "computed" : use.callsIndirect ? "constant" : ""
    }

    var description: String { "\(names) held \(held) fixed \(fixed) counts \(counts) \(indirect)" }
}

private func table(_ names: [String]) -> NameTable {
    var builder = NameTable.Builder()
    for name in names { builder.add(name, localSheetId: nil, isHidden: false, isMacro: false, body: "1") }
    return builder.finished()
}

/// What a sheet mentions of `names`, and that nothing else of the scan depends on the search.
private func mentioned(
    _ names: [String], _ bytes: [UInt8], step: Int = .max, limits: ReadLimits = ReadLimits()
) throws -> Mentioned {
    let names = table(names)
    func scanned(_ search: WordSearch) throws -> SheetScan {
        try SheetScanner.scan(limits: limits, search: search) { SlowSource(bytes, step: step) }
    }
    var scan = try scanned(WordSearch(names: names, hasLinks: true))
    let use = try #require(scan.words)
    scan.words = nil
    #expect(String(describing: scan) == String(describing: try scanned(WordSearch(names: nil, hasLinks: false))))
    return Mentioned(use, names)
}

private func mentioned(
    _ names: [String] = [], before: String = "", _ rows: String = "", after: String = ""
) throws -> Mentioned {
    try mentioned(names, Array(sheet(before: before, rows, after: after).utf8))
}

private func cell(_ formula: String) -> String { "<row><c><f>\(formula)</f><v>1</v></c></row>" }

@Suite struct SheetScannerWordTests {
    /// Every sheet of the fixtures as `read_sheet` of `Tools/name001_measure.py` reads it; `counts` are by hand.
    @Test func fixtures() async throws {
        let everyPlace = [Mentioned(["incell", "incf", "indv", "inlink", "inx14"])]
        let expected: [String: [Mentioned]] = [
            "LINK-001/neg_column_heading_moves.xlsx": [Mentioned(held: [5], counts: [5: 1])],
            "LINK-001/neg_ole_link_moves.xlsx": [Mentioned(held: [2], fixed: [2])],
            "LINK-001/neg_string_literal.xlsx": [Mentioned(held: [2, 3], counts: [3: 1])],
            "LINK-001/neg_unknown_and_known.xlsx": [Mentioned(held: [2], fixed: [2], counts: [2: 1])],
            "LINK-001/neg_unknown_place.xlsx": [Mentioned(held: [2], fixed: [2])],
            "LINK-001/neg_used_everywhere.xlsx": [Mentioned(held: [1], counts: [1: 1])],
            "LINK-001/neg_utf16_sheet.xlsx": [Mentioned(held: [2], fixed: [2])],
            "LINK-001/pos_after_names.xlsx": [Mentioned(["live"], held: [3], counts: [3: 1])],
            "LINK-001/pos_chart_shift.xlsx": [Mentioned(held: [2, 3], counts: [2: 1, 3: 1])],
            "LINK-001/pos_column_heading.xlsx": [Mentioned(held: [5], counts: [5: 1])],
            "LINK-001/pos_groups_link_held.xlsx": [Mentioned(["text"], held: [3], counts: [3: 1])],
            "LINK-001/pos_link_with_part.xlsx": [Mentioned(held: [1], counts: [1: 1])],
            "LINK-001/pos_ole_link.xlsx": [Mentioned(held: [1], fixed: [1])],
            "LINK-001/pos_printer_plist.xlsx": [Mentioned(held: [2], counts: [2: 1])],
            "LINK-001/pos_renumber_forms.xlsx": [Mentioned(held: [2, 3], counts: [2: 3, 3: 3])],
            "LINK-001/pos_structured_column.xlsx": [Mentioned(held: [2, 3, 4], counts: [4: 1])],
            "LINK-001/pos_unused_last.xlsx": [Mentioned(held: [1], counts: [1: 1])],
            "LINK-001/pos_x14_validation.xlsx": [Mentioned(held: [2], counts: [2: 1])],
            "NAME-001/neg_case.xlsx": [Mentioned(["used", "моёимя"])],
            "NAME-001/neg_column_quotes.xlsx": [Mentioned(["rate", "target"])],
            "NAME-001/neg_evaluate.xlsm": [Mentioned(["calc"])],
            "NAME-001/neg_every_place.xlsx": everyPlace,
            // no relationship of a sheet leads to its sheet
            "NAME-001/neg_hyperlink_address_lying.xlsx": [],
            "NAME-001/neg_indirect.xlsx": [Mentioned(["bytext"], indirect: "computed")],
            "NAME-001/neg_indirect_constant.xlsx": [Mentioned(["rate", "total"], indirect: "constant")],
            "NAME-001/neg_indirect_in_name.xlsx": [Mentioned(["calc"])],
            "NAME-001/neg_indirect_in_rule.xlsx": [Mentioned(indirect: "computed")],
            "NAME-001/neg_name_to_sheet.xlsx": [Mentioned(["sheet1", "start", "start1", "start2"])],
            "NAME-001/neg_places_custom_xml.xlsx": everyPlace, "NAME-001/neg_places_custom_xml_data.xlsx": everyPlace,
            "NAME-001/neg_places_data.xlsx": everyPlace, "NAME-001/neg_places_data_blanks.xlsx": everyPlace,
            "NAME-001/neg_places_data_strict.xlsx": everyPlace, "NAME-001/neg_places_data_utf16.xlsx": everyPlace,
            "NAME-001/neg_string_literal.xlsx": [Mentioned(["mentioned"])],
            "NAME-001/neg_unicode_form.xlsx": [Mentioned(["café", "йод"])],
            "NAME-001/neg_unusual_case.xlsx": [Mentioned(["id", "strasse"])],
            "NAME-001/pos_chain.xlsx": [Mentioned(["top"])],
            "NAME-001/pos_hyperlink_constant.xlsx": [Mentioned(["named"])],
            "NAME-001/pos_printer_plist.xlsx": [Mentioned(["used"])],
            "NAME-001/pos_ref_error.xlsx": [Mentioned(["badused"])],
            "NAME-001/pos_scope.xlsx": [Mentioned(["rate"]), Mentioned(["rate"]), Mentioned(["other", "third"])],
            "NAME-001/pos_unused.xlsx": [Mentioned(["used"])],
            "NAME-001/pos_utf16_sheet.xlsx": [Mentioned(["inwide"])],
        ]
        var compared = 0
        for card in ["NAME-001", "LINK-001"] {
            for (file, _) in try expectations(card) {
                let name = "\(card)/\(file)"
                let gate = await preflight(Fixtures.url(name), limits: ReadLimits(), log: SilentLog())
                let context = try #require(gate.context)
                let table = try await WordSearch.load(from: #require(gate.package), context: context).names
                let scans = try #require(try await scans(name))
                let found = try scans.sorted { $0.key < $1.key }.map { Mentioned(try #require($0.value.words), table) }
                #expect(found == expected[name] ?? [Mentioned()], "\(name)")
                compared += 1
            }
        }
        #expect(compared == 87)
    }

    @Test func aBookWithoutNamesAndLinksIsNotSearched() async throws {
        #expect(try scan(cell("[1]Data!A1+Rate")).words == nil)
        for scan in try #require(try await scans("RANGE-003/excel_cf_base.xlsx")).values { #expect(scan.words == nil) }
    }

    /// A name counts wherever it stands, also in markup nobody knows.
    @Test(arguments: [
        "<c r=\"A1\"><f>RATE*2</f></c>", "<c r=\"A1\"><f t=\"array\" ref=\"A1\">\"Rate\"</f></c>",
        "<c r=\"A1\"><f>Ra<!-- -->t&#101;</f></c>", "<c r=\"A1\"><f><![CDATA[Rate]]></f></c>",
        "<c r=\"A1\"><extLst><ext uri=\"u\"><x14:y z=\"Rate\"/></ext></extLst></c>",
        "<c r=\"A1\"><x14:y>1</x14:y><x14:y>=Rate</x14:y></c>",
        "<mc:AlternateContent><mc:Choice Requires=\"Rate\"/></mc:AlternateContent>",
        "<extLst><x14:y>(Rate)</x14:y></extLst>",
    ])
    func aNameInARow(cells: String) throws {
        #expect(try mentioned(["Rate"], "<row r=\"1\">\(cells)</row>") == Mentioned(["rate"]))
    }

    @Test(arguments: [
        "<hyperlinks><hyperlink ref=\"A1\" location=\"Rate\"/></hyperlinks>",
        "<headerFooter><oddHeader>&amp;C\"Rate\"</oddHeader></headerFooter>",
        "<scenarios><scenario name=\"x\" x14:new=\"Rate\"/></scenarios>",
        "<controls><mc:AlternateContent><mc:Choice Requires=\"x14\"><control><controlPr linkedCell=\"Rate\"/>"
            + "</control></mc:Choice></mc:AlternateContent></controls>",
        "<conditionalFormatting sqref=\"A1\"><cfRule type=\"dataBar\" priority=\"1\"><dataBar>"
            + "<cfvo type=\"formula\" val=\"Rate\"/></dataBar></cfRule></conditionalFormatting>",
        "<extLst><ext><x14:sparkline><xm:f>Rate</xm:f></x14:sparkline></ext></extLst>",
        "<extLst><ext><u:a xmlns:u=\"urn:u\">x<u:b/>Rate<u:b/></u:a></ext></extLst>",
        "<extLst><ext><x14:conditionalFormatting><x14:cfRule><xm:f>Rate</xm:f></x14:cfRule><xm:sqref>A1</xm:sqref>"
            + "</x14:conditionalFormatting></ext></extLst>",
        "<sheetData><row><c><v>Rate</v></c></row></sheetData>",
    ])
    func aNameAroundTheCells(markup: String) throws {
        for bytes in [Array(sheet("", after: markup).utf8), utf16(sheet("", after: markup))] {
            for step in [1, .max] {
                #expect(try mentioned(["Rate"], bytes, step: step) == Mentioned(["rate"]))
            }
        }
    }

    /// Values, texts of cells and their known attributes are no mention; neither are names of other books and sheets.
    @Test func noMention() throws {
        let rows =
            "<row r=\"1\" x14:a=\"Rate\"><c r=\"A1\" t=\"str\"><f>[1]!Rate+Rate!A1+Rates+#REF!</f><v>Rate</v></c>"
            + "<c t=\"inlineStr\"><is><r><t>Rate</t></r></is></c></row>"
        #expect(try mentioned(["Rate", "REF"], rows) == Mentioned(held: [1], counts: [1: 1]))
    }

    @Test(arguments: [
        ("INDIRECT(\"Rate\")", "constant"), ("indirect ( \"a\"\"b\" ,1)", "constant"), ("INDIRECT(A1)", "computed"),
        ("INDIRECT(\"R\"&amp;\"ate\")", "computed"), ("INDIRECT(", "computed"), ("INDIRECT(\"R", "computed"),
        ("MY_INDIRECT(A1)", ""), ("INDIRECTLY(A1)", ""), ("INDIRECT", ""), ("\"INDIRECT(A1)\"", "computed"),
        ("MAP(A1:A2,_xleta.INDIRECT)", "computed"), ("INDIRECT(\"a\")+INDIRECT(A1)", "computed"),
        ("1+\u{A0}INDIRECT(A1)", "computed"), ("A1\u{2009}INDIRECT(A1)", "computed"),
        ("INDIRECT\u{A0}(A1)", "computed"), ("INDIRECT\u{3000}(\u{A0}\"Rate\"\u{A0})", "constant"),
        ("INDIRECT(\u{202F}A1)", "computed"), ("InDirect\t\n (A1)", "computed"), ("INDIRECT&#13;&#10;(A1)", "computed"),
        ("_xlfn.INDIRECT(A1)", "computed"), ("_xlfn._xlws.indirect(A1)", "computed"),
        ("\u{A0}_XLFN.INDIRECT\u{A0}(A1)", "computed"), ("MY_xlfn.INDIRECT(A1)", ""), ("My.INDIRECT(A1)", ""),
        ("ÉINDIRECT(A1)", ""), ("INDIRECT\u{A0}", ""),
    ])
    func indirect(formula: String, expected: String) throws {
        #expect(try mentioned(["X"], cell(formula)).indirect == expected)
        let rule =
            "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\"><formula>\(formula)"
            + "</formula></cfRule></conditionalFormatting>"
        #expect(try mentioned(["X"], after: rule).indirect == expected)
    }

    @Test(arguments: [
        ("[2]Data!A1+'[2]My &amp; Data'!A1+[7]!Rate", Mentioned(held: [2, 7], counts: [2: 2, 7: 1])),
        ("&apos;[2]It&apos;&apos;s&apos;!A1", Mentioned(held: [2], counts: [2: 1])),
        ("&#91;2]Data!A1+[3]Data!A1", Mentioned(held: [2, 3], fixed: [2], counts: [3: 1])),
        ("<![CDATA[[2]Data!A1]]>", Mentioned(held: [2], fixed: [2])),
        ("[2]Da<!-- -->ta!A1", Mentioned(held: [2], fixed: [2])),
        ("\"[2]\"&amp;Tab[3]", Mentioned(held: [2, 3])), ("[0]!Rate", Mentioned()),
        ("[20000]!a+[20001]!a", Mentioned(held: [20_000], counts: [20_000: 1])),
        ("[2 ]Data!A1", Mentioned()), ("{[2]", Mentioned(held: [2], fixed: [2])),
        ("1+\u{A0}[2]Data!A1", Mentioned(held: [2], counts: [2: 1])),
        ("Tab[2]Data!A1+Tab[[#All],[3]:[4]]+Tab[@[5]]", Mentioned(held: [2, 3, 4, 5], fixed: [2])),
    ])
    fileprivate func numbersOfACell(formula: String, expected: Mentioned) throws {
        for step in [1, .max] {
            #expect(try mentioned([], Array(sheet(cell(formula)).utf8), step: step) == expected)
        }
        // without the bytes nothing can be edited
        let wide = try mentioned([], utf16(sheet(cell(formula))))
        #expect(wide.held == expected.held && wide.counts.isEmpty)
        #expect(Set(wide.fixed) == Set(expected.fixed).union(expected.counts.keys))
    }

    @Test(arguments: [
        (
            "<controls><control><controlPr macro=\"[2]!Run\"/></control></controls>",
            Mentioned(held: [2], counts: [2: 1])
        ),
        (
            "<controls><control><controlPr macro=\"&#91;2]!Run\"/></control></controls>",
            Mentioned(held: [2], fixed: [2])
        ),
        ("<control macro=\"[2]!Run\"/>", Mentioned(held: [2], fixed: [2])),
        ("<oleObjects><oleObject link=\"[2]!''''\"/></oleObjects>", Mentioned(held: [2], fixed: [2])),
        ("<headerFooter><oddHeader>[2]</oddHeader></headerFooter>", Mentioned(held: [2], fixed: [2])),
        (
            "<dataValidations><dataValidation prompt=\"[3]\" sqref=\"A1\"><formula1>[2]D!A1</formula1></dataValidation>"
                + "</dataValidations>", Mentioned(held: [2, 3], fixed: [3], counts: [2: 1])
        ),
        (
            "<extLst><ext><x14:sparkline><xm:f>[2]D!A1</xm:f><xm:sqref>A1</xm:sqref></x14:sparkline></ext></extLst>",
            Mentioned(held: [2], counts: [2: 1])
        ),
        ("<extLst><ext><x14:y><xm:g>[2]D!A1</xm:g></x14:y></ext></extLst>", Mentioned(held: [2], fixed: [2])),
        (
            "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\"><formula>[2]D!A1</formula>"
                + "<formula>[2]D!A2</formula></cfRule></conditionalFormatting>", Mentioned(held: [2], counts: [2: 2])
        ),
        ("<extLst><xm:f>[2]D!A1<x14:y>[3]D!A1</x14:y></xm:f></extLst>", Mentioned(held: [2, 3], fixed: [2, 3])),
    ])
    fileprivate func numbersAroundTheCells(markup: String, expected: Mentioned) throws {
        for step in [1, .max] {
            #expect(try mentioned([], Array(sheet("", after: markup).utf8), step: step) == expected)
        }
    }

    /// What was not read to its end is not known, never empty.
    @Test func anUnfinishedSheetGivesNoAnswer() throws {
        let search = WordSearch(names: table(["Rate"]), hasLinks: true)
        let other = Array("<dialogsheet xmlns=\"\(main)\"/>".utf8)
        #expect(try SheetScanner.scan(limits: ReadLimits(), search: search) { MemoryByteSource(other) }.words == nil)
        let merged = Array(sheet("", after: "<mergeCells><mergeCell ref=\"A1:B2\"/></mergeCells>").utf8)
        let tight = MemoCost(rules: 0, ruleTextBytes: 0, areas: 0, formatFormulas: 0)
        let over = try SheetScanner.scan(limits: ReadLimits(), limit: tight, search: search) {
            MemoryByteSource(merged)
        }
        #expect(over.isOverLimit && over.words == nil)
    }

    /// Few met names of many are kept as a list, many as bits.
    @Test func setsOfTexts() throws {
        let names = (0..<1000).map { "Name_\($0)" }
        for count in [0, 1, 3, 7, 8, 9, 200, 1000] {
            let rows = names.prefix(count).map(cell).joined()
            #expect(try mentioned(names, rows).names == names.prefix(count).map { $0.lowercased() }.sorted())
        }
    }
}

@Suite struct SheetScannerStyleTests {
    @Test func stylesOfCellsRowsAndColumns() throws {
        let scan = try scan(
            before: "<cols><col min=\"1\" max=\"2\" style=\"7\"/></cols>",
            "<row r=\"1\" s=\"5\"><c r=\"A1\" s=\"3\"/><c r=\"B1\"/></row><row r=\"2\" s=\" 6 \" customFormat=\"1\"/>")
        #expect((0..<10).filter(scan.usedStyles.contains) == [3, 5, 6, 7])
    }

    @Test(arguments: [1, 9, 4096])
    func mentionsOfStyles(step: Int) throws {
        let bytes = Array(sheet("", after: "<extLst><a dataCellStyle=\"x\"/></extLst>").utf8)
        let search = StyleSearch(guids: [])
        let found = try SheetScanner.scan(limits: ReadLimits(), styles: search) { SlowSource(bytes, step: step) }
        #expect(found.styleMentions == StyleMentionHits(mayNameStyle: true))
        let plain = try SheetScanner.scan(limits: ReadLimits(), styles: search) {
            SlowSource(Array(sheet("").utf8), step: step)
        }
        #expect(plain.styleMentions == StyleMentionHits())
        #expect(try scan(bytes).styleMentions == nil)
    }

    /// A UTF-16 sheet is read a second time, and searched then; one over the limits is not searched to its end.
    @Test func mentionsOfOtherSheets() throws {
        let text = sheet("", after: "<extLst><a dataCellStyle=\"x\"/></extLst>")
        let search = StyleSearch(guids: [])
        let wide = try SheetScanner.scan(limits: ReadLimits(), styles: search) { SlowSource(utf16(text), step: .max) }
        #expect(wide.refusal == .encoding)
        #expect(wide.styleMentions?.mayNameStyle == true)
        let over = try SheetScanner.scan(
            limits: ReadLimits(), limit: MemoCost(areas: 0), styles: search
        ) {
            SlowSource(Array(sheet("", after: "<mergeCells><mergeCell ref=\"A1:B2\"/></mergeCells>").utf8), step: .max)
        }
        #expect(over.isOverLimit)
        #expect(over.styleMentions == nil)
    }
}
