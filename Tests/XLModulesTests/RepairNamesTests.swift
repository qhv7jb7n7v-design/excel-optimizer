import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// The corrections of REPAIR-001 that reach over the whole workbook: a new name of a sheet, a name for each sheet, and
// what happens when two of them meet at one place. The fixtures have the plain cases.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let old = "Sales by region and quarter, plan 2026"
private let new = "Sales by region and quarter, pl"

/// Two sheets, the first with `name`.
private func book(
    _ name: String = old, second: String = "Second", names: String = "", rows: String = "", after: String = "",
    more: [PackagePart] = [], links: String = ""
) -> [PackagePart] {
    var parts = smallWorkbook(
        workbook: "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets>"
            + "<sheet name=\"\(name)\" sheetId=\"1\" r:id=\"r1\"/><sheet name=\"\(second)\" sheetId=\"2\" r:id=\"r2\"/>"
            + "</sheets>\(names.isEmpty ? "" : "<definedNames>\(names)</definedNames>")</workbook>",
        sheet: "<worksheet xmlns=\"\(main)\"><sheetData>\(rows)</sheetData>\(after)</worksheet>")
    parts[3] = PackagePart(
        "xl/_rels/workbook.xml.rels",
        "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
            + "<Relationship Id=\"r2\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet2.xml\"/>\(links)"
            + "</Relationships>")
    parts.append(
        PackagePart("xl/worksheets/sheet2.xml", "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"))
    return parts + more
}

private struct NoCauses: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] { [] }
}

private struct Repaired {
    let proposal: ContentProposal
    /// The parts of the copy that differ; empty when the workbook cannot be repaired.
    var parts: [String: String] = [:]
}

private func repair(_ book: [PackagePart], _ answers: ContentAnswers = ContentAnswers()) async throws -> Repaired {
    try await withFile(zip(book), extension: "xlsx") { url in
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package as? ZipPackage)
        let proposal = try await RepairFixer().propose(package, context: context, answers: answers)
        var result = Repaired(proposal: proposal)
        guard proposal.leftovers.isEmpty, !proposal.fixes.isEmpty else { return result }
        let plan = try ContentPlanner(gate).plan(proposal, mode: .repair)
        for (part, patches) in try ContentCutter.locate(plan, in: package, limits: ReadLimits()).parts {
            let source = PatchedSource(
                MemoryByteSource(try package.stream(part).readAll(maxBytes: 1 << 24)), patches: patches)
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while case let count = try buffer.withUnsafeMutableBytes({ try source.read(into: $0) }), count > 0 {
                bytes += buffer[..<count]
            }
            result.parts[part.rawValue] = String(decoding: bytes, as: UTF8.self)
        }
        return result
    }
}

private func left(_ repaired: Repaired) -> [String] {
    repaired.proposal.leftovers.map { "\($0.cause.rawValue) \($0.reason.rawValue)" }
}

private let first = SheetKey.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))

// MARK: 8

@Test func typedNameTakesThePlaceOfTheSuggestion() async throws {
    let rows = "<row r=\"1\"><c r=\"A1\"><f>'\(old)'!B2+1</f><v>1</v></c></row>"
    let suggested = try await repair(book(rows: rows))
    let fix = try #require(suggested.proposal.fixes.first)
    #expect(suggested.proposal.fixes.count == 1)
    #expect(fix.input == .sheetName(sheet: first, suggested: new, taken: ["Second"]))
    #expect(suggested.parts["/xl/worksheets/sheet1.xml"]?.contains("<f>'\(new)'!B2+1</f><v>1</v>") == true)

    let typed = try await repair(book(rows: rows), ContentAnswers(sheetNames: [first: "Bob's plan"]))
    #expect(typed.proposal.fixes.first?.after?.value == "Bob's plan")
    #expect(typed.proposal.fixes.first?.input == fix.input)
    #expect(typed.parts["/xl/workbook.xml"]?.contains("name=\"Bob's plan\"") == true)
    #expect(typed.parts["/xl/worksheets/sheet1.xml"]?.contains("<f>'Bob''s plan'!B2+1</f>") == true)
}

@Test(
    "A name that Excel does not take is refused",
    arguments: [
        ("second", SheetNameProblem.taken), (" ", .empty), ("a/b", .forbiddenCharacters), ("'a", .edgeApostrophe),
        (String(repeating: "a", count: 32), .tooLong(32)),
    ])
func wrongTypedNameIsRefused(_ name: String, _ problem: SheetNameProblem) async throws {
    await #expect(throws: ContentError.invalidSheetName(first, problem)) {
        try await repair(book(), ContentAnswers(sheetNames: [first: name]))
    }
}

@Test func typedNameTakesASuggestionAway() async throws {
    let other = SheetKey.part(PartName(rawValue: "/xl/worksheets/sheet2.xml"))
    let repaired = try await repair(book(second: old + "!"), ContentAnswers(sheetNames: [other: new.uppercased()]))
    let names = repaired.proposal.fixes.compactMap(\.after?.value)
    #expect(names == ["Sales by region and quarter (2)", new.uppercased()])
}

/// A break of a line inside a name, forbidden characters, and what a cut leaves at the end.
@Test(
    "A suggested name is one that Excel takes",
    arguments: [
        "Twenty nine and one break, x_x000a_abcdef", "_x000A__X0041_ and _x0042_x0043_ and more words",
        "a/x0041\\ and then some more words here", String(repeating: "'", count: 39),
        "Thirty characters, one mark: '' '' 'more", String(repeating: "_x0020_", count: 6),
        "one\u{7}two\u{85}three\u{FFFF}four and more words", "Sheet [1]: a*b?c, and many more words",
    ])
func suggestedNameIsAllowed(_ name: String) {
    for isTaken in [false, true] {
        var asked = 0
        let short = SheetRenames.short(name) { _ in
            asked += 1
            return !isTaken || asked > 11
        }
        #expect(SheetNameRule.check(short, taken: []) == nil, "\(short)")
    }
}

@Test func suggestionWithoutTheBreakMayBeTypedBack() async throws {
    let name = "Twenty nine and one break, x_x000a_abcdef"
    let repaired = try await repair(book(name), ContentAnswers(sheetNames: [first: "Twenty nine and one break, x ab"]))
    #expect(
        repaired.proposal.fixes.first?.input
            == .sheetName(sheet: first, suggested: "Twenty nine and one break, x ab", taken: ["Second"]))
    await #expect(throws: ContentError.invalidSheetName(first, .forbiddenCharacters)) {
        try await repair(book(name), ContentAnswers(sheetNames: [first: "break, x_x000a_ab"]))
    }
}

