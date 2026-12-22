import Foundation
import Testing
import XLModules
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
private let allWords = "usedRangeChange,futureInputFormat,blankSheetFormats,conditionalFormatMerge"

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

private struct Quiet: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

// MARK: - a workbook that all three operations work on

/// A ZIP of stored entries.
private func zip(_ parts: [(name: String, text: String)], deflating: String? = nil) -> Data {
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
        let text = Array(part.text.utf8)
        // our own codec, so that only an edit changes the size of the entry
        let isDeflated = part.name == deflating
        let data = isDeflated ? text.withUnsafeBytes { Deflater.compress($0) } : text
        let fields =
            little(20, 2) + little(0, 2) + little(isDeflated ? 8 : 0, 2) + little(0, 4) + little(crc(text), 4)
            + little(data.count, 4) + little(text.count, 4) + little(name.count, 2) + little(0, 2)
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
    zip(threeInOneParts())
}

private func threeInOneParts() -> [(name: String, text: String)] {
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
    return [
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
            "<worksheet \(spreadsheet)><cols><col min=\"5\" max=\"8\" width=\"9\" style=\"1\"/></cols><sheetData>\(data)"
                + "\(empty.joined())\(styled.joined())</sheetData>\(rules.joined())</worksheet>"
        ),
    ]
}

/// The sheet of `threeInOne`, and beside it a blank form of empty cells and of rows that have only a style.
private func dataAndForm() -> Data {
    let form =
        (1...30).map { "<row r=\"\($0)\"><c r=\"A\($0)\" s=\"1\"/><c r=\"C\($0)\" s=\"1\"/></row>" }
        + (31...40).map { "<row r=\"\($0)\" s=\"1\" customFormat=\"1\"/>" }
    var parts = threeInOneParts().map { part in
        var text = part.text
        for (old, new) in [
            (
                "</Types>",
                "<Override PartName=\"/xl/worksheets/sheet2.xml\" ContentType="
                    + "\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/></Types>"
            ),
            ("</sheets>", "<sheet name=\"Form\" sheetId=\"2\" r:id=\"r3\"/></sheets>"),
            (
                "Target=\"styles.xml\"/>",
                "Target=\"styles.xml\"/><Relationship Id=\"r3\" Type=\"http://schemas.openxmlformats.org/"
                    + "officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet2.xml\"/>"
            ),
        ] { text = text.replacingOccurrences(of: old, with: new) }
        return (name: part.name, text: text)
    }
    parts.append(
        (
            name: "xl/worksheets/sheet2.xml",
            text: "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
                + "\(form.joined())</sheetData></worksheet>"
        ))
    return zip(parts)
}

