import Crypto
import Foundation
import Testing
import XLReport

@testable import XLCore
@testable import XLModules
@testable import XLPackage
@testable import xlopt

// `xlopt validate` on names and links (design 4.2, 7.3; techcard NAME-001, 11.1): the copies of NAME-001 and LINK-001
// have no differences and the right list, a mention or a wrong number is one, no address leaves the process.

private let fixtures = URL(filePath: #filePath)
    .deletingLastPathComponent()  // XLoptTests
    .deletingLastPathComponent()  // Tests
    .appending(path: "Fixtures")

private struct Silent: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Expected: Decodable {
    let groups: [String]?
    let removedNames: [String]
    let removedLinks: [Int]
    let warnings: [String]
}

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-names-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appending(path: name).path }
}

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": locale])
}

private func read(_ path: String) async -> PreflightResult {
    await preflight(URL(filePath: path), limits: ReadLimits(), log: Silent())
}

/// The copy the modules make, and what the plan took away; nil: nothing is offered.
private func optimize(_ source: String, to copy: String, groups: [String]? = nil) async throws -> RemovedList? {
    let gate = await read(source)
    let package = try #require(gate.package as? ZipPackage)
    let context = try #require(gate.context)
    let offered =
        try await NameOptimizer().propose(package, context: context).opportunities
        + LinkOptimizer().propose(package, context: context).opportunities
    let chosen = offered.map(\.id).filter { id in
        guard let groups else { return true }
        return NameGroup.allCases.allSatisfy {
            NameOptimizer.opportunityID(of: $0) != id || groups.contains("\($0)")
        }
    }
    guard !chosen.isEmpty else { return nil }
    let plan = try Planner(policy: gate.policy, opportunities: offered).plan(selection: Set(chosen))
    guard let removed = RemovedList(plan) else { return nil }
    _ = try await Executor.execute(
        ExecutionRequest(
            plan: plan, granted: Set(WriteConfirmation.allCases),
            destination: .sibling(URL(filePath: copy), overwrite: true), source: URL(filePath: source)),
        source: gate, progress: NoExecutionProgress())
    return removed
}

/// Every address of a link, whole and its last component.
private func addresses(of gate: PreflightResult) throws -> [String] {
    let graph = try #require(gate.context?.graph)
    let package = try #require(gate.package as? ZipPackage)
    return package.index.parts.filter { $0.asciiLowercased.contains("externallink") }
        .flatMap { graph.relationships(from: $0) }
        .compactMap { if case .external(let address) = $0.target { address } else { nil } }
        .flatMap { [$0, URL(string: $0)?.lastPathComponent ?? $0] }
}

private func decode(_ outcome: Outcome) throws -> ComparisonReport {
    try JSONDecoder().decode(ComparisonReport.self, from: outcome.output)
}

@Suite struct ValidateNamesTests {
    static let cases: [String] = ["LINK-001", "NAME-001"].flatMap { card in
        ((try? expected(card)) ?? [:]).filter { !$0.value.removedNames.isEmpty || !$0.value.removedLinks.isEmpty }
            .map { "\(card)/\($0.key)" }.sorted()
    }

    private static func expected(_ card: String) throws -> [String: Expected] {
        try JSONDecoder().decode(
            [String: Expected].self, from: Data(contentsOf: fixtures.appending(path: "\(card)/expected.json")))
    }