@Test func nameWithoutSheetShowsEverySheet() async throws {
    let name = "<definedName name=\"Rate\">$A$1</definedName>"
    #expect(
        try await repair(book("One", names: name)).proposal.fixes.first?.after?.value == "'One'!$A$1\n'Second'!$A$1")
    var many = book("One", names: name)
    let more = (3...12).map { "<sheet name=\"Sheet \($0)\" sheetId=\"\($0)\" r:id=\"r\($0)\"/>" }.joined()
    let links = (3...12).map {
        "<Relationship Id=\"r\($0)\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet\($0).xml\"/>"
    }.joined()
    many[2] = PackagePart(
        many[2].name, String(decoding: many[2].data, as: UTF8.self).replacing("</sheets>", with: more + "</sheets>"))
    many[3] = PackagePart(
        many[3].name,
        String(decoding: many[3].data, as: UTF8.self).replacing("</Relationships>", with: links + "</Relationships>"))
    many += (3...12).map {
        PackagePart("xl/worksheets/sheet\($0).xml", "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>")
    }
    let after = try #require(try await repair(many).proposal.fixes.first?.after?.value)
    let sheets = ["One", "Second"] + (3...12).map { "Sheet \($0)" }
    #expect(after == sheets.map { "'\($0)'!$A$1" }.joined(separator: "\n"))
}

@Test func oneTextWithTwoCausesIsWrittenOnce() async throws {
    // rounding and a reference in one formula; a value that is no number beside a reference
    let rows =
        "<row r=\"1\"><c r=\"A1\"><f>FLOOR('\(old)'!B2,1,1)</f><v>1</v></c>"
        + "<c r=\"B1\"><f>'\(old)'!B2</f><v>NaN</v></c><c r=\"C1\"><f>'\(old)'!B2+$f5a$5</f><v>3</v></c></row>"
    let names =
        "<definedName name=\"Rate\" function=\"false\">$A$1</definedName>"
        + "<definedName name=\"Areas\">'\(old)'!$A$1;'\(old)'!$C$1</definedName><definedName name=\"Empty\"/>"
    let repaired = try await repair(book(names: names, rows: rows))
    #expect(left(repaired).isEmpty)
    let sheet = try #require(repaired.parts["/xl/worksheets/sheet1.xml"])
    #expect(sheet.contains("<c r=\"A1\"><f>_xlfn.FLOOR.MATH('\(new)'!B2,1,1)</f></c>"))
    #expect(sheet.contains("<c r=\"B1\"><f>'\(new)'!B2</f></c><c r=\"C1\"><v>3</v></c>"))
    let workbook = try #require(repaired.parts["/xl/workbook.xml"])
    #expect(
        workbook.contains(
            "<definedName name=\"Rate\" function=\"false\" localSheetId=\"0\">'\(new)'!$A$1</definedName>"
                + "<definedName name=\"Rate\" function=\"false\" localSheetId=\"1\">'Second'!$A$1</definedName>"))
    #expect(workbook.contains("<definedName name=\"Areas\">'\(new)'!$A$1,'\(new)'!$C$1</definedName>"))
    #expect(!workbook.contains(old))
    // the list says what is written
    let texts = repaired.proposal.fixes.filter { $0.kind != .longSheetName }.compactMap(\.after?.value)
    #expect(!texts.contains { $0.contains(old) })
}

@Test func sharedFormulaIsRenamedOnceOrLeft() async throws {
    let rows =
        "<row r=\"1\"><c r=\"A1\"><f t=\"shared\" ref=\"A1:A2\" si=\"0\">'\(old)'!B1</f><v>1</v></c></row>"
        + "<row r=\"2\"><c r=\"A2\"><f t=\"shared\" si=\"0\"/><v>1</v></c></row>"
    let repaired = try await repair(book(rows: rows))
    #expect(repaired.proposal.fixes.map(\.kind) == [.longSheetName])
    // a shared formula with the name of a sheet is a cause by itself (K10), and nobody corrects it
    guard OpeningRule(rawValue: "sharedFormula") == nil else {
        #expect(left(repaired).allSatisfy { $0.hasPrefix("A-09.sharedFormula") } && !left(repaired).isEmpty)
        return
    }
    #expect(repaired.parts["/xl/worksheets/sheet1.xml"]?.contains(rows.replacing(old, with: new)) == true)
}

@Test func roundingOutsideAPlainCellIsLeft() async throws {
    let shared = "<row r=\"1\"><c r=\"A1\"><f t=\"shared\" ref=\"A1:A2\" si=\"0\">FLOOR(B1,1,1)</f><v>1</v></c></row>"
    let rule =
        "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\">"
        + "<formula>FLOOR(A1,1,1)</formula></cfRule></conditionalFormatting>"
    let wanted = ["A-09.argumentCount notSupported"]
    #expect(left(try await repair(book("One", rows: shared))) == wanted)
    #expect(left(try await repair(book("One", after: rule))) == wanted)
    let name = "<definedName name=\"Rate\">FLOOR(1,1,1)</definedName>"
    #expect(left(try await repair(book("One", names: name))) == wanted)
}

@Test func locationIsCorrectedHoweverItIsWritten() async throws {
    let links = [
        "'\(old)'!A1", "#'\(old)'!A1", "\(old)!A1",
    ].map { "<hyperlink ref=\"A1\" location=\"\($0)\"/>" }.joined()
    let repaired = try await repair(book(after: "<hyperlinks>\(links)</hyperlinks>"))
    #expect(left(repaired).isEmpty)
    let sheet = try #require(repaired.parts["/xl/worksheets/sheet1.xml"])
    #expect(sheet.components(separatedBy: "'\(new)'!A1\"").count == 4)
}

@Test(
    "The old name in an unknown place leaves the workbook as it is",
    arguments: [
        "<row r=\"1\"><c><f>'\(old)'!B2</f></c></row>",  // a cell without an address
        "<row r=\"1\"><c r=\"A1\"><f>1</f></c><c r=\"A1\"><f>'\(old)'!B2</f></c>"
            + "<c r=\"A1\"><f>'\(old)'!B3</f></c></row>",
        "<row r=\"1\"><c r=\"A1\"><f>\(old)!B2</f></c></row>",  // no formula Excel could have written
    ])
func unclearPlaceIsLeft(_ rows: String) async throws {
    let repaired = try await repair(book(rows: rows))
    #expect(left(repaired).contains("A-09.longSheetName unknownMention"))
}

