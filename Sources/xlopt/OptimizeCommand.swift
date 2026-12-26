import Foundation
import XLModules
import XLPackage
import XLReport

/// `xlopt optimize` (design 2.2, section 7): preflight, the optimizers' proposals, the choice of operations,
/// the gates, the check of the source, and then the write through `Executor` (or, with `--dry-run`, `DryRun`).
/// A write is not preceded by a dry run: `Executor` itself reports the saving of every operation and, when none
/// saves a byte, leaves no file ("nothing to optimize").
///
/// Every way out has an exit code of section 7: 0 done / dry run / nothing to optimize, 2 rejected, 4 the book
/// may not be written, 5 a confirmation is missing, 6 L1 or L2 refused the result, 64 usage, 70 internal, 73 target, 74 the copy is there but
/// not its report or list,
/// 130 interrupted. The codes 2, 4, 5, 6 also carry the report.
struct OptimizeCommand {
    let options: OptimizeOptions
    let messages: Messages
    let diagnostics: @Sendable (String) -> Void
    /// Tests hand in stubs.
    var optimizers: [any Optimizer] = ModuleCatalog.optimizers05
    /// A-05, for "was N" and the reasons of the report; tests make it fail.
    var analyzeRanges: @Sendable (any ReadOnlyPackage, AnalysisContext) async throws -> AnalyzerOutput<RangeReport> = {
        try await RangeAnalyzer().analyze($0, context: $1)
    }
    /// Those whose findings say that the workbook may not open in Excel.
    var openingAnalyzers: [any Analyzer] = ModuleCatalog.release01.filter { analyzer in
        ProblemCatalog.kinds.contains { $0.topic == .opening && $0.code.rawValue.hasPrefix(analyzer.id.rawValue + ".") }
    }
    /// The write; tests interrupt it.
    var write:
        @Sendable (ExecutionRequest, PreflightResult, SourceIntegrityReport, any ExecutionProgress)
            async throws(ExecutionError) -> ExecutionReport = {
                request, source, integrity, progress async throws(ExecutionError) in
                try await Executor.execute(request, source: source, integrity: integrity, progress: progress)
            }

    /// The operations `--only` and `--skip` may name besides the module ids.
    static let knownOperations: Set<String> = [
        "PKG-001", "PKG-003", "META-001.thumbnail", "META-001.printerSettings", "RANGE-001",
        "RANGE-001.noData", "RANGE-002", "RANGE-003", "NAME-001.broken", "NAME-001.external", "NAME-001.ordinary",
        "NAME-001.hidden", "LINK-001", "STYLE-002", "STYLE-003",
    ]

