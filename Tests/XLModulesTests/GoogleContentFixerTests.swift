import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Answer {
    let proposal: ContentProposal
    let source: PreflightResult
    let package: any ReadOnlyPackage

    init(_ url: URL, policy: GooglePolicy = GooglePolicy()) async throws {
        source = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let context = try #require(source.context)
        package = try #require(source.package)
        proposal = try await GoogleContentFixer(policy: policy)
            .propose(package, context: context, answers: ContentAnswers())
    }

    func edits(of cell: String) -> [String] {
        proposal.fixes.flatMap(\.edits).compactMap { edit in
            guard case .cell(let address, let field) = edit.site, address.description == cell else { return nil }
            return "\(field) \(edit.operation)"
        }
    }
}

/// A sheet of an export: its cells, and what stands behind `sheetData`.
private func export(
    _ cells: String, behind: String = "", names: String = "", isGoogle: Bool = true
) -> [UInt8] {
    let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
    let marks =
        isGoogle
        ? " xmlns:mv=\"urn:schemas-microsoft-com:mac:vml\" xmlns:mx=\"http://schemas.microsoft.com/office/mac/excel/2008/main\""
        : ""
    let link = "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\""
    let workbook =
        "<workbook \(main) \(link)\(marks)><sheets><sheet name=\"One\" sheetId=\"1\" r:id=\"r1\"/></sheets>"
        + (names.isEmpty ? "" : "<definedNames>\(names)</definedNames>") + "</workbook>"
    return zip(
        smallWorkbook(
            workbook: workbook,
            sheet: "<worksheet \(main)><sheetData>\(cells)</sheetData>\(behind)</worksheet>"))
}

private func row(_ number: Int, _ cells: String...) -> String { "<row r=\"\(number)\">\(cells.joined())</row>" }

private func cell(_ address: String, _ formula: String, _ value: String?, type: String? = nil, f: String = "") -> String
{
    "<c r=\"\(address)\"\(type.map { " t=\"\($0)\"" } ?? "")><f\(f)>\(formula)</f>"
        + (value.map { "<v>\($0)</v>" } ?? "") + "</c>"
}

@Suite struct GoogleContentFixerTests {
    /// The kind of the row for each reason of the card.
    private static func kind(_ reasons: Set<String>) -> FixKind {
        let order: [(String, FixKind)] = [
            ("frozenError", .frozenError), ("frozen", .frozenFormula), ("frozenRest", .frozenResult),
            ("noEquivalent", .unsupportedFormula), ("braces", .arrayLiteral), ("sortOrder", .sortOrder),
            ("emptyText", .missingArgument), ("defaultArgument", .missingArgument),
        ]
        return order.first { reasons.contains($0.0) }?.1 ?? .functionPrefix
    }

