import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func analyze(at url: URL) async throws -> (output: AnalyzerOutput<GoogleSheetsReport>, sheets: [PartName?]) {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return (try await GoogleSheetsAnalyzer().analyze(package, context: context), context.sheets.entries.map(\.part))
}

/// The kinds of one formula of an export.
private func kinds(_ formula: String, isExport: Bool = true) -> [GoogleKind] {
    let marks = GoogleForms.verdict(FormulaLexer.tokens(of: formula), Array(formula.utf8), isExport: isExport).marks
    return GoogleMarks.all.filter { marks.contains($0.mark) }.map(\.kind)
}

@Suite struct GoogleFixtureTests {
    private struct Hit: Equatable {
        let count: Int
        let first: [String]
    }

    @Test func everyNumberOfTheCard() async throws {
        let data = try Data(contentsOf: Fixtures.url("GSHEET-001/expected.json"))
        let cases = try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(cases.count == 15)
        for (file, want) in cases {
            let (output, order) = try await analyze(at: Fixtures.url("GSHEET-001/\(file)"))
            let report = output.report
            #expect(report.origin?.rawValue == want["origin"] as? String, "\(file)")

            var cells: [String: [String: Hit]] = [:]
            for sheet in report.sheets {
                let number = "\(try #require(order.firstIndex(of: sheet.part)) + 1)"
                for kind in sheet.kinds {
                    cells[kind.kind.rawValue, default: [:]][number] = Hit(count: kind.count, first: kind.first)
                }
            }
            var expected: [String: [String: Hit]] = [:]
            for (kind, sheets) in want["cells"] as? [String: [String: [String: Any]]] ?? [:] {
                let name = kind.hasPrefix("gs.") ? String(kind.dropFirst(3)) : kind
                guard GoogleKind(rawValue: name) != nil else { continue }
                expected[name] = try sheets.mapValues {
                    Hit(count: try #require($0["count"] as? Int), first: try #require($0["first"] as? [String]))
                }
            }
            #expect(cells == expected, "\(file)")

            var places: [String: [String: Int]] = [:]
            for place in report.places {
                places[place.place.rawValue, default: [:]][place.kind.rawValue, default: 0] += place.count
            }
            let wanted = (want["places"] as? [String: [String: Int]] ?? [:]).mapValues { kinds in
                Dictionary(uniqueKeysWithValues: kinds.map { ($0.key.replacing("gs.", with: ""), $0.value) })
            }
            #expect(places == wanted, "\(file)")
            let other = want["other"] as? [String: Int]
            #expect(report.frozenErrors == other?["frozenErrorText"] ?? 0, "\(file)")
        }
    }

    @Test func whatIsSaid() async throws {
        func codes(_ file: String) async throws -> [String] {
            try await analyze(at: Fixtures.url("GSHEET-001/\(file)")).output.findings.map {
                "\($0.code.rawValue.dropFirst(11)) \($0.severity.rawValue) \($0.message.key.dropFirst(19))"
            }
        }
        #expect(try await codes("neg_plain_export.xlsx") == ["origin info originClean"])
        #expect(try await codes("neg_mac_excel.xlsx").isEmpty)
        #expect(try await codes("neg_macro_function.xlsm").isEmpty)
        #expect(try await codes("neg_stand_in_as_text.xlsx").isEmpty)
        #expect(try await codes("pos_saved_by_excel.xlsx") == ["unknownSaved warning unknownSaved"])
        #expect(try await codes("pos_rule.xlsx") == ["unknownFunctions warning unknownInPlaces", "origin info origin"])
        #expect(
            try await codes("pos_frozen.xlsx") == [
                "frozenFormulas warning frozenFormulas", "frozenErrors warning frozenErrors", "origin info origin",
            ])
        #expect(
            try await codes("pos_wont_open_places.xlsx") == [
                "mayNotOpen warning mayNotOpenInPlaces", "unknownFunctions warning unknownInPlaces",
                "mayNotOpen warning mayNotOpenInPlaces", "unknownFunctions warning unknownInPlaces",
                "origin info origin",
            ])
        #expect(try await codes("pos_wont_open.xlsx").first == "mayNotOpen warning mayNotOpen")
    }
}

extension GoogleFixtureTests {
    /// The text of an error belongs to its cell: the next one starts without it.
    @Test func anErrorBeforeAFrozenFormulaIsNotItsOwn() async throws {
        let frozen = "<f>IFERROR(__xludf.DUMMYFUNCTION(\"QUERY(A1)\"),1)</f>"
        let sheet =
            "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData><row r=\"1\">"
            + "<c r=\"A1\" t=\"e\"><v>#N/A</v></c><c r=\"B1\">\(frozen)<v>1</v></c>"
            + "<c r=\"C1\" t=\"str\">\(frozen)<v>#REF!</v></c><c r=\"D1\" t=\"str\">\(frozen)<v>text</v></c>"
            + "</row></sheetData></worksheet>"
        let report = try await withFile(zip(smallWorkbook(sheet: sheet)), extension: "xlsx") {
            try await analyze(at: $0).output.report
        }
        #expect(report.origin == .trace)
        #expect(report.frozenErrors == 1)
        #expect(report.sheets.first?.kinds.first?.count == 3)
    }
}

