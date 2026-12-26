import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// The life of the corrected file: every row of the table of design 7.1 §2 (T16), on the fixtures of REPAIR-001, with
// the real module, the real writes and the real diagnosis. L2 of content is a stand-in.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct PassingCheck: ContentChecking {
    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report {
        ContentL2Report(checkedParts: 1, differences: fixes.count, failures: [])
    }
}

private struct Diagnosis: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] {
        guard let package = result.package, let context = result.context,
            let output = try? await OpeningAnalyzer().analyze(package, context: context), !output.report.isPartial
        else { return [.unreadable(nil)] }
        return output.report.entries.map {
            .causeRemains(FindingCode(rawValue: "A-09.\($0.rule.rawValue)"), count: $0.count)
        }
    }
}

/// The diagnosis, and what it was given.
private struct Watched: ResultAudit {
    let seen: @Sendable (AnalysisMemo) -> Void
    func audit(_ result: PreflightResult) async -> [AuditFailure] {
        if let context = result.context { seen(context.memo) }
        return await Diagnosis().audit(result)
    }
}

/// Waits until its task is cancelled, for ten seconds at most.
private func holdUntilCancelled() async {
    for _ in 0..<5000 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
}

/// The real first write, counted, with something done before or after it.
private final class Writer: ContentWriting {
    private let count = Mutex(0)
    private let error: ContentError?
    private let after: @Sendable (URL) async -> Void

    init(error: ContentError? = nil, after: @escaping @Sendable (URL) async -> Void = { _ in }) {
        self.error = error
        self.after = after
    }

    var writes: Int { count.withLock { $0 } }

    func write(
        _ request: ContentWriteRequest, source: PreflightResult, progress: any ExecutionProgress
    ) async throws(ContentError) -> CorrectedFile {
        count.withLock { $0 += 1 }
        if let error { throw error }
        let made = try await ContentExecution(check: PassingCheck()).write(request, source: source, progress: progress)
        await after(request.file)
        return made
    }
}

private struct ScriptedFixer: ContentFixer {
    let id = ModuleID(rawValue: "STUB")
    let mode = ContentMode.repair
    let script: @Sendable (AnalysisContext) async throws -> ContentProposal

    func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal {
        try await script(context)
    }
}

/// What the receiver was told; may cancel the running task at a phase.
private final class Progress: RepairProgressReceiver {
    private let events = Mutex<[RepairProgress]>([])
    private let files = Mutex<[URL?]>([])
    private let cancelAt: RepairPhase?

    init(cancelAt: RepairPhase? = nil) { self.cancelAt = cancelAt }

    var all: [RepairProgress] { events.withLock { $0 } }
    var temporaryFiles: [URL?] { files.withLock { $0 } }

    func report(_ progress: RepairProgress) {
        events.withLock { $0.append(progress) }
        if progress.phase == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    }

    func temporaryFile(_ url: URL?) { files.withLock { $0.append(url) } }
}

/// The workbook of a person, and a temporary folder of its own for the program.
private final class Desk: Sendable {
    let folder: URL
    let source: URL
    let temporary: URL
    let workspace: RepairWorkspace
    let writer: Writer

    init(_ fixture: String = "REPAIR-001/pos_two_causes.xlsx", writer: Writer = Writer()) throws {
        let manager = FileManager.default
        folder = manager.temporaryDirectory.appending(path: "xlopt-repair-\(UUID().uuidString)")
        temporary = folder.appending(path: "tmp")
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true)
        let original = Fixtures.url(fixture)
        source = folder.appending(path: "book").appendingPathExtension(original.pathExtension)
        try manager.copyItem(at: original, to: source)
        workspace = RepairWorkspace(in: temporary)
        self.writer = writer
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var target: URL { folder.appending(path: "book (fixed)").appendingPathExtension(source.pathExtension) }

