import Foundation
import Observation
import XLCore

/// Why the section has no plan (design 2.7 §3.2, "Unavailable").
public enum OptimizeUnavailable: Sendable, Equatable {
    /// The format does not allow a copy (`policy.writeBlockers`: analysis only, an add-in, ...).
    case blocked([WriteBlocker])
    /// The opportunities cannot be merged into a plan: an optimizer error.
    case planProblem(PlanError)
    /// Nothing to offer; `failedModules` says whether optimizers did not answer.
    case nothingOffered(failedModules: [ModuleID])
}

/// The source against the CRC check that runs before any choice of place.
public enum IntegrityStatus: Sendable, Equatable {
    case checking
    case sound
    /// Parts whose checksum is wrong or could not be proven: a copy would carry the damage on.
    case damaged([PartName])
    /// The check itself failed (disk): says nothing about the file; Execution checks again.
    case unknown
}

public enum EstimateStatus: Sendable, Equatable {
    /// The heuristic only.
    case rough
    /// A dry run is on its way.
    case refining
    /// The dry run of this selection.
    case exact
    /// The dry run failed; saving still works, Execution counts itself.
    case unavailable
}

public struct WriteProgress: Sendable, Equatable {
    public var phase: ExecutionPhase
    public var done: Int64
    public var total: Int64
}

/// Why a write ended without a copy, other than a cancellation or nothing to gain.
public enum OptimizeFailure: Sendable, Equatable {
    case execution(ExecutionError)
    /// The target does not have the extension of the source.
    case targetExtension
    /// The target leads to the source: by name, a link or a hard link (НФТ-1).
    case targetIsSource
}

public enum OptimizeNotice: Sendable, Equatable {
    case writeCancelled
    /// A file came during a write; the window does not take it (design 2.7 §3.5).
    case waitForWrite
}

/// The optimization of the file of one report: plan, estimate, confirmations, write (design 2.7 §4).
/// `AnalysisSession` owns it, creates it after a report with a package and drops it with the file.
@MainActor @Observable
public final class OptimizationModel {
    public enum Phase: Sendable {
        case loading
        case unavailable(OptimizeUnavailable)
        case plan
        case confirming([WriteConfirmation])
        case choosingTarget
        case writing(WriteProgress)
        case result(ExecutionReport)
        case nothingToOptimize(ExecutionReport)
        case failed(OptimizeFailure)
    }

    public private(set) var phase: Phase = .loading
    public private(set) var proposal: PlanProposal?
    public private(set) var selection: Set<OpportunityID> = []
    public private(set) var estimateStatus: EstimateStatus = .rough
    public private(set) var integrity: IntegrityStatus = .checking
    public private(set) var notice: OptimizeNotice?
    /// The figure of the selection until the dry run answers.
    public private(set) var heuristic: HeuristicEstimate?
    /// The dry run of everything offered: "if selected" figures and "not offered".
    public private(set) var fullEstimate: SavingsEstimate?
    /// The dry run of the current selection; nil until it answers.
    public private(set) var estimate: SavingsEstimate?

    @ObservationIgnored private let service: any OptimizationService
    @ObservationIgnored private let source: SourceMark
    @ObservationIgnored private let debounce: Duration
    /// Changes with every new estimate request and at shutdown: older answers are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isShutDown = false
    @ObservationIgnored private var granted: Set<WriteConfirmation> = []
    @ObservationIgnored private var writeRun = 0
    /// proposals → source check → dry run of the full plan; tests wait for it.
    @ObservationIgnored private(set) var prepareTask: Task<Void, Never>?
    /// The last estimate of a selection; tests wait for it.
    @ObservationIgnored private(set) var estimateTask: Task<Void, Never>?
    @ObservationIgnored private(set) var writeTask: Task<Void, Never>?

    public init(service: any OptimizationService, source: SourceMark, debounce: Duration = .milliseconds(250)) {
        self.service = service
        self.source = source
        self.debounce = debounce
        prepareTask = Task { [weak self] in await self?.prepare() }
    }

    deinit {
        prepareTask?.cancel()
        estimateTask?.cancel()
        writeTask?.cancel()
        let service = service
        Task { await service.cancel() }
    }

    // MARK: What the screen asks

    public var isWriting: Bool {
        if case .writing = phase { true } else { false }
    }

    /// Operations the dry run found useless: shown as "not offered", not selectable.
    public var notOffered: Set<OpportunityID> {
        Set(fullEstimate?.nothingToGain ?? [])
    }

