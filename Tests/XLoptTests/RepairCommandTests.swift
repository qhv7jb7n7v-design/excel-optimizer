import Darwin
import Foundation
import Synchronization
import Testing
import XLCore
import XLModules
import XLPackage
import XLReport

@testable import xlopt

// `xlopt repair` (design 7.1, T18): the list that writes nothing, the consents, every exit code, the names of the
// sheets, the copy that has no cause left, and the signals, which leave neither the corrected file nor the copy.

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/\(path)")
        .path
}

private let twoCauses = fixture("REPAIR-001/pos_two_causes.xlsx")
private let longNames = fixture("REPAIR-001/pos_sheet_name_taken.xlsx")
private let longText = fixture("REPAIR-001/pos_long_text_two_cells.xlsx")
private let oneLeft = fixture("REPAIR-001/neg_one_cause_left.xlsx")
private let sound = fixture("PKG-003/pos_calcchain.xlsx")

private func run(_ arguments: [String], locale: String = "en_US.UTF-8") async -> Outcome {
    await CommandLineInterface.run(arguments: ["repair"] + arguments, environment: ["LANG": locale])
}

private func text(_ outcome: Outcome) -> String { String(decoding: outcome.output, as: UTF8.self) }

private func json(_ outcome: Outcome) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: outcome.output) as? [String: Any]) ?? [:]
}

private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-repair-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func names(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["<unreadable>"]).sorted()
}

private func codes(_ url: URL) async -> [AuditFailure] {
    await RepairCommand.audit.audit(
        await preflight(url, limits: ReadLimits(), log: SilentOrVerbose(verbose: false, write: { _ in })))
}

@Suite struct RepairCommandTests {
    // MARK: The list