    /// All that is in the temporary folder now, folders too.
    var leftovers: [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: temporary.path)) ?? ["no folder"]
    }

    func session(_ fixer: any ContentFixer = RepairFixer()) async throws -> RepairSession {
        try RepairSession(
            source: await preflight(source, limits: ReadLimits(), log: SilentLog()), sourceURL: source, fixer: fixer,
            optimizers: ModuleCatalog.optimizers05, audit: Diagnosis(), writer: writer, workspace: workspace)
    }

    func data(_ url: URL? = nil) throws -> Data { try Data(contentsOf: url ?? source) }

    func save(
        _ book: RepairedBook, _ selection: Set<OpportunityID> = [], granted: Set<WriteConfirmation> = [],
        to target: URL? = nil, progress: any ExecutionProgress = NoExecutionProgress()
    ) async throws(ExecutionError) -> ExecutionReport {
        try await book.optimization.execute(
            selection, granted: granted, to: .sibling(target ?? self.target, overwrite: false), progress: progress)
    }
}

extension RepairSession {
    fileprivate func repairAll(
        _ answers: ContentAnswers = ContentAnswers(), granted: Set<WriteConfirmation> = [],
        progress: any RepairProgressReceiver = NoRepairProgress()
    ) async throws(ContentError) -> RepairedBook {
        try await repair(answers, accepted: Set(ConsentKind.allCases), granted: granted, progress: progress)
    }
}

private let otherAnswers = ContentAnswers(sheetNames: [.part(PartName(rawValue: "/xl/worksheets/sheet1.xml")): "Other"])

private struct Canceller: ExecutionProgress {
    let phase: ExecutionPhase
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if phase == self.phase { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private struct AtWriting: ExecutionProgress {
    let action: @Sendable () -> Void
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if phase == .writing, done == 0 { action() }
    }
}

/// An added attribute that changes nothing: a fix for a workbook without a cause.
private func harmlessFix(_ context: AnalysisContext) throws -> ContentProposal {
    let sheet = try #require(context.sheets.entries.first?.part)
    let edit = ContentEdit(
        part: sheet, site: .node([]), operation: .setAttribute(XMLName(nil, "fixed"), "1"))
    return ContentProposal(
        fixes: [ContentFix(id: FixID(.elementOrder, 0), place: .workbook, loss: .none, edits: [edit])])
}

// What is stopped and how: `RepairSessionTests` look at what is left, `RepairClockTests` at the time.

/// Cancels the repair at a phase; the time until it has stopped.
private func cancelling(_ phase: RepairPhase) async throws -> Duration {
    let desk = try Desk()
    let session = try await desk.session()
    let progress = Progress(cancelAt: phase)
    let clock = ContinuousClock()
    let start = clock.now
    await #expect(throws: ContentError.cancelled) { try await session.repairAll(progress: progress) }
    let taken = clock.now - start
    #expect(progress.all.last?.phase == phase)
    #expect(desk.leftovers.isEmpty)
    // the checkboxes are as they were: the next one goes through
    _ = try await session.repairAll()
    return taken
}

/// Cancels the task that waits for the list; the time until it has heard.
private func cancellingTheCaller() async throws -> Duration {
    let desk = try Desk()
    let started = Mutex(false)
    let session = try await desk.session(
        ScriptedFixer { _ in
            started.withLock { $0 = true }
            await holdUntilCancelled()
            try Task.checkCancellation()
            return ContentProposal(fixes: [])
        })
    let task = Task { () -> ContentError? in
        do throws(ContentError) { _ = try await session.proposal(ContentAnswers()) } catch { return error }
        return nil
    }
    while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
    let clock = ContinuousClock()
    let cancelled = clock.now
    task.cancel()
    #expect(await task.value == .cancelled)
    return clock.now - cancelled
}

/// Discards the session in the middle of a write; the time that took.
private func discardingAWrite() async throws -> Duration {
    let started = Mutex(false)
    let writer = Writer { _ in
        started.withLock { $0 = true }
        await holdUntilCancelled()
    }
    let desk = try Desk(writer: writer)
    let session = try await desk.session()
    let task = Task { () -> ContentError? in
        do throws(ContentError) { _ = try await session.repairAll() } catch { return error }
        return nil
    }
    while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
    #expect(!desk.leftovers.isEmpty)
    let clock = ContinuousClock()
    let start = clock.now
    await session.discard()
    let taken = clock.now - start
    #expect(desk.leftovers.isEmpty)
    #expect(await task.value == .cancelled)
    return taken
}

/// Cancels or discards while the write does not listen; the time until the caller is free.
private func givingUpWork(byDiscard: Bool) async throws -> Duration {
    let started = Mutex(false)
    let mayGoOn = Mutex(false)
    let tried = Mutex(false)
    let writer = Writer { file in
        guard !started.withLock({ $0 }) else { return }
        started.withLock { $0 = true }
        while !mayGoOn.withLock({ $0 }) { try? await Task { try await Task.sleep(for: .milliseconds(2)) }.value }
        #expect(throws: (any Error).self) { try Data([1]).write(to: file) }
        tried.withLock { $0 = true }
    }
    let desk = try Desk(writer: writer)
    let session = try await desk.session()
    let progress = Progress()
    let task = Task { () -> ContentError? in
        do throws(ContentError) { _ = try await session.repairAll(progress: progress) } catch { return error }
        return nil
    }
    while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
    let clock = ContinuousClock()
    let start = clock.now
    if byDiscard { await session.discard() } else { task.cancel() }
    #expect(await task.value == .cancelled)
    let taken = clock.now - start
    #expect(desk.leftovers.isEmpty)
    #expect(progress.temporaryFiles.last == .some(nil))
    let heard = progress.all.count

    // the next one waits until the first is really over
    async let next = session.repairAll()
    try await Task.sleep(for: .milliseconds(20))
    #expect(desk.writer.writes == 1)
    mayGoOn.withLock { $0 = true }
    let book = try await next
    #expect(tried.withLock { $0 })
    #expect(progress.all.count == heard)
    _ = try await desk.save(book)
    await session.discard()
    #expect(desk.leftovers.isEmpty)
    return taken
}

@Suite struct RepairSessionTests {
    // MARK: The chain

