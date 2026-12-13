import Foundation
import Testing
import XLReport

@testable import xlopt

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLoptTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/\(path)")
        .path
}

private let minimal = fixture("F-01/pos_xlsx_minimal.xlsx")

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String {
    String(decoding: outcome.output, as: UTF8.self)
}

/// A folder of its own for every test that writes.
private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
}

@Suite struct CommandTests {
    @Test(arguments: ["optimize", "validate", "anonymize"])
    func commandsAreNotImplementedYet(name: String) async {
        let outcome = await run([name])
        #expect(outcome == Outcome(exitCode: 69, errors: ["xlopt: \(name): not implemented"]))
    }

    @Test func helpAndVersion() async {
        for arguments in [["--help"], ["-h"], ["analyze", "--help"], ["analyze", "-h"]] {
            let outcome = await run(arguments)
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            #expect(output(outcome).hasPrefix("Usage: xlopt"))
        }
        #expect(output(await run(["analyze", "--help", "--lang", "ru"])).hasPrefix("Использование"))
        #expect(output(await run(["--help"], locale: "ru_RU.UTF-8")).hasPrefix("Использование"))
        #expect(output(await run(["--version"])) == "xlopt \(xloptVersion)\n")
    }

    @Test(arguments: [
        [], ["shrink"], ["--bogus"], ["--help", "x"], ["--version", "x"],
        ["analyze"], ["analyze", minimal, minimal], ["analyze", "--bogus", minimal], ["analyze", "-v", minimal],
        ["analyze", minimal, "--format", "xml"], ["analyze", minimal, "--format"], ["analyze", minimal, "--out="],
        ["analyze", minimal, "--out", "--verbose"], ["analyze", minimal, "--lang", "de"],
        ["analyze", minimal, "--verbose", "--verbose"], ["analyze", minimal, "--verbose=yes"],
        ["analyze", minimal, "--format=md", "--format=md"], ["analyze", minimal, "--corpus"],
        ["analyze", minimal, "--corpus", "--key-file", "k"],
        ["analyze", minimal, "--corpus", "--key-file", "k", "--format", "md"],
        ["analyze", minimal, "--key-file", "k"],
    ])
    func wrongArgumentsAreAUsageError(arguments: [String]) async {
        let outcome = await run(arguments)
        #expect(outcome.exitCode == 64)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.count == 2)
        #expect(outcome.errors.first?.hasPrefix("xlopt: ") == true)
        #expect(outcome.errors.first?.contains("cli.") == false)
    }

    @Test func errorsFollowTheLanguageAndCarryNoControlCharacters() async {
        let outcome = await run(["analyze", "--a\u{1B}[2J", "--lang=ru"])
        #expect(outcome.errors.first == "xlopt: неизвестная опция: --a\u{FFFD}[2J")
    }

