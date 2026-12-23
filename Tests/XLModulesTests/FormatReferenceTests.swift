import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

private let first = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let second = PartName(rawValue: "/xl/worksheets/sheet2.xml")

/// `Sheet1` and `It's 2`.
private func directory(orderKnown: Bool = true) -> SheetDirectory {
    let entries = [("Sheet1", first), ("It's 2", second)].enumerated().map { index, sheet in
        let title = SensitiveText(value: sheet.0, sensitivity: .userName)
        return SheetEntry(
            index: index, name: .value(title), sheetId: .value(UInt32(index + 1)),
            relationshipId: "r\(index)", part: sheet.1, kind: .worksheet, state: .value(.visible))
    }
    return SheetDirectory(source: .workbookXML, orderKnown: orderKnown, entries: entries)
}

private func names(_ definitions: String = "", orderKnown: Bool = true) throws -> WorkbookNames {
    let text =
        "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><definedNames>\(definitions)"
        + "</definedNames></workbook>"
    return try WorkbookNames.read(
        MemoryByteSource(Array(text.utf8)), sheets: directory(orderKnown: orderKnown), limits: ReadLimits())
}

private func resolve(
    _ formulas: [FormatFormula], names: WorkbookNames, edit: (inout SheetScan) -> Void = { _ in }
) throws -> FormatReferences {
    var scan = SheetScan()
    scan.formatFormulas = formulas
    edit(&scan)
    return try FormatReferenceResolver.resolve(
        names: names, sheets: [.init(part: first, scan: scan), .init(part: second, scan: SheetScan())])
}

private func formula(
    _ text: String, kind: FormatFormula.Kind = .normal, reference: String? = nil, users: String? = nil
) -> FormatFormula {
    FormatFormula(
        cell: XMLCellAddress(row: 3, column: 3), kind: kind, reference: reference, text: text,
        users: users.flatMap(KeepAreas.area))
}

private func kept(_ references: FormatReferences, on sheet: PartName = first) -> [CellArea]? {
    guard case .resolved(let areas) = references else { return nil }
    #expect(areas.areas(on: sheet).allSatisfy { $0.reason == .formatReference })
    return areas.areas(on: sheet).map(\.area)
}

private func reason(_ references: FormatReferences) -> FormatReferences.Reason? {
    if case .blocked(let block) = references { block.reason } else { nil }
}

