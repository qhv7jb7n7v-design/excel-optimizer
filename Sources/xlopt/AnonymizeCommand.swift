import Crypto
import Foundation
import XLModules
import XLPackage
import XLReport

/// `xlopt anonymize` (design 2.6, sections 5–7): preflight, the gates, the plan of `Anonymizer`, and the write through
/// `Executor.rewrite` (L1, L1-R1/R2, the audit A-1…A-3 and L1-R3, atomic commit). The report holds numbers and the
/// names of parts, never a value of the book, a replacement, or the name of the source file.
///
/// Exit codes as for `optimize`: 0 done, 2 rejected, 4 the copy cannot be made, 5 a confirmation is missing,
/// 6 L1 or the audit refused the result, 64 usage, 70 internal, 73 target, 74 the copy is
/// there but not its report, 130 interrupted.
struct AnonymizeCommand {
    let options: AnonymizeArguments
    let messages: Messages
    let diagnostics: @Sendable (String) -> Void
    /// The write; tests hand in one that fails the way `ExecutionError` says.
    var rewrite:
        @Sendable (RewriteRequest, PreflightResult, any ExecutionProgress) async throws(ExecutionError) -> RewriteReport =
            { request, source, progress in try await Executor.rewrite(request, source: source, progress: progress) }

    func run() async -> Outcome {
        let start = ContinuousClock.now
        var keyFile: KeyFile?
        if let path = options.keyFile {
            do throws(UsageError) {
                keyFile = try KeyFile.read(path)
            } catch {
                return messages.usageError(error, help: "cli.usage.anonymize")
            }
            if keyFile?.isOpenToOthers == true {
                diagnostics(messages.error("cli.warning.keyPermissions", [path]))
            }
        }
        // refused before any work; `Executor` and `OutputFile.write` check once more before the rename
        let workbook = OutputFile(
            path: options.out, input: options.file, keyFile: options.keyFile, keepsExtension: true,
            overwrite: options.overwrite)
        let reportFile = options.report.map {
            OutputFile(
                path: $0, input: options.file, keyFile: options.keyFile, workbook: options.out,
                overwrite: options.overwrite)
        }
        do throws(OutputFile.Refusal) {
            try workbook.check()
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, option: "--out")])
        }
        do throws(OutputFile.Refusal) {
            try reportFile?.check()
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error, option: "--report")])
        }

        // a new key on every run unless --key-file: the copies of one book cannot be matched (design 2.6, 5)
        let key = keyFile?.key ?? SymmetricKey(size: .bits256)
        let result = await Run(command: self, key: key).execute()
        if Task.isCancelled && result.losses == nil { return interrupted }
        if options.verbose && result.outcome.exitCode == ExitCode.success {
            diagnostics(messages.error("cli.anonymize.verbose.total", [milliseconds(since: start)]))
        }
        guard let report = result.report else { return result.outcome }
        guard let losses = result.losses else { return deliver(report, result: result.outcome, to: reportFile) }
        // as in `optimize`: a late signal does not undo the copy, so its report is still written
        var outcome = await Task { deliver(report, result: result.outcome, to: reportFile) }.value
        let copy = messages.error("cli.anonymize.copyIsWritten", [options.out])
        if outcome.exitCode != ExitCode.success {
            outcome.exitCode = ExitCode.reportLost
            outcome.errors.append(copy)
        }
        outcome.outputErrors = [messages.error("cli.error.outputFailed"), copy]
        outcome.errors = losses.map { messages.error("cli.warning.copy.\($0.rawValue)") } + outcome.errors
        return outcome
    }

    // MARK: Output

    private func deliver(_ report: AnonymizationReport, result: Outcome, to file: OutputFile?) -> Outcome {
        let data: Data
        switch options.format {
        case .md:
            data = Data(AnonymizationRenderer(language: messages.localizer.language).render(report).utf8)
        case .json:
            do {
                data = try ReportExport.document(report, redaction: .random(profile: .userJSON))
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
        Outcome(exitCode: ExitCode.interrupted, errors: [messages.error("cli.anonymize.interrupted")])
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
                : messages.error("cli.error.outExists", [options.out])
        }
    }
}

// MARK: - The run

private struct RunResult {
    var outcome: Outcome
    var report: AnonymizationReport?
    /// Set when a copy was written: what it could not take over from the source.
    var losses: [ProtectionLoss]?
}