    func run() async -> Outcome {
        let start = ContinuousClock.now
        if let unknown = unknownOperation() {
            return messages.usageError(UsageError("cli.error.unknownOperation", unknown), help: "cli.usage.optimize")
        }
        // refused before any work, and `Executor` and `OutputFile.write` check once more before the rename
        let workbook = options.out.map {
            OutputFile(
                path: $0, input: options.file, keyFile: nil, keepsExtension: !options.dryRun,
                overwrite: options.overwrite)
        }
        let reportFile = options.report.map {
            OutputFile(
                path: $0, input: options.file, keyFile: nil, workbook: options.out, overwrite: options.overwrite)
        }
        let listFiles = options.removedList.map { path in
            [options.out, options.report].map { other in
                OutputFile(
                    path: path, input: options.file, keyFile: nil, workbook: other, overwrite: options.overwrite)
            }
        }
        do throws(OutputFile.Refusal) {
            try workbook?.check()
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, option: "--out")])
        }
        do throws(OutputFile.Refusal) {
            try reportFile?.check()
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, option: "--report")])
        }

        for (index, file) in (listFiles ?? []).enumerated() {
            do throws(OutputFile.Refusal) {
                try file.check()
            } catch {
                return Outcome(exitCode: ExitCode.cannotCreate, errors: [listRefusal(error, isOut: index == 0)])
            }
        }

        let run = Run(command: self, start: start)
        let result = await run.execute()
        guard let written = result.written else {
            if Task.isCancelled { return interrupted }
            return finish(result, reportFile: reportFile, listFiles: nil)
        }
        // the copy is there, and a signal that comes now does not undo it: a task of its own is not cancelled with
        // this one, so the list and the report are still written
        var outcome = await Task { finish(result, reportFile: reportFile, listFiles: listFiles) }.value
        let copy = messages.error("cli.copyIsWritten", [options.out ?? ""])
        if outcome.exitCode != ExitCode.success {
            outcome.exitCode = ExitCode.reportLost
            outcome.errors.append(copy)
        }
        outcome.outputErrors = [messages.error("cli.error.outputFailed"), copy]
        outcome.errors = written.losses.map { messages.error("cli.warning.copy.\($0.rawValue)") } + outcome.errors
        return outcome
    }

    private func finish(_ result: RunResult, reportFile: OutputFile?, listFiles: [OutputFile]?) -> Outcome {
        guard let report = result.report else { return result.outcome }
        // one key: an address has one hash in the report and in the list
        let redaction = Redaction.random(profile: .userJSON)
        var outcome = result.outcome
        var listFailure: Outcome?
        if let written = result.written, let listFiles {
            listFailure = write(written, redaction, to: listFiles)
        }
        if let listFailure {
            // the copy is there: the report still says what went into it
            outcome.exitCode = listFailure.exitCode
            outcome.errors += listFailure.errors
        }
        return deliver(report, redaction, result: outcome, to: reportFile)
    }

    /// `--removed-list`, only after a copy was written: the same rows as `xlopt validate` gives for the two books.
    /// nil: written.
    private func write(_ written: Written, _ redaction: Redaction, to files: [OutputFile]) -> Outcome? {
        let tabs = (written.source.context?.sheets.entries ?? []).compactMap { entry -> (Int, SensitiveText)? in
            guard let index = entry.index, case .value(let name) = entry.name else { return nil }
            return (index, name)
        }
        let renderer = RemovedListRenderer(
            language: messages.localizer.language, redaction: redaction,
            sheets: Dictionary(tabs, uniquingKeysWith: { first, _ in first }))
        guard let file = files.first else { return nil }
        do {
            let data = try renderer.file(written.removed, from: written.source)
            for file in files { try file.check() }
            try file.write(data)
        } catch is CancellationError {
            return interrupted
        } catch let refused as OutputFile.Refusal {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [listRefusal(refused, isOut: true)])
        } catch {
            return Outcome(
                exitCode: ExitCode.cannotCreate,
                errors: [messages.error("cli.validate.error.listWriteFailed", [file.path])])
        }
        return nil
    }

    private func listRefusal(_ refusal: OutputFile.Refusal, isOut: Bool) -> String {
        let path = options.removedList ?? ""
        return switch refusal {
        case .isInput: messages.error("cli.optimize.error.listIsInput")
        case .isWorkbook: messages.error(isOut ? "cli.optimize.error.listIsOut" : "cli.validate.error.listIsReport")
        case .exists: messages.error("cli.optimize.error.listExists", [path])
        case .noFolder(let path): messages.error("cli.error.folderNotWritable", [path])
        case .notFile, .isKey, .wrongExtension: messages.error("cli.validate.error.listNotFile", [path])
        }
    }

    // MARK: Output

    private func deliver(
        _ report: OptimizationReport, _ redaction: Redaction, result: Outcome, to file: OutputFile?
    ) -> Outcome {
        let data: Data
        switch options.format {
        case .md:
            let renderer = OptimizationRenderer(language: messages.localizer.language)
            data = Data(renderer.render(report, redaction: redaction).utf8)
        case .json:
            do {
                data = try ReportExport.document(report, redaction: redaction, topics: ProblemCatalog.topics)
            } catch {
                return Outcome(
                    exitCode: ExitCode.software, errors: result.errors + [messages.error("cli.error.encoding")])
            }
        }
        var outcome = result
        guard let file else {
            outcome.output = data
            return outcome
        }
        do {
            try file.write(data)
        } catch is CancellationError {
            return interrupted
        } catch let refused as OutputFile.Refusal {
            outcome.exitCode = ExitCode.cannotCreate
            outcome.errors.append(refusal(refused, option: "--report"))
        } catch {
            outcome.exitCode = ExitCode.cannotCreate
            outcome.errors.append(messages.error("cli.error.reportWriteFailed", [file.path]))
        }
        return outcome
    }

    var interrupted: Outcome {
        Outcome(exitCode: ExitCode.interrupted, errors: [messages.error("cli.optimize.interrupted")])
    }

    func refusal(_ refusal: OutputFile.Refusal, option: String) -> String {
        let report = option == "--report"
        switch refusal {
        case .isInput: return messages.error(report ? "cli.error.reportIsInput" : "cli.error.outIsInput")
        case .isKey: return messages.error("cli.error.outIsKey")
        case .isWorkbook: return messages.error("cli.error.outIsWorkbook")
        case .notFile:
            let path = (report ? options.report : options.out) ?? ""
            return messages.error(report ? "cli.error.reportNotFile" : "cli.error.outNotFile", [path])
        case .noFolder(let path): return messages.error("cli.error.folderNotWritable", [path])
        case .wrongExtension(let expected): return messages.error("cli.error.outExtension", [".\(expected)"])
        case .exists:
            return report
                ? messages.error("cli.error.reportExists", [options.report ?? ""])
                : messages.error("cli.error.outExists", [options.out ?? ""])
        }
    }

    /// The first of `--only` and `--skip` that is neither an operation nor a module.
    private func unknownOperation() -> String? {
        let modules = Set(optimizers.map(\.id.rawValue))
        return (options.only + options.skip).first { !modules.contains($0) && !Self.knownOperations.contains($0) }
    }
}