@Suite struct GoogleFormsTests {
    private static let formulas: [(String, [GoogleKind])] = [
        ("SORT(A1:A3)", [.xlwsNoPrefix]), ("SUM(filter(A1:A3,B1:B3))", [.xlwsNoPrefix]),
        ("_xlfn._xlws.SORT(A1:A3)", []), ("BYROW(A1:B2,LAMBDA(r,SUM(r)))", [.parameterName]),
        ("LAMBDA(a,c,a+c)(1,2)", [.parameterName]), ("LAMBDA(a,r)(1)", [.noPrefix]),
        ("LET(x,1,r,2,x+r)", [.parameterName]),
        ("LET(x,r,x)", [.noPrefix]), ("LAMBDA(r1c1,1)(1)", [.parameterName]), ("LAMBDA([r],1)()", [.parameterName]),
        ("LAMBDA(rc,1)(1)", [.parameterName]), ("LAMBDA(R5C,1)(1)", [.parameterName]),
        ("LAMBDA(rc5,1)(1)", [.noPrefix]), ("LAMBDA(c5,1)(1)", [.noPrefix]),
        ("LAMBDA(x1,r5,1)(1,2)", [.noPrefix]), ("_xlfn.LAMBDA(a,a)(1)", [.parameterNoPrefix]),
        ("_xlfn.LAMBDA(_xlpm.r,_xlpm.r)(1)", []), ("_xlfn.LET(_xlpm.x,f(1,2),_xlpm.x)", []),
        ("SUM({A2:A3;A6:A7})", [.rangeInBraces]), ("SUM({1,-2;\"a\",TRUE})", []), ("SUM({#N/A,1.5E+3})", []),
        ("\"{A1}\"&A1", []), ("UNIQUE(A1:A3)", [.noPrefix]), ("\"UNIQUE(\"&A1", []),
        ("REGEXMATCH(A1,\"a\")", [.googleOnly]),
        ("TEXT(A1,\"yyyy-mm\")", [.textLetters]), ("TEXT(A1,\"0.00\")", [.textError]),
        ("TEXT(A1,\"#,##0\")", [.textSilent]), ("TEXT(A1,\"General\")", [.textError]), ("TEXT(A1,\"0%\")", []),
        ("TEXT(A1,\"0\"\" d\"\"\")", []), ("TEXT(A1,\"[h]0\")", []), ("TEXT(A1,\"\\d0\")", []),
        ("TEXT(A1,\"ГГГГ\")", []),
        ("TEXT(A1,B1)", []), ("TEXT(A1,\"0.0\"&B1)", []), ("TEXT(MAX(A1,A2),\"0.0\")", [.textError]),
        ("IFERROR(__xludf.DUMMYFUNCTION(\"SORT(A1:A3)\"),5)", [.frozen]),
        ("IFERROR(__xludf.DUMMYFUNCTION(\"\"\"COMPUTED_VALUE\"\"\"),5)", [.frozenRest]),
        ("_xludf.UNIQUE(A1)", [.unknownSaved]),
    ]

    @Test(arguments: formulas)
    func oneFormula(formula: String, want: [GoogleKind]) {
        #expect(kinds(formula) == want, "\(formula)")
    }

    /// Without the marks of Google a function may be the user's own.
    @Test func onlyWhatExcelMarkedIsSeenElsewhere() {
        #expect(kinds("TEXTJOIN(A1)+SORT(A1)", isExport: false).isEmpty)
        #expect(kinds("_xludf.UNIQUE(A1)", isExport: false) == [.unknownSaved])
        #expect(kinds("__xludf.DUMMYFUNCTION(\"QUERY(A1)\")", isExport: false) == [.frozen])
    }

    /// Only names of our lists come out of a formula; an unfinished one does no harm.
    @Test func functionsAndBrokenText() {
        func functions(_ formula: String) -> [String] {
            GoogleForms.verdict(FormulaLexer.tokens(of: formula), Array(formula.utf8), isExport: true).functions
        }
        #expect(
            functions("__xludf.DUMMYFUNCTION(\"QUERY(IMPORTRANGE(\"\"key\"\",\"\"A\"\"),\"\"x\"\")\")")
                == ["IMPORTRANGE", "QUERY"])
        #expect(functions("__xludf.DUMMYFUNCTION(\"MY_SECRET(1)\")") == ["other"])
        for text in ["LAMBDA(", "LET(,", "TEXT(A1,", "{", "}}", ")", "LAMBDA()", "SORT((", "__xludf.DUMMYFUNCTION("] {
            _ = kinds(text)
        }
    }
}