private struct Progress: ExecutionProgress {
    let write: @Sendable (String) -> Void
    let messages: Messages
    let verbose: Bool

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if verbose, done == 0 { write(messages.error("cli.anonymize.verbose.phase", [phase.rawValue])) }
    }

    func temporaryFile(_ url: URL?) {
        OutputFile.pending.withLock { $0 = url?.path }
    }
}

extension AnonymizeCommand {
    fileprivate struct Run {
        let command: AnonymizeCommand
        let key: SymmetricKey
        var options: AnonymizeArguments { command.options }
        var messages: Messages { command.messages }

        func execute() async -> RunResult {
            let gate = await preflight(URL(filePath: options.file), limits: ReadLimits(), log: QuietLog())
            if Task.isCancelled { return RunResult(outcome: command.interrupted) }
            let granted = Set(options.confirm)
            let kind = gate.format.kind?.rawValue
            func report(
                _ outcome: AnonymizationOutcome, refusal: AnonymizationRefusalEntry? = nil,
                counts: (total: Int, kinds: [AnonymizationCount], families: [AnonymizationCount]) = (0, [], []),
                replaced: AnonymizationReplaced? = nil,
                sizes: AnonymizationSizes? = nil, sourceSHA256: String? = nil, resultSHA256: String? = nil,
                l1: L1Report? = nil, audit: AnonymizationAuditResult? = nil,
                auditFailures: [RewriteAuditFailure] = []
            ) -> AnonymizationReport {
                AnonymizationReport(
                    xloptVersion: xloptVersion, outcome: outcome, kind: kind, signed: gate.format.isSigned,
                    scrubOpaque: options.scrubOpaque, refusal: refusal, writeBlockers: gate.policy.writeBlockers,
                    confirmationsRequired: gate.policy.writeConfirmations,
                    confirmationsGranted: Array(granted), partsTotal: counts.total, rewrittenByKind: counts.kinds,
                    xmlByFamily: counts.families, replaced: replaced, sizes: sizes, sourceSHA256: sourceSHA256,
                    resultSHA256: resultSHA256, l1: l1.map(OptimizationL1.init),
                    auditFailures: auditFailures.map {
                        AnonymizationAuditFailureEntry(code: $0.code, part: $0.part?.rawValue, count: $0.count)
                    },
                    keptTextLike: (audit?.keptTextLike ?? []).map {
                        AnonymizationKeptEntry(element: $0.element, attribute: $0.attribute, count: $0.count)
                    },
                    auditSampled: audit?.sampled ?? false)
            }
            func refused(_ code: String, parts: [PartName] = []) -> RunResult {
                let entry = AnonymizationRefusalEntry(code: code, parts: parts.map(\.rawValue))
                let shown = parts.sorted().prefix(8).map(\.rawValue).joined(separator: ", ")
                var lines = [
                    messages.error("cli.anonymize.error.refused", [messages.text("md.anonymize.refusal.\(code)")])
                ]
                if !parts.isEmpty {
                    lines.append(messages.error("cli.anonymize.error.parts", [shown + (parts.count > 8 ? ", …" : "")]))
                }
                return RunResult(
                    outcome: Outcome(exitCode: ExitCode.blocked, errors: lines),
                    report: report(.blocked, refusal: entry))
            }

            // 1. a workbook this version reads
            guard gate.policy.canAnalyze, gate.package != nil, let context = gate.context else {
                let word = messages.text("md.verdict.\(gate.policy.displayVerdict.rawValue)")
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.rejected, errors: [messages.error("cli.anonymize.error.rejected", [word])]),
                    report: report(.rejected))
            }

            // 2. may a copy be written at all
            if !gate.policy.writeBlockers.isEmpty {
                let list = gate.policy.writeBlockers.map { messages.text("md.blocker.\($0.rawValue)") }
                var result = refused("writeBlocked")
                result.outcome.errors = [
                    messages.error("cli.anonymize.error.blocked", [list.joined(separator: "; ")])
                ]
                return result
            }
            if gate.format.kind == .xlsb { return refused("unsupportedFormat") }
            if gate.policy.writeScope != .full { return refused("notWritable") }

            // 3. confirmations: a signed book (П-4). Before the plan: without the confirmation nothing else is said
            let missing = Set(gate.policy.writeConfirmations).subtracting(granted).sorted()
            if !missing.isEmpty {
                let lines = missing.map {
                    messages.error(
                        "cli.optimize.error.confirmation",
                        [$0.rawValue, messages.text("md.confirmation.\($0.rawValue)")])
                }
                return RunResult(
                    outcome: Outcome(exitCode: ExitCode.confirmationRequired, errors: lines),
                    report: report(.confirmationRequired))
            }

