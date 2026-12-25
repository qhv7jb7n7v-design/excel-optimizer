import AppKit
import SwiftUI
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

@MainActor private final class TestWindow {
    let folder: Workfolder
    let session: AnalysisSession
    let model: OptimizationModel
    /// The books of the tests are of a few kilobytes: nothing in them is worth a question.
    let desk = SimpleDesk(threshold: .zero)
    let ear = MenuEar()
    let defaults: UserDefaults
    private let suite = "xlopt-tests-" + UUID().uuidString
    private let window: NSWindow

    /// `saved`: a copy is made before there is a window, so no panel comes.
    init(_ fixture: String, mode: ViewMode? = nil, saved: Bool = false) async throws {
        folder = try Workfolder()
        let (session, found) = await openedSession(try folder.copy(fixture))
        self.session = session
        model = try #require(found)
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
        let window = try await TestWindow("NAME-001/pos_groups_all.xlsx", mode: .advanced)
        defer { window.close() }
        let model = window.model
        let ordinary = OpportunityID(rawValue: "NAME-001.ordinary")
        #expect(window.desk.plan(for: model) == nil, "not made before it is needed")
        model.select([ordinary], true)
        await window.show(.simple)
        func ids() -> [String] { window.desk.plan(for: model)?.questions.map(\.id) ?? [] }
        #expect(ids().contains("adv.NAME-001.ordinary"))

        window.desk.perform(.next, session: window.session)
        window.desk.toggle("adv.NAME-001.ordinary", false, model: model)
        #expect(!model.selection.contains(ordinary))
        await model.settle()
        await window.settle()
        #expect(ids().contains("adv.NAME-001.ordinary"))
        window.desk.perform(.back, session: window.session)
        await window.settle()
        #expect(!ids().contains("adv.NAME-001.ordinary"))
        window.desk.perform(.back, session: window.session)
        await window.settle()
        #expect(window.session.isEmpty && window.desk.plan(for: model) == nil)
    }
}