    @Test func theOptionsEndAtTheDoubleDash() throws {
        #expect(
            try ArgumentParser.analyze(["--format=json", "--", "--odd.xlsx"])
                == .run(AnalyzeOptions(file: "--odd.xlsx", format: .json)))
    }

    @Test func languageFollowsLocale() {
        #expect(ReportLanguage(environment: ["LANG": "ru_RU.UTF-8"]) == .ru)
        #expect(ReportLanguage(environment: ["LC_ALL": "en_US.UTF-8", "LANG": "ru_RU.UTF-8"]) == .en)
    }

    @Test func markdownByDefaultInBothLanguages() async {
        let english = await run(["analyze", minimal])
        #expect(english.exitCode == 0 && english.errors.isEmpty)
        #expect(output(english).hasPrefix("# Excel Optimizer analysis report\n"))
        let russian = await run(["analyze", minimal, "--lang", "ru"])
        #expect(output(russian).hasPrefix("# Отчёт анализа Excel Optimizer\n"))
    }

    @Test func jsonDoesNotDependOnTheLanguage() async {
        let english = await run(["analyze", minimal, "--format", "json", "--lang", "en"])
        let russian = await run(["analyze", minimal, "--format", "json", "--lang", "ru"])
        #expect(english.exitCode == 0)
        #expect(english.output == russian.output)
        #expect(output(english).contains("\"profile\" : \"userJSON\""))
    }

    @Test(arguments: ["F-01/neg_random.xlsx", "F-01/neg_lo_encrypted.xlsx", "F-01/no_such_file.xlsx"])
    func aRejectedFileGivesAReportAndCodeTwo(path: String) async {
        let outcome = await run(["analyze", fixture(path), "--format", "json"])
        #expect(outcome.exitCode == 2)
        #expect(output(outcome).contains("F-01.formatRejected"))
    }

    @Test func theModulesOfTheReleaseRun() async {
        let outcome = await run(["analyze", fixture("A-03/pos_exact_duplicates.xlsx"), "--lang", "ru"])
        #expect(outcome.exitCode == 0)
        #expect(output(outcome).contains("`A-03.exactDuplicates` — Одна и та же картинка"))
    }

    @Test func analysisOnlyIsASuccess() async {
        #expect(await run(["analyze", fixture("A-01/pos_trailing_bytes.xlsx")]).exitCode == 0)
    }

    @Test func aFailedModuleGivesAReportAndCodeThree() async {
        struct Empty: AnalyzerReport { static let schemaVersion = 1 }
        struct Broken: Analyzer {
            struct Failure: Error {}
            let id = ModuleID(rawValue: "X-01")
            func analyze(
                _ package: any ReadOnlyPackage, context: AnalysisContext
            ) async throws -> AnalyzerOutput<Empty> {
                throw Failure()
            }
        }
        var command = AnalyzeCommand(
            options: AnalyzeOptions(file: minimal), messages: Messages(.en), diagnostics: { _ in })
        command.analyzers = [Broken()]
        let outcome = await command.run()
        #expect(outcome.exitCode == 3)
        #expect(output(outcome).contains("X-01.moduleFailed"))
    }

    @Test func aCancelledRunGivesNoReport() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "report.md").path
            let task = Task {
                while !Task.isCancelled { await Task.yield() }
                return await run(["analyze", minimal, "--out", out])
            }
            task.cancel()
            let outcome = await task.value
            #expect(outcome.exitCode == 130 && outcome.output.isEmpty)
            try #expect(names(in: folder) == [])
        }
    }

    @Test func outIsWrittenWholeAndMayReplaceAFile() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "report.json")
            try Data("old".utf8).write(to: out)
            let outcome = await run(["analyze", minimal, "--format=json", "--out", out.path])
            #expect(outcome == Outcome(exitCode: 0))
            #expect(try String(contentsOf: out, encoding: .utf8).hasPrefix("{\n"))
            try #expect(names(in: folder) == ["report.json"])
        }
    }

    @Test func theInputIsNeverWritten() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "book.xlsx")
            try FileManager.default.copyItem(atPath: minimal, toPath: input.path)
            let original = try Data(contentsOf: input)
            let symbolic = folder.appending(path: "symbolic.md")
            try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: input)
            let hard = folder.appending(path: "hard.md")
            try FileManager.default.linkItem(at: input, to: hard)
            let dotted = "\(folder.path)/./book.xlsx"

            for out in [input.path, symbolic.path, hard.path, dotted] {
                let outcome = await run(["analyze", input.path, "--out", out])
                #expect(outcome.exitCode == 73, "\(out)")
                #expect(outcome.errors == ["xlopt: --out is the analyzed file, it is never written"])
            }
            // the input read through a link, the report aimed at the file itself
            #expect(await run(["analyze", symbolic.path, "--out", input.path]).exitCode == 73)
            #expect(try Data(contentsOf: input) == original)
            // an input that does not exist is not created by its own report
            let absent = folder.appending(path: "absent.xlsx").path
            #expect(await run(["analyze", absent, "--out", absent]).exitCode == 73)
            try #expect(names(in: folder) == ["book.xlsx", "hard.md", "symbolic.md"])
        }
    }

    @Test func outThatCannotBeWritten() async throws {
        try await withFolder { folder in
            let directory = await run(["analyze", minimal, "--out", folder.path])
            #expect(directory.exitCode == 73)
            let missing = await run(["analyze", minimal, "--out", folder.appending(path: "no/report.md").path])
            #expect(missing.exitCode == 73)
            #expect(missing.errors.first?.contains("was not written") == true)
            #expect(await run(["analyze", minimal, "--out", "/dev/null"]).exitCode == 73)
        }
    }

    @Test func theCorpusProfileUsesThePermanentKey() async throws {
        try await withFolder { folder in
            let key = folder.appending(path: "key").path
            let arguments = ["analyze", minimal, "--format", "json", "--corpus", "--key-file", key]

            let missing = await run(arguments)
            #expect(missing.exitCode == 64)
            #expect(missing.errors.first?.contains("head -c 32 /dev/urandom") == true)
            try #expect(names(in: folder) == [])

            try Data(repeating: 1, count: 31).write(to: URL(filePath: key))
            #expect(await run(arguments).exitCode == 64)

            try Data(repeating: 1, count: 32).write(to: URL(filePath: key))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)
            let first = await run(arguments)
            let second = await run(arguments)
            #expect(first.exitCode == 0)
            #expect(first.output == second.output)
            #expect(output(first).contains("\"profile\" : \"corpus\""))
            #expect(!output(first).contains("pos_xlsx_minimal"))

            let overKey = await run(arguments + ["--out", key])
            #expect(overKey.exitCode == 73)
            #expect(try Data(contentsOf: URL(filePath: key)) == Data(repeating: 1, count: 32))

            #expect(try KeyFile.read(key).isOpenToOthers == false)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key)
            #expect(try KeyFile.read(key).isOpenToOthers)
        }
    }
}

/// In a process of its own: the signal goes to the whole process.
@Suite struct InterruptTests {
    @Test func sigintCancelsTheWork() async {
        await #expect(processExitsWith: .exitCode(130)) {
            let work = Task {
                try? await Task.sleep(for: .seconds(30))
                return Outcome(exitCode: Task.isCancelled ? ExitCode.interrupted : ExitCode.success)
            }
            let source = Interrupts.cancel(work)
            kill(getpid(), SIGINT)
            let outcome = await work.value
            withExtendedLifetime(source) { exit(outcome.exitCode) }
        }
    }
}
