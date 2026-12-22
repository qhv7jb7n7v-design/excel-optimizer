import Crypto
import Foundation
import Synchronization
import Testing
import XLCore
import XLPackage
import XLReport

@testable import XLApp

// MARK: Helpers (shared with OptimizationEstimateTests)

/// A copy of a fixture in a folder of its own: a write may go next to it and nothing is left behind.
struct Workfolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "xlopt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func copy(_ fixture: String) throws -> URL {
        let target = url.appending(path: URL(filePath: fixture).lastPathComponent)
        try FileManager.default.copyItem(at: AnalysisFixtures.url(fixture), to: target)
        return target
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

typealias ServiceWrap = @Sendable (any OptimizationService) -> any OptimizationService

/// Opens `file` in a session (the real analysis) and waits for the optimization model to be made.
@MainActor
func openedSession(
    _ file: URL, wrap: @escaping ServiceWrap = { $0 }
) async -> (session: AnalysisSession, model: OptimizationModel?) {
    let session = AnalysisSession(
        service: RunnerService(), language: .en, access: Recorder().access,
        optimization: { wrap(SessionService(preflight: $0, sourceURL: $1)) })
    session.open([file])
    await session.task?.value
    // a session that is freed shuts its model down (the window is closed); tests that drop it keep their model
    openedSessions.withLock { $0.append(session) }
    return (session, session.optimization)
}

private let openedSessions = Mutex<[AnalysisSession]>([])

extension OptimizationModel {
    /// The chain of the model (plan, check, full estimate) and the estimate of the selection have ended.
    func settle() async {
        await prepareTask?.value
        // the figures may start another stream (an operation that turned out useless)
        var last: Task<Void, Never>?
        while let task = estimateTask, task != last {
            last = task
            await task.value
        }
    }

    func id(_ text: String) -> OpportunityID? {
        proposal?.opportunities.first { $0.id.rawValue == text }?.id
    }
}

func sha(_ file: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
}

// MARK: Tests

