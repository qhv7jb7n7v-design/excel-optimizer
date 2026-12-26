import Darwin
import Foundation
import Synchronization
import XLModules
import XLPackage
import XLReport

struct RepairOptions: Equatable {
    /// `xlopt repair` or `xlopt adapt`.
    var mode = ContentMode.repair
    var file: String
    /// The checkboxes the person ticks; `acceptsAll`: every one that takes neither a formula nor data. The others are
    /// HIGH, and only their own word accepts them (ADR-0015).
    var accept: [ConsentKind] = []
    var acceptsAll = false
    /// "Old=New", as typed.
    var sheetNames: [String] = []
    var confirm: [WriteConfirmation] = []
    var optimizes = true
    var out: String?
    var list: String?
    var overwrite = false
    var json = false
    var verbose = false
    /// As typed, for the command that a refusal suggests.
    var arguments: [String] = []

    /// Without a word of consent and without a place for the copy the command only shows.
    var writes: Bool { !accept.isEmpty || acceptsAll || out != nil }

    func accepts(_ kind: ConsentKind) -> Bool {
        accept.contains(kind) || (acceptsAll && kind.heaviestLoss.risk != .high)
    }

    /// The typed command with what it lacks; first, because a "--" may end the options. nil: it has characters that a
    /// terminal would not show as they are.
    func command(accepting kinds: [ConsentKind], confirming confirmations: [WriteConfirmation]) -> String? {
        var words = ["xlopt", mode.rawValue]
        if !kinds.isEmpty { words += ["--accept", kinds.map(\.rawValue).joined(separator: ",")] }
        if !confirmations.isEmpty { words += ["--confirm", confirmations.map(\.rawValue).joined(separator: ",")] }
        let command = (words + arguments.map(Self.quoted)).joined(separator: " ")
        return TextSafety.line(command) == command ? command : nil
    }

    private static func quoted(_ word: String) -> String {
        let isPlain = word.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"):
                true
            default: "-_./,:+@%".utf8.contains(byte)
            }
        }
        return isPlain && !word.isEmpty ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum RepairInvocation: Equatable {
    case help
    case run(RepairOptions)
}

extension ArgumentParser {
    static func repair(
        _ arguments: [String], mode: ContentMode = .repair
    ) throws(UsageError) -> RepairInvocation {
        let scanned = try scan(
            arguments, valued: ["--out", "--list", "--lang"],
            flags: ["--no-optimize", "--overwrite", "--json", "--verbose", "--help", "-h"],
            repeatable: mode == .repair ? ["--accept", "--confirm", "--sheet-name"] : ["--accept", "--confirm"])
        _ = try reportFormat(scanned)
        var accept: [ConsentKind] = []
        var acceptsAll = false
        for name in try list("--accept", in: scanned) {
            if name == "all" {
                acceptsAll = true
            } else if let kind = ConsentKind(rawValue: name), RepairWords.hasText(for: kind, mode) {
                accept.append(kind)
            } else {
                let names = ConsentKind.allCases.filter { RepairWords.hasText(for: $0, mode) }.map(\.rawValue) + ["all"]
                throw UsageError("cli.repair.error.unknownAccept", name, names.joined(separator: ", "))
            }
        }
        var confirmations: [WriteConfirmation] = []
        for name in try list("--confirm", in: scanned) {
            guard let known = WriteConfirmation(rawValue: name) else {
                let names = WriteConfirmation.allCases.map(\.rawValue).joined(separator: ", ")
                throw UsageError("cli.error.unknownConfirmation", name, names)
            }
            confirmations.append(known)
        }
        if scanned.seen.contains("--help") { return .help }

        guard let file = scanned.files.first, !file.isEmpty else { throw UsageError("cli.error.missingFile") }
        if scanned.files.count > 1 { throw UsageError("cli.error.extraArgument", scanned.files[1]) }
        let options = RepairOptions(
            mode: mode, file: file, accept: accept, acceptsAll: acceptsAll,
            sheetNames: scanned.repeated["--sheet-name"] ?? [],
            confirm: confirmations, optimizes: !scanned.seen.contains("--no-optimize"), out: scanned.values["--out"],
            list: scanned.values["--list"], overwrite: scanned.seen.contains("--overwrite"),
            json: scanned.seen.contains("--json"), verbose: scanned.seen.contains("--verbose"),
            arguments: arguments)
        return .run(options)
    }
}

