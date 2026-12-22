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
    func counts() async -> [OpportunityID: [OptimizationCount]] { await inner.counts() }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport {
        try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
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
