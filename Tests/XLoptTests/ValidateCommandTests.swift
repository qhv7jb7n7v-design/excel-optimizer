import Foundation
import Testing
import XLReport

@testable import xlopt

// `xlopt validate` (design 3.2, section 5.6; T29): copies of `optimize` have no differences, every tampering is found,
// what cannot be read is neither, and nothing is written but the report.

private let fixtures = URL(filePath: #filePath)
    .deletingLastPathComponent()  // XLoptTests
    .deletingLastPathComponent()  // Tests
    .appending(path: "Fixtures")

private func fixture(_ path: String) -> String { fixtures.appending(path: path).path }

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": locale])
}

private struct Seen {
    let code: Int32
    let outcome: String
    /// "content 5", "visibleStyle" …
    let sheets: [String]
    /// "changed /xl/theme/theme1.xml" …
    let parts: [String]
    let expected: [String]
    let unreadable: [String]
    let sheetsCompared: Int
}

private func validate(_ source: String, _ copy: String) async throws -> Seen {
    let outcome = await run(["validate", source, copy, "--format", "json"])
    let object = try JSONSerialization.jsonObject(with: outcome.output)
    let result = try #require((object as? [String: Any])?["result"] as? [String: Any])
    func list(_ key: String, _ text: ([String: Any]) -> String) -> [String] {
        (result[key] as? [[String: Any]] ?? []).map(text)
    }
    func part(_ item: [String: Any]) -> String { item["part"] as? String ?? "?" }
    return Seen(
        code: outcome.exitCode, outcome: result["outcome"] as? String ?? "",
        sheets: list("sheetDifferences") { item in
            "\(item["check"] ?? "")" + ((item["row"] as? Int).map { " \($0)" } ?? "")
        },
        parts: list("partDifferences") { "\($0["kind"] ?? "") \(part($0))" },
        expected: list("expectedAbsences") { "\($0["kind"] ?? "")" },
        unreadable: list("unreadable") { "\($0["side"] ?? "?") \($0["reason"] ?? "") \(part($0))" },
        sheetsCompared: result["sheetsCompared"] as? Int ?? -1)
}

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-validate-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appending(path: name).path }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

    /// `source` with its parts changed by a Python expression over the dictionary `p` (name → bytes).
    func tampered(_ source: String, _ statements: String, as name: String = "copy.xlsx") throws -> String {
        let script = """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1]) as z: p = {n: z.read(n) for n in z.namelist()}
            def swap(name, old, new):
                old, new = old.encode(), new.encode()
                assert old in p[name], (name, old)
                p[name] = p[name].replace(old, new, 1)
            sheet = "xl/worksheets/sheet1.xml"
            exec(sys.argv[3])
            with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z:
                for n, data in p.items(): z.writestr(n, data)
            """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", script, source, path(name), statements]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return path(name)
    }
}

private let confirmations =
    "signedPackage,iterativeCalculation,printerSettingsReset,usedRangeChange,futureInputFormat,blankSheetFormats,"
    + "conditionalFormatMerge"

@Suite struct ValidateCommandTests {
    // MARK: copies of optimize

    /// Every operation and every confirmation, on every fixture that can be written.
    @Test(arguments: ["RANGE-001", "RANGE-002", "RANGE-003", "PKG-001", "PKG-003", "META-001"])
    func aCopyOfOptimizeHasNoDifferences(set: String) async throws {
        let folder = try Folder()
        var written = 0
        var absent: Set<String> = []
        for name in try FileManager.default.contentsOfDirectory(atPath: fixture(set)).sorted()
        where name.contains(".xl") && !name.hasSuffix(".xlsb") {
            let source = fixture("\(set)/\(name)")
            let copy = folder.path(name)
            let outcome = await run(["optimize", source, "--out", copy, "--confirm", confirmations])
            guard outcome.exitCode == 0, FileManager.default.fileExists(atPath: copy) else { continue }
            let seen = try await validate(source, copy)
            if name == "neg_styles_relationship_repeated.xlsx" {
                // two relationships with one Id: it is not known which styles the sheet has, and the report says so
                #expect(seen.code == 2 && seen.outcome == "incomplete", "\(seen)")
                #expect(seen.sheets + seen.parts == [], "\(seen)")
                continue
            }
            #expect(seen.code == 0 && seen.outcome == "same", "\(name): \(seen)")
            #expect(seen.sheets + seen.parts + seen.unreadable == [], "\(name)")
            absent.formUnion(seen.expected)
            written += 1
        }
        #expect(written >= 5, "\(written)")
        let kinds: [String: Set<String>] = [
            "PKG-003": ["calcChain"], "META-001": ["thumbnail", "printerSettings"],
        ]
        #expect(absent.isSuperset(of: kinds[set] ?? []), "\(absent)")
    }

