import Foundation
import Synchronization
import Testing
import XLCore
import XLPackage

@testable import XLApp

// The findings of the review after T6 (design 2.7, log): a write during the full estimate, a model after
// shutdown, the sheet after a missing confirmation, damage found only by Execution, a window closed in a write.

/// The real service with scripted behaviour at its doors.
final class Script: Sendable {
    private struct State {
        var estimateCalls = 0
        var cancelPending = false
        var sawCancellation: Bool?
    }

    /// The first `estimate` (the full dry run of the model) waits here.
    let holdFirstEstimate = Latch()
    /// With it the held estimate ends as cancelled when an `execute` came while it waited (as `session.cancel()`).
    let writeCancelsHeldEstimate: Bool
    /// The held estimate answers with its first operation as "nothing to gain".
    let marksFirstUseless: Bool
    let verifyError: ExecutionError?
    let executeError: ExecutionError?
    /// `execute` stops at `gate` after it has opened `entered`; it records whether it was cancelled meanwhile.
    let entered = Latch()
    let gate = Latch()
    let stopsExecute: Bool
    private let holdsEstimate: Bool
    private let state = Mutex(State())

    init(
        holdsEstimate: Bool = false, writeCancelsHeldEstimate: Bool = false, marksFirstUseless: Bool = false,
        verifyError: ExecutionError? = nil, executeError: ExecutionError? = nil, stopsExecute: Bool = false
    ) {
        self.holdsEstimate = holdsEstimate
        self.writeCancelsHeldEstimate = writeCancelsHeldEstimate
        self.marksFirstUseless = marksFirstUseless
        self.verifyError = verifyError
        self.executeError = executeError
        self.stopsExecute = stopsExecute
    }

    var estimateCalls: Int { state.withLock { $0.estimateCalls } }
    var sawCancellation: Bool? { state.withLock { $0.sawCancellation } }

    fileprivate func enterEstimate() -> (held: Bool, cancelled: Bool) {
        state.withLock {
            $0.estimateCalls += 1
            return (holdsEstimate && $0.estimateCalls == 1, false)
        }
    }

    fileprivate func consumeCancel() -> Bool {
        state.withLock { state in
            let pending = state.cancelPending
            state.cancelPending = false
            return pending && writeCancelsHeldEstimate
        }
    }

    fileprivate func noteExecute() { state.withLock { $0.cancelPending = true } }
    fileprivate func noteCancellation(_ value: Bool) { state.withLock { $0.sawCancellation = value } }
}

struct ScriptedService: OptimizationService {
    let inner: any OptimizationService
    let script: Script

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport {
        if let error = script.verifyError { throw error }
        return try await inner.verifySource()
    }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func estimate(_ selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        let (held, _) = script.enterEstimate()
        guard held else { return try await inner.estimate(selection) }
        await script.holdFirstEstimate.wait()
        if script.consumeCancel() { throw .cancelled }
        let answer = try await inner.estimate(selection)
        guard script.marksFirstUseless else { return answer }
        return Self.withFirstUseless(answer)
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        script.noteExecute()
        if script.stopsExecute {
            progress(.verifyingSource, 0, 1)
            await script.entered.open()
            await script.gate.wait()
            script.noteCancellation(Task.isCancelled)
            if Task.isCancelled { throw .cancelled }
        }
        if let error = script.executeError { throw error }
        return try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }

    /// The answer of the dry run with one verdict changed: the type has no memberwise initializer, JSON has.
    private static func withFirstUseless(_ answer: SavingsEstimate) -> SavingsEstimate {
        guard let data = try? JSONEncoder().encode(answer),
            var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            var savings = object["savings"] as? [[String: Any]], !savings.isEmpty
        else { return answer }
        savings[0]["verdict"] = SavingVerdict.nothingToGain.rawValue
        object["savings"] = savings
        guard let changed = try? JSONSerialization.data(withJSONObject: object),
            let decoded = try? JSONDecoder().decode(SavingsEstimate.self, from: changed)
        else { return answer }
        return decoded
    }
}

@MainActor
@Suite struct OptimizationReviewTests {
    private func open(
        _ fixture: String, _ script: Script, file: URL? = nil
    ) async throws -> (AnalysisSession, OptimizationModel) {
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            optimization: { ScriptedService(inner: SessionService(preflight: $0, sourceURL: $1), script: script) })
        session.open([file ?? AnalysisFixtures.url(fixture)])
        await session.task?.value
        return (session, try #require(session.optimization))
    }

    // MARK: В-1, М-4