/// `xlopt repair` (design 7.1, T18). Without `--accept` it says what would change and what is lost, and writes nothing.
/// With it: the corrected file, checked, in a temporary folder; the copy made of it, smaller, in its place. The exit
/// codes are those of `optimize`; 4 also when a cause stays, because then there is no copy at all.
///
/// `xlopt adapt` is the same for a workbook of Google Sheets, with another module and other words.
struct RepairCommand {
    let options: RepairOptions
    let messages: Messages
    let diagnostics: @Sendable (String) -> Void

    /// Tests hand in stubs, and interrupt the writes.
    var makeSession:
        @Sendable (PreflightResult, URL, any ContentFixer, any ResultAudit) throws(ContentError)
            -> any ContentRepairing = { source, url, fixer, audit throws(ContentError) in
                try RepairSession(
                    source: source, sourceURL: url, fixer: fixer, optimizers: ModuleCatalog.optimizers05, audit: audit,
                    measures: false)
            }
    var repairProgress: @Sendable (any RepairProgressReceiver) -> any RepairProgressReceiver = { $0 }
    var write:
        @Sendable (RepairedBook, Set<OpportunityID>, Set<WriteConfirmation>, OutputDestination, any ExecutionProgress)
            async throws(ExecutionError) -> ExecutionReport = {
                book, selection, granted, target, progress async throws(ExecutionError) in
                try await book.optimization.execute(selection, granted: granted, to: target, progress: progress)
            }

    /// The causes of the topic "the workbook may not open in Excel".
    static let audit = OpeningAudit { ProblemCatalog.topic(of: $0) == .opening }
    static let google = FindingCode(rawValue: "GSHEET-001.mayNotOpen")
    /// Those that `xlopt adapt` takes away, as far as the formulas stand in cells: others write `ROUND(A1)` and
    /// `CEILING(A1)` too. What is left of them the diagnosis of the copy finds.
    private static let ofGoogle: Set = [
        google, FindingCode(rawValue: "A-09.missingArgument"), FindingCode(rawValue: "A-09.argumentCount"),
    ]

    /// The corrected file while it exists; for the handler of a second SIGINT, which removes the copy being made too
    /// (`OutputFile.pending`).
    static let corrected = Mutex<String?>(nil)

    /// Runs on the queue of the signals, just before the process ends.
    static func removeCorrectedFile() {
        corrected.withLock { path in
            guard let path else { return }
            _ = unlink(path)
            // the folder of the file and that of the process; `rmdir` leaves one that is not empty
            var folder = URL(filePath: path).deletingLastPathComponent()
            for _ in 0..<2 {
                guard folder.path.contains("/sheetslim-repair-") else { return }
                _ = rmdir(folder.path)
                folder.deleteLastPathComponent()
            }
        }
    }

    private var words: RepairWords { RepairWords(messages: messages, mode: options.mode) }

    /// Where the copy goes: `--out`, or next to the workbook as "Book (fixed).xlsx", the name the app offers.
    private var target: String {
        if let out = options.out { return out }
        let source = URL(filePath: options.file)
        let name = messages.localizer.string(
            "ui.repair.copyName", [.literal(source.deletingPathExtension().lastPathComponent)])
        let folder = source.deletingLastPathComponent().appending(path: name)
        return source.pathExtension.isEmpty ? folder.path : folder.appendingPathExtension(source.pathExtension).path
    }

    /// The words of `xlopt adapt` where it says something else.
    private func key(_ name: String) -> String { RepairWords.commandKey(name, options.mode) }

    // MARK: The run

