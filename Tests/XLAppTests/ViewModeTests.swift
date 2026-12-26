import AppKit
import SwiftUI
import Synchronization
import Testing
import XLCore
import XLReport

@testable import XLApp

// Card 1.1-07: the whole window in a window that is never shown, with the real analysis and the real model. No test
// here may come to the panel: it would open on the screen.

/// What the menu gets from the window.
@MainActor private final class MenuEar {
    var save: OptimizeSaveAction?
    var questions: SimpleQuestionsAction?
}

private struct MenuReader: View {
    @FocusedValue(\.optimizeSave) private var save
    @FocusedValue(\.simpleQuestions) private var questions
    let ear: MenuEar

    var body: some View {
        ear.save = save
        ear.questions = questions
        return Color.clear.frame(height: 1)
    }
}

/// A disk that answers at once until it is held.
private final class HeldDisk: Sendable {
    private let gate = Mutex<DispatchSemaphore?>(nil)

    func hold() { gate.withLock { $0 = DispatchSemaphore(value: 0) } }
    func answer() {
        gate.withLock {
            $0?.signal()
            $0 = nil
        }
    }
    func look(_ file: URL) -> AnalysisSession.FileFacts {
        gate.withLock { $0 }?.wait()
        return AnalysisSession.FileFacts(file)
    }
}

@MainActor private final class TestWindow {
    let folder: Workfolder
    let session: AnalysisSession
    let model: OptimizationModel
    /// The books of the tests are of a few kilobytes: nothing in them is worth a question.
    let desk: SimpleDesk
    let ear = MenuEar()
    let disk = HeldDisk()
    let defaults: UserDefaults
    private let suite = "xlopt-tests-" + UUID().uuidString
    private let window: NSWindow

    /// `saved`: a copy is made before there is a window, so no panel comes.
    init(
        _ fixture: String, mode: ViewMode? = nil, saved: Bool = false, reading: Duration = .zero,
        threshold: SimpleQuestions.Threshold = .zero
    ) async throws {
        desk = SimpleDesk(threshold: threshold, flow: SimpleFlow(reading: reading))
        folder = try Workfolder()
        let disk = disk
        session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            openingDelay: .milliseconds(20), look: { disk.look($0) })
        session.open([try folder.copy(fixture)])
        await session.task?.value
        model = try #require(session.optimization)
        await model.settle()
        if saved {
            model.requestSave()
            model.save(to: folder.url.appending(path: "copy.xlsx"))
            await model.writeTask?.value
        }
        defaults = try #require(UserDefaults(suiteName: suite))
        if let mode { defaults.set(mode.rawValue, forKey: ViewMode.key) }
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: VStack(spacing: 0) {
                IntakeScreen(session: session, desk: desk, defaults: defaults)
                MenuReader(ear: ear)
            })
        await settle()
    }

    /// As `NSWindow` does it before the menu gets the key.
    func press(_ characters: String, code: UInt16) throws -> Bool {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: code))
        return window.contentView?.performKeyEquivalent(with: event) == true
    }

    func settle() async {
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func show(_ mode: ViewMode) async {
        defaults.set(mode.rawValue, forKey: ViewMode.key)
        await settle()
    }

    /// What the content asks of the window.
    var smallest: CGSize { window.contentMinSize }

    /// The sidebar is only in the advanced view.
    var hasSidebar: Bool {
        func split(_ view: NSView) -> Bool { view is NSSplitView || view.subviews.contains(where: split) }
        return window.contentView.map(split) == true
    }

    /// The row of the sidebar of the advanced view.
    var section: ReportScreen.Section? {
        func table(_ view: NSView) -> NSTableView? {
            view as? NSTableView ?? view.subviews.lazy.compactMap(table).first
        }
        guard let row = window.contentView.flatMap(table)?.selectedRow, let result = session.result else { return nil }
        let sections = ReportPresenter(language: .en).screen(result).sections(withOptimization: true)
        return sections.indices.contains(row) ? sections[row] : nil
    }

    var step: SimpleStep { desk.step(of: model) }
    var question: SimpleQuestion? { desk.plan(for: model)?.questions.first { $0.id == "printer" } }

    func close() {
        window.contentView = nil
        defaults.removePersistentDomain(forName: suite)
        folder.remove()
    }
}

