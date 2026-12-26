import Foundation
import XLCore
import XLModules
import XLPackage
import XLReport

/// What the analysis of the file already knows about the sheets (the report of A-05): the plan takes "was N" and
/// the reasons from it and reads nothing again.
public struct AnalyzedRanges: Sendable {
    public let sheets: [RangeSheet]
    public let findings: [Finding]

    public init(sheets: [RangeSheet] = [], findings: [Finding] = []) {
        self.sheets = sheets
        self.findings = findings
    }

    public init(_ snapshot: WorkbookSnapshot) {
        let module = snapshot.modules.first { $0.module == RangeAnalyzer().id }
        self.init(sheets: (module?.report as? RangeReport)?.sheets ?? [], findings: module?.findings ?? [])
    }
}

/// A sum of the plan screen: the figure and whether it is still a guess ("≈").
public struct PlanAmount: Sendable, Equatable {
    public let bytes: Int64
    public let isApproximate: Bool

    public init(bytes: Int64, isApproximate: Bool) {
        self.bytes = bytes
        self.isApproximate = isApproximate
    }
}

/// What one operation saves with nothing else selected but the recompression, if that is (`SeparateSaving`).
public struct PlanSeparate: Sendable, Equatable {
    public let bytes: Int64
    /// The dry run of this operation alone, not the figure of its module.
    public let isMeasured: Bool
    /// The dry run is still to come: "≈".
    public let isApproximate: Bool
    /// Of the removal of links: what would go too if the names that hold it did.
    public let waiting: WaitingLinks?
    /// What to multiply a figure of the module by: its parts may be smaller already.
    public let guessScale: Double

    public init(
        bytes: Int64, isMeasured: Bool, isApproximate: Bool, waiting: WaitingLinks? = nil, guessScale: Double = 1
    ) {
        self.guessScale = guessScale
        self.bytes = bytes
        self.isMeasured = isMeasured
        self.isApproximate = isApproximate
        self.waiting = waiting
    }
}

/// One state of the figures of a selection (`OptimizationSession.figures`, design 3.2, section 6).
public struct PlanFigures: Sendable {
    public let selection: Set<OpportunityID>
    /// The dry run of the selection: the expected size, the shares; nil until it answers and for nothing selected.
    public let estimate: SavingsEstimate?
    public let separate: [OpportunityID: PlanSeparate]
    public let selected: PlanAmount
    public let gross: PlanAmount
    /// The dry run failed: no more figures follow, saving may still work.
    public let failed: Bool

    public init(
        selection: Set<OpportunityID>, estimate: SavingsEstimate?, separate: [OpportunityID: PlanSeparate],
        selected: PlanAmount, gross: PlanAmount, failed: Bool
    ) {
        self.selection = selection
        self.estimate = estimate
        self.separate = separate
        self.selected = selected
        self.gross = gross
        self.failed = failed
    }

    init(_ figures: SavingsFigures) {
        func amount(_ figure: SavingsFigure) -> PlanAmount {
            PlanAmount(bytes: figure.bytes, isApproximate: figure.isApproximate)
        }
        self.init(
            selection: figures.selection, estimate: figures.estimate,
            separate: figures.separate.mapValues {
                PlanSeparate(
                    bytes: $0.bytes, isMeasured: $0.basis == .measured, isApproximate: $0.basis == .pending,
                    waiting: $0.waiting, guessScale: $0.guessScale)
            },
            selected: amount(figures.selected), gross: amount(figures.gross), failed: figures.failure != nil)
    }
}

/// What the optimization model needs from the core; tests hand in stubs (design 2.7 §4).
public protocol OptimizationService: Sendable {
    /// What the optimizers offered. Never throws: a failed optimizer is in `failedModules`.
    func proposals() async -> PlanProposal
    /// CRC of every part, once; a damaged source is a report with `writeBlockers`, not an error.
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport
    /// The rough figure of a selection: no I/O.
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate
    /// The figures of the selection, better with every element. A new call ends the stream before it; a write only
    /// holds it back. A stream that ends early was cancelled, which is no error.
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures>
    /// Writes the copy to `target` (the URL of the save panel) after L1; `requireSaving: true`, but
    /// for a corrected workbook.
    /// `progress` is called from any task.
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport
    /// The corrected workbook is not on the disk any more: the system empties its temporary folder.
    func isRepairedFileGone() async -> Bool
    /// Cancels a running estimate; the service stays usable.
    func cancel() async
    /// What the list of the names and links that would go is read from; nil in a stub.
    func listSource() async -> NamesListSource?
}

