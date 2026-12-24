import Foundation
import Synchronization
import XLModules
import XLReport

/// `xlopt analyze` (design 1.5 §4).
struct AnalyzeCommand {
    let options: AnalyzeOptions
    let messages: Messages
    let diagnostics: @Sendable (String) -> Void
    /// Tests hand in stubs.
    var analyzers: [any Analyzer] = ModuleCatalog.release01

    func run() async -> Outcome {
        var keyFile: KeyFile?
        if let path = options.keyFile {
            do throws(UsageError) {
                keyFile = try KeyFile.read(path)
            } catch {
                return messages.usageError(error, help: "cli.usage.analyze")
            }
            if keyFile?.isOpenToOthers == true {
                diagnostics(messages.error("cli.warning.keyPermissions", [path]))
            }
        }
        let output = options.out.map {
            OutputFile(path: $0, input: options.file, keyFile: options.keyFile, overwrite: options.overwrite)
        }
        // refused before the work, and checked once more before the rename
        do throws(OutputFile.Refusal) {
            try output?.check()
        } catch {
            return refused(error)
        }

        let start = ContinuousClock.now
        let result: AnalysisResult
        do {
            result = try await analyze(since: start)
        } catch {
            // the runner throws only CancellationError
            return interrupted
        }

        let profile: ExportProfile = keyFile == nil ? .userJSON : .corpus
        let redaction = keyFile.map { Redaction(profile: .corpus, key: $0.key) } ?? .random(profile: .userJSON)
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: profile, corpusKeyID: keyFile?.id,
            xloptVersion: xloptVersion)
        let data: Data
        switch options.format {
        case .md:
            let renderer = MarkdownRenderer(language: messages.localizer.language, sections: ReportSections.release01)
            data = Data(renderer.render(report, redaction: redaction).utf8)
        case .json:
            do {
                data = try ReportExport.encode(report, redaction: redaction, topics: ProblemCatalog.topics)
            } catch {
                return Outcome(exitCode: ExitCode.software, errors: [messages.error("cli.error.encoding")])
            }
        }
        if Task.isCancelled { return interrupted }

        var outcome = Outcome(exitCode: exitCode(for: result.snapshot))
        if let output {
            do {
                try output.write(data)
            } catch is CancellationError {
                return interrupted
            } catch let refusal as OutputFile.Refusal {
                return refused(refusal)
            } catch {
                return Outcome(
                    exitCode: ExitCode.cannotCreate,
                    errors: [messages.error("cli.error.writeFailed", [output.path])])
            }
        } else {
            outcome.output = data
        }
        if options.verbose {
            diagnostics(messages.error("cli.verbose.total", [milliseconds(since: start)]))
        }
        return outcome
    }

    private func analyze(since start: ContinuousClock.Instant) async throws -> AnalysisResult {
        let verbose = options.verbose
        let runner = AnalysisRunner(
            analyzers: analyzers, limits: ReadLimits(), log: StandardErrorLog(verbose: verbose, write: diagnostics))
        let started = Mutex<[ModuleID: ContinuousClock.Instant]>([:])
        return try await runner.run(URL(filePath: options.file)) { [messages, diagnostics] event in
            guard verbose else { return }
            switch event {
            case .preflightFinished(let verdict):
                diagnostics(
                    messages.error("cli.verbose.preflight", [verdict.rawValue, milliseconds(since: start)]))
            case .moduleStarted(let id):
                started.withLock { $0[id] = .now }
            case .moduleFinished(let id, _):
                let begin = started.withLock { $0[id] } ?? start
                diagnostics(messages.error("cli.verbose.module", [id.rawValue, milliseconds(since: begin)]))
            }
        }
    }

    private func exitCode(for snapshot: WorkbookSnapshot) -> Int32 {
        if !snapshot.policy.canAnalyze { return ExitCode.rejected }
        let failed = snapshot.modules.contains { if case .failed = $0.status { true } else { false } }
        return failed ? ExitCode.moduleFailed : ExitCode.success
    }

    private var interrupted: Outcome {
        Outcome(exitCode: ExitCode.interrupted, errors: [messages.error("cli.error.interrupted")])
    }

    private func refused(_ refusal: OutputFile.Refusal) -> Outcome {
        let message =
            switch refusal {
            case .isInput: messages.error("cli.error.outIsInput")
            case .isKey: messages.error("cli.error.outIsKey")
            case .exists: messages.error("cli.error.outExists", [options.out ?? ""])
            case .noFolder(let path): messages.error("cli.error.folderNotWritable", [path])
            // there is no other output file, and any extension will do
            case .notFile, .isWorkbook, .wrongExtension:
                messages.error("cli.error.outNotFile", [options.out ?? ""])
            }
        return Outcome(exitCode: ExitCode.cannotCreate, errors: [message])
    }
}

/// Whole milliseconds, for `--verbose` only: no time goes into a report.
private func milliseconds(since start: ContinuousClock.Instant) -> String {
    let (seconds, attoseconds) = (ContinuousClock.now - start).components
    return String(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
}

private struct StandardErrorLog: CoreLog {
    let verbose: Bool
    let write: @Sendable (String) -> Void

    func debug(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }

    func warning(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }
}