    /// The confirmations the copy needs: those of the format and of the selected operations.
    public var requiredConfirmations: [WriteConfirmation] {
        guard let proposal else { return [] }
        var all = Set(proposal.confirmations)
        for opportunity in proposal.opportunities where selection.contains(opportunity.id) {
            all.formUnion(opportunity.confirmations)
        }
        return all.sorted()
    }

    public var canSave: Bool {
        guard case .plan = phase, !selection.isEmpty else { return false }
        switch integrity {
        case .checking, .damaged: return false
        case .sound, .unknown: break
        }
        if estimateStatus == .exact, let estimate, estimate.saved <= 0 { return false }
        return true
    }

    public func isSelectable(_ id: OpportunityID) -> Bool {
        guard case .plan = phase, proposal?.opportunities.contains(where: { $0.id == id }) == true else {
            return false
        }
        if case .damaged = integrity { return false }
        return !notOffered.contains(id)
    }

    // MARK: Plan

    public func toggle(_ id: OpportunityID) {
        guard isSelectable(id) else { return }
        notice = nil
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
        scheduleEstimate(debounced: true)
    }

    // MARK: Save

    /// "Save a copy…": the confirmations first, if the selection needs any; then the panel.
    public func requestSave() {
        guard canSave else { return }
        notice = nil
        estimateTask?.cancel()  // the write cancels it anyway
        generation += 1
        let required = requiredConfirmations
        phase = required.isEmpty ? .choosingTarget : .confirming(required)
        if required.isEmpty { granted = [] }
    }

    /// The user ticked every confirmation of the sheet. Anything missing keeps the sheet.
    public func confirm(_ granted: Set<WriteConfirmation>) {
        guard case .confirming(let required) = phase, Set(required).isSubset(of: granted) else { return }
        self.granted = granted
        phase = .choosingTarget
    }

    /// The URL of the save panel. The model refuses what Execution would refuse, to say it plainly; the write
    /// goes through `OptimizationService.execute` only.
    public func save(to target: URL) {
        guard case .choosingTarget = phase else { return }
        if target.resolvingSymlinksInPath().pathExtension.lowercased() != source.realExtension {
            phase = .failed(.targetExtension)
            return
        }
        if source.isSameFile(as: target) {
            phase = .failed(.targetIsSource)
            return
        }
        write(to: target)
    }

    public func cancelWrite() {
        guard case .writing(let progress) = phase, progress.phase != .committing else { return }
        writeTask?.cancel()
    }

    /// Back from the sheet, the panel, a result or an error. The selection stays.
    public func backToPlan() {
        switch phase {
        case .confirming, .choosingTarget, .result, .nothingToOptimize, .failed:
            phase = .plan
            resumeEstimate()
        case .loading, .unavailable, .plan, .writing:
            break
        }
    }

    public func dismissNotice() {
        notice = nil
    }

    /// A file came into the window: during a write it is not taken (design 2.7 §3.5).
    func noteFileWhileWriting() {
        notice = .waitForWrite
    }

    /// A new file, a cancelled analysis or a closed window: nothing the model started goes on.
    func shutDown() {
        guard !isShutDown else { return }
        isShutDown = true
        generation += 1
        writeRun += 1
        prepareTask?.cancel()
        estimateTask?.cancel()
        writeTask?.cancel()
        let service = service
        Task { await service.cancel() }
    }

    // MARK: Background chain

    private func prepare() async {
        let offered = await service.proposals()
        guard !Task.isCancelled, !isShutDown else { return }
        proposal = offered
        guard offered.canWrite else {
            phase = .unavailable(Self.reason(for: offered))
            return
        }
        selection = offered.defaultSelection
        heuristic = offered.heuristic
        phase = .plan

        do throws(ExecutionError) {
            let report = try await service.verifySource()
            guard !Task.isCancelled, !isShutDown else { return }
            let damaged = (report.damaged + report.unverified).sorted()
            if !damaged.isEmpty {
                integrity = .damaged(damaged)
                return
            }
            integrity = .sound
        } catch {
            guard !Task.isCancelled, !isShutDown, error != .cancelled else { return }
            integrity = .unknown
        }

        estimateStatus = .refining
        let all = Set(offered.opportunities.map(\.id))
        do throws(ExecutionError) {
            let full = try await service.estimate(all)
            guard !Task.isCancelled, !isShutDown else { return }
            fullEstimate = full
            selection.subtract(full.nothingToGain)
        } catch {
            guard !Task.isCancelled, !isShutDown, error != .cancelled else { return }
            estimateStatus = .unavailable
            return
        }
        // the default selection is often the whole offer: its figure is already there
        if let full = fullEstimate, Set(full.selected) == selection {
            estimate = full
            estimateStatus = .exact
        } else {
            scheduleEstimate(debounced: false)
        }
    }