    func run() async -> Outcome {
        let target = target
        let copy = OutputFile(
            path: target, input: options.file, keyFile: nil, keepsExtension: true, overwrite: options.overwrite)
        let list = options.list.map {
            OutputFile(
                path: $0, input: options.file, keyFile: nil, workbook: options.writes ? target : nil,
                overwrite: options.overwrite)
        }
        // refused before any work; `Executor` and `OutputFile.write` check once more before the rename
        if options.writes {
            do throws(OutputFile.Refusal) { try copy.check() } catch {
                return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, of: "--out", target)])
            }
        }
        do throws(OutputFile.Refusal) { try list?.check() } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, of: "--list", options.list ?? "")])
        }

        let gate = await preflight(
            URL(filePath: options.file), limits: ReadLimits(),
            log: SilentOrVerbose(verbose: options.verbose, write: diagnostics))
        if Task.isCancelled { return interrupted }
        guard gate.policy.canAnalyze else {
            let word = messages.text("md.verdict.\(gate.policy.displayVerdict.rawValue)")
            return Outcome(exitCode: ExitCode.rejected, errors: [messages.error(key("error.rejected"), [word])])
        }
        if gate.format.kind == .xlsb {
            return Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.binary"))])
        }
        let session: any ContentRepairing
        do throws(ContentError) {
            session = try makeSession(
                gate, URL(filePath: options.file), options.mode == .adapt ? GoogleContentFixer() : RepairFixer(),
                Self.audit)
        } catch {
            return failed(error, gate)
        }
        let outcome = await run(session, gate, to: target, list: list)
        // also after a signal: the corrected file does not outlive the command
        await session.discard()
        return outcome
    }

    private func run(
        _ session: any ContentRepairing, _ gate: PreflightResult, to target: String, list: OutputFile?
    ) async -> Outcome {
        let answers: ContentAnswers
        let proposal: ContentProposal
        let consents: [ContentConsent]
        do throws(ContentError) {
            let suggested = try await session.proposal(ContentAnswers())
            if options.sheetNames.isEmpty {
                (answers, proposal) = (ContentAnswers(), suggested)
            } else {
                do throws(UsageError) { answers = try self.answers(for: suggested) } catch {
                    return messages.usageError(error, help: "cli.usage.repair")
                }
                do throws(ContentError) { proposal = try await session.proposal(answers) } catch {
                    guard case .invalidSheetName(let sheet, let problem) = error else { throw error }
                    let old = Self.renamed(in: suggested).first { $0.sheet == sheet }?.old ?? ""
                    return Outcome(
                        exitCode: ExitCode.usage,
                        errors: [messages.error("cli.repair.error.sheetName", [old, words.problem(problem)])])
                }
            }
            consents = try proposal.consents()
        } catch {
            return failed(error, gate)
        }
        if Task.isCancelled { return interrupted }

        if options.mode == .adapt {
            // a cause that is none of Google stays in the copy, and then there is none
            let isNothing = proposal.fixes.isEmpty && proposal.leftovers.isEmpty
            let causes = await Self.audit.examine(gate).causes.map(\.code)
                .filter { isNothing || !Self.ofGoogle.contains($0) }
            if Task.isCancelled { return interrupted }
            if !causes.isEmpty {
                let codes = Set(causes.map(\.rawValue)).sorted().joined(separator: ", ")
                return show(
                    RepairListing(.notRepairable, gate, proposal, otherCauses: causes),
                    [messages.text("cli.adapt.otherCauses", [codes])],
                    Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.notRepairable"))]))
            }
        }

        // 1. Nothing can be written
        let isBlocked = !proposal.leftovers.isEmpty || proposal.hasTooManyEdits
        if isBlocked || proposal.fixes.isEmpty {
            // the causes in the words of "Problems"; with an empty list also a second opinion on it
            let (causes, failures) = await Self.audit.examine(gate)
            if Task.isCancelled { return interrupted }
            if isBlocked || !failures.isEmpty {
                return blocked(gate, proposal, consents, causes, failures)
            }
            let listing = RepairListing(.nothingToFix, gate, proposal)
            return show(
                listing, [messages.text(key("nothing"))] + words.notes(proposal), Outcome(exitCode: ExitCode.success))
        }

        // 2. Only the list, or not every consequence is accepted
        let required = gate.policy.writeConfirmations
        let missing = consents.map(\.kind).filter { !options.accepts($0) }
        let unconfirmed = required.filter { !options.confirm.contains($0) }
        if !options.writes {
            var lines = words.list(proposal, consents, of: gate) + [""]
            let accept = consents.map(\.kind.rawValue).joined(separator: ",")
            lines.append(messages.text(key("next"), [accept]))
            lines += required.map {
                messages.text("cli.repair.nextConfirm", [$0.rawValue, messages.text("md.confirmation.\($0.rawValue)")])
            }
            if let list, let refused = write(proposal, to: list) { return refused }
            return show(
                RepairListing(.offered, gate, proposal, missing: consents.map(\.kind)), lines,
                Outcome(exitCode: ExitCode.success))
        }
        if !missing.isEmpty || !unconfirmed.isEmpty {
            var errors =
                missing.map { messages.error("cli.repair.error.accept", [$0.rawValue, words.name($0)]) }
                + unconfirmed.map { confirmation in
                    messages.error(
                        "cli.optimize.error.confirmation",
                        [confirmation.rawValue, messages.text("md.confirmation.\(confirmation.rawValue)")])
                }
            if options.acceptsAll, !missing.isEmpty { errors.insert(messages.error("cli.repair.error.all"), at: 0) }
            if let command = options.command(accepting: missing, confirming: unconfirmed) {
                errors.append(messages.error("cli.repair.error.command", [command]))
            }
            return show(
                RepairListing(.consentRequired, gate, proposal, missing: missing),
                words.list(proposal, consents, of: gate),
                Outcome(exitCode: ExitCode.confirmationRequired, errors: errors))
        }

        // 3. The corrected file, then the copy
        let progress = RepairReceiver(write: diagnostics, messages: messages, verbose: options.verbose)
        let book: RepairedBook
        do throws(ContentError) {
            book = try await session.repair(
                answers, accepted: Set(consents.map(\.kind)), granted: Set(options.confirm),
                progress: repairProgress(progress))
        } catch {
            return failed(error, gate)
        }
        let offer = await book.optimization.proposals()
        if Task.isCancelled { return interrupted }
        for module in offer.failedModules {
            // the workbook is repaired all the same, only less smaller
            diagnostics(messages.error("cli.optimize.error.module", [module.rawValue]))
        }
        let selection = options.optimizes ? selection(from: offer) : []
        let executed: ExecutionReport
        do throws(ExecutionError) {
            executed = try await write(
                book, selection, Set(options.confirm),
                .sibling(URL(filePath: target), overwrite: options.overwrite),
                RepairWriteProgress(write: diagnostics, messages: messages, verbose: options.verbose))
        } catch {
            return failed(.execution(error), gate)
        }

        // the copy is there, and a signal that comes now does not undo it
        return await Task { await finish(book, offer, executed, proposal, to: target, list: list) }.value
    }

    /// Every LOW operation, and every MEDIUM one with all its confirmations given: as `optimize` without `--only`.
    private func selection(from offer: PlanProposal) -> Set<OpportunityID> {
        let granted = Set(options.confirm)
        return Set(
            offer.opportunities.filter {
                $0.selectedByDefault
                    || ($0.risk == .medium && !$0.confirmations.isEmpty && granted.isSuperset(of: $0.confirmations))
            }.map(\.id))
    }

    // MARK: After the copy

    private func finish(
        _ book: RepairedBook, _ offer: PlanProposal, _ executed: ExecutionReport, _ proposal: ContentProposal,
        to target: String, list: OutputFile?
    ) async -> Outcome {
        let copy = messages.error("cli.copyIsWritten", [target])
        var outcome = Outcome(
            exitCode: ExitCode.success,
            errors: executed.protectionLosses.map { messages.error("cli.warning.copy.\($0.rawValue)") })
        if let list, let refused = write(proposal, to: list) {
            outcome.exitCode = ExitCode.reportLost
            outcome.errors += refused.errors
        }
        do {
            let report = try ContentRepairReport(
                repair: book.report, notes: proposal.notes, copySize: executed.resultSize,
                optimization: await optimizationReport(book, offer, executed))
            let redaction = Redaction.random(profile: .userJSON)
            if options.json {
                outcome.output = try ReportExport.document(
                    report, redaction: redaction, topics: ProblemCatalog.topics)
            } else {
                let renderer = ContentRepairRenderer(language: messages.localizer.language)
                outcome.output = Data(renderer.render(report, redaction: redaction).utf8)
            }
        } catch {
            outcome.exitCode = ExitCode.reportLost
            outcome.errors.append(messages.error("cli.error.encoding"))
        }
        // also when the name is ours
        if options.out == nil || outcome.exitCode != ExitCode.success { outcome.errors.append(copy) }
        outcome.outputErrors = [messages.error("cli.error.outputFailed"), copy]
        return outcome
    }

    /// The part of the report about the operations: from the workbook the person opened to the copy.
    private func optimizationReport(
        _ book: RepairedBook, _ offer: PlanProposal, _ executed: ExecutionReport
    ) async -> OptimizationReport {
        let measured = executed.measured(from: book.report)
        let gate = book.preflight
        let selection = Set(measured.selected)
        var sheets: [RangeSheet] = []
        var findings = gate.findings + offer.findings
        // only for "was N"; the operations do not depend on it
        if let package = gate.package, let context = gate.context,
            let ranges = try? await RangeAnalyzer().analyze(package, context: context)
        {
            sheets = ranges.report.sheets
            findings += OptimizationCounts.reasons(in: ranges.findings, sheets: sheets)
        }
        let counts = OptimizationCounts.counts(of: offer.opportunities, sheets: sheets, selected: selection)
        let savings = Dictionary(measured.savings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var required = offer.confirmations
        var summary: OptimizationBook?
        if let planner = try? Planner(policy: gate.policy, opportunities: offer.opportunities),
            let plan = try? planner.plan(selection: selection), let context = gate.context
        {
            required = plan.requiredConfirmations
            summary = OptimizationBook(plan.book, waiting: optimizing.waiting(plan.book, offer.opportunities, context))
        }
        return OptimizationReport(
            xloptVersion: xloptVersion, outcome: .written, format: gate.format,
            policy: OptimizationPolicyEntry(
                verdict: gate.policy.displayVerdict, writeScope: gate.policy.writeScope,
                writeBlockers: gate.policy.writeBlockers, confirmationsRequired: required,
                confirmationsGranted: required),
            selected: measured.selected,
            opportunities: offer.opportunities.map { opportunity in
                let saving = savings[opportunity.id]
                return OptimizationEntry(
                    id: opportunity.id, risk: opportunity.risk, confirmations: opportunity.confirmations,
                    selected: selection.contains(opportunity.id), heuristic: opportunity.heuristic(with: selection),
                    estimate: nil, actual: saving?.bytes,
                    verdict: saving.map { OptimizationEntry.Verdict($0.verdict) }, counts: counts[opportunity.id])
            },
            sizes: OptimizationSizes(
                before: measured.sourceSize, after: measured.resultSize, overhead: measured.overhead),
            sourceSHA256: measured.sourceSHA256, l1: OptimizationL1(measured.l1), codecs: measured.codecs,
            parts: measured.parts,
            findings: OptimizationCounts.findings(findings, selected: selection, of: offer.opportunities),
            l2: measured.l2.map(OptimizationL2.init), book: summary)
    }

    /// `--list`: the only file with the texts of the workbook. nil: written.
    private func write(_ proposal: ContentProposal, to file: OutputFile) -> Outcome? {
        let language = messages.localizer.language
        let name = URL(filePath: options.file).lastPathComponent
        let table =
            options.mode == .adapt
            ? ContentListFile(adapting: proposal, of: name, language: language)
            : ContentListFile(proposal.fixes.map(ContentListRow.init), of: name, language: language)
        do {
            // the separator goes with the language of the report: Excel splits a CSV by the region
            try file.write(ContentListCSV.data(table, separator: language == .ru ? ";" : ","))
            return nil
        } catch is CancellationError {
            return interrupted
        } catch let refused as OutputFile.Refusal {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(refused, of: "--list", file.path)])
        } catch {
            return Outcome(
                exitCode: ExitCode.cannotCreate, errors: [messages.error("cli.repair.error.listFailed", [file.path])])
        }
    }

    // MARK: Sheet names

    /// The sheets that get a new name, with the old one.
    private static func renamed(in proposal: ContentProposal) -> [(sheet: SheetKey, old: String)] {
        proposal.fixes.compactMap { fix in
            guard case .sheetName(let sheet, _, _)? = fix.input else { return nil }
            if let before = fix.before { return (sheet, before.value) }
            return if case .sheet(_, let name) = fix.place { (sheet, name.value) } else { nil }
        }
    }

    /// "Old=New", where either name may hold a "=": the longest old name that there is wins.
    private func answers(for proposal: ContentProposal) throws(UsageError) -> ContentAnswers {
        let sheets = Self.renamed(in: proposal)
        var names: [SheetKey: String] = [:]
        for typed in options.sheetNames {
            guard typed.contains("=") else { throw UsageError("cli.repair.error.sheetNameForm", typed) }
            let match = sheets.filter { typed.hasPrefix($0.old + "=") }.max { $0.old.count < $1.old.count }
            guard let match else { throw UsageError("cli.repair.error.noSuchSheet", typed) }
            guard names[match.sheet] == nil else { throw UsageError("cli.repair.error.sheetTwice", match.old) }
            names[match.sheet] = String(typed.dropFirst(match.old.count + 1))
        }
        return ContentAnswers(sheetNames: names)
    }

    // MARK: Refusals

    private var interrupted: Outcome {
        Outcome(exitCode: ExitCode.interrupted, errors: [messages.error("cli.optimize.interrupted")])
    }

    /// For what `optimize` says too.
    private var optimizing: OptimizeCommand {
        OptimizeCommand(
            options: OptimizeOptions(file: options.file, out: target), messages: messages, diagnostics: diagnostics)
    }

    private func show(_ listing: RepairListing, _ lines: [String], _ outcome: Outcome) -> Outcome {
        var outcome = outcome
        guard options.json else {
            outcome.output = Data((lines.joined(separator: "\n") + "\n").utf8)
            return outcome
        }
        do {
            outcome.output = try ReportExport.document(listing, redaction: .random(profile: .userJSON))
        } catch {
            return Outcome(exitCode: ExitCode.software, errors: outcome.errors + [messages.error("cli.error.encoding")])
        }
        return outcome
    }

    private func blocked(
        _ gate: PreflightResult, _ proposal: ContentProposal, _ consents: [ContentConsent], _ causes: [Finding],
        _ failures: [AuditFailure]
    ) -> Outcome {
        show(
            RepairListing(.notRepairable, gate, proposal, failures: proposal.fixes.isEmpty ? failures : []),
            words.obstacles(proposal, consents, causes, failures),
            Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.notRepairable"))]))
    }

    private func failed(_ error: ContentError, _ gate: PreflightResult) -> Outcome {
        switch error {
        case .cancelled: return interrupted
        case .execution(.sourceNotWritable) where gate.format.conformance == .strict:
            return Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.strict"))])
        case .execution(.sourcePartUnreadable(let part)):
            let name = String(part.rawValue.drop { $0 == "/" })
            return Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.part"), [name])])
        case .execution(.sourceNotWritable), .execution(.blocked([])):
            let word = messages.text("md.verdict.\(gate.policy.displayVerdict.rawValue)")
            return Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.blocked"), [word])])
        case .execution(.blocked(let blockers)):
            let list = blockers.map { messages.text("md.blocker.\($0.rawValue)") }.joined(separator: "; ")
            return Outcome(exitCode: ExitCode.blocked, errors: [messages.error(key("error.blocked"), [list])])
        case .execution(let failure):
            let mapped = optimizing.mapped(failure)
            return Outcome(exitCode: mapped.code, errors: mapped.errors)
        case .auditFailed(let failures):
            return Outcome(exitCode: ExitCode.validationFailed, errors: messages.refused(by: failures))
        case .contentCheckFailed(let report):
            // the reasons and the parts for a bug report; no text of the workbook is there
            let reasons = report.failures.prefix(5).map { failure in
                let part = failure.part.map { " " + String($0.rawValue.drop { $0 == "/" }) } ?? ""
                return failure.reason.rawValue + part
            }
            return Outcome(
                exitCode: ExitCode.validationFailed,
                errors: [
                    messages.error("ui.repair.failed.unknown"),
                    messages.error("cli.repair.error.details", [reasons.joined(separator: ", ")]),
                ])
        // the list was looked through before the repair, so the rest is a bug
        case .proposalFailed, .invalidFix, .nothingToFix, .consentMissing, .confirmationMissing, .invalidSheetName,
            .notRepairable, .tooManyEdits:
            return Outcome(
                exitCode: ExitCode.software,
                errors: [messages.error(options.mode == .adapt ? "ui.google.failed.list" : "ui.repair.failed.list")])
        }
    }

    private func refusal(_ refusal: OutputFile.Refusal, of option: String, _ path: String) -> String {
        switch refusal {
        case .isInput: messages.error("cli.repair.error.isInput", [option])
        case .isWorkbook, .isKey: messages.error("cli.repair.error.listIsOut")
        case .notFile: messages.error("cli.repair.error.notFile", [option, path])
        case .noFolder(let folder): messages.error("cli.error.folderNotWritable", [folder])
        case .wrongExtension(let expected): messages.error("cli.error.outExtension", [".\(expected)"])
        case .exists: messages.error("cli.error.outExists", [path])
        }
    }
}

