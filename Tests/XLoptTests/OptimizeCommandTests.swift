import Darwin
import Foundation
import Synchronization
import Testing
import XLPackage
import XLReport

@testable import xlopt

// `xlopt optimize` (design 2.2, section 7, T15): options, every exit code, the target rules, the dry run that
// writes nothing, the JSON that is the same twice, and the words of the report in both languages.

private func fixture(_ path: String) -> URL {
    URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLoptTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/\(path)")
}

private let calcChain = fixture("PKG-003/pos_calcchain.xlsx").path
private let iterative = fixture("PKG-003/neg_iterate.xlsx").path
private let signed = fixture("PKG-001/pos_signed.xlsx").path
private let damaged = fixture("PKG-001/neg_crc_mismatch.xlsx").path
private let dangling = fixture("PKG-001/excel_dangling_printer_settings.xlsx").path
private let noCalcChain = fixture("PKG-003/neg_no_calcchain.xlsx").path
private let printer = fixture("META-001/pos_printer_settings.xlsx").path

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: ["optimize"] + arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String {
    String(decoding: outcome.output, as: UTF8.self)
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-optimize-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

// no `try` in the helpers: `#expect` inside a closure does not take one
private func names(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["<unreadable>"]).sorted()
}

private func json(_ outcome: Outcome) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: outcome.output) as? [String: Any]) ?? [:]
}

private func bytes(_ url: URL) -> Data? {
    try? Data(contentsOf: url)
}

/// A copy of a fixture in the folder, so that links to it stay on one volume.
private func copy(_ path: String, to folder: URL, as name: String = "source.xlsx") throws -> URL {
    let target = folder.appending(path: name)
    try FileManager.default.copyItem(atPath: path, toPath: target.path)
    return target
}

@Suite struct OptimizeCommandTests {
    // MARK: Writing

    @Test func writesAnOptimizedCopyAndLeavesTheSourceAlone() async throws {
        try await withFolder { folder in
            let source = try copy(calcChain, to: folder)
            let before = bytes(source)
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([source.path, "--out", out.path, "--format", "json"])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            let report = json(outcome)
            #expect(report["outcome"] as? String == "written")
            #expect((report["l1"] as? [String: Any])?["passed"] as? Bool == true)
            #expect(report["selected"] as? [String] == ["PKG-001", "PKG-003"])
            #expect(bytes(source) == before)
            let sizes = try #require(report["sizes"] as? [String: Any])
            #expect(sizes["after"] as? Int == bytes(out)?.count)
            #expect(names(in: folder) == ["out.xlsx", "source.xlsx"])
            // the copy is a workbook: the next run offers nothing it has not already done
            let again = await run([out.path, "--dry-run", "--format", "json"])
            #expect(again.exitCode == 0)
        }
    }

