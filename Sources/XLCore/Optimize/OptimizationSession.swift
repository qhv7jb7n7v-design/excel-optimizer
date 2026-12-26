import Foundation

// The API of the App's optimization screens (design 2.2, section 8; task T16): one object per opened workbook
// that ties together the analysis result (`PreflightResult`), the optimizers' proposals, the plan (`Planner`),
// the savings estimate (`DryRun`) and the write (`Executor`). It has no UI and no SwiftUI (ADR-0004): the App
// passes the optimizers from `XLModules` (`ModuleCatalog.optimizers02`).
//
// The session only calls code that exists; it writes nothing itself (rule 4 of CLAUDE.md: only `Executor` writes).

/// What the optimizers offered for the workbook, before any dry run (design 2.2, section 8: "proposals").
public struct PlanProposal: Sendable {
    /// Sorted by id. Empty when the workbook is analysis-only.
    public let opportunities: [OptimizationOpportunity]
    /// The optimizers' findings ("what is not done and why"), in the order of the optimizers.
    public let findings: [Finding]
    /// Up to five things each opportunity takes out, for its card; never exported.
    public let examples: [OpportunityID: [OperationExample]]
    /// Why the copy cannot be written at all (`policy.writeBlockers`); non-empty → nothing is offered to write.
    public let blockers: [WriteBlocker]
    /// Confirmations the format asks for whatever is selected (`signedPackage`, П-4).
    public let confirmations: [WriteConfirmation]
    /// LOW opportunities: what the "Optimize" button takes by default (Р-5).
    public let defaultSelection: Set<OpportunityID>
    /// The rough figure of the default selection, shown at once; the dry run replaces it.
    public let heuristic: HeuristicEstimate
    /// Optimizers whose `propose` threw: their opportunities are missing; the UI says the analysis is incomplete.
    public let failedModules: [ModuleID]
    /// The opportunities cannot be merged into a plan (two with one id, a malformed one): an optimizer error.
    /// Then `estimate` and `execute` throw `.plan(problem)`.
    public let problem: PlanError?

    /// Whether anything can be written: no blockers, a readable package and a sound plan.
    public var canWrite: Bool { blockers.isEmpty && problem == nil && !opportunities.isEmpty }
}