    @Test func withoutConsentItOnlyShows() async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "Book.xlsx")
            try FileManager.default.copyItem(atPath: twoCauses, toPath: source.path)
            let outcome = await run([source.path])
            #expect(outcome.exitCode == 0 && outcome.errors.isEmpty)
            #expect(names(in: folder) == ["Book.xlsx"])
            let shown = text(outcome)
            #expect(shown.hasPrefix("Excel may not open this workbook\n"))
            #expect(shown.contains("[record] Fix errors in how the file was written: 1"))
            #expect(shown.contains("  - Name “Value”. Before: "))
            #expect(shown.hasSuffix("accept the whole list: --accept record,lost\n"))
            let russian = text(await run([source.path], locale: "ru_RU.UTF-8"))
            #expect(russian.contains("[lost] Исправить места, где что-то уже пропало: 1"))
        }
    }

    /// A name gets a line for every sheet: the terminal shows ten of them and their number, `--list` has them all.
    @Test func aLineForEverySheetIsCutOnlyOnTheScreen() async throws {
        let gate = await preflight(
            URL(filePath: twoCauses), limits: ReadLimits(), log: SilentOrVerbose(verbose: false, write: { _ in }))
        func shown(_ count: Int, _ kind: FixKind = .nameWithoutSheet) throws -> (fix: ContentFix, lines: [String]) {
            let after = (1...count).map { "Sheet\($0)!$B$2" }.joined(separator: "\n")
            let fix = ContentFix(
                id: FixID(kind, 0), place: .workbook, before: SensitiveText(value: "$B$2", sensitivity: .content),
                after: SensitiveText(value: after, sensitivity: .content),
                loss: kind == .longText ? .noticeable : .none, edits: [])
            let lines = RepairWords(messages: Messages(.en)).list(
                ContentProposal(fixes: [fix]), try ContentConsent.group([fix]), of: gate)
            return (fix, lines.joined(separator: "\n").components(separatedBy: "\n"))
        }
        let many = try shown(12)
        #expect(many.lines.suffix(3) == ["      Sheet9!$B$2", "      Sheet10!$B$2", "      \u{2026} (12)"])
        #expect(!many.lines.contains { $0.contains("Sheet11") })
        #expect(try shown(10).lines.last == "      Sheet10!$B$2")
        #expect(try shown(1).lines.last?.hasSuffix("After: Sheet1!$B$2") == true)
        // the text of a cell has lines of its own: only its length is told
        #expect(try shown(12, .longText).lines.last?.contains("The first characters: ") == true)
        #expect(ContentListRow(many.fix).after?.hasSuffix("\nSheet11!$B$2\nSheet12!$B$2") == true)
    }

    @Test func theListAsJSONHasNoTextsOfTheWorkbook() async throws {
        let outcome = await run([longText, "--json"])
        let listing = json(outcome)
        #expect(outcome.exitCode == 0 && listing["outcome"] as? String == "offered")
        #expect(listing["missing"] as? [String] == ["long-text"])
        #expect((listing["groups"] as? [[String: Any]])?.first?["consent"] as? String == "long-text")
        #expect(outcome.output.count < 5_000)
    }

    @Test func aSoundWorkbookNeedsNoRepair() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx")
            let outcome = await run([sound, "--accept", "all", "--out", out.path])
            #expect(outcome.exitCode == 0 && names(in: folder).isEmpty)
            #expect(text(outcome).hasPrefix("We found no reason why Excel would not open this workbook."))
        }
    }

    // MARK: The copy

    @Test func theCopyIsNextToTheWorkbookAndHasNoCauseLeft() async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "Book.xlsx")
            try FileManager.default.copyItem(atPath: twoCauses, toPath: source.path)
            let before = try Data(contentsOf: source)
            let outcome = await run([source.path, "--accept", "record", "--accept=lost"])
            let copy = folder.appending(path: "Book (fixed).xlsx")
            #expect(outcome.exitCode == 0)
            #expect(outcome.errors == ["xlopt: the copy is written: \(copy.path)"])
            #expect(names(in: folder) == ["Book (fixed).xlsx", "Book.xlsx"])
            #expect(try Data(contentsOf: source) == before)
            #expect(await codes(copy).isEmpty)
            #expect(await !codes(source).isEmpty)
            #expect(text(outcome).contains("`PKG-001`"))
            // the name is taken now
            #expect(await run([source.path, "--accept", "all"]).exitCode == 73)
            #expect(await run([source.path, "--accept", "all", "--overwrite"]).exitCode == 0)
        }
    }

    @Test func withoutTheOperationsNothingButTheFixesChanges() async throws {
        try await withFolder { folder in
            let (small, plain) = (folder.appending(path: "a.xlsx"), folder.appending(path: "b.xlsx"))
            let optimized = await run([twoCauses, "--accept", "all", "--out", small.path, "--json"])
            let only = await run([twoCauses, "--accept", "all", "--out", plain.path, "--no-optimize", "--json"])
            #expect(optimized.exitCode == 0 && only.exitCode == 0 && only.errors.isEmpty)
            func selected(_ outcome: Outcome) -> [String]? {
                (json(outcome)["optimization"] as? [String: Any])?["selected"] as? [String]
            }
            #expect(selected(optimized)?.contains("PKG-001") == true)
            #expect(selected(only) == [])
            let sizes = try #require(json(only)["sizes"] as? [String: Any])
            #expect(sizes["copy"] as? Int == (try Data(contentsOf: plain)).count)
            #expect(await codes(plain).isEmpty)
        }
    }

    @Test func theListOfChangesIsAFileOfItsOwn() async throws {
        try await withFolder { folder in
            let list = folder.appending(path: "list.csv")
            #expect(await run([twoCauses, "--list", list.path]).exitCode == 0)
            func content() throws -> String { String(decoding: try Data(contentsOf: list).dropFirst(3), as: UTF8.self) }
            let shown = try content()
            #expect(shown.hasPrefix("\"Place\",\"Before\",\"After\",\"What is lost\"\r\n"))
            #expect(shown.split(separator: "\r\n").count == 3)
            let out = folder.appending(path: "out.xlsx")
            let arguments = [twoCauses, "--accept", "all", "--out", out.path, "--list", list.path]
            let refused = await run(arguments)
            #expect(refused.exitCode == 73 && names(in: folder) == ["list.csv"])
            #expect(await run(arguments + ["--overwrite", "--lang", "ru"]).exitCode == 0)
            #expect(try content().hasPrefix("\"Место\";\"Было\";"))
            let same = await run([twoCauses, "--accept", "all", "--out", out.path, "--list", out.path, "--overwrite"])
            #expect(same.errors == ["xlopt: --list points to the workbook that the command writes"])
            #expect(await run([twoCauses, "--list", twoCauses, "--overwrite"]).exitCode == 73)
        }
    }

    // MARK: Consent

    @Test func everyConsequenceHasToBeAccepted() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx").path
            let some = await run([twoCauses, "--accept", "record", "--out", out])
            #expect(some.exitCode == 5)
            #expect(
                some.errors == [
                    "xlopt: not accepted, add --accept lost: Fix places where something is already gone",
                    "xlopt: if you agree, run: xlopt repair --accept lost \(twoCauses) --accept record --out \(out)",
                ])
            // a place for the copy is no consent
            let none = await run([twoCauses, "--out", out, "--json"])
            #expect(none.exitCode == 5 && none.errors.count == 3)
            #expect(json(none)["outcome"] as? String == "consentRequired")
            #expect(names(in: folder).isEmpty)
        }
    }

    /// `all` is one checkbox for everything, and a loss of formulas or data needs its own (ADR-0015).
    @Test func allDoesNotAcceptALoss() async throws {
        try await withFolder { folder in
            for (name, kind) in [
                ("pos_long_text_two_cells", "long-text"), ("pos_header_code_at_255", "header"),
                ("pos_not_number_words", "not-number"), ("pos_floor_three", "rounding"),
                ("pos_bad_address_value", "address"),
            ] {
                let source = folder.appending(path: "It's \(name).xlsx").path
                try FileManager.default.copyItem(atPath: fixture("REPAIR-001/\(name).xlsx"), toPath: source)
                let before = names(in: folder)
                let out = folder.appending(path: "\(name).xlsx").path
                let refused = await run([source, "--accept", "all", "--out", out])
                #expect(refused.exitCode == 5 && names(in: folder) == before, "\(name)")
                #expect(text(refused).contains("[\(kind)] "), "\(name)")
                #expect(refused.errors.first?.contains("“all” does not accept the loss") == true, "\(name)")
                let quoted = "'" + source.replacingOccurrences(of: "'", with: "'\\''") + "'"
                let command = "xlopt repair --accept \(kind) \(quoted) --accept all --out \(out)"
                #expect(refused.errors.last == "xlopt: if you agree, run: " + command, "\(name)")
                let named = await run(["--accept", kind, source, "--accept", "all", "--out", out])
                #expect(named.exitCode == 0, "\(name)")
            }
        }
    }

    @Test func theSuggestedCommandKeepsWhatWasTyped() throws {
        func command(_ arguments: [String]) throws -> String? {
            guard case .run(let options) = try ArgumentParser.repair(arguments) else { return nil }
            return options.command(accepting: [.longText], confirming: [.signedPackage])
        }
        #expect(
            try command(["--confirm", "signedPackage", "--", "-a b.xlsx"])
                == "xlopt repair --accept long-text --confirm signedPackage --confirm signedPackage -- '-a b.xlsx'")
        #expect(try command(["a\nb.xlsx"]) == nil)
    }

    /// The list shows the length of a long text, not the text.
    @Test func aLongTextIsSavedWithTheList() async {
        for (language, promise) in [("en", "shown below"), ("ru", "ниже")] {
            for name in ["pos_long_text_two_cells", "pos_header_code_at_255"] {
                let shown = text(await run([fixture("REPAIR-001/\(name).xlsx"), "--lang", language]))
                #expect(shown.contains("--list") && !shown.contains(promise), "\(name) \(language)")
            }
        }
    }

    @Test func aCauseThatStaysMeansNoCopy() async throws {
        try await withFolder { folder in
            let out = folder.appending(path: "out.xlsx").path
            let outcome = await run([oneLeft, "--accept", "all", "--out", out])
            #expect(outcome.exitCode == 4 && names(in: folder).isEmpty)
            #expect(outcome.errors == ["xlopt: the workbook cannot be repaired, nothing was written"])
            #expect(text(outcome).hasPrefix("We cannot repair this workbook\n"))
            let listing = json(await run([oneLeft, "--json"]))
            #expect(listing["outcome"] as? String == "notRepairable")
            #expect((listing["leftovers"] as? [[String: Any]])?.first?["cause"] as? String == "A-09.mergeOverlap")
        }
    }

    @Test func otherFormatsAreRefusedInWords() async throws {
        let binary = try #require(
            FileManager.default.enumerator(atPath: fixture(""))?.compactMap { $0 as? String }
                .filter { $0.hasSuffix(".xlsb") }.sorted().first)
        let outcome = await run([fixture(binary)])
        #expect([2, 4].contains(outcome.exitCode))
        #expect(outcome.errors.count == 1 && outcome.output.isEmpty)
        let missing = await run(["/no/such/file.xlsx"])
        #expect(missing.exitCode == 2)
    }

    @Test func aStrictWorkbookIsRefusedInWords() async {
        for (language, words) in [("en", "Strict Open XML format"), ("ru", "строгом формате Open XML")] {
            let outcome = await run([fixture("F-01/pos_xlsx_strict.xlsx"), "--lang", language])
            #expect(outcome.exitCode == 4 && outcome.output.isEmpty)
            #expect(outcome.errors.count == 1 && outcome.errors.first?.contains(words) == true)
        }
    }

    // MARK: Sheet names

    @Test func aSheetGetsTheNameThatWasTyped() async throws {
        try await withFolder { folder in
            let listing = await run([longNames])
            let line = try #require(text(listing).split(separator: "\n").first { $0.hasPrefix("  - Sheet “") })
            let old = String(try #require(line.split(separator: "“").last?.split(separator: "”").first))
            let out = folder.appending(path: "out.xlsx")
            let arguments = [longNames, "--accept", "all", "--out", out.path]
            let renamed = await run(arguments + ["--sheet-name", "\(old)=Plan=2026"])
            #expect(renamed.exitCode == 0)
            #expect(text(renamed).contains("new name “Plan\\=2026”") || text(renamed).contains("new name “Plan=2026”"))
            for (typed, code) in [("\(old)=", 64), ("\(old)=a/b", 64), ("No such=New", 64), ("no sign", 64)] {
                let refused = await run(arguments + ["--overwrite", "--sheet-name", typed])
                #expect(refused.exitCode == Int32(code), "\(typed)")
            }
            let twice = await run(
                arguments + ["--overwrite", "--sheet-name", "\(old)=A", "--sheet-name", "\(old)=B"])
            #expect(twice.exitCode == 64)
        }
    }

    // MARK: Arguments and words

    @Test func wrongArguments() async {
        let unknown = await run([twoCauses, "--accept", "record,everything"])
        #expect(unknown.exitCode == 64 && unknown.errors.first?.contains("everything (record, lost, ") == true)
        // the kinds of another release
        // a word of the other command: such a kind may be on the list, but here it is not
        #expect(await run([twoCauses, "--accept", "formula-to-value"]).exitCode == 5)
        #expect(await run([twoCauses, "--accept", "record,"]).exitCode == 64)
        #expect(await run([twoCauses, "--accept"]).exitCode == 64)
        #expect(await run([twoCauses, "--confirm", "no"]).exitCode == 64)
        #expect(await run([]).exitCode == 64)
        #expect(await run([twoCauses, "--out", twoCauses, "--accept", "all", "--overwrite"]).exitCode == 73)
        #expect(await run([twoCauses, "--out", "/tmp/out.xlsm", "--accept", "all"]).exitCode == 73)
    }

    @Test(arguments: ["en", "ru"]) func theHelpNamesEveryKind(language: String) async {
        let help = text(await run(["--help", "--lang", language]))
        for kind in ConsentKind.allCases {
            #expect(help.contains("\n  \(kind.rawValue) ") == RepairWords.hasText(for: kind), "\(kind.rawValue)")
        }
        #expect(help.split(separator: "\n").allSatisfy { $0.count <= 80 })
        // those that `all` leaves out have a list of their own
        let lists = help.components(separatedBy: "\n\n").filter {
            $0.contains("\n  record ") || $0.contains("\n  address ")
        }
        #expect(lists.count == 2)
        for kind in ConsentKind.allCases where RepairWords.hasText(for: kind) {
            #expect(
                lists.last?.contains("\n  \(kind.rawValue) ") == (kind.heaviestLoss.risk == .high), "\(kind.rawValue)")
        }
    }

    @Test(
        arguments: [
            ([.unreadable, .unreadable], "unchecked", "unreadable, unreadable"),
            ([.unreadable, .undeclared], "unknown", "unreadable, undeclared"),
        ] as [([ContentL2Failure.Reason], String, String)])
    func anUnreadableFileIsNotABugOfOurs(_ reasons: [ContentL2Failure.Reason], key: String, details: String) async {
        for language in ReportLanguage.allCases {
            let messages = Messages(language)
            var command = RepairCommand(
                options: RepairOptions(file: twoCauses), messages: messages, diagnostics: { _ in })
            command.makeSession = { _, _, _, _ in FailedCheck(reasons: reasons) }
            let outcome = await command.run()
            #expect(outcome.exitCode == ExitCode.validationFailed)
            #expect(
                outcome.errors == [
                    messages.error("ui.repair.failed.\(key)"), messages.error("cli.repair.error.details", [details]),
                ])
        }
    }

    @Test func aRefusalOfTheDiagnosisIsSaidInWords() {
        let failure = AuditFailure.causeRemains(FindingCode(rawValue: "A-09.longText"), count: 2)
        let command = OptimizeCommand(
            options: OptimizeOptions(file: "a.xlsx"), messages: Messages(.en), diagnostics: { _ in })
        for (failures, words) in [
            ([failure, .unreadable(nil)], "keep Excel from opening it, so nothing was written (A-09.longText)"),
            ([.unreadable(nil)], "could not be checked to the end, so there is no copy."),
        ] {
            #expect(command.messages.refused(by: failures).first?.contains(words) == true)
        }
    }
}

