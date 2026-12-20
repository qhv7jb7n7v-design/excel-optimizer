import Foundation
import XLCore
import XLModules

/// What the optimization model needs from the core; tests hand in stubs (design 2.7 §4).
public protocol OptimizationService: Sendable {
    /// What the optimizers offered. Never throws: a failed optimizer is in `failedModules`.
    func proposals() async -> PlanProposal
    /// CRC of every part, once; a damaged source is a report with `writeBlockers`, not an error.
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport
    /// The rough figure of a selection: no I/O.
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate
    /// The exact result of writing the selection, without writing. A new call cancels the previous one.
    func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate
    /// Writes the copy to `target` (the URL of the save panel) after L1; `requireSaving: true`.
    /// `progress` is called from any task.
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport
    /// Cancels a running estimate; the service stays usable.
    func cancel() async
}

/// `OptimizationSession` with the optimizers of the release: the only way the App writes a workbook.
public struct SessionService: OptimizationService {
    private let session: OptimizationSession

    public init(
        preflight: PreflightResult, sourceURL: URL, optimizers: [any Optimizer] = ModuleCatalog.optimizers02
    ) {
        session = OptimizationSession(preflight: preflight, optimizers: optimizers, sourceURL: sourceURL)
    }

    public func proposals() async -> PlanProposal {
        await session.proposals()
    }

    public func verifySource() async throws(ExecutionError) -> SourceIntegrityReport {
        try await session.verifySource()
    }

    public func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await session.heuristic(selection: selection)
    }

    public func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        try await session.estimate(selection)
    }

    public func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        try await session.execute(
            selection, granted: granted, to: .replacementDirectory(target), requireSaving: true,
            progress: CallbackProgress(callback: progress))
    }

    public func cancel() async {
        await session.cancel()
    }
}

private struct CallbackProgress: ExecutionProgress {
    let callback: @Sendable (ExecutionPhase, Int64, Int64) -> Void

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        callback(phase, done, total)
    }
}