    @Test func theTwoWritesAreLinkedByTheirHashesAndSizes() async throws {
        let desk = try Desk()
        let before = try desk.data()
        let session = try await desk.session()
        let book = try await session.repairAll()
        #expect(book.report.fixes.count >= 2)
        #expect(book.preflight.policy.writeBlockers.isEmpty)
        let saved = try await desk.save(book, await book.optimization.proposals().defaultSelection)
        #expect(saved.sourceSHA256 == book.report.correctedSHA256)
        #expect(saved.sourceSize == book.report.correctedSize)

        let shown = saved.measured(from: book.report)
        #expect(shown.sourceSize == Int64(before.count))
        #expect(shown.resultSize == Int64(try desk.data(desk.target).count))
        #expect(shown.sourceSHA256 == book.report.sourceSHA256)
        #expect(try desk.data() == before)
    }

    /// The figures of the next screen are ready: nothing is compressed for them again.
    @Test func theFiguresAreMeasuredWithinTheRepair() async throws {
        let desk = try Desk()
        let book = try await desk.session().repairAll()
        let log = await book.optimization.compressionLog
        #expect(!log.isEmpty)
        _ = try await book.optimization.estimateAll()
        #expect(await book.optimization.compressionLog == log)
    }

    /// The optimization goes on with the workbook the diagnosis has read: the passes over the sheets are not repeated.
    @Test func theDiagnosedWorkbookIsTheOneThatIsOptimized() async throws {
        let desk = try Desk()
        let memos = Mutex<[AnalysisMemo]>([])
        let session = try RepairSession(
            source: await preflight(desk.source, limits: ReadLimits(), log: SilentLog()), sourceURL: desk.source,
            fixer: RepairFixer(), optimizers: ModuleCatalog.optimizers05,
            audit: Watched { memo in memos.withLock { $0.append(memo) } }, workspace: desk.workspace)
        let book = try await session.repairAll()
        #expect(memos.withLock { $0.count } == 1)
        let read = try #require(memos.withLock { $0.first })
        #expect(book.preflight.context?.memo === read)
        // the copy is a file of its own and is read as one
        _ = try await desk.save(book)
        #expect(memos.withLock { $0.count } == 2 && memos.withLock { $0.last } !== read)
    }

