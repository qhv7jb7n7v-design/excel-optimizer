import Foundation
import Testing
import XLPackage
import XLReport

@testable import xlopt

// `xlopt optimize` with the three operations of 0.3 (design 3.2, section 7, T20): each alone and together, their
// confirmations, a workbook with macros, the dry run against the write, the report in JSON and in both languages,
// and the end of a run L2 refused.

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLoptTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/\(path)").path
}

private let ranges = ["RANGE-001", "RANGE-002", "RANGE-003"]
private let onlyRanges = ["--only", ranges.joined(separator: ",")]
private let allWords = "usedRangeChange,futureInputFormat,conditionalFormatMerge"

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: ["optimize"] + arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String {
    String(decoding: outcome.output, as: UTF8.self)
}

private func json(_ outcome: Outcome) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: outcome.output) as? [String: Any]) ?? [:]
}

private func entry(_ report: [String: Any], _ id: String) -> [String: Any] {
    (report["opportunities"] as? [[String: Any]])?.first { $0["id"] as? String == id } ?? [:]
}

/// "rows 3→1, columns 1→0"
private func counts(_ report: [String: Any], _ id: String) -> String {
    let list = entry(report, id)["counts"] as? [[String: Any]] ?? []
    return list.map { "\($0["what"] ?? "?") \($0["before"] ?? "?")→\($0["after"] ?? "?")" }.joined(separator: ", ")
}