private let printerBook = "META-001/pos_printer_settings.xlsx"
private let signedBook = "META-001/pos_printer_settings_signed.xlsx"

@MainActor @Suite(.serialized) struct ViewModeTests {
    @Test func theFirstLaunchIsSimpleAndTheChoiceIsRemembered() async throws {
        let first = try await TestWindow(printerBook)
        #expect(!first.hasSidebar)
        #expect(abs(first.smallest.width - WindowMetrics.minimumWidth) < 1)
        #expect(first.smallest.height <= WindowMetrics.minimumHeight + 9, "with the reader under it")
        await first.show(.advanced)
        #expect(first.hasSidebar)
        first.close()
        let next = try await TestWindow(printerBook, mode: .advanced)
        #expect(next.hasSidebar)
        next.defaults.set("something else", forKey: ViewMode.key)
        await next.settle()
        #expect(!next.hasSidebar, "an unknown value is as none")
        next.close()
    }

    @Test func theAdvancedViewOpensAtTheCopy() async throws {
        let plan = try await TestWindow(printerBook)
        await plan.show(.advanced)
        #expect(plan.section == .overview)
        plan.close()
        let saved = try await TestWindow(printerBook, saved: true)
        defer { saved.close() }
        #expect(saved.step == .copy && saved.model.phase.stage == .result)
        await saved.show(.advanced)
        #expect(saved.section == .optimize)
    }

    @Test(arguments: [OptimizeStage.writing, .result, .nothingToOptimize, .failed])
    func theseStagesAreAboutTheCopy(stage: OptimizeStage) {
        #expect(ReportView.isAboutCopy(stage))
        #expect(!ReportView.isAboutCopy(.plan) && !ReportView.isAboutCopy(.unavailable))
    }

    @Test func theSwitchKeepsTheChoiceTheStepAndTheSignature() async throws {
        let window = try await TestWindow(signedBook)
        defer { window.close() }
        let desk = window.desk
        desk.perform(.next, session: window.session)
        #expect(window.step == .permissions)
        desk.toggle("signature", true, model: window.model)
        desk.toggle("printer", true, model: window.model)
        await window.settle()
        let selection = window.model.selection
        await window.show(.advanced)
        await window.show(.simple)
        #expect(window.model.selection == selection)
        #expect(window.step == .permissions)
        let plan = try #require(desk.plan(for: window.model))
        #expect(desk.flow.ticked(plan: plan, model: window.model) == ["signature", "printer"])
    }

    /// Of two saves for ⌘S the one of the simple view wins: the other would open the sheet.
    @Test func commandSGoesTheWayOfTheMainButton() async throws {
        let window = try await TestWindow(signedBook)
        defer { window.close() }
        try #require(window.model.canSave)
        #expect(window.ear.questions == nil)
        try #require(window.ear.save).run()
        #expect(window.model.isPlanActive && window.step == .permissions)
        await window.settle()

        // on the step 3 without the signature: the hint, every time
        for press in 1...2 {
            try #require(window.ear.save).run()
            await window.settle()
            #expect(window.model.isPlanActive)
            #expect(window.desk.flow.signatureHints(model: window.model) == press)
        }
        await window.show(.advanced)
        #expect(window.ear.questions == nil)
        try #require(window.ear.save).run()
        guard case .confirming = window.model.phase else {
            Issue.record("the save of the advanced view asks in the sheet: \(window.model.phase)")
            return
        }
        window.model.backToPlan()
    }

    /// Twice ⌘S on the step 2: the second one comes before anybody could read the questions.
    @Test func aDoublePressStopsAtTheQuestions() async throws {
        // far longer than the test: a slow machine must not use the time up
        let window = try await TestWindow(printerBook, reading: .seconds(600))
        defer { window.close() }
        let printer = try #require(window.question)
        window.model.select(printer.opportunities, true)
        await window.settle()
        try #require(window.ear.save).run()
        try #require(window.ear.save).run()
        #expect(window.model.isPlanActive && window.step == .permissions)
        await window.settle()
        try #require(window.ear.save).run()
        #expect(window.model.isPlanActive, "on the screen, but only just")
        // the step has told the flow that it is there: `aSaveCountsOnlyWhen…` goes on from here without a panel
    }