/// Finds what it is told to.
private struct FailedCheck: ContentRepairing {
    let reasons: [ContentL2Failure.Reason]

    func proposal(_ answers: ContentAnswers) async throws(ContentError) -> ContentProposal {
        let failures = reasons.map { ContentL2Failure(reason: $0) }
        throw .contentCheckFailed(ContentL2Report(checkedParts: 1, differences: 0, failures: failures))
    }

    func repair(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress: any RepairProgressReceiver
    ) async throws(ContentError) -> RepairedBook {
        throw .cancelled
    }

    func discard() async {}
}

// MARK: - Signals, each in a process of its own (see `InterruptTests`)

private let isWatched = Atomic(false)

private func interrupt(by number: Int32 = SIGINT) {
    while !isWatched.load(ordering: .acquiring) { sched_yield() }
    kill(getpid(), number)
    while !Task.isCancelled { sched_yield() }
}

/// Stops the second write when it has both files, once or for good.
private struct StopAtWriting: ExecutionProgress {
    let base: any ExecutionProgress
    let folder: URL
    let isTwice: Bool

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        base.report(phase, done: done, total: total)
        guard phase == .writing, done == 0 else { return }
        let files = [RepairCommand.corrected.withLock { $0 }, OutputFile.pending.withLock { $0 }].compactMap(\.self)
        let present = files.filter { FileManager.default.fileExists(atPath: $0) }
        try? Data(present.joined(separator: "\n").utf8).write(to: folder.appending(path: "files.txt"))
        interrupt()
        if isTwice {
            kill(getpid(), SIGINT)
            while true { sched_yield() }
        }
    }

    func temporaryFile(_ url: URL?) { base.temporaryFile(url) }
}

