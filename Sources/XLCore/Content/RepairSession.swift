import Foundation
import Synchronization

// The life of the corrected file (design 7.1 §2, T16): the list of fixes → the corrected temporary file → an ordinary
// optimization of it. The session writes nothing itself: the first write is `ContentWriting`, the second is `Executor`
// by way of `OptimizationSession`.

/// One workbook that is repaired (or adapted). What is asked of it happens one after another, in the order asked.
/// `discard`, or dropping the session, removes the corrected file: keep the session until the copy is saved.
public actor RepairSession: ContentRepairing {
    private let source: PreflightResult
    private let sourceURL: URL
    private let fixer: any ContentFixer
    private let optimizers: [any Optimizer]
    private let audit: any ResultAudit
    private let measures: Bool
    private let writer: any ContentWriting
    private let workspace: RepairWorkspace
    private let planner: ContentPlanner

    /// The last list, and its plan when there is something to write.
    private struct Listed: Sendable {
        let answers: ContentAnswers
        let proposal: ContentProposal
        let plan: ContentPlan?
    }
    private var listed: Listed?

    /// The corrected file for `answers`.
    private struct Made: Sendable {
        let turn: Int
        let answers: ContentAnswers
        let book: RepairedBook
        let file: URL
        let identity: FileIdentity
        let folder: RepairFolder
        let progress: ProgressRelay
    }
    private var made: Made?
    /// The folder of the file that is being made now.
    private var making: (turn: Int, folder: RepairFolder, progress: ProgressRelay)?

    /// How long a cancelled call waits for the work to stop by itself. A large part that is being compressed cannot be
    /// stopped for seconds: then the folder is removed at once, so whatever still runs has nowhere to write.
    private static let patience = Duration.milliseconds(500)

    /// Ends when all that was asked so far has ended, given up or not.
    private var last: Task<Void, Never>?
    private var cancels: [Int: @Sendable () -> Void] = [:]
    /// The turns so far.
    private var count = 0

    /// Throws for a workbook that no repair can be saved for: `.execution(.sourceNotWritable)` for .xlsb, Strict and a
    /// file that is no workbook, `.execution(.blocked)` with what stands in the way for an add-in and the like. Then
    /// nothing is offered: the program makes no session.
    ///
    /// - Parameters:
    ///   - source: the workbook as it was opened, the one the analysis used.
    ///   - optimizers: for the second step, the optimization of the corrected file.
    ///   - audit: the diagnosis, on the result of both writes.
    ///   - measures: whether `repair` ends with the exact figures of all that can be saved. They cost a compression;
    ///     without questions to ask (`xlopt`) nobody needs them.
    package init(
        source: PreflightResult, sourceURL: URL, fixer: any ContentFixer, optimizers: [any Optimizer],
        audit: any ResultAudit, measures: Bool = true, writer: any ContentWriting = ContentExecution(),
        workspace: RepairWorkspace = .shared
    ) throws(ContentError) {
        planner = try ContentPlanner(source)
        self.source = source
        self.sourceURL = sourceURL
        self.fixer = fixer
        self.optimizers = optimizers
        self.audit = audit
        self.measures = measures
        self.writer = writer
        self.workspace = workspace
    }

    /// What a program that crashed left in the temporary folder. For the start of the program; the first corrected
    /// file does the same.
    public static func removeLeftovers() {
        RepairWorkspace.removeLeftovers(in: FileManager.default.temporaryDirectory)
    }

    /// Removes the corrected files of this process at once, also under the hands of whoever still works on one. For the
    /// very end of the process: no session can make a file after it.
    public static func removeAllFiles() { RepairWorkspace.shared.close() }

    // MARK: ContentRepairing

    /// Also refuses a list that cannot be written (`invalidFix`), before the first checkbox. A list with causes that
    /// stay, an empty one and a too long one come back as they are: they say themselves why there is no repair.
    public func proposal(_ answers: ContentAnswers) async throws(ContentError) -> ContentProposal {
        try await inTurn { session, _ async throws(ContentError) in try await session.list(answers).proposal }
    }

    public func repair(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress: any RepairProgressReceiver
    ) async throws(ContentError) -> RepairedBook {
        try await inTurn { session, turn async throws(ContentError) in
            try await session.make(answers, accepted: accepted, granted: granted, progress: progress, turn: turn)
        }
    }

    /// Cancels what runs and removes the corrected file: when this returns, nothing is left on the disk. The session
    /// stays usable.
    public func discard() async {
        let turns = count
        for cancel in cancels.values { cancel() }
        if let last {
            let end = Outcome<Void>()
            Task {
                await last.value
                end.set(())
            }
            end.set(nil, after: Self.patience)
            _ = await end.value
        }
        // a call that came while this one waited keeps its file
        if let making, making.turn <= turns { giveUp(making.turn) }
        if let made, made.turn <= turns { removeFile() }
    }

    // MARK: One at a time

    private func inTurn<Value: Sendable>(
        _ work: @escaping @Sendable (RepairSession, Int) async throws(ContentError) -> Value
    ) async throws(ContentError) -> Value {
        let previous = last
        count += 1
        let turn = count
        let outcome = Outcome<Result<Value, ContentError>>()
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return outcome.set(.failure(.cancelled)) }
            do throws(ContentError) {
                outcome.set(.success(try await work(self, turn)))
            } catch {
                outcome.set(.failure(error))
            }
        }
        let cancel: @Sendable () -> Void = {
            task.cancel()
            outcome.set(nil, after: Self.patience)
        }
        cancels[turn] = cancel
        last = task
        let result = await withTaskCancellationHandler {
            await outcome.value
        } onCancel: {
            cancel()
        }
        cancels[turn] = nil
        if let result { return try result.get() }
        giveUp(turn)
        throw .cancelled
    }

    /// The work of this turn may still run, but without its folder and unheard.
    private func giveUp(_ turn: Int) {
        guard let making, making.turn == turn else { return }
        making.folder.remove()
        making.progress.fileIsGone()
    }

    // MARK: The list

    private func list(_ answers: ContentAnswers) async throws(ContentError) -> Listed {
        if let listed, listed.answers == answers { return listed }
        let result = try await Self.list(answers, by: fixer, source: source, planner: planner)
        listed = result
        return result
    }

    /// Not on the actor: it reads the whole workbook.
    @concurrent private static func list(
        _ answers: ContentAnswers, by fixer: any ContentFixer, source: PreflightResult, planner: ContentPlanner
    ) async throws(ContentError) -> Listed {
        guard let package = source.package, let context = source.context else {
            throw .execution(.sourceNotWritable)
        }
        let proposal: ContentProposal
        do {
            proposal = try await fixer.propose(package, context: context, answers: answers)
        } catch {
            throw Task.isCancelled ? .cancelled : reason(error)
        }
        if Task.isCancelled { throw .cancelled }
        let plan = proposal.canStart ? try planner.plan(proposal, modes: fixer.modes) : nil
        if Task.isCancelled { throw .cancelled }
        return Listed(answers: answers, proposal: proposal, plan: plan)
    }

    private static func reason(_ error: any Error) -> ContentError {
        switch error {
        case let error as ContentError: error
        case is CancellationError: .cancelled
        case PartReadError.io(let code): .execution(.io(errno: code))
        default: .proposalFailed(nil)
        }
    }

    // MARK: The corrected file

    private func removeFile() {
        guard let made else { return }
        self.made = nil
        made.folder.remove()
        made.progress.fileIsGone()
    }

    private func make(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress receiver: any RepairProgressReceiver, turn: Int
    ) async throws(ContentError) -> RepairedBook {
        let listed = try await list(answers)
        // says itself why there is no plan
        let plan: ContentPlan
        if let known = listed.plan {
            plan = known
        } else {
            plan = try planner.plan(listed.proposal, modes: fixer.modes)
        }
        try ContentPlanner.authorize(plan, accepted: accepted, granted: granted)
        guard let package = source.package as? ZipPackage, let identity = FileIdentity(package.file),
            FileIdentity(url: sourceURL) == identity
        else { throw .execution(.sourceChanged) }

        let progress = ProgressRelay(receiver)
        // the file may be gone: the system empties its temporary folder
        if let made, made.answers == answers, FileIdentity(url: made.file) == made.identity {
            progress.report(.measuring, 1)
            return made.book
        }
        removeFile()

        let folder = try workspace.makeFolder()
        making = (turn, folder, progress)
        defer { making = nil }
        let made: Made
        do throws(ContentError) {
            let request = ContentWriteRequest(
                plan: plan, proposal: listed.proposal, mode: listed.proposal.mode, accepted: accepted, granted: granted,
                source: sourceURL,
                // the extension says the format; the name says nothing about the workbook
                file: folder.url.appending(path: "corrected").appendingPathExtension(sourceURL.pathExtension),
                audit: audit)
            let (book, identity) = try await write(request, size: package.file.size, progress)
            if Task.isCancelled { throw .cancelled }
            made = Made(
                turn: turn, answers: answers, book: book, file: request.file, identity: identity, folder: folder,
                progress: progress)
        } catch {
            folder.remove()
            progress.fileIsGone()
            throw error
        }
        self.made = made
        progress.report(.measuring, 1)
        return made.book
    }

    private func write(
        _ request: ContentWriteRequest, size: Int64, _ progress: ProgressRelay
    ) async throws(ContentError) -> (RepairedBook, FileIdentity) {
        let file = request.file
        progress.report(.fixing, 0)
        progress.expect(file)
        let corrected = try await writer.write(request, source: source, progress: progress)
        progress.temporaryFile(file)
        if Task.isCancelled { throw .cancelled }

        let opened = corrected.opened
        guard let identity = (opened.package as? ZipPackage).flatMap({ FileIdentity($0.file) }),
            FileIdentity(url: file) == identity
        else { throw .execution(.sourceChanged) }
        guard opened.policy.writeBlockers.isEmpty else { throw .execution(.blocked(opened.policy.writeBlockers)) }
        let optimization = OptimizationSession(
            preflight: opened, optimizers: optimizers, sourceURL: file, origin: corrected.origin, audit: audit,
            settled: Self.settled(request.plan, from: source, in: opened), beforeEstimate: {})
        progress.report(.measuring, 0)
        // the file that will be optimized is the file that was checked; the second write uses the same answer
        let integrity: SourceIntegrityReport
        do throws(ExecutionError) { integrity = try await optimization.verifySource() } catch {
            switch error {
            case .cancelled: throw .cancelled
            // every part was in order a moment ago; 0: the file has become shorter
            case .blocked, .io(errno: 0): throw .execution(.sourceChanged)
            default: throw .execution(error)
            }
        }
        guard integrity.sha256 == corrected.sha256 else { throw .execution(.sourceChanged) }
        progress.report(.measuring, 0.2)
        if measures { try await measure(optimization) }
        if Task.isCancelled { throw .cancelled }

        let report = ContentReport(
            mode: request.mode, fixes: request.proposal.fixes, sourceSize: size, correctedSize: corrected.size,
            sourceSHA256: corrected.origin.sha256, correctedSHA256: corrected.sha256,
            askedToRecalculate: request.plan.asksToRecalculate,
            removedCalculationChain: !request.plan.removedParts.isEmpty, l1: corrected.l1, l2: corrected.l2)
        return (RepairedBook(report: report, optimization: optimization, preflight: opened), identity)
    }

    /// The corrected parts are compressed by the codec of the second write already. Not one that the correction moved
    /// over the limit between the two codecs.
    private static func settled(
        _ plan: ContentPlan, from source: PreflightResult, in corrected: PreflightResult
    ) -> [String: PartFigure] {
        var figures: [String: PartFigure] = [:]
        for part in plan.parts.map(\.part) {
            guard let before = source.context?.index.entry(for: part),
                let now = corrected.context?.index.entry(for: part),
                Deflater.codec(forUncompressed: before.uncompressedSize)
                    == Deflater.codec(forUncompressed: now.uncompressedSize)
            else { continue }
            figures[part.asciiLowercased] = PartFigure(
                compressed: now.compressedSize, crc32: now.crc32, uncompressed: UInt64(clamping: now.uncompressedSize))
        }
        return figures
    }

    /// Fills the cache of the figures. One that cannot be measured does not stop the repair: the optimization says so
    /// where it shows the figures.
    private func measure(_ optimization: OptimizationSession) async throws(ContentError) {
        guard await optimization.proposals().canWrite else { return }
        if Task.isCancelled { throw .cancelled }
        do throws(ExecutionError) { _ = try await optimization.estimateAll() } catch {
            if error == .cancelled { throw .cancelled }
        }
    }
}

