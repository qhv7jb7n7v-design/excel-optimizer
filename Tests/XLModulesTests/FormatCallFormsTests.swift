import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let sheet1 = PartName(rawValue: "/xl/worksheets/sheet1.xml")

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// One way to write a formula that asks for the format of `S1!H10`, an empty cell past the data. `S1!K20` is another one,
/// and nobody asks for it.
struct FormatCallForm: Sendable, CustomTestStringConvertible {
    enum Outcome: Sendable {
        /// The cell stays, named in the plan by its area.
        case area
        /// Nothing says which cell it is: no cell of the workbook may go.
        case blocked
        /// The call does not ask for a format: the cell may go.
        case free
    }

    let testDescription: String
    let outcome: Outcome
    /// In `S1!A2`.
    var formula = ""
    var attributes = ""
    /// In `S2!B1`.
    var other = ""
    var names = ""
    var rows = ""
    var after = ""

    init(
        _ name: String, _ outcome: Outcome, _ formula: String = "", attributes: String = "", other: String = "",
        names: String = "", rows: String = "", after: String = ""
    ) {
        testDescription = name
        self.outcome = outcome
        self.formula = formula
        self.attributes = attributes
        self.other = other
        self.names = names
        self.rows = rows
        self.after = after
    }
}

/// L2 does not look for `CELL` and `GET.CELL` itself: it believes the areas of the plan (`DeclaredEdit.keep`). So a form
/// that the module missed would pass both. Every form anybody thought of is here with what the plan must say of it: a
/// new one belongs here too, and one of these that stops being seen fails.
@Suite struct FormatCallFormsTests {
    private static func rule(_ range: String, _ formula: String) -> String {
        "<conditionalFormatting sqref=\"\(range)\"><cfRule type=\"expression\" priority=\"1\"><formula>\(formula)"
            + "</formula></cfRule></conditionalFormatting>"
    }

    private static func validation(_ range: String, _ formula: String) -> String {
        "<dataValidations count=\"1\"><dataValidation type=\"custom\" sqref=\"\(range)\"><formula1>\(formula)"
            + "</formula1></dataValidation></dataValidations>"
    }

    private static func name(_ name: String, _ body: String, _ attributes: String = "") -> String {
        "<definedName name=\"\(name)\"\(attributes)>\(body)</definedName>"
    }