/// A row below the data that repeats the rows of the data, style and all: the compressor gets it for almost nothing
/// as it is, so without its style the sheet is longer.
private func growing() -> Data {
    let attributes = "ht=\"20\" s=\"0\" customFormat=\"1\" customHeight=\"1\""
    let rows = (1...9).map { "<row r=\"\($0)\" \(attributes)><c r=\"A\($0)\"><v>\($0)</v></c></row>" }
    let sheet = "xl/worksheets/sheet1.xml"
    let parts = threeInOneParts().map { part in
        guard part.name == sheet else { return part }
        return (
            name: sheet,
            text: "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
                + "\(rows.joined())<row r=\"11\" \(attributes)/></sheetData></worksheet>"
        )
    }
    return zip(parts, deflating: sheet)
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

    /// So does RANGE-002, also without RANGE-001: one word of the two is not enough.
    @Test func rowFormatsInAWorkbookWithMacros() async throws {
        let book = fixture("RANGE-002/pos_macro_book.xlsm")
        for (words, isSelected) in [
            ("futureInputFormat", false), ("usedRangeChange", false), ("futureInputFormat,usedRangeChange", true),
        ] {
            let dry = json(
                await run([book, "--dry-run", "--skip", "RANGE-001", "--confirm", words, "--format", "json"]))
            #expect(entry(dry, "RANGE-002")["selected"] as? Bool == isSelected, "\(words)")
        }
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsm")
            let arguments = [book, "--out", out.path, "--only", "RANGE-002", "--format", "json", "--confirm"]
            let refused = await run(arguments + ["futureInputFormat"])
            #expect(refused.exitCode == 5 && json(refused)["outcome"] as? String == "confirmationRequired")
            #expect(refused.errors.joined().contains("usedRangeChange"))
            #expect(size(out) == nil)
            let written = await run(arguments + ["futureInputFormat,usedRangeChange"])
            #expect(written.exitCode == 0 && json(written)["outcome"] as? String == "written", "\(written.errors)")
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

    /// A tidy operation that takes no bytes off "applies": it is not "nothing to gain", the copy is written, and a
    /// file that grew is shown with a plus. By a real dry run and a real write.
    @Test(arguments: ["ru_RU.UTF-8", "en_US.UTF-8"])
    func aTidyOperationWithoutASavingApplies(locale: String) async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "source.xlsx")
            try growing().write(to: source)
            let out = folder.appending(path: "out.xlsx")
            let arguments = [source.path, "--only", "RANGE-002", "--confirm", "futureInputFormat"]
            let dry = json(await run(arguments + ["--dry-run", "--format", "json"]))
            #expect(dry["outcome"] as? String == "dryRun")
            #expect(entry(dry, "RANGE-002")["verdict"] as? String == "applies")

            let outcome = await run(arguments + ["--out", out.path, "--format", "json"], locale: locale)
            let written = json(outcome)
            #expect(outcome.exitCode == 0 && written["outcome"] as? String == "written", "\(outcome.errors)")
            #expect(entry(written, "RANGE-002")["verdict"] as? String == "applies")
            #expect(number(written, "sizes", "after") == size(out))
            let grown = try #require(size(out)) - #require(size(source))
            #expect(grown > 0, "\(grown)")
            #expect(number(dry, "sizes", "after") == size(out))

            try FileManager.default.removeItem(at: out)
            let words = output(await run(arguments + ["--out", out.path], locale: locale))
            let isRussian = locale.hasPrefix("ru")
            #expect(words.contains(isRussian ? "Размер вырос: +" : "The file grew: +"), "\(words)")
            #expect(words.contains(isRussian ? "было 1, стало 0" : "1 before, 0 now"), "\(words)")
        }
    }

    /// A `CELL` formula nobody can follow: nothing of the formats is offered, and the report says why, with the
    /// sheet, in one line.
    @Test(arguments: ["ru_RU.UTF-8", "en_US.UTF-8"])
    func aBlockByFormulasIsSaidInTheReport(locale: String) async throws {
        let book = fixture("RANGE-001/neg_cell_indirect.xlsx")
        let report = json(await run([book, "--dry-run", "--format", "json"], locale: locale))
        #expect(entry(report, "RANGE-001").isEmpty && entry(report, "RANGE-002").isEmpty)
        let codes = (report["findings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        #expect(codes.filter { $0 == "RANGE-001.formatDependentFormulas" }.count == 1, "\(codes)")
        let text = output(await run([book, "--dry-run"], locale: locale))
        let isRussian = locale.hasPrefix("ru")
        let section = text.components(separatedBy: isRussian ? "## Не предлагается" : "## Not offered")
        #expect(section.count == 2, "\(text)")
        #expect(section.last?.contains(isRussian ? "на листе «Sheet1»" : "the sheet “Sheet1”") == true, "\(text)")
        // said once: not again among the other findings
        #expect(text.components(separatedBy: "formatDependentFormulas").count == 2)
    }

    @Test func aSheetWithoutDataSaysWhyItStays() async {
        for (locale, words) in [
            ("ru_RU.UTF-8", "«Sheet1» не содержит данных"), ("en_US.UTF-8", "“Sheet1” has no data"),
        ] {
            let text = output(
                await run([fixture("RANGE-001/pos_data_and_form.xlsx"), "--dry-run"], locale: locale))
            let section = text.components(separatedBy: locale.hasPrefix("ru") ? "## Не предлагается" : "## Not offered")
            #expect(section.count == 2 && section.last?.contains(words) == true, "\(text)")
        }
    }

    /// `RANGE-001.noData` waits for its own word. RANGE-001 neither takes it along nor stops for it.
    @Test func sheetsWithoutDataAreAnOperationOfTheirOwn() async throws {
        let both = fixture("RANGE-001/pos_data_and_form.xlsx")
        let cases: [(arguments: [String], plain: Bool, clearing: Bool)] = [
            ([], true, false), (["--confirm", "futureInputFormat"], true, false),
            (["--confirm", "blankSheetFormats"], true, true), (["--only", "RANGE-001"], true, false),
            (["--only", "RANGE-001", "--confirm", "blankSheetFormats"], true, true),
            (["--only", "RANGE-001.noData"], false, true),
            (["--skip", "RANGE-001", "--confirm", "blankSheetFormats"], false, false),
            (["--skip", "RANGE-001.noData", "--confirm", "blankSheetFormats"], true, false),
        ]
        for (arguments, plain, clearing) in cases {
            let dry = json(await run([both, "--dry-run", "--format", "json"] + arguments))
            #expect(entry(dry, "RANGE-001")["selected"] as? Bool == plain, "\(arguments)")
            #expect(entry(dry, "RANGE-001.noData")["selected"] as? Bool == clearing, "\(arguments)")
            // the sheet is named once: that it stays, or what goes from it
            let codes = (dry["findings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
            #expect(codes.filter { $0 == "RANGE-001.tailNoData" }.count == (clearing ? 0 : 1), "\(codes)")
            #expect(codes.filter { $0 == "RANGE-001.noDataCleared" }.count == (clearing ? 1 : 0), "\(codes)")
        }
        try await withFolder { folder in
            func write(_ name: String, _ arguments: [String]) async -> (code: Int32, isWritten: Bool, errors: String) {
                let out = folder.appending(path: name)
                let outcome = await run([both, "--out", out.path, "--format", "json"] + arguments)
                return (outcome.exitCode, size(out) != nil, outcome.errors.joined())
            }
            let plain = await write("plain.xlsx", ["--only", "RANGE-001"])
            #expect(plain.code == 0 && plain.isWritten, "\(plain)")
            let named = await write("named.xlsx", ["--only", "RANGE-001.noData"])
            #expect(named.code == 5 && !named.isWritten && named.errors.contains("blankSheetFormats"), "\(named)")
            let confirmed = await write("all.xlsx", ["--only", "RANGE-001", "--confirm", "blankSheetFormats"])
            #expect(confirmed.code == 0 && confirmed.isWritten, "\(confirmed)")
        }
        // a workbook of nothing but a form: nothing to do, and no code 5
        let form = await run([
            fixture("RANGE-001/pos_formatting_only.xlsx"), "--dry-run", "--only", "RANGE-001", "--format", "json",
        ])
        #expect(form.exitCode == 0 && json(form)["outcome"] as? String == "nothingToOptimize")
    }

    @Test func aFormInAWorkbookWithMacrosNeedsBothWords() async throws {
        let form = fixture("RANGE-001/pos_form_macros.xlsm")
        for (words, isSelected) in [
            ("blankSheetFormats", false), ("usedRangeChange", false), ("blankSheetFormats,usedRangeChange", true),
        ] {
            let dry = json(await run([form, "--dry-run", "--confirm", words, "--format", "json"]))
            #expect(entry(dry, "RANGE-001.noData")["selected"] as? Bool == isSelected, "\(words)")
        }
    }

    /// Gross, Selected and Expected of the operations of both kinds of sheets, together and alone: by the real write.
    @Test func theFiguresOfAllThreeRangeOperations() async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "source.xlsx")
            try dataAndForm().write(to: source)
            let ids = ["RANGE-001", "RANGE-001.noData", "RANGE-002"]
            var alone = 0
            for chosen in ids.map({ [$0] }) + [ids] {
                let arguments =
                    [
                        source.path, "--only", chosen.joined(separator: ","), "--confirm",
                        "blankSheetFormats,futureInputFormat", "--format", "json",
                    ] + (chosen == ["RANGE-001"] ? ["--skip", "RANGE-001.noData"] : [])
                let dry = json(await run(arguments + ["--dry-run"]))
                let out = folder.appending(path: "\(chosen.count)-\(chosen[0]).xlsx")
                let written = json(await run(arguments + ["--out", out.path]))
                #expect(written["outcome"] as? String == "written", "\(chosen)")
                #expect(number(dry, "sizes", "after") == size(out), "\(chosen)")
                let shares = ids.compactMap { entry(written, $0)["actual"] as? Int }
                let saved = try #require(size(source)) - #require(size(out))
                #expect(
                    shares.reduce(0, +) + (number(written, "sizes", "overhead") ?? 0) == saved, "\(chosen) \(shares)")
                #expect(shares.count == chosen.count, "\(chosen) \(shares)")
                if chosen.count == 1 {
                    alone += try #require(number(dry, "figures", "selected"))
                } else {
                    #expect(number(dry, "figures", "selected") == alone)
                    #expect(try #require(number(dry, "figures", "gross")) >= alone)
                }
            }
        }
    }

    @Test func aBinaryWorkbookSaysWhyNothingOfItsSheetsIsOffered() async {
        let text = output(await run([fixture("RANGE-001/neg_binary.xlsb"), "--dry-run"], locale: "ru_RU.UTF-8"))
        #expect(text.contains("## Не предлагается") && text.contains("RANGE-001.binaryWorkbook"), "\(text)")
    }

    @Test func aPartNobodyCanReadIsNamedInWords() {
        for language in ReportLanguage.allCases {
            let text = Localizer(language: language).text(
                LocalizedText(
                    key: "finding.A-05.partUnreadable",
                    arguments: [.part(PartName(rawValue: "/xl/styles.xml")), .literal("malformed")]),
                redaction: .random(profile: .userJSON))
            #expect(!text.contains("malformed") || language == .en, "\(text)")
        }
    }

    /// What the analysis counts is never less than what a plan takes away, on every workbook of the fixtures.
    @Test(arguments: ["RANGE-001", "RANGE-002", "RANGE-003"])
    func theAnalysisCountsAtLeastWhatThePlanTakes(set: String) async throws {
        let folder = URL(filePath: fixture(set))
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0 != "expected.json" && !$0.hasPrefix(".") }.sorted()
        var counted = 0
        for file in files {
            let gate = await preflight(folder.appending(path: file), limits: ReadLimits(), log: Quiet())
            guard let package = gate.package, let context = gate.context else { continue }
            var offered: [OptimizationOpportunity] = []
            for optimizer in ModuleCatalog.optimizers03 {
                offered += try await optimizer.propose(package, context: context).opportunities
            }
            let sheets = try await RangeAnalyzer().analyze(package, context: context).report.sheets
            let counts = OptimizationCounts.counts(of: offered, sheets: sheets)
            for opportunity in offered {
                let removed = OptimizationCounts.removed(by: opportunity)
                // a count that is missing means the analysis saw fewer than the plan takes
                #expect(counts[opportunity.id]?.map(\.what) ?? [] == removed.map(\.what), "\(file) \(opportunity.id)")
                counted += removed.count
            }
        }
        #expect(set == "RANGE-001" || counted > 0, "\(set)")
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
            #expect(written.contains(isRussian ? "Проверено листов: " : "Sheets checked: "))
            #expect(!written.contains(isRussian ? "по отдельности" : "each alone"))
        }
    }

    /// Without a sheet changed by rule L2 did not run, and the report does not say it passed.
    @Test func noLevelTwoWithoutASheet() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([fixture("PKG-003/pos_calcchain.xlsx"), "--out", out.path])
            #expect(outcome.exitCode == 0)
            #expect(output(outcome).contains("No comparison of the sheets was needed"), "\(output(outcome))")
            #expect(!output(outcome).contains("Sheets checked"))
        }
    }

    /// A-05 only counts and explains: when it fails the report has no "was N" and the write goes on; a cancellation
    /// stays one.
    @Test func aFailedCountDoesNotStopTheWrite() async throws {
        struct Broken: Error {}
        try await withBook { source, folder in
            var options = OptimizeOptions(file: source.path)
            options.out = folder.appending(path: "out.xlsx").path
            options.confirm = [.futureInputFormat]
            options.format = .json
            var command = OptimizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
            command.analyzeRanges = { _, _ in throw Broken() }
            let outcome = await command.run()
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty, "\(outcome.errors)")
            let written = json(outcome)
            #expect(written["outcome"] as? String == "written")
            #expect(written["selected"] as? [String] == ["RANGE-001", "RANGE-002"])
            #expect(entry(written, "RANGE-002")["counts"] == nil)
            #expect(size(folder.appending(path: "out.xlsx")) != nil)

            command.analyzeRanges = { _, _ in throw CancellationError() }
            try FileManager.default.removeItem(at: folder.appending(path: "out.xlsx"))
            let cancelled = await command.run()
            #expect(cancelled.exitCode == 130)
            #expect(size(folder.appending(path: "out.xlsx")) == nil)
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
        #expect(text.contains(language == .ru ? "Отличий: " : "Differences: "))
    }

    @Test func theHelpNamesTheNewWords() async {
        for locale in ["ru_RU.UTF-8", "en_US.UTF-8"] {
            let help = output(await run(["--help"], locale: locale))
            let words = ranges + allWords.split(separator: ",").map(String.init)
            for word in words { #expect(help.contains(word), "\(locale) \(word)") }
            #expect(!help.contains("L2"), "a word of the inner documents")
        }
    }
}
