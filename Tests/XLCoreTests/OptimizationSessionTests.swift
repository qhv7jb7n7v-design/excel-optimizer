import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// OptimizationSession (design 2.2, section 8; T16): the proposals, the estimate that a new analysis cancels,
// a change of selection that compresses nothing again, the `nothingToGain` verdict reaching the caller, and
// `execute` returning the report of screen U-05.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let pkg001 = OpportunityID(rawValue: "PKG-001")
private let pkg003 = OpportunityID(rawValue: "PKG-003")

/// An optimizer that offers what the test built from the opened workbook.
private struct StubOptimizer: Optimizer {
    let id: ModuleID
    let make: @Sendable (PreflightResult) throws -> OptimizerOutput
    let result: PreflightResult

    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try make(result)
    }
}

private struct Boom: Error {}

private func recompression(_ result: PreflightResult, only: Set<PartName>? = nil) throws -> OptimizationOpportunity {
    let index = try #require(result.context?.index)
    let changes = index.entries.compactMap { entry -> PartChange? in
        guard let part = entry.part, entry.method == .deflated else { return nil }
        if let only, !only.contains(part) { return nil }
        return PartChange(part: part, action: .recompressIfSmaller)
    }
    return OptimizationOpportunity(
        id: pkg001, risk: .low, heuristic: SizeEstimate(bytes: 100, confidence: Fixed1(rounding: 0.5)),
        changeSet: ChangeSet(changes))
}

/// PKG-003 on `PKG-003/pos_calcchain.xlsx`: the part, its relationship and its Override.
private func calcChain() -> OptimizationOpportunity {
    let part = PartName(rawValue: "/xl/calcChain.xml")
    return OptimizationOpportunity(
        id: pkg003, risk: .low, heuristic: SizeEstimate(bytes: 200, confidence: Fixed1(rounding: 1)),
        changeSet: ChangeSet([
            PartChange(part: part, action: .delete),
            PartChange(
                part: PartName(rawValue: "/xl/_rels/workbook.xml.rels"),
                action: .edit([XMLEdit(selector: .relationship(id: "rId2"), removal: .element, expectedMatches: 1)])),
            PartChange(
                part: .contentTypes,
                action: .edit([
                    XMLEdit(selector: .contentTypeOverride(part: part), removal: .element, expectedMatches: 1)
                ])),
        ]))
}

private struct Opened {
    let fixture: String
    let result: PreflightResult
    let url: URL

    init(_ fixture: String) async {
        self.fixture = fixture
        url = Fixtures.url(fixture)
        result = await preflight(url, limits: ReadLimits(), log: SilentLog())
    }

    func session(
        _ make: @escaping @Sendable (PreflightResult) throws -> [OptimizationOpportunity],
        beforeEstimate: @escaping @Sendable () async -> Void = {}
    ) -> OptimizationSession {
        let stub = StubOptimizer(
            id: ModuleID(rawValue: "STUB"), make: { OptimizerOutput(opportunities: try make($0)) }, result: result)
        return OptimizationSession(
            preflight: result, optimizers: [stub], sourceURL: url, beforeEstimate: beforeEstimate)
    }
}