/// The matching of `--only` and `--skip`: an `OpportunityID` or its module.
func operation(_ id: OpportunityID, matches name: String) -> Bool {
    id.rawValue == name || id.module.rawValue == name
}

/// What `Run` hands back: the outcome with the exit code and messages, and the report when there is one.
private struct RunResult {
    var outcome: Outcome
    var report: OptimizationReport?
    /// Set when a copy was written.
    var written: Written?
    var exitCode: Int32 { outcome.exitCode }
}

private struct Written {
    let removed: RemovedList
    let source: PreflightResult
    let losses: [ProtectionLoss]
}

struct SilentOrVerbose: CoreLog {
    let verbose: Bool
    let write: @Sendable (String) -> Void

    func debug(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }

    func warning(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }
}

private struct PhaseProgress: ExecutionProgress {
    let write: @Sendable (String) -> Void
    let messages: Messages
    let verbose: Bool

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        // the first report of a phase is the one with nothing done
        if verbose, done == 0 {
            write(messages.error("cli.optimize.verbose.phase", [phase.rawValue]))
        }
    }

    func temporaryFile(_ url: URL?) {
        OutputFile.pending.withLock { $0 = url?.path }
    }
}

extension OptimizeCommand {
    /// One run, step by step. A struct of its own so that every step can return the finished result.
    fileprivate struct Run {
        let command: OptimizeCommand
        let start: ContinuousClock.Instant
        var options: OptimizeOptions { command.options }
        var messages: Messages { command.messages }

        func execute() async -> RunResult {
            // 1. Preflight
            let log = SilentOrVerbose(verbose: options.verbose, write: command.diagnostics)
            let gate = await preflight(URL(filePath: options.file), limits: ReadLimits(), log: log)
            if Task.isCancelled { return RunResult(outcome: command.interrupted) }
            var findings = gate.findings
            let granted = Set(options.confirm)
            /// Of A-05, for "was N, will be M" of the operations that are counted in things, not only in bytes.
            var sheets: [RangeSheet] = []
            var offered: [OptimizationOpportunity] = []
            func report(
                _ outcome: OptimizationOutcome, blockers: [WriteBlocker]? = nil,
                required: [WriteConfirmation]? = nil, selected: [OpportunityID] = [],
                entries: [OptimizationEntry] = [], sizes: OptimizationSizes? = nil, sha: String? = nil,
                l1: L1Report? = nil, codecs: String? = nil, parts: [PartOutcome] = [], l2: L2Report? = nil,
                figures: OptimizationFigures? = nil, book: OptimizationBook? = nil
            ) -> OptimizationReport {
                OptimizationReport(
                    xloptVersion: xloptVersion, outcome: outcome, format: gate.format,
                    policy: OptimizationPolicyEntry(
                        verdict: gate.policy.displayVerdict, writeScope: gate.policy.writeScope,
                        writeBlockers: blockers ?? gate.policy.writeBlockers,
                        confirmationsRequired: required ?? gate.policy.writeConfirmations,
                        confirmationsGranted: Array(granted)),
                    selected: selected, opportunities: entries, sizes: sizes, sourceSHA256: sha,
                    l1: l1.map(OptimizationL1.init), codecs: codecs, parts: parts,
                    findings: OptimizationCounts.findings(findings, selected: Set(selected), of: offered),
                    l2: l2.map(OptimizationL2.init), figures: figures, book: book)
            }
            func done(_ outcome: Outcome, _ report: OptimizationReport?) -> RunResult {
                RunResult(outcome: outcome, report: report)
            }

            guard gate.policy.canAnalyze, let package = gate.package, let context = gate.context else {
                let word = messages.text("md.verdict.\(gate.policy.displayVerdict.rawValue)")
                return done(
                    Outcome(
                        exitCode: ExitCode.rejected, errors: [messages.error("cli.optimize.error.rejected", [word])]),
                    report(.rejected))
            }

            // 2. What the optimizers offer
            var opportunities: [OptimizationOpportunity] = []
            for optimizer in command.optimizers {
                do {
                    let output = try await optimizer.propose(package, context: context)
                    opportunities += output.opportunities
                    findings += output.findings
                } catch is CancellationError {
                    return RunResult(outcome: command.interrupted)
                } catch {
                    let failed = Outcome(
                        exitCode: ExitCode.software,
                        errors: [messages.error("cli.optimize.error.module", [optimizer.id.rawValue])])
                    return done(failed, nil)
                }
            }
            let planner: Planner
            do throws(PlanError) {
                planner = try Planner(policy: gate.policy, opportunities: opportunities)
            } catch {
                return done(command.internalError(plan: error), nil)
            }
            offered = planner.opportunities
            do {
                // one run of A-05 for both: it reads nothing the optimizers have not read
                if command.optimizers.contains(where: { $0.id.rawValue.hasPrefix("RANGE-") }) {
                    let analysis = try await command.analyzeRanges(package, context)
                    sheets = analysis.report.sheets
                    findings += OptimizationCounts.reasons(in: analysis.findings, sheets: analysis.report.sheets)
                }
            } catch is CancellationError {
                return RunResult(outcome: command.interrupted)
            } catch {
                // the operations do not depend on it: the report goes without "was N", as the App's cards do
                if options.verbose {
                    command.diagnostics(messages.error("cli.optimize.error.module", [RangeAnalyzer().id.rawValue]))
                }
            }
            /// Where a figure of an operation comes from: the dry run (`estimate`) or the write (`actual`).
            enum Source { case estimate, actual }
            func entries(
                selection: Set<OpportunityID>, savings: [OpportunitySaving] = [], as source: Source = .estimate
            ) -> [OptimizationEntry] {
                let byId = Dictionary(savings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                // how many names are merged depends on whether the unused ones go too
                let counts = OptimizationCounts.counts(of: offered, sheets: sheets, selected: selection)
                return offered.map { opportunity in
                    let saving = byId[opportunity.id]
                    return OptimizationEntry(
                        id: opportunity.id, risk: opportunity.risk, confirmations: opportunity.confirmations,
                        selected: selection.contains(opportunity.id),
                        heuristic: opportunity.heuristic(with: selection),
                        estimate: source == .estimate ? saving?.bytes : nil,
                        actual: source == .actual ? saving?.bytes : nil,
                        verdict: saving.map { Self.verdict($0.verdict) }, counts: counts[opportunity.id])
                }
            }

            // 3. May the book be written at all
            if !gate.policy.writeBlockers.isEmpty || gate.policy.writeScope == .none {
                return done(
                    command.blocked(gate.policy.writeBlockers, verdict: gate.policy.displayVerdict),
                    report(.blocked, entries: entries(selection: [])))
            }

            // 4. The choice: LOW by default, or what --only names; a confirmed MEDIUM operation chooses itself
            let selection = choose(from: offered)
            if options.verbose {
                command.diagnostics(
                    messages.error(
                        "cli.optimize.verbose.selected", [selection.sorted().map(\.rawValue).joined(separator: ", ")]))
            }
            if selection.isEmpty {
                return done(
                    Outcome(exitCode: ExitCode.success),
                    report(.nothingToOptimize, entries: entries(selection: [])))
            }
            let plan: ExecutionPlan
            do throws(PlanError) {
                plan = try planner.plan(selection: selection)
            } catch {
                return done(command.internalError(plan: error), nil)
            }
            let chosen = plan.selected
            let required = plan.requiredConfirmations

            // 5. Confirmations: a dry run writes nothing and so asks for nothing
            let missing = plan.missingConfirmations(granted: granted)
            if !missing.isEmpty && !options.dryRun {
                return done(
                    command.confirmationNeeded(missing),
                    report(
                        .confirmationRequired, required: required, selected: chosen,
                        entries: entries(selection: selection),
                        book: OptimizationBook(plan.book, waiting: command.waiting(plan.book, offered, context))))
            }

            // 6. The source itself: damaged parts are found before the dry run, not by the write (item 4)
            let integrity: SourceIntegrityReport
            do throws(SourceIntegrityError) {
                integrity = try SourceIntegrity.verify(gate)
            } catch {
                switch error {
                case .cancelled: return RunResult(outcome: command.interrupted)
                case .io(let code): return done(command.ioFailure(code), nil)
                case .notAnArchive:
                    return done(
                        command.blocked([], verdict: gate.policy.displayVerdict),
                        report(.blocked, entries: entries(selection: selection)))
                }
            }
            findings += integrity.findings
            if !integrity.writeBlockers.isEmpty {
                let blockers = gate.policy.writeBlockers + integrity.writeBlockers
                return done(
                    command.blocked(blockers, verdict: gate.policy.displayVerdict),
                    report(
                        .blocked, blockers: blockers, required: required, selected: chosen,
                        entries: entries(selection: selection), sha: integrity.sha256))
            }

            func failed(_ error: ExecutionError, entries: [OptimizationEntry], sizes: OptimizationSizes?) -> RunResult {
                let failure = command.mapped(error, selected: chosen)
                if failure.code == ExitCode.interrupted { return RunResult(outcome: command.interrupted) }
                let draft = failure.outcome.map {
                    report(
                        $0, blockers: failure.blockers, required: required, selected: chosen, entries: entries,
                        sizes: sizes, sha: integrity.sha256, l1: failure.l1, l2: failure.l2)
                }
                return done(Outcome(exitCode: failure.code, errors: failure.errors), draft)
            }

            // before the write, as in the App: a fault of the source is not to be taken for a fault of the copy
            await command.warnOfOpening(package, context)
            if Task.isCancelled { return RunResult(outcome: command.interrupted) }

            // 7. Without --dry-run there is no dry run: the write itself measures (В-2, review 2.4–2.5), so every
            // part is compressed once. `--dry-run` goes through the session, which also measures every operation
            // alone (Gross, design 3.2, section 6).
            let sourceSize = (gate.package as? ZipPackage)?.file.size ?? 0
            if options.dryRun {
                let session = OptimizationSession(
                    preflight: gate, optimizers: command.optimizers, sourceURL: URL(filePath: options.file))
                var last: SavingsFigures?
                for await figures in await session.figures(for: selection) { last = figures }
                if Task.isCancelled { return RunResult(outcome: command.interrupted) }
                guard let last, let estimate = last.estimate, last.failure == nil else {
                    return failed(
                        last?.failure ?? .cancelled, entries: entries(selection: selection),
                        sizes: OptimizationSizes(before: sourceSize, after: nil, overhead: nil))
                }
                let figures = OptimizationFigures(gross: last.gross.bytes, selected: last.selected.bytes)
                let isWorthWriting = estimate.isWorthWriting
                let sizes = OptimizationSizes(
                    before: estimate.sourceSize, after: isWorthWriting ? estimate.resultSize : nil,
                    overhead: isWorthWriting ? estimate.overhead : nil)
                return done(
                    Outcome(exitCode: ExitCode.success),
                    report(
                        isWorthWriting ? .dryRun : .nothingToOptimize, required: required, selected: chosen,
                        entries: entries(selection: selection, savings: estimate.savings, as: .estimate),
                        sizes: sizes, sha: integrity.sha256, parts: estimate.parts, figures: figures,
                        book: OptimizationBook(estimate.book, waiting: estimate.waiting)))
            }

            // 8. The write
            guard let out = options.out else {
                return done(Outcome(exitCode: ExitCode.usage, errors: [messages.error("cli.error.outRequired")]), nil)
            }
            let request = ExecutionRequest(
                plan: plan, granted: granted, destination: .sibling(URL(filePath: out), overwrite: options.overwrite),
                source: URL(filePath: options.file), requireSaving: true)
            let executed: ExecutionReport
            do {
                executed = try await command.write(
                    request, gate, integrity,
                    PhaseProgress(write: command.diagnostics, messages: messages, verbose: options.verbose))
            } catch {
                // nothing saves a byte: the copy was made, checked and thrown away; no file is left, exit 0
                if case .nothingToGain(let measured) = error {
                    if options.verbose {
                        command.diagnostics(messages.error("cli.optimize.verbose.total", [milliseconds(since: start)]))
                    }
                    return done(
                        Outcome(exitCode: ExitCode.success),
                        report(
                            .nothingToOptimize, required: required, selected: chosen,
                            entries: entries(selection: selection, savings: measured.savings, as: .estimate),
                            sizes: OptimizationSizes(before: measured.sourceSize, after: nil, overhead: nil),
                            sha: measured.sourceSHA256, parts: measured.parts,
                            book: OptimizationBook(plan.book, waiting: command.waiting(plan.book, offered, context))))
                }
                return failed(
                    error, entries: entries(selection: selection),
                    sizes: OptimizationSizes(before: sourceSize, after: nil, overhead: nil))
            }
            if options.verbose {
                command.diagnostics(messages.error("cli.optimize.verbose.total", [milliseconds(since: start)]))
            }
            var result = done(
                Outcome(exitCode: ExitCode.success),
                report(
                    .written, required: required, selected: executed.selected,
                    entries: entries(selection: selection, savings: executed.savings, as: .actual),
                    sizes: OptimizationSizes(
                        before: executed.sourceSize, after: executed.resultSize, overhead: executed.overhead),
                    sha: executed.sourceSHA256, l1: executed.l1, codecs: executed.codecs, parts: executed.parts,
                    l2: executed.l2,
                    book: OptimizationBook(plan.book, waiting: command.waiting(plan.book, offered, context))))
            result.written = Written(
                removed: RemovedList(plan) ?? RemovedList(names: [], links: []), source: gate,
                losses: executed.protectionLosses)
            return result
        }

        // MARK: Counts

        static func verdict(_ verdict: SavingVerdict) -> OptimizationEntry.Verdict {
            switch verdict {
            case .saves: .saves
            case .nothingToGain: .nothingToGain
            case .applies: .applies
            case .waits: .waits
            }
        }

        // MARK: The choice

        /// Without `--only`: every LOW operation, and every MEDIUM one with all its confirmations given. With it:
        /// the operations it names, whatever their risk (a missing confirmation is then asked for). `--skip`
        /// removes from either. A module id that is an operation too (`RANGE-001`) names that one: the others of the
        /// module come along only when they are confirmed. `NAME-001` names the groups ticked by default.
        func choose(from offered: [OptimizationOpportunity]) -> Set<OpportunityID> {
            let granted = Set(options.confirm)
            var chosen: Set<OpportunityID> = []
            let ticked = Set(NameOptimizer.groupsTickedByDefault.map(NameOptimizer.opportunityID))
            for opportunity in offered {
                let id = opportunity.id
                if options.skip.contains(where: { operation(id, matches: $0) }) { continue }
                let isReady =
                    opportunity.selectedByDefault
                    || (opportunity.risk == .medium && !opportunity.confirmations.isEmpty
                        && granted.isSuperset(of: opportunity.confirmations))
                let isNamed = options.only.contains { name in
                    operation(id, matches: name)
                        && (isReady || name == id.rawValue
                            || (name == NameOptimizer.moduleID.rawValue
                                ? ticked.contains(id) : !OptimizeCommand.knownOperations.contains(name)))
                }
                if options.only.isEmpty ? isReady : isNamed { chosen.insert(id) }
            }
            return chosen
        }
    }
}

extension OptimizeCommand {
    /// "The workbook may not open in Excel", in the words of the App. A notice only: nothing depends on it, so an
    /// analyzer that fails is left out.
    func warnOfOpening(_ package: any ReadOnlyPackage, _ context: AnalysisContext) async {
        var findings: [Finding] = []
        for analyzer in openingAnalyzers {
            findings += await Self.findings(of: analyzer, package, context)
        }
        guard
            !Task.isCancelled,
            let warning = OpeningWarning(
                findings, localizer: messages.localizer, redaction: .random(profile: .userJSON))
        else { return }
        diagnostics(messages.error("cli.warning.opening", [warning.title]))
        for reason in warning.reasons { diagnostics("xlopt:   - " + TextSafety.line(reason)) }
        diagnostics("xlopt:   " + TextSafety.line(warning.note))
    }