@Test func nameOfAnotherPlaceIsLeft() async throws {
    let after =
        "<hyperlinks><hyperlink ref=\"A1\" location=\"Second!A1\" tooltip=\"to \(old)\"/></hyperlinks>"
    #expect(left(try await repair(book(after: after))) == ["A-09.longSheetName unknownMention"])
    // of another workbook, though it is spelled alike
    let more = PackagePart(
        "xl/externalLinks/externalLink1.xml",
        "<externalLink xmlns=\"\(main)\"><externalBook><sheetNames><sheetName val=\"\(old)\"/></sheetNames>"
            + "</externalBook></externalLink>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/externalLink\" Target=\"externalLinks/externalLink1.xml\"/>"
    let repaired = try await repair(book(more: [more], links: link))
    #expect(!repaired.parts.keys.contains("/xl/externalLinks/externalLink1.xml"))
    #expect(repaired.proposal.fixes.map(\.kind) == [.longSheetName])
}

@Test func textsThatOnlyTheirAuthorCanCorrectAreCounted() async throws {
    let connections = PackagePart(
        "xl/connections.xml",
        "<connections xmlns=\"\(main)\"><connection id=\"1\" name=\"c\"><dbPr connection=\"x\" "
            + "command=\"SELECT * FROM [\(old)$]\"/></connection></connections>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/connections\" Target=\"connections.xml\"/>"
    let rows = "<row r=\"1\"><c r=\"A1\"><f>INDIRECT(\"'\(old)'!A1\")</f></c></row>"
    let repaired = try await repair(book(rows: rows, more: [connections], links: link))
    let mentions = try #require(repaired.proposal.fixes.first).mentions
    #expect(mentions.map(\.kind) == [.connection, .formulaText] && mentions.allSatisfy { $0.count == 1 })
    #expect(repaired.parts.keys.sorted() == ["/xl/workbook.xml"])
}

/// The name of the sheet may stand in the cell: nobody can tell, so the person is told.
@Test(
    "A formula that takes the sheet from a cell is told about",
    arguments: [
        ("INDIRECT(A1)", 1), ("HYPERLINK(A1)", 1), ("INDIRECT(\"'\"&amp;A1&amp;\"'!B2\")", 1),
        ("SUM(indirect( A1 ))", 1),
        ("INDIRECT(\"Second!A1\")", 0), ("HYPERLINK(\"https://a.example\")", 0), ("\"INDIRECT\"&amp;A1", 0),
        ("INDIRECT(\"'\(old)'!\"&amp;A1)", 1), ("SUM(A1:B2)", 0),
    ])
func computedAddressIsTold(_ formula: String, _ count: Int) async throws {
    let rows = "<row r=\"2\"><c r=\"C2\"><f>\(formula)</f></c></row>"
    let repaired = try await repair(book(rows: rows))
    let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
    let wanted = count == 0 ? [] : [ContentMention(kind: .formulaText, part: sheet, count: count)]
    #expect(left(repaired).isEmpty && repaired.proposal.fixes.map(\.mentions) == [wanted])
    #expect(repaired.parts.keys.sorted() == ["/xl/workbook.xml"])
}

@Test func nameThatComputesAnAddressIsTold() async throws {
    let repaired = try await repair(
        book(names: "<definedName name=\"Picked\">INDIRECT(Second!$A$1)</definedName>"))
    #expect(repaired.proposal.fixes.first?.mentions.map(\.part.rawValue) == ["/xl/workbook.xml"])
    // no new name, no word about it
    #expect(
        try await repair(book("One", rows: "<row r=\"1\"><c r=\"C1\"><f>INDIRECT(A1)</f></c></row>")).proposal.fixes
            .isEmpty)
}

@Test func nameWithTwoEndsCannotBeRenamed() async throws {
    let repaired = try await repair(book("Sales [2026] by region and quarter, plan"))
    #expect(left(repaired) == ["A-09.longSheetName ambiguous"])
    #expect(repaired.proposal.fixes.isEmpty)
}

// MARK: 13

@Test func nameUsedOutsideTheSheetsIsLeft() async throws {
    let chart = PackagePart(
        "xl/charts/chart1.xml",
        "<c:chartSpace xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:f>[0]!Rate</c:f>"
            + "</c:chartSpace>")
    let name = "<definedName name=\"Rate\">$A$1</definedName>"
    #expect(left(try await repair(book("One", names: name, more: [chart]))) == ["A-09.nameWithoutSheet unknownMention"])
    // a longer word is another name
    let other = PackagePart(chart.name, String(decoding: chart.data, as: UTF8.self).replacing("Rate", with: "Rates"))
    #expect(left(try await repair(book("One", names: name, more: [other]))).isEmpty)
}

@Test func nameWithoutSheetGoesToEverySheetWithoutOneOfItsOwn() async throws {
    let names =
        "<definedName name=\"rate\" localSheetId=\"1\">Second!$B$9</definedName>"
        + "<definedName name=\"Rate\" hidden=\"1\" comment=\"a &amp; b\">SUM($A$1:$A$3,$C$1)</definedName>"
    let repaired = try await repair(book("My data", names: names))
    #expect(repaired.proposal.fixes.map(\.kind) == [.nameWithoutSheet])
    #expect(
        repaired.parts["/xl/workbook.xml"]?.contains(
            "Second!$B$9</definedName><definedName name=\"Rate\" hidden=\"1\" comment=\"a &amp; b\" "
                + "localSheetId=\"0\">SUM('My data'!$A$1:$A$3,'My data'!$C$1)</definedName></definedNames>") == true)
}

@Test(
    "What an address without a sheet means has to be certain",
    arguments: ["A1", "$A1", "$A$1:B$2", "$A$1+$B:$B"])
func unclearAddressIsLeft(_ body: String) async throws {
    let repaired = try await repair(book("One", names: "<definedName name=\"Rate\">\(body)</definedName>"))
    #expect(repaired.proposal.fixes.isEmpty)
    #expect(left(repaired).contains("A-09.nameWithoutSheet ambiguous"))
}

// MARK: 12

