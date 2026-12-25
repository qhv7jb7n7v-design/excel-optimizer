import Foundation

public enum RepairPhase: String, Codable, Sendable, CaseIterable {
    case fixing, checking, measuring
}

public struct RepairProgress: Sendable, Hashable {
    public let phase: RepairPhase
    /// Of the whole way, 0...1; never goes back.
    public let fraction: Double

    public init(phase: RepairPhase, fraction: Double) {
        self.phase = phase
        self.fraction = min(max(fraction, 0), 1)
    }
}

public protocol RepairProgressReceiver: Sendable {
    func report(_ progress: RepairProgress)
    /// The corrected file while it exists, then nil: the CLI removes it on a second SIGINT.
    func temporaryFile(_ url: URL?)
}

extension RepairProgressReceiver {
    public func temporaryFile(_ url: URL?) {}
}

public struct NoRepairProgress: RepairProgressReceiver {
    public init() {}
    public func report(_ progress: RepairProgress) {}
}

/// The corrected workbook, written, checked and opened as an ordinary one: from here on it is an optimization with
/// exact figures. An empty selection saves it as it is.
public struct RepairedBook: Sendable {
    public let report: ContentReport
    /// Knows the workbook the person opened, and refuses to save over it.
    public let optimization: OptimizationSession
    /// Of the corrected file, the one `optimization` was made of.
    public let preflight: PreflightResult

    public init(report: ContentReport, optimization: OptimizationSession, preflight: PreflightResult) {
        self.report = report
        self.optimization = optimization
        self.preflight = preflight
    }
}

extension ExecutionReport {
    /// The write of a corrected workbook as the person sees it: from the workbook they opened. What the repair itself
    /// added goes into the overhead, so the rows still add up to the difference of the sizes.
    public func measured(from repair: ContentReport) -> ExecutionReport {
        ExecutionReport(
            target: target, selected: selected, sourceSize: repair.sourceSize, resultSize: resultSize,
            sourceSHA256: repair.sourceSHA256, parts: parts, becameZip64: becameZip64, l1: l1, l2: l2,
            savings: savings, overhead: overhead + repair.sourceSize - sourceSize, codecs: codecs,
            durations: durations, protectionLosses: protectionLosses)
    }
}

extension PlanProposal {
    /// Without the confirmations of the format that were given before the repair: they are not asked for twice.
    public func confirmed(_ given: Set<WriteConfirmation>) -> PlanProposal {
        PlanProposal(
            opportunities: opportunities, findings: findings, examples: examples, blockers: blockers,
            confirmations: confirmations.filter { !given.contains($0) }, defaultSelection: defaultSelection,
            heuristic: heuristic, failedModules: failedModules, problem: problem)
    }
}

/// One workbook from the list of fixes to the corrected temporary file, which it owns. `RepairSession` is the real
/// one; the screens are tested with another.
public protocol ContentRepairing: Sendable {
    func proposal(_ answers: ContentAnswers) async throws(ContentError) -> ContentProposal
    /// `accepted` must be all the checkboxes. For the same answers returns the workbook already made. A cancelled task
    /// throws `.cancelled` and leaves no file.
    func repair(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress: any RepairProgressReceiver
    ) async throws(ContentError) -> RepairedBook
    /// Removes the temporary file: another workbook, the way out, the copy is saved.
    func discard() async
}