    private static func reason(for offered: PlanProposal) -> OptimizeUnavailable {
        if !offered.blockers.isEmpty { return .blocked(offered.blockers) }
        if let problem = offered.problem { return .planProblem(problem) }
        return .nothingOffered(failedModules: offered.failedModules)
    }

    /// The selection changed (or the estimate was dropped): the figure becomes rough at once, the dry run
    /// follows. With `debounced`, after a quiet moment: fast clicks do not each walk the file (design 2.7 §4.1).
    private func scheduleEstimate(debounced: Bool) {
        estimateTask?.cancel()
        generation += 1
        let run = generation
        let wanted = selection
        estimate = nil
        estimateStatus = .refining
        let wait = debounced ? debounce : .zero
        estimateTask = Task { [weak self, service] in
            let figure = await service.heuristic(selection: wanted)
            self?.apply(heuristic: figure, run: run)
            if wait > .zero { try? await Task.sleep(for: wait) }
            // the full estimate is not cancelled by a click: this one waits for the chain that runs it
            await self?.prepareTask?.value
            guard !Task.isCancelled, self?.generation == run else { return }
            if wanted.isEmpty {
                self?.apply(estimate: nil, run: run, wanted: wanted)
                return
            }
            do throws(ExecutionError) {
                let answer = try await service.estimate(wanted)
                self?.apply(estimate: answer, run: run, wanted: wanted)
            } catch {
                if error != .cancelled { self?.applyFailure(run: run) }
            }
        }
    }

    /// After a sheet, a result or a cancelled write the estimate may be missing (the write cancels it).
    private func resumeEstimate() {
        guard proposal?.canWrite == true else { return }
        if case .damaged = integrity { return }
        if case .checking = integrity { return }  // the chain is still on its way and ends with an estimate
        if estimateStatus == .exact, let estimate, Set(estimate.selected) == selection { return }
        if fullEstimate == nil { return }  // the full dry run failed or has not answered: nothing to resume
        scheduleEstimate(debounced: false)
    }

    private func apply(heuristic figure: HeuristicEstimate, run: Int) {
        guard run == generation, !isShutDown else { return }
        heuristic = figure
    }

    private func apply(estimate answer: SavingsEstimate?, run: Int, wanted: Set<OpportunityID>) {
        // a cancelled answer may have come back: the generation and the selection must both agree
        guard run == generation, !isShutDown, wanted == selection else { return }
        if let answer, Set(answer.selected) != selection { return }
        estimate = answer
        estimateStatus = .exact
    }

    private func applyFailure(run: Int) {
        guard run == generation, !isShutDown else { return }
        estimateStatus = .unavailable
    }

    // MARK: Write

    private func write(to target: URL) {
        let chosen = selection
        let confirmed = granted
        estimateTask?.cancel()
        generation += 1
        writeRun += 1
        let run = writeRun
        phase = .writing(WriteProgress(phase: .verifyingSource, done: 0, total: 0))
        // the callback comes from the tasks of the writer; the stream brings the events to the main actor
        let (events, continuation) = AsyncStream.makeStream(of: WriteProgress.self)
        let reader = Task { [weak self] in
            for await event in events { self?.receive(event, of: run) }
        }
        writeTask = Task { [weak self, service] in
            let outcome: Result<ExecutionReport, ExecutionError>
            do throws(ExecutionError) {
                outcome = .success(
                    try await service.execute(chosen, granted: confirmed, to: target) { phase, done, total in
                        continuation.yield(WriteProgress(phase: phase, done: done, total: total))
                    })
            } catch {
                outcome = .failure(error)
            }
            continuation.finish()
            await reader.value
            self?.finishWrite(outcome, of: run)
        }
    }

    private func receive(_ event: WriteProgress, of run: Int) {
        guard run == writeRun, case .writing = phase else { return }
        phase = .writing(event)
    }

    private func finishWrite(_ outcome: Result<ExecutionReport, ExecutionError>, of run: Int) {
        guard run == writeRun, !isShutDown else { return }
        switch outcome {
        case .success(let report):
            phase = .result(report)
        case .failure(.nothingToGain(let report)):
            phase = .nothingToOptimize(report)
        case .failure(.cancelled):
            notice = .writeCancelled
            phase = .plan
            resumeEstimate()
        case .failure(.confirmationMissing(let missing)):
            // out of step with the plan: ask again for what is missing
            phase = .confirming(missing)
        case .failure(let error):
            phase = .failed(.execution(error))
        }
    }
}
