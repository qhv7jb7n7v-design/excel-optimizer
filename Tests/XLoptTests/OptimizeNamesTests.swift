import Foundation
import Testing
import XLReport

@testable import XLCore
@testable import XLPackage
@testable import xlopt

// `xlopt optimize` with NAME-001 and LINK-001 (design 4.2, sections 3, 6 and 11; T17): what `--only` and `--confirm`
// select, the list of `--removed-list` against that of `validate`, the report, and no address anywhere.

private let fixtures = URL(filePath: #filePath)
    .deletingLastPathComponent()  // XLoptTests
    .deletingLastPathComponent()  // Tests
    .appending(path: "Fixtures")

private func fixture(_ path: String) -> String { fixtures.appending(path: path).path }

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-t17-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appending(path: name).path }
}

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String { String(decoding: outcome.output, as: UTF8.self) }

private func decode(_ outcome: Outcome) throws -> OptimizationReport {
    try JSONDecoder().decode(OptimizationReport.self, from: outcome.output)
}

private func selected(_ report: OptimizationReport) -> Set<String> {
    Set(report.selected.map(\.rawValue).filter { $0.hasPrefix("NAME-") || $0.hasPrefix("LINK-") })
}

private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

/// A hash is keyed by the run.
private func masked(_ list: String) -> String {
    list.replacing(#/\b[0-9a-f]{16}\b/#, with: "#")
}

private struct Silent: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Every address of a link, whole and its last component.
private func addresses(_ path: String) async throws -> [String] {
    let gate = await preflight(URL(filePath: path), limits: ReadLimits(), log: Silent())
    let graph = try #require(gate.context?.graph)
    let package = try #require(gate.package as? ZipPackage)
    return package.index.parts.filter { $0.asciiLowercased.contains("externallink") }
        .flatMap { graph.relationships(from: $0) }
        .compactMap { if case .external(let address) = $0.target { address } else { nil } }
        .flatMap { [$0, URL(string: $0)?.lastPathComponent ?? $0] }
}

private let all = "definedNameRemoval,plainNameRemoval,externalLinkRemoval,signedPackage,iterativeCalculation"

private struct Card: Decodable {
    let removedNames: [String]
    let removedLinks: [Int]
}

@Suite struct OptimizeNamesTests {
    static let cases: [String] = ["LINK-001", "NAME-001"].flatMap { card -> [String] in
        guard let data = try? Data(contentsOf: fixtures.appending(path: "\(card)/expected.json")),
            let entries = try? JSONDecoder().decode([String: Card].self, from: data)
        else { return [] }
        return entries.filter { !$0.value.removedNames.isEmpty || !$0.value.removedLinks.isEmpty }
            .map { "\(card)/\($0.key)" }.sorted()
    }

    @Test func thereAreFixtures() { #expect(Self.cases.count > 30) }

    @Test(arguments: cases)
    func theListIsThatOfValidate(_ name: String) async throws {
        let folder = try Folder()
        let source = fixture(name)
        let copy = folder.path("copy." + URL(filePath: name).pathExtension)
        let written = await run([
            "optimize", source, "--out", copy, "--confirm", all, "--removed-list", folder.path("a.txt"),
            "--format", "json",
        ])
        #expect(written.exitCode == 0, "\(written.errors)")
        let report = try decode(written)
        guard report.outcome == .written else { return }
        _ = await run(["validate", source, copy, "--removed-list", folder.path("b.txt")])
        let list = try text(folder.path("a.txt"))
        #expect(masked(list) == masked(try text(folder.path("b.txt"))))
        // without an address the two files are the same byte for byte
        if list == masked(list) { #expect(list == (try text(folder.path("b.txt")))) }
        let book = try #require(report.book)
        let lines = list.split(separator: "\n").count - 1
        #expect(lines == book.names.reduce(0) { $0 + $1.removed } + book.links)
    }

    // MARK: the choice

    /// Broken and ordinary names.
    private static let mixed = "NAME-001/pos_groups_all.xlsx"
    private static let broken = "NAME-001/pos_ref_error.xlsx"

    @Test func aWordIsAskedByName() async throws {
        let folder = try Folder()
        let outcome = await run([
            "optimize", fixture(Self.mixed), "--out", folder.path("c.xlsx"), "--only", "NAME-001",
        ])
        #expect(outcome.exitCode == 5)
        #expect(outcome.errors.contains { $0.contains("--confirm definedNameRemoval") }, "\(outcome.errors)")
        #expect(!outcome.errors.contains { $0.contains("plainNameRemoval") })
        #expect(!FileManager.default.fileExists(atPath: folder.path("c.xlsx")))
    }

    @Test func aGroupNamedByItselfAsksForItsWords() async throws {
        let folder = try Folder()
        let outcome = await run([
            "optimize", fixture(Self.mixed), "--out", folder.path("c.xlsx"), "--only", "NAME-001.ordinary",
            "--confirm", "definedNameRemoval",
        ])
        #expect(outcome.exitCode == 5)
        #expect(outcome.errors.contains { $0.contains("--confirm plainNameRemoval") }, "\(outcome.errors)")
    }

    @Test(arguments: [
        (["--only", "NAME-001", "--confirm", "definedNameRemoval"], ["NAME-001.broken"]),
        (["--confirm", "definedNameRemoval"], ["NAME-001.broken"]),
        (
            ["--only", "NAME-001", "--confirm", "definedNameRemoval,plainNameRemoval"],
            ["NAME-001.broken", "NAME-001.ordinary"]
        ),
        (["--confirm", "definedNameRemoval,plainNameRemoval", "--skip", "NAME-001.broken"], ["NAME-001.ordinary"]),
        (["--confirm", "definedNameRemoval,plainNameRemoval", "--skip", "NAME-001"], []),
        ([], []),
    ])
    func theGroupsOfTheModule(_ arguments: [String], _ expected: [String]) async throws {
        let outcome = await run(
            ["optimize", fixture(Self.mixed), "--dry-run", "--format", "json"] + arguments)
        // without the words a dry run still says what would be asked for
        #expect(selected(try decode(outcome)) == Set(expected))
    }

    // MARK: the report

    @Test func linksThatWaitForNames() async throws {
        let folder = try Folder()
        let source = fixture("LINK-001/pos_after_names.xlsx")
        let arguments = [
            "optimize", source, "--only", "LINK-001", "--confirm", "externalLinkRemoval",
            "--removed-list", folder.path("l.txt"), "--out", folder.path("c.xlsx"),
        ]
        let json = try decode(await run(arguments + ["--format", "json"]))
        #expect(json.outcome == .nothingToOptimize)
        #expect(json.book?.links == 0 && json.book?.waiting?.count == 1)
        #expect((json.book?.waiting?.bytes ?? 0) > 0)
        #expect(!FileManager.default.fileExists(atPath: folder.path("l.txt")))
        let words = output(await run(arguments, locale: "ru_RU.UTF-8"))
        #expect(words.contains("Внешние связи, которые можно будет удалить"), "\(words)")
        #expect(!words.contains("md."), "\(words)")
        let dry = try decode(
            await run([
                "optimize", source, "--only", "LINK-001", "--confirm", "externalLinkRemoval", "--dry-run",
                "--format", "json",
            ]))
        #expect(dry.book?.waiting == json.book?.waiting)
    }

    @Test(arguments: ["en_US.UTF-8", "ru_RU.UTF-8"])
    func theReportCountsAndHidesAddresses(_ locale: String) async throws {
        let folder = try Folder()
        let source = fixture("LINK-001/pos_after_names.xlsx")
        let outcome = await run(
            [
                "optimize", source, "--confirm", all, "--out", folder.path("c.xlsx"), "--removed-list",
                folder.path("l.txt"),
            ], locale: locale)
        #expect(outcome.exitCode == 0, "\(outcome.errors)")
        let report = output(outcome)
        let russian = [
            "## Имена и связи", "Удалено неиспользуемых внешних связей: 1", "Удаление неиспользуемых внешних связей",
        ]
        let english = ["## Names and links", "Unused external links removed: 1", "Removal of unused external links"]
        let words = locale.hasPrefix("ru") ? russian : english
        for word in words { #expect(report.contains(word), "\(word)\n\(report)") }
        #expect(!report.contains("md.") && !report.contains("removed."), "\(report)")
        let list = try text(folder.path("l.txt"))
        let secrets = try await addresses(source)
        #expect(!secrets.isEmpty)
        let json = output(await run(["optimize", source, "--confirm", all, "--dry-run", "--format", "json"]))
        for address in secrets {
            for output in [report, list, json] { #expect(!output.contains(address), "\(address)") }
        }
    }

    // MARK: the file of the list

    @Test func theListNeverReplacesAnotherFile() async throws {
        let folder = try Folder()
        let source = fixture(Self.broken)
        let base = ["optimize", source, "--confirm", "definedNameRemoval"]
        func code(_ arguments: [String]) async -> Int32 { await run(base + arguments).exitCode }

        #expect(await code(["--dry-run", "--removed-list", folder.path("l.txt")]) == 64)
        let out = ["--out", folder.path("c.xlsx")]
        #expect(await code(out + ["--removed-list", folder.path("c.xlsx")]) == 73)
        #expect(await code(out + ["--removed-list", source]) == 73)
        #expect(await code(out + ["--report", folder.path("r.md"), "--removed-list", folder.path("r.md")]) == 73)
        try Data("kept".utf8).write(to: URL(filePath: folder.path("l.txt")))
        #expect(await code(out + ["--removed-list", folder.path("l.txt")]) == 73)
        #expect(try text(folder.path("l.txt")) == "kept")
        #expect(!FileManager.default.fileExists(atPath: folder.path("c.xlsx")))
        #expect(await code(out + ["--removed-list", folder.path("l.txt"), "--overwrite"]) == 0)
        #expect(try text(folder.path("l.txt")).contains("Bad1"))
    }

    @Test func noListWithoutACopy() async throws {
        let folder = try Folder()
        let outcome = await run([
            "optimize", fixture(Self.mixed), "--only", "NAME-001", "--out", folder.path("c.xlsx"),
            "--removed-list", folder.path("l.txt"),
        ])
        #expect(outcome.exitCode == 5)
        #expect(!FileManager.default.fileExists(atPath: folder.path("l.txt")))
    }
}