    @Test func aFileReplacedByAnotherAfterTheChecksIsRefused() async throws {
        let writer = Writer { file in
            let data = try? Data(contentsOf: file)
            try? data?.write(to: file, options: .atomic)
        }
        let desk = try Desk(writer: writer)
        let session = try await desk.session()
        await #expect(throws: ContentError.execution(.sourceChanged)) { try await session.repairAll() }
        #expect(desk.leftovers.isEmpty)
    }

    @Test func aFileThatIsNotTheCheckedOneIsRefused() async throws {
        let writer = Writer { file in
            // the same workbook, other bytes: the source itself
            let source = file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "book.xlsx")
            try? Data(contentsOf: source).write(to: file)
        }
        let desk = try Desk(writer: writer)
        let session = try await desk.session()
        await #expect(throws: ContentError.execution(.sourceChanged)) { try await session.repairAll() }
        #expect(desk.leftovers.isEmpty)
    }

    @Test func aFileReplacedBeforeTheSecondWriteIsRefused() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        let book = try await session.repairAll(progress: progress)
        let file = try #require(progress.temporaryFiles.last ?? nil)
        var bytes = try desk.data(file)
        bytes[bytes.count / 2] ^= 1
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: bytes)
        try handle.close()
        await #expect(throws: ExecutionError.self) { try await desk.save(book) }
        #expect(!FileManager.default.fileExists(atPath: desk.target.path))
    }

    /// No CRC knows the time in the header of an entry: only the hash of the whole file does.
    @Test func aByteOfAHeaderChangedBetweenTheWritesIsRefused() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        let book = try await session.repairAll(progress: progress)
        let file = try #require(progress.temporaryFiles.last ?? nil)
        @Sendable func flip() throws {
            var bytes = try desk.data(file)
            bytes[10] ^= 1
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: bytes)
            try handle.close()
        }
        try flip()
        await #expect(throws: ExecutionError.sourceChanged) { try await desk.save(book) }
        try flip()
        // after the first look, while the copy is being written
        await #expect(throws: ExecutionError.sourceChanged) {
            try await desk.save(book, progress: AtWriting { try? flip() })
        }
        #expect(!FileManager.default.fileExists(atPath: desk.target.path))
        try flip()
        _ = try await desk.save(book)
        await session.discard()
    }

    // MARK: Where the file lies

    @Test func theFileLiesInAFolderOfThisProcessAndGoesWithDiscard() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        _ = try await session.repairAll(progress: progress)
        let file = try #require(progress.temporaryFiles.last ?? nil)
        #expect(file.lastPathComponent == "corrected.xlsx")
        #expect(desk.leftovers.count == 3)
        let process = desk.workspace.folder.lastPathComponent
        #expect(process.hasPrefix("sheetslim-repair-\(ProcessInfo.processInfo.processIdentifier)-"))
        #expect(file.path.contains(process))
        for (url, mode) in [
            (file, 0o600), (file.deletingLastPathComponent(), 0o700), (desk.workspace.folder, 0o700),
        ] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.posixPermissions] as? Int == mode)
        }
        await session.discard()
        #expect(desk.leftovers.isEmpty)
        #expect(progress.temporaryFiles.last == .some(nil))
    }

    /// At the end of the process somebody may still write into the folder.
    @Test func aClosedWorkspaceIsEmptiedUnderTheHandsOfAWriter() async throws {
        let desk = try Desk()
        let folder = try desk.workspace.makeFolder()
        let isOver = Mutex(false)
        let writer = Task.detached {
            var number = 0
            while !isOver.withLock({ $0 }) {
                number += 1
                try? Data("a".utf8).write(to: folder.url.appending(path: "\(number)"))
            }
        }
        while try FileManager.default.contentsOfDirectory(atPath: folder.url.path).count < 50 { usleep(100) }
        desk.workspace.close()
        #expect(desk.leftovers.isEmpty)
        usleep(20_000)
        isOver.withLock { $0 = true }
        await writer.value
        #expect(throws: ContentError.self) { try desk.workspace.makeFolder() }
        #expect(desk.leftovers.isEmpty)
        folder.remove()
    }

    @Test func aDroppedSessionLeavesNoFile() async throws {
        let desk = try Desk()
        do {
            let session = try await desk.session()
            _ = try await session.repairAll()
            #expect(!desk.leftovers.isEmpty)
            withExtendedLifetime(session) {}
        }
        for _ in 0..<500 where !desk.leftovers.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(desk.leftovers.isEmpty)
    }

    @Test func twoWorkbooksDoNotRemoveEachOthersFile() async throws {
        let desk = try Desk()
        let (first, second) = (try await desk.session(), try await desk.session())
        _ = try await first.repairAll()
        let book = try await second.repairAll()
        await first.discard()
        _ = try await desk.save(book)
        await second.discard()
        #expect(desk.leftovers.isEmpty)
    }

    @Test func whatAProcessThatIsGoneLeftIsRemovedAndNothingElse() async throws {
        let desk = try Desk()
        let finished = Process()
        finished.executableURL = URL(filePath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        let gone = "sheetslim-repair-\(finished.processIdentifier)-\(UUID().uuidString)"
        let kept = [
            "sheetslim-repair-\(getppid())-\(UUID().uuidString)",  // runs
            "sheetslim-repair-1-\(UUID().uuidString)",  // runs, of another user
            "sheetslim-repair-\(getpid())-\(UUID().uuidString)",  // this process, another session of it
            "sheetslim-repair-\(finished.processIdentifier)-mine",
            "sheetslim-repair-0\(finished.processIdentifier)-\(UUID().uuidString)",
            "other-\(finished.processIdentifier)-\(UUID().uuidString)",
        ]
        let manager = FileManager.default
        for name in kept + [gone] {
            let folder = desk.temporary.appending(path: name)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appending(path: "corrected.xlsx"))
        }
        // a link with such a name leads to the folder of a person
        let link = "sheetslim-repair-\(finished.processIdentifier)-\(UUID().uuidString)"
        let personal = desk.folder.appending(path: "personal")
        try manager.createDirectory(at: personal, withIntermediateDirectories: false)
        try Data([1]).write(to: personal.appending(path: "file"))
        try manager.createSymbolicLink(at: desk.temporary.appending(path: link), withDestinationURL: personal)

        // the first corrected file cleans up
        let session = try await desk.session()
        _ = try await session.repairAll()
        await session.discard()
        #expect(Set(try manager.contentsOfDirectory(atPath: desk.temporary.path)) == Set(kept + [link]))
        #expect(manager.fileExists(atPath: personal.appending(path: "file").path))
        RepairWorkspace.removeLeftovers(in: desk.temporary)
        #expect(Set(try manager.contentsOfDirectory(atPath: desk.temporary.path)) == Set(kept + [link]))
    }

    // MARK: Errors and cancellation of the first write

    @Test func aFailedWriteLeavesNothingAndMayBeRepeated() async throws {
        let full = ContentError.execution(.diskFull(needed: 20, available: 10))
        let desk = try Desk(writer: Writer(error: full))
        let session = try await desk.session()
        for _ in 0..<2 {
            let progress = Progress()
            await #expect(throws: full) { try await session.repairAll(progress: progress) }
            #expect(desk.leftovers.isEmpty)
            #expect(progress.temporaryFiles.last == .some(nil))
        }
        #expect(desk.writer.writes == 2)
    }

    @Test func aFolderThatCannotBeMadeIsAnErrorOfTheDisk() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        try FileManager.default.removeItem(at: desk.temporary)
        await #expect(throws: ContentError.execution(.io(errno: ENOENT))) { try await session.repairAll() }
        #expect(desk.writer.writes == 0)
    }

    @Test(arguments: RepairPhase.allCases) func cancellingAPhaseLeavesNothing(_ phase: RepairPhase) async throws {
        _ = try await cancelling(phase)
    }

    @Test func cancellingTheCallerReachesTheList() async throws {
        _ = try await cancellingTheCaller()
    }

    /// Another workbook or the end of the program, in the middle of a write.
    @Test func discardStopsWhatRunsAndWaitsForIt() async throws {
        _ = try await discardingAWrite()
    }

    /// A large part is being compressed and does not listen: nobody waits for it, and it has nowhere to write.
    @Test(arguments: [false, true]) func workThatCannotBeStoppedIsGivenUp(byDiscard: Bool) async throws {
        _ = try await givingUpWork(byDiscard: byDiscard)
    }

    // MARK: The second write

    @Test func aStoppedSecondWriteKeepsTheCorrectedFile() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        let book = try await session.repairAll()
        let file = desk.leftovers
        for phase in [ExecutionPhase.writing, .validating] {
            // a task of its own: it is the one that is cancelled
            let stopped = Task { try await desk.save(book, progress: Canceller(phase: phase)) }
            await #expect(throws: ExecutionError.cancelled) { try await stopped.value }
        }
        await #expect(throws: ExecutionError.targetIsSource) { try await desk.save(book, to: desk.source) }
        #expect(desk.leftovers == file)
        #expect(!FileManager.default.fileExists(atPath: desk.target.path))
        _ = try await desk.save(book)
        #expect(desk.writer.writes == 1)
    }

    @Test func withNothingToSaveTheCopyIsTheCorrectedFile() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        let book = try await session.repairAll(progress: progress)
        _ = try await desk.save(book)
        #expect(try desk.data(desk.target) == desk.data(try #require(progress.temporaryFiles.last ?? nil)))
    }

    /// The first write has compressed the corrected parts with the same codec: once is enough.
    @Test func aCorrectedPartIsNotCompressedAgain() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        let book = try await session.repairAll()
        let estimate = try await book.optimization.estimateAll()
        let log = Set(await book.optimization.compressionLog.filter { $0.action == .recompressIfSmaller }.map(\.part))
        let corrected = Set(book.report.fixes.flatMap(\.edits).map(\.part.asciiLowercased))
        #expect(!corrected.isEmpty && !log.isEmpty)
        #expect(log.isDisjoint(with: corrected))
        for part in estimate.parts where corrected.contains(part.part.asciiLowercased) {
            #expect(part.kind != .recompressed)
        }
    }

    /// NAME-001 may take a name away that was corrected a moment ago.
    @Test func aCorrectedNameMayBeRemovedAsUnused() async throws {
        let desk = try Desk("A-09/pos_name_lo_address.xlsx")
        let session = try await desk.session()
        let book = try await session.repairAll()
        #expect(book.report.fixes.map(\.kind) == [.nameLostSheet])
        let offered = await book.optimization.proposals()
        #expect(offered.opportunities.contains { $0.id.rawValue.hasPrefix("NAME-001") })
        _ = try await desk.save(
            book, Set(offered.opportunities.map(\.id)), granted: Set(WriteConfirmation.allCases))
        #expect(FileManager.default.fileExists(atPath: desk.target.path))
    }

    // MARK: Other answers

    @Test func theFileBelongsToItsAnswers() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        let first = try await session.repairAll(progress: progress)
        let again = Progress()
        let same = try await session.repairAll(progress: again)
        #expect(same.optimization === first.optimization)
        #expect(desk.writer.writes == 1)
        #expect(again.all.last?.fraction == 1)

        _ = try await session.repairAll(otherAnswers)
        #expect(desk.writer.writes == 2)
        #expect(progress.temporaryFiles.last == .some(nil))
        #expect(desk.leftovers.count == 3, "only the new one")
    }

    @Test func aFileThatIsGoneIsWrittenAgain() async throws {
        let desk = try Desk()
        let progress = Progress()
        let session = try await desk.session()
        _ = try await session.repairAll(progress: progress)
        try FileManager.default.removeItem(at: try #require(progress.temporaryFiles.last ?? nil))
        let book = try await session.repairAll()
        #expect(desk.writer.writes == 2)
        _ = try await desk.save(book)
    }

    @Test func twoCallsAtOnceMakeOneFile() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        async let first = session.repairAll()
        async let second = session.repairAll()
        let books = try await [first, second]
        #expect(books[0].optimization === books[1].optimization)
        #expect(desk.writer.writes == 1)
    }

    // MARK: The source

    @Test func aSourceReplacedBeforeTheFirstWriteIsRefused() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        _ = try await session.proposal(ContentAnswers())
        // a new file beside the open one never has its number
        let other = desk.folder.appending(path: "other")
        try desk.data().write(to: other)
        _ = try FileManager.default.replaceItemAt(desk.source, withItemAt: other)
        await #expect(throws: ContentError.execution(.sourceChanged)) { try await session.repairAll() }
        #expect(desk.writer.writes == 0)
        #expect(desk.leftovers.isEmpty)
    }

    @Test func aSourceChangedInItsPlaceBeforeTheSecondCommitIsRefused() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        let book = try await session.repairAll()
        let handle = try FileHandle(forWritingTo: desk.source)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        await #expect(throws: ExecutionError.sourceChanged) { try await desk.save(book) }
        #expect(!FileManager.default.fileExists(atPath: desk.target.path))
    }

    // MARK: Checkboxes and confirmations

    @Test func withoutACheckboxNothingBegins() async throws {
        let desk = try Desk()
        let session = try await desk.session()
        let wanted = try await session.proposal(ContentAnswers()).consents().map(\.kind)
        await #expect(throws: ContentError.consentMissing(wanted)) {
            try await session.repair(ContentAnswers(), accepted: [], granted: [], progress: NoRepairProgress())
        }
        _ = try await session.repairAll()
        // nor is a file handed out that was made with them
        await #expect(throws: ContentError.consentMissing(wanted)) {
            try await session.repair(ContentAnswers(), accepted: [], granted: [], progress: NoRepairProgress())
        }
        #expect(desk.writer.writes == 1)
    }

    @Test func aSignatureIsConfirmedOnceForBothWrites() async throws {
        let desk = try Desk("F-01/pos_xlsx_signed.xlsx")
        let session = try await desk.session(ScriptedFixer { try harmlessFix($0) })
        await #expect(throws: ContentError.confirmationMissing([.signedPackage])) { try await session.repairAll() }
        #expect(desk.leftovers.isEmpty)
        let granted: Set<WriteConfirmation> = [.signedPackage]
        let book = try await session.repairAll(granted: granted)
        #expect(await book.optimization.proposals().confirmed(granted).confirmations.isEmpty)
        _ = try await desk.save(book, granted: granted)
    }

    // MARK: The list

    @Test func aListThatCannotStartComesBackAsItIs() async throws {
        let desk = try Desk()
        let leftover = ContentLeftover(
            cause: FindingCode(rawValue: "A-09.tableName"), reason: .notSupported, place: .workbook)
        let session = try await desk.session(
            ScriptedFixer { ContentProposal(fixes: try harmlessFix($0).fixes, leftovers: [leftover]) })
        #expect(try await session.proposal(ContentAnswers()).leftovers == [leftover])
        await #expect(throws: ContentError.notRepairable([leftover])) { try await session.repairAll() }
        let empty = try await desk.session(ScriptedFixer { _ in ContentProposal(fixes: []) })
        #expect(try await empty.proposal(ContentAnswers()).fixes.isEmpty)
        await #expect(throws: ContentError.nothingToFix) { try await empty.repairAll() }
        #expect(desk.leftovers.isEmpty)
    }

    @Test func aListThatCannotBeWrittenIsKnownBeforeTheFirstCheckbox() async throws {
        let desk = try Desk()
        let id = FixID(.elementOrder, 0)
        let session = try await desk.session(
            ScriptedFixer { _ in
                ContentProposal(fixes: [ContentFix(id: id, place: .workbook, loss: .none, edits: [])])
            })
        await #expect(throws: ContentError.invalidFix(id, .unfitOperation)) {
            try await session.proposal(ContentAnswers())
        }
    }

    @Test(arguments: [
        (PartReadError.io(errno: EIO) as any Error, ContentError.execution(.io(errno: EIO))),
        (PartReadError.crcMismatch, .proposalFailed(nil)), (CancellationError(), .cancelled),
        (ContentError.nothingToFix, .nothingToFix),
    ]) func anErrorOfTheModuleIsNamed(_ thrown: any Error, _ expected: ContentError) async throws {
        let session = try await Desk().session(ScriptedFixer { _ in throw thrown })
        await #expect(throws: expected) { try await session.proposal(ContentAnswers()) }
    }

    @Test func theListIsMadeOncePerAnswers() async throws {
        let count = Mutex(0)
        let desk = try Desk()
        let session = try await desk.session(
            ScriptedFixer {
                count.withLock { $0 += 1 }
                return try harmlessFix($0)
            })
        _ = try await session.proposal(ContentAnswers())
        _ = try await session.proposal(ContentAnswers())
        #expect(count.withLock { $0 } == 1)
        _ = try await session.proposal(otherAnswers)
        #expect(count.withLock { $0 } == 2)
    }

    // MARK: Progress

    @Test func theWayOnlyGoesForward() async throws {
        let desk = try Desk()
        let progress = Progress()
        _ = try await desk.session().repairAll(progress: progress)
        let events = progress.all
        #expect(events.first == RepairProgress(phase: .fixing, fraction: 0))
        #expect(events.last == RepairProgress(phase: .measuring, fraction: 1))
        let order = RepairPhase.allCases
        for (one, next) in zip(events, events.dropFirst()) {
            #expect(one.fraction <= next.fraction)
            let positions = (order.firstIndex(of: one.phase), order.firstIndex(of: next.phase))
            #expect(try #require(positions.0) <= #require(positions.1))
        }
        #expect(Set(events.map(\.phase)) == Set(order))
        #expect(!progress.temporaryFiles.isEmpty)
    }

    // MARK: Whom no repair is offered

    @Test(arguments: [
        ("F-01/pos_xlsb_skeleton.xlsb", ContentError.execution(.sourceNotWritable)),
        ("F-01/pos_xlam_addin.xlam", .execution(.blocked([.addIn]))),
        ("F-01/pos_xlsx_strict.xlsx", .execution(.sourceNotWritable)),
        ("F-01/pos_xlsx_backslash_names.xlsx", .execution(.blocked([.backslashNames]))),
        ("F-01/neg_random.xlsx", .execution(.sourceNotWritable)),
    ]) func aWorkbookNoRepairCanBeSavedForGetsNoSession(_ fixture: String, _ expected: ContentError) async throws {
        let desk = try Desk(fixture)
        await #expect(throws: expected) { try await desk.session() }
    }

    @Test func aLinkToALostPartIsTheOneBlockerThatIsLifted() async throws {
        let desk = try Desk("REPAIR-001/pos_theme_missing.xlsx")
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        #expect(opened.policy.writeBlockers == [.brokenRelationship])
        let session = try await desk.session()
        let book = try await session.repairAll()
        #expect(book.preflight.policy.writeBlockers.isEmpty)
        _ = try await desk.save(book, await book.optimization.proposals().defaultSelection)
    }
}

