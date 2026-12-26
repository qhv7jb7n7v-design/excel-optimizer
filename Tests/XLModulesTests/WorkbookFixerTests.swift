import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// A workbook with causes of REPAIR-001 and of GSHEET-002: one list, one copy, one check (design 7.1, section 1.3).

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let audit = OpeningAudit { $0.code.rawValue.hasPrefix("A-09.") || $0.code.rawValue == "GSHEET-001.mayNotOpen" }
private let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""

/// An export with the sheet "One" (or `title`).
private func made(
    _ cells: String, names: String = "", title: String = "One", more: [PackagePart] = [],
    sheets: String? = nil
) throws -> URL {
    let marks =
        "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" "
        + "xmlns:mv=\"urn:schemas-microsoft-com:mac:vml\" "
        + "xmlns:mx=\"http://schemas.microsoft.com/office/mac/excel/2008/main\""
    let workbook =
        "<workbook \(main) \(marks)><sheets>"
        + (sheets ?? "<sheet name=\"\(title)\" sheetId=\"1\" r:id=\"r1\"/>") + "</sheets>"
        + (names.isEmpty ? "" : "<definedNames>\(names)</definedNames>") + "</workbook>"
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-both-\(UUID().uuidString).xlsx")
    let sheet = "<worksheet \(main)><sheetData>\(cells)</sheetData></worksheet>"
    try Data(zip(smallWorkbook(workbook: workbook, sheet: sheet) + more)).write(to: url)
    return url
}

private func row(_ address: String, _ formula: String, _ value: String) -> String {
    "<row r=\"\(address.dropFirst())\"><c r=\"\(address)\"><f>\(formula)</f><v>\(value)</v></c></row>"
}

