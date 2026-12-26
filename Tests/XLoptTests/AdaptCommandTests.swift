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
        #expect(books.count == 20)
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
        // what is wrong here is the matter of the other command
        let broken = await run([fixture("REPAIR-001/pos_two_causes.xlsx"), "--accept", "all"])
        #expect(broken.exitCode == 4 && text(broken).contains("A-09.") && text(broken).contains("xlopt repair"))
        let strict = await run([fixture("F-01/pos_xlsx_strict.xlsx")])
        #expect(strict.exitCode == 4 && strict.errors.count == 1)
        // and the other way round
        let repair = await CommandLineInterface.run(
            arguments: ["repair", google("pos_braces")], environment: ["LANG": "en_US.UTF-8"])
        #expect(repair.exitCode == 4 && text(repair).contains("Correct it with xlopt adapt."))
    }

    @Test func aFormulaWithoutAnAnswerStandsInTheWay() async {
        let outcome = await run([google("neg_sort_computed"), "--accept", "all"])
        #expect(outcome.exitCode == 4)
        #expect(outcome.errors == ["xlopt: the workbook cannot be adapted, nothing was written"])
        #expect(text(outcome).hasPrefix("We cannot adapt this workbook\n"))
        #expect(text(outcome).contains("the cell holds no answer: Sheet “Sheet1”, A1:A3"))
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
        let unknown = await run([source, "--accept", "lost"])
        #expect(unknown.exitCode == 64 && unknown.errors.first?.contains("(record, google-difference, ") == true)
        #expect(await run([source, "--sheet-name", "a=b"]).exitCode == 64)
        #expect(await run([source, "--out", source, "--accept", "all", "--overwrite"]).exitCode == 73)
        #expect(await run([]).exitCode == 64)
    }
}
