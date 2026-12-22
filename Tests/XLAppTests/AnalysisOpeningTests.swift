import Foundation
import Synchronization
import Testing
import XLCore

@testable import XLApp

/// The look at a file asks a disk that may be slow (review small-0.3.1, В-2): the wait is seen, can be cancelled,
/// and an answer that comes late takes nothing from the screen.
@MainActor
@Suite struct AnalysisOpeningTests {
    /// A disk that answers when the test lets it.
    private final class SlowDisk: Sendable {
        private let gates = Mutex<[String: DispatchSemaphore]>([:])

        func hold(_ name: String) {
            gates.withLock { $0[name] = DispatchSemaphore(value: 0) }
        }

        func answer(_ name: String) {
            gates.withLock { $0[name] }?.signal()
        }

        var look: @Sendable (URL) -> AnalysisSession.FileFacts {
            { file in
                self.gates.withLock { $0[file.lastPathComponent] }?.wait()
                return AnalysisSession.FileFacts.stub(file)
            }
        }
    }

    private func session(_ disk: SlowDisk, _ recorder: Recorder, service: StubService? = nil) -> AnalysisSession {
        AnalysisSession(
            service: service ?? StubService { file, _ in stubResult(file.lastPathComponent) }, language: .en,
            access: recorder.access, openingDelay: .milliseconds(20), look: disk.look)
    }

    @Test func aSlowDiskIsSeenAndCancelledAndTheLateAnswerTakesNothing() async throws {
        let disk = SlowDisk()
        disk.hold("slow.xlsx")
        let recorder = Recorder()
        let session = session(disk, recorder)

        session.open([URL(filePath: "/nowhere/slow.xlsx")])
        #expect(try await until { session.opening == "slow.xlsx" })
        session.cancel()
        #expect(session.opening == nil)
        disk.answer("slow.xlsx")
        await session.task?.value

        guard case .empty = session.state else {
            Issue.record("state \(session.state)")
            return
        }
        #expect(recorder.all == ["start slow.xlsx", "stop slow.xlsx"])
    }

    @Test func aReportStaysWhileTheNextFileWaitsAndAfterItsCancel() async throws {
        let disk = SlowDisk()
        let recorder = Recorder()
        let session = session(disk, recorder)
        session.open([URL(filePath: "/nowhere/a.xlsx")])
        await session.task?.value
        #expect(session.result?.file.name.value == "a.xlsx")

        disk.hold("b.xlsx")
        session.open([URL(filePath: "/nowhere/b.xlsx")])
        #expect(try await until { session.opening == "b.xlsx" })
        #expect(session.result?.file.name.value == "a.xlsx")  // the report is still there
        session.cancel()
        disk.answer("b.xlsx")
        await session.task?.value

        #expect(session.opening == nil)
        #expect(session.result?.file.name.value == "a.xlsx")
    }

    @Test func aFastDiskNeverShowsTheWait() async throws {
        let disk = SlowDisk()
        let session = session(disk, Recorder())
        session.open([URL(filePath: "/nowhere/a.xlsx")])
        await session.task?.value
        try await Task.sleep(for: .milliseconds(60))
        #expect(session.opening == nil)
        #expect(session.result != nil)
    }

    @Test func aLaterFileTakesTheWaitOverFromTheEarlierOne() async throws {
        let disk = SlowDisk()
        disk.hold("one.xlsx")
        let recorder = Recorder()
        let session = session(disk, recorder)

        session.open([URL(filePath: "/nowhere/one.xlsx")])
        #expect(try await until { session.opening == "one.xlsx" })
        session.open([URL(filePath: "/nowhere/two.xlsx")])
        await session.task?.value
        #expect(session.result?.file.name.value == "two.xlsx")
        disk.answer("one.xlsx")
        try await Task.sleep(for: .milliseconds(60))

        #expect(session.result?.file.name.value == "two.xlsx")  // the late answer about the first one is dropped
        #expect(session.opening == nil)
        #expect(recorder.all.filter { $0 == "stop one.xlsx" }.count == 1)
    }

    @Test func aFileThatArrivesWhileTheUserChoosesTheCopyIsDropped() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let disk = SlowDisk()
        let recorder = Recorder()
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: recorder.access, openingDelay: .milliseconds(20),
            look: disk.look)
        session.open([try folder.copy("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        let model = try #require(session.optimization)
        await model.settle()

        disk.hold("other.xlsx")
        session.open([URL(filePath: "/nowhere/other.xlsx")])
        model.requestSave()  // the user went on: the sheet or the panel of the copy
        #expect(model.isChoosing)
        disk.answer("other.xlsx")
        await session.task?.value

        #expect(session.optimization === model)  // not taken away
        #expect(model.isChoosing)
    }
}

extension AnalysisSession.FileFacts {
    /// What a disk that answers at once says about a path that need not exist.
    static func stub(_ file: URL) -> AnalysisSession.FileFacts {
        AnalysisSession.FileFacts(isDirectory: false, size: 1, mark: SourceMark(file))
    }
}