extension Messages {
    /// The diagnosis had the last word on the written file, and there is no copy.
    func refused(by failures: [AuditFailure]) -> [String] {
        let causes = failures.compactMap { failure -> String? in
            if case .causeRemains(let code, _) = failure { code.rawValue } else { nil }
        }
        if !causes.isEmpty {
            return [error("cli.repair.error.remains", [causes.joined(separator: ", ")])]
        }
        let parts = failures.compactMap { failure -> String? in
            if case .unreadable(let part?) = failure { String(part.rawValue.drop { $0 == "/" }) } else { nil }
        }
        return [error("ui.repair.failed.unchecked")]
            + (parts.isEmpty ? [] : [error("cli.repair.error.details", [parts.joined(separator: ", ")])])
    }
}

extension OptimizationEntry.Verdict {
    init(_ verdict: SavingVerdict) {
        self =
            switch verdict {
            case .saves: .saves
            case .nothingToGain: .nothingToGain
            case .applies: .applies
            case .waits: .waits
            }
    }
}

/// What the command says when it writes nothing, as JSON. No texts of cells or formulas, as in the report of a repair.
struct RepairListing: Codable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case offered, nothingToFix, notRepairable, consentRequired
    }

    struct Leftover: Codable, Sendable {
        let cause: FindingCode
        let reason: ContentLeftover.Reason
        let place: ContentPlaceEntry
    }

    let repairListingVersion: Int
    let xloptVersion: String
    let outcome: Outcome
    /// In the order of the checkboxes; `consent` is the word of `--accept`.
    let groups: [ContentFixGroup]
    let leftovers: [Leftover]
    /// Causes nobody can even place, by the code of the finding.
    let otherCauses: [FindingCode]
    let hasTooManyFixes: Bool
    /// Consequences not accepted yet.
    let missing: [ConsentKind]
    /// Of `xlopt adapt`: what stays as it is and has to be looked at.
    let notes: [ContentNoteEntry]?
    let confirmationsRequired: [WriteConfirmation]

    init(
        _ outcome: Outcome, _ gate: PreflightResult, _ proposal: ContentProposal, missing: [ConsentKind] = [],
        failures: [AuditFailure] = [], otherCauses: [FindingCode] = []
    ) {
        repairListingVersion = 1
        xloptVersion = XLReport.xloptVersion
        self.outcome = outcome
        // a list that cannot be grouped was refused before
        groups = (try? ContentFixGroup.groups(of: proposal.fixes)) ?? []
        leftovers = proposal.leftovers.map {
            Leftover(cause: $0.cause, reason: $0.reason, place: ContentPlaceEntry($0.place))
        }
        self.otherCauses =
            otherCauses + failures.compactMap { if case .causeRemains(let code, _) = $0 { code } else { nil } }
        notes = proposal.notes.isEmpty ? nil : proposal.notes.map(ContentNoteEntry.init)
        hasTooManyFixes = proposal.hasTooManyEdits
        self.missing = missing
        confirmationsRequired = gate.policy.writeConfirmations
    }
}

