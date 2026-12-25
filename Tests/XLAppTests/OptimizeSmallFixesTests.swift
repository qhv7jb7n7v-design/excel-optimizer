import AppKit
import Foundation
import SwiftUI
import Testing
import XLReport

@testable import XLApp

// Small findings of the review of 0.2 (M-16, M-18, M-19, M-20).

@MainActor
@Suite struct OptimizeSmallFixesTests {
    /// M-18: a link `book.xlsx` to a file `book` without an extension: the copy is named `.xlsx` by `CopyTarget`
    /// and the model accepts exactly that, so "choose again" does not lead into the same refusal.
    @Test func theCopyExtensionIsOneRuleForTheTargetAndTheModel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let plain = folder.url.appending(path: "book")
        try FileManager.default.copyItem(at: AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"), to: plain)
        let link = folder.url.appending(path: "book.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: plain)
        let (session, found) = await openedSession(link)
        let model = try #require(found)
        await model.settle()
        let target = try #require(session.copyTarget)

        #expect(target.fileExtension == "xlsx")
        #expect(target.defaultName.hasSuffix(".xlsx"))
        let place = folder.url.appending(path: "copy.xlsx")
        try target.check(place)  // the panel's check accepts it …
        model.requestSave()
        model.save(to: place)  // … and so does the model
        if case .failed(.targetExtension) = model.phase { Issue.record("the model refused the extension") }
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: place.path))
    }

    /// M-19: no target to name the copy by → back to the plan, not a wait for a panel that never comes.
    @Test func withoutATargetTheModelGoesBackToThePlan() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let panel = StubPanel([])

        await OptimizeFlow.chooseTarget(model: model, target: nil, panel: panel, language: .en)

        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(panel.requests.isEmpty)
    }

    /// M-16: the panel belongs to the main window, not to the key window, which may be the closing sheet.
    @Test func thePanelIsAttachedToTheMainWindowNotToTheClosingSheet() {
        func window() -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let main = window()
        let sheet = window()
        let other = window()

        #expect(AppSavePanel.parentWindow(main: main, key: sheet) === main)
        #expect(AppSavePanel.parentWindow(main: nil, key: other) === other)
        #expect(AppSavePanel.parentWindow(main: nil, key: nil, windows: []) == nil)
    }

    /// Live check of 1.1: the app was not active when the panel came, and the panel got a window of its own.
    @Test func withoutAnActiveWindowThePanelBelongsToTheWorkbookInFront() {
        final class Window: NSWindow {
            var shown = true
            var ownSheet: NSWindow?
            var parentOfSheet: NSWindow?
            override var isVisible: Bool { shown }
            override var attachedSheet: NSWindow? { ownSheet }
            override var sheetParent: NSWindow? { parentOfSheet }
        }
        final class Panel: NSPanel {
            override var isVisible: Bool { true }
        }
        let frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        func window(_ style: NSWindow.StyleMask = [.titled]) -> Window {
            let window = Window(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let panel = Panel(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let hidden = window()
        hidden.shown = false
        let front = window()
        let behind = window()
        let sheet = window()
        sheet.parentOfSheet = front
        let popover = window([.borderless])
        let list = window()
        list.identifier = AppSavePanel.namesListWindow
        let all = [panel, hidden, popover, list, sheet, front, behind]

        #expect(AppSavePanel.parentWindow(main: nil, key: nil, windows: all) === front)
        #expect(AppSavePanel.parentWindow(main: nil, key: panel, windows: all) === front)
        #expect(AppSavePanel.parentWindow(main: behind, key: nil, windows: all) === behind)
        #expect(AppSavePanel.parentWindow(main: nil, key: nil, windows: [panel, hidden, popover]) == nil)
        // the sheet that is still closing is seen now too: the panel waits for it, or gets a window of its own
        front.ownSheet = sheet
        let found = AppSavePanel.parentWindow(main: nil, key: nil, windows: all)
        #expect(found === front && AppSavePanel.isSheetInTheWay(of: found))
        // and the list of names, which stays, is the parent itself
        front.ownSheet = list
        #expect(AppSavePanel.parentWindow(main: nil, key: nil, windows: all) === list)
    }

    /// The panel may stand apart from the window of the workbook, whose buttons work then.
    @Test func whileThePanelIsOpenASaveBringsNoSecondOne() async throws {
        final class HeldPanel: SavePanel {
            var asked = 0
            let answer = Latch()
            func choose(_ request: SavePanelRequest) async -> URL? {
                asked += 1
                await answer.wait()
                return nil
            }
            func refuse(title: String, message: String) async {}
        }
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        let desk = SimpleDesk(threshold: .zero, flow: SimpleFlow(reading: .zero))
        desk.refresh(model: model, mode: .simple, sourceSize: session.result?.file.size)
        let panel = HeldPanel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.modifier(OptimizeFlow(session: session, panel: panel)))
        defer { window.contentView = nil }

        desk.perform(.save, session: session)
        #expect(try await until { panel.asked == 1 })
        for _ in 1...3 {
            desk.perform(.save, session: session)  // the button and ⌘S of the simple view
            model.requestSave()  // those of the advanced one
            #expect(OptimizeFlow.saveAction(for: model) == nil)
            desk.perform(.back, session: session)
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(panel.asked == 1 && model.isChoosing && session.optimization === model)
        await panel.answer.open()
        #expect(try await until { model.isPlanActive })
    }

    /// Review 0.4, В-1: a panel on a window that already has the list as its sheet is never shown.
    @Test func thePanelBelongsToTheListSheetWhileItIsUp() {
        final class Window: NSWindow {
            var listSheet: NSWindow?
            override var attachedSheet: NSWindow? { listSheet }
        }
        func window() -> Window {
            let window = Window(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let main = window()
        let list = window()
        list.identifier = AppSavePanel.namesListWindow
        main.listSheet = list

        #expect(AppSavePanel.parentWindow(main: main, key: list) === list)
        #expect(AppSavePanel.parentWindow(main: main, key: main) === list)
        #expect(AppSavePanel.parentWindow(main: nil, key: list) === list)
        // the list was closed and ⌘S pressed at once: it is a closing sheet now, and the panel waits for it
        #expect(!AppSavePanel.isSheetInTheWay(of: list))
        let mark = NamesSheetWindow()
        mark.window = list
        mark.closes()
        #expect(AppSavePanel.parentWindow(main: main, key: main) === main)
        #expect(AppSavePanel.isSheetInTheWay(of: main))
        // any other sheet is the closing confirmation: the panel stays on the window under it
        main.listSheet = window()
        #expect(AppSavePanel.parentWindow(main: main, key: main.listSheet) === main)
    }

    /// Check of 0.4.0 in the live app: a panel begun while the confirmations were still closing was never shown.
    @Test func thePanelWaitsForTheClosingSheet() async {
        var looks = 0
        let gone = await AppSavePanel.sheetGone(patience: .seconds(3600)) {
            looks += 1
            return looks < 4
        }
        #expect(gone)
        #expect(looks >= 4)

        let start = ContinuousClock.now
        #expect(await AppSavePanel.sheetGone(patience: .milliseconds(60)) { true } == false)
        #expect(ContinuousClock.now - start >= .milliseconds(60))
    }

    @Test func onlyASheetThatClosesIsInTheWay() {
        final class Window: NSWindow {
            var closing: NSWindow?
            override var attachedSheet: NSWindow? { closing }
        }
        func window() -> Window {
            let window = Window(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let main = window()
        #expect(!AppSavePanel.isSheetInTheWay(of: nil))
        #expect(!AppSavePanel.isSheetInTheWay(of: main))
        main.closing = window()
        #expect(AppSavePanel.isSheetInTheWay(of: main))
        // the list of names is the parent of the panel itself
        let list = window()
        list.identifier = AppSavePanel.namesListWindow
        #expect(!AppSavePanel.isSheetInTheWay(of: list))
    }

    /// M-20: the way out of "not enough space" is another place, not the plan.
    @Test func aFullDiskOffersAnotherPlace() {
        for language in ReportLanguage.allCases {
            let shown = ExecutionFailurePresenter(language: language).presentation(
                error: .diskFull(needed: 10, available: 1))
            #expect(shown.action == .chooseTargetAgain)
        }
    }
}

/// M-8 (review 0.3): ⌘Q during a write.
@MainActor
@Suite struct QuitDuringWriteTests {
    private func blockedWrite(_ folder: Workfolder, name: String) async throws -> (
        model: OptimizationModel, target: URL, source: URL, reached: DispatchSemaphore, go: DispatchSemaphore
    ) {
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let reached = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let (_, found) = await openedSession(file) { BlockingAtValidation(inner: $0, reached: reached, go: go) }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        let target = folder.url.appending(path: name)
        model.save(to: target)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                reached.wait()
                done.resume()
            }
        }
        return (model, target, file, reached, go)
    }

    @Test func withoutAWriteTheProgramQuitsAtOnceAndAsksNothing() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        var asked = false

        let may = await QuitGuard.shared.prepareToQuit(among: [model]) {
            asked = true
            return true
        }

        #expect(may && !asked)
    }

    @Test func quittingCancelsTheWriteAndWaitsUntilTheTemporaryFileIsGone() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let name = "quit-\(UUID().uuidString).xlsx"
        let (model, target, source, _, go) = try await blockedWrite(folder, name: name)
        let before = try sha(source)
        #expect(model.isWriting)
        let leftovers = { () -> [String] in
            (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path))?.sorted() ?? []
        }

        // the user says "cancel and quit"; the writer is inside the check of the result
        async let may = QuitGuard.shared.prepareToQuit(among: [model]) { true }
        #expect(try await until { model.writeTask?.isCancelled == true })  // the cancel is in, then the writer goes on
        go.signal()

        #expect(await may)
        // the answer came after the cleanup: nothing of the write is left, the source is as it was
        #expect(!model.isWriting)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(leftovers() == ["pos_calcchain.xlsx"])
        #expect(try sha(source) == before)
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
    }

    @Test func keepingTheWriteLeavesItRunningAndTheCopyIsMade() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let name = "keep-\(UUID().uuidString).xlsx"
        let (model, target, _, _, go) = try await blockedWrite(folder, name: name)

        let may = await QuitGuard.shared.prepareToQuit(among: [model]) { false }
        #expect(!may)
        #expect(model.isWriting)
        go.signal()
        await model.writeTask?.value

        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    /// В-1: the window of the write is closed, the write still cleans up: the program waits for it, silently.
    @Test func aWriteOfAClosedWindowIsAwaitedWithoutAQuestion() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let name = "closed-\(UUID().uuidString).xlsx"
        let (model, target, source, _, go) = try await blockedWrite(folder, name: name)
        let before = try sha(source)
        model.shutDown()  // what the closed window does
        #expect(!model.isWriting)

        let asked = Flag()
        let done = Flag()
        let quit = Task { @MainActor in
            let may = await QuitGuard.shared.prepareToQuit(among: [model]) {
                asked.raise()
                return true
            }
            done.raise()
            return may
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!done.raised)  // the writer is still inside its check, the temporary file is on the disk
        go.signal()

        #expect(await quit.value)
        #expect(!asked.raised)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? []
        #expect(left.sorted() == ["pos_calcchain.xlsx"])
        #expect(try sha(source) == before)
    }

    /// М-1: a job that is not a write of a model (the export of a report) is awaited too.
    @Test func aGuardedJobIsAwaitedByTheQuit() async throws {
        let guardian = QuitGuard()  // its own list: the jobs of the other tests are not waited for
        let finished = Flag()
        let gate = Latch()
        _ = guardian.guarded {
            await gate.wait()
            finished.raise()
        }
        let asked = Flag()
        let waiting = Task { @MainActor in
            await guardian.prepareToQuit {
                asked.raise()
                return true
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!finished.raised)
        await gate.open()
        #expect(await waiting.value)
        #expect(!asked.raised)
        #expect(finished.raised)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var raised: Bool { lock.withLock { value } }
    func raise() { lock.withLock { value = true } }
}

/// М-2: a disk that is slow to answer about the chosen place is shown, and "Cancel" leaves the wait.
@MainActor
@Suite struct CheckingPlaceTests {
    @Test func aSlowDiskIsSeenAndTheCancelLeavesTheWait() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        let panel = StubPanel([folder.url.appending(path: "copy.xlsx")])
        var flow = OptimizeSaveFlow(
            model: model, target: try #require(session.copyTarget), panel: panel, language: .en)
        flow.patience = .milliseconds(20)
        // a hung volume: nothing comes until the test is over, however slow the machine
        let answer = DispatchSemaphore(value: 0)
        defer { answer.signal() }
        flow.facts = { _, _ in
            await OffMain.run { answer.wait() }
            return nil
        }

        let running = Task { @MainActor in await flow.run() }
        #expect(try await until { model.isCheckingPlace })
        model.backToPlan()  // what "Cancel" of the window does
        running.cancel()
        await running.value

        #expect(!model.isCheckingPlace)
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "copy.xlsx").path))
    }
}