            // 4. the plan: what is rewritten, and what is refused (opaque content, not UTF-8, …)
            let plan: AnonymizationPlan
            do throws(AnonymizeRefusal) {
                plan = try await Anonymizer.plan(
                    gate, key: key, options: AnonymizeOptions(scrubOpaque: options.scrubOpaque))
            } catch {
                return refused(error.code, parts: error.parts)
            }
            if Task.isCancelled { return RunResult(outcome: command.interrupted) }
            let counts = Self.counts(of: plan, parts: context.index.parts.count)

            // 5. the write
            let request = RewriteRequest(
                plan: plan.rewrite, granted: granted,
                destination: .sibling(URL(filePath: options.out), overwrite: options.overwrite),
                source: URL(filePath: options.file))
            let written: RewriteReport
            do {
                written = try await command.rewrite(
                    request, gate,
                    Progress(write: command.diagnostics, messages: messages, verbose: options.verbose))
            } catch {
                return failed(
                    error, counts: counts, plan: plan,
                    report: {
                        report(
                            $0, refusal: $1, counts: $2, sizes: $3, sourceSHA256: $4, resultSHA256: $5, l1: $6,
                            audit: $7, auditFailures: $8)
                    })
            }
            guard let resultSHA256 = Self.sha256(of: URL(filePath: options.out)) else {
                // the copy is there, but its hash cannot be read: not a state to hide
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.reportLost,
                        errors: [messages.error("cli.anonymize.error.io", [options.out])]),
                    losses: written.protectionLosses)
            }
            return RunResult(
                outcome: Outcome(exitCode: ExitCode.success),
                report: report(
                    .written, counts: counts, replaced: Self.replaced(plan.values.result),
                    sizes: AnonymizationSizes(before: written.sourceSize, after: written.resultSize),
                    sourceSHA256: written.sourceSHA256, resultSHA256: resultSHA256, l1: written.l1,
                    audit: plan.audit.result),
                losses: written.protectionLosses)
        }

        // MARK: Failures

        /// `ExecutionError` → exit code and words. Every case is listed: a new one must be placed here.
        private func failed(
            _ error: ExecutionError, counts: (total: Int, kinds: [AnonymizationCount], families: [AnonymizationCount]),
            plan: AnonymizationPlan,
            report: (
                AnonymizationOutcome, AnonymizationRefusalEntry?,
                (total: Int, kinds: [AnonymizationCount], families: [AnonymizationCount]), AnonymizationSizes?,
                String?, String?, L1Report?, AnonymizationAuditResult?, [RewriteAuditFailure]
            ) -> AnonymizationReport
        ) -> RunResult {
            func plain(_ code: Int32, _ lines: [String]) -> RunResult {
                RunResult(outcome: Outcome(exitCode: code, errors: lines))
            }
            func internalError(_ name: String) -> RunResult {
                plain(ExitCode.software, [messages.error("cli.optimize.error.internal", [name])])
            }
            switch error {
            case .blocked(let blockers):
                let list = blockers.map { messages.text("md.blocker.\($0.rawValue)") }.joined(separator: "; ")
                let entry = AnonymizationRefusalEntry(code: "writeBlocked", parts: [])
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.blocked, errors: [messages.error("cli.anonymize.error.blocked", [list])]),
                    report: report(.blocked, entry, counts, nil, nil, nil, nil, nil, []))
            case .sourceNotWritable:
                return plain(
                    ExitCode.blocked,
                    [
                        messages.error(
                            "cli.anonymize.error.refused", [messages.text("md.anonymize.refusal.notWritable")])
                    ])
            case .confirmationMissing(let missing):
                let lines = missing.map {
                    messages.error(
                        "cli.optimize.error.confirmation",
                        [$0.rawValue, messages.text("md.confirmation.\($0.rawValue)")])
                }
                return plain(ExitCode.confirmationRequired, lines)
            case .targetIsSource: return plain(ExitCode.cannotCreate, [messages.error("cli.error.outIsInput")])
            case .targetExists:
                return plain(ExitCode.cannotCreate, [messages.error("cli.error.outExists", [options.out])])
            case .targetNotRegularFile:
                return plain(ExitCode.cannotCreate, [messages.error("cli.error.outNotFile", [options.out])])
            case .diskFull(let needed, let available):
                let localizer = messages.localizer
                return plain(
                    ExitCode.cannotCreate,
                    [
                        messages.error(
                            "cli.optimize.error.diskFull",
                            [localizer.byteCount(needed), localizer.byteCount(max(0, available))])
                    ])
            case .io(let code):
                return plain(ExitCode.cannotCreate, [messages.error("cli.optimize.error.io", [String(code)])])
            case .replacementDirectoryUnavailable:
                return plain(ExitCode.cannotCreate, [messages.error("cli.optimize.error.io", ["0"])])
            case .sourceChanged:
                return plain(ExitCode.software, [messages.error("cli.optimize.error.sourceChanged")])
            case .cancelled: return RunResult(outcome: command.interrupted)
            case .validationFailed(let l1):
                let checks = l1.failedChecks.map(\.rawValue).joined(separator: ", ")
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.validationFailed,
                        errors: [messages.error("cli.anonymize.error.validation", [checks])]),
                    report: report(
                        .validationFailed, nil, counts, nil, nil, nil, l1, plan.audit.result, []))
            case .auditFailed(let failures):
                let codes = Set(failures.map(\.code)).sorted().joined(separator: ", ")
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.validationFailed,
                        errors: [messages.error("cli.anonymize.error.audit", [codes])]),
                    report: report(
                        .validationFailed, nil, counts, nil, nil, nil, nil, plan.audit.result, failures))
            case .rewriteFailed(let part, let reason):
                // content the rewriter cannot take (a node over the limit, a part it cannot follow) is a refusal
                // of the book; a disagreement of the lexer and the parser, or a read error, is ours
                let code: String
                switch reason {
                case .textTooLong: code = "textTooLong"
                case .unparseable: code = "unparseable"
                case .unsupportedEncoding: code = "unsupportedEncoding"
                case .cancelled: return RunResult(outcome: command.interrupted)
                case .desync, .read: return internalError("rewriteFailed")
                }
                let entry = AnonymizationRefusalEntry(code: code, parts: [part.rawValue])
                return RunResult(
                    outcome: Outcome(
                        exitCode: ExitCode.blocked,
                        errors: [
                            messages.error(
                                "cli.anonymize.error.refused", [messages.text("md.anonymize.refusal.\(code)")]),
                            messages.error("cli.anonymize.error.parts", [part.rawValue]),
                        ]),
                    report: report(.blocked, entry, counts, nil, nil, nil, nil, nil, []))
            case .plan: return internalError("plan")
            case .partNotInSource: return internalError("partNotInSource")
            case .sourcePartUnreadable: return internalError("sourcePartUnreadable")
            case .unwritable: return internalError("unwritable")
            case .nothingToGain: return internalError("nothingToGain")
            case .rewriteLengthChanged: return internalError("rewriteLengthChanged")
            case .semanticsChanged: return internalError("semanticsChanged")
            }
        }

        // MARK: Helpers

        private static func replaced(_ values: ReplacedValues) -> AnonymizationReplaced {
            AnonymizationReplaced(
                texts: values.texts, numbers: values.numbers, formulas: values.formulas,
                sheetNames: values.names, locations: values.locations)
        }

        private static func counts(
            of plan: AnonymizationPlan, parts: Int
        ) -> (total: Int, kinds: [AnonymizationCount], families: [AnonymizationCount]) {
            var kinds: [String: Int] = [:]
            for kind in plan.parts.values { kinds[kind.rawValue, default: 0] += 1 }
            var families: [String: Int] = [:]
            for family in plan.families.values { families[family, default: 0] += 1 }
            return (
                parts, kinds.map { AnonymizationCount(name: $0.key, count: $0.value) },
                families.map { AnonymizationCount(name: $0.key, count: $0.value) }
            )
        }

        /// SHA-256 of the written copy; nil when it cannot be read.
        private static func sha256(of url: URL) -> String? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            var hash = SHA256()
            do {
                // `read(upToCount:)` gives nil (not empty data) at the end of the file
                while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
            } catch {
                return nil
            }
            return hash.finalize().map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        }
    }
}

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Whole milliseconds, for `--verbose` only: no time goes into a report.
private func milliseconds(since start: ContinuousClock.Instant) -> String {
    let (seconds, attoseconds) = (ContinuousClock.now - start).components
    return String(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
}