    @Test func aSaveBeforeTheFullEstimateEndsDoesNotLeaveTheTotalRefiningForEver() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let script = Script(holdsEstimate: true, writeCancelsHeldEstimate: true)
        let (session, model) = try await open("", script, file: file)
        _ = try await until { model.integrity == .sound }
        #expect(model.estimateStatus == .refining)
        #expect(model.fullEstimate == nil)
        #expect(model.canSave)  // "refining" does not switch the button off (design 2.7 §3.3)

        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        await script.holdFirstEstimate.open()  // the full estimate wakes up cancelled, as `execute` took the service
        await model.prepareTask?.value
        #expect(model.fullEstimate == nil)

        model.backToPlan()
        await model.settle()
        #expect(model.estimateStatus == .exact)
        #expect(model.fullEstimate != nil)
        _ = session
    }

    @Test func aFullEstimateThatEndsUnderTheSheetDoesNotChangeTheSelectionUntilThePlanIsBack() async throws {
        let script = Script(holdsEstimate: true, marksFirstUseless: true)
        let (session, model) = try await open("PKG-001/pos_signed.xlsx", script)
        _ = try await until { model.integrity == .sound }
        let chosen = model.selection
        model.requestSave()
        guard case .confirming = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        await script.holdFirstEstimate.open()
        await model.prepareTask?.value
        #expect(!model.notOffered.isEmpty)  // the dry run has answered ...
        #expect(model.selection == chosen)  // ... and the choice of the user is as it was under the sheet
        guard case .confirming = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        model.backToPlan()
        await model.settle()
        #expect(model.selection.isDisjoint(with: model.notOffered))
        #expect(model.estimateStatus == .exact)
        _ = session
    }

    // MARK: М-1

    @Test func aModelThatWasShutDownDoesNotAskNorWrite() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (session, model) = try await open("", Script(), file: file)
        await model.settle()
        model.requestSave()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        model.shutDown()
        #expect(model.writeTask == nil)
        model.save(to: folder.url.appending(path: "copy.xlsx"))  // the panel of the old window answers late
        #expect(model.writeTask == nil)
        if case .choosingTarget = model.phase { Issue.record("a held reference still sees the panel") }
        model.requestSave()
        model.confirm([])
        #expect(model.writeTask == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "copy.xlsx").path))
        _ = session
    }

    // MARK: М-2

    @Test func aMissingConfirmationOpensTheSheetWithEverythingTheSelectionNeedsAndEndsTheLoop() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("META-001/pos_printer_settings.xlsx")
        let script = Script(executeError: .confirmationMissing([.signedPackage]))
        let (session, model) = try await open("", script, file: file)
        await model.settle()
        let printer = try #require(
            model.proposal?.opportunities.first { $0.confirmations.contains(.printerSettingsReset) })
        model.toggle(printer.id)
        await model.settle()
        model.requestSave()
        model.confirm([.printerSettingsReset])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value

        guard case .confirming(let asked) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(Set(asked) == [.printerSettingsReset, .signedPackage])  // what was ticked is asked again with it
        model.confirm([.printerSettingsReset])  // not enough: the sheet stays
        guard case .confirming = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        model.confirm([.printerSettingsReset, .signedPackage])
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        _ = session
    }

    // MARK: М-3

    @Test(arguments: [true, false])
    func damageFoundOnlyByExecutionBlocksThePlanAfterTheErrorScreen(sourceCheckFailed: Bool) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let script = Script(
            verifyError: sourceCheckFailed ? .io(errno: 5) : nil, executeError: .blocked([.crcMismatchInSource]))
        let (session, model) = try await open("", script, file: file)
        await model.settle()
        #expect(model.integrity == (sourceCheckFailed ? .unknown : .sound))
        #expect(model.canSave)

        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .failed(.execution(.blocked)) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        model.backToPlan()
        guard case .damaged = model.integrity else {
            Issue.record("integrity \(model.integrity)")
            return
        }
        #expect(!model.canSave)  // not the same refusal at every press
        _ = session
    }

    // MARK: М-5

    @Test func aClosedWindowCancelsTheWriteInProgressAndLeavesNoCopy() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let script = Script(stopsExecute: true)
        var session: AnalysisSession? = nil
        weak var weakModel: OptimizationModel?
        do {
            let opened = try await open("", script, file: file)
            session = opened.0
            weakModel = opened.1
        }
        await weakModel?.settle()
        weakModel?.requestSave()
        weakModel?.save(to: folder.url.appending(path: "copy.xlsx"))
        await script.entered.wait()

        session = nil  // the window is closed
        await script.gate.open()
        #expect(try await until { script.sawCancellation != nil })
        #expect(script.sawCancellation == true)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "copy.xlsx").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["pos_calcchain.xlsx"])
        _ = session
    }
}
