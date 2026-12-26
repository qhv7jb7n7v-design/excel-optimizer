import AppKit
import SwiftUI
import Testing
import XLCore

@testable import XLApp

// A closed window: SwiftUI keeps its state as long as the program runs, so nothing here may wait for a `deinit`. Every
// test holds the session, as SwiftUI does.

/// The screen of the program in a window that is never shown.
@MainActor func hostedWindow(_ session: AnalysisSession) async -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .closable], backing: .buffered,
        defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: IntakeScreen(session: session))
    for _ in 0..<5 {
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(20))
    }
    return window
}

@MainActor @Suite(.serialized) struct WindowCloseTests {
    private func isEmpty(_ session: AnalysisSession) -> Bool {
        if case .empty = session.state { session.optimization == nil && session.repair == nil } else { false }
    }

    private func stops(_ recorder: Recorder) -> Int { recorder.all.filter { $0.hasPrefix("stop") }.count }

    @Test func theCorrectedFileAndTheAccessGo() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let temporary = folder.url.appending(path: "corrected.xlsx")
        let stub = StubRepair(temporary: temporary, list: { _ in RepairSamples.one })
        let recorder = Recorder()
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: recorder.access, repair: { _, _, _ in stub })
        session.open([try folder.copy("A-09/pos_anchor_empty.xlsx")])
        await session.task?.value
        let repair = try #require(session.repair)
        await repair.task?.value
        repair.perform(.accept(.record, true))
        repair.repair()
        await repair.task?.value
        let window = await hostedWindow(session)
        let other = await hostedWindow(AnalysisSession(language: .en))
        other.close()
        #expect(FileManager.default.fileExists(atPath: temporary.path) && stops(recorder) == 0)

        window.close()
        #expect(isEmpty(session) && stops(recorder) == 1)
        await repair.task?.value
        #expect(!FileManager.default.fileExists(atPath: temporary.path) && stub.discards == 1)
        // shown again: an empty window that takes a workbook as any other. The test shows no window, and AppKit does not
        // close one twice, so the second end is only told
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        await session.task?.value
        #expect(session.optimization != nil)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        #expect(isEmpty(session) && stops(recorder) == 2)
    }

    @Test func aRunningAnalysisStops() async throws {
        let started = Latch()
        let service = StubService { _, _ in
            await started.open()
            try await Task.sleep(for: .seconds(600))
            throw CancellationError()
        }
        let recorder = Recorder()
        let session = AnalysisSession(service: service, language: .en, access: recorder.access)
        session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        let task = session.task
        await started.wait()
        let window = await hostedWindow(session)
        window.close()
        await task?.value
        // the analysis reads the file until it ends, and ends the access then
        #expect(try await until { stops(recorder) == 1 })
        #expect(isEmpty(session))
    }
}