    @Test func theReportCanGoToAFile() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let report = folder.appending(path: "report.md")
            let outcome = await run([calcChain, "--out", out.path, "--report", report.path])
            #expect(outcome.exitCode == 0 && outcome.output.isEmpty)
            let text = try String(contentsOf: report, encoding: .utf8)
            #expect(text.hasPrefix("# SheetSlim optimization report\n"))
            #expect(names(in: folder) == ["out.xlsx", "report.md"])
        }
    }

    @Test func anExistingReportIsReplacedOnlyWithOverwrite() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let report = folder.appending(path: "report.md")
            try Data("mine".utf8).write(to: report)
            let refused = await run([calcChain, "--out", out.path, "--report", report.path])
            #expect(refused.exitCode == 73)
            #expect(refused.errors == ["xlopt: --report \(report.path) already exists; use --overwrite to replace it"])
            #expect(names(in: folder) == ["report.md"] && bytes(report) == Data("mine".utf8))
            let dryRun = await run([calcChain, "--dry-run", "--report", report.path, "--overwrite"])
            #expect(dryRun.exitCode == 0 && bytes(report) != Data("mine".utf8))
            let replaced = await run([calcChain, "--out", out.path, "--report", report.path, "--overwrite"])
            #expect(replaced.exitCode == 0 && names(in: folder) == ["out.xlsx", "report.md"])
        }
    }

    /// The name is taken while the copy is made: the report does not replace the file, the copy stays and is named.
    @Test func aReportThatAppearsDuringTheWorkIsNotReplaced() async throws {
        try await withFolder { folder in
            let report = folder.appending(path: "report.md")
            var options = OptimizeOptions(file: calcChain)
            options.out = folder.appending(path: "out.xlsx").path
            options.report = report.path
            var command = OptimizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
            command.write = { request, source, integrity, progress async throws(ExecutionError) in
                try? Data("mine".utf8).write(to: report)
                return try await Executor.execute(
                    request, source: source, integrity: integrity, progress: progress)
            }
            let outcome = await command.run()
            #expect(outcome.exitCode == 74)
            #expect(outcome.errors.count == 2)
            #expect(outcome.errors.last == "xlopt: the copy is written: \(options.out ?? "")")
            #expect(bytes(report) == Data("mine".utf8))
            #expect(names(in: folder) == ["out.xlsx", "report.md"])
        }
    }

    /// A folder that takes no report is told of before the work, so there is no copy without a report.
    @Test func aClosedFolderForTheReportIsRefusedBeforeTheWork() async throws {
        try await withFolder { folder in
            let closed = folder.appending(path: "closed")
            try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
            #expect(chmod(closed.path, 0o500) == 0)
            defer { chmod(closed.path, 0o700) }
            for option in ["--report", "--removed-list"] {
                let outcome = await run([
                    calcChain, "--out", folder.appending(path: "out.xlsx").path, option,
                    closed.appending(path: "x.txt").path,
                ])
                #expect(outcome.exitCode == 73)
                #expect(outcome.errors == ["xlopt: cannot write to the folder \(closed.path)"])
                #expect(names(in: folder) == ["closed"])
            }
        }
    }

    @Test func whatTheCopyCouldNotTakeOverIsAWarning() async throws {
        try await withFolder { folder in
            var options = OptimizeOptions(file: calcChain)
            options.out = folder.appending(path: "out.xlsx").path
            var command = OptimizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
            command.write = { request, source, integrity, progress async throws(ExecutionError) in
                var report = try await Executor.execute(
                    request, source: source, integrity: integrity, progress: progress)
                report.protectionLosses = ProtectionLoss.allCases
                return report
            }
            let outcome = await command.run()
            #expect(outcome.exitCode == 0 && !outcome.output.isEmpty)
            #expect(outcome.errors.count == 2 && outcome.errors.allSatisfy { $0.hasPrefix("xlopt: warning: ") })
        }
    }

    @Test(arguments: [
        ("A-09/pos_merge.xlsx", true), ("A-09/neg_merge_touching.xlsx", false),
        ("A-08/pos_lost_column.xlsx", true), ("A-08/pos_lost_in_names.xlsx", true),
        ("PKG-003/pos_calcchain.xlsx", false),
    ])
    func aWorkbookThatMayNotOpenIsToldOf(path: String, isTold: Bool) async throws {
        let lines = Mutex<[String]>([])
        let outcome = await CommandLineInterface.run(
            arguments: ["optimize", fixture(path).path, "--dry-run", "--lang", "ru"], environment: [:],
            diagnostics: { line in lines.withLock { $0.append(line) } })
        #expect(outcome.exitCode == 0)
        let told = lines.withLock { $0 }
        #expect(told.isEmpty == !isTold)
        if isTold {
            #expect(told.first == "xlopt: предупреждение: Книга может не открыться в Excel")
            #expect(told.count >= 3)
        }
    }

    @Test func theAnalyzersOfTheWarningAreFound() {
        let command = OptimizeCommand(
            options: OptimizeOptions(file: ""), messages: Messages(.en), diagnostics: { _ in })
        #expect(command.openingAnalyzers.map(\.id.rawValue) == ["A-01", "A-02", "A-08", "GSHEET-001", "A-09"])
    }

    @Test func aConfirmedMediumOperationChoosesItself() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            // by default: LOW only
            let plain = await run([iterative, "--dry-run", "--format", "json"])
            #expect(json(plain)["selected"] as? [String] == ["PKG-001"])
            let confirmed = await run([
                iterative, "--out", out.path, "--confirm", "iterativeCalculation", "--format", "json",
            ])
            #expect(confirmed.exitCode == 0)
            #expect(json(confirmed)["selected"] as? [String] == ["PKG-001", "PKG-003"])
            let skipped = await run([
                iterative, "--dry-run", "--confirm", "iterativeCalculation", "--skip", "PKG-003", "--format", "json",
            ])
            #expect(json(skipped)["selected"] as? [String] == ["PKG-001"])
        }
    }

    @Test func onlyNamesOperationsAndModules() async throws {
        let module = await run([printer, "--dry-run", "--only", "META-001", "--format", "json"])
        #expect(module.exitCode == 0)
        #expect(json(module)["selected"] as? [String] == ["META-001.printerSettings"])
        let one = await run([calcChain, "--dry-run", "--only", "PKG-003", "--format", "json"])
        #expect(one.exitCode == 0)
        #expect(json(one)["selected"] as? [String] == ["PKG-003"])
    }

    @Test func nothingToOptimizeWritesNoFile() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([noCalcChain, "--out", out.path, "--only", "PKG-003", "--format", "json"])
            #expect(outcome.exitCode == 0)
            #expect(json(outcome)["outcome"] as? String == "nothingToOptimize")
            #expect(names(in: folder).isEmpty)
        }
    }

    @Test func aWriteReportsTheSavingOfEveryOperationWithoutADryRun() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let dry = json(await run([calcChain, "--dry-run", "--format", "json"]))
            let written = json(await run([calcChain, "--out", out.path, "--format", "json"]))
            let sizes = try #require(written["sizes"] as? [String: Any])
            let before = try #require(sizes["before"] as? Int)
            let after = try #require(sizes["after"] as? Int)
            let overhead = try #require(sizes["overhead"] as? Int)
            let entries = try #require(written["opportunities"] as? [[String: Any]])
            // `actual` is the write's own figure; no estimate was made
            #expect(entries.allSatisfy { $0["estimate"] == nil && $0["actual"] != nil })
            #expect(entries.reduce(0) { $0 + ($1["actual"] as? Int ?? 0) } + overhead == before - after)
            // and it is the dry run's figure to the byte
            let planned = try #require(dry["opportunities"] as? [[String: Any]])
            #expect(planned.map { $0["estimate"] as? Int } == entries.map { $0["actual"] as? Int })
            #expect((dry["sizes"] as? [String: Any])?["overhead"] as? Int == overhead)
        }
    }

    @Test func aWriteThatSavesNothingLeavesNoFileAndExitsZero() async throws {
        try await withFolder { folder in
            let once = folder.appending(path: "once.xlsx")
            _ = await run([calcChain, "--out", once.path])
            let twice = folder.appending(path: "twice.xlsx")
            let outcome = await run([once.path, "--out", twice.path, "--format", "json"])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            #expect(json(outcome)["outcome"] as? String == "nothingToOptimize")
            #expect(names(in: folder) == ["once.xlsx"])
        }
    }

    // MARK: Dry run

    @Test func aDryRunCreatesNoFile() async throws {
        try await withFolder { folder in
            let source = try copy(calcChain, to: folder)
            let outcome = await run([source.path, "--dry-run", "--format", "json"])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            let report = json(outcome)
            #expect(report["outcome"] as? String == "dryRun")
            let sizes = try #require(report["sizes"] as? [String: Any])
            let before = try #require(sizes["before"] as? Int)
            let after = try #require(sizes["after"] as? Int)
            #expect(after < before)
            #expect(names(in: folder) == ["source.xlsx"])
            #expect(report["l1"] == nil)
        }
    }

    @Test func theEstimateIsTheSizeOfTheCopy() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let dry = json(await run([calcChain, "--dry-run", "--format", "json"]))
            _ = await run([calcChain, "--out", out.path])
            let size = bytes(out)?.count
            #expect((dry["sizes"] as? [String: Any])?["after"] as? Int == size)
        }
    }

    @Test func aDryRunAsksForNoConfirmation() async {
        let outcome = await run([signed, "--dry-run", "--format", "json"])
        #expect(outcome.exitCode == 0)
        let policy = json(outcome)["policy"] as? [String: Any]
        #expect(policy?["confirmationsRequired"] as? [String] == ["signedPackage"])
    }

    // MARK: Stability

    @Test func theJSONIsTheSameTwice() async throws {
        for arguments in [[calcChain, "--dry-run"], [signed, "--dry-run", "--confirm", "signedPackage"]] {
            let first = await run(arguments + ["--format", "json"])
            let second = await run(arguments + ["--format", "json"])
            #expect(first.exitCode == 0)
            #expect(!first.output.isEmpty && first.output == second.output)
        }
        try await withFolder { folder in
            let a = await run([calcChain, "--out", folder.appending(path: "a.xlsx").path, "--format", "json"])
            let b = await run([calcChain, "--out", folder.appending(path: "b.xlsx").path, "--format", "json"])
            #expect(a.exitCode == 0 && a.output == b.output)
            #expect(bytes(folder.appending(path: "a.xlsx")) == bytes(folder.appending(path: "b.xlsx")))
        }
    }

    @Test func theJSONDoesNotDependOnTheLanguage() async {
        let english = await run([calcChain, "--dry-run", "--format", "json", "--lang", "en"])
        let russian = await run([calcChain, "--dry-run", "--format", "json", "--lang", "ru"])
        #expect(english.output == russian.output)
    }

    // MARK: Exit codes

    @Test func exitCodeTwoForAFileThatIsNotAWorkbook() async throws {
        for path in [fixture("F-01/neg_random.xlsx").path, "/nonexistent/book.xlsx"] {
            let outcome = await run([path, "--dry-run", "--format", "json"])
            #expect(outcome.exitCode == 2)
            #expect(json(outcome)["outcome"] as? String == "rejected")
            #expect(outcome.errors.count == 1)
        }
    }

    @Test func exitCodeFourForABookThatMayNotBeWritten() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([dangling, "--out", out.path, "--format", "json"])
            #expect(outcome.exitCode == 4)
            #expect(json(outcome)["outcome"] as? String == "blocked")
            let policy = try #require(json(outcome)["policy"] as? [String: Any])
            #expect(policy["writeBlockers"] as? [String] == ["brokenRelationship"])
            #expect(names(in: folder).isEmpty)
        }
    }

    @Test func aDamagedSourceIsReportedBeforeTheWrite() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            // the dry run knows it too: the blocker is not found only by the write
            for arguments in [["--dry-run"], ["--out", out.path]] {
                let outcome = await run([damaged] + arguments + ["--format", "json"])
                #expect(outcome.exitCode == 4)
                let report = json(outcome)
                #expect(report["outcome"] as? String == "blocked")
                #expect((report["policy"] as? [String: Any])?["writeBlockers"] as? [String] == ["crcMismatchInSource"])
                #expect(output(outcome).contains("F-02.crcMismatch"))
                #expect(outcome.errors.first?.contains("damaged") == true)
            }
            #expect(names(in: folder).isEmpty)
        }
    }

    @Test func exitCodeFiveForAMissingConfirmation() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([signed, "--out", out.path, "--format", "json"])
            #expect(outcome.exitCode == 5)
            #expect(json(outcome)["outcome"] as? String == "confirmationRequired")
            #expect(outcome.errors.first?.contains("--confirm signedPackage") == true)
            #expect(names(in: folder).isEmpty)
            // an explicit --only of a MEDIUM operation asks too
            let medium = await run([iterative, "--out", out.path, "--only", "PKG-003"])
            #expect(medium.exitCode == 5)
            #expect(medium.errors.first?.contains("--confirm iterativeCalculation") == true)
            // and with the confirmation the copy is written
            let given = await run([signed, "--out", out.path, "--confirm", "signedPackage"])
            #expect(given.exitCode == 0)
            #expect(names(in: folder) == ["out.xlsx"])
        }
    }

    @Test func exitCodeSixIsTheMappingOfAFailedValidation() {
        let report = L1Report(
            failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 3, duration: Fixed1(rounding: 0))
        let command = OptimizeCommand(
            options: OptimizeOptions(file: "a"), messages: Messages(.en), diagnostics: { _ in })
        let mapped = command.mapped(.validationFailed(report))
        #expect(mapped.code == 6 && mapped.outcome == .validationFailed && mapped.l1 == report)

        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let changed = L2Report(
            sheetsChecked: 1,
            differences: [L2Difference(part: part, check: .content, row: 7), L2Difference(part: part, check: .counts)])
        let semantics = command.mapped(.semanticsChanged(changed))
        #expect(semantics.code == 6 && semantics.outcome == .validationFailed && semantics.l1 == nil)
        let line = semantics.errors.joined()
        #expect(line.contains("2; xl/worksheets/sheet1.xml:7 content, xl/worksheets/sheet1.xml counts"))
    }

    /// Every case of `ExecutionError` has a code (design 2.2, section 7).
    @Test(
        arguments: [
            (ExecutionError.blocked([.addIn]), Int32(4)),
            (.confirmationMissing([.signedPackage]), 5),
            (.plan(.blocked([.addIn])), 4),
            (.plan(.confirmationMissing([.signedPackage])), 5),
            (.plan(.unknownOpportunity(OpportunityID(rawValue: "X-01"))), 70),
            (.plan(.riskNotAllowed(OpportunityID(rawValue: "X-01"))), 70),
            (.targetIsSource, 73), (.targetExists, 73), (.targetNotRegularFile, 73),
            (.diskFull(needed: 10, available: 1), 73), (.io(errno: 5), 73),
            (.sourceChanged, 70),
            (.cancelled, 130),
            (.sourceNotWritable, 4),
            (.partNotInSource(.contentTypes), 70),
            (.sourcePartUnreadable(.contentTypes), 70),
            (.replacementDirectoryUnavailable, 70),
            (.unwritable(reason: "x"), 70),
        ] as [(ExecutionError, Int32)])
    func everyExecutionErrorHasACode(error: ExecutionError, code: Int32) {
        for language in ReportLanguage.allCases {
            let command = OptimizeCommand(
                options: OptimizeOptions(file: "a", out: "b"), messages: Messages(language), diagnostics: { _ in })
            let mapped = command.mapped(error)
            #expect(mapped.code == code)
            #expect(mapped.errors.allSatisfy { !$0.contains("cli.") && $0.hasPrefix("xlopt: ") })
        }
    }

    @Test func exitCodeOneThirtyForACancelledRun() async {
        let work = Task { await run([calcChain, "--dry-run"]) }
        work.cancel()
        let outcome = await work.value
        #expect(outcome.exitCode == 130)
        #expect(outcome.output.isEmpty)
    }

    @Test(arguments: [
        [], ["a.xlsx"], [calcChain], [calcChain, "--out"], [calcChain, "--out", "o.xlsx", "extra.xlsx"],
        [calcChain, "--out", "o.xlsx", "--only", "NOPE-1"], [calcChain, "--out", "o.xlsx", "--skip", "PKG-009"],
        [calcChain, "--out", "o.xlsx", "--only", "PKG-001,"],
        [calcChain, "--out", "o.xlsx", "--confirm", "everything"],
        [calcChain, "--dry-run", "--out", "o.xlsx"], [calcChain, "--dry-run", "--overwrite"],
        [calcChain, "--out", "o.xlsx", "--overwrite", "--overwrite"],
        [calcChain, "--out", "o.xlsx", "--format", "xml"],
        [calcChain, "--out", "o.xlsx", "--bogus"], [calcChain, "--out", "o.xlsx", "--key-file", "k"],
        [calcChain, "--dry-run=yes"], [calcChain, "--out", "o.xlsx", "--lang", "de"],
    ])
    func wrongArgumentsAreAUsageError(arguments: [String]) async {
        let outcome = await run(arguments)
        #expect(outcome.exitCode == 64)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.count == 2)
        #expect(outcome.errors.first?.contains("cli.") == false)
        #expect(outcome.errors.last?.hasPrefix("Usage: xlopt optimize") == true)
    }

    @Test func helpInBothLanguages() async {
        #expect(output(await run(["--help"])).hasPrefix("Usage: xlopt optimize"))
        #expect(output(await run(["-h", "--lang", "ru"])).hasPrefix("Использование: xlopt optimize"))
    }

    // MARK: The target

    @Test func exitCodeSeventyThreeWhenTheTargetIsTheSource() async throws {
        try await withFolder { folder in
            let source = try copy(calcChain, to: folder)
            let before = bytes(source)
            let hardLink = folder.appending(path: "hard.xlsx")
            let symbolic = folder.appending(path: "symbolic.xlsx")
            #expect(link(source.path, hardLink.path) == 0)
            try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: source)
            let spelled = folder.appending(path: "x/../source.xlsx")
            try FileManager.default.createDirectory(at: folder.appending(path: "x"), withIntermediateDirectories: true)
            for target in [source, hardLink, symbolic, spelled] {
                for extra in [[], ["--overwrite"]] {
                    let outcome = await run([source.path, "--out", target.path] + extra)
                    #expect(outcome.exitCode == 73, "\(target.lastPathComponent) \(extra)")
                    #expect(outcome.errors.count == 1)
                }
                // a link to the source also when the source is named through the other link
                let reverse = await run([hardLink.path, "--out", source.path, "--overwrite"])
                #expect(reverse.exitCode == 73)
            }
            #expect(bytes(source) == before)
            #expect(names(in: folder).sorted() == ["hard.xlsx", "source.xlsx", "symbolic.xlsx", "x"])
        }
    }

    @Test func anExistingTargetIsRefusedUnlessOverwriteIsGiven() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            try Data("keep me".utf8).write(to: out)
            let refused = await run([calcChain, "--out", out.path])
            #expect(refused.exitCode == 73)
            #expect(refused.errors.first?.contains("--overwrite") == true)
            #expect(bytes(out) == Data("keep me".utf8))
            let replaced = await run([calcChain, "--out", out.path, "--overwrite"])
            #expect(replaced.exitCode == 0)
            #expect(bytes(out) != Data("keep me".utf8))
            #expect(names(in: folder) == ["out.xlsx"])
        }
    }

    /// The copy keeps the extension of the source, as in the App (`CopyTarget`): code 73 before any work.
    @Test func theCopyKeepsTheExtensionOfTheSource() async throws {
        let sources = [
            "F-01/pos_xlsx_minimal.xlsx", "F-01/pos_xlsm_minimal.xlsm", "F-01/pos_xltx_template.xltx",
            "F-01/pos_xltm_template.xltm", "F-01/pos_xlsb_skeleton.xlsb",
        ].map { fixture($0).path }
        try await withFolder { folder in
            for source in sources {
                let own = URL(filePath: source).pathExtension
                for name in ["a.xlsx", "a.xlsm", "a.xltx", "a.xltm", "a.xlsb", "a.zip", "a", "a.XLSM"] {
                    let target = folder.appending(path: name)
                    try? FileManager.default.removeItem(at: target)
                    let isRight = target.pathExtension.lowercased() == own
                    for extra in [[], ["--overwrite"]] {
                        let outcome = await run([source, "--out", target.path] + extra)
                        #expect((outcome.exitCode == 73) == !isRight, "\(own) \(name) \(outcome.errors)")
                        guard !isRight else { break }
                        #expect(
                            outcome.errors.count == 1 && outcome.errors[0].contains(".\(own),"), "\(outcome.errors)")
                        #expect(names(in: folder).isEmpty)
                    }
                    try? FileManager.default.removeItem(at: target)
                }
            }
            // an existing file of the wrong kind stays, whatever is asked
            let kept = folder.appending(path: "kept.xlsx")
            try Data("keep me".utf8).write(to: kept)
            let refused = await run([sources[1], "--out", kept.path, "--overwrite", "--lang", "ru"])
            #expect(refused.exitCode == 73 && refused.errors.first?.contains("должен оканчиваться на .xlsm") == true)
            #expect(bytes(kept) == Data("keep me".utf8))
            // the name of the source counts as the disk knows it, and its case does not
            let upper = folder.appending(path: "UPPER.XLSX")
            try FileManager.default.copyItem(at: URL(filePath: calcChain), to: upper)
            let link = folder.appending(path: "link.xlsm")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: upper)
            #expect(await run([upper.path, "--out", folder.appending(path: "b.xlsx").path]).exitCode == 0)
            // preflight takes the name it was given, and a book under a wrong one is only analyzed
            #expect(await run([link.path, "--out", folder.appending(path: "c.xlsx").path]).exitCode == 4)
            #expect(await run([link.path, "--out", folder.appending(path: "d.xlsm").path]).exitCode == 73)
        }
        #expect(await run([sources[1], "--dry-run"]).exitCode == 0)
    }

    @Test func aTargetThatIsNotAFileIsRefused() async throws {
        try await withFolder { folder in
            let directory = folder.appending(path: "dir")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let outcome = await run([calcChain, "--out", directory.path, "--overwrite"])
            #expect(outcome.exitCode == 73)
        }
    }

    @Test func theReportMayNotReplaceTheSourceOrTheWorkbook() async throws {
        try await withFolder { folder in
            let source = try copy(calcChain, to: folder)
            let out = folder.appending(path: "out.xlsx")
            let before = bytes(source)
            let onSource = await run([source.path, "--out", out.path, "--report", source.path])
            #expect(onSource.exitCode == 73)
            let onOut = await run([source.path, "--out", out.path, "--report", out.path])
            #expect(onOut.exitCode == 73)
            let dry = await run([source.path, "--dry-run", "--report", source.path])
            #expect(dry.exitCode == 73)
            #expect(bytes(source) == before)
            #expect(names(in: folder) == ["source.xlsx"])
        }
    }

    // MARK: Words

    @Test func theMarkdownIsInBothLanguages() async {
        let english = await run([calcChain, "--dry-run"])
        #expect(output(english).hasPrefix("# SheetSlim optimization report\n"))
        #expect(output(english).contains("Dry run"))
        let russian = await run([calcChain, "--dry-run", "--lang", "ru"])
        #expect(output(russian).hasPrefix("# Отчёт оптимизации SheetSlim\n"))
        #expect(output(russian).contains("Пробный прогон"))
        #expect(output(russian).contains("Пересжатие частей пакета"))
    }

    @Test func theFindingsOfThe02ModulesHaveWordsInRussianAndEnglish() {
        var keys = ["PKG-001.partSkipped", "PKG-001.nothingToGain"]
        keys += [
            "notAPart", "targetMissing", "sharedTarget", "targetHasRelationships", "relationshipIdRepeated",
            "notCalcChain", "relationshipUsed",
        ]
        .map { "PKG-003.\($0)" }
        keys += ["iterativeCalculation", "calcSettingsUnknown", "partUnreadable"].map { "PKG-003.\($0)" }
        keys += [
            "targetMissing", "sharedTarget", "relationshipIdRepeated", "targetHasRelationships",
            "printerSettingsPresent", "partUnreadable", "notThumbnail", "lostReference",
        ]
        .map { "META-001.\($0)" }
        for language in ReportLanguage.allCases {
            let localizer = Localizer(language: language)
            for key in keys {
                #expect(localizer.hasText(for: "finding.\(key)"), "\(language) \(key)")
            }
            for reason in ["stored", "partTooLargeToReplace", "limitExceeded"] {
                #expect(localizer.hasText(for: "md.optimize.skip.\(reason)"))
            }
            for reason in [
                "unsupportedEncoding", "malformed", "repeatedOverride", "unexpectedMarkup", "repeatedRelationship",
                "partMissing",
            ] {
                #expect(localizer.hasText(for: "md.reason.\(reason)"))
            }
            for reason in PrinterReasons.all {
                #expect(localizer.hasText(for: "md.optimize.printer.\(reason)"))
            }
            for id in OptimizeCommand.knownOperations {
                #expect(localizer.hasText(for: "md.optimize.opname.\(id)"))
            }
        }
    }

    @Test func aFindingWithACodedReasonIsWorded() async {
        let finding = Finding(
            code: FindingCode(module: ModuleID(rawValue: "PKG-001"), name: "partSkipped"), severity: .info,
            message: LocalizedText(
                key: "finding.PKG-001.partSkipped", arguments: [.part(.contentTypes), .literal("stored")]))
        let text = Localizer(language: .ru).text(finding.message, redaction: .random(profile: .userJSON))
        #expect(text == "Часть /[Content_Types].xml оставлена как есть: хранится без сжатия.")
    }

    @Test func nothingToGainReadsAsNotOffered() {
        let entry = OptimizationEntry(
            id: OpportunityID(rawValue: "PKG-001"), risk: .low, confirmations: [], selected: true, heuristic: nil,
            estimate: 0, actual: nil, verdict: .nothingToGain)
        let report = OptimizationReport(
            xloptVersion: "0", outcome: .nothingToOptimize, format: FormatInfo(verdict: .spreadsheet),
            policy: OptimizationPolicyEntry(
                verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                confirmationsGranted: []),
            selected: [entry.id], opportunities: [entry], sizes: nil, sourceSHA256: nil, l1: nil, codecs: nil,
            parts: [], findings: [])
        let english = OptimizationRenderer(language: .en).render(report, redaction: .random(profile: .userJSON))
        #expect(english.contains("not offered: nothing to gain"))
        let russian = OptimizationRenderer(language: .ru).render(report, redaction: .random(profile: .userJSON))
        #expect(russian.contains("не предлагается: выигрыша нет"))
        #expect(russian.contains("Оптимизировать нечего"))
    }

    @Test func aReportWithTheFindingsOfTheOptimizersInRussian() async {
        let outcome = await run([signed, "--dry-run", "--lang", "ru"])
        #expect(output(outcome).contains("оставлена как есть: хранится без сжатия"))
    }
}

private enum PrinterReasons {
    static let all = [
        "declined", "binarySheet", "sharedTarget", "relationshipIdRepeated", "targetHasRelationships",
        "referencedOutsidePageSetup", "unreadableSheet", "unsupportedEncoding", "repeatedOverride", "packagePart",
        "notPrinterSettings", "lostReference",
    ]
}