/// One value for one waiter, set once: what comes later is dropped. nil: nobody waits for the answer any longer.
private final class Outcome<Value: Sendable>: Sendable {
    private struct State {
        var value: Value??
        var waiter: CheckedContinuation<Value?, Never>?
    }

    private let state = Mutex(State())

    func set(_ value: Value?) {
        let waiter = state.withLock { state -> CheckedContinuation<Value?, Never>? in
            guard state.value == nil else { return nil }
            state.value = .some(value)
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: value)
    }

    func set(_ value: Value?, after time: Duration) {
        Task {
            try? await Task.sleep(for: time)
            set(value)
        }
    }

    var value: Value? {
        get async {
            await withCheckedContinuation { continuation in
                let known = state.withLock { state -> Value?? in
                    if state.value == nil { state.waiter = continuation }
                    return state.value
                }
                if let known { continuation.resume(returning: known) }
            }
        }
    }
}

/// The phases of a write as the way of a repair, which only goes forward; and the file that is on the disk now.
private final class ProgressRelay: ExecutionProgress {
    private struct State {
        var phase = RepairPhase.fixing
        var fraction = -1.0
        /// Where the corrected file will be.
        var file: URL?
        /// The file was removed: what still runs is not heard any more.
        var isOver = false
    }

    private let state = Mutex(State())
    private let receiver: any RepairProgressReceiver