    // MARK: tampering

    struct Tampering: Sendable, CustomTestStringConvertible {
        let name: String
        let fixture: String
        let change: String
        let found: String
        var testDescription: String { name }
    }

    private static let book = "RANGE-001/pos_visible_kept.xlsx"
    private static let columns = "RANGE-002/pos_column_style.xlsx"
    private static let rules = "RANGE-003/pos_fragments.xlsx"
    private static let printer = "META-001/pos_printer_settings.xlsx"

    static let tamperings: [Tampering] = [
        .init(name: "value", fixture: columns, change: "swap(sheet, '<v>15</v>', '<v>16</v>')", found: "content 5"),
        .init(
            name: "formula added", fixture: columns, change: "swap(sheet, '<v>15</v>', '<f>1+14</f><v>15</v>')",
            found: "content 5"),
        .init(
            name: "cell lost", fixture: columns, change: "swap(sheet, '<c r=\"A1\"><v>1</v></c>', '')",
            found: "content 1"),
        .init(
            name: "column width", fixture: columns, change: "swap(sheet, 'width=\"20\"', 'width=\"21\"')",
            found: "columnAttributes"),
        .init(
            name: "row height", fixture: columns, change: "swap(sheet, '<row r=\"2\"', '<row r=\"2\" ht=\"50\"')",
            found: "rowAttributes 2"),
        .init(
            name: "fill in the styles", fixture: book, change: "swap('xl/styles.xml', 'FFFFFF00', 'FF00FF00')",
            found: "changed /xl/styles.xml"),
        .init(name: "rule", fixture: rules, change: "swap(sheet, '&gt;5', '&gt;6')", found: "formatRules 1"),
        .init(
            name: "range of a rule", fixture: rules, change: "swap(sheet, 'sqref=\"A1:A3\"', 'sqref=\"A1:A2\"')",
            found: "formatRules 3"),
        .init(
            name: "defined name", fixture: columns,
            change: "swap('xl/workbook.xml', '</sheets>', '</sheets><definedNames/>')",
            found: "changed /xl/workbook.xml"),
        .init(
            name: "part lost", fixture: printer, change: "del p['xl/printerSettings/printerSettings1.bin']",
            found: "missing /xl/printerSettings/printerSettings1.bin"),
        .init(
            name: "part added", fixture: columns,
            change: "p['xl/more.xml'] = b'<a/>'", found: "added /xl/more.xml"),
        .init(
            name: "relationship retargeted", fixture: printer,
            change: "swap('xl/_rels/workbook.xml.rels', 'worksheets/sheet1.xml', 'worksheets/other.xml')",
            found: "relationships /xl/_rels/workbook.xml.rels"),
        .init(
            name: "content type", fixture: columns,
            change: "swap('[Content_Types].xml', 'styles+xml', 'styles2+xml')",
            found: "contentType /xl/styles.xml"),
        .init(
            name: "printer settings lost by the sheet alone", fixture: printer,
            change: "swap(sheet, ' r:id=\"rId1\"', '')", found: "otherElements"),
        .init(
            name: "printer settings gone, the sheet still asks for them", fixture: printer,
            change: "del p['xl/printerSettings/printerSettings1.bin']; import re; "
                + "p['xl/worksheets/_rels/sheet1.xml.rels'] = re.sub(rb'<Relationship [^>]*printerSettings[^>]*>', b'', "
                + "p['xl/worksheets/_rels/sheet1.xml.rels'])",
            found: "otherElements"),
        // the relationship calls it a calculation chain or a thumbnail; the part is data
        .init(
            name: "styles lost as a calculation chain", fixture: "PKG-003/neg_calcchain_is_styles.xlsx",
            change: "import re; del p['xl/styles.xml']; "
                + "p['xl/_rels/workbook.xml.rels'] = re.sub(rb'<Relationship [^>]*calcChain[^>]*>', b'', p['xl/_rels/workbook.xml.rels'])",
            found: "missing /xl/styles.xml"),
        .init(
            name: "strings lost as a thumbnail", fixture: "META-001/neg_thumbnail_is_strings.xlsx",
            change: "import re; del p['xl/sharedStrings.xml']; "
                + "p['_rels/.rels'] = re.sub(rb'<Relationship [^>]*thumbnail[^>]*>', b'', p['_rels/.rels'])",
            found: "missing /xl/sharedStrings.xml"),
    ]

