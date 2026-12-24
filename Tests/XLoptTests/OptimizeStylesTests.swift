import Foundation
import Testing
import XLModules
import XLReport

@testable import XLCore
@testable import xlopt

// `xlopt optimize` with STYLE-003: done by default, asked for by name in a workbook with macros, and no name of a style
// in a report.

private let fixtures = URL(filePath: #filePath)
    .deletingLastPathComponent()  // XLoptTests
    .deletingLastPathComponent()  // Tests
    .appending(path: "Fixtures/STYLE-003")

private func fixture(_ name: String) -> String { fixtures.appending(path: name).path }

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-styles-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appending(path: name).path }
}

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String { String(decoding: outcome.output, as: UTF8.self) }

private func selected(_ outcome: Outcome) throws -> [String] {
    try JSONDecoder().decode(OptimizationReport.self, from: outcome.output).selected.map(\.rawValue)
        .filter { $0 == "STYLE-003" }
}

private let macroBook = "pos_macro_book.xlsm"

@Suite struct OptimizeStylesTests {
    @Test(arguments: ["en_US.UTF-8", "ru_RU.UTF-8"])
    func unusedStylesGoByDefault(_ locale: String) async throws {
        let folder = try Folder()
        let copy = folder.path("c.xlsx")
        let outcome = await run(["optimize", fixture("pos_basic.xlsx"), "--out", copy], locale: locale)
        #expect(outcome.exitCode == 0, "\(outcome.errors)")
        let words = locale.hasPrefix("ru") ? "Удаление неиспользуемых стилей ячеек" : "Removal of unused cell styles"
        let report = output(outcome)
        #expect(report.contains(words), "\(report)")
        #expect(!report.contains("md.") && !report.contains("Bar") && !report.contains("Baz"), "\(report)")
        // the copy has none left
        let again = await run(["optimize", copy, "--dry-run", "--format", "json"])
        #expect(try selected(again) == [])
    }

    /// `optimize` and `validate` say one number in the same words, and L2 speaks of the styles only.
    @Test(arguments: ["en_US.UTF-8", "ru_RU.UTF-8"])
    func theNumberIsThatOfValidate(_ locale: String) async throws {
        let folder = try Folder()
        let copy = folder.path("c.xlsx")
        let source = fixture("pos_basic.xlsx")
        let ru = locale.hasPrefix("ru")
        let removed = ru ? "Удалено неиспользуемых стилей ячеек: 2" : "Unused cell styles removed: 2"
        let dry = output(await run(["optimize", source, "--dry-run"], locale: locale))
        #expect(dry.contains(ru ? "Неиспользуемых стилей ячеек: 2 из 4" : "Unused cell styles: 2 of 4"), "\(dry)")
        #expect(!dry.contains(removed))
        let report = output(await run(["optimize", source, "--out", copy, "--only", "STYLE-003"], locale: locale))
        #expect(report.contains(removed), "\(report)")
        #expect(output(await run(["validate", source, copy], locale: locale)).contains(removed))
        #expect(report.contains(ru ? "Стили проверены: у каждого формата" : "Styles checked: every cell format"))
        for wrong in ["имена и связи", "names and links", "листов: 0", "Sheets checked"] {
            #expect(!report.contains(wrong), "\(wrong)\n\(report)")
        }
    }

    @Test func skipped() async throws {
        let outcome = await run([
            "optimize", fixture("pos_basic.xlsx"), "--dry-run", "--format", "json", "--skip", "STYLE-003",
        ])
        #expect(try selected(outcome) == [])
    }