    init(_ receiver: any RepairProgressReceiver) { self.receiver = receiver }

    /// Where the corrected file will be.
    func expect(_ file: URL) { state.withLock { $0.file = file } }

    /// `part`: of the phase, 0...1.
    func report(_ phase: RepairPhase, _ part: Double) {
        let start: Double
        let end: Double
        switch phase {
        case .fixing: (start, end) = (0, 0.5)
        case .checking: (start, end) = (0.5, 0.8)
        case .measuring: (start, end) = (0.8, 1)
        }
        let fraction = start + (end - start) * min(max(part, 0), 1)
        // called under the lock, so that two reports do not overtake each other
        state.withLock { state in
            guard !state.isOver else { return }
            guard fraction > state.fraction || (fraction == state.fraction && phase != state.phase) else { return }
            state.phase = phase
            state.fraction = fraction
            receiver.report(RepairProgress(phase: phase, fraction: fraction))
        }
    }

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        let part = total > 0 ? Double(done) / Double(total) : 0
        switch phase {
        case .verifyingSource: report(.fixing, part * 0.2)
        case .writing: report(.fixing, 0.2 + part * 0.8)
        case .validating: report(.checking, part * 0.95)
        case .committing: report(.checking, 0.95 + part * 0.05)
        }
    }

    /// The writer says nil when its temporary file is gone: by then the corrected one may have its place.
    func temporaryFile(_ url: URL?) {
        state.withLock { state in
            guard !state.isOver else { return }
            if let url { return receiver.temporaryFile(url) }
            let isMade = state.file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            receiver.temporaryFile(isMade ? state.file : nil)
        }
    }

    func fileIsGone() {
        state.withLock { state in
            guard !state.isOver else { return }
            state.isOver = true
            receiver.temporaryFile(nil)
        }
    }
}