private func proposal(_ url: URL, _ fixer: any ContentFixer) async throws -> ContentProposal {
    let opened = await preflight(url, limits: ReadLimits(), log: SilentLog())
    return try await fixer.propose(
        try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
}

/// Through the session, as the program does it: written, checked, diagnosed. Afterwards nothing is left to change.
private func goesThrough(_ url: URL, _ mode: ContentMode) async throws -> ContentReport {
    let opened = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let session = try RepairSession(
        source: opened, sourceURL: url, fixer: WorkbookFixer(mode: mode), optimizers: [], audit: audit, measures: false)
    let book = try await session.repair(
        ContentAnswers(), accepted: Set(ConsentKind.allCases), granted: [], progress: Unheard())
    #expect(book.report.l2.passed)
    let again = try await WorkbookFixer(mode: .adapt).propose(
        try #require(book.preflight.package), context: try #require(book.preflight.context), answers: ContentAnswers())
    #expect(mode == .repair || again.fixes.isEmpty)
    #expect(again.leftovers.isEmpty)
    await session.discard()
    return book.report
}

private struct Unheard: RepairProgressReceiver {
    func report(_ progress: RepairProgress) {}
    func temporaryFile(_ url: URL?) {}
}

@Suite struct WorkbookFixerTests {
    private static let sort = row("A1", "SORT(C1:C6)", "1")
    private static let badAddress = row("B2", "$f5a$5+1", "4")
    private static let emptyName = "<definedName name=\"Value\"></definedName>"

    @Test(arguments: ContentMode.allCases) func oneListOneCopy(mode: ContentMode) async throws {
        let url = try made(Self.sort + Self.badAddress + row("A3", "MINIFS(C1:C6,D1:D6,1)", "2"), names: Self.emptyName)
        // either module alone would not get a copy past the diagnosis
        #expect(try await !proposal(url, RepairFixer()).canStart)
        let list = try await proposal(url, WorkbookFixer(mode: mode))
        #expect(list.canStart && list.mode == .repair)
        // MINIFS without its prefix keeps no workbook closed: the repair does not ask about it
        let kinds: [FixKind] = [.emptyName, .badAddress, .functionPrefix]
        #expect(list.fixes.map(\.kind) == kinds + (mode == .adapt ? [.functionPrefix] : []))
        #expect(list.fixes.contains { $0.after?.value.contains("MINIFS") == true } == (mode == .adapt))
        let consents = try list.consents()
        #expect(consents.map(\.kind) == (mode == .adapt ? [.record] : []) + [.lost, .address, .googleDifference])
        let report = try await goesThrough(url, mode)
        #expect(report.mode == .repair && report.fixes == list.fixes)
    }

    @Test func theBookOfTheFixtures() async throws {
        let url = Fixtures.url("MIXED-001/pos_two_modules.xlsx")
        let list = try await proposal(url, WorkbookFixer(mode: .adapt))
        #expect(list.canStart && list.mode == .repair)
        #expect(list.fixes.filter { $0.kind == .badAddress }.count == 2)
        #expect(list.fixes.filter { $0.kind == .missingArgument }.count == 1)
        let needed = try await proposal(url, WorkbookFixer(mode: .repair)).fixes
        #expect(needed.count <= list.fixes.count && needed.contains { $0.kind == .missingArgument })
        _ = try await goesThrough(url, .repair)
    }

    /// Changes that Excel does not need to open the workbook are not a condition of its repair.
    @Test func aRepairAsksOnlyForWhatItNeeds() async throws {
        let url = try made(row("A1", "MINIFS(C1:C6,D1:D6,1)", "2") + Self.badAddress)
        #expect(try await proposal(url, WorkbookFixer(mode: .repair)).fixes.map(\.kind) == [.badAddress])
        #expect(
            try await proposal(url, WorkbookFixer(mode: .adapt)).fixes.map(\.kind) == [.badAddress, .functionPrefix])
        _ = try await goesThrough(url, .adapt)
    }

    /// With causes of one module the list is that of the module.
    @Test func aBookOfOneModule() async throws {
        for name in ["pos_sort_forms", "pos_missing_argument", "pos_braces", "neg_sort_computed", "neg_not_needed"] {
            let url = Fixtures.url("GSHEET-002/\(name).xlsx")
            let own = try await proposal(url, GoogleContentFixer())
            for mode in ContentMode.allCases {
                let list = try await proposal(url, WorkbookFixer(mode: mode))
                #expect(list.fixes == own.fixes && list.leftovers == own.leftovers, "\(name), \(mode)")
                #expect(list.mode == .adapt)
            }
        }
        // what Excel opens without: a prefix alone, IFNA, a frozen formula
        for name in ["pos_prefix_same", "pos_unique_caveat", "pos_frozen_values"] {
            let list = try await proposal(Fixtures.url("GSHEET-002/\(name).xlsx"), WorkbookFixer(mode: .repair))
            #expect(list.fixes.isEmpty && list.leftovers.isEmpty, "\(name)")
        }
        let some = try await proposal(
            Fixtures.url("GSHEET-002/pos_without_argument.xlsx"), WorkbookFixer(mode: .repair))
        #expect(some.fixes.map(\.kind) == [.sortOrder, .arrayLiteral])
        let url = Fixtures.url("REPAIR-001/pos_two_causes.xlsx")
        let own = try await proposal(url, RepairFixer())
        for mode in ContentMode.allCases {
            #expect(try await proposal(url, WorkbookFixer(mode: mode)).fixes == own.fixes)
        }
    }

    // MARK: one cell, two modules

    @Test func theArgumentsAreThoseOfGoogle() async throws {
        let url = try made(
            row("A1", "CEILING(C2)", "3") + Self.sort.replacing("A1", with: "A2").replacing("r=\"1\"", with: "r=\"2\""))
        #expect(try await proposal(url, RepairFixer()).fixes.map(\.kind) == [.argumentCount])
        let list = try await proposal(url, WorkbookFixer(mode: .repair))
        #expect(list.canStart && list.fixes.map(\.kind) == [.missingArgument, .functionPrefix])
        #expect(list.fixes.first?.after?.value == "CEILING(C2,1)")
        _ = try await goesThrough(url, .repair)
    }

    @Test func aLostAddressLeavesNoFormulaToAdapt() async throws {
        let url = try made(row("A1", "MINIFS(C1:C6,D1:D6,1)+$f5a$5", "3"))
        let list = try await proposal(url, WorkbookFixer(mode: .adapt))
        #expect(list.canStart && list.fixes.map(\.kind) == [.badAddress])
        _ = try await goesThrough(url, .adapt)
    }

    @Test(arguments: [
        // the number is calculated anew, the formula is another one
        ("<row r=\"1\"><c r=\"A1\"><f>MINIFS(C1:C6,D1:D6,1)</f><v>abc</v></c></row>", "A-09.notNumber"),
        // three arguments stay three
        (row("A1", "MINIFS(C1:C6,D1:D6,1)+FLOOR(C2,1,0)", "3"), "A-09.argumentCount"),
        // a member of the group whose formula is changed
        (
            "<row r=\"1\"><c r=\"A1\"><f t=\"shared\" si=\"0\" ref=\"A1:A2\">MINIFS(C$1:C$6,D$1:D$6,1)</f><v>1</v></c></row>"
                + "<row r=\"2\"><c r=\"A2\"><f t=\"shared\" si=\"0\"/><v>abc</v></c></row>", "A-09.notNumber"
        ),
    ])
    func whatDoesNotFollowIsLeft(cells: String, cause: String) async throws {
        let url = try made(cells)
        let list = try await proposal(url, WorkbookFixer(mode: .adapt))
        #expect(!list.canStart && list.mode == .repair)
        #expect(list.leftovers.contains { $0.cause.rawValue == cause && $0.reason == .ambiguous }, "\(list.leftovers)")
    }

    /// The new name of the sheet would have to go into the same formula.
    @Test func aLongSheetName() async throws {
        let title = String(repeating: "n", count: 40)
        let list = try await proposal(
            made(row("A1", "MINIFS(\(title)!C1:C6,D1:D6,1)", "1"), title: title), WorkbookFixer(mode: .adapt))
        #expect(!list.canStart)
        #expect(list.leftovers.contains { $0.cause.rawValue == "A-09.longSheetName" && $0.reason == .unknownMention })
        // another cell is no obstacle
        let apart = try made(row("A1", "SORT(C1:C6)", "1") + row("A2", "SUM(\(title)!C1:C6)", "1"), title: title)
        #expect(
            try await proposal(apart, WorkbookFixer(mode: .repair)).fixes.map(\.kind) == [
                .longSheetName, .functionPrefix,
            ])
        _ = try await goesThrough(apart, .repair)
    }

    /// The row is written in another order while a cell of it gets another formula.
    @Test func cellsOutOfOrder() async throws {
        let cells =
            "<row r=\"1\"><c r=\"B1\"><v>1</v></c><c r=\"A1\"><f>SORT(C1:C6)</f><v>1</v></c></row>"
        let url = try made(cells)
        let list = try await proposal(url, WorkbookFixer(mode: .adapt))
        #expect(list.canStart && list.fixes.map(\.kind) == [.cellOrder, .functionPrefix])
        // MINIFS loses nothing either: one checkbox for both modules
        let same = try made(cells.replacing("SORT(C1:C6)", with: "MINIFS(C1:C6,D1:D6,1)"))
        #expect(try await proposal(same, WorkbookFixer(mode: .adapt)).consents().map(\.fixes.count) == [2])
        _ = try await goesThrough(url, .adapt)
    }

    /// A formula lacks its argument outside of the cells too, and there nobody adds it.
    @Test func oneArgumentIsStillMissing() async throws {
        let url = try made(row("A1", "ROUND(C1)", "1"), names: "<definedName name=\"r\">ROUND(One!$C$1)</definedName>")
        for mode in ContentMode.allCases {
            #expect(try await !proposal(url, WorkbookFixer(mode: mode)).leftovers.isEmpty)
        }
    }

    /// `ROUND(C1)` closes the workbook, the frozen formula beside it does not.
    @Test func theRepairLeavesWhatOpens() async throws {
        let frozen = "IFERROR(__xludf.DUMMYFUNCTION(&quot;FLATTEN(C1:D2)&quot;),2.0)"
        let url = try made(row("A1", "ROUND(C1)", "1") + row("A2", frozen, "2") + row("A3", "LAMBDA(r,r)(1)", "1"))
        let list = try await proposal(url, WorkbookFixer(mode: .repair))
        #expect(list.fixes.compactMap(\.after?.value) == ["ROUND(C1,0)", "_xlfn.LAMBDA(_xlpm.r,_xlpm.r)(1)"])
        #expect(try await proposal(url, WorkbookFixer(mode: .adapt)).fixes.count == 3)
    }

    /// Nothing to show: a corrected formula would not help.
    @Test(arguments: ContentMode.allCases) func aBookWithoutSheetsIsRefused(mode: ContentMode) async throws {
        let sort = "<definedName name=\"best\">SORT($A$1:$A$3)</definedName>"
        for names in ["", sort] {
            let list = try await proposal(made(Self.sort, names: names, sheets: ""), WorkbookFixer(mode: mode))
            #expect(list.fixes.isEmpty && !list.canStart)
            #expect(list.leftovers.contains { $0.cause.rawValue == "A-09.noSheets" && $0.reason == .notSupported })
        }
    }

    /// A sheet nothing leads to any more uses a name: the corrected copy keeps it, and so does the reduction after it.
    @Test(arguments: ContentMode.allCases) func aLostRelationshipCostsNoName(mode: ContentMode) async throws {
        let stray = "<worksheet \(main)><sheetData>\(row("A1", "used*2", "2"))</sheetData></worksheet>"
        let names =
            "<definedName name=\"used\">One!$C$1</definedName><definedName name=\"spare\">One!$C$2</definedName>"
        let url = try made(
            Self.sort, names: names, more: [PackagePart("xl/worksheets/sheet9.xml", stray)])
        let session = try RepairSession(
            source: await preflight(url, limits: ReadLimits(), log: SilentLog()), sourceURL: url,
            fixer: WorkbookFixer(mode: mode), optimizers: [], audit: audit, measures: false)
        let book = try await session.repair(
            ContentAnswers(), accepted: Set(ConsentKind.allCases), granted: [], progress: Unheard())
        let package = try #require(book.preflight.package)
        let text = String(
            decoding: try package.stream(PartName(rawValue: "/xl/workbook.xml")).readAll(maxBytes: 1 << 20),
            as: UTF8.self)
        #expect(text.contains(names))
        let offer = try await NameOptimizer().propose(package, context: try #require(book.preflight.context))
        let offered = offer.opportunities.compactMap(\.changeSet.book).flatMap(\.basis.candidates).map(\.index)
        #expect(offered == [1])
        await session.discard()
    }

    /// `workbook.xml` is no XML: the list says so, it does not fail.
    @Test(arguments: ContentMode.allCases) func aWorkbookNobodyCanRead(mode: ContentMode) async throws {
        let url = try made(Self.sort, names: "<definedName name=\"x\">1</definedNam>")
        let list = try await proposal(url, WorkbookFixer(mode: mode))
        #expect(list.fixes.isEmpty && list.leftovers.contains { $0.reason == .unreadable })
    }

    @Test func aLongListCanBeStopped() async throws {
        let lists = manyArrays(5_000)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try WorkbookFixer.joined(lists.repair, lists.google, lists.report, known: lists.known)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

/// `count` array formulas one under the other, a lost address inside of every fourth, and a leftover for every cell.
func manyArrays(_ count: Int) -> (
    repair: ContentProposal, google: ContentProposal, report: OpeningReport, known: Set<PartName>
) {
    let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
    func place(_ row: Int, _ height: Int) -> ContentPlace {
        .cells(
            sheet: .part(part), name: SensitiveText(value: "One", sensitivity: .userName),
            range: CellArea(firstRow: row, firstColumn: 1, lastRow: row + height - 1, lastColumn: 1), count: height)
    }
    func fix(_ kind: FixKind, _ number: Int, _ row: Int, _ height: Int, _ operation: ContentOperation) -> ContentFix {
        ContentFix(
            id: FixID(kind, number), place: place(row, height),
            before: SensitiveText(value: "ROUND(B1)", sensitivity: .content), loss: .formula,
            edits: CellAddress(row: row, column: 1).map {
                [ContentEdit(part: part, site: .cell($0, .formula), operation: operation)]
            } ?? [])
    }
    let changes = (0..<count).map { fix(.missingArgument, $0 + 1, $0 * 4 + 1, 4, .setText("ROUND(B1,0)")) }
    let repairs = (0..<(count / 4)).map { fix(.badAddress, $0 + 1, $0 * 16 + 3, 1, .remove) }
    let left = (0..<count).map { number in
        ContentLeftover(
            cause: FindingCode(rawValue: "A-09.missingArgument"), reason: .ambiguous, place: place(number * 4 + 1, 1))
    }
    return (
        ContentProposal(fixes: repairs, leftovers: left), ContentProposal(fixes: changes, leftovers: []),
        OpeningReport(entries: [OpeningReport.Entry(rule: .missingArgument, part: part, count: count, first: [])]),
        [part]
    )
}
