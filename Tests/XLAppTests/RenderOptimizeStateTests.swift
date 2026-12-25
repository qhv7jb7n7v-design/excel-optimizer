import AppKit
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 2.7 §8, T8: every phase of the optimization in both languages and both themes. The phases are reached
// the way the user reaches them (the real model over the real fixtures; stubs only hold the service still), and
// each is drawn through `OptimizeSection`. `ImageRenderer` draws no scroll view, so the section is drawn alone.

@MainActor private func pixels(_ view: some View, _ scheme: ColorScheme) -> Data? {
    guard let image = rendered(view.frame(width: WindowMetrics.minimumWidth), scheme), image.width > 0, image.height > 0
    else { return nil }
    return image.dataProvider?.data as Data?
}

@MainActor private func expectThemed(_ view: some View, sourceLocation: SourceLocation = #_sourceLocation) {
    let light = pixels(view, .light)
    let dark = pixels(view, .dark)
    #expect(light != nil && dark != nil, "no picture", sourceLocation: sourceLocation)
    #expect(light != dark, "the theme changes nothing", sourceLocation: sourceLocation)
}

/// The real service whose `proposals()` waits at a door: the model stays in `.loading`.
private struct HeldAtProposals: OptimizationService {
    let inner: any OptimizationService
    let gate: Latch

    func proposals() async -> PlanProposal {
        await gate.wait()
        return await inner.proposals()
    }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        await inner.figures(for: selection)
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
}

/// The view in a window that is never shown, with the real controls of AppKit.
@MainActor private func hosted(_ view: some View, size: CGSize, dark: Bool = false) -> NSWindow {
    let host = NSHostingView(rootView: view.background(Color(.windowBackgroundColor)))
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setContentSize(size)
    host.layoutSubtreeIfNeeded()
    return window
}

/// With XLOPT_PLAN_SNAPSHOTS=<folder> the picture is written there, to be looked at.
@MainActor private func picture(of window: NSWindow, _ name: String) throws {
    let view = try #require(window.contentView)
    view.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: picture)
    guard let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] else { return }
    try #require(picture.representation(using: .png, properties: [:]))
        .write(to: URL(filePath: folder).appending(path: "\(name).png"))
}

@MainActor private func scroller(in view: NSView) -> NSScrollView? {
    (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scroller(in: $0) }.first
}

private let failures: [OptimizeFailure] = [
    .targetExtension, .targetIsSource, .execution(.sourceChanged),
    .execution(.diskFull(needed: 4_000_000, available: 10)),
    .execution(.io(errno: 28)), .execution(.confirmationMissing([.signedPackage])),
    .execution(.blocked([.localHeaderMismatch])), .execution(.targetExists),
]

@MainActor private func context(_ model: OptimizationModel, _ name: String) -> OptimizeContext {
    OptimizeContext(model: model, source: PlanSource(name: name, size: 40_000), showInFinder: { _ in })
}

@MainActor @Suite(.serialized) struct RenderOptimizeStateTests {
    @Test(arguments: ReportLanguage.allCases)
    func loading(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let gate = Latch()
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx")) {
            HeldAtProposals(inner: $0, gate: gate)
        }
        let model = try #require(found)