/// The limits of time of design 7.1 §2. CI runs them apart from the other suites (`CLOCK_TESTS` in `ci.yml`): beside
/// them it is the load of the machine that is measured.
@Suite(.serialized) struct RepairClockTests {
    @Test(arguments: RepairPhase.allCases) func aPhaseStopsSoon(_ phase: RepairPhase) async throws {
        #expect(try await cancelling(phase) < timeLimit(5))
    }

    @Test func theListStopsAtOnce() async throws {
        #expect(try await cancellingTheCaller() < timeLimit(1))
    }

    /// The review measured 244 s for 17 500 arrays when every row was compared with every other.
    @Test func twoLongListsBecomeOne() throws {
        let lists = manyArrays(20_000)
        let clock = ContinuousClock()
        let start = clock.now
        let list = try WorkbookFixer.joined(
            lists.repair, lists.google, lists.report, known: lists.known)
        #expect(clock.now - start < timeLimit(3))
        // an array that would be taken apart by the repair is left, once
        #expect(list.fixes.count == 25_000 && list.leftovers.count == 5_000)
    }

    @Test func aWriteIsDiscardedAtOnce() async throws {
        #expect(try await discardingAWrite() < timeLimit(1))
    }

    @Test(arguments: [false, true]) func workThatDoesNotListenHoldsNobody(byDiscard: Bool) async throws {
        #expect(try await givingUpWork(byDiscard: byDiscard) < timeLimit(1))
    }
}