private func number(_ report: [String: Any], _ object: String, _ key: String) -> Int? {
    (report[object] as? [String: Any])?[key] as? Int
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-ranges-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func size(_ url: URL) -> Int? {
    (try? Data(contentsOf: url))?.count
}

// MARK: - a workbook that all three operations work on

/// A ZIP of stored entries.
private func zip(_ parts: [(name: String, text: String)]) -> Data {
    func little(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
    func crc(_ bytes: [UInt8]) -> Int {
        var value = UInt32.max
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
        return Int(~value)
    }
    var out: [UInt8] = []
    var central: [UInt8] = []
    for part in parts {
        let name = Array(part.name.utf8)
        let data = Array(part.text.utf8)
        let fields =
            little(20, 2) + little(0, 2) + little(0, 2) + little(0, 4) + little(crc(data), 4) + little(data.count, 4)
            + little(data.count, 4) + little(name.count, 2) + little(0, 2)
        central += little(0x0201_4b50, 4) + little(20, 2) + fields + little(0, 10) + little(out.count, 4) + name
        out += little(0x0403_4b50, 4) + fields + name + data
    }
    let offset = out.count
    out += central
    out += little(0x0605_4b50, 4) + little(0, 4) + little(parts.count, 2) + little(parts.count, 2)
    out += little(central.count, 4) + little(offset, 4) + little(0, 2)
    return Data(out)
}

/// Three rows of data; below them empty formatted cells and a formatted row, to the right a formatted column, and
/// one rule of conditional formatting written twice.
private func threeInOne() -> Data {
    let main = "http://schemas.openxmlformats.org/"
    let spreadsheet = "xmlns=\"\(main)spreadsheetml/2006/main\""
    func relationships(_ targets: [(String, String)]) -> String {
        let list = targets.enumerated().map { index, target in
            "<Relationship Id=\"r\(index + 1)\" Type=\"\(main)officeDocument/2006/relationships/\(target.0)\" "
                + "Target=\"\(target.1)\"/>"
        }
        return "<Relationships xmlns=\"\(main)package/2006/relationships\">\(list.joined())</Relationships>"
    }
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    let data = (1...3).map { "<row r=\"\($0)\"><c r=\"A\($0)\"><v>\($0)</v></c></row>" }.joined()
    let empty = (4...40).map { "<row r=\"\($0)\"><c r=\"A\($0)\" s=\"1\"/><c r=\"B\($0)\" s=\"1\"/></row>" }
    let styled = (41...60).map { "<row r=\"\($0)\" s=\"1\" customFormat=\"1\"/>" }
    let rules = [("A1:A2", "A1", 1), ("A3", "A3", 2)].map { sqref, cell, priority in
        "<conditionalFormatting sqref=\"\(sqref)\"><cfRule type=\"expression\" dxfId=\"0\" "
            + "priority=\"\(priority)\"><formula>\(cell)&gt;1</formula></cfRule></conditionalFormatting>"
    }
    return zip([
        (
            "[Content_Types].xml",
            "<Types xmlns=\"\(main)package/2006/content-types\">"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Default Extension=\"rels\" "
                + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(type)sheet.main+xml\"/>"
                + "<Override PartName=\"/xl/styles.xml\" ContentType=\"\(type)styles+xml\"/>"
                + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"\(type)worksheet+xml\"/></Types>"
        ),
        ("_rels/.rels", relationships([("officeDocument", "xl/workbook.xml")])),
        (
            "xl/workbook.xml",
            "<workbook \(spreadsheet) xmlns:r=\"\(main)officeDocument/2006/relationships\">"
                + "<sheets><sheet name=\"Data\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>"
        ),
        (
            "xl/_rels/workbook.xml.rels",
            relationships([("worksheet", "worksheets/sheet1.xml"), ("styles", "styles.xml")])
        ),
        (
            "xl/styles.xml",
            "<styleSheet \(spreadsheet)><fills><fill/></fills><borders><border/></borders>"
                + "<cellXfs><xf/><xf numFmtId=\"14\"/></cellXfs><dxfs><dxf><font><b/></font></dxf></dxfs></styleSheet>"
        ),
        (
            "xl/worksheets/sheet1.xml",
            "<worksheet \(spreadsheet)><cols><col min=\"5\" max=\"8\" style=\"1\"/></cols><sheetData>\(data)"
                + "\(empty.joined())\(styled.joined())</sheetData>\(rules.joined())</worksheet>"
        ),
    ])
}

private func withBook(_ body: (URL, URL) async throws -> Void) async throws {
    try await withFolder { folder in
        let source = folder.appending(path: "source.xlsx")
        try threeInOne().write(to: source)
        try await body(source, folder)
    }
}

// MARK: -

@Suite struct OptimizeRangeTests {
    /// RANGE-001 is LOW in .xlsx and goes by itself; the two others wait for their words.
    @Test func confirmationsChooseTheMediumOperations() async throws {
        try await withBook { source, _ in
            let plain = json(await run([source.path, "--dry-run", "--format", "json"]))
            #expect(plain["selected"] as? [String] == ["RANGE-001"])
            #expect(entry(plain, "RANGE-002")["risk"] as? String == "medium")
            #expect(entry(plain, "RANGE-002")["selected"] as? Bool == false)
            let confirmed = json(
                await run([
                    source.path, "--dry-run", "--confirm", "futureInputFormat,conditionalFormatMerge", "--format",
                    "json",
                ]))
            #expect(confirmed["selected"] as? [String] == ranges)
        }
    }

    @Test(arguments: [
        ("RANGE-001", "", ""), ("RANGE-002", "futureInputFormat", "rows 20→0, columns 1→0"),
        ("RANGE-003", "conditionalFormatMerge", "rules 2→1"),
    ])
    func eachOperationAlone(operation: (id: String, word: String, counts: String)) async throws {
        try await withBook { source, folder in
            let out = folder.appending(path: "out.xlsx")
            var arguments = [source.path, "--only", operation.id, "--format", "json"]
            if !operation.word.isEmpty { arguments += ["--confirm", operation.word] }
            let dry = json(await run(arguments + ["--dry-run"]))
            let outcome = await run(arguments + ["--out", out.path])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty, "\(outcome.errors)")
            let written = json(outcome)
            #expect(written["outcome"] as? String == "written")
            #expect(written["selected"] as? [String] == [operation.id])
            #expect((written["l2"] as? [String: Any])?["passed"] as? Bool == true)
            #expect(number(written, "l2", "sheetsChecked") == 1)
            #expect(number(written, "sizes", "after") == size(out))
            #expect(number(dry, "sizes", "after") == size(out))
            #expect(entry(dry, operation.id)["estimate"] as? Int == entry(written, operation.id)["actual"] as? Int)
            #expect(counts(written, operation.id) == operation.counts)
            #expect(counts(dry, operation.id) == operation.counts)
            // Gross is a figure of the dry run only
            #expect(dry["figures"] != nil && written["figures"] == nil)
            // nothing of it is left for a second run
            let again = json(await run([out.path, "--dry-run", "--only", operation.id, "--format", "json"]))
            #expect(again["outcome"] as? String == "nothingToOptimize")
        }
    }

    @Test func allTogether() async throws {
        try await withBook { source, folder in
            let out = folder.appending(path: "out.xlsx")
            let arguments = [source.path, "--confirm", allWords, "--format", "json"] + onlyRanges
            let dry = json(await run(arguments + ["--dry-run"]))
            let written = json(await run(arguments + ["--out", out.path]))
            #expect(written["outcome"] as? String == "written")
            #expect(number(dry, "sizes", "after") == size(out))
            for id in ranges {
                #expect(entry(dry, id)["estimate"] as? Int == entry(written, id)["actual"] as? Int, "\(id)")
            }
            let selected = try #require(number(dry, "figures", "selected"))
            #expect(try #require(number(dry, "figures", "gross")) >= selected)
        }
    }

    /// Cells past the data in a workbook with macros are MEDIUM and wait for `usedRangeChange`.
    @Test func workbookWithMacros() async throws {
        let cells = fixture("RANGE-001/pos_macro_book.xlsm")
        let plain = json(await run([cells, "--dry-run", "--format", "json"]))
        #expect(entry(plain, "RANGE-001")["risk"] as? String == "medium")
        #expect(entry(plain, "RANGE-001")["selected"] as? Bool == false)
        let confirmed = json(await run([cells, "--dry-run", "--confirm", "usedRangeChange", "--format", "json"]))
        #expect(entry(confirmed, "RANGE-001")["selected"] as? Bool == true)
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsm")
            let refused = await run([cells, "--out", out.path, "--only", "RANGE-001", "--format", "json"])
            #expect(refused.exitCode == 5 && json(refused)["outcome"] as? String == "confirmationRequired")
            #expect(refused.errors.joined().contains("usedRangeChange"))
            #expect(size(out) == nil)
        }
    }

    @Test func aMissingConfirmationNamesItsWord() async throws {
        try await withBook { source, folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([source.path, "--out", out.path, "--only", "RANGE-002,RANGE-003"])
            #expect(outcome.exitCode == 5)
            let errors = outcome.errors.joined(separator: "\n")
            #expect(errors.contains("futureInputFormat") && errors.contains("conditionalFormatMerge"), "\(errors)")
            #expect(size(out) == nil)
        }
    }

    /// A tidy operation that takes no bytes off "applies": it is not "nothing to gain", and a copy that grew is
    /// shown with a plus.
    @Test(arguments: ["ru_RU.UTF-8", "en_US.UTF-8"])
    func aTidyOperationWithoutASavingApplies(locale: String) {
        let entry = OptimizationEntry(
            id: OpportunityID(rawValue: "RANGE-003"), risk: .medium, confirmations: [.conditionalFormatMerge],
            selected: true, heuristic: nil, estimate: nil, actual: -12, verdict: .applies,
            counts: [OptimizationCount(what: .rules, before: 8, after: 3)])
        let report = OptimizationReport(
            xloptVersion: "0.0.0-test", outcome: .written,
            format: FormatInfo(verdict: .spreadsheet, kind: .xlsx, conformance: .transitional, isSigned: false),
            policy: OptimizationPolicyEntry(
                verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                confirmationsGranted: []),
            selected: [entry.id], opportunities: [entry],
            sizes: OptimizationSizes(before: 1_000, after: 1_012, overhead: 0), sourceSHA256: nil, l1: nil,
            codecs: nil, parts: [], findings: [])
        let language = ReportLanguage(environment: ["LANG": locale])
        let text = OptimizationRenderer(language: language).render(report, redaction: .random(profile: .userJSON))
        #expect(!text.contains("md."), "\(text)")
        #expect(text.contains(language == .ru ? "Размер вырос: +12" : "The file grew: +12"), "\(text)")
        #expect(text.contains(language == .ru ? "размер растёт на +12" : "grows by +12"), "\(text)")
        #expect(text.contains(language == .ru ? "было 8, стало 3" : "8 before, 3 now"), "\(text)")
    }

    @Test(arguments: ["ru_RU.UTF-8", "en_US.UTF-8"])
    func theReportInWords(locale: String) async throws {
        try await withBook { source, folder in
            let out = folder.appending(path: "out.xlsx")
            let dry = output(
                await run([source.path, "--dry-run", "--confirm", allWords], locale: locale))
            let written = output(
                await run([source.path, "--out", out.path, "--confirm", allWords], locale: locale))
            let isRussian = locale.hasPrefix("ru")
            for text in [dry, written] {
                #expect(!text.contains("md.") && !text.contains("finding.") && !text.contains("ui."), "\(text)")
                #expect(text.contains(isRussian ? "за данными" : "past the data"))
            }
            #expect(dry.contains(isRussian ? "было 20, станет 0" : "20 now, 0 after"), "\(dry)")
            #expect(dry.contains(isRussian ? "по отдельности" : "each alone"))
            #expect(written.contains(isRussian ? "было 2, стало 1" : "2 before, 1 now"), "\(written)")
            #expect(written.contains(isRussian ? "Уровень 2 пройден" : "Level 2 passed"))
            #expect(!written.contains(isRussian ? "по отдельности" : "each alone"))
        }
    }

    /// Without a sheet changed by rule L2 did not run, and the report does not say it passed.
    @Test func noLevelTwoWithoutASheet() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([fixture("PKG-003/pos_calcchain.xlsx"), "--out", out.path])
            #expect(outcome.exitCode == 0)
            #expect(output(outcome).contains("Level 2 was not needed"), "\(output(outcome))")
            #expect(!output(outcome).contains("Level 2 passed"))
        }
    }

    /// The words and the code of a run L2 refused; L2 itself is tried in XLCoreTests.
    @Test(arguments: ["ru_RU.UTF-8", "en_US.UTF-8"])
    func levelTwoRefusesWithCodeSix(locale: String) async throws {
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let l2 = L2Report(
            sheetsChecked: 1,
            differences: [
                L2Difference(part: part, check: .content, row: 12), L2Difference(part: part, check: .counts),
            ])
        let language = ReportLanguage(environment: ["LANG": locale])
        let command = OptimizeCommand(
            options: OptimizeOptions(file: "a.xlsx"), messages: Messages(language), diagnostics: { _ in })
        let mapped = command.mapped(.semanticsChanged(l2))
        #expect(mapped.code == 6 && mapped.outcome == .validationFailed)
        #expect(mapped.l2 == l2)
        #expect(mapped.errors.joined().contains("sheet1.xml:12"))

        let report = OptimizationReport(
            xloptVersion: "0.0.0-test", outcome: .validationFailed,
            format: FormatInfo(verdict: .spreadsheet, kind: .xlsx, conformance: .transitional, isSigned: false),
            policy: OptimizationPolicyEntry(
                verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                confirmationsGranted: []),
            selected: [], opportunities: [], sizes: nil, sourceSHA256: nil, l1: nil, codecs: nil, parts: [],
            findings: [], l2: OptimizationL2(l2))
        let text = OptimizationRenderer(language: language).render(report, redaction: .random(profile: .userJSON))
        #expect(text.contains("sheet1.xml") && !text.contains("md.") && !text.contains("ui."), "\(text)")
        #expect(text.contains(language == .ru ? "Уровень 2 отклонил" : "Level 2 refused"))
    }

    @Test func theHelpNamesTheNewWords() async {
        for locale in ["ru_RU.UTF-8", "en_US.UTF-8"] {
            let help = output(await run(["--help"], locale: locale))
            let words = ranges + allWords.split(separator: ",").map(String.init)
            for word in words + ["L2"] { #expect(help.contains(word), "\(locale) \(word)") }
        }
    }
}
