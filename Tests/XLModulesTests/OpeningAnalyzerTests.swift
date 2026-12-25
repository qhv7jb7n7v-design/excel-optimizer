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
private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")

private func analyze<A: Analyzer>(
    _ url: URL, _ analyzer: A, limits: ReadLimits = ReadLimits()
) async throws -> AnalyzerOutput<A.Report> {
    let gate = await preflight(url, limits: limits, log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return try await analyzer.analyze(package, context: context)
}

private func opening(
    _ book: [PackagePart], limits: ReadLimits = ReadLimits()
) async throws -> AnalyzerOutput<OpeningReport> {
    try await withFile(zip(book), extension: "xlsx") { try await analyze($0, OpeningAnalyzer(), limits: limits) }
}

private func sheet(_ rows: String, before: String = "", after: String = "", space: String = main) -> String {
    "<worksheet xmlns=\"\(space)\">\(before)<sheetData>\(rows)</sheetData>\(after)</worksheet>"
}

/// The small workbook with shared strings.
private func book(sheet: String, strings: String) -> [PackagePart] {
    let types = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    let relationships = [("r1", "worksheet", "worksheets/sheet1.xml"), ("r2", "sharedStrings", "sharedStrings.xml")]
        .map { "<Relationship Id=\"\($0.0)\" Type=\"\(types)/\($0.1)\" Target=\"\($0.2)\"/>" }.joined()
    let part = "xl/_rels/workbook.xml.rels"
    return smallWorkbook(sheet: sheet).filter { $0.name != part } + [
        PackagePart(
            part,
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(relationships)"
                + "</Relationships>"),
        PackagePart("xl/sharedStrings.xml", strings),
    ]
}

/// "rule count places" of every entry.
private func lines(_ output: AnalyzerOutput<OpeningReport>) -> [String] {
    output.report.entries.map { "\($0.rule.rawValue) \($0.count) \($0.first.joined(separator: ","))" }
}

private struct Entry: Hashable {
    let code: String
    let count: Int
    let first: [String]
    let part: String
}

@Suite struct OpeningFixtureTests {
    /// Every book of the folder, both sides of every limit, against the independent reference.
    @Test func everyBookOfTheCard() async throws {
        let data = try Data(contentsOf: Fixtures.url("A-09/expected.json"))
        let cases = try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(cases.count == 59)
        var rules: Set<String> = []
        for (file, want) in cases {
            let url = Fixtures.url("A-09/\(file)").standardizedFileURL
            let expected = try (want["entries"] as? [[String: Any]] ?? []).map { entry in
                Entry(
                    code: try #require(entry["code"] as? String), count: try #require(entry["count"] as? Int),
                    first: try #require(entry["first"] as? [String]), part: try #require(entry["part"] as? String))
            }
            rules.formUnion(expected.map(\.code))
            let output = try await analyze(url, OpeningAnalyzer())
            #expect(!output.report.isPartial, "\(file)")
            #expect(output.findings.count == output.report.entries.count, "\(file)")
            #expect(output.findings.allSatisfy { $0.severity == .warning }, "\(file)")
            let found = output.report.entries.map {
                Entry(
                    code: "A-09.\($0.rule.rawValue)", count: $0.count, first: $0.first,
                    part: String($0.part.rawValue.dropFirst()))
            }
            #expect(Set(found) == Set(expected.filter { $0.code.hasPrefix("A-09.") }), "\(file)")
            #expect(found.count == Set(found).count, "\(file)")

            // causes 31–34 are findings of A-01 and A-02
            var older: [String: Int] = [:]
            for finding in try await analyze(url, WeightMapAnalyzer()).findings
                + analyze(url, StructureAnalyzer()).findings
            where [
                "finding.A-01.noContentType", "finding.A-01.brokenRelationship", "finding.A-02.sheetPartMissing",
                "finding.A-02.duplicateSheetName",
            ].contains(finding.message.key) {
                older[finding.code.rawValue, default: 0] += 1
            }
            let wanted = expected.filter { !$0.code.hasPrefix("A-09.") }
            #expect(older == Dictionary(uniqueKeysWithValues: wanted.map { ($0.code, $0.count) }), "\(file)")
        }
        #expect(rules.count == 31)
    }

    /// That Excel refuses a workbook without its properties or thumbnail was not shown (card A-09, 2.2).
    @Test func aLostThumbnailIsNoCause() async throws {
        for (file, key) in [
            ("META-001/neg_thumbnail_missing.xlsx", "finding.A-01.brokenRelationshipOfProperties"),
            ("A-01/pos_broken_relationship.xlsx", "finding.A-01.brokenRelationship"),
        ] {
            let keys = try await analyze(Fixtures.url(file), WeightMapAnalyzer()).findings.map(\.message.key)
            #expect(keys.filter { $0.contains("brokenRelationship") } == [key], "\(file)")
        }
    }

    /// Names go into the finding as sensitive texts, and into the report not at all.
    @Test func namesOfTheWorkbookAreSensitive() async throws {
        for file in ["pos_name_empty", "pos_sheet_name_32", "pos_font_name_32", "pos_format_quote"] {
            let output = try await analyze(Fixtures.url("A-09/\(file).xlsx"), OpeningAnalyzer())
            let arguments = try #require(output.findings.first).message.arguments
            #expect(arguments.count == 2, "\(file)")
            guard case .sensitive(let text) = arguments.last else {
                Issue.record("\(file): \(arguments)")
                continue
            }
            #expect(!text.value.isEmpty)
            let json = String(decoding: try JSONEncoder().encode(output.report), as: UTF8.self)
            #expect(!json.contains(text.value), "\(file)")
        }
    }
}

@Suite struct OpeningAnalyzerTests {
    private func strings(_ items: String) async throws -> [String] {
        lines(try await opening(book(sheet: sheet(""), strings: "<sst xmlns=\"\(main)\">\(items)</sst>")))
    }

    @Test func aTextMayHave32768Units() async throws {
        func text(_ count: Int) -> String { String(repeating: "x", count: count) }
        #expect(try await strings("<si><t>\(text(32_768))</t></si>").isEmpty)
        #expect(try await strings("<si><t>\(text(32_769))</t></si>") == ["longText 1 "])
        // the runs of one cell count together, the phonetic text does not
        let run = "<r><t>\(text(20_000))</t></r>"
        #expect(try await strings("<si>\(run)\(run)</si><si>\(run)</si>") == ["longText 1 "])
        #expect(try await strings("<si>\(run)<rPh sb=\"0\" eb=\"1\"><t>\(text(20_000))</t></rPh></si>").isEmpty)
        // units of UTF-16; `_x000D_` is one
        let emoji = String(repeating: "\u{1F600}", count: 16_384)
        #expect(try await strings("<si><t>\(emoji)</t></si>").isEmpty)
        #expect(try await strings("<si><t>\(emoji)x</t></si>") == ["longText 1 "])
        #expect(try await strings("<si><t>\(text(32_767))_x000D_</t></si>").isEmpty)
        #expect(try await strings("<si><t>\(text(32_768))_x000D_</t></si>") == ["longText 1 "])
        #expect(try await strings("<si><t>\(text(32_767))_x00D_</t></si>") == ["longText 1 "])
    }

    @Test func anEmptyRunMayBeTheLast() async throws {
        let (full, empty) = ("<r><t>a</t></r>", "<r><t></t></r>")
        #expect(try await strings("<si>\(full)\(empty)</si><si>\(empty)</si>").isEmpty)
        #expect(try await strings("<si>\(full)\(empty)\(full)</si>") == ["emptyRun 1 "])
        #expect(try await strings("<si>\(empty)<r><t/></r>\(full)</si>") == ["emptyRun 2 "])
    }

    /// The same in another encoding and in the Strict form.
    @Test func otherSpellingsOfASheet() async throws {
        let rows = "<row r=\"1\"><c r=\"B1\"><v>NaN</v></c><c r=\"A1\"><v>1</v></c></row>"
        let after = "<mergeCells><mergeCell ref=\"C1:D2\"/><mergeCell ref=\"D2:E3\"/></mergeCells>"
        let wanted = ["notNumber 1 B1", "mergeOverlap 1 D2:E3", "cellOrder 1 A1"]
        #expect(lines(try await opening(smallWorkbook(sheet: sheet(rows, after: after)))) == wanted)
        #expect(lines(try await opening(smallWorkbook(sheet: sheet(rows, after: after, space: strict)))) == wanted)

        let text = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + sheet(rows, after: after)
        let bytes = [0xFF, 0xFE] + Array(try #require(text.data(using: .utf16LittleEndian)))
        let name = "xl/worksheets/sheet1.xml"
        let output = try await opening(
            smallWorkbook().filter { $0.name != name } + [PackagePart(name, bytes: bytes)])
        #expect(lines(output) == wanted)
        #expect(!output.report.isPartial)
    }

    /// Text of other types is not judged as a number.
    @Test func onlyNumbersAreCheckedAsNumbers() async throws {
        let rows =
            "<row r=\"1\"><c r=\"A1\" t=\"str\"><v>NaN</v></c><c r=\"B1\" t=\"e\"><v>#N/A</v></c>"
            + "<c r=\"C1\" t=\"b\"><v>x</v></c><c r=\"D1\" t=\"d\"><v>2026-01-01</v></c><c r=\"E1\"><v/></c>"
            + "<c r=\"F1\"/><c r=\"G1\" t=\"n\"><v>1,5</v></c></row>"
        #expect(lines(try await opening(smallWorkbook(sheet: sheet(rows)))) == ["notNumber 1 G1"])
    }

    @Test func aDamagedPartIsACauseAndTheRestIsStillRead() async throws {
        var parts = book(sheet: sheet("<row r=\"1\">"), strings: "<sst xmlns=\"\(main)\"><si>")
        var output = try await opening(parts)
        #expect(lines(output) == ["damagedPart 1 ", "damagedPart 1 "])
        #expect(output.report.isPartial)
        #expect(
            output.findings.map(\.message.key) == ["finding.A-09.damagedPartStrings", "finding.A-09.damagedPartSheet"])
        #expect(output.findings.last?.subjects == [.sheet(.part(sheetPart))])

        // a DTD is refused by us, not by Excel: no cause, only an incomplete check
        parts = smallWorkbook(sheet: "<!DOCTYPE x []>" + sheet(""))
        output = try await opening(parts)
        #expect(output.findings.isEmpty && output.report.isPartial)
    }

    @Test func aLimitOfOursIsNoCause() async throws {
        let rows = "<row r=\"1\"><c r=\"A1\" t=\"str\"><f>\(String(repeating: "A1+", count: 4_000))1</f></c></row>"
        var limits = ReadLimits()
        limits.maxTextAccumulationBytes = 5_000
        let output = try await opening(smallWorkbook(sheet: sheet(rows)), limits: limits)
        #expect(output.findings.isEmpty && output.report.isPartial)
    }

    @Test func aBinaryWorkbookIsNotChecked() async throws {
        let output = try await analyze(Fixtures.url("A-02/pos_xlsb_structure.xlsb"), OpeningAnalyzer())
        #expect(output.report.entries.isEmpty && output.findings.isEmpty && output.report.isPartial)
    }
}
