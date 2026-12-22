import Darwin
import Foundation
import Testing
import XLCore
import XLPackage
import XLReport

@testable import xlopt

// `xlopt anonymize` (design 2.6, T9): options, every exit code, the target rules, a report with no value of the book,
// the JSON that is the same twice with a key file, and the words of the report in both languages.

private func fixture(_ path: String) -> URL {
    URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLoptTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/\(path)")
}

private let cells = fixture("F-07/pos_cells.xlsx").path
private let signed = fixture("F-07/neg_signed_unconfirmed.xlsx").path
private let positives =
    (try? FileManager.default.contentsOfDirectory(atPath: fixture("F-07").path))?
    .filter { $0.hasPrefix("pos_") && $0.hasSuffix(".xlsx") }.sorted() ?? []

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: ["anonymize"] + arguments, environment: ["LANG": locale])
}

private func output(_ outcome: Outcome) -> String {
    String(decoding: outcome.output, as: UTF8.self)
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-anonymize-\(UUID().uuidString)")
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

private func copy(_ path: String, to folder: URL, as name: String = "source.xlsx") throws -> URL {
    let target = folder.appending(path: name)
    try FileManager.default.copyItem(atPath: path, toPath: target.path)
    return target
}

/// The markers of F-07 of one fixture: no output may hold one.
private func markers(of name: String) -> [String] {
    guard let data = try? Data(contentsOf: fixture("F-07/expected.json")),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let fixtures = root["fixtures"] as? [String: Any], let entry = fixtures[name] as? [String: Any],
        let list = entry["markers"] as? [[String: Any]]
    else { return [] }
    return list.compactMap { $0["marker"] as? String }
}

private func keyFile(in folder: URL, byte: UInt8 = 7) throws -> URL {
    let url = folder.appending(path: "anonymize.key")
    try Data(repeating: byte, count: 32).write(to: url)
    #expect(chmod(url.path, 0o600) == 0)
    return url
}

@Suite struct AnonymizeCommandTests {
    // MARK: Arguments

    @Test(arguments: [
        [], ["a.xlsx"], [cells], [cells, "--out"], [cells, "--out", "o.xlsx", "extra.xlsx"],
        [cells, "--out", "o.xlsx", "--confirm", "iterativeCalculation"], [cells, "--out", "o.xlsx", "--confirm", "x"],
        [cells, "--out", "o.xlsx", "--confirm", "signedPackage,"], [cells, "--out", "o.xlsx", "--scrub-opaque=yes"],
        [cells, "--out", "o.xlsx", "--overwrite", "--overwrite"], [cells, "--out", "o.xlsx", "--format", "xml"],
        [cells, "--out", "o.xlsx", "--bogus"], [cells, "--out", "o.xlsx", "--lang", "de"],
        [cells, "--out", "o.xlsx", "--key-file"], [cells, "--dry-run", "--out", "o.xlsx"],
    ])
    func wrongArgumentsAreAUsageError(arguments: [String]) async {
        let outcome = await run(arguments)
        #expect(outcome.exitCode == 64)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.count == 2)
        #expect(outcome.errors.first?.contains("cli.") == false)
        #expect(outcome.errors.last?.hasPrefix("Usage: xlopt anonymize") == true)
    }

    @Test func theCopyHasNoNameByDefault() async {
        let outcome = await run([cells])
        #expect(outcome.exitCode == 64)
        #expect(outcome.errors.first?.contains("--out") == true)
    }

    @Test func helpInBothLanguages() async {
        #expect(output(await run(["--help"])).hasPrefix("Usage: xlopt anonymize"))
        #expect(output(await run(["-h", "--lang", "ru"])).hasPrefix("Использование: xlopt anonymize"))
        // variant А of review 2.11 (22.12.2026): the command says it is experimental
        #expect(output(await run(["--help", "--lang", "en"])).contains("\nExperimental."))
        #expect(output(await run(["--help", "--lang", "ru"])).contains("\nЭкспериментальная команда."))
        let top = await CommandLineInterface.run(arguments: ["--help"], environment: [:])
        #expect(
            !output(top).contains("not implemented yet\n\nOptions") || !output(top).contains("anonymize         not"))
    }

    @Test func aMissingKeyFileIsAUsageError() async throws {
        try await withFolder { folder in
            let outcome = await run([cells, "--out", folder.appending(path: "o.xlsx").path, "--key-file", "/nope"])
            #expect(outcome.exitCode == 64)
            #expect(names(in: folder).isEmpty)
        }
    }

    // MARK: Exit 0

    @Test func aCopyIsWrittenAndTheSourceIsNotTouched() async throws {
        try await withFolder { folder in
            let source = try copy(cells, to: folder, as: "Zqsrcname.xlsx")
            let before = bytes(source)
            let target = folder.appending(path: "copy.xlsx")
            let outcome = await run([source.path, "--out", target.path])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            #expect(output(outcome).hasPrefix("# Excel Optimizer anonymization report\n"))
            #expect(!output(outcome).contains("Zqsrcname") && !output(outcome).contains("copy.xlsx"))
            #expect(bytes(source) == before)
            #expect(bytes(target) != nil && bytes(target) != before)
            #expect(names(in: folder) == ["Zqsrcname.xlsx", "copy.xlsx"])
        }
    }

    @Test func theReportsAreInBothLanguages() async throws {
        try await withFolder { folder in
            let russian = await run(
                [cells, "--out", folder.appending(path: "ru.xlsx").path, "--lang", "ru"])
            #expect(russian.exitCode == 0)
            #expect(output(russian).hasPrefix("# Отчёт об обезличивании Excel Optimizer\n"))
            #expect(output(russian).contains("Обезличенная копия записана"))
            let english = await run([cells, "--out", folder.appending(path: "en.xlsx").path])
            #expect(output(english).contains("The anonymized copy was written"))
            #expect(output(english).contains("## Replaced values"))
            #expect(output(russian).contains("## Заменённые значения"))
            #expect(!output(english).contains("cli.") && !output(english).contains("md.anonymize"))
            #expect(!output(russian).contains("md.anonymize"))
        }
    }

    @Test func jsonDoesNotDependOnTheLanguage() async throws {
        try await withFolder { folder in
            let key = try keyFile(in: folder)
            func report(_ language: String, _ name: String) async -> Outcome {
                await run(
                    [
                        cells, "--out", folder.appending(path: name).path, "--key-file", key.path, "--format", "json",
                        "--lang", language,
                    ])
            }
            let english = await report("en", "a.xlsx")
            let russian = await report("ru", "b.xlsx")
            #expect(english.exitCode == 0)
            #expect(english.output == russian.output)
        }
    }

    @Test func noOutputHoldsAMarkerOrTheNameOfTheSource() async throws {
        for name in positives {
            for format in ["md", "json"] {
                try await withFolder { folder in
                    let source = try copy(fixture("F-07/\(name)").path, to: folder, as: "Zqsrcname.xlsx")
                    let target = folder.appending(path: "out.xlsx")
                    let report = folder.appending(path: "report.txt")
                    let outcome = await run([source.path, "--out", target.path, "--format", format, "--verbose"])
                    #expect(outcome.exitCode == 0, "\(name)")
                    let text = output(outcome) + outcome.errors.joined(separator: "\n")
                    #expect(!text.contains("Zqsrcname"), "\(name)")
                    for marker in markers(of: name) { #expect(!text.contains(marker), "\(name) \(marker)") }
                    // and a report file says the same
                    let other = await run(
                        [
                            source.path, "--out", folder.appending(path: "o2.xlsx").path, "--format", format,
                            "--report", report.path,
                        ]
                    )
                    #expect(other.exitCode == 0 && other.output.isEmpty)
                    let written = bytes(report).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    #expect(!written.isEmpty)
                    for marker in markers(of: name) { #expect(!written.contains(marker), "\(name) \(marker)") }
                }
            }
        }
    }

    @Test func withAKeyFileTheCopyAndTheJSONAreTheSameTwice() async throws {
        try await withFolder { folder in
            let key = try keyFile(in: folder)
            var results: [(Outcome, Data?)] = []
            for name in ["a.xlsx", "b.xlsx"] {
                let target = folder.appending(path: name)
                let outcome = await run([cells, "--out", target.path, "--key-file", key.path, "--format", "json"])
                #expect(outcome.exitCode == 0)
                results.append((outcome, bytes(target)))
            }
            #expect(results[0].0.output == results[1].0.output)
            #expect(results[0].1 != nil && results[0].1 == results[1].1)
            #expect(json(results[0].0)["resultSHA256"] is String)
            // another key, another copy
            let other = try keyFile(in: folder, byte: 9)
            let different = await run(
                [cells, "--out", folder.appending(path: "c.xlsx").path, "--key-file", other.path, "--format", "json"])
            #expect(different.output != results[0].0.output)
        }
    }

    @Test func withoutAKeyFileEveryRunHasAKeyOfItsOwn() async throws {
        try await withFolder { folder in
            var hashes: Set<String> = []
            for name in ["a.xlsx", "b.xlsx"] {
                let outcome = await run([cells, "--out", folder.appending(path: name).path, "--format", "json"])
                #expect(outcome.exitCode == 0)
                hashes.insert(json(outcome)["resultSHA256"] as? String ?? "")
            }
            #expect(hashes.count == 2)
        }
    }

    @Test func theJSONReportNamesNumbersOnly() async throws {
        try await withFolder { folder in
            let outcome = await run([cells, "--out", folder.appending(path: "o.xlsx").path, "--format", "json"])
            let report = json(outcome)
            #expect(report["outcome"] as? String == "written" && report["anonymizationReportVersion"] as? Int == 1)
            #expect(report["kind"] as? String == "xlsx" && report["scrubOpaque"] as? Bool == false)
            #expect(report["stability"] as? String == "experimental")
            #expect((report["partsTotal"] as? Int ?? 0) > 0)
            #expect((report["l1"] as? [String: Any])?["passed"] as? Bool == true)
            #expect((report["auditFailures"] as? [Any])?.isEmpty == true)
            #expect(report["sizes"] is [String: Any] && report["sourceSHA256"] is String)
            let replaced = report["replaced"] as? [String: Int] ?? [:]
            #expect(Set(replaced.keys) == ["texts", "numbers", "formulas", "sheetNames", "locations"])
            #expect(replaced.values.reduce(0, +) > 0)
            #expect(Set(report.keys).isDisjoint(with: ["file", "path", "name", "key"]))
        }
    }

    // MARK: Exit 2, 4, 5

    @Test func exitCodeTwoForAFileThatIsNotAWorkbook() async throws {
        try await withFolder { folder in
            let text = folder.appending(path: "text.xlsx")
            try Data("not a workbook".utf8).write(to: text)
            let target = folder.appending(path: "o.xlsx")
            for missing in [text.path, folder.appending(path: "none.xlsx").path] {
                let outcome = await run([missing, "--out", target.path, "--format", "json"])
                #expect(outcome.exitCode == 2)
                #expect(json(outcome)["outcome"] as? String == "rejected")
                #expect(outcome.errors.count == 1)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test(arguments: [
        ("neg_xlsb.xlsb", "unsupportedFormat"), ("neg_vba.xlsm", "opaqueContent"),
        ("neg_vml_unparseable.xlsx", "opaqueContent"),
    ])
    func exitCodeFourWhenTheCopyCannotBeMade(name: String, code: String) async throws {
        try await withFolder { folder in
            let target = folder.appending(path: "o.\(URL(filePath: name).pathExtension)")
            let outcome = await run([fixture("F-07/\(name)").path, "--out", target.path, "--format", "json"])
            #expect(outcome.exitCode == 4)
            let report = json(outcome)
            #expect(report["outcome"] as? String == "blocked")
            #expect((report["refusal"] as? [String: Any])?["code"] as? String == code)
            #expect(report["replaced"] == nil)
            #expect(
                outcome.errors.first?.hasPrefix("xlopt: ") == true && outcome.errors.first?.contains("cli.") == false)
            #expect(names(in: folder).isEmpty)
            for marker in markers(of: name) { #expect(!output(outcome).contains(marker)) }
        }
    }

    @Test func exitCodeFourForXMLThatIsNotUTF8() async throws {
        try await withFolder { folder in
            let outcome = await run(
                [
                    fixture("F-07/neg_utf16.xlsx").path, "--out", folder.appending(path: "o.xlsx").path, "--format",
                    "json",
                ])
            #expect(outcome.exitCode == 4)
            #expect(json(outcome)["outcome"] as? String == "blocked")
            #expect(names(in: folder).isEmpty)
        }
    }

    @Test(arguments: ["neg_vba.xlsm", "neg_vml_unparseable.xlsx"])
    func scrubOpaqueTurnsTheRefusalIntoACopy(name: String) async throws {
        try await withFolder { folder in
            let target = folder.appending(path: "o.\(URL(filePath: name).pathExtension)")
            let outcome = await run(
                [fixture("F-07/\(name)").path, "--out", target.path, "--scrub-opaque", "--format", "json"])
            #expect(outcome.exitCode == 0)
            #expect(json(outcome)["scrubOpaque"] as? Bool == true)
            #expect(bytes(target) != nil)
            for marker in markers(of: name) { #expect(!output(outcome).contains(marker)) }
        }
    }

    @Test func aSignedBookNeedsTheConfirmation() async throws {
        try await withFolder { folder in
            let target = folder.appending(path: "o.xlsx")
            let plain = await run([signed, "--out", target.path, "--scrub-opaque", "--format", "json"])
            #expect(plain.exitCode == 5)
            #expect(json(plain)["outcome"] as? String == "confirmationRequired")
            #expect(plain.errors.first?.contains("--confirm signedPackage") == true)
            #expect(names(in: folder).isEmpty)
            // the confirmation alone: the signature is opaque content, which is refused without --scrub-opaque
            let confirmed = await run([signed, "--out", target.path, "--confirm", "signedPackage", "--format", "json"])
            #expect(confirmed.exitCode == 4)
            #expect((json(confirmed)["refusal"] as? [String: Any])?["code"] as? String == "opaqueContent")
            #expect(names(in: folder).isEmpty)
            let both = await run(
                [signed, "--out", target.path, "--confirm", "signedPackage", "--scrub-opaque", "--format", "json"])
            #expect(both.exitCode == 0)
            #expect(bytes(target) != nil)
        }
    }

    // MARK: Exit 73

    @Test func exitCodeSeventyThreeWhenTheTargetIsTheSource() async throws {
        try await withFolder { folder in
            let source = try copy(cells, to: folder)
            let before = bytes(source)
            let hardLink = folder.appending(path: "hard.xlsx")
            let symbolic = folder.appending(path: "symbolic.xlsx")
            #expect(link(source.path, hardLink.path) == 0)
            try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: source)
            for target in [source, hardLink, symbolic] {
                for extra in [[], ["--overwrite"]] {
                    let outcome = await run([source.path, "--out", target.path] + extra)
                    #expect(outcome.exitCode == 73, "\(target.lastPathComponent) \(extra)")
                    #expect(outcome.errors.count == 1)
                }
            }
            #expect(bytes(source) == before)
            #expect(names(in: folder) == ["hard.xlsx", "source.xlsx", "symbolic.xlsx"])
        }
    }

    @Test func anExistingTargetIsRefusedUnlessOverwrite() async throws {
        try await withFolder { folder in
            let target = folder.appending(path: "o.xlsx")
            try Data("mine".utf8).write(to: target)
            let refused = await run([cells, "--out", target.path])
            #expect(refused.exitCode == 73 && refused.errors.first?.contains("--overwrite") == true)
            #expect(bytes(target) == Data("mine".utf8))
            let replaced = await run([cells, "--out", target.path, "--overwrite"])
            #expect(replaced.exitCode == 0)
            #expect(bytes(target) != Data("mine".utf8))
            #expect(names(in: folder) == ["o.xlsx"])
        }
    }

    @Test func theKeyFileAndTheReportAreNeverTheTarget() async throws {
        try await withFolder { folder in
            let source = try copy(cells, to: folder)
            let key = try keyFile(in: folder)
            let target = folder.appending(path: "o.xlsx")
            let onKey = await run([source.path, "--out", key.path, "--key-file", key.path, "--overwrite"])
            #expect(onKey.exitCode == 73)
            #expect(bytes(key) == Data(repeating: 7, count: 32))
            let reportOnSource = await run([source.path, "--out", target.path, "--report", source.path])
            #expect(reportOnSource.exitCode == 73)
            let reportOnCopy = await run([source.path, "--out", target.path, "--report", target.path])
            #expect(reportOnCopy.exitCode == 73)
            let folderAsTarget = await run([source.path, "--out", folder.path, "--overwrite"])
            #expect(folderAsTarget.exitCode == 73)
            #expect(names(in: folder) == ["anonymize.key", "source.xlsx"])
        }
    }

    // MARK: Exit 130

    @Test func exitCodeOneThirtyForACancelledRun() async throws {
        try await withFolder { folder in
            let target = folder.appending(path: "o.xlsx")
            let work = Task { await run([cells, "--out", target.path]) }
            work.cancel()
            let outcome = await work.value
            #expect(outcome.exitCode == 130)
            #expect(outcome.output.isEmpty)
            #expect(names(in: folder).isEmpty)
        }
    }

    // MARK: The failures of the write (6, 70, …)

    private func command(
        _ options: AnonymizeArguments, language: ReportLanguage = .en,
        failing error: ExecutionError
    ) -> AnonymizeCommand {
        AnonymizeCommand(
            options: options, messages: Messages(language), diagnostics: { _ in },
            rewrite: { _, _, _ throws(ExecutionError) in throw error })
    }

    /// Every case of `ExecutionError` has a code (design 2.2, section 7; ADR-0011).
    @Test(
        arguments: [
            (ExecutionError.blocked([.crcMismatchInSource]), Int32(4)),
            (.confirmationMissing([.signedPackage]), 5),
            (.plan(.blocked([.addIn])), 70),
            (.targetIsSource, 73), (.targetExists, 73), (.targetNotRegularFile, 73),
            (.diskFull(needed: 10, available: 1), 73), (.io(errno: 5), 73),
            (.sourceChanged, 70),
            (.cancelled, 130),
            (.sourceNotWritable, 4),
            (.partNotInSource(.contentTypes), 70),
            (.sourcePartUnreadable(.contentTypes), 70),
            (.partOverReadLimit(.contentTypes), 70),
            (.replacementDirectoryUnavailable, 73),
            (.unwritable(reason: "x"), 70),
            (.rewriteLengthChanged(.contentTypes), 70),
            (.rewriteFailed(.contentTypes, .textTooLong(tag: 3)), 4),
            (.rewriteFailed(.contentTypes, .unparseable), 4),
            (.rewriteFailed(.contentTypes, .unsupportedEncoding), 4),
            (.rewriteFailed(.contentTypes, .desync(tag: 3)), 70),
            (.rewriteFailed(.contentTypes, .cancelled), 130),
            (.auditFailed([RewriteAuditFailure(code: "residue", part: .contentTypes, count: 2)]), 6),
            (
                .validationFailed(
                    L1Report(
                        failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 3, duration: Fixed1(rounding: 0))),
                6
            ),
        ] as [(ExecutionError, Int32)])
    func everyExecutionErrorHasACode(error: ExecutionError, code: Int32) async throws {
        try await withFolder { folder in
            for language in ReportLanguage.allCases {
                let arguments = AnonymizeArguments(file: cells, out: folder.appending(path: "o.xlsx").path)
                let outcome = await command(arguments, language: language, failing: error).run()
                #expect(outcome.exitCode == code, "\(error)")
                #expect(
                    outcome.errors.allSatisfy { !$0.contains("cli.") && !$0.contains("md.") && $0.hasPrefix("xlopt: ") }
                )
                #expect(!outcome.errors.isEmpty)
                #expect(names(in: folder).isEmpty)
            }
        }
    }

    @Test func aFailedAuditGivesAReportWithCountsOnly() async throws {
        try await withFolder { folder in
            var arguments = AnonymizeArguments(file: cells, out: folder.appending(path: "o.xlsx").path)
            arguments.format = .json
            let failure = RewriteAuditFailure(
                code: "residue", part: PartName(rawValue: "/xl/sharedStrings.xml"), count: 3)
            let outcome = await command(arguments, failing: .auditFailed([failure])).run()
            #expect(outcome.exitCode == 6)
            let report = json(outcome)
            #expect(report["outcome"] as? String == "validationFailed")
            let failures = report["auditFailures"] as? [[String: Any]] ?? []
            #expect(
                failures.count == 1 && failures[0]["code"] as? String == "residue" && failures[0]["count"] as? Int == 3)
            #expect(outcome.errors.first?.contains("residue") == true)
            #expect(sha(report["sourceSHA256"]) == nil)
            for marker in markers(of: "pos_cells.xlsx") { #expect(!output(outcome).contains(marker)) }
        }
    }

    private func sha(_ value: Any?) -> String? { value as? String }

    @Test func theCopyKeepsTheExtensionOfTheSource() async throws {
        try await withFolder { folder in
            let source = fixture("F-07/pos_cells.xlsx").path
            for name in ["o.xlsm", "o"] {
                let out = folder.appending(path: name)
                let refused = await run([source, "--out", out.path, "--overwrite"])
                #expect(refused.exitCode == 73 && refused.errors.first?.contains("must end with .xlsx") == true)
                #expect(!FileManager.default.fileExists(atPath: out.path))
            }
            #expect(await run([source, "--out", folder.appending(path: "o.XLSX").path]).exitCode == 0)
        }
    }

    @Test func aReportInMarkdownForARefusalNamesThePartsAndTheWayOut() async throws {
        try await withFolder { folder in
            let outcome = await run(
                [fixture("F-07/neg_vba.xlsm").path, "--out", folder.appending(path: "o.xlsm").path, "--lang", "ru"])
            #expect(outcome.exitCode == 4)
            #expect(output(outcome).contains("--scrub-opaque"))
            #expect(output(outcome).contains("vbaProject.bin"))
            #expect(outcome.errors.contains { $0.contains("vbaProject.bin") })
        }
    }

    // MARK: Network

    @Test func theSourcesHaveNoNetworkAPI() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let words = ["URLSession", "CFNetwork", "NSURLConnection", "import Network"]
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for word in words { #expect(!text.contains(word), "\(url.lastPathComponent) \(word)") }
        }
    }
}