private struct StopAtFixing: RepairProgressReceiver {
    let base: any RepairProgressReceiver
    func report(_ progress: RepairProgress) {
        base.report(progress)
        if progress.phase == .checking, !Task.isCancelled { interrupt() }
    }
    func temporaryFile(_ url: URL?) { base.temporaryFile(url) }
}

/// Every phase of both writes, as one row of names.
private let phases = RepairPhase.allCases.map { "repair-\($0)" } + ExecutionPhase.allCases.map { "write-\($0)" }

/// Sends the signals at a phase, after it has told the test which folders the process has made. With two signals the
/// phase never ends: only the second one can end the process.
private struct SignalAtPhase: RepairProgressReceiver, ExecutionProgress {
    let repair: any RepairProgressReceiver
    let write: any ExecutionProgress
    let phase: String
    let signals: [Int32]
    let folder: URL

    private func reach(_ name: String) {
        guard name == phase, !Task.isCancelled else { return }
        let temporary = FileManager.default.temporaryDirectory
        let own = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        let mine = own.filter { $0.hasPrefix("sheetslim-repair-\(getpid())-") }.map {
            temporary.appending(path: $0).path
        }
        try? Data(mine.joined(separator: "\n").utf8).write(to: folder.appending(path: "folders.txt"))
        guard let first = signals.first else { return }
        interrupt(by: first)
        for number in signals.dropFirst() {
            kill(getpid(), number)
            while true { usleep(1_000) }
        }
    }