    static let forms: [FormatCallForm] = [
        .init("plain", .area, "CELL(\"format\",H10)"),
        .init("small letters", .area, "cell(\"format\",H10)"),
        .init("absolute", .area, "CELL(\"format\",$H$10)"),
        .init("a range", .area, "CELL(\"format\",H10:H12)"),
        .init("a column", .area, "CELL(\"format\",H:H)"),
        .init("a row", .area, "CELL(\"format\",10:10)"),
        .init("brackets", .blocked, "CELL(\"format\",(H10))"),
        .init("its own sheet by name", .area, "CELL(\"format\",'S1'!H10)"),
        .init("from another sheet", .area, other: "CELL(\"format\",S1!H10)"),
        .init("through sheets", .blocked, other: "CELL(\"format\",S1:S2!H10)"),
        .init("INDEX", .blocked, "CELL(\"format\",INDEX(H:H,10))"),
        .init("IF", .blocked, "CELL(\"format\",IF(TRUE,H10,A1))"),
        .init("CHOOSE", .blocked, "CELL(\"format\",CHOOSE(1,H10))"),
        .init("LET", .blocked, "LET(x,H10,CELL(\"format\",x))"),
        .init("LET as it is stored", .blocked, "_xlfn.LET(_xlpm.x,H10,CELL(\"format\",_xlpm.x))"),
        .init("LAMBDA", .blocked, "_xlfn.LAMBDA(_xlpm.x,CELL(\"format\",_xlpm.x))(H10)"),
        .init("a name of the cell", .area, "CELL(\"format\",nm)", names: name("nm", "S1!$H$10")),
        .init("the call in a name", .area, "fm", names: name("fm", "CELL(\"format\",S1!$H$10)")),
        .init(
            "the call in a name, from another sheet", .area, other: "fm", names: name("fm", "CELL(\"format\",S1!$H$10)")
        ),
        .init(
            "a name of the sheet", .area, "CELL(\"format\",nm)", names: name("nm", "S1!$H$10", " localSheetId=\"0\"")),
        .init(
            "the second cell of a shared formula", .area, "CELL(\"format\",H9)",
            attributes: " t=\"shared\" ref=\"A2:A3\" si=\"0\"",
            rows: "<row r=\"3\"><c r=\"A3\"><f t=\"shared\" si=\"0\"/><v>0</v></c></row>"),
        .init("a spill", .blocked, "CELL(\"format\",H10#)"),
        .init("one of a column", .blocked, "CELL(\"format\",@H:H)"),
        .init("an intersection", .blocked, "CELL(\"format\",H:H 10:10)"),
        .init("a union", .blocked, "CELL(\"format\",(A1,H10))"),
        .init("a range up to INDEX", .blocked, "CELL(\"format\",H10:INDEX(H:H,12))"),
        .init("OFFSET", .blocked, "CELL(\"format\",OFFSET(A1,9,7))"),
        .init("INDIRECT", .blocked, "CELL(\"format\",INDIRECT(\"H10\"))"),
        .init("the kind in a cell", .area, "CELL(A1,H10)"),
        .init("color", .area, "CELL(\"color\",H10)"),
        .init("width", .free, "CELL(\"width\",H10)"),
        .init("contents", .free, "CELL(\"contents\",H10)"),
        .init("a prefix", .area, "_xlfn.CELL(\"format\",H10)"),
        .init("a blank before the bracket", .area, "CELL (\"format\",H10)"),
        .init("a formatting rule", .blocked, after: rule("A1", "CELL(\"format\",H10)=\"P0\"")),
        .init("a data validation", .blocked, after: validation("A1", "CELL(\"format\",H10)=\"P0\"")),
        .init("a data validation of more cells", .blocked, after: validation("A1:A9", "CELL(\"format\",H2)=\"P0\"")),
        .init("a formatting rule of more cells", .blocked, after: rule("A1:A9", "CELL(\"format\",H2)=\"P0\"")),
        .init("an array formula", .area, "CELL(\"format\",H10)", attributes: " t=\"array\" ref=\"A2\""),
        .init("the call in a relative name", .blocked, "rn", names: name("rn", "CELL(\"format\",S1!H9)")),
        .init("GET.CELL in a name", .blocked, "gc", names: name("gc", "GET.CELL(7,S1!$H$10)")),
        .init("GET.CELL in a relative name", .blocked, "gc", names: name("gc", "GET.CELL(7,S1!H9)")),
        .init("EVALUATE", .blocked, "ev", names: name("ev", "EVALUATE(\"CELL(\"\"format\"\",S1!H10)\")")),
        .init("no call", .free, "SUM(H10)"),
    ]