public actor OptimizationSession {
    private let preflight: PreflightResult
    private let optimizers: [any Optimizer]
    private let sourceURL: URL
    private let origin: SourceOrigin?
    private let audit: (any ResultAudit)?
    /// Parts that our codec has written (`DryRun`).
    private let settled: [String: PartFigure]
    private let beforeEstimate: @Sendable () async -> Void

    private struct Loaded: Sendable {
        let proposal: PlanProposal
        let planner: Planner?
        let dryRun: DryRun?
        /// Why there is no dry run: the source was rejected, the plan is malformed.
        let unavailable: ExecutionError?
    }

    private var loading: Task<Loaded, Never>?
    private var inflight: (generation: Int, task: Task<SavingsEstimate, any Error>)?
    private var generation = 0
    /// The last dry run started, running or not: the next one begins after it, so that no part is compressed by two
    /// at once and what a cancelled one has finished is in the cache.
    private var lastWork: Task<Void, Never>?

    /// The figures somebody listens to (`figures`), and how far they are.
    private struct Background {
        let id: Int
        let selection: Set<OpportunityID>
        let continuation: AsyncStream<SavingsFigures>.Continuation
        var estimate: SavingsEstimate?
        var shown: SavingsFigures?
        /// Changes with every start: a run that was stopped finds that it is not the current one.
        var run = 0
        var task: Task<Void, Never>?
    }
    private var background: Background?
    private var backgroundCount = 0
    /// Writes and estimates that hold the background back now.
    private var pauses = 0
    private var verified: SourceIntegrityReport?
    private var verifying: (id: Int, task: Task<Result<SourceIntegrityReport, ExecutionError>, Never>)?
    private var verifyingCount = 0

    /// - Parameters:
    ///   - preflight: the result of opening the workbook (the same one the analysis used).
    ///   - optimizers: from `XLModules` (`ModuleCatalog.optimizers02`).
    ///   - sourceURL: the path the workbook was opened from: Execution compares the target with it and checks
    ///     that it still leads to the file that was read.
    ///   - origin: for a corrected workbook, the one the person opened: a write is refused over it and after it changed.
    ///   - audit: has the last word on every write (`ExecutionRequest.audit`).
    public init(
        preflight: PreflightResult, optimizers: [any Optimizer], sourceURL: URL, origin: SourceOrigin? = nil,
        audit: (any ResultAudit)? = nil
    ) {
        self.init(
            preflight: preflight, optimizers: optimizers, sourceURL: sourceURL, origin: origin, audit: audit,
            beforeEstimate: {})
    }

    /// `beforeEstimate` runs inside the estimate's task, before every dry run: tests hold the estimate there.
    init(
        preflight: PreflightResult, optimizers: [any Optimizer], sourceURL: URL, origin: SourceOrigin? = nil,
        audit: (any ResultAudit)? = nil, settled: [String: PartFigure] = [:],
        beforeEstimate: @escaping @Sendable () async -> Void
    ) {
        self.preflight = preflight
        self.optimizers = optimizers
        self.sourceURL = sourceURL
        self.origin = origin
        self.audit = audit
        self.settled = settled
        self.beforeEstimate = beforeEstimate
    }

    // MARK: Proposals

    /// Runs the optimizers once (detection only: nothing is compressed or written) and keeps the answer.
    /// Never throws: an optimizer that fails is listed in `failedModules`.
    public func proposals() async -> PlanProposal {
        await load().proposal
    }

    /// The rough figure for another selection (the UI's checkboxes before the dry run has answered): no I/O.
    public func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        let loaded = await load()
        guard let dryRun = loaded.dryRun else { return Self.noHeuristic }
        return await dryRun.heuristic(selection: selection)
    }

    // MARK: Estimate

    /// The exact result of writing this selection, without writing: sizes, the saving of every opportunity,
    /// `nothingToGain` (an opportunity the dry run found useless: show it as "not offered"). The first call
    /// compresses what the selection needs; a change of selection compresses nothing a second time (the
    /// `DryRun` cache, design 2.2, 6.3). Confirmations are not needed: the dry run may precede them.
    ///
    /// One estimate runs at a time: a new call cancels the previous one, which then throws `.cancelled`.
    /// Cancelling the calling task cancels the estimate too. `figures` wait for it and go on.
    public func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        let loaded = await load()
        if let unavailable = loaded.unavailable { throw unavailable }
        guard let dryRun = loaded.dryRun else { throw .sourceNotWritable }

        inflight?.task.cancel()
        pauseBackground()
        defer { resumeBackground() }
        generation += 1
        let mine = generation
        let hook = beforeEstimate
        let previous = lastWork
        let task = Task<SavingsEstimate, any Error> {
            await previous?.value
            await hook()
            if Task.isCancelled { throw ExecutionError.cancelled }
            return try await dryRun.estimate(selection: selection)
        }
        inflight = (mine, task)
        lastWork = Task { _ = await task.result }

        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        if inflight?.generation == mine { inflight = nil }
        switch result {
        case .success(let estimate): return estimate
        case .failure(let error): throw (error as? ExecutionError) ?? .cancelled
        }
    }

    /// The estimate of everything the optimizers offered: the "full" plan the UI shows first (Р-1).
    public func estimateAll() async throws(ExecutionError) -> SavingsEstimate {
        let all = await load().proposal.opportunities.map(\.id)
        return try await estimate(Set(all))
    }

    /// What the dry run compressed so far, one entry per part and action (tests: a change of selection adds none).
    var compressionLog: [FigureKey] {
        get async {
            guard let dryRun = await load().dryRun else { return [] }
            return await dryRun.compressionLog
        }
    }

    /// Whether an estimate or the background figures are running now.
    public var isEstimating: Bool { inflight != nil || background?.task != nil }

    /// Cancels the running estimate (its caller gets `.cancelled`) and ends `figures`. The App calls it when a new
    /// analysis of the file starts, before the session is dropped; the session stays usable.
    public func cancel() {
        inflight?.task.cancel()
        endBackground()
    }

    // MARK: Gross, Selected, Expected

    /// The three figures of a selection (design 3.2, section 6), better with every element: first the guesses of the
    /// modules, at once; then Expected, then Selected, then Gross. A figure that is not final says so
    /// (`isApproximate`). The stream ends after the last figure or after a `failure`.
    ///
    /// A new call ends the stream of the call before, wherever it was; everything already compressed stays in the
    /// cache. So does `cancel`, and dropping the stream stops the work. A write (`execute`) or an `estimate` only
    /// holds the work back: the same stream goes on after it, whatever its outcome, and nobody has to ask again.
    public func figures(for selection: Set<OpportunityID>) -> AsyncStream<SavingsFigures> {
        endBackground()
        backgroundCount += 1
        let id = backgroundCount
        let (stream, continuation) = AsyncStream.makeStream(of: SavingsFigures.self)
        continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { [weak self] in await self?.endBackground(id) }
        }
        background = Background(id: id, selection: selection, continuation: continuation)
        startBackground()
        return stream
    }

    private func endBackground(_ id: Int? = nil) {
        guard let ending = background, id == nil || id == ending.id else { return }
        background = nil
        ending.task?.cancel()
        ending.continuation.finish()
    }

    private func pauseBackground() {
        pauses += 1
        background?.task?.cancel()
        background?.task = nil
    }

    private func resumeBackground() {
        pauses -= 1
        startBackground()
    }

    private func startBackground() {
        guard pauses == 0, let waiting = background, waiting.task == nil else { return }
        let id = waiting.id
        let run = waiting.run + 1
        let previous = lastWork
        let task = Task {
            await previous?.value
            await work(id, run)
        }
        background?.run = run
        background?.task = task
        lastWork = task
    }

    /// The background as long as this run is the current one: every `await` lets a new selection or a write in.
    private func current(_ id: Int, _ run: Int) -> Background? {
        guard !Task.isCancelled, let background, background.id == id, background.run == run else { return nil }
        return background
    }

    private func work(_ id: Int, _ run: Int) async {
        guard current(id, run) != nil else { return }
        let loaded = await load()
        guard let selection = current(id, run)?.selection else { return }
        var failure = loaded.unavailable
        if let dryRun = loaded.dryRun, failure == nil {
            await show(id, run, loaded)
            do throws(ExecutionError) {
                if !selection.isEmpty, current(id, run)?.estimate == nil {
                    await beforeEstimate()
                    guard current(id, run) != nil else { return }
                    let estimate = try await dryRun.estimate(selection: selection)
                    guard current(id, run) != nil else { return }
                    background?.estimate = estimate
                    await show(id, run, loaded)
                }
                for operation in DryRun.toMeasure(
                    loaded.proposal.opportunities, selection: selection, sourceSize: dryRun.sourceSize)
                {
                    if await dryRun.isMeasured(operation, in: selection) { continue }
                    await beforeEstimate()
                    guard current(id, run) != nil else { return }
                    try await dryRun.measureSeparately(operation, in: selection)
                    await show(id, run, loaded)
                }
            } catch {
                failure = error
            }
        } else if failure == nil {
            failure = .sourceNotWritable
        }
        // stopped: `resumeBackground` starts another run, or the stream has ended
        guard current(id, run) != nil else { return }
        if let failure { await show(id, run, loaded, failure: failure) }
        guard current(id, run) != nil else { return }
        endBackground(id)
    }

    /// The state as it is now, if it is news.
    private func show(_ id: Int, _ run: Int, _ loaded: Loaded, failure: ExecutionError? = nil) async {
        guard let selection = current(id, run)?.selection else { return }
        let measured = await loaded.dryRun?.measured(in: selection) ?? [:]
        let heuristic = await loaded.dryRun?.heuristic(selection: selection) ?? Self.noHeuristic
        let scales = await loaded.dryRun?.guessScales(in: selection) ?? [:]
        guard let now = current(id, run) else { return }
        let figures = SavingsFigures(
            selection: selection, opportunities: loaded.proposal.opportunities,
            sourceSize: loaded.dryRun?.sourceSize ?? .max, measured: measured, scales: scales,
            estimate: now.estimate, heuristic: heuristic, failure: failure)
        guard figures != now.shown else { return }
        background?.shown = figures
        now.continuation.yield(figures)
    }

    // MARK: Source integrity

    /// CRC-32 of every part and SHA-256 of the source, once: later calls (and `execute`) use the answer. A
    /// damaged source is a report with `writeBlockers`, not an error: the App shows it before any write. Runs
    /// off the actor; cancelling the caller cancels the check (`.cancelled`, nothing is cached, a new call starts
    /// again). A failed check (`.io`) is not cached either.
    public func verifySource() async throws(ExecutionError) -> SourceIntegrityReport {
        if let verified { return verified }
        let mine: Int
        let task: Task<Result<SourceIntegrityReport, ExecutionError>, Never>
        if let verifying {
            mine = verifying.id
            task = verifying.task
        } else {
            let preflight = preflight
            verifyingCount += 1
            mine = verifyingCount
            task = Task.detached {
                do throws(SourceIntegrityError) {
                    return .success(try SourceIntegrity.verify(preflight))
                } catch {
                    switch error {
                    case .notAnArchive: return .failure(.sourceNotWritable)
                    case .io(let code): return .failure(.io(errno: code))
                    case .cancelled: return .failure(.cancelled)
                    }
                }
            }
            verifying = (mine, task)
        }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if verifying?.id == mine { verifying = nil }
        switch result {
        case .success(let report):
            verified = report
            return report
        case .failure(let error): throw error
        }
    }

    // MARK: Execute

    /// Writes the result: a new file at `destination`, atomically, after L1 (Execution, design 2.2, section 4).
    /// Cancels a running estimate first: the write needs the disk and the processor. `figures` are held back and go
    /// on after the write.
    ///
    /// The `ExecutionReport` is what screen U-05 shows: sizes before and after, the saving of every selected
    /// opportunity (`savings`) and the "service" line (`overhead`), what happened to every part, the L1 result,
    /// codecs and time. The figures are made by the same `Attribution` as `estimate`'s, so they equal it to the
    /// byte, and `execute` needs no estimate before it and none after it (В-2, review 2.4–2.5).
    ///
    /// - Parameter requireSaving: when no selected opportunity saves a byte, nothing is committed and the call
    ///   throws `.nothingToGain(report)`: the App shows "nothing to optimize" without having run `estimate`.
    /// - Throws: `.blocked`, `.confirmationMissing` (the App asks the user and calls again), `.plan`, and every
    ///   other `ExecutionError` of `Executor`.
    public func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to destination: OutputDestination,
        requireSaving: Bool = false, progress: some ExecutionProgress
    ) async throws(ExecutionError) -> ExecutionReport {
        let loaded = await load()
        if let unavailable = loaded.unavailable { throw unavailable }
        guard let planner = loaded.planner else { throw .sourceNotWritable }
        inflight?.task.cancel()
        pauseBackground()
        defer { resumeBackground() }

        let plan: ExecutionPlan
        do throws(PlanError) {
            plan = try planner.plan(selection: selection)
        } catch {
            if case .blocked(let blockers) = error { throw .blocked(blockers) }
            throw .plan(error)
        }
        // the cached report: its blockers stop the write here, the phase is not run twice
        let integrity = verified
        let request = ExecutionRequest(
            plan: plan, granted: granted, destination: destination, source: sourceURL, requireSaving: requireSaving,
            origin: origin, audit: audit)
        let originals = await loaded.dryRun?.originals(of: plan) ?? [:]
        return try await Executor.execute(
            request, source: preflight, integrity: integrity, originals: originals, progress: progress,
            hooks: Executor.Hooks())
    }

    // MARK: Loading

    private static let noHeuristic = HeuristicEstimate(
        perOpportunity: [:], bytes: 0, confidence: Fixed1(rounding: 1))

    /// One load, however many callers arrive while it runs (the actor is re-entered at every `await`).
    private func load() async -> Loaded {
        if let loading { return await loading.value }
        let preflight = preflight
        let optimizers = optimizers
        let settled = settled
        let task = Task { await Self.build(preflight: preflight, optimizers: optimizers, settled: settled) }
        loading = task
        return await task.value
    }

    private static func build(
        preflight: PreflightResult, optimizers: [any Optimizer], settled: [String: PartFigure]
    ) async -> Loaded {
        var opportunities: [OptimizationOpportunity] = []
        var findings: [Finding] = []
        var examples: [OpportunityID: [OperationExample]] = [:]
        var failed: [ModuleID] = []
        if let package = preflight.package, let context = preflight.context {
            for optimizer in optimizers {
                do {
                    let output = try await optimizer.propose(package, context: context)
                    opportunities += output.opportunities
                    findings += output.findings
                    examples.merge(output.examples) { first, _ in first }
                } catch {
                    failed.append(optimizer.id)
                }
            }
        }

        var planner: Planner?
        var problem: PlanError?
        do throws(PlanError) {
            planner = try Planner(policy: preflight.policy, opportunities: opportunities)
        } catch {
            problem = error
        }

        var dryRun: DryRun?
        var unavailable: ExecutionError? = problem.map { .plan($0) }
        if let planner {
            do throws(ExecutionError) {
                dryRun = try DryRun(source: preflight, planner: planner, settled: settled)
            } catch {
                unavailable = error
            }
        }
        let heuristic = await dryRun?.heuristic(selection: planner?.defaultSelection ?? []) ?? noHeuristic
        let proposal = PlanProposal(
            opportunities: planner?.opportunities ?? opportunities.sorted { $0.id < $1.id }, findings: findings,
            examples: examples,
            blockers: preflight.policy.writeBlockers, confirmations: preflight.policy.writeConfirmations,
            defaultSelection: planner?.defaultSelection ?? [], heuristic: heuristic, failedModules: failed,
            problem: problem)
        return Loaded(proposal: proposal, planner: planner, dryRun: dryRun, unavailable: unavailable)
    }
}
