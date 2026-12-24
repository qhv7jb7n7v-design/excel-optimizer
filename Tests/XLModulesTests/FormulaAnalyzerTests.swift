import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let strict = "http://purl.oclc.org/ooxml/spreadsheetml/main"

private func analyze(at url: URL) async throws -> AnalyzerOutput<FormulaReport> {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return try await FormulaAnalyzer().analyze(package, context: context)
}

private func sheet(_ rows: String, after: String = "", space: String = main) -> String {
    "<worksheet xmlns=\"\(space)\" xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\" "
        + "xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\"><sheetData>\(rows)</sheetData>"
        + "\(after)</worksheet>"
}

private func analyze(sheet: String) async throws -> AnalyzerOutput<FormulaReport> {
    try await withFile(zip(smallWorkbook(sheet: sheet)), extension: "xlsx") { try await analyze(at: $0) }
}

/// "code severity count addresses" of every finding.
private func lines(_ output: AnalyzerOutput<FormulaReport>) -> [String] {
    output.findings.map { finding in
        let values = finding.message.arguments.compactMap { argument -> String? in
            switch argument {
            case .integer(let value): String(value)
            case .literal(let value): value
            default: nil
            }
        }
        return ([finding.code.rawValue, finding.severity.rawValue] + values).joined(separator: " | ")
    }
}

private struct Hit: Equatable {
    let count: Int
    let first: [String]
}

/// `expected.json` as the reference writes it: kind → number of the sheet → count and addresses.
private func cells(_ report: FormulaReport, _ order: [PartName?]) -> [String: [String: Hit]] {
    var found: [String: [String: Hit]] = [:]
    for sheet in report.sheets {
        guard let index = order.firstIndex(of: sheet.part) else { continue }
        for kind in sheet.kinds {
            found[kind.kind.rawValue, default: [:]]["\(index + 1)"] = Hit(count: kind.count, first: kind.first)
        }
        for saved in sheet.saved {
            found["saved.\(saved.error.rawValue)", default: [:]]["\(index + 1)"] = Hit(
                count: saved.own + saved.computed, first: saved.first)
        }
    }
    return found
}

@Suite struct FormulaFixtureTests {
    @Test func everyNumberOfTheCard() async throws {
        let data = try Data(contentsOf: Fixtures.url("A-08/expected.json"))
        let cases = try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(cases.count == 16)
        for (file, want) in cases {
            let url = Fixtures.url("A-08/\(file)")
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let order = try #require(gate.context).sheets.entries.map(\.part)
            let report = try await analyze(at: url).report

            var expected: [String: [String: Hit]] = [:]
            for (kind, sheets) in try #require(want["cells"] as? [String: [String: [String: Any]]]) {
                expected[kind] = try sheets.mapValues {
                    Hit(count: try #require($0["count"] as? Int), first: try #require($0["first"] as? [String]))
                }
            }
            #expect(cells(report, order) == expected, "\(file)")

            var places: [String: [String: Int]] = [:]
            for place in report.places {
                places[place.place.rawValue, default: [:]][place.kind.rawValue, default: 0] += place.count
            }
            #expect(places == want["places"] as? [String: [String: Int]], "\(file)")

            let links = Dictionary(uniqueKeysWithValues: report.links.map { ("\($0.number)", $0.cells) })
            #expect(links == want["links"] as? [String: Int] ?? [:], "\(file)")
            #expect(report.withoutValue == (want["other"] as? [String: Int])?["noValue"] ?? 0, "\(file)")
            for (key, count) in want["reason"] as? [String: Int] ?? [:] {
                let parts = key.split(separator: " ")
                let saved = report.sheets.flatMap(\.saved).filter { $0.error.rawValue == parts[0] }
                let mine = saved.reduce(0) { $0 + (parts[1] == "own" ? $1.own : $1.computed) }
                #expect(mine == count, "\(file) \(key)")
            }
        }
    }