    private func book(_ form: FormatCallForm) -> [UInt8] {
        let formula = { (cell: String, attributes: String, text: String) in
            text.isEmpty ? "" : "<c r=\"\(cell)\"><f\(attributes)>\(text)</f><v>0</v></c>"
        }
        let first =
            "<worksheet xmlns=\"\(main)\"><sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\">"
            + "<c r=\"A1\"><v>1</v></c><c r=\"B1\"><v>2</v></c></row>"
            + "<row r=\"2\">\(formula("A2", form.attributes, form.formula))</row>\(form.rows)"
            + "<row r=\"10\"><c r=\"H10\" s=\"1\"/></row><row r=\"20\"><c r=\"K20\" s=\"1\"/></row></sheetData>\(form.after)</worksheet>"
        let second =
            "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c>"
            + "\(formula("B1", "", form.other))</row></sheetData></worksheet>"
        let relations = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let types = "application/vnd.openxmlformats-officedocument.spreadsheetml."
        let relation = { (id: Int, type: String, target: String) in
            "<Relationship Id=\"rId\(id)\" Type=\"\(relations)/\(type)\" Target=\"\(target)\"/>"
        }
        let package = "http://schemas.openxmlformats.org/package/2006/"
        let list = { (items: String) in "<Relationships xmlns=\"\(package)relationships\">\(items)</Relationships>" }
        return zip([
            PackagePart(
                "[Content_Types].xml",
                "<Types xmlns=\"\(package)content-types\"><Default Extension=\"rels\" "
                    + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                    + [
                        ("workbook", "sheet.main"), ("styles", "styles"), ("worksheets/sheet1", "worksheet"),
                        ("worksheets/sheet2", "worksheet"),
                    ].map { "<Override PartName=\"/xl/\($0).xml\" ContentType=\"\(types)\($1)+xml\"/>" }.joined()
                    + "</Types>"),
            PackagePart("_rels/.rels", list(relation(1, "officeDocument", "xl/workbook.xml"))),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(main)\" xmlns:r=\"\(relations)\"><sheets><sheet name=\"S1\" sheetId=\"1\" r:id=\"rId1\"/>"
                    + "<sheet name=\"S2\" sheetId=\"2\" r:id=\"rId2\"/></sheets>"
                    + (form.names.isEmpty ? "" : "<definedNames>\(form.names)</definedNames>") + "</workbook>"),
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                list(
                    relation(1, "worksheet", "worksheets/sheet1.xml")
                        + relation(2, "worksheet", "worksheets/sheet2.xml")
                        + relation(3, "styles", "styles.xml"))),
            // format 1 shows a number in another way and nothing in an empty cell
            PackagePart(
                "xl/styles.xml",
                "<styleSheet xmlns=\"\(main)\"><fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>"
                    + "<fills count=\"1\"><fill><patternFill patternType=\"none\"/></fill></fills><borders count=\"1\"><border/>"
                    + "</borders><cellStyleXfs count=\"1\"><xf/></cellStyleXfs><cellXfs count=\"2\"><xf xfId=\"0\"/>"
                    + "<xf numFmtId=\"9\" xfId=\"0\" applyNumberFormat=\"1\"/></cellXfs></styleSheet>"),
            PackagePart("xl/worksheets/sheet1.xml", first), PackagePart("xl/worksheets/sheet2.xml", second),
        ])
    }

    @Test(arguments: forms)
    func thePlanNamesTheCell(form: FormatCallForm) async throws {
        try await withFile(book(form), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let package = try #require(gate.package)
            let context = try #require(gate.context)
            let output = try await RangeTrimOptimizer().propose(package, context: context)
            let edit = output.opportunities.flatMap(\.changeSet.changes).compactMap { change -> SheetEdit? in
                guard change.part == sheet1, case .editSheet(let edit) = change.action else { return nil }
                return edit
            }.first
            guard form.outcome != .blocked else {
                #expect(output.opportunities.isEmpty)
                return
            }
            let found = try #require(edit)
            let declared = try #require(DeclaredEdit(found, related: []))
            let isNamed = declared.keep.contains {
                $0.firstRow <= 10 && 10 <= $0.lastRow && $0.firstColumn <= 8 && 8 <= $0.lastColumn
            }
            #expect(isNamed == (form.outcome == .area))
            // with the area in the plan the check misses the cell, without it nobody would
            var copy = String(decoding: try bytes(package.stream(sheet1)), as: UTF8.self)
            copy = copy.replacing("<row r=\"20\"><c r=\"K20\" s=\"1\"/></row>", with: "")
            let isRefused = try await !differences(package, context, found, copy: copy).isEmpty
            copy = copy.replacing("<row r=\"10\"><c r=\"H10\" s=\"1\"/></row>", with: "")
            let isRefusedWithoutIt = try await !differences(package, context, found, copy: copy).isEmpty
            #expect(form.outcome == .area ? !isRefused && isRefusedWithoutIt : isRefused && !isRefusedWithoutIt)
        }
    }

    private func bytes(_ source: some ByteSource) throws -> [UInt8] {
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
            if count == 0 { return result }
            result += buffer[..<count]
        }
    }

    private func differences(
        _ package: any ReadOnlyPackage, _ context: AnalysisContext, _ edit: SheetEdit, copy: String
    ) async throws -> [L2Difference] {
        let styles = try L2Styles.read(
            package.stream(PartName(rawValue: "/xl/styles.xml")), limits: context.limits)
        let bytes = Array(copy.utf8)
        return try await DeclaredChanges.check(
            sheet1, source: L2SheetSource(sheet1, in: package),
            copy: L2SheetSource { () throws(PartReadError) -> any ByteSource in MemoryByteSource(bytes) },
            sourceStyles: styles, copyStyles: styles, related: L2Related(), edit: edit, limits: context.limits)
    }
}
