import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// L2 inside the write (design 3.2, section 5.5; ADR-0012 §6; T28). The temporary file is replaced after it was
// written and L1 is told to be content, so that only L2 stands between the damage and the user.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let first = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let second = PartName(rawValue: "/xl/worksheets/sheet2.xml")

private let main = "http://schemas.openxmlformats.org/"

/// Data in A1:B3. The tail: C1 and row 5 go, D2 (fill), row 6 (merge) and A8 (a note) stay; row 9 has a style and a
/// height, column F a style and a width. Two equal rules, one of which goes.
private let sheetText =
    "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\"><dimension ref=\"A1:D9\"/>"
    + "<sheetFormatPr defaultRowHeight=\"15\"/>"
    + "<cols><col min=\"1\" max=\"1\" width=\"12\" customWidth=\"1\"/><col min=\"6\" max=\"6\" width=\"20\" style=\"1\"/></cols>"
    + "<sheetData><row r=\"1\" ht=\"30\" customHeight=\"1\"><c r=\"A1\"><v>10</v></c><c r=\"B1\" s=\"1\"/><c r=\"C1\" s=\"1\"/></row>"
    + "<row r=\"2\"><c r=\"A2\"><f>A1*2</f><v>20</v></c><c r=\"D2\" s=\"2\"/></row>"
    + "<row r=\"3\"><c r=\"B3\" t=\"inlineStr\"><is><t>x</t></is></c></row><row r=\"5\"><c r=\"A5\" s=\"1\"/></row>"
    + "<row r=\"6\"><c r=\"A6\" s=\"1\"/><c r=\"B6\" s=\"1\"/></row><row r=\"8\"><c r=\"A8\" s=\"1\"/></row>"
    + "<row r=\"9\" s=\"1\" customFormat=\"1\" ht=\"40\"/></sheetData>"
    + "<mergeCells count=\"1\"><mergeCell ref=\"A6:B6\"/></mergeCells>"
    + rules("A1:A2", "A1", 1) + rules("A3:A4", "A3", 2) + "</worksheet>"

private func rules(_ sqref: String, _ cell: String, _ priority: Int) -> String {
    "<conditionalFormatting sqref=\"\(sqref)\"><cfRule type=\"expression\" dxfId=\"0\" priority=\"\(priority)\">"
        + "<formula>\(cell)&gt;5</formula></cfRule></conditionalFormatting>"
}

private func relationships(_ list: [(type: String, target: String)]) -> String {
    "<Relationships xmlns=\"\(main)package/2006/relationships\">"
        + list.enumerated().map {
            "<Relationship Id=\"r\($0 + 1)\" Type=\"\(main)officeDocument/2006/relationships/\($1.type)\" "
                + "Target=\"\($1.target)\"/>"
        }.joined() + "</Relationships>"
}