    @Test func whatIsSaidOfTheFixtures() async throws {
        func said(_ file: String) async throws -> [String] {
            lines(try await analyze(at: Fixtures.url("A-08/\(file)")))
        }
        #expect(
            try await said("pos_saved_errors.xlsx") == [
                "A-08.brokenReferences | warning | 1 | A2", "A-08.errorConstants | info | 1 | A5",
                "A-08.savedErrors | warning | 2 | #REF!, #NAME? | A3, A4",
                "A-08.savedErrors | info | 1 | #DIV/0! | A1",
            ])
        #expect(try await said("pos_links.xlsx").first == "A-08.lostLinks | warning | 2 | A2, A3")
        #expect(try await said("pos_lost_column.xlsx").first == "A-08.lostColumns | warning | 5 | A1, A2, A3, A4, A7")
        #expect(try await said("pos_links.xlsx").last == "A-08.externalFormulas | info | 5 | A1, A2, A3, A4, A5")
        #expect(
            try await said("pos_lost_in_names.xlsx") == [
                "A-08.brokenNames | warning | 1 | A2", "A-08.lostLinks | warning | 2", "A-08.lostColumns | warning | 1",
            ])
        // Excel opens it
        #expect(try await said("pos_chart_lost_link.xlsx") == ["A-08.brokenPlaces | warning | chart | 1"])
        // the rule is told of by RANGE-003
        #expect(
            try await said("pos_places.xlsx") == [
                "A-08.brokenPlaces | warning | validation | 1", "A-08.brokenPlaces | warning | chart | 1",
                "A-08.brokenPlaces | warning | sparkline | 1",
            ])
        #expect(try await said("neg_text.xlsx").isEmpty)
    }
}

@Suite struct FormulaAnalyzerTests {
    private static let broken =
        "<row><c><f>#REF!+1</f><v>1</v></c><c t=\"e\"><v>#N/A</v></c></row>"
        + "<row r=\"7\"><c r=\"AB7\" t=\"e\"><f>A1</f><v>#REF!</v></c></row>"

    /// Cells without addresses, Strict, UTF-16: the same answer.
    @Test func howTheSheetIsWrittenDoesNotMatter() async throws {
        let want = [
            "A-08.brokenReferences | warning | 1 | A1", "A-08.errorConstants | info | 1 | B1",
            "A-08.savedErrors | warning | 1 | #REF! | AB7",
        ]
        #expect(lines(try await analyze(sheet: sheet(Self.broken))) == want)
        #expect(lines(try await analyze(sheet: sheet(Self.broken, space: strict))) == want)
        let text = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + sheet(Self.broken)
        let bytes: [UInt8] = [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        var parts = smallWorkbook().filter { $0.name != "xl/worksheets/sheet1.xml" }
        parts.append(PackagePart("xl/worksheets/sheet1.xml", bytes: bytes))
        let output = try await withFile(zip(parts), extension: "xlsx") { try await analyze(at: $0) }
        #expect(lines(output) == want)
    }

    /// The value may stand before the formula, a cell may be empty, and nothing is carried to the next cell.
    @Test func eachCellIsJudgedByItself() async throws {
        let output = try await analyze(
            sheet: sheet(
                "<row r=\"1\"><c r=\"A1\" t=\"e\"><v>#N/A</v><f>#REF!</f></c><c r=\"B1\" t=\"e\"/>"
                    + "<c r=\"C1\"><f>1+1</f><v>2</v></c><c r=\"D1\"><f>1+1</f></c><c r=\"G1\"><f>1+1</f><v /></c>"
                    + "<c r=\"E1\" t=\"str\"><f>\"\"</f></c><c r=\"F1\" t=\"e\"><f>1</f><v>secret</v></c></row>"))
        #expect(
            lines(output) == [
                "A-08.brokenReferences | warning | 1 | A1", "A-08.savedErrors | info | 1 | other | F1",
                "A-08.noSavedValues | info | 2",
            ])
        #expect(output.report.formulas == 6)
        #expect(output.report.sheets.first?.saved.map(\.own) == [1, 0])
    }

    @Test func aNewerErrorIsNotCalledByAnOldName() async throws {
        let output = try await analyze(
            sheet: sheet(
                "<row r=\"1\"><c r=\"A1\" t=\"e\" vm=\"1\"><f>1</f><v>#VALUE!</v></c>"
                    + "<c r=\"B1\" t=\"e\"><f>1</f><v>#VALUE!</v></c></row>"))
        #expect(output.report.sheets.first?.saved.map(\.error) == [.value, .valueOrNewer])
    }