    @Test func everyBookOfTheFixtures() async throws {
        let data = try Data(contentsOf: Fixtures.url("GSHEET-002/expected.json"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let books = try #require(json["books"] as? [String: [String: Any]])
        #expect(books.count == 27)
        for (file, book) in books {
            let answer = try await Answer(Fixtures.url("GSHEET-002/\(file)"))
            let proposal = answer.proposal
            var closed = 0
            for cell in try #require(book["cells"] as? [[String: Any]]) {
                let address = try #require(cell["cell"] as? String)
                let note: Comment = "\(file) \(address)"
                let result = cell["result"] as? String
                let reasons = Set(cell["reasons"] as? [String] ?? [])
                switch result {
                case "formula":
                    let after = try #require(cell["after"] as? String)
                    let isAlone = cell["array"] as? Bool == true
                    let edit: ContentOperation = isAlone ? .setArrayFormula(after) : .setText(after)
                    #expect(answer.edits(of: address) == ["formula \(edit)"], note)
                case "value": #expect(answer.edits(of: address) == ["formula remove"], note)
                case "error":
                    #expect(
                        answer.edits(of: address) == ["formula remove", "type \(ContentOperation.setText("e"))"], note)
                default:
                    #expect(answer.edits(of: address).isEmpty, note)
                    if result == "impossible" { closed += 1 }
                    continue
                }
                let fix = try #require(
                    proposal.fixes.first {
                        $0.edits.contains { $0.site.isIn(address) }
                    }, note)
                #expect(fix.kind == Self.kind(reasons), note)
                #expect("\(fix.loss)" == cell["loss"] as? String, note)
                // that the result does not grow is a matter of the cell and not of the text
                let isArray =
                    result == "formula" && (cell["kind"] as? String == "array" || cell["array"] as? Bool == true)
                let told = Set(cell["consequences"] as? [String] ?? []).union(isArray ? ["fixedArea"] : [])
                #expect(Set(fix.consequences.map(\.rawValue)) == told, note)
                let hasValue = [.frozenFormula, .frozenError, .unsupportedFormula].contains(fix.kind)
                #expect(fix.values.isEmpty != hasValue, note)
            }
            var noted: Set<String> = []
            for cell in try #require(book["cells"] as? [[String: Any]]) where cell["result"] as? String != "value" {
                for notice in cell["notices"] as? [String] ?? [] {
                    let remark = try #require(GoogleNotice(rawValue: notice)).note
                    noted.insert("\(cell["cell"] ?? "") \(remark.kind) \(remark.reason)")
                }
            }
            let asked = proposal.notes.filter { $0.reason != .inUse }
            if book["cells"] != nil { #expect(Self.lines(asked) == noted, "\(file)") }
            let left = proposal.leftovers.map(\.reason)
            #expect(left == (closed > 0 ? [.noSavedValue] : []), "\(file)")
            if case .cells(_, _, _, let count) = proposal.leftovers.first?.place { #expect(count == closed) }

            // the core takes the list as it is
            let consents = try proposal.consents()
            #expect(consents.flatMap(\.fixes).count == proposal.fixes.count)
            #expect(proposal.fixes.allSatisfy { !$0.recalculates && $0.kind.mode == .adapt })
            if proposal.canStart {
                let plan = try ContentPlanner(answer.source).plan(proposal, mode: .adapt)
                #expect(!plan.asksToRecalculate)
                #expect(plan.parts.map(\.edits.count).reduce(0, +) == proposal.editCount)
            }
            let again = try await Answer(Fixtures.url("GSHEET-002/\(file)")).proposal
            #expect(again.fixes == proposal.fixes && again.leftovers == proposal.leftovers, "\(file)")
            // a corrected workbook has nothing left to correct
            if closed == 0, let after = book["after"] as? String {
                let second = try await Answer(Fixtures.url("GSHEET-002/\(after)")).proposal
                #expect(second.fixes.isEmpty && second.leftovers.isEmpty, "\(after)")
            }
        }
    }

    /// "A1 textFormat dependsOnLanguage"
    private static func lines(_ notes: [ContentNote]) -> Set<String> {
        Set(
            notes.map { note in
                let place =
                    switch note.place {
                    case .cells(_, _, let area, _):
                        CellAddress(row: area.firstRow, column: area.firstColumn).map(\.description) ?? "?"
                    case .sheet: "sheet"
                    case .name(let name): name.value
                    default: "?"
                    }
                return "\(place) \(note.kind) \(note.reason)"
            })
    }