@Test func longTextNamesEveryCellThatShowsIt() async throws {
    let strings = PackagePart(
        "xl/sharedStrings.xml",
        "<sst xmlns=\"\(main)\"><si><t>x</t></si><si><t>\(String(repeating: "a", count: 40_000))</t></si></sst>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/sharedStrings\" Target=\"sharedStrings.xml\"/>"
    let shown = "<v>1</v></c>"
    let rows =
        "<row r=\"2\"><c r=\"B2\" t=\"s\">\(shown)<c t=\"s\"><v>0</v></c><c t=\"s\">\(shown)</row>"
        + "<row><c r=\"A3\">\(shown)<c r=\"C3\" t=\"s\">\(shown)</row>"
    var parts = book("One", rows: rows, more: [strings], links: link)
    let second = try #require(parts.firstIndex { $0.name == "xl/worksheets/sheet2.xml" })
    parts[second] = PackagePart(
        parts[second].name,
        "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"7\"><c r=\"E7\" t=\"s\">\(shown)</row></sheetData></worksheet>"
    )
    let repaired = try await repair(parts)
    let fix = try #require(repaired.proposal.fixes.first)
    func place(_ number: Int, _ name: String, _ from: (Int, Int), _ to: (Int, Int), _ count: Int) -> ContentPlace {
        .cells(
            sheet: .part(PartName(rawValue: "/xl/worksheets/sheet\(number).xml")), name: .userName(name),
            range: CellArea(firstRow: from.0, firstColumn: from.1, lastRow: to.0, lastColumn: to.1), count: count)
    }
    #expect(repaired.proposal.fixes.count == 1 && left(repaired).isEmpty)
    #expect(fix.place == place(1, "One", (2, 2), (3, 4), 3))
    #expect(fix.alsoAt == [place(2, "Second", (7, 5), (7, 5), 1)])
}

@Test func longTextWithoutACellHasThePlaceOfItsPart() async throws {
    let text = String(repeating: "a", count: 40_000)
    let strings = PackagePart(
        "xl/sharedStrings.xml", "<sst xmlns=\"\(main)\"><si><t>x</t></si><si><t>\(text)</t></si></sst>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/sharedStrings\" Target=\"sharedStrings.xml\"/>"
    let repaired = try await repair(book("One", more: [strings], links: link))
    let fix = try #require(repaired.proposal.fixes.first)
    #expect(fix.place == .part(PartName(rawValue: "/xl/sharedStrings.xml")) && fix.alsoAt.isEmpty)
    #expect(fix.before?.value == text && fix.after?.value.utf16.count == 32_767)
}

/// A number with spaces is a number. One that is none may be meant for the text all the same: nobody can say which
/// cells lose their end.
@Test(
    "The number of a shared string is read as Excel may read it",
    arguments: [
        ("<v> 1 </v>", 2), ("<v>\n1\t</v>", 2), ("<v>01</v>", 2), ("<v>0</v>", 1), ("<v/>", 1), ("<v>1.0</v>", nil),
        ("<v>one</v>", nil),
    ] as [(String, Int?)])
func stringNumberIsRead(_ value: String, _ count: Int?) async throws {
    let strings = PackagePart(
        "xl/sharedStrings.xml",
        "<sst xmlns=\"\(main)\"><si><t>x</t></si><si><t>\(String(repeating: "a", count: 40_000))</t></si></sst>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/sharedStrings\" Target=\"sharedStrings.xml\"/>"
    let rows = "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>1</v></c><c r=\"B1\" t=\"s\">\(value)</c></row>"
    let repaired = try await repair(book("One", rows: rows, more: [strings], links: link))
    guard let count else {
        #expect(left(repaired) == ["A-09.longText unreadable"])
        return
    }
    let fix = try #require(repaired.proposal.fixes.first)
    guard case .cells(_, _, let area, let shown) = fix.place else { return #expect(Bool(false), "no cells") }
    #expect(left(repaired).isEmpty && shown == count && area.lastColumn == count)
}

// MARK: nothing is written that is there already

@Test(
    "A filter that says blank already only loses its empty value",
    arguments: [
        ("", " blank=\"1\""), (" blank=\"0\"", " blank=\"1\""), (" blank=\"1\"", nil), (" blank=\"true\"", nil),
    ]
        as [(String, String?)])
func filterMayHaveItsBlank(_ blank: String, _ changed: String?) async throws {
    func after(_ blank: String, _ value: String) -> String {
        "<autoFilter ref=\"A1:A3\"><filterColumn colId=\"0\"><filters\(blank)>\(value)<filter val=\"b\"/></filters>"
            + "</filterColumn></autoFilter>"
    }
    let repaired = try await repair(book("One", after: after(blank, "<filter val=\"\"/>")))
    #expect(repaired.proposal.fixes.map(\.edits.count) == [changed == nil ? 1 : 2])
    #expect(repaired.parts["/xl/worksheets/sheet1.xml"]?.contains(after(changed ?? blank, "")) == true)
}

@Test("A list that says one font already only gets it", arguments: [("0", 2), ("1", 1)])
func listMayHaveItsCount(_ count: String, _ edits: Int) async throws {
    let styles = PackagePart(
        "xl/styles.xml",
        "<styleSheet xmlns=\"\(main)\"><fonts count=\"\(count)\"/><fills count=\"1\"><fill/></fills>"
            + "<borders count=\"1\"><border/></borders><cellXfs count=\"1\"><xf fontId=\"0\"/></cellXfs></styleSheet>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/styles\" Target=\"styles.xml\"/>"
    let repaired = try await repair(book("One", more: [styles], links: link))
    #expect(left(repaired).isEmpty && repaired.proposal.fixes.map(\.edits.count) == [edits])
    #expect(repaired.parts["/xl/styles.xml"]?.contains("<fonts count=\"1\"><font/></fonts>") == true)
}

@Test("Merges with the right count only lose the second one", arguments: [("2", 2), ("1", 1)])
func mergesMayHaveTheirCount(_ count: String, _ edits: Int) async throws {
    let merge = "<mergeCell ref=\"A1:B2\"/>"
    let repaired = try await repair(book("One", after: "<mergeCells count=\"\(count)\">\(merge)\(merge)</mergeCells>"))
    #expect(repaired.proposal.fixes.map(\.edits.count) == [edits])
    #expect(
        repaired.parts["/xl/worksheets/sheet1.xml"]?.contains("<mergeCells count=\"1\">\(merge)</mergeCells>") == true)
}

/// The size of the main font goes to a font without one; which font is the main one may be written with spaces.
@Test("The main font is read or left", arguments: [("0", " 1 ", "12"), ("0", "x", nil)] as [(String, String, String?)])
func mainFontIsRead(_ style: String, _ font: String, _ size: String?) async throws {
    let styles = PackagePart(
        "xl/styles.xml",
        "<styleSheet xmlns=\"\(main)\"><fonts count=\"3\"><font><sz val=\"9\"/></font><font><sz val=\"12\"/></font>"
            + "<font><sz val=\"0\"/></font></fonts><fills count=\"1\"><fill/></fills><borders count=\"1\"><border/></borders>"
            + "<cellStyleXfs count=\"1\"><xf fontId=\"\(font)\"/></cellStyleXfs><cellXfs count=\"1\"><xf fontId=\"0\"/>"
            + "</cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"\(style)\" builtinId=\"0\"/></cellStyles>"
            + "</styleSheet>")
    let link = "<Relationship Id=\"r9\" Type=\"\(office)/styles\" Target=\"styles.xml\"/>"
    let repaired = try await repair(book("One", more: [styles], links: link))
    #expect(repaired.proposal.fixes.first { $0.kind == .fontSize }?.after?.value == size)
    #expect(left(repaired).contains("A-09.fontSize ambiguous") == (size == nil))
}

/// On the sheet of ` 1 ` there is a name of that spelling; of a sheet nobody can read, nobody knows.
@Test(
    "A name of another sheet may say it with spaces",
    arguments: [(" 1 ", "'One'!$A$1"), ("x", nil)] as [(String, String?)])
func sheetOfANameIsRead(_ sheet: String, _ after: String?) async throws {
    let names =
        "<definedName name=\"Rate\">$A$1</definedName>"
        + "<definedName name=\"rate\" localSheetId=\"\(sheet)\">Second!$B$9</definedName>"
    let repaired = try await repair(book("One", names: names))
    #expect(repaired.proposal.fixes.first?.after?.value == after)
    #expect(left(repaired) == (after == nil ? ["A-09.nameWithoutSheet ambiguous"] : []))
}

// MARK: a lost part nobody needs

/// Alone they are no cause; beside one, no copy could be written with the lost link in it.
@Test func lostPropertiesGoWithAnotherRepair() async throws {
    func damaged(_ name: String, _ kind: String, _ target: String) -> [PackagePart] {
        var parts = book(name)
        let start = "<Relationship "
        let lost = "<Relationship Id=\"p\" Type=\"\(kind)\" Target=\"\(target)\"/>"
        let root = String(decoding: parts[1].data, as: UTF8.self)
        parts[1] = PackagePart(parts[1].name, root.replacing(start, with: lost + start, maxReplacements: 1))
        return parts
    }
    let metadata = "http://schemas.openxmlformats.org/package/2006/relationships/metadata"
    for (kind, target) in [
        ("\(office)/extended-properties", "docProps/app.xml"), ("\(office)/custom-properties", "docProps/custom.xml"),
        ("\(metadata)/core-properties", "docProps/core.xml"), ("\(metadata)/thumbnail", "docProps/thumbnail.wmf"),
    ] {
        let healthy = try await repair(damaged("One", kind, target))
        #expect(healthy.proposal.fixes.isEmpty && left(healthy).isEmpty)

        let repaired = try await repair(damaged(old, kind, target))
        #expect(left(repaired).isEmpty)
        #expect(repaired.proposal.fixes.map(\.kind) == [.longSheetName, .propertiesLost])
        let fix = try #require(repaired.proposal.fixes.last)
        #expect(fix.place == .part(PartName(rawValue: "/_rels/.rels")) && fix.loss == .none)
        #expect(repaired.parts["/_rels/.rels"] == String(decoding: book(old)[1].data, as: UTF8.self))
    }
    // another link that leads nowhere stops the repair as before
    let other = try await repair(damaged(old, "\(office)/styles", "xl/styles.xml"))
    #expect(left(other) == ["A-01.brokenRelationship notSupported"])
    // the part is there under another spelling: the link is not lost
    let spelled =
        damaged(old, "\(office)/extended-properties", "docProps/my%20app.xml")
        + [PackagePart("docProps/my app.xml", "<Properties/>")]
    #expect(left(try await repair(spelled)) == ["A-01.brokenRelationship notLinked"])
}

/// The list, the report and the CSV are made of `after`.
@Test func typedNameIsInEveryFormulaOfTheList() async throws {
    let typed = "Bob's plan"
    let answers = ContentAnswers(sheetNames: [first: typed])
    let shown = "'Bob''s plan'!"
    func after(_ kind: FixKind, _ parts: [PackagePart]) async throws -> String {
        let repaired = try await repair(parts, answers)
        #expect(left(repaired).isEmpty)
        #expect(!repaired.proposal.fixes.contains { $0.after?.value.contains(new) == true })
        return try #require(repaired.proposal.fixes.first { $0.kind == kind }?.after?.value)
    }
    let names = "<definedName name=\"Areas\">'\(old)'!$A$1;Second!$A$1</definedName>"
    #expect(try await after(.nameSeparator, book(names: names)) == "\(shown)$A$1,Second!$A$1")
    let bare = "<definedName name=\"Rate\">$A$1</definedName>"
    #expect(try await after(.nameWithoutSheet, book(names: bare)) == "\(shown)$A$1\n'Second'!$A$1")
    let rounding = "<row r=\"1\"><c r=\"A1\"><f>FLOOR('\(old)'!B2)</f><v>1</v></c></row>"
    #expect(try await after(.argumentCount, book(rows: rounding)) == "_xlfn.FLOOR.MATH(\(shown)B2)")
}

/// The report of the corrected file, made with the real session, write and check.
@Test func reportOfTheCopyHasTheTypedName() async throws {
    let rounding = "<row r=\"1\"><c r=\"A1\"><f>FLOOR('\(old)'!B2)</f><v>1</v></c></row>"
    try await withFile(zip(book(rows: rounding)), extension: "xlsx") { url in
        let session = try RepairSession(
            source: await preflight(url, limits: ReadLimits(), log: SilentLog()), sourceURL: url,
            fixer: RepairFixer(), optimizers: [], audit: NoCauses())
        let suggested = try await session.proposal(ContentAnswers())
        #expect(suggested.fixes.map(\.after?.value) == [new, "_xlfn.FLOOR.MATH('\(new)'!B2)"])
        let answers = ContentAnswers(sheetNames: [first: "Mine"])
        let made = try await session.repair(
            answers, accepted: Set(ConsentKind.allCases), granted: [], progress: NoRepairProgress())
        let listed = try await session.proposal(answers)
        #expect(made.report.fixes.map(\.after?.value) == ["Mine", "_xlfn.FLOOR.MATH('Mine'!B2)"])
        #expect(made.report.fixes == listed.fixes)
        await session.discard()
    }
}

/// A name for each sheet, and a table that has the formula of its total already.
@Test func formulasWithoutAnEditAreRenamedToo() {
    var found = RepairFound()
    let lines = "'Old'!$A$1\nSecond!$A$1"
    for (kind, after) in [(FixKind.nameWithoutSheet, lines), (.totalsRow, "SUM(Old!A1:A2)"), (.longText, "Old!A1")] {
        found.add(RepairDraft(kind: kind, place: .workbook, after: .content(after), loss: .none, edits: []))
    }
    found.rewriteFormulas { RepairFormula($0).renaming { $0 == "Old" ? "Bob's plan" : nil } }
    #expect(
        found.drafts.map(\.after?.value) == [
            "'Bob''s plan'!$A$1\nSecond!$A$1", "SUM('Bob''s plan'!A1:A2)", "Old!A1",
        ])
}

// MARK: formulas

@Test(
    "A formula gets the new name of a sheet",
    arguments: [
        ("'Old name'!A1", "", "'New'!A1"), ("SUM(Old:Last!A1)", "Mine", "SUM('Mine:Last'!A1)"),
        ("SUM(Old:Last!A1)", "My data", "SUM('My data:Last'!A1)"), ("Old!A1", "R1C1", "'R1C1'!A1"),
        ("[1]Old!A1+Old!A1", "New", "[1]Old!A1+'New'!A1"), ("'[1]Old'!A1", "New", nil),
        ("'C:\\x\\[b.xlsx]Old'!A1", "New", nil), ("\"Old!A1\"&T[Old]", "New", nil), ("OLD!A1", "New", "'New'!A1"),
    ])
func formulaIsRenamed(_ formula: String, _ name: String, _ wanted: String?) {
    let better = RepairFormula(formula).renaming { word in
        switch word.lowercased() {
        case "old": name
        case "old name": "New"
        default: nil
        }
    }
    #expect(better == wanted)
}

@Test(
    "FLOOR and CEILING with one or three arguments",
    arguments: [
        ("FLOOR(A1,2)", "fine"), ("floor(A1,2,1)", "_xlfn.FLOOR.MATH(A1,2,1)"), ("FLOOR()", "unclear"),
        ("CEILING(SUM(A1,B1),{1,2;3,4},T[[a],[b]])", "_xlfn.CEILING.MATH(SUM(A1,B1),{1,2;3,4},T[[a],[b]])"),
        ("FLOOR(A1,1,2,3)", "unclear"), ("CEILING(A1)&\"FLOOR(1)\"", "_xlfn.CEILING.MATH(A1)&\"FLOOR(1)\""),
        ("_xlfn.FLOOR.MATH(A1)", "fine"),
    ])
func roundingIsJudged(_ formula: String, _ wanted: String) {
    let text =
        switch RepairFormula(formula).rounding {
        case .fine: "fine"
        case .unclear: "unclear"
        case .better(let text): text
        }
    #expect(text == wanted)
}

// MARK: what cannot be told is left, before a list is shown

@Test(
    "The root is the first tag, whatever stands before it",
    arguments: [
        ("<sst/>", "sst"), ("\u{FEFF}<?xml version=\"1.0\"?>\n<!-- <a> -->\n<x:sst xmlns:x=\"u\">", "sst"),
        ("<theme", nil), ("<!DOCTYPE a><a/>", nil), ("text", nil), ("", nil), ("<!-- open <sst/>", nil),
        ("<?open <sst/>", nil),
    ] as [(String, String?)])
func rootIsRead(_ text: String, _ root: String?) {
    #expect(PackageSearch.root(of: Array(text.utf8)) == root)
    let units = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    #expect(PackageSearch.root(of: units) == root)
}

@Test(
    "A cell whose place is not sure is not corrected",
    arguments: [
        "<row r=\"1\"><c r=\"A1\"><c r=\"B1\"/><f>FLOOR(1,2,3)</f></c></row>",
        "<row r=\"x\"><c r=\"A1\"><f>FLOOR(1,2,3)</f></c></row>",
    ])
func strangePlaceIsLeft(_ rows: String) async throws {
    let repaired = try await repair(book("One", rows: rows))
    #expect(repaired.proposal.fixes.isEmpty && left(repaired) == ["A-09.argumentCount ambiguous"])
}

@Test func nameOutsideItsListIsLeft() async throws {
    let repaired = try await repair(
        book("One", names: "</definedNames><definedName name=\"Rate\"/><definedNames>"))
    #expect(repaired.proposal.fixes.isEmpty)
}

@Test func formulaInRowWithoutNumberKeepsTheSheetName() async throws {
    let rows = "<row r=\"x\"><c r=\"A1\"><f>'\(old)'!B2+1</f><v>1</v></c></row>"
    #expect(try await left(repair(book(rows: rows))) == ["A-09.longSheetName unknownMention"])
}

/// The diagnosis could not tell whether the copy is sound, so the list must not promise one.
@Test func unreadableDrawingIsLeftOnlyNextToARepair() async throws {
    let drawing = PackagePart("xl/drawings/drawing1.xml", "<not closed")
    let merge = "<mergeCell ref=\"A1:B2\"/>"
    let repaired = try await repair(
        book("One", after: "<mergeCells count=\"2\">\(merge)\(merge)</mergeCells>", more: [drawing]))
    #expect(left(repaired) == ["A-09.damagedPart unreadable"])
    #expect(try await left(repair(book("One", more: [drawing]))).isEmpty)
}

@Test("A heading with a blank text of the list is another heading", arguments: ["", " "])
func blankHeadingIsShown(_ text: String) async throws {
    let strings = PackagePart("xl/sharedStrings.xml", "<sst xmlns=\"\(main)\"><si><t>\(text)</t></si></sst>")
    let table = PackagePart(
        "xl/tables/table1.xml",
        "<table xmlns=\"\(main)\" id=\"1\" name=\"T\" displayName=\"T\" ref=\"A1:A2\">"
            + "<tableColumns count=\"1\"><tableColumn id=\"1\" name=\"Qty\"/></tableColumns></table>")
    let rels = PackagePart(
        "xl/worksheets/_rels/sheet1.xml.rels",
        "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + "<Relationship Id=\"r1\" Type=\"\(office)/table\" Target=\"../tables/table1.xml\"/></Relationships>")
    var parts = book(
        "One", rows: "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c></row>",
        after: "<tableParts count=\"1\"><tablePart xmlns:r=\"\(office)\" r:id=\"r1\"/></tableParts>",
        more: [strings, table, rels],
        links: "<Relationship Id=\"r9\" Type=\"\(office)/sharedStrings\" Target=\"sharedStrings.xml\"/>")
    #expect(try await left(repair(parts)) == ["A-09.emptyHeading ambiguous"])
    let sheet =
        "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/"
        + "vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
    let types = String(decoding: parts[0].data, as: UTF8.self)
    parts[0] = PackagePart("[Content_Types].xml", types.replacing("</Types>", with: sheet + "</Types>"))
    let fix = try #require(try await repair(parts).proposal.fixes.first)
    #expect(fix.kind == .otherHeading && fix.before?.value == text && fix.after?.value == "Qty")
}

/// The core removes the chain together with a formula and refuses the whole list if the part may be something else.
@Test(
    "A chain that is not certain is named, not a bug",
    arguments: [
        ("calcChain", "/xl/calcChain.xml", 1), ("calcChain", "/xl/&amp;", 1), ("other", "/xl/calcChain.xml", 1),
        ("calcChain", "/xl/calcChain.xml", 2), ("calcChain", "/xl/calcChain.xml", 0),
    ])
func uncertainChainIsLeft(_ root: String, _ declared: String, _ count: Int) async throws {
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"
    let names = ["xl/calcChain.xml", "xl/chain2.xml"]
    let chains = names.prefix(max(count, 1)).map { PackagePart($0, "<\(root) xmlns=\"\(main)\"/>") }
    func workbook(_ formula: String) -> [PackagePart] {
        var parts = book(
            "One", rows: "<row r=\"1\"><c r=\"A1\"><f>\(formula)</f><v>1</v></c></row>", more: chains,
            links: names.prefix(count).enumerated().map {
                "<Relationship Id=\"r\($0 + 8)\" Type=\"\(office)/calcChain\" Target=\"/\($1)\"/>"
            }.joined())
        let types = String(decoding: parts[0].data, as: UTF8.self)
        let own =
            "<Override PartName=\"\(declared)\" ContentType=\"\(type)\"/>"
            + (count > 1 ? "<Override PartName=\"/\(names[1])\" ContentType=\"\(type)\"/>" : "")
        parts[0] = PackagePart("[Content_Types].xml", types.replacing("</Types>", with: own + "</Types>"))
        return parts
    }
    let repaired = try await repair(workbook("A5a$5"))
    let isCertain = root == "calcChain" && declared == "/xl/calcChain.xml" && count == 1
    #expect(
        left(repaired) == Array(repeating: "A-09.calcChain ambiguous", count: isCertain ? 0 : max(count, 1)))
    #expect(repaired.proposal.fixes.map(\.kind) == [.badAddress])
    // no formula goes, so nobody asks what the part is
    #expect(try await repair(workbook("A5")).proposal.leftovers.isEmpty)
}

// MARK: 33, and links without an `Id` of their own

private let bookLinks = "xl/_rels/workbook.xml.rels"

/// The workbook of `book`, changed by texts of its parts.
private func changed(_ parts: [PackagePart], _ changes: [(part: String, old: String, new: String)]) -> [PackagePart] {
    changes.reduce(into: parts) { parts, change in
        for index in parts.indices where parts[index].name == change.part {
            let text = String(decoding: parts[index].data, as: UTF8.self)
            #expect(text.contains(change.old), "\(change.old)")
            parts[index] = PackagePart(change.part, text.replacing(change.old, with: change.new))
        }
    }
}

private let styleLink = "<Relationship Id=\"\" Type=\"\(office)/styles\" Target=\"styles.xml\"/>"
private let stylePart = PackagePart("xl/styles.xml", "<styleSheet xmlns=\"\(main)\"/>")

/// Its second sheet is one by its type too, so it can be found again.
private func linkedBook(_ name: String = "One", more: [PackagePart] = [], links: String = "") -> [PackagePart] {
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"
    return changed(
        book(name, more: more, links: links),
        [
            (
                "[Content_Types].xml", "</Types>",
                "<Override PartName=\"/xl/worksheets/sheet2.xml\" ContentType=\"\(type)\"/></Types>"
            )
        ])
}

/// Of the workbook: `Id` and target, in the order of the file.
private func links(_ repaired: Repaired) throws -> [String] {
    let text = try #require(repaired.parts["/" + bookLinks])
    return text.matches(of: #/<Relationship Id="([^"]*)"[^>]*Target="([^"]*)"/#).map { "\($0.output.1) \($0.output.2)" }
}

@Test("A sheet never gets an empty or a repeated id", arguments: ["", "s1"])
func sheetGetsItsLinkBack(_ id: String) async throws {
    let other = styleLink.replacing("Id=\"\"", with: "Id=\"\(id)\"")
    let repaired = try await repair(
        changed(linkedBook("One", more: [stylePart], links: other), [(bookLinks, "Id=\"r2\"", "Id=\"\(id)\"")]))
    #expect(left(repaired).isEmpty)
    // of two equal ids the second is alone when the sheet has its own
    #expect(repaired.proposal.fixes.map(\.kind) == (id.isEmpty ? [.lostSheetLink, .emptyLinkID] : [.lostSheetLink]))
    #expect(Set(repaired.parts.keys) == ["/" + bookLinks])
    let style = id.isEmpty ? "rId1" : "s1"
    #expect(try links(repaired) == ["r1 worksheets/sheet1.xml", "r2 worksheets/sheet2.xml", "\(style) styles.xml"])
}

@Test("Who is meant by an id is not guessed")
func unclearIDIsLeft() async throws {
    let source = linkedBook("One", more: [stylePart], links: styleLink)
    // something else names the id of the sheet, or the empty one
    for (old, new) in [
        ("</workbook>", "<externalReferences><externalReference r:id=\"r2\"/></externalReferences></workbook>"),
        ("</workbook>", "<externalReferences><externalReference r:id=\"\"/></externalReferences></workbook>"),
    ] {
        let unclear = try await repair(
            changed(source, [(bookLinks, "Id=\"r2\"", "Id=\"\""), ("xl/workbook.xml", old, new)]))
        #expect(left(unclear).contains("A-02.sheetPartMissing ambiguous"))
    }
}

@Test func otherLinksGetAnIDOnlyWithAnotherRepair() async throws {
    let healthy = try await repair(linkedBook("One", more: [stylePart], links: styleLink))
    #expect(healthy.proposal.fixes.isEmpty && left(healthy).isEmpty)

    let repaired = try await repair(book(more: [stylePart], links: styleLink))
    #expect(left(repaired).isEmpty && repaired.proposal.fixes.map(\.kind) == [.longSheetName, .emptyLinkID])
    #expect(try links(repaired).last == "rId1 styles.xml")

    // the workbook names the lost `rId1`: it would mean the styles from now on
    let taken = try await repair(
        changed(
            book(more: [stylePart], links: styleLink),
            [("xl/workbook.xml", "</workbook>", "<x r:id=\"rId1\"/></workbook>")]
        ))
    #expect(try links(taken).last == "rId2 styles.xml")

    let copies = (0..<2).map { _ in styleLink.replacing("Id=\"\"", with: "Id=\"s\"") }.joined()
    #expect(
        try links(try await repair(book(more: [stylePart], links: copies))).suffix(2) == [
            "s styles.xml", "rId1 styles.xml",
        ])
    // the sheet of `r1` would be another one if the second relationship is meant
    let twice = try await repair(book(more: [stylePart], links: styleLink.replacing("Id=\"\"", with: "Id=\"r1\"")))
    #expect(left(twice).contains("A-01.brokenRelationship ambiguous"))
}

@Test func restoredSheetBringsItsOwnCauses() async throws {
    let table =
        "<table xmlns=\"\(main)\" id=\"1\" name=\"T1\" displayName=\"T1\" ref=\"A1:A2\"><tableColumns count=\"1\">"
        + "<tableColumn id=\"1\" name=\"a\"/></tableColumns></table>"
    let list =
        "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        + "<Relationship Id=\"t\" Type=\"\(office)/table\" Target=\"../tables/table1.xml\"/></Relationships>"
    let more = [
        PackagePart("xl/tables/table1.xml", table), PackagePart("xl/worksheets/_rels/sheet2.xml.rels", list),
    ]
    let sheet = "xl/worksheets/sheet2.xml"
    let lost = (bookLinks, "worksheets/sheet2.xml", "INF")
    let named = try await repair(
        changed(
            linkedBook("One", more: more),
            [
                lost, (sheet, "<sheetData/>", "<sheetData/><tableParts><tablePart r:id=\"t\"/></tableParts>"),
                (sheet, "<worksheet ", "<worksheet xmlns:r=\"\(office)\" "),
            ]))
    #expect(left(named) == ["A-09.tableName notSupported"])
    #expect(named.proposal.fixes.first?.kind == .lostSheetLink)

    let cells = (sheet, "<sheetData/>", "<sheetData><row r=\"3\"><c r=\"[9]!Name\"/></row></sheetData>")
    #expect(left(try await repair(changed(linkedBook("One"), [lost, cells]))) == ["A-09.cellAddress ambiguous"])
    // the same in a sheet that was never lost
    #expect(left(try await repair(changed(book(), [cells]))) == ["A-09.cellAddress ambiguous"])
}

@Test func strangeLinksAreToldBeforeTheList() async throws {
    let type = "\(office)/worksheet\" Target=\"worksheets/sheet2.xml"
    let unknown = try await repair(changed(book(), [(bookLinks, type, "Table1[Col]\" Target=\"worksheets/sheet2.xml")]))
    #expect(left(unknown) == ["A-01.brokenRelationship ambiguous"])
    let error = try await repair(changed(book(), [(bookLinks, "worksheets/sheet2.xml", "#N/A")]))
    #expect(left(error) == ["A-02.sheetPartMissing ambiguous"])
    let list = PackagePart("xl/worksheets/_rels/sheet1.xml.rels", "<Relationships xmlns=\"rId99\"/>")
    #expect(left(try await repair(book(more: [list]))) == ["A-01.brokenRelationship ambiguous"])
}

@Test func mergesInTwoListsAreLeft() async throws {
    let merges = "<mergeCells count=\"1\"><mergeCell ref=\"A1:B1\"/></mergeCells>"
    #expect(left(try await repair(book("One", after: merges + merges))) == ["A-09.mergeOverlap ambiguous"])
}

// MARK: pivot tables

/// A pivot table on the second sheet; `source` is the name of the sheet in the source of its cache.
private func pivotBook(_ name: String, source: String, headerRow: Int = 1) -> [PackagePart] {
    func links(_ type: String, _ target: String) -> String {
        "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + "<Relationship Id=\"p\" Type=\"\(office)/\(type)\" Target=\"\(target)\"/></Relationships>"
    }
    return linkedBook(
        name,
        more: [
            PackagePart("xl/worksheets/_rels/sheet2.xml.rels", links("pivotTable", "../pivotTables/pivotTable1.xml")),
            PackagePart(
                "xl/pivotTables/_rels/pivotTable1.xml.rels",
                links("pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.xml")),
            PackagePart(
                "xl/pivotTables/pivotTable1.xml",
                "<pivotTableDefinition xmlns=\"\(main)\" name=\"Totals\" cacheId=\"1\">"
                    + "<location ref=\"A1:C9\" firstHeaderRow=\"\(headerRow)\" firstDataRow=\"3\" firstDataCol=\"1\"/>"
                    + "<colFields count=\"2\"><field x=\"1\"/><field x=\"-2\"/></colFields></pivotTableDefinition>"),
            PackagePart(
                "xl/pivotCache/pivotCacheDefinition1.xml",
                "<pivotCacheDefinition xmlns=\"\(main)\"><cacheSource type=\"worksheet\">"
                    + "<worksheetSource ref=\"A1:B3\" sheet=\"\(source)\"/></cacheSource></pivotCacheDefinition>"),
        ])
}

@Test func sourceOfAPivotTableIsRenamedWithTheSheet() async throws {
    let repaired = try await repair(pivotBook(old, source: old))
    #expect(left(repaired).isEmpty && repaired.proposal.fixes.map(\.kind) == [.longSheetName])
    #expect(repaired.parts["/xl/pivotCache/pivotCacheDefinition1.xml"]?.contains("sheet=\"\(new)\"") == true)
}

@Test("A name that no sheet has is left, next to a long name of a sheet too", arguments: ["One", old])
func longSourceWithoutASheetIsLeft(_ name: String) async throws {
    let repaired = try await repair(pivotBook(name, source: "Another long name of a sheet, plan 2026"))
    #expect(left(repaired) == ["A-09.longPivotSource notSupported"])
    #expect(repaired.proposal.leftovers.first?.place == .pivotTable(.userName("Totals")))
}

@Test func headerOfAPivotTableIsLeft() async throws {
    let healthy = try await repair(pivotBook("One", source: "One"))
    #expect(healthy.proposal.fixes.isEmpty && left(healthy).isEmpty)
    let repaired = try await repair(pivotBook("One", source: "One", headerRow: 2))
    #expect(left(repaired) == ["A-09.pivotHeader notSupported"])
    #expect(repaired.proposal.leftovers.first?.place == .pivotTable(.userName("Totals")))
}