    @Test(arguments: tamperings)
    func aChangeIsFound(tampering: Tampering) async throws {
        let folder = try Folder()
        let source = fixture(tampering.fixture)
        // the archive made anew without a change is the same workbook
        let same = try await validate(source, try folder.tampered(source, "pass", as: "same.xlsx"))
        #expect(same.code == 0 && same.outcome == "same", "\(same)")
        let seen = try await validate(source, try folder.tampered(source, tampering.change))
        #expect(seen.code == 6 && seen.outcome == "different")
        #expect((seen.sheets + seen.parts).contains(tampering.found), "\(seen)")
    }

    @Test func differentWorkbooksDiffer() async throws {
        let seen = try await validate(fixture(Self.columns), fixture("A-02/pos_minimal.xlsx"))
        #expect(seen.code == 6 && !seen.sheets.isEmpty, "\(seen)")
    }

    // MARK: what cannot be read

    @Test func aBrokenSheetIsNeitherTheSameNorDifferent() async throws {
        let folder = try Folder()
        let source = fixture(Self.columns)
        let broken = try folder.tampered(source, "swap(sheet, '</sheetData>', '</sheet>')")
        let seen = try await validate(source, broken)
        #expect(seen.code == 2 && seen.outcome == "incomplete", "\(seen)")
        #expect(seen.unreadable == ["? unclear /xl/worksheets/sheet1.xml"])
        #expect(seen.sheets + seen.parts == [])
        // a difference elsewhere is still a difference, and the sheet is still named
        let both = try folder.tampered(source, "swap(sheet, '</sheetData>', '</sheet>'); p['xl/more.xml'] = b'<a/>'")
        let mixed = try await validate(source, both)
        #expect(mixed.code == 6 && mixed.unreadable.count == 1 && mixed.parts == ["added /xl/more.xml"])
    }

    @Test func damagedDataAreNamedWithTheSide() async throws {
        let damaged = fixture("PKG-001/neg_crc_mismatch.xlsx")
        let folder = try Folder()
        let seen = try await validate(damaged, folder.copy(damaged))
        #expect(seen.code == 2 && seen.outcome == "incomplete", "\(seen)")
        #expect(seen.unreadable.contains { $0.hasPrefix("source damaged") }, "\(seen)")
        #expect(seen.unreadable.contains { $0.hasPrefix("copy damaged") }, "\(seen)")
    }

    @Test func aFileThatIsNoWorkbookIsRefused() async throws {
        let good = fixture(Self.columns)
        let folder = try Folder()
        try Data("text".utf8).write(to: URL(filePath: folder.path("text.xlsx")))
        for (arguments, word) in [
            ([good, folder.path("text.xlsx")], "the copy cannot be read"),
            ([folder.path("missing.xlsx"), good], "the original file cannot be read"),
            ([good, fixture("RANGE-001/neg_binary.xlsb")], "the copy is a binary workbook"),
        ] {
            let outcome = await run(["validate"] + arguments)
            #expect(outcome.exitCode == 2 && outcome.output.isEmpty)
            #expect(outcome.errors.count == 1 && outcome.errors[0].contains(word), "\(outcome.errors)")
        }
    }

    // MARK: the command

    @Test func oneFileTwiceIsAnError() async throws {
        let folder = try Folder()
        let good = folder.copy(fixture(Self.columns))
        let link = folder.path("link.xlsx")
        try FileManager.default.linkItem(atPath: good, toPath: link)
        for other in [good, link] {
            let outcome = await run(["validate", good, other])
            #expect(outcome.exitCode == 64 && outcome.errors.first?.contains("same file") == true)
        }
        // a copy with the same bytes is another file, and has no differences
        #expect(await run(["validate", good, fixture(Self.columns)]).exitCode == 0)
    }

