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
    private var verified: SourceIntegrityReport?
    private var verifying: (id: Int, task: Task<Result<SourceIntegrityReport, ExecutionError>, Never>)?
    private var verifyingCount = 0

    /// - Parameters:
    ///   - preflight: the result of opening the workbook (the same one the analysis used).
    ///   - optimizers: from `XLModules` (`ModuleCatalog.optimizers02`).
    ///   - sourceURL: the path the workbook was opened from: Execution compares the target with it and checks
    ///     that it still leads to the file that was read.
    public init(preflight: PreflightResult, optimizers: [any Optimizer], sourceURL: URL) {
        self.init(preflight: preflight, optimizers: optimizers, sourceURL: sourceURL, beforeEstimate: {})
    }

    /// `beforeEstimate` runs inside the estimate's task, before the dry run: tests hold the estimate there.
    init(
        preflight: PreflightResult, optimizers: [any Optimizer], sourceURL: URL,
        beforeEstimate: @escaping @Sendable () async -> Void
    ) {
        self.preflight = preflight
        self.optimizers = optimizers
        self.sourceURL = sourceURL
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
    /// Cancelling the calling task cancels the estimate too.
    public func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        let loaded = await load()
        if let unavailable = loaded.unavailable { throw unavailable }
        guard let dryRun = loaded.dryRun else { throw .sourceNotWritable }

        inflight?.task.cancel()
        generation += 1
        let mine = generation
        let hook = beforeEstimate
        let task = Task<SavingsEstimate, any Error> {
            await hook()
            if Task.isCancelled { throw ExecutionError.cancelled }
            return try await dryRun.estimate(selection: selection)
        }
        inflight = (mine, task)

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

    /// Whether an estimate is running now.
    public var isEstimating: Bool { inflight != nil }

    /// Cancels the running estimate (its caller gets `.cancelled`). The App calls it when a new analysis of the
    /// file starts, before the session is dropped; the session stays usable.
    public func cancel() {
        inflight?.task.cancel()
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
    /// Cancels a running estimate first: the write needs the disk and the processor.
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
        cancel()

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
            plan: plan, granted: granted, destination: destination, source: sourceURL, requireSaving: requireSaving)
        return try await Executor.execute(request, source: preflight, integrity: integrity, progress: progress)
    }

    // MARK: Loading

    private static let noHeuristic = HeuristicEstimate(
        perOpportunity: [:], bytes: 0, confidence: Fixed1(rounding: 1))

    /// One load, however many callers arrive while it runs (the actor is re-entered at every `await`).
    private func load() async -> Loaded {
        if let loading { return await loading.value }
        let preflight = preflight
        let optimizers = optimizers
        let task = Task { await Self.build(preflight: preflight, optimizers: optimizers) }
        loading = task
        return await task.value
    }

    private static func build(preflight: PreflightResult, optimizers: [any Optimizer]) async -> Loaded {
        var opportunities: [OptimizationOpportunity] = []
        var findings: [Finding] = []
        var failed: [ModuleID] = []
        if let package = preflight.package, let context = preflight.context {
            for optimizer in optimizers {
                do {
                    let output = try await optimizer.propose(package, context: context)
                    opportunities += output.opportunities
                    findings += output.findings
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
                dryRun = try DryRun(source: preflight, planner: planner)
            } catch {
                unavailable = error
            }
        }
        let heuristic = await dryRun?.heuristic(selection: planner?.defaultSelection ?? []) ?? noHeuristic
        let proposal = PlanProposal(
            opportunities: planner?.opportunities ?? opportunities.sorted { $0.id < $1.id }, findings: findings,
            blockers: preflight.policy.writeBlockers, confirmations: preflight.policy.writeConfirmations,
            defaultSelection: planner?.defaultSelection ?? [], heuristic: heuristic, failedModules: failed,
            problem: problem)
        return Loaded(proposal: proposal, planner: planner, dryRun: dryRun, unavailable: unavailable)
    }
}