    @Test func rulesOfTheExtensionListAreToldOfHere() async throws {
        let rules =
            "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\"><formula>#REF!</formula>"
            + "</cfRule></conditionalFormatting><extLst><ext><x14:conditionalFormattings><x14:conditionalFormatting>"
            + "<x14:cfRule type=\"expression\" priority=\"2\"><xm:f>#REF!=1</xm:f></x14:cfRule><xm:sqref>A1</xm:sqref>"
            + "</x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>"
        let output = try await analyze(sheet: sheet("", after: rules))
        #expect(lines(output) == ["A-08.brokenPlaces | warning | rule | 1"])
        #expect(output.report.places.map(\.count) == [2])
    }

    @Test func formulasBeyondTheLimitsAreToldOf() async throws {
        let deep = String(repeating: "SUM(", count: 70) + "#REF!" + String(repeating: ")", count: 70)
        let output = try await analyze(
            sheet: sheet(
                "<row r=\"1\"><c r=\"A1\"><f>\(deep)</f><v>1</v></c><c r=\"B1\"><f>#REF!</f><v>1</v></c></row>",
                after: "<dataValidations><dataValidation sqref=\"A1\"><formula1>\(deep)</formula1></dataValidation>"
                    + "</dataValidations>"))
        #expect(
            lines(output) == [
                "A-08.brokenReferences | warning | 1 | B1", "A-08.unchecked | info | 1 | A1",
                "A-08.uncheckedPlaces | info | validation | 1",
            ])
    }

    @Test func aBinaryWorkbookIsNotChecked() async throws {
        let output = try await analyze(at: Fixtures.url("A-02/pos_xlsb_structure.xlsb"))
        #expect(output.report.unavailable == .binaryWorkbook)
        #expect(lines(output) == ["A-08.binaryWorkbook | info"])
    }
}

@Suite struct FormulaJudgeTests {
    private func marks(_ formula: String, names: [(String, Int?, String)] = [], on sheet: Int? = nil) -> FormulaMarks {
        FormulaJudge(search(names), sheet: sheet).verdict(of: formula).marks
    }

    private func search(_ names: [(String, Int?, String)]) -> FormulaSearch {
        var builder = NameTable.Builder()
        var seeds: [Int: FormulaMarks] = [:]
        for (index, (name, scope, body)) in names.enumerated() {
            builder.add(name, localSheetId: scope.map(String.init), isHidden: false, isMacro: false, body: body)
            let marks = FormulaJudge.seed(of: body).marks
            if !marks.isEmpty { seeds[index] = marks }
        }
        let entries = ["One", "It's"].enumerated().map { index, title in
            SheetEntry(
                index: index, name: .value(SensitiveText(value: title, sensitivity: .userName)), sheetId: .absent,
                relationshipId: nil, part: nil, kind: .worksheet, state: .absent)
        }
        let titles = SheetTitles(SheetDirectory(source: .workbookXML, orderKnown: true, entries: entries))
        return FormulaSearch(
            names: NameMarks(
                builder.finished(), seeds: seeds, sheets: titles,
                bodies: { each in for (index, name) in names.enumerated() { each(index, name.2) } }), sheets: titles,
            links: [true, false], failure: nil)
    }

