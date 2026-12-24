import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
import XLModules
import XLPackage

@testable import xlopt

// Signals. Every test runs in a process of its own, because a signal goes to the whole process, and waits for the
// cancellation itself, never for a time.

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/\(path)")
        .path
}

private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-signal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// Set when the handlers are there: a signal before that ends the process, or is lost.
private let isWatched = Atomic(false)

private func watch(_ task: Task<Outcome, Never>) -> [any DispatchSourceSignal] {
    let sources = Interrupts.cancel(task)
    isWatched.store(true, ordering: .releasing)
    return sources
}

/// Sends the signal and returns when the work has heard of it.
private func interrupt(_ number: Int32) {
    while !isWatched.load(ordering: .acquiring) { sched_yield() }
    kill(getpid(), number)
    while !Task.isCancelled { sched_yield() }
}

/// Runs the work as `main` does and ends the process with its code; 99: a check failed.
private func finish(
    _ folder: URL, _ work: @escaping @Sendable () async -> Outcome, checks: (Outcome, [String: Data]) -> [Bool]
) async -> Never {
    let task = Task { await work() }
    let sources = watch(task)
    let outcome = await task.value
    var files: [String: Data] = [:]
    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
        files[name] = try? Data(contentsOf: folder.appending(path: name))
    }
    try? FileManager.default.removeItem(at: folder)
    for line in outcome.errors { print(line) }
    let passed = !checks(outcome, files).contains(false)
    withExtendedLifetime(sources) { exit(passed ? Interrupts.exitCode(of: outcome) : 99) }
}

private struct InterruptAtWriting: ExecutionProgress {
    let number: Int32
    let base: any ExecutionProgress

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        base.report(phase, done: done, total: total)
        if phase == .writing, done == 0 { interrupt(number) }
    }

    func temporaryFile(_ url: URL?) { base.temporaryFile(url) }
}

private func optimize(_ folder: URL, _ extra: (inout OptimizeOptions) -> Void = { _ in }) -> OptimizeCommand {
    var options = OptimizeOptions(file: fixture("PKG-003/pos_calcchain.xlsx"))
    options.out = folder.appending(path: "out.xlsx").path
    options.report = folder.appending(path: "report.md").path
    options.removedList = folder.appending(path: "removed.txt").path
    extra(&options)
    return OptimizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
}

/// The copy is written, then the signal comes.
private func optimizeAndInterrupt(
    _ command: OptimizeCommand, _ number: Int32, removing folder: URL? = nil
) -> OptimizeCommand {
    var command = command
    command.write = { request, source, integrity, progress async throws(ExecutionError) in
        let report = try await Executor.execute(request, source: source, integrity: integrity, progress: progress)
        if let folder { try? FileManager.default.removeItem(at: folder) }
        interrupt(number)
        return report
    }
    return command
}

private func anonymizeAndInterrupt(
    _ folder: URL, report: URL, _ number: Int32, removing gone: URL? = nil
) -> AnonymizeCommand {
    let options = AnonymizeArguments(
        file: fixture("F-07/pos_cells.xlsx"), out: folder.appending(path: "out.xlsx").path,
        report: report.path)
    var command = AnonymizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
    command.rewrite = { request, source, progress async throws(ExecutionError) in
        let report = try await Executor.rewrite(request, source: source, progress: progress)
        if let gone { try? FileManager.default.removeItem(at: gone) }
        interrupt(number)
        return report
    }
    return command
}

