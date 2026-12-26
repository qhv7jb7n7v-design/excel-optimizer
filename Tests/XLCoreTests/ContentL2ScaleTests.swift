import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

/// One cause many times in one part: more than can be paired without the list, and more than may be read again for
/// every fix.
@Suite struct ContentL2ScaleTests {
    private static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let package = "http://schemas.openxmlformats.org/package/2006"
    private static let sheet = "xl/worksheets/sheet1.xml"

    private func parts(_ sheets: Int, after: String = "", names: String = "", strings: String = "") -> [PackagePart] {
        let numbers = 1...sheets
        let office = Self.office
        func relationship(_ id: String, _ kind: String, _ target: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(office)/\(kind)\" Target=\"\(target)\"/>"
        }
        let head = "<Relationships xmlns=\"\(Self.package)/relationships\">"
        let type = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        return [
            PackagePart(
                Self.sheet, "<worksheet xmlns=\"\(Self.main)\"><sheetData/>\(after)</worksheet>"),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(Self.main)\" xmlns:r=\"\(office)\"><sheets>"
                    + numbers.map { "<sheet name=\"Sheet\($0)\" sheetId=\"\($0)\" r:id=\"rId\($0)\"/>" }.joined()
                    + "</sheets><definedNames>\(names)</definedNames></workbook>"),
            PackagePart("xl/sharedStrings.xml", "<sst xmlns=\"\(Self.main)\">\(strings)</sst>"),
            PackagePart(
                "_rels/.rels", head + relationship("a", "officeDocument", "xl/workbook.xml") + "</Relationships>"),
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                head + numbers.map { relationship("rId\($0)", "worksheet", "worksheets/sheet\($0).xml") }.joined()
                    + relationship("s", "sharedStrings", "sharedStrings.xml") + "</Relationships>"),
            PackagePart(
                "[Content_Types].xml",
                "<Types xmlns=\"\(Self.package)/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"\(type).worksheet+xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"\(type).sheet.main+xml\"/><Override PartName=\"/xl/sharedStrings.xml\" ContentType=\"\(type).sharedStrings+xml\"/></Types>"
            ),
        ]
            + numbers.dropFirst().map {
                PackagePart(
                    "xl/worksheets/sheet\($0).xml", "<worksheet xmlns=\"\(Self.main)\"><sheetData/></worksheet>")
            }
    }

    private func edit(_ part: String, _ path: [(String, Int)], _ operation: ContentOperation) -> ContentEdit {
        ContentEdit(
            part: PartName(zipEntryName: part), site: .node(path.map { NodeStep($0.0, $0.1) }), operation: operation)
    }

    private func check(
        _ fixes: [ContentFix], _ old: [PackagePart], _ new: [PackagePart]
    ) async throws -> Set<ContentL2Failure.Reason> {
        let books = try PairFiles.books(old, new)
        let list = try await withTrueLines(fixes, in: books)
        let start = ContinuousClock.now
        let report = try await ContentL2.check(list, in: books)
        if ProcessInfo.processInfo.environment["XLOPT_SHOW"] != nil {
            print(
                "SCALE \(fixes.count) fixes, \(report.differences) differences, \(ContinuousClock.now - start) \(report.failures.first.map { "\($0)" } ?? "")"
            )
        }
        return Set(report.failures.map(\.reason))
    }

    /// Every area comes twice, the second one anywhere behind the first.
    @Test func repeatedMerges() async throws {
        let count = 3_000
        func merge(_ number: Int) -> String { "<mergeCell ref=\"A\(number):B\(number)\"/>" }
        var items: [Int] = []
        for number in 1...count {
            items.append(number)
            // what is behind is not in order, and no two repeated ones stand together
            if number > 7 { items.append((number * 7) % (number - 1) + 1) }
        }
        var seen: Set<Int> = []
        let isGone = items.map { !seen.insert($0).inserted }
        let gone = items.indices.filter { isGone[$0] }
        #expect(gone.count > 2_900)
        func list(_ items: [Int], _ more: String = "") -> [PackagePart] {
            parts(1, after: "<mergeCells>\(items.map(merge).joined())\(more)</mergeCells>")
        }
        func fix(_ ordinal: Int, _ index: Int) -> ContentFix {
            ContentFix(
                id: FixID(.mergeOverlap, ordinal), place: .workbook, loss: .none,
                edits: [edit(Self.sheet, [("mergeCells", 1), ("mergeCell", index)], .remove)])
        }
        let kept = items.indices.filter { !isGone[$0] }.map { items[$0] }
        let fixes = gone.enumerated().map { fix($0 + 1, $1) }
        #expect(try await check(fixes, list(items), list(kept)) == [])
        // the same number of merges, but one of them is another
        #expect(try await check(fixes, list(items), list(Array(kept.dropLast()) + [count + 5])) != [])
        #expect(try await check(fixes, list(items), list(kept, merge(count + 5))) != [])
        // the list takes away one that stands alone in its place
        let first = try #require(kept.indices.last { isGone.indices.contains($0) })
        let other = Array(fixes.dropLast()) + [fix(fixes.count, first)]
        #expect(try await check(other, list(items), list(kept)) != [])
    }

    /// 40 × 30 are more than the limit without the list, 200 × 2 and 91 × 10 more than a table of likenesses.
    @Test(arguments: [(200, 2), (91, 10), (40, 30)])
    func namesWithoutSheet(_ names: Int, _ sheets: Int) async throws {
        func name(_ number: Int, _ sheet: Int?) -> String {
            let local = sheet.map { " localSheetId=\"\($0)\"" } ?? ""
            return
                "<definedName name=\"N\(number)\"\(local)>\(sheet.map { "Sheet\($0 + 1)!" } ?? "")$A$\(number)</definedName>"
        }
        let old = parts(sheets, names: (1...names).map { name($0, nil) }.joined())
        let new = parts(
            sheets, names: (1...names).flatMap { number in (0..<sheets).map { name(number, $0) } }.joined())
        let fixes = try (1...names).map { number in
            let list = ("definedNames", 1)
            return ContentFix(
                id: FixID(.nameWithoutSheet, number), place: .workbook, loss: .noticeable,
                edits: [edit("xl/workbook.xml", [list, ("definedName", number - 1)], .remove)]
                    + (try (0..<sheets).map { sheet in
                        let element = try #require(
                            SmallElement(
                                XMLName(.spreadsheetML, "definedName"),
                                [
                                    .init(XMLName(nil, "name"), "N\(number)"),
                                    .init(XMLName(nil, "localSheetId"), String(sheet)),
                                ], text: "Sheet\(sheet + 1)!$A$\(number)"))
                        return edit("xl/workbook.xml", [list], .insert(element, before: number - 1))
                    }))
        }
        #expect(try await check(fixes, old, new) == [])
        var wrong = new
        wrong[1].data = Array(
            String(decoding: new[1].data, as: UTF8.self).replacing("Sheet1!$A$7<", with: "Sheet1!$A$8<").utf8)
        #expect(try await check(fixes, old, wrong) != [])
    }

    /// `XLOPT_SCALE=32000` for a measurement.
    @Test func emptyRuns() async throws {
        let count = ProcessInfo.processInfo.environment["XLOPT_SCALE"].flatMap { Int($0) } ?? 4_000
        let empty = "<r><t></t></r>"
        func strings(_ run: String) -> String {
            (0..<count).map { "<si><r><t>text \($0)</t></r>\(run)</si>" }.joined()
        }
        let fixes = (0..<count).map { number in
            ContentFix(
                id: FixID(.emptyRun, number + 1), place: .workbook, loss: .none,
                edits: [edit("xl/sharedStrings.xml", [("si", number), ("r", 1)], .remove)])
        }
        #expect(try await check(fixes, parts(1, strings: strings(empty)), parts(1, strings: strings(""))) == [])
    }
}