    func report(_ progress: RepairProgress) {
        repair.report(progress)
        reach("repair-\(progress.phase)")
    }
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        write.report(phase, done: done, total: total)
        reach("write-\(phase)")
    }
    func temporaryFile(_ url: URL?) {}
}

private struct RepairPart: RepairProgressReceiver {
    let base: any RepairProgressReceiver
    let stop: SignalAtPhase
    func report(_ progress: RepairProgress) { stop.report(progress) }
    func temporaryFile(_ url: URL?) { base.temporaryFile(url) }
}

private struct WritePart: ExecutionProgress {
    let base: any ExecutionProgress
    let stop: SignalAtPhase
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) { stop.report(phase, done: done, total: total) }
    func temporaryFile(_ url: URL?) { base.temporaryFile(url) }
}

private func command(_ folder: URL, adapts: Bool = false) -> RepairCommand {
    let book = adapts ? fixture("GSHEET-002/pos_prefix_same.xlsx") : twoCauses
    var options = RepairOptions(file: book, acceptsAll: true, out: folder.appending(path: "out.xlsx").path)
    options.mode = adapts ? .adapt : .repair
    return RepairCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
}

private func finish(_ command: RepairCommand) async -> Never {
    let task = Task { await command.run() }
    let sources = Interrupts.cancel(task)
    isWatched.store(true, ordering: .releasing)
    let outcome = await task.value
    Interrupts.cleanUp()
    withExtendedLifetime(sources) { exit(Interrupts.exitCode(of: outcome)) }
}

