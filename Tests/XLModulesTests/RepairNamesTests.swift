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
    #expect(try await repair(book("One", names: name)).proposal.fixes.first?.after?.value == "One!$A$1\nSecond!$A$1")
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
    #expect(after.hasPrefix("One!$A$1\nSecond!$A$1\n'Sheet 3'!") && after.hasSuffix("\n\u{2026} (12)"))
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
                + "<definedName name=\"Rate\" function=\"false\" localSheetId=\"1\">Second!$A$1</definedName>"))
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

// MARK: a lost part nobody needs

@Test func lostPropertiesAreNamedOnlyWhenTheyStopARepair() async throws {
    func damaged(_ name: String) -> [PackagePart] {
        var parts = book(name)
        let start = "<Relationship "
        let lost =
            "<Relationship Id=\"p\" Type=\"\(office)/extended-properties\" Target=\"docProps/app.xml\"/>"
        let root = String(decoding: parts[1].data, as: UTF8.self)
        parts[1] = PackagePart(parts[1].name, root.replacing(start, with: lost + start, maxReplacements: 1))
        return parts
    }
    #expect(left(try await repair(damaged("One"))).isEmpty)
    #expect(left(try await repair(damaged(old))) == ["A-01.brokenRelationship notSupported"])
}

// MARK: formulas

@Test(
    "A formula gets the new name of a sheet",
    arguments: [
        ("'Old name'!A1", "", "'New'!A1"), ("SUM(Old:Last!A1)", "Mine", "SUM(Mine:Last!A1)"),
        ("SUM(Old:Last!A1)", "My data", "SUM('My data:Last'!A1)"), ("Old!A1", "R1C1", "'R1C1'!A1"),
        ("[1]Old!A1+Old!A1", "New", "[1]Old!A1+New!A1"), ("'[1]Old'!A1", "New", nil),
        ("'C:\\x\\[b.xlsx]Old'!A1", "New", nil), ("\"Old!A1\"&T[Old]", "New", nil), ("OLD!A1", "New", "New!A1"),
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
