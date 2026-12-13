import Foundation
import Synchronization
import Testing

@testable import XLCore

private let workbook = Fixtures.url("A-01/pos_shared_image.xlsx")

private final class Events: Sendable {
    private let list = Mutex<[String]>([])

    var all: [String] { list.withLock { $0 } }

    func add(_ event: AnalysisEvent) {
        let name =
            switch event {
            case .preflightFinished(let verdict): "preflight \(verdict.rawValue)"
            case .moduleStarted(let id): "start \(id.rawValue)"
            case .moduleFinished(let id, let status): "\(status == .completed ? "done" : "failed") \(id.rawValue)"
            }
        list.withLock { $0.append(name) }
    }
}

private func runner(_ analyzers: [any Analyzer]) -> AnalysisRunner {
    AnalysisRunner(analyzers: analyzers, limits: ReadLimits(), log: QuietLog())
}

@Suite struct AnalysisRunnerTests {
    @Test func aFailureOfOneModuleLeavesTheOthers() async throws {
        let events = Events()
        let result = try await runner([FailingStub(), FullStub()]).run(workbook) { events.add($0) }
        let modules = result.snapshot.modules
        #expect(modules.map(\.module.rawValue) == ["X-01", "X-02"])
        #expect(modules[0].status == .completed)
        #expect(modules[0].report != nil)
        #expect(
            modules[1].status
                == .failed(LocalizedText(key: "module.status.failed", arguments: [.literal("BrokenInvariant")])))
        #expect(modules[1].report == nil)
        #expect(modules[1].findings.map(\.code.rawValue) == ["X-02.moduleFailed"])
        #expect(modules[1].findings.map(\.severity) == [.error])
        #expect(result.file.sha256 != nil)
        #expect(events.all.first == "preflight supported")
        #expect(Set(events.all.dropFirst()) == ["start X-01", "start X-02", "done X-01", "failed X-02"])
    }

    @Test func theOrderDoesNotDependOnTheList() async throws {
        let analyzers: [any Analyzer] = [FullStub("X-09"), FullStub("X-01"), FailingStub("X-05")]
        for list in [analyzers, analyzers.reversed()] {
            let result = try await runner(list).run(workbook)
            #expect(result.snapshot.modules.map(\.module.rawValue) == ["X-01", "X-05", "X-09"])
        }
    }

    @Test func aSecondAnalyzerOfTheSameIdIsDropped() {
        let (kept, duplicates) = AnalysisRunner.unique([FullStub(), FailingStub("X-01"), FullStub("X-02")])
        #expect(kept.map(\.id.rawValue) == ["X-01", "X-02"])
        #expect(duplicates.map(\.rawValue) == ["X-01"])
    }

    @Test(arguments: ["F-01/neg_random.xlsx", "F-01/no_such_file.xlsx"])
    func noModulesForARejectedFile(path: String) async throws {
        let events = Events()
        let result = try await runner([FullStub()]).run(Fixtures.url(path)) { events.add($0) }
        #expect(result.snapshot.modules.isEmpty)
        #expect(!result.snapshot.policy.canAnalyze)
        #expect(result.snapshot.preflightFindings.map(\.code.rawValue) == ["F-01.formatRejected"])
        #expect(events.all.count == 1)
        #expect((result.file.sha256 == nil) == path.contains("no_such_file"))
    }

    @Test(arguments: [false, true])
    func cancellationGivesNoSnapshot(ignored: Bool) async throws {
        let slow = SlowStub(ignoresCancellation: ignored)
        let task = Task { try await runner([slow, FullStub()]).run(workbook) }
        for await _ in slow.started { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // within one chunk of the read
        #expect(slow.readsAfterCancellation <= 1)
    }
}