    @Test func thereAreFixtures() { #expect(Self.cases.count > 30) }

    @Test(arguments: cases)
    func aCopyHasNoDifferencesAndTheListIsRight(_ name: String) async throws {
        let entry = try #require(try Self.expected(String(name.prefix(8)))[String(name.dropFirst(9))])
        let folder = try Folder()
        let source = fixtures.appending(path: name).path
        let copy = folder.path("copy." + URL(filePath: name).pathExtension)
        let planned = try #require(try await optimize(source, to: copy, groups: entry.groups))

        let gate = await read(source)
        let answer = try #require(try await BookComparison.answer(source: gate, copy: await read(copy)))
        #expect(answer.removed == planned)

        let json = await run(["validate", source, copy, "--format", "json", "--removed-list", folder.path("list.txt")])
        let result = try decode(json).result
        // macros without a source: it is not known whether they mention a name
        let isUnknown = entry.warnings.contains("vbaUnreadable")
        #expect(json.exitCode == (isUnknown ? 2 : 0), "\(result)")
        #expect(result.outcome == (isUnknown ? .incomplete : .same))
        #expect(result.unreadable.map(\.reason) == (isUnknown ? [.macros] : []))
        #expect(result.partDifferences == [] && result.sheetDifferences == [] && result.nameDifferences == [])
        #expect(result.expectedAbsences == [] && result.partsSearched > 0)
        #expect(
            result.removedNames.map { ($0.sheet.map { "\($0)!" } ?? "") + $0.name.value }.sorted()
                == entry.removedNames.sorted())
        #expect(result.removedNameCounts.reduce(0) { $0 + $1.count } == entry.removedNames.count)
        #expect(result.removedLinks.map(\.number) == entry.removedLinks.sorted())
        #expect(result.removedLinkCount == entry.removedLinks.count)

        // the list of the comparison is the list of the plan
        let tabs = Dictionary(
            uniqueKeysWithValues: (gate.context?.sheets.entries ?? []).compactMap { entry in
                if let index = entry.index, case .value(let name) = entry.name { (index, name) } else { nil }
            })
        let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data("key".utf8)))
        let renderer = RemovedListRenderer(language: .en, redaction: redaction, sheets: tabs)
        #expect(try renderer.file(planned, from: gate) == renderer.file(answer.removed, from: gate))
        let list = try String(contentsOfFile: folder.path("list.txt"), encoding: .utf8)
        let lines = list.split(separator: "\n")
        #expect(lines.count == 1 + entry.removedNames.count + entry.removedLinks.count)
        #expect(lines.allSatisfy { $0.count(where: { $0 == "\t" }) == 9 })

        var outputs = [list, String(decoding: json.output, as: UTF8.self)]
        for locale in ["en_US.UTF-8", "ru_RU.UTF-8"] {
            let report = await run(
                ["validate", source, copy, "--removed-list", folder.path("list.txt")], locale: locale)
            let text = String(decoding: report.output, as: UTF8.self)
            #expect(!text.contains("md.") && !text.contains("removed."), "\(text)")
            outputs += [text, try String(contentsOfFile: folder.path("list.txt"), encoding: .utf8)]
        }
        for address in try addresses(of: gate) {
            for output in outputs { #expect(!output.contains(address), "\(address)") }
        }
    }

    @Test func theReportIsThatOfTheCard() async throws {
        let folder = try Folder()
        let source = fixtures.appending(path: "NAME-001/pos_ref_error.xlsx").path
        _ = try await optimize(source, to: folder.path("a.xlsx"))
        let names = await run(["validate", source, folder.path("a.xlsx")], locale: "ru_RU.UTF-8")
        let text = String(decoding: names.output, as: UTF8.self)
        for words in [
            "Удалено неиспользуемых имён: 2 (битых: 2)", "Другие книги, документы и макросы", "## Удалённые имена: 2",
            "- `Bad1` — битое",
        ] { #expect(text.contains(words), "\(words)\n\(text)") }

        let linked = fixtures.appending(path: "LINK-001/pos_after_names.xlsx").path
        _ = try await optimize(linked, to: folder.path("b.xlsx"))
        let links = String(
            decoding: await run(["validate", linked, folder.path("b.xlsx")], locale: "ru_RU.UTF-8").output,
            as: UTF8.self)
        #expect(links.contains("Удалено неиспользуемых внешних связей: 1"))
        #expect(
            links.contains(#/- \\\[1\\\] `/xl/externalLinks/externalLink1.xml`, [^,]+Б, адрес [0-9a-f]{16}\n/#),
            "\(links)")
    }

    // MARK: differences

    /// Undoes or spoils something in the copy with a Python expression over `p` (name → bytes) and `s`, the source.
    private func tampered(_ source: String, _ copy: String, _ statements: String, to path: String) throws {
        let script = """
            import sys, zipfile, re
            def parts(f):
                with zipfile.ZipFile(f) as z: return {n: z.read(n) for n in z.namelist()}
            s, p = parts(sys.argv[1]), parts(sys.argv[2])
            def swap(name, old, new):
                old, new = old.encode(), new.encode()
                assert old in p[name], (name, old)
                p[name] = p[name].replace(old, new, 1)
            exec(sys.argv[4])
            with zipfile.ZipFile(sys.argv[3], "w", zipfile.ZIP_DEFLATED) as z:
                for n, data in p.items(): z.writestr(n, data)
            """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", script, source, copy, path, statements]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private static let sheet = "xl/worksheets/sheet1.xml"

    @Test(arguments: [
        // the removed name is called again
        (
            "NAME-001/pos_unused.xlsx",
            "p['\(sheet)'] = re.sub(rb'<f>[^<]*</f>', b'<f>Unused</f>', p['\(sheet)'], count=1)"
        ),
        (
            "NAME-001/pos_unused.xlsx",
            "swap('xl/workbook.xml', '</definedNames>', '<definedName name=\"New\">1</definedName></definedNames>')"
        ),
        // a sheet with the numbers of the source, and a wrong number
        ("LINK-001/pos_renumber_forms.xlsx", "p['\(sheet)'] = s['\(sheet)']"),
        ("LINK-001/pos_renumber_forms.xlsx", "p['\(sheet)'] = p['\(sheet)'].replace(b'[1]', b'[2]', 1)"),
        // a link that is still used, or that left its relationship
        ("LINK-001/pos_after_names.xlsx", "p['xl/_rels/workbook.xml.rels'] = s['xl/_rels/workbook.xml.rels']"),
        (
            "LINK-001/pos_after_names.xlsx",
            "p['xl/externalLinks/externalLink1.xml'] = s['xl/externalLinks/externalLink1.xml']"
        ),
        // the workbook as it was, without the part
        ("LINK-001/pos_after_names.xlsx", "p['xl/workbook.xml'] = s['xl/workbook.xml']"),
    ])
    func aWrongCopyDiffers(_ fixture: String, _ statements: String) async throws {
        let folder = try Folder()
        let source = fixtures.appending(path: fixture).path
        _ = try #require(try await optimize(source, to: folder.path("copy.xlsx")))
        #expect(await run(["validate", source, folder.path("copy.xlsx")]).exitCode == 0)
        try tampered(source, folder.path("copy.xlsx"), statements, to: folder.path("bad.xlsx"))
        let outcome = await run(["validate", source, folder.path("bad.xlsx"), "--format", "json"])
        #expect(outcome.exitCode == 6, "\(String(decoding: outcome.output, as: UTF8.self))")
    }

    @Test func aMentionedNameIsNamed() async throws {
        let folder = try Folder()
        let source = fixtures.appending(path: "NAME-001/pos_unused.xlsx").path
        _ = try await optimize(source, to: folder.path("copy.xlsx"))
        try tampered(
            source, folder.path("copy.xlsx"),
            "p['\(Self.sheet)'] = re.sub(rb'<f>[^<]*</f>', b'<f>Unused+1</f>', p['\(Self.sheet)'], count=1)",
            to: folder.path("bad.xlsx"))
        let outcome = await run(["validate", source, folder.path("bad.xlsx")])
        let text = String(decoding: outcome.output, as: UTF8.self)
        #expect(outcome.exitCode == 6)
        #expect(text.contains("- `Unused` — removed, but still mentioned: "), "\(text)")
    }

    // MARK: the file

    @Test func theListNeverReplacesAnotherFile() async throws {
        let folder = try Folder()
        let source = folder.path("source.xlsx")
        try FileManager.default.copyItem(
            atPath: fixtures.appending(path: "NAME-001/pos_unused.xlsx").path, toPath: source)
        let copy = folder.path("copy.xlsx")
        _ = try await optimize(source, to: copy)
        let before = [source, copy].map { try? Data(contentsOf: URL(filePath: $0)) }
        for path in [source, copy, folder.path("report.md"), folder.url.path] {
            let outcome = await run(
                ["validate", source, copy, "--report", folder.path("report.md"), "--removed-list", path])
            #expect(outcome.exitCode == 73 && outcome.errors.count == 1, "\(outcome.errors)")
            #expect(outcome.errors.first?.contains("--removed-list") == true)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path("report.md")))
        #expect([source, copy].map { try? Data(contentsOf: URL(filePath: $0)) } == before)
        #expect(await run(["validate", source, copy, "--removed-list"]).exitCode == 64)

        // an existing list needs `--overwrite`, as with `optimize`
        let list = folder.path("list.txt")
        try Data("kept".utf8).write(to: URL(filePath: list))
        let refused = await run(["validate", source, copy, "--removed-list", list])
        #expect(refused.exitCode == 73 && refused.errors.first?.contains("--overwrite") == true, "\(refused.errors)")
        #expect(try Data(contentsOf: URL(filePath: list)) == Data("kept".utf8))
        let replaced = await run(["validate", source, copy, "--removed-list", list, "--overwrite"])
        #expect(replaced.exitCode == 0, "\(replaced.errors)")
        #expect(try Data(contentsOf: URL(filePath: list)) != Data("kept".utf8))
    }

    @Test func aValueIsNoColumnRowOrFormulaOfTheList() {
        let renderer = RemovedListRenderer(
            language: .en, redaction: .random(profile: .userJSON),
            sheets: [0: SensitiveText(value: "=S\tT", sensitivity: .userName)])
        func line(_ name: String, _ body: String) -> [String] {
            renderer.line(
                .name(
                    RemovedName(
                        index: 0, name: SensitiveText(value: name, sensitivity: .userName), sheet: 0, group: .hidden,
                        isHidden: true), RemovedBody(body))
            ).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        }
        let fields = line("A\tB\nC", "+cmd|'/c calc'!A0")
        #expect(fields.count == 10 && fields[2] == "A B C" && fields[3] == "'=S T")
        #expect(fields[4] == "hidden" && fields[5] == "yes")
        #expect(fields[9].hasPrefix("'+") || !"=+-@".contains(fields[9].prefix(1)))
        #expect(!fields[9].contains("calc") && !fields[9].contains("cmd"))
        #expect(line("A", "-1.5")[9] == "-1.5\n")
    }

    // MARK: the report of `optimize`

    @Test func namesAloneAreNotZeroSheets() throws {
        func text(_ report: L2Report, _ language: ReportLanguage) -> String {
            let whole = OptimizationReport(
                xloptVersion: "0", outcome: report.passed ? .written : .validationFailed,
                format: FormatInfo(verdict: .spreadsheet),
                policy: OptimizationPolicyEntry(
                    verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                    confirmationsGranted: []), selected: [], opportunities: [], sizes: nil,
                sourceSHA256: nil, l1: nil, codecs: nil, parts: [], findings: [], l2: OptimizationL2(report))
            return OptimizationRenderer(language: language).render(whole, redaction: .random(profile: .userJSON))
        }
        let names = text(L2Report(sheetsChecked: 0, partsChecked: 7, differences: []), .ru)
        #expect(names.contains("Проверено частей: 7.") && !names.contains("листов"))
        let both = text(L2Report(sheetsChecked: 2, partsChecked: 7, differences: []), .en)
        #expect(both.contains("Parts checked: 7.") && both.contains("Sheets checked: 2."))
        let failed = text(
            L2Report(
                sheetsChecked: 0, partsChecked: 7,
                differences: [L2Difference(part: PartName(rawValue: "/xl/workbook.xml"), check: .definedNames)]), .en)
        #expect(failed.contains("The names or links of the workbook") && !failed.contains("The sheets"))
    }
}