/// Two equal sheets, styles and a note on the first sheet.
private func parts(sheet: String = sheetText) -> [PackagePart] {
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    let overrides = [
        ("/xl/workbook.xml", "sheet.main+xml"), ("/xl/worksheets/sheet1.xml", "worksheet+xml"),
        ("/xl/worksheets/sheet2.xml", "worksheet+xml"), ("/xl/styles.xml", "styles+xml"),
        ("/xl/comments1.xml", "comments+xml"),
    ]
    return [
        PackagePart(
            "[Content_Types].xml",
            "<Types xmlns=\"\(main)package/2006/content-types\"><Default Extension=\"rels\" "
                + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + overrides.map { "<Override PartName=\"\($0)\" ContentType=\"\(type)\($1)\"/>" }.joined() + "</Types>"),
        PackagePart("_rels/.rels", relationships([("officeDocument", "xl/workbook.xml")])),
        PackagePart(
            "xl/workbook.xml",
            "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" "
                + "xmlns:r=\"\(main)officeDocument/2006/relationships\"><sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/>"
                + "<sheet name=\"T\" sheetId=\"2\" r:id=\"r2\"/></sheets></workbook>"),
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            relationships([
                ("worksheet", "worksheets/sheet1.xml"), ("worksheet", "worksheets/sheet2.xml"),
                ("styles", "styles.xml"),
            ])),
        PackagePart("xl/worksheets/sheet1.xml", sheet),
        PackagePart("xl/worksheets/_rels/sheet1.xml.rels", relationships([("comments", "../comments1.xml")])),
        PackagePart("xl/worksheets/sheet2.xml", sheet),
        PackagePart(
            "xl/comments1.xml",
            "<comments xmlns=\"\(main)spreadsheetml/2006/main\"><authors><author/></authors><commentList>"
                + "<comment ref=\"A8\" authorId=\"0\"><text/></comment></commentList></comments>"),
        PackagePart(
            "xl/styles.xml",
            "<styleSheet xmlns=\"\(main)spreadsheetml/2006/main\"><fills count=\"3\"><fill><patternFill "
                + "patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill><fill><patternFill "
                + "patternType=\"solid\"><fgColor rgb=\"FFFF0000\"/></patternFill></fill></fills><borders count=\"1\">"
                + "<border/></borders><cellXfs count=\"3\"><xf fillId=\"0\" borderId=\"0\"/><xf numFmtId=\"14\" fillId=\"0\" "
                + "borderId=\"0\"/><xf fillId=\"2\" borderId=\"0\"/></cellXfs><dxfs count=\"1\"><dxf><font><b/></font></dxf>"
                + "</dxfs></styleSheet>"),
    ]
}

private func area(_ row: Int, _ column: Int, _ lastRow: Int, _ lastColumn: Int) -> CellArea {
    CellArea(firstRow: row, firstColumn: column, lastRow: lastRow, lastColumn: lastColumn)
}

private struct Rule {
    var boundary = DataBoundary(maxRow: 3, maxColumn: 2)
    var classes: [UInt32] = [0, 0, 1]
    var keep = [KeepArea(area: area(6, 1, 6, 2), reason: .merge), KeepArea(area: area(8, 1, 8, 1), reason: .comment)]

    /// RANGE-001, -002 and -003 together, with the numbers `SheetCutter` finds for exactly this rule: the plan is
    /// consistent with itself and the real L1 has nothing to object to.
    func edit(sheet: String = sheetText, formats: Bool = true) throws -> SheetEdit {
        let basis = SheetBasis(boundary: boundary, styleClasses: classes, keep: keep)
        let tally = try SheetCutter.count(
            basis: basis, input: [], in: MemoryByteSource(Array(sheet.utf8)), limits: ReadLimits())
        return SheetEdit(
            basis: basis, cells: CellTrim(expected: tally.cellCounts),
            lines: LineStyleTrim(input: [], expected: tally.lineCounts),
            formats: formats
                ? [
                    FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:A4", rules: [0])]),
                    FormatBlockEdit(block: 1, rules: 1, groups: []),
                ] : [])
    }
}

/// A workbook in a folder of its own, written through the real `Executor`.
private final class Book {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l2-\(UUID().uuidString)")
    let source: URL
    let target: URL
    let bytes: [UInt8]

    init(_ parts: [PackagePart] = parts()) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        source = folder.appending(path: "source.xlsx")
        target = folder.appending(path: "copy.xlsx")
        bytes = zip(parts)
        try Data(bytes).write(to: source)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    static func plan(_ edits: [(PartName, SheetEdit)]) -> ExecutionPlan {
        let id = OpportunityID(rawValue: "RANGE-001")
        return ExecutionPlan(
            selected: [id],
            changes: edits.map { part, edit in
                PlannedChange(
                    part: part, action: .editSheet(edit),
                    contributions: [Contribution(opportunity: id, action: .editSheet(edit))])
            }, scope: .full, requiredConfirmations: [])
    }