private func areas(_ texts: String...) throws -> [CellArea] {
    try texts.map { try #require(KeepAreas.area($0)) }.sorted()
}

@Suite struct FormatReferenceTests {
    @Test(arguments: [
        "A6", "$A$6", "A6:B9", "$D:$D", "D:E", "5:5", "Sheet1!A6", "sheet1!A6:A9", "'Sheet1'!$A$6", " A6 ",
    ])
    func plainReferences(reference: String) throws {
        let area = try areas(String(reference.trimmingCharacters(in: .whitespaces).split(separator: "!").last ?? ""))
        for text in [
            "CELL(\"format\",\(reference))", "1+IF(A1,cell ( D1 ,\(reference)),2)", "_xlfn.CELL(\"цвет\",\(reference))",
        ] {
            #expect(kept(try resolve([formula(text)], names: names())) == area, "\(text)")
        }
    }

    @Test func anotherSheet() throws {
        let found = try resolve([formula("CELL(\"color\",'it''s 2'!B3)")], names: names())
        #expect(try kept(found, on: second) == areas("B3"))
        #expect(kept(found) == [])
    }

    @Test(arguments: [
        "CELL(\"filename\")", "CELL(\"filename\",INDIRECT(\"A1\"))", "CELL(\" Row \",A1)", "CELL(\"имяФайла\",A1)",
        "CELL(\"protect\",A6)", "\"CELL(\"\"format\"\",A1)\"&CELL(\"type\",A1)", "Cell+1",
    ])
    func callsThatDoNotReadAFormat(text: String) throws {
        #expect(kept(try resolve([formula(text)], names: names())) == [])
    }

    @Test func everyCallCounts() throws {
        let text =
            "CELL(\"row\",A1)&CELL(\"format\",A6)&CELL(\"type\",CELL(\"color\",A7))&CELL({\"row\"},A8)&CELL(\"format\",A6)"
        #expect(try kept(resolve([formula(text)], names: names())) == areas("A6", "A7", "A8"))
    }

    @Test(arguments: [
        "INDIRECT(\"A6\")", "OFFSET(A1,1,0)", "(A6)", "A6,B6,C6", "(A6,B6)", "A6 B6", "A1#", "@A6", "Table1[Col]",
        "#REF!",
        "Sheet1:Sheet2!A6", "[1]Sheet1!A6", "'[1]Sheet1'!A6", "'C:\\[b.xlsx]Sheet1'!A6", "Sheet9!A6",
        "Sheet1!A1:Sheet1!B2",
        "Sheet1!one", "one", "A", "\"A6\"", "1", "", " ", "-A6", "A6:INDEX(A:A,3)",
    ])
    func anythingElseBlocks(reference: String) throws {
        let found = try resolve([formula("CELL(\"format\",\(reference))")], names: names())
        #expect(reason(found) == .unresolvedReference)
        #expect(found == .blocked(.init(reason: .unresolvedReference, sheet: first)))
    }

    @Test(arguments: [
        ("CELL(\"format\")", FormatReferences.Reason.unresolvedReference), ("CELL()", .unresolvedReference),
        ("CELL(\"format\",A6", .unreadableFormula), ("CELL(\"format\",A6))", .unreadableFormula),
        ("CELL(\"type\",A6)&\"x", .unreadableFormula), ("CELL(\"type\",A6)&\"", .unreadableFormula),
        ("CELL(\"type\",A6)&'", .unreadableFormula), ("GET.CELL(6,A1)", .xlm),
        ("CELL(\"type\",A6)&MAP(A1,_xleta.CELL)", .unresolvedReference),
        ("MAP(A1:A3,B1:B3,_xleta.CELL)", .unresolvedReference), ("MAP(A1,_XLETA.Cell)", .unresolvedReference),
        ("MAP(A1,_xlfn._xleta.CELL)", .unresolvedReference), ("MAP(A1,_xleta.GET.CELL)", .xlm),
        ("_xlfn.get.cell(6,A1)", .xlm), ("_xlfn._xlws.CELL(\"format\")", .unresolvedReference),
    ])
    func brokenCalls(text: String, expected: FormatReferences.Reason) throws {
        #expect(try reason(resolve([formula(text)], names: names())) == expected)
    }

    @Test(arguments: ["_xlfn.CELL", "_XLFN.cell", "_xlfn._xlws.CELL", "_xlws.Cell"])
    func prefixesOfACall(name: String) throws {
        #expect(try kept(resolve([formula("\(name)(\"format\",A6)")], names: names())) == areas("A6"))
        #expect(try kept(resolve([formula("\(name)(\"row\",A6)")], names: names())) == [])
    }

    /// From the bytes of a sheet and of a name to the answer.
    @Test func functionPassedAsAValue() async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        for (function, expected) in [
            ("_xleta.CELL", FormatReferences.Reason.unresolvedReference), ("_xleta.GET.CELL", .xlm),
            ("_xleta.SUM", nil),
        ] {
            let text = "_xlfn.MAP(A1:A3,B1:B3,\(function))"
            let sheet =
                "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\"><c r=\"C1\"><f>\(text)</f></c></row>"
                + "</sheetData></worksheet>"
            try await withFile(zip(smallWorkbook(sheet: sheet)), extension: "xlsx") { url in
                let (package, context) = try await opened(url)
                #expect(try await reason(FormatReferenceResolver.load(from: package, context: context)) == expected)
            }
            let definition = "<definedName name=\"n\">\(text)</definedName>"
            #expect(try reason(resolve([], names: names(definition))) == expected)
        }
    }

    // MARK: names

    @Test func definedNames() throws {
        let definitions = try names(
            "<definedName name=\"One\">Sheet1!$B$3</definedName><definedName name=\"one\" localSheetId=\"0\">=Sheet1!$C$3:$C$4"
                + "</definedName><definedName name=\"two\">'It''s 2'!$D:$D</definedName>")
        let found = try resolve([formula("CELL(\"format\",ONE)&CELL(\"format\",two)")], names: definitions)
        #expect(try kept(found) == areas("C3:C4"))
        #expect(try kept(found, on: second) == areas("D:D"))
    }

    @Test(arguments: [
        "Sheet1!B3", "Sheet1!$B3", "Sheet1!B$3", "Sheet1!$B$3:B4", "$B$3", "Sheet9!$B$3", "OFFSET(Sheet1!$B$3,1,1)",
        "Sheet1!$B$3,Sheet1!$C$3", "other", "#REF!", "[1]Sheet1!$B$3", "5", "",
    ])
    func namesThatBlock(body: String) throws {
        let definitions = try names(
            "<definedName name=\"one\">\(body)</definedName><definedName name=\"other\">Sheet1!$A$1</definedName>")
        #expect(try reason(resolve([formula("CELL(\"format\",one)")], names: definitions)) == .unresolvedReference)
        // the same name is nobody's business outside `CELL`
        #expect(try kept(resolve([formula("one+CELL(\"row\",A1)")], names: definitions)) == [])
    }

    @Test func ambiguousNames() throws {
        let twice = "<definedName name=\"one\">Sheet1!$B$3</definedName>"
        #expect(
            try reason(resolve([formula("CELL(\"format\",one)")], names: names(twice + twice))) == .unresolvedReference)
        // a name of the sheet itself could be hidden behind the unknown order
        #expect(
            try reason(resolve([formula("CELL(\"format\",one)")], names: names(twice, orderKnown: false)))
                == .unresolvedReference)
    }

    @Test func callsInsideNames() throws {
        func answer(_ body: String) throws -> FormatReferences {
            try resolve([], names: names("<definedName name=\"n\">\(body)</definedName>"))
        }
        #expect(try kept(answer("CELL(\"format\",Sheet1!$A$6)")) == areas("A6"))
        #expect(try kept(answer("Cells!$A$6")) == [])
        for body in ["CELL(\"format\",Sheet1!A6)", "CELL(\"format\",$A$6)", "CELL(\"format\",n)"] {
            #expect(try answer(body) == .blocked(.init(reason: .unresolvedReference, sheet: nil)))
        }
        #expect(try reason(answer("GET.CELL(6,Sheet1!$A$1)")) == .xlm)
        #expect(try reason(answer("EVALUATE(Sheet1!$A$1)")) == .xlm)
    }

    // MARK: shared and array formulas

    @Test(arguments: [
        ("C3:C5", "A6", "A6:A8"), ("C3:E3", "A6", "A6:C6"), ("B2:D4", "B6:C6", "A5:D7"), ("C3:C5", "$A$6", "$A$6"),
        ("C3:C5", "$A6", "A6:A8"), ("C3:E5", "D:D", "D:F"), ("C3:E5", "6:6", "6:8"), ("C3", "A6", "A6"),
    ])
    func sharedFormulas(range: String, reference: String, expected: String) throws {
        let text = "CELL(\"format\",\(reference))"
        let found = try resolve([formula(text, kind: .shared, reference: range, users: range)], names: names())
        #expect(try kept(found) == areas(expected))
    }

    @Test func sharedFormulasThatBlock() throws {
        let text = "CELL(\"format\",A6)"
        var unclear = formula(text, kind: .shared, reference: "C3:C5")
        unclear.usersAreUnclear = true
        let formulas = [
            formula(text, kind: .shared), formula(text, kind: .shared, reference: "?"),
            formula(text, kind: .shared, reference: "A1:B2"),
            formula(text, kind: .shared, reference: "C3:C5", users: "C4:C6"),
            formula("CELL(\"format\",A6)", kind: .shared, reference: "B3:C3"),  // left of column A
            formula("CELL(\"format\",A1048575)", kind: .shared, reference: "C3:C5"), unclear,
            FormatFormula(cell: nil, kind: .shared, reference: "C3:C5", text: text),
        ]
        for formula in formulas {
            #expect(try reason(resolve([formula], names: names())) == .unresolvedReference)
        }
        let good = formula(text, kind: .shared, reference: "C3:C5")
        #expect(try reason(resolve([good], names: names()) { $0.cellProblem = .cellOrder }) == .unresolvedReference)
        // a safe call does not care where it stands
        #expect(try kept(resolve([formula("CELL(\"row\",A6)", kind: .shared)], names: names())) == [])
    }

    @Test func otherKinds() throws {
        let text = "CELL(\"format\",A6:A9)"
        #expect(try kept(resolve([formula(text, kind: .array, reference: "C3:C9")], names: names())) == areas("A6:A9"))
        #expect(try reason(resolve([formula(text, kind: .unknown)], names: names())) == .unreadableFormula)
    }

    // MARK: outside cells

    @Test func formulasOutsideCells() throws {
        #expect(
            try reason(resolve([], names: names()) { $0.formatFormulasOutsideCells = ["CELL(\"format\",A6)=1"] })
                == .outsideCells)
        #expect(try kept(resolve([], names: names()) { $0.formatFormulasOutsideCells = ["CELL(\"row\",A6)=1"] }) == [])
        func table(_ formulas: [String], unknown: Bool = false) throws -> FormatReferences {
            try FormatReferenceResolver.resolve(
                names: names(),
                sheets: [.init(part: second, scan: SheetScan(), tableFormulas: formulas, tableFormulasUnknown: unknown)]
            )
        }
        #expect(try table(["CELL(\"format\",A6)"]) == .blocked(.init(reason: .outsideCells, sheet: second)))
        #expect(try reason(table([], unknown: true)) == .unreadablePart)
        #expect(try kept(table(["CELL(\"row\")"])) == [])
    }

    @Test func sheetsThatWereNotRead() throws {
        #expect(try reason(resolve([], names: names()) { $0.isOverLimit = true }) == .limitExceeded)
        #expect(try reason(resolve([], names: names()) { $0.refusal = .notWorksheet }) == .unreadablePart)
        // read to the end, only never edited
        #expect(
            try kept(resolve([formula("CELL(\"format\",A6)")], names: names()) { $0.refusal = .encoding })
                == areas("A6"))
    }
}