/// The rows of the list of names and links, read from the workbook as it was opened: the file is not opened again.
/// The reading stops when its task is cancelled; what it gave by then is not the whole list.
public struct NamesListSource: Sendable {
    private let preflight: PreflightResult

    init(_ preflight: PreflightResult) { self.preflight = preflight }

    func read(_ list: RemovedList, each: (RemovedList.Row) -> Void) throws(PartReadError) {
        try list.read(from: preflight, each: each)
    }

    /// The file of the list, addresses as hashes, as `--removed-list` of `xlopt` writes it.
    func file(_ list: RemovedList, language: ReportLanguage) throws -> Data {
        let sheets = sheetNames.mapValues { SensitiveText(value: $0, sensitivity: .userName) }
        let renderer = RemovedListRenderer(
            language: language, redaction: .random(profile: .userJSON), sheets: sheets)
        return try renderer.file(list, from: preflight)
    }

    /// By the position of the tab.
    var sheetNames: [Int: String] {
        let named = (preflight.context?.sheets.entries ?? []).compactMap { entry -> (Int, String)? in
            guard let index = entry.index, case .value(let name) = entry.name else { return nil }
            return (index, name.value)
        }
        return Dictionary(named, uniquingKeysWith: { first, _ in first })
    }
}

extension OptimizationService {
    public func listSource() async -> NamesListSource? { nil }
    public func isRepairedFileGone() async -> Bool { false }
}

/// `OptimizationSession` with the optimizers of the release: the only way the App writes a workbook.
public struct SessionService: OptimizationService {
    private let session: OptimizationSession
    private let preflight: PreflightResult
    /// Of a corrected workbook: a copy of it is worth writing as it is.
    private let repair: ContentReport?
    /// Given before the repair.
    private let granted: Set<WriteConfirmation>

    public init(
        preflight: PreflightResult, sourceURL: URL, optimizers: [any Optimizer] = ModuleCatalog.optimizers05
    ) {
        session = OptimizationSession(preflight: preflight, optimizers: optimizers, sourceURL: sourceURL)
        self.preflight = preflight
        repair = nil
        granted = []
    }

    /// - Parameter granted: what the user agreed to before the repair (the signature); not asked for again.
    public init(repaired: RepairedBook, granted: Set<WriteConfirmation> = []) {
        session = repaired.optimization
        preflight = repaired.preflight
        repair = repaired.report
        self.granted = granted
    }

    public func listSource() async -> NamesListSource? { NamesListSource(preflight) }

    public func isRepairedFileGone() async -> Bool {
        repair != nil && (preflight.package as? ZipPackage)?.file.isRemoved == true
    }

    public func proposals() async -> PlanProposal {
        let offered = await session.proposals()
        return granted.isEmpty ? offered : offered.confirmed(granted)
    }

    public func verifySource() async throws(ExecutionError) -> SourceIntegrityReport {
        try await session.verifySource()
    }

    public func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await session.heuristic(selection: selection)
    }

    public func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        let source = await session.figures(for: selection)
        let (stream, continuation) = AsyncStream.makeStream(of: PlanFigures.self)
        let forward = Task {
            for await figures in source { continuation.yield(PlanFigures(figures)) }
            continuation.finish()
        }
        // the consumer that stops listening stops the work behind the stream
        continuation.onTermination = { _ in forward.cancel() }
        return stream
    }

    public func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        let report = try await session.execute(
            selection, granted: granted.union(self.granted), to: .replacementDirectory(target),
            requireSaving: repair == nil, progress: CallbackProgress(callback: progress))
        return repair.map(report.measured) ?? report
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
