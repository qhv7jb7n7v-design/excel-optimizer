import Foundation
import Testing
import XLCore
import XLModules
import XLPackage
import XLReport

@testable import xlopt

// `xlopt adapt`: `xlopt repair` with the module and the words for workbooks of Google Sheets (card GSHEET-002). What the
// two share is tested in `RepairCommandTests`.

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/\(path)").path
}

private func google(_ name: String) -> String { fixture("GSHEET-002/\(name).xlsx") }

private func run(_ arguments: [String]) async -> Outcome {
    await CommandLineInterface.run(arguments: ["adapt"] + arguments, environment: ["LANG": "en_US.UTF-8"])
}

private func text(_ outcome: Outcome) -> String { String(decoding: outcome.output, as: UTF8.self) }

private func json(_ outcome: Outcome) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: outcome.output) as? [String: Any]) ?? [:]
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-adapt-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func names(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["<unreadable>"]).sorted()
}

@Suite struct AdaptCommandTests {
    @Test(arguments: ["en", "ru"]) func withoutConsentItOnlyShows(language: String) async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "Book.xlsx")
            try FileManager.default.copyItem(atPath: google("pos_frozen_errors"), toPath: source.path)
            let outcome = await run([source.path, "--lang", language])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty && names(in: folder) == ["Book.xlsx"])
            let shown = text(outcome)
            #expect(shown.contains("[error-value] "))
            #expect(shown.split(separator: "\n").last?.contains("--accept ") == true)
            // no key without its words
            #expect(!shown.contains("ui.") && !shown.contains("cli."))
        }
    }

    /// Every book the module can correct goes the whole way, and the diagnosis has nothing to say of the copy.
    @Test func everyBookOfTheFixtures() async throws {
        let books = try FileManager.default.contentsOfDirectory(atPath: fixture("GSHEET-002"))
            .filter { $0.hasSuffix(".xlsx") && !$0.hasSuffix(".after.xlsx") }.sorted()
        #expect(books.count == 25)
        let kinds = "record,google-difference,formula-rewritten,formula-to-value,error-value"
        var written = 0
        for name in books {
            try await withFolder { folder in
                let source = fixture("GSHEET-002/\(name)")
                let out = folder.appending(path: "out.xlsx")
                let outcome = await run([source, "--accept", kinds, "--out", out.path, "--json"])
                #expect([0, 4].contains(outcome.exitCode), "\(name): \(outcome.errors)")
                #expect(names(in: folder) == ["out.xlsx"] || !name.hasPrefix("pos_"), "\(name)")
                guard names(in: folder) == ["out.xlsx"] else {
                    let result = json(outcome)["outcome"] as? String
                    #expect(result == (outcome.exitCode == 0 ? "nothingToFix" : "notRepairable"), "\(name)")
                    return
                }
                written += 1
                #expect(json(outcome)["mode"] as? String == "adapt")
                #expect((json(outcome)["check"] as? [String: Any]) != nil)
                let gate = await preflight(
                    out, limits: ReadLimits(), log: SilentOrVerbose(verbose: false, write: { _ in }))
                #expect(await RepairCommand.audit.audit(gate).isEmpty, "\(name)")
                let again = await run([out.path, "--json"])
                #expect(json(again)["outcome"] as? String == "nothingToFix", "\(name)")
            }
        }
        #expect(written >= 12)
    }

    @Test func allDoesNotAcceptALossOfFormulas() async throws {
        try await withFolder { folder in
            for (name, kind) in [
                ("pos_frozen_values", "formula-to-value"), ("pos_frozen_errors", "error-value"),
                ("pos_braces", "formula-rewritten"),
            ] {
                let out = folder.appending(path: "\(name).xlsx").path
                let source = google(name)
                let refused = await run([source, "--accept", "all", "--out", out])
                #expect(refused.exitCode == 5 && names(in: folder).isEmpty, "\(name)")
                #expect(refused.errors.first?.contains("“all” does not accept the loss") == true, "\(name)")
                let missing = json(await run([source, "--accept", "all", "--out", out, "--json"]))["missing"]
                #expect((missing as? [String])?.contains(kind) == true, "\(name)")
                let list = (missing as? [String] ?? []).joined(separator: ",")
                let command = "xlopt adapt --accept \(list) \(source) --accept all --out \(out)"
                #expect(refused.errors.last == "xlopt: if you agree, run: " + command, "\(name)")
            }
            let out = folder.appending(path: "same.xlsx").path
            #expect(await run([google("pos_prefix_same"), "--accept", "all", "--out", out]).exitCode == 0)
        }
    }

    @Test func thePlacesToLookAtAreShownAndSaved() async throws {
        try await withFolder { folder in
            let list = folder.appending(path: "list.csv")
            let shown = await run([google("neg_shown_only"), "--list", list.path])
            #expect(shown.exitCode == 0)
            #expect(text(shown).contains("Have a look yourself: "))
            #expect(text(shown).contains("- Dates and numbers that a formula turns into text"))
            let json = json(await run([google("neg_shown_only"), "--json"]))
            #expect((json["notes"] as? [[String: Any]])?.isEmpty == false)
            #expect(names(in: folder) == ["list.csv"])
            let csv = String(decoding: try Data(contentsOf: list), as: UTF8.self)
            #expect(csv.contains("\"What was done\"") && csv.contains("\"Dates and numbers that"))
        }
    }

    /// The report tells what was changed, and what to look at; the formulas are only on the list.
    @Test func theReport() async throws {
        try await withFolder { folder in
            for language in ["en", "ru"] {
                let out = folder.appending(path: "\(language).xlsx").path
                let kinds = "record,google-difference,formula-rewritten,formula-to-value,error-value"
                let report = text(
                    await run([google("pos_sort_forms"), "--accept", kinds, "--out", out, "--lang", language]))
                #expect(report.hasPrefix(language == "en" ? "# SheetSlim report on adapting" : "# Отчёт о подготовке"))
                #expect(!report.contains("md\\.") && !report.contains("SORT("))
                #expect(!report.localizedCaseInsensitiveContains(language == "en" ? "repair" : "почин"))
            }
        }
    }

    @Test func otherWorkbooks() async throws {
        let sound = await run([fixture("PKG-003/pos_calcchain.xlsx")])
        #expect(sound.exitCode == 0 && text(sound).hasPrefix("The workbook has no formulas of Google Sheets"))
        let strict = await run([fixture("F-01/pos_xlsx_strict.xlsx")])
        #expect(strict.exitCode == 4 && strict.errors.count == 1)
    }

    /// Whichever command a person takes, neither sends to the other one.
    @Test func bothCommandsTellTheSame() async throws {
        func both(_ arguments: [String]) async -> [Outcome] {
            var outcomes: [Outcome] = []
            for command in ["repair", "adapt"] {
                outcomes.append(
                    await CommandLineInterface.run(
                        arguments: [command] + arguments, environment: ["LANG": "en_US.UTF-8"]))
            }
            return outcomes
        }
        try await withFolder { folder in
            let book = fixture("MIXED-001/pos_two_modules.xlsx")
            let shown = await both([book])
            // the same list, but for the formula Excel opens the workbook with
            #expect(shown.allSatisfy { $0.exitCode == 0 && text($0).contains("[formula-rewritten] ") })
            #expect(!text(shown[0]).contains("MINIFS") && text(shown[1]).contains("MINIFS"))
            #expect(text(shown[0]).hasPrefix("Excel may not open this workbook\n"))
            #expect(text(shown[0]).contains("[address] ") && text(shown[0]).contains("[formula-rewritten] "))
            #expect(!text(shown[0]).contains("ui."))
            #expect(await both([book, "--accept", "all"]).map(\.exitCode) == [5, 5])
            let kinds = "record,lost,address,google-difference,formula-rewritten"
            for (index, command) in ["repair", "adapt"].enumerated() {
                let out = folder.appending(path: "\(command).xlsx").path
                let written = await both([book, "--accept", kinds, "--out", out, "--overwrite"])[index]
                #expect(written.exitCode == 0 && text(written).hasPrefix("# SheetSlim repair report"))
                #expect(!text(written).contains("md\\."))
            }
        }
        // a book of one kind is told in its own words by both
        for shown in await both([google("pos_braces")]) {
            #expect(shown.exitCode == 0 && text(shown).hasPrefix("This workbook is from Google Sheets\n"))
        }
        for shown in await both([fixture("REPAIR-001/pos_two_causes.xlsx")]) {
            #expect(shown.exitCode == 0 && text(shown).hasPrefix("Excel may not open this workbook\n"))
        }
    }

    @Test func aFormulaWithoutAnAnswerStandsInTheWay() async {
        let outcome = await run([google("neg_sort_computed"), "--accept", "all"])
        #expect(outcome.exitCode == 4)
        #expect(outcome.errors == ["xlopt: the workbook cannot be adapted, nothing was written"])
        #expect(text(outcome).hasPrefix("We cannot adapt this workbook\n"))
        #expect(text(outcome).contains("the cell holds no answer: Sheet “Sheet1”, A1:A3"))
    }

    /// A sheet that is not read to the end, and cells of a sheet that is: one code, words of their own.
    @Test func whatWasNotReadIsNamed() {
        let sheet = SheetKey.part(PartName(rawValue: "xl/worksheets/sheet1.xml"))
        let name = SensitiveText(value: "Prices", sensitivity: .userName)
        for (place, key) in [
            (ContentPlace.sheet(sheet, name: name), "sheet"),
            (
                .cells(
                    sheet: sheet, name: name, range: CellArea(firstRow: 1, firstColumn: 1, lastRow: 3, lastColumn: 1),
                    count: 3), "cells"
            ),
        ] {
            let keys = RepairWords.keys(
                ContentLeftover(
                    cause: FindingCode(rawValue: "GSHEET-002.unreadableSheet"), reason: .unreadable, place: place))
            #expect(keys.title == "ui.google.cant.\(key).title" && keys.advice == "ui.google.cant.\(key).advice")
            #expect(Localizer(language: .ru).string(keys.advice) != keys.advice)
        }
    }

    @Test(arguments: ["en", "ru"]) func theHelpNamesEveryKind(language: String) async {
        let help = text(await run(["--help", "--lang", language]))
        for kind in ConsentKind.allCases {
            #expect(
                help.contains("\n  \(kind.rawValue) ") == RepairWords.hasText(for: kind, .adapt), "\(kind.rawValue)")
        }
        #expect(help.split(separator: "\n").allSatisfy { $0.count <= 80 })
        let lists = help.components(separatedBy: "\n\n").filter {
            $0.contains("\n  record ") || $0.contains("\n  error-v")
        }
        for kind in ConsentKind.allCases where RepairWords.hasText(for: kind, .adapt) {
            #expect(lists.last?.contains("\n  \(kind.rawValue) ") == (kind.heaviestLoss.risk == .high))
        }
    }

    @Test func wrongArguments() async {
        let source = google("pos_braces")
        let unknown = await run([source, "--accept", "losts"])
        #expect(
            unknown.exitCode == 64 && unknown.errors.first?.contains("google-difference, formula-rewritten, ") == true)
        #expect(await run([source, "--sheet-name", "a=b"]).exitCode == 64)  // no such sheet
        #expect(await run([source, "--out", source, "--accept", "all", "--overwrite"]).exitCode == 73)
        #expect(await run([]).exitCode == 64)
    }
}