    @Test func whatStaysIsShown() async throws {
        let rule =
            "<conditionalFormatting sqref=\"A1:A2\"><cfRule type=\"expression\" priority=\"1\">"
            + "<formula>MINIFS(A1,B1,1)&gt;1</formula></cfRule></conditionalFormatting>"
        let cells =
            row(1, cell("A1", Self.frozen("FLATTEN(D1:E2)", "2"), "2"), cell("B1", "ISEMAIL(C1)", "0", type: "b"))
            + row(
                2, cell("A2", Self.rest, "2"), cell("B2", "ROUND(C1)&amp;TEXT(C1,&quot;yyyy&quot;)", "1", type: "str"))
            + row(3, cell("A3", Self.rest, "2")) + row(4, cell("A4", Self.rest, "3"))
        let asking = row(9, cell("C9", "ISFORMULA(A1:A3)", "1", type: "b"))
        let name = "<definedName name=\"best\">IMAGE(One!$A$1)</definedName>"
        let found = try await answer(export(cells + asking, behind: rule, names: name)).proposal
        #expect(
            Self.lines(found.notes) == [
                "A1 frozenFormula inUse", "A2 frozenFormula inUse", "A4 frozenFormula unusualForm",
                "B1 googleFunction noEquivalent", "B2 textFormat dependsOnLanguage", "sheet formula outsideCells",
                "best image noEquivalent",
            ])
        #expect(found.notes.first { $0.reason == .inUse }?.formula?.value == "FLATTEN(D1:E2)")
        // shown, and in the way of nothing
        #expect(found.canStart && found.fixes.map(\.kind) == [.missingArgument, .functionPrefix])
        #expect(try found.consents().map(\.kind) == [.record])
        // a workbook Excel has saved: only the stand-ins
        let trace = try await answer(export(cells + asking, isGoogle: false)).proposal
        #expect(Set(trace.notes.map(\.kind)) == [.frozenFormula])
    }

    /// The same remark in every row: the first ones one by one, the others together.
    @Test func manyNotesOfOneKind() async throws {
        let rows = (1...1_200).map { row($0, cell("A\($0)", "TEXT(B1,&quot;yyyy&quot;)", "2026", type: "str")) }
        let notes = try await answer(export(rows.joined())).proposal.notes
        #expect(notes.count == 1_001 && notes.dropLast().allSatisfy { $0.formula != nil })
        guard case .cells(_, _, let area, let count) = notes.last?.place else {
            Issue.record("no cells")
            return
        }
        #expect(area == CellArea(firstRow: 1_001, firstColumn: 1, lastRow: 1_200, lastColumn: 1) && count == 200)
        #expect(notes.last?.formula == nil)
    }

    private func answer(_ book: [UInt8], policy: GooglePolicy = GooglePolicy()) async throws -> Answer {
        try await withFile(book, extension: "xlsx") { try await Answer($0, policy: policy) }
    }

    private static func frozen(_ source: String, _ constant: String) -> String {
        "IFERROR(__xludf.DUMMYFUNCTION(\"\(source)\"),\(constant))"
    }

    private static let rest = frozen("\"\"COMPUTED_VALUE\"\"", "2")

    @Test func aGroupIsOnePlace() async throws {
        let shared = " t=\"shared\" si=\"0\""
        let book = export(
            row(1, cell("A1", "ROUND(B1)", "1", f: shared + " ref=\"A1:A3\""))
                + row(2, cell("A2", "", "2", f: shared)) + row(3, cell("A3", "", "3", f: shared)))
        let found = try await answer(book).proposal
        #expect(found.fixes.map(\.kind) == [.missingArgument])
        #expect(found.editCount == 1)
        guard case .cells(_, _, let range, let count) = found.fixes.first?.place else {
            Issue.record("no cells")
            return
        }
        #expect(range == CellArea(firstRow: 1, firstColumn: 1, lastRow: 3, lastColumn: 1) && count == 3)
    }

    /// Where the formula goes, it goes in every cell of the group, and each has to have its value.
    @Test func aGroupWithoutAFormulaForIt() async throws {
        func book(_ last: String?) -> [UInt8] {
            let shared = " t=\"shared\" si=\"7\""
            return export(
                row(1, cell("A1", "INDEX(B1:C1)", "1", f: shared + " ref=\"A1:A2\""))
                    + row(2, cell("A2", "", last, f: shared)))
        }
        let whole = try await answer(book("2"))
        #expect(whole.edits(of: "A1") == ["formula remove"] && whole.edits(of: "A2") == ["formula remove"])
        #expect(whole.proposal.fixes.map(\.id) == [FixID(.unsupportedFormula, 1)])
        #expect(whole.proposal.fixes.first?.values == [.number("1"), .number("2")])
        let part = try await answer(book(nil)).proposal
        #expect(part.fixes.isEmpty && part.leftovers.map(\.reason) == [.noSavedValue])
        #expect(!part.canStart)
        // the last cell has a text of its own and stays, so the group cannot lose the formula of the first one
        for area in ["A1", "A1:A2"] {
            let shared = " t=\"shared\" si=\"7\""
            let odd = try await answer(
                export(
                    row(1, cell("A1", "INDEX(B1:C1)", "1", f: shared + " ref=\"\(area)\""))
                        + row(2, cell("A2", "SUM(B2)", "1", f: shared)))
            ).proposal
            #expect(odd.fixes.isEmpty && odd.leftovers.map(\.reason) == [.noSavedValue])
        }
    }

    /// `$A$1:A1` grows from cell to cell, so what fits in the first cell need not fit in the others.
    @Test func bracesOfAGroup() async throws {
        let shared = " t=\"shared\" si=\"0\""
        let found = try await answer(
            export(
                row(1, cell("C1", "SUM({$A$1:A1;B1:B1})", "1", f: shared + " ref=\"C1:C2\""))
                    + row(2, cell("C2", "", "2", f: shared))))
        #expect(found.proposal.fixes.map(\.kind) == [.unsupportedFormula])
        #expect(found.proposal.editCount == 2)
    }

    /// Two groups with one number: the cells belong to the last one before them.
    @Test func aNumberUsedTwice() async throws {
        let first = " t=\"shared\" si=\"0\" ref=\"A1:A2\""
        let second = " t=\"shared\" si=\"0\" ref=\"A3:A4\""
        let found = try await answer(
            export(
                row(1, cell("A1", "INDEX(B1:C1)", "1", f: first))
                    + row(2, cell("A2", "", "1", f: " t=\"shared\" si=\"0\""))
                    + row(3, cell("A3", "SUM(B3)", "1", f: second))
                    + row(4, cell("A4", "", "1", f: " t=\"shared\" si=\"0\""))))
        #expect(found.edits(of: "A2") == ["formula remove"] && found.edits(of: "A4").isEmpty)
    }

    /// The group is not written the way we know: a formula Excel opens stays and is shown, another one is a leftover.
    @Test(arguments: [
        " t=\"shared\" si=\"3\"", " t=\"array\"", " t=\"array\" ref=\"A1\"", " t=\"array\" ref=\"B1:B2\"",
        " t=\"array\" ref=\"B:B\"", " t=\"dataTable\" ref=\"B2\"", " ref=\"B2\"",
    ])
    func aGroupOfUnknownCells(mark: String) async throws {
        let open = try await answer(export(row(2, cell("B2", "MINIFS(D1:D3,E1:E3,1)", "1", f: mark)))).proposal
        #expect(open.fixes.isEmpty && open.leftovers.isEmpty)
        #expect(Self.lines(open.notes) == ["B2 formula unreadable"])
        let closed = try await answer(export(row(2, cell("B2", "SORT(D1:D3)", "1", f: mark)))).proposal
        #expect(closed.fixes.isEmpty && closed.leftovers.map(\.reason) == [.unreadable] && closed.notes.isEmpty)
    }

    /// The cells of an array are the same, whatever corner is written first.
    @Test func theCornersOfAnArray() async throws {
        func book(_ area: String) -> [UInt8] {
            export(
                row(1, cell("A1", "UNIQUE(D1:D3)", "1", f: " t=\"array\" ref=\"\(area)\""), "<c r=\"B1\"><v>2</v></c>")
                    + row(2, "<c r=\"A2\"><v>3</v></c><c r=\"B2\"><v>4</v></c>"))
        }
        let usual = try await answer(book("A1:B2")).proposal
        #expect(usual.fixes.map(\.kind) == [.functionPrefix])
        for area in ["B2:A1", "B1:A2", "A2:B1", "$A$1:$B$2"] {
            #expect(try await answer(book(area)).proposal.fixes == usual.fixes, "\(area)")
        }
    }

    /// `{A1:B`: Excel does not open the workbook, and a value would hide that the file is damaged.
    @Test func aFormulaWithoutItsEnd() async throws {
        let found = try await answer(
            export(row(1, cell("A1", "SUM({D1:E", "1"), cell("B1", "SORT(D1:D3)", "1")))
        ).proposal
        #expect(found.fixes.map(\.kind) == [.functionPrefix] && !found.canStart)
        #expect(found.leftovers.map(\.reason) == [.unreadable] && found.notes.isEmpty)
        // no reason for Excel to refuse it is known
        let open = try await answer(export(row(1, cell("A1", "SUM((D1", "1")))).proposal
        #expect(open.leftovers.isEmpty && Self.lines(open.notes) == ["A1 formula unreadable"])
        let rule =
            "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\">"
            + "<formula>SUM({D1:E</formula></cfRule></conditionalFormatting>"
        #expect(try await answer(export("", behind: rule)).proposal.leftovers.map(\.reason) == [.notSupported])
    }

    /// Which cell is meant nobody can tell, and the core would change another one.
    @Test func cellsThatCannotBeFound() async throws {
        let sort = cell("A1", "SORT(D1:D3)", "1")
        for cells in [
            row(1, "<c r=\"A1\"><v>1</v></c>", sort), row(1, sort, "<c r=\"A1\"><v>1</v></c>"),
            row(1, sort) + row(1, sort), row(2, sort), row(1, sort) + row(2, "<c r=\"zz\"><v>1</v></c>"),
            row(1, "<c r=\"A1\"><f>SUM(D1)</f><f>SORT(D1:D3)</f><v>1</v></c>"),
        ] {
            let found = try await answer(export(cells)).proposal
            #expect(found.fixes.isEmpty && found.leftovers.map(\.cause.rawValue) == ["GSHEET-002.unreadableSheet"])
        }
        // in another order each of them is still the only one
        let apart = row(2, "<c r=\"A2\"><v>1</v></c>") + row(1, "<c r=\"B1\"><v>1</v></c>", sort)
        #expect(try await answer(export(apart)).proposal.canStart)
        #expect(try await answer(export(row(1, sort), names: "")).proposal.canStart)
    }

    /// Nothing is no number: there is no value to put in place of the formula.
    @Test func anEmptyValueIsNone() async throws {
        for value in ["", "x", "NaN"] {
            let found = try await answer(export(row(1, cell("A1", "INDEX(D1:E1)", value)))).proposal
            #expect(found.fixes.isEmpty && found.leftovers.map(\.reason) == [.noSavedValue], "\(value)")
        }
    }

    @Test func theRestIsOneRowPerSheet() async throws {
        let found = try await answer(
            export(
                row(1, cell("A1", Self.frozen("FLATTEN(D1:E2)", "2"), "2"), cell("B1", "ROUND(C1)", "1"))
                    + row(2, cell("A2", Self.rest, "2")) + row(3, cell("A3", Self.rest, "2"))
                    + row(4, cell("A4", Self.rest, "3")))
        ).proposal
        #expect(found.fixes.map(\.kind) == [.frozenFormula, .missingArgument, .frozenResult])
        #expect(found.fixes.first?.before?.value == "FLATTEN(D1:E2)" && found.fixes.first?.after?.value == "2")
        #expect(found.fixes.last?.edits.count == 2)  // A4 shows another value than its constant
        #expect(try found.consents().map(\.kind) == [.record, .formulaToValue])
    }

    /// `ISFORMULA` of a cell that would lose its formula, however the cell is named.
    @Test func whoAsksForAFormula() async throws {
        let stand = row(1, cell("A1", Self.rest, "2")) + row(2, cell("A2", Self.rest, "2"))
        func kept(_ asking: String, behind: String = "", names: String = "") async throws -> [String] {
            let book = export(stand + (asking.isEmpty ? "" : row(9, asking)), behind: behind, names: names)
            let found = try await answer(book)
            return ["A1", "A2"].filter { found.edits(of: $0).isEmpty }
        }
        #expect(try await kept("") == [])
        #expect(try await kept(cell("C9", "ISFORMULA(A1)", "1", type: "b")) == ["A1"])
        #expect(try await kept(cell("C9", "isformula( one!$A$2 )", "1", type: "b")) == ["A2"])
        #expect(try await kept(cell("C9", "_xlfn.FORMULATEXT('One'!A1:A2)", "x", type: "str")) == ["A1", "A2"])
        #expect(try await kept(cell("C9", "ISFORMULA(Two!A1)", "1", type: "b")) == [])
        #expect(try await kept(cell("C9", "ISFORMULA(OFFSET(A1,1,0))", "1", type: "b")) == ["A1", "A2"])
        #expect(try await kept(cell("C9", "&quot;ISFORMULA(A1)&quot;", "x", type: "str")) == [])
        let rule =
            "<conditionalFormatting sqref=\"A1:A2\"><cfRule type=\"expression\" priority=\"1\">"
            + "<formula>ISFORMULA(A1)</formula></cfRule></conditionalFormatting>"
        #expect(try await kept("", behind: rule) == ["A1", "A2"])
        #expect(try await kept("", names: "<definedName name=\"q\">ISFORMULA(One!A1)</definedName>") == ["A1", "A2"])
        #expect(try await kept("", names: "<definedName name=\"DummyFunction\">1</definedName>") == ["A1", "A2"])
    }

    /// Nothing is offered while Excel would refuse the workbook for a rule or a name.
    @Test func formulasOutsideTheCells() async throws {
        let cells = row(1, cell("A1", "ROUND(B1)", "1"))
        func rule(_ formula: String) -> String {
            "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\">"
                + "<formula>\(formula)</formula></cfRule></conditionalFormatting>"
        }
        let open = try await answer(export(cells, behind: rule("REGEXMATCH(A1,&quot;x&quot;)"))).proposal
        #expect(open.canStart && open.fixes.count == 1)
        let shut = try await answer(export(cells, behind: rule("SUM(SORT(A1:A3))&gt;1"))).proposal
        #expect(!shut.canStart && shut.leftovers.map(\.reason) == [.notSupported])
        let name = "<definedName name=\"best\">SORT(One!$A$1:$A$3)</definedName>"
        let named = try await answer(export(cells, names: name)).proposal
        #expect(
            named.leftovers.map(\.place) == [.name(SensitiveText(value: "best", sensitivity: .userName))])
    }

    @Test func otherWorkbooks() async throws {
        let cells = row(1, cell("A1", "ROUND(B1)", "1"), cell("B1", "INDEX(A1:B2)", nil))
        let foreign = try await answer(export(cells, isGoogle: false)).proposal
        #expect(foreign.fixes.isEmpty && foreign.leftovers.isEmpty)
        // a sheet that ends too early
        let broken = try await answer(export(cells + "<row>")).proposal
        #expect(broken.leftovers.map(\.reason) == [.unreadable])
        #expect(broken.leftovers.first?.cause.rawValue == "GSHEET-002.unreadableSheet")
        let nowhere = try await answer(export("<row><c><f>ROUND(B1)</f><v>1</v></c></row>")).proposal
        #expect(nowhere.leftovers.map(\.reason) == [.unreadable])
    }

    @Test func theOwnerDecidesOtherwise() async throws {
        let book = export(
            row(1, cell("A1", Self.rest, "2"), cell("B1", "SUM(UNIQUE(C1:C3))", "1"))
                + row(2, cell("A2", "TEXT(C1,&quot;yyyy&quot;)", "2026", type: "str")))
        var policy = GooglePolicy()
        policy.frozen = .keep
        policy.differing = .value
        policy.textFormats = .value
        let found = try await answer(book, policy: policy).proposal
        #expect(found.fixes.map(\.id) == [FixID(.unsupportedFormula, 1), FixID(.unsupportedFormula, 2)])
        #expect(try found.consents().map(\.kind) == [.formulaToValue])
    }

    /// `XLOPT_GSHEET_BOOKS=<folder>`: what the module says of real exports. Prints numbers only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_GSHEET_BOOKS"] != nil))
    func realExports() async throws {
        let folder = URL(filePath: ProcessInfo.processInfo.environment["XLOPT_GSHEET_BOOKS"] ?? "")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "xlsx" }.sorted { $0.path < $1.path }
        for (number, file) in files.enumerated() {
            let source = await preflight(file, limits: ReadLimits(), log: SilentLog())
            guard source.context != nil, source.package != nil else {
                print("\(number + 1): not readable")
                continue
            }
            let found = try await Answer(file)
            var kinds: [String: Int] = [:]
            for fix in found.proposal.fixes { kinds[fix.kind.rawValue, default: 0] += 1 }
            let left = found.proposal.leftovers.map { "\($0.reason)" }
            print(
                "\(number + 1): edits \(found.proposal.editCount), \(kinds.sorted { $0.key < $1.key }), left \(left), notes \(found.proposal.notes.count)"
            )
            _ = try found.proposal.consents()
            guard found.proposal.canStart else { continue }
            do {
                _ = try ContentPlanner(found.source).plan(found.proposal, mode: .adapt)
            } catch ContentError.execution(let error) {
                // not a matter of the list: the workbook itself may not be written
                print("   \(error)")
            }
        }
    }
}

extension ContentSite {
    fileprivate func isIn(_ cell: String) -> Bool {
        if case .cell(let address, _) = self { address.description == cell } else { false }
    }
}