@Suite struct InterruptTests {
    @Test(arguments: [SIGINT, SIGTERM, SIGHUP]) func aSignalCancelsTheWork(number: Int32) async {
        await #expect(processExitsWith: .exitCode(128 + number)) { [number] in
            await finish(FileManager.default.temporaryDirectory.appending(path: "none")) {
                interrupt(number)
                return Outcome(exitCode: ExitCode.interrupted)
            } checks: { _, _ in
                []
            }
        }
    }

    @Test(arguments: [SIGINT, SIGTERM, SIGHUP]) func aSignalWhileWritingLeavesNoFile(number: Int32) async {
        await #expect(processExitsWith: .exitCode(128 + number)) { [number] in
            let folder = try makeFolder()
            var command = optimize(folder)
            command.write = { request, source, integrity, progress async throws(ExecutionError) in
                try await Executor.execute(
                    request, source: source, integrity: integrity,
                    progress: InterruptAtWriting(number: number, base: progress))
            }
            await finish(folder) { [command] in
                await command.run()
            } checks: { outcome, files in
                [files.isEmpty, outcome.errors == ["xlopt: interrupted, nothing was written"]]
            }
        }
    }

    @Test func aSecondSignalRemovesTheTemporaryFile() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appending(path: "half").path
        try Data("x".utf8).write(to: URL(filePath: temporary))
        await #expect(processExitsWith: .exitCode(143)) { [temporary = temporary as String] in
            let task = Task {
                OutputFile.pending.withLock { $0 = temporary }
                interrupt(SIGHUP)
                kill(getpid(), SIGTERM)
                while true { sched_yield() }
                return Outcome(exitCode: ExitCode.success)
            }
            let sources = watch(task)
            _ = await task.value
            withExtendedLifetime(sources) {}
        }
        #expect(!FileManager.default.fileExists(atPath: temporary))
    }

    @Test(arguments: [SIGINT, SIGTERM]) func aSignalAfterTheCopyChangesNothing(number: Int32) async {
        await #expect(processExitsWith: .exitCode(0)) { [number] in
            let folder = try makeFolder()
            let command = optimizeAndInterrupt(optimize(folder), number)
            await finish(folder) {
                await command.run()
            } checks: { outcome, files in
                [files.keys.sorted() == ["out.xlsx", "removed.txt", "report.md"], outcome.errors.isEmpty]
            }
        }
    }

    @Test func aSignalAfterTheCopyAndNoRoomForTheReport() async {
        await #expect(processExitsWith: .exitCode(74)) {
            let folder = try makeFolder()
            let reports = try makeFolder()
            let missing = reports.appending(path: "report.md").path
            let command = optimizeAndInterrupt(optimize(folder) { $0.report = missing }, SIGINT, removing: reports)
            let out = folder.appending(path: "out.xlsx").path
            await finish(folder) {
                await command.run()
            } checks: { outcome, files in
                [
                    files.keys.sorted() == ["out.xlsx", "removed.txt"],
                    outcome.errors == [
                        "xlopt: the report was not written: \(missing)", "xlopt: the copy is written: \(out)",
                    ],
                ]
            }
        }
    }

    @Test func theSameForAnonymize() async {
        await #expect(processExitsWith: .exitCode(0)) {
            let folder = try makeFolder()
            let command = anonymizeAndInterrupt(folder, report: folder.appending(path: "report.md"), SIGINT)
            await finish(folder) {
                await command.run()
            } checks: { outcome, files in
                [files.keys.sorted() == ["out.xlsx", "report.md"], outcome.errors.isEmpty]
            }
        }
        await #expect(processExitsWith: .exitCode(74)) {
            let folder = try makeFolder()
            let reports = try makeFolder()
            let command = anonymizeAndInterrupt(
                folder, report: reports.appending(path: "report.md"), SIGTERM, removing: reports)
            await finish(folder) {
                await command.run()
            } checks: { outcome, files in
                [
                    files.keys.sorted() == ["out.xlsx"], outcome.errors.count == 2,
                    outcome.errors.last?.hasPrefix("xlopt: the anonymized copy is written: ") == true,
                ]
            }
        }
    }

    /// `nohup xlopt …` goes on when the terminal is closed.
    @Test func anIgnoredHangupStaysIgnored() async {
        await #expect(processExitsWith: .exitCode(0)) {
            signal(SIGHUP, SIG_IGN)
            let sources = Interrupts.cancel(Task { Outcome(exitCode: ExitCode.success) })
            exit(sources.count == 2 ? 0 : 99)
        }
    }
}