        guard case .loading = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        expectThemed(
            OptimizeSection(context: context(model, "pos_calcchain.xlsx"), text: ReportText(language: language)))
        await gate.open()
        await model.settle()
        _ = session
    }

    /// An add-in, an analysis-only book and a book with nothing to offer: three banners, no plan.
    @Test(
        arguments: ["F-01/pos_xlam_addin.xlam", "F-01/pos_xlsx_backslash_names.xlsx", "F-01/pos_xlsx_stored.xlsx"],
        ReportLanguage.allCases)
    func unavailable(path: String, language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(path))
        let model = try #require(found)
        await model.settle()
        guard case .unavailable = model.phase else {
            Issue.record("phase \(model.phase) for \(path)")
            return
        }

        expectThemed(
            OptimizeSection(
                context: context(model, URL(filePath: path).lastPathComponent), text: ReportText(language: language)))
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func planAndConfirming(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-001/pos_signed.xlsx"))
        let model = try #require(found)
        await model.settle()
        let text = ReportText(language: language)
        let shown = context(model, "pos_signed.xlsx")

        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        expectThemed(OptimizeSection(context: shown, text: text))

        model.requestSave()  // the book is signed: the sheet comes first
        guard case .confirming(let required) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        // the plan stays in view, dimmed, while the sheet is on; the sheet itself is drawn by its own view
        expectThemed(OptimizeSection(context: shown, text: text))
        let presentation = ConfirmationPresenter(language: language).presentation(of: required, sheets: 0)
        expectThemed(
            OptimizeConfirmSheet(presentation: presentation, text: text, proceed: { _ in }, cancel: {}))

        model.backToPlan()
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        await model.settle()
        _ = session
    }

    /// In the smallest window: a card with the consent takes more room than without it, and the figures behind the
    /// total and the one list open under their titles.
    @Test(arguments: ReportLanguage.allCases)
    func thePlanInTheSmallestWindow(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("META-001/pos_printer_settings.xlsx"))
        let model = try #require(found)
        await model.settle()
        let text = ReportText(language: language)
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "pos_printer_settings.xlsx", size: 40_000), language: language))
        let view = OptimizePlanView(screen: screen, text: text).padding(24)
        expectThemed(view)
        #expect(rendered(view.frame(width: WindowMetrics.minimumWidth))?.width == Int(WindowMetrics.minimumWidth))

        let card = try #require(screen.cards.first { $0.risk == .medium })
        func height(_ label: String) throws -> Int {
            let shown = PlanCard(
                id: card.id, title: card.title, summary: card.summary, risk: card.risk, riskLabel: label,
                isSelected: card.isSelected, isEnabled: card.isEnabled, figure: card.figure, detail: card.detail,
                counts: card.counts, warning: card.warning, code: card.code, spoken: card.spoken,
                spokenState: card.spokenState)
            let drawn = OptimizeCard(card: shown, text: text, isEnabled: true, toggle: {})
            return try #require(rendered(drawn.frame(width: WindowMetrics.minimumWidth))).height
        }
        #expect(try height(card.riskLabel) > height(""))

        // the line about the confirmation is on the screen when a MEDIUM operation is selected, over the button
        model.toggle(card.id)
        await model.settle()
        let chosen = try #require(
            model.planScreen(source: PlanSource(name: "pos_printer_settings.xlsx", size: 40_000), language: language))
        #expect(chosen.riskText == text(.optimizeSelectionConsent))
        let silent = PlanScreen(
            availability: chosen.availability, sourceLine: chosen.sourceLine, banners: chosen.banners,
            signedNote: chosen.signedNote, cards: chosen.cards, notOffered: chosen.notOffered,
            notDone: chosen.notDone, total: chosen.total, risk: chosen.risk, riskText: nil, isLocked: chosen.isLocked,
            canSave: chosen.canSave, saveHint: chosen.saveHint)
        let lines = try [chosen, silent].map {
            let plan = OptimizePlanView(screen: $0, text: text).frame(width: WindowMetrics.minimumWidth)
            return try #require(rendered(plan)).height
        }
        #expect(lines[0] > lines[1], "\(lines)")

        let total = try #require(screen.total)
        let heights = try [false, true].map {
            try #require(rendered(OptimizeTotal(total: total, text: text, isExpanded: $0).frame(width: 600))).height
        }
        #expect(heights[1] > heights[0], "\(heights)")
        _ = session
    }

    /// The card of the names, and the total with "How it is counted" open.
    @Test(arguments: ReportLanguage.allCases)
    func theNamesAndTheOpenTotal(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("NAME-001/pos_groups_all.xlsx"))
        let model = try #require(found)
        await model.settle()
        model.toggle(NameCardID.card)
        await model.settle()
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "a.xlsx", size: 40_000), language: language))
        let text = ReportText(language: language)
        let names = try #require(screen.cards.first { $0.id == NameCardID.card })
        let total = try #require(screen.total)
        #expect(names.riskLabel == text(.optimizeCardNeedsConsent) && names.isSelected)
        #expect(total.selectedText != nil || total.sharedNote != nil)
        let view = VStack(spacing: 16) {
            OptimizeCard(card: names, text: text, isEnabled: true, toggle: {})
            OptimizeTotal(total: total, text: text, isExpanded: true)
        }
        .padding(24).frame(width: 530)
        let height = try #require(rendered(view)).height
        for dark in [false, true] {
            try picture(
                of: hosted(view, size: CGSize(width: 530, height: height), dark: dark),
                "names-total-\(language.rawValue)-\(dark ? "dark" : "light")")
        }
        _ = session
    }

    /// The page of the result as the window shows it, beside the sidebar and without it, 480 pt high: it scrolls
    /// from the headline to the last button.
    @Test(arguments: ReportLanguage.allCases)
    func theResultScrollsInTheSmallestWindow(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy("RANGE-002/pos_row_style.xlsx"))
        let model = try #require(found)
        await model.settle()
        model.toggle(opportunityID("RANGE-002"))
        await model.settle()
        model.requestSave()
        if case .confirming(let asked) = model.phase { model.confirm(Set(asked)) }
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(model.phase.stage == .result)
        var shown = context(model, "pos_row_style.xlsx")
        shown.excel = ExcelOpener(application: { URL(filePath: "/Excel.app") }, launch: { _, _ in nil })
        let text = ReportText(language: language)
        let page = OptimizeSection(context: shown, text: text).reportPage()
            .environment(
                \.optimizationExport,
                OptimizationExport(localizer: text.localizer, action: ReportExportAction { _ in }))
        for width in [WindowMetrics.minimumWidth - 190, WindowMetrics.minimumWidth] {
            for dark in [false, true] {
                let window = hosted(
                    ScrollView { page }, size: CGSize(width: width, height: WindowMetrics.minimumHeight), dark: dark)
                let scroll = try #require(window.contentView.flatMap(scroller))
                let document = try #require(scroll.documentView)
                let name = "result-page-\(language.rawValue)-\(Int(width))-\(dark ? "dark" : "light")"
                try picture(of: window, name + "-top")
                // all of it is in the scroll, no wider than the window; bars that are always shown (a Mac with
                // a mouse, the runner) take some of the width
                let visible = scroll.contentSize.width
                // measured by the same AppKit hosting: a picture of the page is a point or two off on macOS 26
                let whole = NSHostingView(rootView: page.frame(width: visible)).fittingSize.height
                let size = document.frame.size
                #expect(size.width == visible && abs(size.height - whole) <= 2, "\(size), the page is \(whole) high")
                #expect(document.frame.height > WindowMetrics.minimumHeight)
                document.scroll(NSPoint(x: 0, y: document.frame.height))
                scroll.reflectScrolledClipView(scroll.contentView)
                try picture(of: window, name + "-bottom")
            }
        }
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func writingResultNothingToOptimizeAndFailure(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let gate = Latch()
        let entered = Latch()
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx")) {
            Waiting(inner: $0, entered: entered, gate: gate)
        }
        let model = try #require(found)
        await model.settle()
        let text = ReportText(language: language)
        let shown = context(model, "pos_calcchain.xlsx")

        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await entered.wait()
        guard case .writing = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        expectThemed(OptimizeSection(context: shown, text: text))

        await gate.open()
        await model.writeTask?.value
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        expectThemed(OptimizeSection(context: shown, text: text))

        // "nothing to gain" has no phase to wait for here: the model gets it from `Executor`, the view from the
        // presenter, with the report of a real write
        let nothing = ResultPresenter(language: language).screen(report, outcome: .nothingToOptimize, plan: nil)
        expectThemed(
            OptimizeResultView(
                screen: nothing, showInFinder: nil, toPlan: {}, toPlanLabel: text(.optimizeResultToPlan),
                finderLabel: text(.optimizeResultFinder)))

        model.backToPlan()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsm"))  // a foreign extension
        guard case .failed = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        expectThemed(OptimizeSection(context: shown, text: text))
        _ = session
    }

    /// Every error the write can end with is drawn, in words of the language.
    @Test(arguments: failures, ReportLanguage.allCases)
    func everyFailureDraws(failure: OptimizeFailure, language: ReportLanguage) {
        let presentation = ExecutionFailurePresenter(language: language).presentation(failure)
        expectThemed(OptimizeFailureView(presentation: presentation, perform: { _ in }))
    }
}