    /// The tests before the lexer only save time: with them and without, alone and with what `WordCollector` has seen,
    /// a formula says the same. The formulas are made of pieces that make the tests stumble; `#` and `?` before a word are left out, for
    /// `NameBody` reads them in its own way and Excel writes no such formula.
    @Test func theShortcutsLoseNothing() {
        let names: [(String, Int?, String)] = [
            ("Rate", nil, "#REF!"), ("E", nil, "Data!#REF!"), ("Far", nil, "[1]Data!$A$1"), ("Ставка", nil, "#REF!"),
            ("a.b", nil, "#REF!"), ("Fine", nil, "1"),
        ]
        let pieces = [
            "Rate", "E", "Far", "Ставка", "a.b", "Fine", "$", ":", "E:E", "$E:$F", "A1", "E5", "(", ")", "[", "]", "'",
            "\"", "!", ",", "+", " ", "\u{A0}", "#REF!", "[1]", "[2]", "[0]!", "One!", "'It''s'!", "Table1[", "@",
            "[Book.xlsx]", ".xl", "SUM(", "_xlfn.SORT(", "_xludf.", "1", "\\", "{", "}", ";", "\"\"",
        ]
        let fast = search(names)
        var full = fast
        full.isGoogleExport = true  // always reads the tokens
        var random = SplitMix(state: 24)
        var marked = 0
        for _ in 0..<60_000 {
            let formula = (0..<Int(random.next() % 8 + 1)).map { _ in pieces[Int(random.next() % UInt64(pieces.count))]
            }
            .joined()
            let judge = FormulaJudge(fast, sheet: 0)
            let want = FormulaJudge(full, sheet: 0).verdict(of: formula)
            let collector = WordCollector(WordSearch(names: fast.names?.table, hasLinks: true), watched: judge.watched)
            let alone = judge.verdict(of: formula)
            let shared = judge.verdict(of: formula, seen: collector.formula(formula, .closed))
            #expect(alone.marks == want.marks && alone.links == want.links, "\(formula)")
            #expect(shared == alone, "\(formula)")
            #expect(
                alone.google.marks.contains(GoogleMarks(.unknownSaved))
                    == want.google.marks.contains(GoogleMarks(.unknownSaved)), "\(formula)")
            if !want.marks.isEmpty { marked += 1 }
        }
        #expect(marked > 10_000)
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    private static let texts: [(String, FormulaMarks)] = [
        ("#REF!+1", .brokenRef), ("'My sheet'!#REF!", .brokenRef), ("SUM(A1:#ref!)", .brokenRef),
        ("Table1[#REF!]", .lostColumn), ("Table1[[#Data],[#ref!]]+#REF!", [.lostColumn, .brokenRef]),
        ("Table1['#REF!]", []), ("'#REF!'!A1", []), ("\"#REF!\"&A1", []),
        ("A1#", []), ("NA()+#N/A", []), ("[1]Data!A1", .link), ("[0]!Total", []), ("'[1]My data'!A1", .link),
        ("[2]Data!A1", [.link, .lostLink]), ("[3]!Name", [.link, .lostLink]),
        ("[99999999999]Data!A1", [.link, .lostLink]), ("Table1[1]", []), ("\"[3]Data!A1\"", []),
        ("'C:\\Files\\[Book.xlsx]Data'!A1", .linkByPath), ("[Book.xlsx]Data!A1", .linkByPath),
        ("Table1[a.xlsx]", []), ("[#REF!]Data!A1", .brokenRef),
    ]

    @Test(arguments: texts)
    func theTextOfAFormula(formula: String, want: FormulaMarks) {
        #expect(marks(formula) == want, "\(formula)")
    }

    /// A name is found as Excel finds it: the sheet's own first, then the workbook's; letters of an address are none.
    @Test func namesByTheirScope() {
        let names: [(String, Int?, String)] = [
            ("Rate", nil, "#REF!"), ("Rate", 0, "1"), ("Chain", nil, "Rate*2"), ("Local", 1, "One!Rate"),
            ("E", nil, "Data!#REF!"), ("Far", nil, "[1]Data!$A$1"), ("Both", nil, "Far+E"),
        ]
        func on(_ sheet: Int?, _ formula: String) -> FormulaMarks { marks(formula, names: names, on: sheet) }
        #expect(on(0, "RATE+1") == [])
        #expect(on(1, "rate+1") == .brokenName)
        #expect(on(1, "One!Rate") == [])
        #expect(on(0, "'It''s'!Rate") == .brokenName)
        #expect(on(0, "[0]!Rate") == .brokenName)
        #expect(on(0, "[1]!Rate") == .link)
        #expect(on(0, "Chain") == .brokenName)
        #expect(on(1, "Local") == [])
        #expect(on(1, "$E:$E+$E$9+SUM(E1:E3)+E(1)") == [])
        #expect(on(1, "E*2") == .brokenName)
        #expect(on(1, "\"Rate\"&A1") == [])
        #expect(on(1, "Both") == [.brokenName, .linkName])
    }

    @Test func addressesAreSpelled() {
        for text in ["A1", "Z9", "AA10", "AZ1", "ZZ3", "AAA7", "XFD1048576"] {
            var copy = text
            #expect(copy.withUTF8 { XMLCellAddress($0) }?.text == text)
        }
    }
}