    private static func findings(
        of analyzer: some Analyzer, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async -> [Finding] {
        (try? await analyzer.analyze(package, context: context).findings) ?? []
    }

    /// The links that wait for names, as the dry run measures them (`SavingsEstimate.waiting`): the written copy
    /// has no estimate, so they are counted from the source.
    func waiting(
        _ book: BookOutcome?, _ offered: [OptimizationOpportunity], _ context: AnalysisContext
    ) -> WaitingLinks? {
        guard let book, !book.waitingLinks.isEmpty,
            let basis = offered.lazy.compactMap({ $0.changeSet.book?.basis }).first
        else { return nil }
        var bytes: Int64 = 0
        for number in book.waitingLinks {
            let part = basis.links[Int(number) - 1].part
            for part in [part, part.relationshipsPart] {
                bytes += context.index.entry(for: part)?.footprint ?? 0
            }
        }
        return WaitingLinks(count: book.waitingLinks.count, bytes: bytes)
    }

    // MARK: Failures

    /// How a failed run ends: the exit code, the lines for standard error, and, when there is one, the
    /// outcome and what the report says about it.
    struct Mapped {
        var code: Int32
        var errors: [String]
        var outcome: OptimizationOutcome?
        var blockers: [WriteBlocker]?
        var l1: L1Report?
        var l2: L2Report?
    }

    /// `ExecutionError` → exit code and words. Every case is listed: a new one must be placed here.
    /// - Parameter selected: what the refused copy was made with, for the hints of code 6.
    func mapped(_ error: ExecutionError, selected: [OpportunityID] = []) -> Mapped {
        switch error {
        case .blocked(let blockers):
            return blockedMapping(blockers)
        case .confirmationMissing(let missing):
            return Mapped(
                code: ExitCode.confirmationRequired, errors: confirmationLines(missing),
                outcome: .confirmationRequired)
        case .plan(let plan):
            switch plan {
            case .blocked(let blockers): return blockedMapping(blockers)
            case .confirmationMissing(let missing):
                return Mapped(
                    code: ExitCode.confirmationRequired, errors: confirmationLines(missing),
                    outcome: .confirmationRequired)
            default: return internalMapping(caseName(of: plan))
            }
        case .targetIsSource:
            return Mapped(code: ExitCode.cannotCreate, errors: [messages.error("cli.error.outIsInput")])
        case .targetExists:
            return Mapped(
                code: ExitCode.cannotCreate, errors: [messages.error("cli.error.outExists", [options.out ?? ""])])
        case .targetNotRegularFile:
            return Mapped(
                code: ExitCode.cannotCreate, errors: [messages.error("cli.error.outNotFile", [options.out ?? ""])])
        case .diskFull(let needed, let available):
            let localizer = messages.localizer
            return Mapped(
                code: ExitCode.cannotCreate,
                errors: [
                    messages.error(
                        "cli.optimize.error.diskFull",
                        [localizer.byteCount(needed), localizer.byteCount(max(0, available))])
                ])
        case .io(let code):
            return Mapped(
                code: ExitCode.cannotCreate, errors: [messages.error("cli.optimize.error.io", [String(code)])])
        case .sourceChanged:
            return Mapped(code: ExitCode.software, errors: [messages.error("cli.optimize.error.sourceChanged")])
        case .validationFailed(let l1):
            let checks = l1.failedChecks.map(\.rawValue).joined(separator: ", ")
            return Mapped(
                code: ExitCode.validationFailed,
                errors: [messages.error("cli.optimize.error.validation", [checks])]
                    // a source that changed is not helped by another selection
                    + (l1.failedChecks.contains(.sourceUnchanged) ? [] : hints([], selected: selected)),
                outcome: .validationFailed, l1: l1)
        case .semanticsChanged(let l2):
            return Mapped(
                code: ExitCode.validationFailed,
                errors: [
                    messages.error(
                        "cli.optimize.error.semantics", [String(l2.differenceCount), Self.places(of: l2)])
                ] + hints(l2.suspects, selected: selected), outcome: .validationFailed, l2: l2)
        case .cancelled:
            return Mapped(code: ExitCode.interrupted, errors: [messages.error("cli.optimize.interrupted")])
        case .sourceNotWritable:
            return blockedMapping([])
        case .partNotInSource: return internalMapping("partNotInSource")
        case .sourcePartUnreadable: return internalMapping("sourcePartUnreadable")
        case .replacementDirectoryUnavailable: return internalMapping("replacementDirectoryUnavailable")
        case .unwritable: return internalMapping("unwritable")
        case .nothingToGain: return internalMapping("nothingToGain")
        case .auditFailed(let failures):
            return Mapped(
                code: ExitCode.validationFailed, errors: messages.refused(by: failures.map(\.resultAudit)),
                outcome: .validationFailed)
        case .rewriteLengthChanged, .rewriteFailed: return internalMapping(caseName(of: error))
        }
    }

    /// What to run after a check refused the copy (О-5): never run by the program itself, and never a promise. Nothing
    /// if it would be the same run again.
    private func hints(_ suspects: [OpportunityID], selected: [OpportunityID]) -> [String] {
        let compression = "PKG-001"
        guard selected.contains(where: { $0.rawValue != compression }) else { return [] }
        var lines: [String] = []
        if !suspects.isEmpty {
            let names = suspects.map(\.rawValue)
            lines.append(messages.error("cli.optimize.hint.suspects", [names.joined(separator: ", ")]))
            if !Set(selected).isSubset(of: suspects) {
                lines.append(messages.error("cli.optimize.hint.skip", [names.joined(separator: ",")]))
            }
        }
        return lines + [messages.error("cli.optimize.hint.compression", [compression])]
    }

    /// "xl/worksheets/sheet1.xml:12 content, …": parts, rows and checks, never a value. The first five.
    static func places(of report: L2Report) -> String {
        let shown = report.differences.prefix(5).map { difference in
            let part = String(difference.part.rawValue.drop { $0 == "/" })
            let row = difference.row.map { ":\($0)" } ?? ""
            return "\(TextSafety.line(part))\(row) \(difference.check.rawValue)"
        }
        return shown.joined(separator: ", ") + (report.differenceCount > shown.count ? ", …" : "")
    }

    private func blockedMapping(_ blockers: [WriteBlocker]) -> Mapped {
        let list = blockers.map { messages.text("md.blocker.\($0.rawValue)") }.joined(separator: "; ")
        return Mapped(
            code: ExitCode.blocked, errors: [messages.error("cli.optimize.error.blocked", [list])],
            outcome: .blocked, blockers: blockers)
    }

    private func internalMapping(_ name: String) -> Mapped {
        Mapped(code: ExitCode.software, errors: [messages.error("cli.optimize.error.internal", [name])])
    }

    /// The name of the case only: a description of an error may quote the file.
    private func caseName(of error: some Error) -> String {
        String(String(describing: error).prefix { $0 != "(" })
    }

    private func confirmationLines(_ missing: [WriteConfirmation]) -> [String] {
        missing.map { confirmation in
            messages.error(
                "cli.optimize.error.confirmation",
                [confirmation.rawValue, messages.text("md.confirmation.\(confirmation.rawValue)")])
        }
    }

    func blocked(_ blockers: [WriteBlocker], verdict: DisplayVerdict) -> Outcome {
        var mapped = blockedMapping(blockers)
        if blockers.isEmpty {
            let word = messages.text("md.verdict.\(verdict.rawValue)")
            mapped.errors = [messages.error("cli.optimize.error.blocked", [word])]
        }
        return Outcome(exitCode: mapped.code, errors: mapped.errors)
    }

    func confirmationNeeded(_ missing: [WriteConfirmation]) -> Outcome {
        Outcome(exitCode: ExitCode.confirmationRequired, errors: confirmationLines(missing))
    }

    func internalError(plan: PlanError) -> Outcome {
        let mapped = mapped(.plan(plan))
        return Outcome(exitCode: mapped.code, errors: mapped.errors)
    }

    func ioFailure(_ code: Int32) -> Outcome {
        let mapped = mapped(.io(errno: code))
        return Outcome(exitCode: mapped.code, errors: mapped.errors)
    }
}

/// Whole milliseconds, for `--verbose` only: no time goes into a report.
private func milliseconds(since start: ContinuousClock.Instant) -> String {
    let (seconds, attoseconds) = (ContinuousClock.now - start).components
    return String(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
}
