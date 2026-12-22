import Foundation
import Testing
import XLReport

@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private func analyzed(_ url: URL) async throws -> (report: RangeReport, codes: [String], findings: [Finding]) {
    let result = try await analyze(url, with: RangeAnalyzer())
    let output = try #require(result.output)
    let findings = output.findings.inReportOrder
    return (output.report, findings.map(\.code.rawValue), findings)
}

private func analyzed(_ fixture: String) async throws -> (report: RangeReport, codes: [String], findings: [Finding]) {
    try await analyzed(Fixtures.url(fixture))
}

private func analyzed(sheet: String) async throws -> (report: RangeReport, codes: [String], findings: [Finding]) {
    let xml = "<worksheet xmlns=\"\(main)\">\(sheet)</worksheet>"
    return try await withFile(zip(smallWorkbook(sheet: xml)), extension: "xlsx") { try await analyzed($0) }
}

private func arguments(_ findings: [Finding], _ code: String) -> [TextArgument]? {
    findings.first { $0.code.rawValue == code }?.message.arguments
}

private let sheetName = TextArgument.sensitive(SensitiveText(value: "S", sensitivity: .userName))

@Suite struct RangeAnalyzerTests {
    @Test func theTailOfASheet() async throws {
        let found = try await analyzed(
            sheet: "<cols><col min=\"1\" max=\"1\" style=\"1\"/><col min=\"4\" max=\"9\" style=\"1\"/></cols>"
                + "<sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c><c r=\"B1\" s=\"1\"/><c r=\"C1\" s=\"1\"/></row>"
                + "<row r=\"2\"><c r=\"A2\" s=\"1\"/></row><row r=\"3\" s=\"1\" customFormat=\"1\"/></sheetData>")
        let sheet = try #require(found.report.sheets.first)
        #expect(sheet.cells == .checked && sheet.formatting == .checked)
        #expect(sheet.dataEnd == "A1")
        let tail = try #require(sheet.tail)
        #expect(tail.emptyCells == 3 && tail.formattedRows == 1 && tail.formattedColumns == 1)
        #expect(tail.emptyCellBytes > 0)
        #expect(found.codes == ["RANGE-001.tail", "RANGE-002.rowColumnStyles"])
        #expect(
            arguments(found.findings, "RANGE-001.tail")
                == [sheetName, .integer(3), .byteCount(tail.emptyCellBytes), .literal("A1")])
        #expect(arguments(found.findings, "RANGE-002.rowColumnStyles") == [sheetName, .integer(1), .integer(1)])
    }

    /// A blank form: its formats are all it has.
    @Test func aSheetWithoutDataHasNoFormatsAhead() async throws {
        let found = try await analyzed(
            sheet: "<cols><col min=\"2\" max=\"2\" style=\"1\"/></cols><sheetData>"
                + "<row r=\"3\" s=\"1\" customFormat=\"1\"><c r=\"A3\" s=\"1\"/></row></sheetData>")
        #expect(found.codes == ["RANGE-001.tailNoData"])
        #expect(found.report.sheets.first?.tail?.formattedRows == 0)
        #expect(found.report.sheets.first?.tail?.formattedColumns == 0)
    }

    @Test func repeatedRulesAndBrokenReferences() async throws {
        func block(_ sqref: String, _ type: String, _ priority: Int, _ formula: String) -> String {
            "<conditionalFormatting sqref=\"\(sqref)\"><cfRule type=\"\(type)\" priority=\"\(priority)\">"
                + formula + "</cfRule></conditionalFormatting>"
        }
        let found = try await analyzed(
            sheet: "<sheetData/>"
                + block("A1:A2", "expression", 1, "<formula>A1&gt;0</formula>")
                + block("B5", "expression", 2, "<formula>B5&gt;0</formula>")
                + block("C1", "duplicateValues", 3, "")
                + block("C2", "duplicateValues", 4, "")
                + block("C1", "duplicateValues", 5, "")
                + block("D1", "expression", 6, "<formula>#REF!&gt;0</formula>")
                + block("D2", "expression", 7, "<formula>\"#REF!\"=D2</formula>")
                + block("E1", "colorScale", 8, "")
                + block("E1", "colorScale", 9, ""))
        // B5 repeats A1:A2; the second C1 is an exact copy, C2 is not; scales are never counted
        #expect(found.report.sheets.first?.rules == RangeRules(total: 9, repeated: 2, brokenReferences: 1))
        #expect(found.codes == ["RANGE-003.brokenReferences", "RANGE-003.duplicateRules"])
        #expect(arguments(found.findings, "RANGE-003.duplicateRules") == [sheetName, .integer(9), .integer(2)])
    }

    /// Counted is what RANGE-003 merges: not two draws of a random number behind a name, nor a name nobody defined.
    @Test func repeatedRulesWithNames() async throws {
        let schemas = "http://schemas.openxmlformats.org/"
        let workbook =
            "<workbook xmlns=\"\(main)\" xmlns:r=\"\(schemas)officeDocument/2006/relationships\">"
            + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets><definedNames>"
            + "<definedName name=\"limit_a\">5</definedName><definedName name=\"draw_a\">RAND()</definedName>"
            + "</definedNames></workbook>"
        for (name, count) in [("limit_a", 1), ("draw_a", 0), ("nobody_a", 0)] {
            let blocks = (1...2).map {
                "<conditionalFormatting sqref=\"A\($0)\"><cfRule type=\"expression\" priority=\"\($0)\">"
                    + "<formula>A\($0)&gt;\(name)</formula></cfRule></conditionalFormatting>"
            }
            let parts = smallWorkbook(
                workbook: workbook, sheet: "<worksheet xmlns=\"\(main)\"><sheetData/>\(blocks.joined())</worksheet>")
            try await withFile(zip(parts), extension: "xlsx") { url in
                let found = try await analyzed(url)
                #expect(found.report.sheets.first?.rules?.repeated == count, "\(name)")
                #expect(found.codes == (count > 0 ? ["RANGE-003.duplicateRules"] : []), "\(name)")
                let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
                let sheets = try await RuleMergeOptimizer.sheets(#require(gate.package), #require(gate.context))
                #expect(sheets.first?.plan.merged.count == count, "\(name)")
            }
        }
    }

    /// On every fixture the figure of A-05 is what the plan takes away, also where the order keeps equal rules apart.
    @Test func repeatedRulesAreThoseThatGo() async throws {
        var kept = 0
        for file in try expectations("RANGE-003").keys {
            let url = Fixtures.url("RANGE-003/\(file)")
            let found = try await analyzed(url)
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let sheets = try await RuleMergeOptimizer.sheets(#require(gate.package), #require(gate.context))
            let planned = sheets.reduce(0) { $0 + $1.plan.merged.count }
            #expect(found.report.sheets.reduce(0) { $0 + ($1.rules?.repeated ?? 0) } == planned, "\(file)")
            kept += sheets.reduce(0) { $0 + $1.plan.kept.count }
        }
        #expect(kept > 0)
    }

    @Test func aCellFormulaNobodyCanFollowBlocksTheWorkbook() async throws {
        let found = try await analyzed("RANGE-001/neg_cell_indirect.xlsx")
        #expect(found.report.formatBlock == .unresolvedReference)
        #expect(found.codes.contains("RANGE-001.formatDependentFormulas"))
        #expect(try await analyzed("RANGE-001/neg_macro_sheet.xlsx").report.formatBlock == .xlm)
        #expect(try await analyzed("RANGE-001/pos_cell_function.xlsx").report.formatBlock == nil)
    }

    @Test func whatCannotBeReadIsNotChecked() async throws {
        let order = try await analyzed(sheet: "<sheetData><row r=\"2\"/><row r=\"1\"/></sheetData>")
        #expect(order.report.sheets.first?.cells == .unexpectedMarkup)
        #expect(order.report.sheets.first?.tail == nil)
        #expect(order.report.sheets.first?.formatting == .checked)
        #expect(order.codes == ["RANGE-001.unreadableSheet"])

        let broken = try await analyzed(sheet: "<sheetData><row r=\"1\">")
        #expect(broken.report.sheets.first?.cells == .unreadable)
        #expect(broken.report.sheets.first?.formatting == .unreadable)
        #expect(broken.codes == ["A-05.partUnreadable"])

        let binary = try await analyzed("RANGE-001/neg_binary.xlsb")
        #expect(binary.report.sheets.allSatisfy { $0.cells == .binaryPart && $0.formatting == .binaryPart })
        #expect(binary.codes == ["RANGE-001.binaryWorkbook"])
    }

    @Test func aWorkbookOverTheLimitsReportsNoSheet() async throws {
        let xml =
            "<worksheet xmlns=\"\(main)\"><sheetData/><mergeCells><mergeCell ref=\"A1:B1\"/>"
            + "<mergeCell ref=\"A2:B2\"/></mergeCells></worksheet>"
        try await withFile(zip(smallWorkbook(sheet: xml)), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let opened = try #require(gate.context)
            let package = try #require(gate.package)
            let narrow = AnalysisContext(
                format: opened.format, policy: opened.policy, index: opened.index, graph: opened.graph,
                ownership: opened.ownership, sheets: opened.sheets, limits: opened.limits, budget: opened.budget,
                log: opened.log, memo: AnalysisMemo(limit: MemoCost(areas: 1)))
            let output = try await RangeAnalyzer().analyze(package, context: narrow)
            #expect(output.findings.map(\.code.rawValue) == ["RANGE-001.limitExceeded"])
            #expect(output.report.sheets.map(\.cells) == [.limitExceeded])
        }
    }

    /// Every fixture of the three range operations is analysed, and every finding has words in both languages.
    @Test(arguments: ["RANGE-001", "RANGE-002", "RANGE-003"])
    func theFixturesAreAnalysed(set: String) async throws {
        for url in try Fixtures.files(set) {
            let found = try await analyzed(url)
            for language in ReportLanguage.allCases {
                let localizer = Localizer(language: language)
                for finding in found.findings {
                    let text = localizer.text(finding.message, redaction: Redaction.random(profile: .userJSON))
                    #expect(!text.hasPrefix("finding."), "\(url.lastPathComponent): \(text)")
                }
                let lines = RangeSection().lines(
                    for: found.report, localizer: localizer, redaction: Redaction.random(profile: .userJSON))
                #expect(!lines.isEmpty && !lines.contains { $0.contains("md.") }, "\(url.lastPathComponent)")
            }
        }
    }
}