    // MARK: Under the wait for a disk

    @Test(arguments: [ViewMode.simple, .advanced])
    func escCancelsOnlyTheOpening(mode: ViewMode) async throws {
        let window = try await TestWindow(printerBook, mode: mode)
        defer { window.close() }
        window.disk.hold()
        defer { window.disk.answer() }
        window.session.open([try window.folder.copy(signedBook)])
        #expect(try await until { window.session.opening != nil })
        await window.settle()
        let selection = window.model.selection

        // Enter is the main button of the step, ⌘S and ⌥⌘1 come from the menu
        _ = try window.press("\r", code: 36)
        try #require(window.ear.save).run()
        #expect(window.ear.questions?.items.isEmpty != false)
        await window.settle()
        #expect(window.model.isPlanActive && window.step == .found && window.session.opening != nil)

        #expect(try window.press("\u{1b}", code: 53))
        await window.settle()
        #expect(window.session.opening == nil)
        #expect(window.session.optimization === window.model && window.session.result != nil)
        #expect(window.model.selection == selection)

        // and then the keys are those of the step again
        if mode == .simple {
            #expect(try window.press("\r", code: 36))
            await window.settle()
            #expect(window.step == .permissions)
        }
    }

    /// The same for the place of the copy: "Back" under it does nothing, so Esc had no effect at all.
    @Test func escCancelsTheCheckOfThePlace() async throws {
        let window = try await TestWindow(printerBook)
        defer { window.close() }
        window.model.isCheckingPlace = true
        await window.settle()
        _ = try window.press("\r", code: 36)
        await window.settle()
        #expect(window.step == .found)
        #expect(try window.press("\u{1b}", code: 53))
        #expect(window.session.result != nil && window.session.optimization === window.model)
        window.model.isCheckingPlace = false
    }

    @Test func theMenuTicksTheQuestionsOfTheStep() async throws {
        let window = try await TestWindow(signedBook)
        defer { window.close() }
        window.desk.perform(.next, session: window.session)
        await window.settle()
        let menu = try #require(window.ear.questions)
        #expect(menu.items.map(\.id) == ["signature", "printer"])
        #expect(menu.items.allSatisfy { !$0.isOn })
        menu.toggle("printer", true)
        await window.settle()
        #expect(window.ear.questions?.items.map(\.isOn) == [false, true])
        #expect(window.model.selection.isSuperset(of: try #require(window.question).opportunities))
        window.desk.perform(.back, session: window.session)
        await window.settle()
        #expect(window.ear.questions == nil)
    }

    @Test func everyQuestionHasAKeyWhileThereAreDigits() {
        let keys = (0...9).map { SimpleQuestionsAction.shortcut($0) }
        #expect(keys[0] == KeyboardShortcut("1", modifiers: [.command, .option]))
        #expect(keys[8] != nil && keys[9] == nil)
    }

    // MARK: The plan

    /// What was chosen in the advanced view stays on the step 3 when its tick is taken off, and goes after "Back".
    @Test func thePlanStaysWhileItsQuestionsAreOnTheScreen() async throws {
        let window = try await TestWindow("RANGE-003/pos_exact_copy.xlsx", mode: .advanced, threshold: .standard)
        defer { window.close() }
        let model = window.model
        // fewer rules than the simple view asks about by itself
        let rules = OpportunityID(rawValue: "RANGE-003")
        #expect(window.desk.plan(for: model) == nil, "not made before it is needed")
        model.select([rules], true)
        await window.show(.simple)
        func ids() -> [String] { window.desk.plan(for: model)?.questions.map(\.id) ?? [] }
        #expect(ids().contains("adv.RANGE-003"))

        window.desk.perform(.next, session: window.session)
        window.desk.toggle("adv.RANGE-003", false, model: model)
        #expect(!model.selection.contains(rules))
        await model.settle()
        await window.settle()
        #expect(ids().contains("adv.RANGE-003"))
        window.desk.perform(.back, session: window.session)
        await window.settle()
        #expect(!ids().contains("adv.RANGE-003"))
        window.desk.perform(.back, session: window.session)
        await window.settle()
        #expect(window.session.isEmpty && window.desk.plan(for: model) == nil)
    }
}