    @Test(arguments: [
        ["validate"], ["validate", "a.xlsx"], ["validate", "a.xlsx", "b.xlsx", "c.xlsx"],
        ["validate", "a.xlsx", "b.xlsx", "--out", "c"], ["validate", "a.xlsx", "b.xlsx", "--format", "xml"],
    ])
    func wrongArguments(arguments: [String]) async {
        let outcome = await run(arguments)
        #expect(outcome.exitCode == 64 && outcome.output.isEmpty && outcome.errors.count == 2)
        #expect(outcome.errors.first?.contains("cli.") == false)
    }

    @Test func theReportGoesToAFileAndNeverOverAWorkbook() async throws {
        let folder = try Folder()
        let source = folder.copy(fixture(Self.columns), as: "source.xlsx")
        let copy = try folder.tampered(source, "swap(sheet, '<v>15</v>', '<v>16</v>')")
        let before = [source, copy].map { try? Data(contentsOf: URL(filePath: $0)) }
        for workbook in [source, copy] {
            let refused = await run(["validate", source, copy, "--report", workbook])
            #expect(refused.exitCode == 73 && refused.output.isEmpty)
        }
        let outcome = await run(["validate", source, copy, "--report", folder.path("report.md")])
        #expect(outcome.exitCode == 6 && outcome.output.isEmpty && outcome.errors.isEmpty)
        #expect(folder.names == ["copy.xlsx", "report.md", "source.xlsx"])
        #expect([source, copy].map { try? Data(contentsOf: URL(filePath: $0)) } == before)
    }

    @Test func theWordsAreInBothLanguagesAndHoldNoValue() async throws {
        let folder = try Folder()
        let source = try folder.tampered(
            fixture(Self.printer), "swap('xl/workbook.xml', 'name=\"', 'name=\"*A|')", as: "source.xlsx")
        let copy = try folder.tampered(
            source,
            "import re; p[sheet] = re.sub(rb'<v>[^<]*</v>', b'<v>918273</v>', p[sheet], count=1); p['xl/m`.xml'] = b'<a/>'"
        )
        for (locale, words) in [
            ("en_US.UTF-8", ["The workbooks differ", "values and formulas", "only in the copy", "sheet “\\*A\\|"]),
            ("ru_RU.UTF-8", ["Книги отличаются", "значения и формулы", "есть только в копии", "лист «\\*A\\|"]),
        ] {
            let outcome = await run(["validate", source, copy], locale: locale)
            let text = String(decoding: outcome.output, as: UTF8.self)
            for word in words { #expect(text.contains(word), "\(word)\n\(text)") }
            #expect(!text.contains("918273") && !text.contains("md.") && !text.contains("ui.") && !text.contains("m`"))
        }
        let json = await run(["validate", source, copy, "--format", "json"])
        let again = await run(["validate", source, copy, "--format", "json"])
        #expect(json == again)
        #expect(!String(decoding: json.output, as: UTF8.self).contains("918273"))
        let report = try JSONDecoder().decode(ComparisonReport.self, from: json.output)
        #expect(report.sheets.count == 1 && report.result.outcome == .different)
    }

    @Test func helpNamesTheCommand() async {
        #expect(String(decoding: await run(["--help"]).output, as: UTF8.self).contains("validate <source> <copy>"))
        let help = await run(["validate", "--help"], locale: "ru_RU.UTF-8")
        #expect(help.exitCode == 0)
        #expect(String(decoding: help.output, as: UTF8.self).contains("пересохранённая в Excel"))
    }

    @Test func cancellationGivesNoReport() async {
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await run(["validate", fixture(Self.columns), fixture(Self.rules)])
        }.value
        #expect(outcome.exitCode == 130 && outcome.output.isEmpty)
    }
}

extension Folder {
    fileprivate func copy(_ source: String, as name: String = "same.xlsx") -> String {
        try? FileManager.default.copyItem(atPath: source, toPath: path(name))
        return path(name)
    }
}
