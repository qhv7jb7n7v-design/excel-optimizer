import Foundation
import Testing
import XLPackage
import XLReport

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let relationships = "http://schemas.openxmlformats.org/package/2006/relationships"

private func analyze(at url: URL) async throws -> AnalyzerOutput<StyleReport> {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return try await StyleAnalyzer().analyze(package, context: context)
}

private func book(_ styles: [UInt8], sheet: String = "") -> [UInt8] {
    let text = sheet.isEmpty ? "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>" : sheet
    var parts = smallWorkbook(sheet: text).filter { $0.name != "xl/_rels/workbook.xml.rels" }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relationships)\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
    parts.append(PackagePart("xl/styles.xml", bytes: styles))
    return zip(parts)
}

private func analyze(_ styles: String, sheet: String = "") async throws -> AnalyzerOutput<StyleReport> {
    let part = Array("<styleSheet xmlns=\"\(main)\">\(styles)</styleSheet>".utf8)
    return try await withFile(book(part, sheet: sheet), extension: "xlsx") { try await analyze(at: $0) }
}

/// Normal and `count` user styles nothing uses, each with its own sample.
private func unusedStyles(_ count: Int) -> String {
    let samples = String(repeating: "<xf/>", count: count + 1)
    let names = (0..<count).map { "<cellStyle name=\"S\($0)\" xfId=\"\($0 + 1)\"/>" }.joined()
    return "<cellStyleXfs>\(samples)</cellStyleXfs><cellXfs><xf xfId=\"0\"/></cellXfs>"
        + "<cellStyles><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>\(names)</cellStyles>"
}

private func codes(_ findings: [Finding]) -> [String: Severity] {
    Dictionary(findings.map { ($0.code.rawValue, $0.severity) }, uniquingKeysWith: { first, _ in first })
}

@Suite struct StyleAnalyzerFixtureTests {
    @Test func everyNumberOfTheCard() async throws {
        let data = try Data(contentsOf: Fixtures.url("A-04/expected.json"))
        let cases = try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(cases.count == 10)
        for (file, want) in cases {
            let encoder = JSONEncoder()
            encoder.userInfo[.redaction] = Redaction(profile: .interface, key: nil)
            let report = try await analyze(at: Fixtures.url("A-04/\(file)")).report
            let found = try #require(JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any])
            let lists = ["cellXfs": "cellFormats", "named": "namedStyles", "dxfs": "dxfs", "fonts": "fonts"]
            for (list, numbers) in try #require(want["expect"] as? [String: [String: Any]]) {
                let key = try #require(lists[list])
                let mine = try #require(found[key] as? [String: Any], "\(file) \(list)")
                for (name, value) in numbers {
                    if name == "references" {
                        let counts = report.dxfs?.references.map { ($0.kind, $0.count) } ?? []
                        #expect(Dictionary(uniqueKeysWithValues: counts) as NSDictionary == value as? NSDictionary)
                        continue
                    }
                    #expect((mine[name] as? NSObject) == (value as? NSObject), "\(file) \(list).\(name)")
                }
            }
        }
    }
}

