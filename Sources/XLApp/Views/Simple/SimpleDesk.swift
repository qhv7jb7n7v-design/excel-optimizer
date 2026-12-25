import AppKit
import Observation
import SwiftUI
import XLCore
import XLReport

/// What the window keeps for the simple view as long as it lives, whichever view is on the screen: the steps, the plan
/// with its questions, and why Excel did not open the copy.
@MainActor @Observable
final class SimpleDesk {
    /// What the plan and the steps depend on. The window calls `refresh` when it changes.
    struct Basis: Equatable {
        let model: ObjectIdentifier?
        let mode: ViewMode
        /// The proposal comes once; comparing it would walk all the names of the workbook.
        let isOffered: Bool
        let separate: [OpportunityID: PlanSeparate]
        let selection: Set<OpportunityID>
        let stage: OptimizeStage?
        let isAtPermissions: Bool
        let needsPermissions: Bool
    }

    let flow: SimpleFlow
    /// What is worth a question and a copy.
    let threshold: SimpleQuestions.Threshold
    private var made: SimplePlan?
    @ObservationIgnored private weak var madeFor: OptimizationModel?
    @ObservationIgnored private var lastMode: ViewMode?
    /// Of the copy on the screen.
    private(set) var excelFailure: ExcelOpener.Failure?
    @ObservationIgnored private let excel: ExcelOpener
    @ObservationIgnored private let reveal: @MainActor (URL) -> Void

    init(
        excel: ExcelOpener = .system, threshold: SimpleQuestions.Threshold = .standard,
        flow: SimpleFlow = SimpleFlow(),
        reveal: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    ) {
        self.excel = excel
        self.threshold = threshold
        self.flow = flow
        self.reveal = reveal
    }

    var isExcelInstalled: Bool { excel.isAvailable }

    /// nil while there is none for this very model.
    func plan(for model: OptimizationModel?) -> SimplePlan? {
        guard let made, let model, madeFor === model else { return nil }
        return made
    }

    func step(of model: OptimizationModel?) -> SimpleStep {
        flow.step(plan: plan(for: model), model: model)
    }

    /// The operations the check of a copy points at: the only place they come into the simple view.
    func suspects(of model: OptimizationModel) -> Set<OpportunityID> {
        guard case .failed(.execution(.semanticsChanged(let report))) = model.phase else { return [] }
        return Set(report.suspects)
    }

    // MARK: The plan

    func basis(of model: OptimizationModel?, mode: ViewMode) -> Basis {
        Basis(
            model: model.map(ObjectIdentifier.init), mode: mode, isOffered: model?.proposal != nil,
            separate: model?.separate ?? [:], selection: model?.selection ?? [], stage: model?.phase.stage,
            isAtPermissions: step(of: model) == .permissions,
            needsPermissions: plan(for: model)?.needsPermissions == true)
    }

    /// Makes the plan again when it is out of date and tells the steps where the model is. A plan is not touched while
    /// its questions are on the screen: they would move under the pointer. On the step 2 it follows the model, so the
    /// selection in it is the one the step 3 opens with.
    func refresh(model: OptimizationModel?, mode: ViewMode, sourceSize: Int64?) {
        let isEntering = mode == .simple && lastMode != .simple
        lastMode = mode
        if model?.phase.stage != .result { excelFailure = nil }
        guard let model, let proposal = model.proposal else {
            made = nil
            return
        }
        if mode == .simple, madeFor !== model || made == nil || isEntering || mayFollow(model) {
            let plan = SimpleQuestions.plan(
                proposal: proposal, selection: model.selection, separate: model.separate, sourceSize: sourceSize,
                opening: model.opening, isOpeningChecked: model.isOpeningChecked, threshold: threshold)
            madeFor = model
            if plan != made { made = plan }
        }
        flow.phaseChanged(plan: plan(for: model), model: model)
    }

    private func mayFollow(_ model: OptimizationModel) -> Bool {
        model.isPlanActive && step(of: model) == .found
    }

    // MARK: What the user does

    /// Every button of the frame, ⌘S and Esc.
    func perform(_ action: SimpleAction, session: AnalysisSession) {
        let model = session.optimization
        switch action {
        case .openInExcel: openInExcel(model, language: session.language)
        case .showInFinder: if let copy = Self.copy(of: model) { reveal(copy) }
        default: flow.perform(action, plan: plan(for: model), session: session)
        }
    }

    func toggle(_ id: String, _ isOn: Bool, model: OptimizationModel?) {
        guard let model, let question = plan(for: model)?.questions.first(where: { $0.id == id }),
            flow.isOn(question, model: model) != isOn
        else { return }
        flow.toggle(question, model: model)
    }

    private static func copy(of model: OptimizationModel?) -> URL? {
        if case .result(let report)? = model?.phase { report.target } else { nil }
    }

    private func openInExcel(_ model: OptimizationModel?, language: ReportLanguage) {
        guard let copy = Self.copy(of: model) else { return }
        excelFailure = nil
        Task { @MainActor [weak model] in
            let failure = await excel.open(copy)
            guard let failure, Self.copy(of: model) == copy else { return }
            excelFailure = failure
            Announcement.post(ExcelOpener.message(failure, localizer: Localizer(language: language)))
        }
    }
}

/// Keeps the desk in step with the model in both views.
struct SimpleDeskRefresh: ViewModifier {
    let desk: SimpleDesk
    let session: AnalysisSession
    let mode: ViewMode

    private var sourceSize: Int64? {
        if case .report(let result) = session.state { result.file.size } else { nil }
    }

    func body(content: Content) -> some View {
        content.onChange(of: desk.basis(of: session.optimization, mode: mode), initial: true) {
            desk.refresh(model: session.optimization, mode: mode, sourceSize: sourceSize)
        }
    }
}
