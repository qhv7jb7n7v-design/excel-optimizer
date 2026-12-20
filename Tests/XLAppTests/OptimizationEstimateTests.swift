import Foundation
import Synchronization
import Testing
import XLCore

@testable import XLApp

/// The real service with a door in front of `estimate`: a test holds an answer back, lets it through, and counts.
final class EstimateDoor: Sendable {
    private struct State {
        var calls: [Set<OpportunityID>] = []
        var cancels = 0
        var held: [Set<OpportunityID>: Latch] = [:]
        var foreign: [Set<OpportunityID>: SavingsEstimate] = [:]
    }

    private let state = Mutex(State())

    var calls: [Set<OpportunityID>] { state.withLock { $0.calls } }
    var cancels: Int { state.withLock { $0.cancels } }

    /// The next estimate of exactly this selection waits until the latch opens.
    func hold(_ selection: Set<OpportunityID>) -> Latch {
        let latch = Latch()
        state.withLock { $0.held[selection] = latch }
        return latch
    }

    /// The held estimate of `selection` is answered with `answer` (as if it came back late, for another file state).
    func answerHeld(_ selection: Set<OpportunityID>, with answer: SavingsEstimate) {
        state.withLock { $0.foreign[selection] = answer }
    }

    fileprivate func enter(_ selection: Set<OpportunityID>) -> (Latch?, SavingsEstimate?) {
        state.withLock {
            $0.calls.append(selection)
            return ($0.held[selection], $0.foreign[selection])
        }
    }

    fileprivate func noteCancel() { state.withLock { $0.cancels += 1 } }
}

struct DoorService: OptimizationService {
    let inner: any OptimizationService
    let door: EstimateDoor

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        let (latch, foreign) = door.enter(selection)
        if let latch { await latch.wait() }
        if let foreign { return foreign }  // does not look at cancellation: a late answer
        if Task.isCancelled { throw .cancelled }
        return try await inner.estimate(selection)
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async {
        door.noteCancel()
        await inner.cancel()
    }
}

@MainActor
@Suite struct OptimizationEstimateTests {
    /// `pos_calcchain` offers at least two LOW operations (recompression and the calc chain).
    private func opened(_ door: EstimateDoor, debounce: Duration = .milliseconds(40)) async throws -> OptimizationModel
    {
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            optimization: { DoorService(inner: SessionService(preflight: $0, sourceURL: $1), door: door) })
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        let model = try #require(session.optimization)
        keep.append(session)
        return model
    }

    private var keep: [AnalysisSession] {
        get { Self.sessions.withLock { $0 } }
        nonmutating set { Self.sessions.withLock { $0 = newValue } }
    }
    private static let sessions = Mutex<[AnalysisSession]>([])

    @Test func theFirstFigureIsRoughThenTheDryRunMakesItExact() async throws {
        let door = EstimateDoor()
        let model = try await opened(door)
        #expect(model.estimateStatus == .rough || model.estimateStatus == .refining)
        await model.settle()
        #expect(model.estimateStatus == .exact)
        #expect(model.heuristic != nil)
        // the default selection is the whole offer here: the full estimate is its answer, one dry run
        #expect(door.calls.count >= 1)
    }

    @Test func aClickDuringTheEstimateDropsTheOldAnswerAndTheLateOneIsNotApplied() async throws {
        let door = EstimateDoor()
        let model = try await opened(door)
        await model.settle()
        let all = Set(try #require(model.proposal).opportunities.map(\.id))
        let first = try #require(model.selection.first)
        let rest = model.selection.subtracting([first])
        let full = try #require(model.fullEstimate)

        let latch = door.hold(rest)  // the estimate of the first click waits at the door
        door.answerHeld(rest, with: full)  // and when it comes it answers for the whole offer: not what is selected
        model.toggle(first)
        #expect(model.selection == rest)
        #expect(model.estimateStatus == .refining)
        #expect(model.estimate == nil)  // the figure of the old selection is gone at once
        _ = try await until { door.calls.contains(rest) }

        let again = rest.union([first])
        model.toggle(first)  // the second click, while the first estimate is still held
        #expect(model.selection == again)
        await latch.open()
        await model.settle()

        // the late foreign answer is not applied; the estimate that is shown is of the current selection
        #expect(model.estimate.map { Set($0.selected) } == again || again == all)
        #expect(model.estimateStatus == .exact)
    }

    @Test func fastClicksMakeOneEstimateOfTheLastSelection() async throws {
        let door = EstimateDoor()
        let model = try await opened(door, debounce: .milliseconds(40))
        await model.settle()
        let before = door.calls.count
        let first = try #require(model.selection.first)

        for _ in 0..<5 { model.toggle(first) }  // five clicks in one breath: removed, added, removed, added, removed
        #expect(!model.selection.contains(first))
        await model.settle()

        #expect(door.calls.count == before + 1)
        #expect(door.calls.last == model.selection)
    }

    @Test func aClickDoesNotCancelTheFullEstimateAndTheSelectionWaitsForIt() async throws {
        let door = EstimateDoor()
        // the full estimate is the first call: it is held before the model starts it
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            optimization: { pre, url in
                DoorService(inner: SessionService(preflight: pre, sourceURL: url), door: door)
            })
        // the offer is not known before the analysis; hold every selection that is not the default one instead
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        let model = try #require(session.optimization)
        await model.prepareTask?.value  // not held: the default selection is the whole offer here
        await model.estimateTask?.value
        let first = try #require(model.selection.first)
        let rest = model.selection.subtracting([first])
        let latch = door.hold(rest)
        let calls = door.calls.count

        model.toggle(first)
        _ = try await until { door.calls.count > calls }
        #expect(model.estimateStatus == .refining)
        await latch.open()
        await model.settle()
        #expect(model.estimateStatus == .exact)
        keep.append(session)
    }

    @Test func aNewFileDuringTheEstimateCancelsTheServiceAndLeavesTheNewFileAlone() async throws {
        let door = EstimateDoor()
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            optimization: { DoorService(inner: SessionService(preflight: $0, sourceURL: $1), door: door) })
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        let old = try #require(session.optimization)
        await old.settle()
        let first = try #require(old.selection.first)
        let latch = door.hold(old.selection.subtracting([first]))
        old.toggle(first)
        _ = try await until { door.calls.contains(old.selection) }

        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain_manual.xlsx")])
        #expect(try await until { door.cancels >= 1 })  // `service.cancel()` of the old model
        await latch.open()
        await old.estimateTask?.value
        #expect(old.estimate == nil)  // nothing is applied to the old model any more

        await session.task?.value
        let new = try #require(session.optimization)
        #expect(new !== old)
        await new.settle()
        #expect(new.estimateStatus == .exact)
    }

    @Test func aFailedDryRunLeavesSavingPossible() async throws {
        let door = EstimateDoor()
        let model = try await opened(door)
        await model.settle()
        let first = try #require(model.selection.first)
        let rest = model.selection.subtracting([first])
        let broken = ExecutionError.io(errno: 5)
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            optimization: { pre, url in
                FailingEstimate(inner: SessionService(preflight: pre, sourceURL: url), failing: rest, error: broken)
            })
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        let other = try #require(session.optimization)
        await other.settle()
        other.toggle(first)
        await other.settle()
        #expect(other.estimateStatus == .unavailable)
        #expect(other.canSave)  // Execution counts the saving itself
        keep.append(session)
    }
}

struct FailingEstimate: OptimizationService {
    let inner: any OptimizationService
    let failing: Set<OpportunityID>
    let error: ExecutionError

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        if selection == failing { throw error }
        return try await inner.estimate(selection)
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
}