    func write(
        _ plan: ExecutionPlan, hooks: Executor.Hooks = Executor.Hooks(), requireSaving: Bool = false
    ) async throws(ExecutionError) -> ExecutionReport {
        let result = await preflight(source, limits: ReadLimits(), log: SilentLog())
        return try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: true),
                source: source, requireSaving: requireSaving),
            source: result, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
    }

    /// What L2 found; an issue if the write went through or failed for another reason. Either way nothing may be
    /// left behind: an old target stays as it was, the temporary file goes, the source keeps its bytes.
    func refusal(_ plan: ExecutionPlan, hooks: Executor.Hooks = Executor.Hooks()) async throws -> [L2Difference] {
        let old = Data("old".utf8)
        try old.write(to: target)
        defer { try? FileManager.default.removeItem(at: target) }
        var found: [L2Difference] = []
        do throws(ExecutionError) {
            _ = try await write(plan, hooks: hooks)
            Issue.record("the copy was written")
        } catch {
            if case .semanticsChanged(let report) = error {
                #expect(!report.passed)
                found = report.differences
            } else {
                Issue.record("\(error)")
            }
        }
        #expect(try Data(contentsOf: target) == old)
        #expect(names == ["copy.xlsx", "source.xlsx"])
        #expect(try Data(contentsOf: source) == Data(bytes))
        return found
    }
}

/// Writes the archive at `url` again with its parts changed by `body`; L1 is told that all is well.
private func replacing(_ body: @escaping (inout [PackagePart]) throws -> Void) -> Executor.Hooks {
    let content = L1Report(failures: [], partsChecked: 0, duration: Fixed1(rounding: 0))
    return Executor.Hooks(
        written: { url in
            do {
                let file = try ReadOnlyFile(url: url)
                let index = try ZipArchiveReader.read(file, limits: ReadLimits())
                let package = ZipPackage(
                    file: file, index: index, limits: ReadLimits(), budget: DecompressionBudget(limit: .max))
                var parts = try index.entries.map { entry -> PackagePart in
                    var part = PackagePart(entry.entryName, "")
                    part.data = try read(try #require(entry.part), in: package)
                    return part
                }
                try body(&parts)
                try Data(zip(parts)).write(to: url)
            } catch {
                Issue.record("\(error)")
            }
        }, l1: { _ in content })
}

private func read(_ part: PartName, in package: ZipPackage) throws -> [UInt8] {
    let stream = try package.stream(part)
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while case let count = try chunk.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
        bytes += chunk[..<count]
    }
    return bytes
}

private func replacing(_ find: String, with put: String, in name: String) -> Executor.Hooks {
    replacing { parts in
        let index = try #require(parts.firstIndex { $0.name == name })
        var text = String(decoding: parts[index].data, as: UTF8.self)
        let range = try #require(text.range(of: find), "no \(find)")
        text.replaceSubrange(range, with: put)
        parts[index].data = Array(text.utf8)
    }
}