@Suite struct StyleAnalyzerTests {
    @Test(arguments: [
        (9, Severity?.none), (10, .info), (99, .info), (999, .info), (1_000, .warning),
    ])
    func thresholdsOfUnusedStyles(count: Int, severity: Severity?) async throws {
        // a sheet of random numbers keeps the styles under one per cent of the file
        var seed: UInt64 = 1
        var rows = ""
        for row in 1...(count < 100 ? 1 : 4_000) {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            rows += "<row r=\"\(row)\"><c r=\"A\(row)\"><v>\(seed)</v></c></row>"
        }
        let sheet = "<worksheet xmlns=\"\(main)\"><sheetData>\(rows)</sheetData></worksheet>"
        let output = try await analyze(unusedStyles(count), sheet: sheet)
        #expect(output.report.namedStyles?.unused == count)
        let found = codes(output.findings)["A-04.unusedNamedStyles"]
        // the small ones are a large share of a tiny file: only the counts are fixed here
        if count < 100 || count >= 1_000 { #expect(found == severity) } else { #expect(found != nil) }
        #expect(!output.report.slowsSaving)  // under three thousand names
    }

    /// A-02 and A-04 both see hundreds of custom styles: Markdown says it once, JSON keeps both.
    @Test func manyCustomStylesAreSaidOnce() async throws {
        let part = Array("<styleSheet xmlns=\"\(main)\">\(unusedStyles(600))</styleSheet>".utf8)
        try await withFile(book(part), extension: "xlsx") { url in
            let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
            let result = try await runner.run(url)
            let report = AnalysisReport(
                snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
                xloptVersion: "0")
            let redaction = Redaction.random(profile: .userJSON)
            let json = String(decoding: try ReportExport.encode(report, redaction: redaction), as: UTF8.self)
            #expect(json.contains("A-02.manyCustomCellStyles"))
            let markdown = MarkdownRenderer(language: .en, sections: ReportSections.release01)
                .render(report, redaction: redaction)
            #expect(!markdown.contains("A-02.manyCustomCellStyles") && markdown.contains("A-04.unusedNamedStyles"))
            #expect(!markdown.contains("Many custom cell styles"))  // nor among the problems
            // the summary counts what is listed, among the problems or among the notes
            let listed = markdown.components(separatedBy: "\n").count { line in
                ["- `", "- Warning: `", "- Error: `"].contains { line.hasPrefix($0) }
            }
            let counted = report.summary.findings
            #expect(listed == counted.info + counted.warning + counted.error - 1)
            #expect(markdown.contains("notes: \(counted.info - 1)"), "\(markdown.prefix(600))")
        }
    }

    @Test func manyStylesAreAWarningMergeAndSample() async throws {
        let output = try await analyze(unusedStyles(1_200))
        let found = codes(output.findings)
        #expect(found["A-04.unusedNamedStyles"] == .warning)
        #expect(found["A-04.heavyStyles"] == .info)
        #expect(found["A-04.styleOverview"] == .info)
        #expect(found["STYLE-002.duplicateNamedStyles"] == nil)  // nothing is left to merge
        #expect(output.report.namedStyles?.sampleNames.map(\.value) == ["S0", "S1", "S2", "S3", "S4"])
        #expect(output.report.namedStyles?.duplicateExtra == 1_200)
    }

    @Test func usedEqualStylesAreToBeMerged() async throws {
        let count = 12
        let samples = String(repeating: "<xf/>", count: count + 1)
        let formats = (0...count).map { "<xf xfId=\"\($0)\"/>" }.joined()
        let names = (0..<count).map { "<cellStyle name=\"S\($0)\" xfId=\"\($0 + 1)\"/>" }.joined()
        let output = try await analyze(
            "<cellStyleXfs>\(samples)</cellStyleXfs><cellXfs>\(formats)</cellXfs><cellStyles>"
                + "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>\(names)</cellStyles>")
        #expect(output.report.namedStyles?.mergeable == count)
        #expect(codes(output.findings)["STYLE-002.duplicateNamedStyles"] == .info)
    }

    @Test func listsOfTheStyleSheet() async throws {
        let styles =
            "<numFmts><numFmt numFmtId=\"5\" formatCode=\"0\"/><numFmt numFmtId=\"164\" formatCode=\"0.0\"/>"
            + "<numFmt numFmtId=\"165\" formatCode=\"0.0\"/></numFmts>"
            + "<fonts><font/><font><b/></font><font><b/></font></fonts>"
            + "<fills><fill/><fill/><fill><patternFill/></fill></fills><borders><border/><border/></borders>"
            + "<cellStyleXfs><xf/><xf/></cellStyleXfs><cellXfs><xf numFmtId=\"164\" fontId=\"1\"/></cellXfs>"
            + "<tableStyles><tableStyle name=\"a\"/></tableStyles><dxfs><dxf/></dxfs>"
        let report = try await analyze(styles).report
        #expect(report.numberFormats == StyleListStats(total: 2, unused: 1, duplicates: 1))
        #expect(report.fonts == StyleListStats(total: 3, unused: 1, duplicates: 1))
        #expect(report.fills == StyleListStats(total: 3, unused: 1, duplicates: 1))
        #expect(report.borders == StyleListStats(total: 2, unused: 1, duplicates: 1))
        #expect(report.samples == StyleListStats(total: 2, unused: 1, duplicates: 1))
        #expect(report.tableStyles == 1)
        #expect(
            report.sections.first { $0.section == .fonts }?.bytes
                == "<fonts><font/><font><b/></font><font><b/></font></fonts>".utf8.count)
        #expect(report.sections.reduce(0) { $0 + $1.bytes } == Int(report.part?.uncompressedSize ?? 0))
    }

    /// A sheet that is not read to its end leaves the use of cell formats unknown.
    /// Items written alike are read once. The same bytes may still say something else.
    @Test func samplesWrittenAlike() async throws {
        let wrapped = "<xf><alignment wrapText=\"1\"/></xf>"
        let samples = [
            "<xf fontId=\"0\"/>", "<xf fontId=\"0\"/>", "<xf fontId=\"0\"></xf>", "<xf fontId=\"0\">text</xf>",
            "<xf fontId=\"0\"/>", wrapped, wrapped, "<xf xmlns:a=\"\(main)\"><a:alignment wrapText=\"1\"/></xf>",
            "<xf xmlns:a=\"urn:a\"><a:alignment wrapText=\"1\"/></xf>",
        ]
        let styles =
            "<cellStyleXfs>\(samples.joined())</cellStyleXfs>"
            + "<cellXfs><xf fontId=\"0\"/><xf xfId=\"1\"/><xf fontId=\"0\"/></cellXfs>"
            + "<cellStyles><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles>"
        let report = try await analyze(styles).report
        // four of the first writing and three of the second; the text and the foreign child are their own
        #expect(report.samples?.total == 9)
        #expect(report.samples?.duplicates == 5)
        #expect(report.samples?.unused == 7)
        #expect(report.cellFormats?.total == 3)
        #expect(report.cellFormats?.duplicates == 1)
    }

    @Test func unreadSheetLeavesUseUnknown() async throws {
        let report = try await analyze("<cellXfs><xf/></cellXfs>", sheet: "<worksheet xmlns=\"\(main)\"><x").report
        #expect(report.cellFormats == StyleListStats(total: 1, unused: nil, duplicates: 0))
    }

    @Test func utf16HasWeightOnly() async throws {
        let text = "<styleSheet xmlns=\"\(main)\"/>"
        var bytes: [UInt8] = [0xFF, 0xFE]
        for unit in text.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        let output = try await withFile(book(bytes), extension: "xlsx") { try await analyze(at: $0) }
        #expect(output.report.unavailable == .unsupportedEncoding)
        #expect(output.report.part != nil)
        #expect(output.report.namedStyles == nil)
        #expect(output.findings.isEmpty)
    }

    @Test func noLists() async throws {
        let output = try await analyze("")
        #expect(output.report.namedStyles?.unused == 0)
        #expect(output.findings.isEmpty)
    }
}