@MainActor
@Suite struct OptimizationModelTests {
    @Test func aWorkbookWithACalcChainOffersLowRiskOperationsAndEstimatesThemExactly() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()

        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let proposal = try #require(model.proposal)
        #expect(!model.selection.isEmpty)
        #expect(model.selection == proposal.defaultSelection)
        #expect(proposal.opportunities.filter { model.selection.contains($0.id) }.allSatisfy { $0.risk == .low })
        #expect(model.integrity == .sound)
        #expect(model.estimateStatus == .exact)
        #expect((model.estimate?.saved ?? 0) > 0)
        #expect(model.canSave)
        _ = session
    }

    @Test func aMediumOperationIsNotSelectedAndAsksItsConfirmationOnSave() async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url("META-001/pos_printer_settings.xlsx"))
        let model = try #require(found)
        await model.settle()

        let printer = try #require(
            model.proposal?.opportunities.first { $0.confirmations.contains(.printerSettingsReset) })
        #expect(!model.selection.contains(printer.id))
        #expect(!model.requiredConfirmations.contains(.printerSettingsReset))

        model.toggle(printer.id)
        #expect(model.selection.contains(printer.id))
        #expect(model.requiredConfirmations.contains(.printerSettingsReset))
        await model.settle()
        model.requestSave()
        guard case .confirming(let required) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(required.contains(.printerSettingsReset))

        model.confirm([])  // not everything ticked: the sheet stays
        guard case .confirming = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        model.backToPlan()  // Cancel: nothing written, the selection stays
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(model.selection.contains(printer.id))

        model.requestSave()
        model.confirm(Set(required))
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
    }

    @Test func aSignedBookAsksTheSignatureEvenForRecompressionAlone() async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url("PKG-001/pos_signed.xlsx"))
        let model = try #require(found)
        await model.settle()

        #expect(model.proposal?.confirmations.contains(.signedPackage) == true)
        #expect(model.requiredConfirmations.contains(.signedPackage))
        model.requestSave()
        guard case .confirming(let required) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(required.contains(.signedPackage))
    }

    @Test func iterativeCalculationIsAskedWhenTheCalcChainGoes() async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url("PKG-003/neg_iterate.xlsx"))
        let model = try #require(found)
        await model.settle()

        let all = Set(model.proposal?.opportunities.map(\.id) ?? [])
        for id in all.subtracting(model.selection) { model.toggle(id) }
        #expect(model.requiredConfirmations.contains(.iterativeCalculation))
    }

    @Test func aDamagedSourceBlocksThePlanBeforeAnyChoiceOfPlace() async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url("PKG-001/neg_crc_mismatch.xlsx"))
        let model = try #require(found)
        await model.settle()

        if case .damaged(let parts) = model.integrity {
            #expect(!parts.isEmpty)
        } else if case .unavailable = model.phase {
            // the format policy already blocks the copy (the corrupt part was found by the preflight)
        } else {
            Issue.record("integrity \(model.integrity), phase \(model.phase)")
        }
        #expect(!model.canSave)
        model.requestSave()
        switch model.phase {
        case .confirming, .choosingTarget, .writing:
            Issue.record("the sheet or the panel opened for a damaged file")
        default: break
        }
    }

    @Test(arguments: ["F-01/pos_xlsx_backslash_names.xlsx", "F-01/pos_xlam_addin.xlam"])
    func anAnalysisOnlyFileHasNoPlan(_ fixture: String) async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url(fixture))
        let model = try #require(found)
        await model.settle()

        guard case .unavailable(.blocked(let blockers)) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(!blockers.isEmpty)
        #expect(!model.canSave)
        model.requestSave()
        guard case .unavailable = model.phase else {
            Issue.record("requestSave left Unavailable")
            return
        }
    }

    @Test func aRefusedFileHasNoOptimization() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("F-01/neg_random.xlsx"))
        #expect(found == nil)
        #expect(session.optimization == nil)
    }

    // MARK: Writing

    @Test func aWriteGivesTheReportOfTheExecutionAndLeavesTheSourceAsItWas() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let before = try sha(file)
        let (_, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        let estimated = try #require(model.estimate)

        model.requestSave()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let target = folder.url.appending(path: "copy.xlsx")
        model.save(to: target)
        guard case .writing = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        await model.writeTask?.value

        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(report.target.lastPathComponent == "copy.xlsx")
        #expect(report.l1.passed)
        #expect(report.resultSize == estimated.resultSize)  // the dry run equals the write, to the byte
        #expect(report.savings.reduce(0) { $0 + $1.bytes } + report.overhead == report.saved)
        #expect(try Data(contentsOf: target).count == Int(report.resultSize))
        #expect(try sha(file) == before)  // the source is untouched
        #expect(report.sourceSHA256 == before)

        model.backToPlan()
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
    }

    @Test func aTargetThatIsTheSourceOrHasAnotherExtensionIsRefusedBeforeTheWrite() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let link = folder.url.appending(path: "link.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let hard = folder.url.appending(path: "hard.xlsx")
        try FileManager.default.linkItem(at: file, to: hard)
        let (_, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()

        for same in [file, link, hard] {
            model.requestSave()
            model.save(to: same)
            guard case .failed(.targetIsSource) = model.phase else {
                Issue.record("\(same.lastPathComponent): \(model.phase)")
                return
            }
            model.backToPlan()
        }
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsm"))
        guard case .failed(.targetExtension) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted() == [
                "hard.xlsx", "link.xlsx", "pos_calcchain.xlsx",
            ])
    }

    @Test func aCopyIsNotOfferedAgainWhenTheOptimizerHasNothingLeftToGain() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-001/pos_weak_deflate.xlsx")
        let (_, first) = await openedSession(file)
        let model = try #require(first)
        await model.settle()
        model.requestSave()
        let written = folder.url.appending(path: "again.xlsx")
        model.save(to: written)
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        let (_, second) = await openedSession(written)
        let again = try #require(second)
        await again.settle()
        // what our own writer produced has nothing left for recompression: no checkbox, no copy
        #expect(!again.notOffered.isEmpty || !again.canSave)
        #expect(!again.canSave || again.estimate.map { $0.saved > 0 } == true)
    }

    // MARK: Errors

    @Test(arguments: [
        ExecutionError.blocked([.crcMismatchInSource]), .targetIsSource, .targetExists, .targetNotRegularFile,
        .diskFull(needed: 10, available: 5), .io(errno: 5), .sourceChanged, .sourceNotWritable,
        .replacementDirectoryUnavailable, .unwritable(reason: "x"),
        .sourcePartUnreadable(PartName(rawValue: "xl/workbook.xml")),
    ])
    func everyFailureOfTheWriteEndsInTheFailedScreenWithoutACopy(_ error: ExecutionError) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (_, found) = await openedSession(file) { Throwing(inner: $0, error: error) }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value

        guard case .failed(.execution(let shown)) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(shown == error)
        model.backToPlan()
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(model.selection == model.proposal?.defaultSelection)
    }

    @Test func aCancelledWriteReturnsToThePlanWithANoticeAndAMissingConfirmationOpensTheSheet() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (_, found) = await openedSession(file) { Throwing(inner: $0, error: .cancelled) }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(model.notice == .writeCancelled)
        await model.settle()
        #expect(model.estimateStatus == .exact)

        let (_, other) = await openedSession(file) {
            Throwing(inner: $0, error: .confirmationMissing([.signedPackage]))
        }
        let sheet = try #require(other)
        await sheet.settle()
        sheet.requestSave()
        sheet.save(to: folder.url.appending(path: "copy2.xlsx"))
        await sheet.writeTask?.value
        guard case .confirming(let missing) = sheet.phase else {
            Issue.record("phase \(sheet.phase)")
            return
        }
        #expect(missing == [.signedPackage])
    }

    // MARK: Cancelling a write

    @Test func cancellingTheWriteStopsItAndKeepsNoCopy() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let gate = Latch()
        let entered = Latch()
        let (_, found) = await openedSession(file) {
            Waiting(inner: $0, entered: entered, gate: gate)
        }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await entered.wait()
        guard case .writing(let progress) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(progress.phase == .verifyingSource || progress.phase == .writing)

        model.cancelWrite()
        await gate.open()
        await model.writeTask?.value
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(model.notice == .writeCancelled)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "copy.xlsx").path))
    }

    @Test func aFileThatComesDuringTheWriteIsNotTaken() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let other = try folder.copy("A-01/pos_minimal.xlsx")
        let gate = Latch()
        let entered = Latch()
        let (session, found) = await openedSession(file) {
            Waiting(inner: $0, entered: entered, gate: gate)
        }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await entered.wait()

        session.open([other])
        #expect(model.notice == .waitForWrite)
        #expect(session.optimization === model)
        #expect(session.result?.file.name.value == "pos_calcchain.xlsx")

        await gate.open()
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
    }

    @Test func aNewFileDropsTheModelOfTheOldOneAndTheAccessEndsWithIt() async throws {
        let first = AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")
        let second = AnalysisFixtures.url("A-01/pos_minimal.xlsx")
        let recorder = Recorder()
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: recorder.access,
            optimization: { SessionService(preflight: $0, sourceURL: $1) })

        session.open([first])
        await session.task?.value
        let model = try #require(session.optimization)
        // the access stays while the report is on the screen (O-1)
        #expect(recorder.all == ["start pos_calcchain.xlsx"])

        session.open([second])
        #expect(session.optimization == nil)
        #expect(recorder.all.contains("stop pos_calcchain.xlsx"))
        await session.task?.value
        #expect(session.optimization !== model)
        // the old model does not move any more
        model.toggle(OpportunityID(rawValue: "PKG-001"))
        #expect(model.isWriting == false)
    }
}

// MARK: Stubs

/// The real service, except that `execute` fails with `error` (and `.cancelled` is a cancellation).
struct Throwing: OptimizationService {
    let inner: any OptimizationService
    let error: ExecutionError

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        await inner.figures(for: selection)
    }
    func counts() async -> [OpportunityID: [OptimizationCount]] { await inner.counts() }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        throw error
    }
    func cancel() async { await inner.cancel() }
}

/// The real service, but `execute` stops at a door first. A cancellation while it waits ends the write.
struct Waiting: OptimizationService {
    let inner: any OptimizationService
    let entered: Latch
    let gate: Latch

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        await inner.figures(for: selection)
    }
    func counts() async -> [OpportunityID: [OptimizationCount]] { await inner.counts() }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        progress(.verifyingSource, 0, 1)
        await entered.open()
        await gate.wait()
        if Task.isCancelled { throw .cancelled }
        return try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
}