private struct RepairReceiver: RepairProgressReceiver {
    let write: @Sendable (String) -> Void
    let messages: Messages
    let verbose: Bool
    private let last = LastPhase()

    init(write: @escaping @Sendable (String) -> Void, messages: Messages, verbose: Bool) {
        self.write = write
        self.messages = messages
        self.verbose = verbose
    }

    func report(_ progress: RepairProgress) {
        guard verbose, last.changes(to: progress.phase.rawValue) else { return }
        write(messages.error("cli.optimize.verbose.phase", [progress.phase.rawValue]))
    }

    func temporaryFile(_ url: URL?) { RepairCommand.corrected.withLock { $0 = url?.path } }
}

/// Of the second write. The corrected file stays in `RepairCommand.corrected` meanwhile.
private struct RepairWriteProgress: ExecutionProgress {
    let write: @Sendable (String) -> Void
    let messages: Messages
    let verbose: Bool

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if verbose, done == 0 { write(messages.error("cli.optimize.verbose.phase", [phase.rawValue])) }
    }

    func temporaryFile(_ url: URL?) { OutputFile.pending.withLock { $0 = url?.path } }
}

private final class LastPhase: Sendable {
    private let name = Mutex("")
    func changes(to new: String) -> Bool {
        name.withLock { name in
            defer { name = new }
            return name != new
        }
    }
}