@Suite struct RepairInterruptTests {
    @Test(arguments: [false, true]) func bothFilesGo(isTwice: Bool) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(processExitsWith: .exitCode(130)) { [isTwice, path = folder.path as String] in
            let folder = URL(filePath: path)
            var command = command(folder)
            command.write = { book, selection, granted, target, progress async throws(ExecutionError) in
                try await book.optimization.execute(
                    selection, granted: granted, to: target,
                    progress: StopAtWriting(base: progress, folder: folder, isTwice: isTwice))
            }
            await finish(command)
        }
        let files = try String(contentsOf: folder.appending(path: "files.txt"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(files.count == 2)
        for file in files {
            #expect(!FileManager.default.fileExists(atPath: file), "\(file)")
        }
        let corrected = URL(filePath: files.first ?? "")
        #expect(corrected.path.contains("/sheetslim-repair-"))
        #expect(!FileManager.default.fileExists(atPath: corrected.deletingLastPathComponent().path))
        #expect(names(in: folder) == ["files.txt"])
    }

    /// The corrected workbook is a copy of somebody's data: it does not outlive the process, whichever signal ends it
    /// and whenever.
    @Test(arguments: [[SIGINT], [SIGTERM], [SIGINT, SIGINT], [SIGTERM, SIGTERM]], phases)
    func noSignalLeavesTheCorrectedWorkbook(signals: [Int32], phase: String) async throws {
        try await nothingIsLeft(signals, phase, adapts: false)
    }

    /// `xlopt adapt` cleans up after itself just as well.
    @Test(arguments: [[SIGINT], [SIGTERM, SIGTERM]], phases)
    func noSignalLeavesTheAdaptedWorkbook(signals: [Int32], phase: String) async throws {
        try await nothingIsLeft(signals, phase, adapts: true)
    }

    private func nothingIsLeft(_ signals: [Int32], _ phase: String, adapts: Bool) async throws {
        // the second write asks the known answer instead, and does not come to this phase
        guard phase != "write-verifyingSource" else { return }
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // the copy is there after the last phase, whatever the first signal says
        let isLate = phase == "write-committing" && signals.count == 1
        let result = await #expect(processExitsWith: .exitCode(isLate ? 0 : 128 + (signals.last ?? 0))) {
            [
                signals = signals as [Int32], phase = phase as String, path = folder.path as String,
                adapts = adapts as Bool
            ] in
            let folder = URL(filePath: path)
            @Sendable func stop(
                _ repair: any RepairProgressReceiver, _ write: any ExecutionProgress
            ) -> SignalAtPhase {
                SignalAtPhase(repair: repair, write: write, phase: phase, signals: signals, folder: folder)
            }
            var command = command(folder, adapts: adapts)
            command.repairProgress = { RepairPart(base: $0, stop: stop($0, NoExecutionProgress())) }
            command.write = { book, selection, granted, target, progress async throws(ExecutionError) in
                try await book.optimization.execute(
                    selection, granted: granted, to: target,
                    progress: WritePart(base: progress, stop: stop(NoRepairProgress(), progress)))
            }
            await finish(command)
        }
        #expect(result != nil)
        let folders = try String(contentsOf: folder.appending(path: "folders.txt"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(folders.count == 1)
        for made in folders { #expect(!FileManager.default.fileExists(atPath: made), "\(made)") }
        #expect(names(in: folder) == ["folders.txt"] + (isLate ? ["out.xlsx"] : []))
    }

    @Test func aSignalDuringTheRepairLeavesNothing() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(processExitsWith: .exitCode(130)) { [path = folder.path as String] in
            var command = command(URL(filePath: path))
            command.repairProgress = { StopAtFixing(base: $0) }
            await finish(command)
        }
        #expect(names(in: folder).isEmpty)
    }
}