// MARK: - whole workbooks

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func opened(_ url: URL) async throws -> (package: any ReadOnlyPackage, context: AnalysisContext) {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    return (try #require(gate.package), try #require(gate.context))
}

private func address(_ text: String) throws -> CellArea { try #require(KeepAreas.area(text)) }

@Suite struct FormatReferenceFixtureTests {
    /// Every fixture of RANGE-001 but the binary one: the blocker, and the cells kept or removed for `CELL`.
    @Test func fixtures() async throws {
        var blocked = 0
        var keptCells = 0
        for (file, expected) in try expectations("RANGE-001") where !file.hasSuffix(".xlsb") {
            let (package, context) = try await opened(Fixtures.url("RANGE-001/\(file)"))
            let found = try await FormatReferenceResolver.load(from: package, context: context)
            if expected["blockers"]?.strings?.contains("formatDependentFormulas") == true {
                #expect(reason(found) != nil && reason(found) != .limitExceeded, "\(file)")
                blocked += 1
                continue
            }
            guard case .resolved(let areas) = found else {
                Issue.record("\(file): \(found)")
                continue
            }
            for (part, sheet) in expected["sheets"]?.object ?? [:] {
                let kept = areas.areas(on: PartName(rawValue: "/\(part)")).map(\.area)
                func isKept(_ cell: CellArea) -> Bool {
                    kept.contains {
                        $0.firstRow <= cell.firstRow && cell.lastRow <= $0.lastRow && $0.firstColumn <= cell.firstColumn
                            && cell.lastColumn <= $0.lastColumn
                    }
                }
                for row in sheet["keptCells"]?.array ?? [] where row.array?.last?.string == "formatReference" {
                    let cell = try #require(row.array?.first?.string)
                    #expect(isKept(try address(cell)), "\(file) \(cell)")
                    keptCells += 1
                }
                for cell in sheet["removedCells"]?.strings ?? [] {
                    #expect(!isKept(try address(cell)), "\(file) \(cell)")
                }
            }
        }
        #expect(blocked == 11)
        #expect(keptCells == 11)
    }

    @Test(arguments: [
        ("neg_macro_sheet", FormatReferences.Reason.xlm), ("neg_get_cell_name", .xlm),
        ("neg_cell_sheet_as_chart", .unreadablePart), ("neg_cell_sheet_as_untyped", .unreadablePart),
        ("neg_cell_in_cf", .outsideCells),
        ("neg_cell_unreadable", .unreadableFormula), ("neg_cell_shared_outside", .unresolvedReference),
        ("neg_cell_relative_name", .unresolvedReference), ("neg_cell_no_reference", .unresolvedReference),
    ])
    func reasons(file: String, expected: FormatReferences.Reason) async throws {
        let (package, context) = try await opened(Fixtures.url("RANGE-001/\(file).xlsx"))
        #expect(try await reason(FormatReferenceResolver.load(from: package, context: context)) == expected)
    }

    /// The answer changes when a later read of the same workbook goes over the limits.
    @Test func limitsHaveTheLastWord() async throws {
        let (package, context) = try await opened(Fixtures.url("RANGE-001/pos_cell_function.xlsx"))
        #expect(try await kept(FormatReferenceResolver.load(from: package, context: context)) == areas("A6"))
        await #expect(throws: AnalysisMemoError.limitExceeded) {
            try await context.memo.value(
                for: MemoKey<Int>("test"), cost: { _ in MemoCost(rules: MemoCost.bookLimit.rules + 1) }, compute: { 1 })
        }
        #expect(try await reason(FormatReferenceResolver.load(from: package, context: context)) == .limitExceeded)
    }

    @Test func brokenSheetBlocks() async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        for (sheet, expected) in [
            ("<worksheet xmlns=\"\(main)\"><sheetData>", FormatReferences.Reason.unreadablePart),
            ("<other/>", .unreadablePart), ("<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>", nil),
        ] {
            try await withFile(zip(smallWorkbook(sheet: sheet)), extension: "xlsx") { url in
                let (package, context) = try await opened(url)
                #expect(try await reason(FormatReferenceResolver.load(from: package, context: context)) == expected)
            }
        }
    }
}