/// Holds the first estimate until it is cancelled; later ones pass.
private actor Gate {
    private var calls = 0

    func hold() async {
        calls += 1
        guard calls == 1 else { return }
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

private func waitUntilEstimating(_ session: OptimizationSession) async {
    for _ in 0..<2000 where !(await session.isEstimating) { try? await Task.sleep(for: .milliseconds(2)) }
}

private final class PhaseLog: ExecutionProgress {
    let phases = Mutex<[ExecutionPhase]>([])

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        phases.withLock { $0.append(phase) }
    }
}

@Suite struct OptimizationSessionTests {
    // MARK: C-1, C-2 (design 2.7)

    @Test func theAnalysisResultCarriesThePackageOfTheAnalysis() async throws {
        let url = Fixtures.url("PKG-003/pos_calcchain.xlsx")
        let runner = AnalysisRunner(analyzers: [], limits: ReadLimits(), log: SilentLog())
        let result = try await runner.run(url)
        let gate = try #require(result.preflight)
        #expect(gate.package != nil)
        #expect(gate.policy.canAnalyze)
        // the descriptor of the analysis: the session verifies the very file the report hashed
        let session = OptimizationSession(preflight: gate, optimizers: [], sourceURL: url)
        #expect(try await session.verifySource().sha256 == result.file.sha256)
        // a rejected file has none
        let rejected = try await runner.run(Fixtures.url("F-01/no_such_file.xlsx"))
        #expect(rejected.preflight == nil)
    }

    @Test func verifySourceRunsOnceAndExecuteDoesNotRepeatThePhase() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { [try recompression($0)] }
        let first = try await session.verifySource()
        #expect(first.writeBlockers.isEmpty)
        #expect(first.partsChecked > 0)
        #expect(try await session.verifySource() == first)

        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PhaseLog()
        _ = try await session.execute(
            [pkg001], granted: [], to: .sibling(folder.appending(path: "a.xlsx"), overwrite: false), progress: log)
        let phases = log.phases.withLock { $0 }
        #expect(!phases.contains(.verifyingSource))
        #expect(phases.contains(.writing))

        // without verifySource the phase runs inside execute
        let other = opened.session { [try recompression($0)] }
        let again = PhaseLog()
        _ = try await other.execute(
            [pkg001], granted: [], to: .sibling(folder.appending(path: "b.xlsx"), overwrite: false), progress: again)
        #expect(again.phases.withLock { $0 }.contains(.verifyingSource))
    }

    @Test func aDamagedSourceIsKnownBeforeExecuteAndBlocksIt() async throws {
        let opened = await Opened("PKG-001/neg_crc_mismatch.xlsx")
        let session = opened.session { [try recompression($0)] }
        let report = try await session.verifySource()
        #expect(!report.damaged.isEmpty)
        #expect(report.writeBlockers == [.crcMismatchInSource])
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "out.xlsx")
        await #expect(throws: ExecutionError.blocked([.crcMismatchInSource])) {
            try await session.execute(
                [pkg001], granted: [], to: .sibling(target, overwrite: false), progress: NoExecutionProgress())
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func cancellingVerifySourceCachesNothing() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { _ in [] }
        let running = Task { () async -> ExecutionError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(ExecutionError) {
                _ = try await session.verifySource()
                return nil
            } catch {
                return error
            }
        }
        #expect(await running.value == .cancelled)
        #expect(try await session.verifySource().writeBlockers.isEmpty)
    }

    // MARK: Proposals

    @Test func proposalsCollectTheOptimizersAndKeepTheAnswer() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { [try recompression($0), calcChain()] }
        let proposal = await session.proposals()
        #expect(proposal.opportunities.map(\.id) == [pkg001, pkg003])
        #expect(proposal.defaultSelection == [pkg001, pkg003])
        #expect(proposal.blockers.isEmpty)
        #expect(proposal.canWrite)
        #expect(proposal.heuristic.bytes == 300)
        #expect(proposal.failedModules.isEmpty)
        #expect(await session.proposals().opportunities == proposal.opportunities)
        #expect(await session.heuristic(selection: [pkg003]).bytes == 200)
    }

    @Test func anOptimizerThatThrowsIsListedAndTheOthersStay() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let good = StubOptimizer(
            id: ModuleID(rawValue: "GOOD"), make: { OptimizerOutput(opportunities: [try recompression($0)]) },
            result: opened.result)
        let bad = StubOptimizer(id: ModuleID(rawValue: "BAD"), make: { _ in throw Boom() }, result: opened.result)
        let session = OptimizationSession(preflight: opened.result, optimizers: [bad, good], sourceURL: opened.url)
        let proposal = await session.proposals()
        #expect(proposal.failedModules == [ModuleID(rawValue: "BAD")])
        #expect(proposal.opportunities.map(\.id) == [pkg001])
    }

    @Test func aRejectedWorkbookOffersNothingAndCannotBeEstimated() async throws {
        let opened = await Opened("PKG-001/pos_xlsb.xlsb")
        // a workbook with no package: analysis only
        let rejected = PreflightResult(
            format: opened.result.format, policy: opened.result.policy, findings: [], context: nil, package: nil)
        let session = OptimizationSession(preflight: rejected, optimizers: [], sourceURL: opened.url)
        let proposal = await session.proposals()
        #expect(proposal.opportunities.isEmpty)
        #expect(!proposal.canWrite)
        await #expect(throws: ExecutionError.sourceNotWritable) { try await session.estimateAll() }
    }

    // MARK: Cancellation

    @Test func theEstimateIsCancelledWhenANewAnalysisStarts() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let gate = Gate()
        let session = opened.session({ [try recompression($0), calcChain()] }, beforeEstimate: { await gate.hold() })
        let running = Task { () async -> ExecutionError? in
            do throws(ExecutionError) {
                _ = try await session.estimateAll()
                return nil
            } catch {
                return error
            }
        }
        await waitUntilEstimating(session)
        #expect(await session.isEstimating)
        await session.cancel()  // what the App does when a new analysis starts
        #expect(await running.value == .cancelled)
        #expect(!(await session.isEstimating))
        // the session stays usable
        let estimate = try await session.estimateAll()
        #expect(estimate.resultSize < estimate.sourceSize)
    }

    @Test func aNewEstimateCancelsThePreviousOne() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let gate = Gate()
        let session = opened.session({ [try recompression($0), calcChain()] }, beforeEstimate: { await gate.hold() })
        let first = Task { () async -> ExecutionError? in
            do throws(ExecutionError) {
                _ = try await session.estimate([pkg001])
                return nil
            } catch {
                return error
            }
        }
        await waitUntilEstimating(session)
        let second = try await session.estimate([pkg003])
        #expect(await first.value == .cancelled)
        #expect(second.selected == [pkg003])
    }

    @Test func cancellingTheCallerCancelsTheEstimate() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let gate = Gate()
        let session = opened.session({ [try recompression($0)] }, beforeEstimate: { await gate.hold() })
        let running = Task { () async -> ExecutionError? in
            do throws(ExecutionError) {
                _ = try await session.estimateAll()
                return nil
            } catch {
                return error
            }
        }
        await waitUntilEstimating(session)
        running.cancel()
        #expect(await running.value == .cancelled)
    }

    // MARK: Cache

    @Test func aChangeOfSelectionCompressesNothingAgain() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { [try recompression($0), calcChain()] }
        let all = try await session.estimateAll()
        let log = await session.compressionLog
        #expect(!log.isEmpty)
        // every selection once (a part the full plan deleted may be compressed once for PKG-001 alone) ...
        for selection: Set<OpportunityID> in [[pkg001], [pkg003], [pkg001, pkg003]] {
            _ = try await session.estimate(selection)
        }
        let afterFirstRound = await session.compressionLog
        #expect(Set(afterFirstRound).count == afterFirstRound.count, "a part was compressed twice with one action")
        // ... and again: nothing
        for selection: Set<OpportunityID> in [[pkg001, pkg003], [pkg003], [pkg001]] {
            _ = try await session.estimate(selection)
        }
        #expect(await session.compressionLog == afterFirstRound)
        #expect(try await session.estimate([pkg001, pkg003]) == all)
    }

    // MARK: Nothing to gain

    @Test func theNothingToGainVerdictReachesTheCaller() async throws {
        // parts the codec cannot make smaller are found by compressing, as `propose` cannot know them
        var found: (fixture: String, parts: Set<PartName>)?
        for fixture in [
            "PKG-001/pos_weak_deflate.xlsx", "PKG-001/neg_nothing_to_gain.xlsx", "PKG-003/pos_calcchain.xlsx",
        ] {
            let opened = await Opened(fixture)
            let estimate = try await opened.session { [try recompression($0)] }.estimateAll()
            let stuck = Set(estimate.parts.filter { $0.kind == .notSmaller }.map(\.part))
            if !stuck.isEmpty {
                found = (fixture, stuck)
                break
            }
        }
        let (fixture, parts) = try #require(found)
        let opened = await Opened(fixture)
        let session = opened.session { [try recompression($0, only: parts)] }
        let estimate = try await session.estimate([pkg001])
        #expect(estimate.nothingToGain == [pkg001])
        #expect(estimate.offered.isEmpty)
        #expect(estimate.savings.first?.verdict == .nothingToGain)
    }

    // MARK: Execute

    @Test func executeReturnsTheReportOfU05() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { [try recompression($0), calcChain()] }
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "out.xlsx")

        let selection: Set<OpportunityID> = [pkg001, pkg003]
        let estimate = try await session.estimate(selection)
        let report = try await session.execute(
            selection, granted: [], to: .sibling(target, overwrite: false), progress: NoExecutionProgress())

        #expect(report.target == target)
        #expect(report.selected == [pkg001, pkg003])
        #expect(report.l1.passed)
        #expect(report.saved > 0)
        #expect(report.parts.contains { $0.kind == .deleted })
        #expect(!report.sourceSHA256.isEmpty)
        // the dry run is the same pipeline: its figures are the report's
        #expect(estimate.resultSize == report.resultSize)
        #expect(estimate.parts == report.parts)
        // U-05: the saving of every opportunity is in the report itself, equal to the estimate's
        #expect(estimate.savings == report.savings)
        #expect(estimate.overhead == report.overhead)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int64)
        #expect(size == report.resultSize)
    }

    @Test func executeRefusesWithoutConfirmationAndWritesNothing() async throws {
        let opened = await Opened("META-001/pos_printer_settings.xlsx")
        let confirmed = OptimizationOpportunity(
            id: pkg003, risk: .medium, confirmations: [.printerSettingsReset],
            changeSet: ChangeSet([
                PartChange(part: PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), action: .delete)
            ]))
        let session = opened.session { _ in [confirmed] }
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "out.xlsx")
        await #expect(throws: ExecutionError.confirmationMissing([.printerSettingsReset])) {
            try await session.execute(
                [pkg003], granted: [], to: .sibling(target, overwrite: false), progress: NoExecutionProgress())
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: A write while the figures are on their way (T18; В-1 of the review of 2.7 T6)

    /// Wherever the background is, the write equals its estimate and the same stream goes on to its end.
    /// nil: the write comes at once, whatever is running then.
    @Test(arguments: [0, 1, 2, nil]) func aWriteHoldsTheFiguresBackAndTheyGoOn(step: Int?) async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let steps = Steps(stopAt: step)
        let session = opened.session(
            { [try recompression($0), calcChain()] }, beforeEstimate: { await steps.hold() })
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let selection: Set<OpportunityID> = [pkg001, pkg003]
        let stream = await session.figures(for: selection)
        // three dry runs: the selection, then each alone
        if step != nil { while !(await steps.isHolding) { try await Task.sleep(for: .milliseconds(1)) } }
        // refused, then written: neither ends the stream
        await #expect(throws: ExecutionError.plan(.unknownOpportunity(OpportunityID(rawValue: "NOPE")))) {
            try await session.execute(
                [OpportunityID(rawValue: "NOPE")], granted: [],
                to: .sibling(folder.appending(path: "no.xlsx"), overwrite: false), progress: NoExecutionProgress())
        }
        let report = try await session.execute(
            selection, granted: [], to: .sibling(folder.appending(path: "out.xlsx"), overwrite: false),
            requireSaving: true, progress: NoExecutionProgress())
        var states: [SavingsFigures] = []
        for await figures in stream { states.append(figures) }
        let last = try #require(states.last)
        #expect(last.isComplete && last.failure == nil && states.allSatisfy { $0.failure == nil })
        #expect(last.expected.bytes == report.saved && last.estimate?.savings == report.savings)
        // a final figure never turns into a guess again
        for (before, after) in zip(states, states.dropFirst()) {
            #expect(before.expected.isApproximate || !after.expected.isApproximate)
            #expect(before.gross.isApproximate || !after.gross.isApproximate)
        }
        let log = await session.compressionLog
        #expect(Set(log).count == log.count, "a part was compressed twice with one action")
    }

    @Test func aSelectionChosenDuringAWriteIsAnsweredAfterIt() async throws {
        let opened = await Opened("PKG-003/pos_calcchain.xlsx")
        let session = opened.session { [try recompression($0), calcChain()] }
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        async let written = session.execute(
            [pkg001], granted: [], to: .sibling(folder.appending(path: "out.xlsx"), overwrite: false),
            progress: NoExecutionProgress())
        var last: SavingsFigures?
        for await figures in await session.figures(for: [pkg003]) { last = figures }
        #expect(last?.isComplete == true && last?.selection == [pkg003])
        #expect(try await written.l1.passed)
    }
}

/// Holds the dry run with this number until it is cancelled; the others pass.
private actor Steps {
    private let stopAt: Int?
    private var calls = 0
    private(set) var isHolding = false

    init(stopAt: Int?) { self.stopAt = stopAt }

    func hold() async {
        calls += 1
        // a run that starts again after a write calls again: without a number nothing is ever held
        guard let stopAt, calls == stopAt + 1 else { return }
        isHolding = true
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
    }
}