@Suite struct L2ValidatorTests {
    @Test func aCorrectCopyIsWrittenAndReported() async throws {
        let book = try Book()
        let edit = try Rule().edit()
        let report = try await book.write(Book.plan([(first, edit), (second, try noteless())]))
        #expect(report.l1.passed)
        #expect(report.l2 == L2Report(sheetsChecked: 2, differences: []))
        #expect(book.names == ["copy.xlsx", "source.xlsx"])
        // the archive made anew without a change passes too: what the tests below catch is the change alone
        let same = try await book.write(Book.plan([(first, edit)]), hooks: replacing { _ in })
        #expect(same.l2?.passed == true)
        let encoded = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(ExecutionReport.self, from: encoded) == report)
    }

    /// A module that does not look for parts nothing leads to: C1 and A5 of the first sheet go. The archive has a part
    /// with this markup, under a name and a type that say nothing.
    @Test(
        arguments: [
            (
                "<table xmlns=\"\(main)spreadsheetml/2006/main\" id=\"1\" displayName=\"T\" ref=\"A4:B5\"/>",
                L2Check.undeclaredChange
            ),
            ("<table xmlns=\"\(main)spreadsheetml/2006/main\" id=\"1\" displayName=\"T\" ref=\"A1:B4\"/>", nil),
            (
                "<comments xmlns=\"\(main)spreadsheetml/2006/main\"><commentList><comment ref=\"C1\"/></commentList></comments>",
                .undeclaredChange
            ),
            (
                "<x:pivotTableDefinition xmlns:x=\"\(main)spreadsheetml/2006/main\"><x:location ref=\"A5:B9\"/></x:pivotTableDefinition>",
                .undeclaredChange
            ),
            ("<worksheet xmlns=\"\(main)spreadsheetml/2006/main\"><sheetData/></worksheet>", .unreadable),
            ("<table xmlns=\"\(main)spreadsheetml/2006/main\" ref=\"nowhere\"/>", .unreadable),
            ("<table xmlns=\"other\" ref=\"A4:B5\"/>", nil),
        ] as [(String, L2Check?)])
    func partsNothingLeadsToKeepTheirCells(markup: String, check: L2Check?) async throws {
        let plan = Book.plan([(first, try Rule().edit())])
        let typed = parts().map { part -> PackagePart in
            guard part.name == "[Content_Types].xml" else { return part }
            let defaults = ["bin", "xml"].map {
                "<Default Extension=\"\($0)\" ContentType=\"application/octet-stream\"/>"
            }
            return PackagePart(
                part.name,
                String(decoding: part.data, as: UTF8.self).replacing(
                    "<Default ", with: defaults.joined() + "<Default ", maxReplacements: 1))
        }
        for more in [[PackagePart("xl/left.bin", markup)], [PackagePart("lost/a.xml", markup)]] {
            let book = try Book(typed + more)
            guard let check else {
                #expect(try await book.write(plan).l2?.passed == true)
                continue
            }
            #expect(try await book.refusal(plan).contains { $0.check == check })
        }
        // with the relationships of the first sheet gone, its own note protects A8 of the second one too
        let alone = try Book(parts().filter { !$0.name.contains("sheet1.xml.rels") })
        let found = try await alone.refusal(Book.plan([(second, try noteless())]))
        #expect(found.contains(L2Difference(part: second, check: .undeclaredChange, row: 8)), "\(found)")
    }

    /// The second sheet has no note, so A8 goes there.
    private func noteless() throws -> SheetEdit {
        var rule = Rule()
        rule.keep.removeLast()
        return try rule.edit()
    }

    struct Tampering: Sendable, CustomTestStringConvertible {
        let name: String
        let find: String
        let put: String
        let check: L2Check
        var row: Int?
        var testDescription: String { name }
    }

    static let tamperings: [Tampering] = [
        .init(name: "cell with a value lost", find: "<c r=\"A1\"><v>10</v></c>", put: "", check: .content, row: 1),
        .init(
            name: "cell with a formula lost", find: "<c r=\"A2\"><f>A1*2</f><v>20</v></c>", put: "", check: .content,
            row: 2),
        .init(
            name: "last value lost", find: "<c r=\"B3\" t=\"inlineStr\"><is><t>x</t></is></c>", put: "",
            check: .boundary),
        .init(name: "value", find: "<v>10</v>", put: "<v>11</v>", check: .content, row: 1),
        .init(name: "formula", find: "A1*2", put: "A1*3", check: .content, row: 2),
        .init(name: "cell with a fill lost", find: "<c r=\"D2\" s=\"2\"/>", put: "", check: .visibleStyle, row: 2),
        .init(name: "fill changed", find: "s=\"2\"", put: "s=\"1\"", check: .visibleStyle, row: 2),
        .init(name: "style of a value", find: "<c r=\"A1\">", put: "<c r=\"A1\" s=\"1\">", check: .content, row: 1),
        .init(
            name: "invisible cell inside the data lost", find: "<c r=\"B1\" s=\"1\"/>", put: "",
            check: .undeclaredChange, row: 1),
        .init(
            name: "invisible cell of a merge lost", find: "<c r=\"B6\" s=\"1\"/>", put: "",
            check: .undeclaredChange, row: 6),
        .init(
            name: "invisible cell under a note lost", find: "<c r=\"A8\" s=\"1\"/>", put: "",
            check: .undeclaredChange, row: 8),
        .init(name: "column width", find: "width=\"12\"", put: "width=\"13\"", check: .columnAttributes),
        .init(name: "row height", find: "ht=\"30\"", put: "ht=\"31\"", check: .rowAttributes, row: 1),
        .init(name: "height of an empty row", find: "ht=\"40\"", put: "ht=\"41\"", check: .rowAttributes, row: 9),
        .init(name: "merge", find: "ref=\"A6:B6\"", put: "ref=\"A6:C6\"", check: .otherElements),
        .init(name: "range of a rule", find: "sqref=\"A1:A4\"", put: "sqref=\"A1:A5\"", check: .formatRules),
        .init(name: "formula of a rule", find: "&gt;5", put: "&gt;6", check: .formatRules, row: 1),
        .init(name: "format of a rule", find: "dxfId=\"0\"", put: "dxfId=\"1\"", check: .formatRules, row: 1),
        .init(
            name: "used range", find: "<dimension ref=\"A1:D8\"/>", put: "<dimension ref=\"A1:D9\"/>",
            check: .dimension),
        .init(name: "broken markup", find: "</sheetData>", put: "</sheet>", check: .unreadable),
        .init(name: "cut short", find: "</worksheet>", put: "", check: .unreadable),
    ]

    @Test(arguments: tamperings)
    func aChangedCopyIsRefused(tampering: Tampering) async throws {
        let found = try await Book().refusal(
            Book.plan([(first, try Rule().edit())]),
            hooks: replacing(tampering.find, with: tampering.put, in: "xl/worksheets/sheet1.xml"))
        #expect(
            found.contains {
                $0.part == first && $0.check == tampering.check && (tampering.row == nil || $0.row == tampering.row)
            }, "\(found.map { "\($0.check) \($0.row ?? 0)" })")
    }

    /// The plan errs about the data and the copy follows it, numbers included. `SheetCutter` refuses such a plan
    /// before anything is written; here it is left out, as if it had the same mistake.
    @Test func aWrongBoundaryIsRefused() async throws {
        let right = try Rule().edit()
        func found(_ boundary: DataBoundary, _ counts: CellTrimCounts, _ change: (String) -> String) async throws
            -> [L2Difference]
        {
            let edit = SheetEdit(
                basis: SheetBasis(boundary: boundary, styleClasses: Rule().classes, keep: Rule().keep),
                cells: CellTrim(expected: counts))
            let plan = Book.plan([(first, edit)])
            let book = try Book()
            await #expect(throws: ExecutionError.plan(.spliceFailed(part: first, .countsDiffer))) {
                try await book.write(plan)
            }
            try Data(
                zip(
                    parts().map { $0.name == "xl/worksheets/sheet1.xml" ? PackagePart($0.name, change(sheetText)) : $0 }
                )
            )
            .write(to: book.target)
            let source = await preflight(book.source, limits: ReadLimits(), log: SilentLog())
            let report = try await L2Validator.validate(
                result: try ReadOnlyFile(url: book.target), source: source, plan: plan)
            return try #require(report).differences
        }
        let cut: (String) -> String = {
            $0.replacing("<c r=\"C1\" s=\"1\"/>", with: "")
        }
        let row = "<row r=\"5\"><c r=\"A5\" s=\"1\"/></row>"
        // what is right passes in the same way: C1 and row 5 go
        #expect(right.cells?.expected == CellTrimCounts(cells: 2, rows: 1))
        // too small: B1, inside the data, goes without a trace on the screen
        let small = try await found(DataBoundary(maxRow: 3, maxColumn: 1), CellTrimCounts(cells: 3, rows: 1)) {
            cut($0).replacing("<c r=\"B1\" s=\"1\"/>", with: "").replacing(row, with: "")
                .replacing("A1:D9", with: "A1:D8")
        }
        #expect(small == [L2Difference(part: first, check: .boundary)])
        // too large: less goes than could, but the plan is wrong about the data
        let large = try await found(DataBoundary(maxRow: 5, maxColumn: 2), CellTrimCounts(cells: 1, rows: 0)) {
            cut($0).replacing("A1:D9", with: "A1:D8")
        }
        #expect(large == [L2Difference(part: first, check: .boundary)])
    }

    @Test func aPlanThatForgetsAnAreaOrAStyleIsRefused() async throws {
        for index in [0, 1] {
            var rule = Rule()
            rule.keep.remove(at: index)  // the merge, then the note
            let found = try await Book().refusal(Book.plan([(first, try rule.edit())]))
            #expect(found.contains(L2Difference(part: first, check: .undeclaredChange, row: index == 0 ? 6 : 8)))
        }
        var rule = Rule()
        rule.classes = [0, 0, 0]  // "the fill looks like nothing"
        let found = try await Book().refusal(Book.plan([(first, try rule.edit())]))
        #expect(found.contains(L2Difference(part: first, check: .visibleStyle, row: 2)))
    }

    /// L1 compares the bytes of such a sheet and does not parse them: that the markup is sound only L2 shows.
    @Test func brokenMarkupIsLeftToL2() async throws {
        let seen = Mutex<L1Report?>(nil)
        var hooks = replacing("</sheetData>", with: "</sheet>", in: "xl/worksheets/sheet1.xml")
        let content = hooks.l1
        hooks.l1 = { report in
            seen.withLock { $0 = report }
            return content(report)
        }
        let found = try await Book().refusal(Book.plan([(first, try Rule().edit())]), hooks: hooks)
        #expect(found.map(\.check) == [.unreadable])
        let l1 = try #require(seen.withLock { $0 })
        #expect(l1.failures.contains { $0.check == .editedParts && $0.reason == .bytesDiffer })
        #expect(!l1.failures.contains { $0.reason == .malformedXML })
    }

    @Test func theSecondSheetIsCheckedToo() async throws {
        let found = try await Book().refusal(
            Book.plan([(first, try Rule().edit()), (second, try noteless())]),
            hooks: replacing("<v>20</v>", with: "<v>21</v>", in: "xl/worksheets/sheet2.xml"))
        #expect(Set(found.map(\.part)) == [second])
        #expect(found.contains(L2Difference(part: second, check: .content, row: 2)))
    }

    @Test func aCopyThatCannotBeReadIsRefused() async throws {
        let plan = Book.plan([(first, try Rule().edit()), (second, try noteless())])
        let both = [first, second].map { L2Difference(part: $0, check: .unreadable) }
        let missing = replacing { $0.removeAll { $0.name == "xl/worksheets/sheet1.xml" } }
        #expect(try await Book().refusal(plan, hooks: missing) == [both[0]])
        let styles = replacing("<cellXfs", with: "<cellXfz", in: "xl/styles.xml")
        #expect(
            try await Book().refusal(plan, hooks: styles)
                == [L2Difference(part: PartName(rawValue: "/xl/styles.xml"), check: .unreadable)])
        var garbage = replacing { _ in }
        garbage.written = { try? Data("not an archive".utf8).write(to: $0) }
        #expect(try await Book().refusal(plan, hooks: garbage) == both)
        // damaged data: the CRC is wrong
        let crc = replacing { parts in
            let index = try #require(parts.firstIndex { $0.name == "xl/worksheets/sheet1.xml" })
            parts[index].crc = 1
        }
        #expect(try await Book().refusal(plan, hooks: crc) == [both[0]])
    }

    /// Each of the operations that can change a look needs the styles, also on its own.
    @Test func anyChangeOfLooksReadsTheStyles() async throws {
        let whole = try Rule().edit()
        let alone = [
            SheetEdit(basis: whole.basis, cells: whole.cells), SheetEdit(basis: whole.basis, lines: whole.lines),
            SheetEdit(basis: whole.basis, formats: whole.formats),
        ]
        let hooks = replacing("<cellXfs", with: "<cellXfz", in: "xl/styles.xml")
        for (index, edit) in alone.enumerated() {
            #expect(
                try await Book().refusal(Book.plan([(first, edit)]), hooks: hooks)
                    == [L2Difference(part: PartName(rawValue: "/xl/styles.xml"), check: .unreadable)], "\(index)")
        }
    }

    /// The part that is to blame is named, not the sheets. Two relationships to one part leave no doubt.
    @Test func stylesWithTwoRelationshipsAreNamed() async throws {
        func book(_ target: String) throws -> Book {
            var parts = parts()
            let index = try #require(parts.firstIndex { $0.name == "xl/_rels/workbook.xml.rels" })
            let text = String(decoding: parts[index].data, as: UTF8.self)
            parts[index].data = Array(
                text.replacing(
                    "</Relationships>",
                    with: "<Relationship Id=\"r9\" Type=\"\(main)officeDocument/2006/relationships/styles\" "
                        + "Target=\"\(target)\"/></Relationships>"
                ).utf8)
            return try Book(parts)
        }
        let plan = Book.plan([(first, try Rule().edit())])
        #expect(
            try await book("worksheets/sheet1.xml").refusal(plan)
                == [L2Difference(part: PartName(rawValue: "/xl/_rels/workbook.xml.rels"), check: .unreadable)])
        let report = try await book("styles.xml").write(plan)
        #expect(report.l2?.passed == true)
    }

    /// Another look of the same style number: the styles of the copy are read from the copy.
    @Test func theStylesOfTheCopyCount() async throws {
        let found = try await Book().refusal(
            Book.plan([(first, try Rule().edit())]), hooks: replacing("FFFF0000", with: "FF00FF00", in: "xl/styles.xml")
        )
        #expect(found.contains(L2Difference(part: first, check: .visibleStyle, row: 2)))
    }

    /// The copy is tampered with; the real check refuses it and the report names who changed that sheet.
    @Test func aRefusalNamesTheOperation() async throws {
        let book = try Book()
        let plan = Book.plan([(first, try Rule().edit())])
        do throws(ExecutionError) {
            _ = try await book.write(plan, hooks: replacing("<v>", with: "<v>9", in: "xl/worksheets/sheet1.xml"))
            Issue.record("the copy was written")
        } catch {
            guard case .semanticsChanged(let report) = error else { throw error }
            #expect(!report.passed && report.suspects == [OpportunityID(rawValue: "RANGE-001")])
        }
        #expect(book.names == ["source.xlsx"])
    }

    /// A copy that is wrong and also not worth writing is reported as wrong.
    @Test func l2ComesBeforeTheQuestionOfTheSaving() async throws {
        let book = try Book()
        var hooks = Executor.Hooks()
        let failed = L2Report(sheetsChecked: 1, differences: [L2Difference(part: first, check: .counts)])
        hooks.l2 = { _ in failed }
        let edit = SheetEdit(formats: try Rule().edit().formats)
        await #expect(throws: ExecutionError.semanticsChanged(failed)) {
            try await book.write(Book.plan([(first, edit)]), hooks: hooks, requireSaving: true)
        }
        #expect(book.names == ["source.xlsx"])
    }

    @Test func cancellingDuringL2LeavesNothing() async throws {
        let edit = try Rule().edit()
        let outcome = try await Task { () throws -> (error: ExecutionError?, names: [String]) in
            let book = try Book()
            var hooks = Executor.Hooks()
            hooks.l1 = { report in
                withUnsafeCurrentTask { $0?.cancel() }
                return report
            }
            do throws(ExecutionError) {
                _ = try await book.write(Book.plan([(first, edit)]), hooks: hooks)
                return (nil, book.names)
            } catch {
                return (error, book.names)
            }
        }.value
        #expect(outcome.error == .cancelled)
        #expect(outcome.names == ["source.xlsx"])
    }
}