    @Test func aBookWithMacrosAsksForTheWord() async throws {
        let folder = try Folder()
        let copy = folder.path("c.xlsm")
        let only = ["optimize", fixture(macroBook), "--only", "STYLE-003", "--out", copy]
        let refused = await run(only)
        #expect(refused.exitCode == 5)
        #expect(refused.errors.contains { $0.contains("--confirm macrosMayUseStyleNames") }, "\(refused.errors)")
        #expect(!FileManager.default.fileExists(atPath: copy))

        let byDefault = await run(["optimize", fixture(macroBook), "--dry-run", "--format", "json"])
        #expect(try selected(byDefault) == [])

        let written = await run(only + ["--confirm", "macrosMayUseStyleNames", "--format", "json"])
        #expect(written.exitCode == 0, "\(written.errors)")
        #expect(try selected(written) == ["STYLE-003"])
        #expect(!output(written).contains("Foo"))
    }

    @Test(arguments: [ReportLanguage.ru, .en])
    func everyFindingHasItsWords(_ language: ReportLanguage) {
        let localizer = Localizer(language: language)
        for code in [
            "noStyleSheet", "unexpectedMarkup", "invalidReference", "limitExceeded", "unsupportedEncoding",
            "unreadableTable", "binaryWorkbook", "unusedNamedStyles",
        ] {
            #expect(localizer.hasText(for: "finding.STYLE-003.\(code)"), "\(code)")
        }
        #expect(localizer.string("cli.usage.optimize").contains("macrosMayUseStyleNames"))
    }

    /// STYLE-002 is MEDIUM: done with its confirmation only, and `validate` says the number `optimize` said.
    @Test(arguments: ["en_US.UTF-8", "ru_RU.UTF-8"])
    func equalStylesAreMergedWithTheConfirmationOnly(_ locale: String) async throws {
        let folder = try Folder()
        let source = fixtures.deletingLastPathComponent().appending(path: "STYLE-002/pos_merge_basic.xlsx").path
        let ru = locale.hasPrefix("ru")
        let merged = ru ? "Объединено стилей ячеек с такими же: 1" : "Cell styles merged with identical ones: 1"

        let without = output(await run(["optimize", source, "--out", folder.path("a.xlsx")], locale: locale))
        #expect(!without.contains(merged), "\(without)")
        let planned =
            ru
            ? "Стилей ячеек, которые выглядят так же, как другие: 1 из 3"
            : "Cell styles that look like another one: 1 of 3"
        let dry = output(await run(["optimize", source, "--dry-run"], locale: locale))
        #expect(dry.contains(planned), "\(dry)")

        let copy = folder.path("b.xlsx")
        let outcome = await run(
            ["optimize", source, "--out", copy, "--only", "STYLE-002", "--confirm", "namedStyleMerge"], locale: locale)
        #expect(outcome.exitCode == 0, "\(outcome.errors)")
        let report = output(outcome)
        let name = ru ? "Объединение одинаковых стилей ячеек" : "Merging of identical cell styles"
        #expect(report.contains(name) && report.contains(merged), "\(report)")
        #expect(report.contains(ru ? "Стили проверены: у каждого формата" : "Styles checked: every cell format"))
        #expect(!report.contains("md.") && !report.contains("Alpha"), "\(report)")

        let checked = await run(["validate", source, copy], locale: locale)
        #expect(checked.exitCode == 0 && output(checked).contains(merged), "\(output(checked))")
    }

    /// The help and the message about a wrong name are complete: a new confirmation or operation cannot be left out.
    @Test(arguments: ["en_US", "ru_RU"])
    func everyConfirmationAndOperationIsNamed(locale: String) async {
        let help = output(await run(["optimize", "--help"], locale: locale))
        let wrong = await run(["optimize", "a.xlsx", "--out", "b.xlsx", "--confirm", "noSuchName"], locale: locale)
        let message = wrong.errors.joined(separator: "\n")
        #expect(wrong.exitCode == 64)
        #expect(message.contains("noSuchName"))
        for confirmation in WriteConfirmation.allCases {
            let name = confirmation.rawValue
            #expect(help.contains("\n  \(name)"), "\(name) is not in the help")
            #expect(message.contains(name), "\(name) is not in the message")
        }
        for module in ModuleCatalog.optimizers05.map(\.id.rawValue) {
            #expect(help.contains("\n  \(module)"), "\(module) is not in the help")
        }
    }
}
