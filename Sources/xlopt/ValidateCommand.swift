import Foundation
import XLPackage
import XLReport

/// `xlopt validate <source> <copy>` (design 3.2, section 5.6): two workbooks compared without a plan. Both are only
/// read. Exit codes: 0 no differences, 6 there are some, 2 a file cannot be compared or a part of it cannot be read,
/// 64 usage, 70 internal, 73 the report or the list cannot be written, 130 interrupted.
struct ValidateCommand {
    let options: ValidateOptions
    let messages: Messages
    let diagnostics: @Sendable (String) -> Void

    func run() async -> Outcome {
        let start = ContinuousClock.now
        let books = [(options.source, options.copy), (options.copy, options.source)]
        // neither file replaces one of the two workbooks, nor the list the report
        let files = options.report.map { path in
            books.map {
                OutputFile(path: path, input: $0, other: $1, keyFile: nil, overwrite: options.overwrite)
            }
        }
        let listFiles = options.removedList.map { path in
            books.map {
                OutputFile(
                    path: path, input: $0, other: $1, keyFile: nil, workbook: options.report,
                    overwrite: options.overwrite)
            }
        }
        do throws(OutputFile.Refusal) {
            for file in files ?? [] { try file.check() }
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(error)])
        }
        do throws(OutputFile.Refusal) {
            for file in listFiles ?? [] { try file.check() }
        } catch {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [listRefusal(error)])
        }
        let (first, second) = (FileIdentity(path: options.source), FileIdentity(path: options.copy))
        if let first, first == second {
            return Outcome(exitCode: ExitCode.usage, errors: [messages.error("cli.validate.error.sameFile")])
        }

        let log = ValidateLog(verbose: options.verbose, write: diagnostics)
        let source = await preflight(URL(filePath: options.source), limits: ReadLimits(), log: log)
        let copy = await preflight(URL(filePath: options.copy), limits: ReadLimits(), log: log)
        if Task.isCancelled { return interrupted }
        var refused: [String] = []
        for (book, key) in [(source, "source"), (copy, "copy")] where !BookComparison.canRead(book) {
            let isBinary = book.context != nil && book.format.kind == .xlsb
            refused.append(messages.error("cli.validate.error.\(key).\(isBinary ? "binary" : "rejected")"))
        }
        guard refused.isEmpty else { return Outcome(exitCode: ExitCode.rejected, errors: refused) }

        let answer: BookComparisonAnswer
        do throws(CancellationError) {
            guard let compared = try await BookComparison.answer(source: source, copy: copy) else {
                return Outcome(exitCode: ExitCode.software, errors: [messages.error("cli.error.encoding")])
            }
            answer = compared
        } catch {
            return interrupted
        }
        let sheets = (source.context?.sheets.entries ?? []).compactMap { entry -> ComparisonSheet? in
            guard let part = entry.part, case .value(let name) = entry.name else { return nil }
            return ComparisonSheet(part: part, name: name)
        }
        let tabs = (source.context?.sheets.entries ?? []).compactMap { entry -> ComparisonTab? in
            guard let index = entry.index, case .value(let name) = entry.name else { return nil }
            return ComparisonTab(index: index, name: name)
        }
        let report = ComparisonReport(
            xloptVersion: xloptVersion, source: book(options.source, source), copy: book(options.copy, copy),
            sheets: sheets, tabs: tabs, result: answer.result)
        if options.verbose {
            diagnostics(messages.error("cli.verbose.total", [milliseconds(since: start)]))
        }
        // one key: an address has one hash in the report and in the list
        let redaction = Redaction.random(profile: .userJSON)
        if let listFiles, let file = listFiles.first {
            let renderer = RemovedListRenderer(
                language: messages.localizer.language, redaction: redaction,
                sheets: Dictionary(tabs.map { ($0.index, $0.name) }, uniquingKeysWith: { first, _ in first }))
            do {
                let data = try renderer.file(answer.removed, from: source)
                for file in listFiles { try file.check() }
                try file.write(data)
            } catch is CancellationError {
                return interrupted
            } catch let refused as OutputFile.Refusal {
                return Outcome(exitCode: ExitCode.cannotCreate, errors: [listRefusal(refused)])
            } catch {
                if Task.isCancelled { return interrupted }
                return Outcome(
                    exitCode: ExitCode.cannotCreate,
                    errors: [messages.error("cli.validate.error.listWriteFailed", [file.path])])
            }
        }
        return deliver(report, redaction, to: files)
    }

    private func book(_ path: String, _ result: PreflightResult) -> ComparisonBook {
        ComparisonBook(
            name: SensitiveText(value: URL(filePath: path).lastPathComponent, sensitivity: .userName),
            size: result.context?.index.fileSize, format: result.format)
    }

    private func deliver(_ report: ComparisonReport, _ redaction: Redaction, to files: [OutputFile]?) -> Outcome {
        let data: Data
        switch options.format {
        case .md:
            let renderer = ComparisonRenderer(language: messages.localizer.language)
            data = Data(renderer.render(report, redaction: redaction).utf8)
        case .json:
            do {
                data = try ReportExport.document(report, redaction: redaction)
            } catch {
                return Outcome(exitCode: ExitCode.software, errors: [messages.error("cli.error.encoding")])
            }
        }
        if Task.isCancelled { return interrupted }
        let code =
            switch report.result.outcome {
            case .same: ExitCode.success
            case .different: ExitCode.validationFailed
            case .incomplete: ExitCode.rejected
            }
        guard let files, let file = files.first else { return Outcome(exitCode: code, output: data) }
        do {
            // `write` checks its own input again, the other workbook is checked here
            for file in files { try file.check() }
            try file.write(data)
        } catch is CancellationError {
            return interrupted
        } catch let refused as OutputFile.Refusal {
            return Outcome(exitCode: ExitCode.cannotCreate, errors: [refusal(refused)])
        } catch {
            return Outcome(
                exitCode: ExitCode.cannotCreate, errors: [messages.error("cli.error.reportWriteFailed", [file.path])])
        }
        return Outcome(exitCode: code)
    }

    private var interrupted: Outcome {
        Outcome(exitCode: ExitCode.interrupted, errors: [messages.error("cli.error.interrupted")])
    }

    private func listRefusal(_ refusal: OutputFile.Refusal) -> String {
        switch refusal {
        case .isInput: messages.error("cli.validate.error.listIsInput")
        case .isWorkbook: messages.error("cli.validate.error.listIsReport")
        case .exists: messages.error("cli.optimize.error.listExists", [options.removedList ?? ""])
        case .noFolder(let path): messages.error("cli.error.folderNotWritable", [path])
        case .notFile, .isKey, .wrongExtension:
            messages.error("cli.validate.error.listNotFile", [options.removedList ?? ""])
        }
    }

    private func refusal(_ refusal: OutputFile.Refusal) -> String {
        switch refusal {
        case .isInput: messages.error("cli.validate.error.reportIsInput")
        // there is no key and no output workbook here
        case .noFolder(let path): messages.error("cli.error.folderNotWritable", [path])
        case .notFile, .isKey, .isWorkbook, .wrongExtension:
            messages.error("cli.error.reportNotFile", [options.report ?? ""])
        case .exists: messages.error("cli.error.reportExists", [options.report ?? ""])
        }
    }
}

/// Whole milliseconds, for `--verbose` only: no time goes into a report.
private func milliseconds(since start: ContinuousClock.Instant) -> String {
    let (seconds, attoseconds) = (ContinuousClock.now - start).components
    return String(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
}

private struct ValidateLog: CoreLog {
    let verbose: Bool
    let write: @Sendable (String) -> Void

    func debug(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }

    func warning(_ message: @autoclosure () -> String) {
        if verbose { write("xlopt: " + TextSafety.line(message())) }
    }
}
