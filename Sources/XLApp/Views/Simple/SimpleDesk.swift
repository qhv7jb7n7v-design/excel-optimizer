import AppKit
import Observation
import SwiftUI
import XLCore
import XLReport

/// What the window keeps for the simple view as long as it lives, whichever view is on the screen: the steps, the plan
/// with its questions, and why Excel did not open the copy.
@MainActor @Observable
final class SimpleDesk {
    /// What the plan and the steps depend on: `refresh` runs when it changes.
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
        /// Of a corrected workbook only: its figures end the step "Repair".
        let isFigured: Bool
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

    /// The repair whose step was opened from the report of the advanced view.
    private var openedRepair: UUID?

    /// Whether the step "Repair" stands in place of that report. Not when the workbook is repaired: its plan is in the
    /// report then.
    func isRepairOpen(in session: AnalysisSession) -> Bool {
        guard let repair = session.repair, repair.id == openedRepair else { return false }
        if case .repaired = repair.state { return false }
        return true
    }

    func openRepair(of session: AnalysisSession) { openedRepair = session.repair?.id }

    /// "Adapt for Excel" in the report of the advanced view.
    func openAdaptation(of session: AnalysisSession) {
        session.adapt()
        if session.repair != nil { openRepair(of: session) }
    }

    /// The view was switched. A repair that runs, or that has failed, goes on over the report: neither may be out of
    /// sight.
    func follow(_ session: AnalysisSession, mode: ViewMode) {
        guard mode == .advanced, let repair = session.repair else { return }
        switch repair.state {
        case .working, .failed(.some, _): openRepair(of: session)
        // its way out is the back button, and the report has the plan of the workbook as it is
        case .choosing where repair.isOptional, .blocked where repair.isOptional: openRepair(of: session)
        case .listing, .choosing, .blocked, .repaired, .failed(nil, _): break
        }
    }

    /// The repair whose ticks the question on the screen is about.
    private var leavingRepair: UUID?

    /// "Go to another workbook?" is asked: also the answer to Esc, which is that button.
    func asksToLeave(_ session: AnalysisSession) -> Bool {
        leavingRepair != nil && leavingRepair == session.repair?.id
    }

    func answerToLeave(_ isLeaving: Bool, session: AnalysisSession) {
        guard asksToLeave(session) else { return }
        leavingRepair = nil
        if isLeaving { session.close() }
    }

    /// The buttons of the step over the report. True: the action was the way back to the report.
    func leavesRepair(_ action: SimpleAction, session: AnalysisSession) -> Bool {
        guard isRepairOpen(in: session), let repair = session.repair else { return false }
        let isLeaving =
            switch repair.state {
            case .listing: action == .cancelWrite
            case .choosing, .blocked, .failed(nil, _): action == .back
            case .working, .repaired, .failed: false
            }
        if isLeaving {
            openedRepair = nil
            session.leaveAdaptation()
        }
        return isLeaving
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

    // MARK: In step with the model

    @ObservationIgnored private weak var session: AnalysisSession?
    @ObservationIgnored private var mode = ViewMode.initial
    /// Changes with every wait for the models: what an older one brings is dropped.
    @ObservationIgnored private var watch = 0

    /// The window has this workbook and this view. From here on the desk follows the models itself, whether the window
    /// draws or not. It must not be left to `onChange`: SwiftUI drops the action when the value changes for the fourth
    /// time in one frame, and the whole way of a repaired workbook, from no model to exact figures, may be one frame.
    /// The step "Repair" then never ended.
    func attend(_ session: AnalysisSession, mode: ViewMode) {
        self.session = session
        self.mode = mode
        keepUp()
    }

    private func keepUp() {
        guard let session else { return }
        // a refresh changes the plan and the steps, which the next one may depend on; it settles in two
        for _ in 1...4 {
            let before = basis(of: session.optimization, mode: mode)
            refresh(model: session.optimization, mode: mode, sourceSize: Self.sourceSize(session))
            if basis(of: session.optimization, mode: mode) == before { break }
        }
        watch += 1
        let run = watch
        withObservationTracking {
            _ = basis(of: session.optimization, mode: mode)
            _ = Self.sourceSize(session)
        } onChange: { [weak self] in
            // called before the change, so the models are read a turn later
            Task { @MainActor in
                guard let self, self.watch == run else { return }
                self.keepUp()
            }
        }
    }

    private static func sourceSize(_ session: AnalysisSession) -> Int64? {
        if case .report(let result) = session.state { result.file.size } else { nil }
    }

    // MARK: The plan

    func basis(of model: OptimizationModel?, mode: ViewMode) -> Basis {
        Basis(
            model: model.map(ObjectIdentifier.init), mode: mode, isOffered: model?.proposal != nil,
            separate: model?.separate ?? [:], selection: model?.selection ?? [], stage: model?.phase.stage,
            isAtPermissions: step(of: model) == .permissions,
            needsPermissions: plan(for: model)?.needsPermissions == true,
            isFigured: model.map { $0.repaired != nil && $0.isFigured } == true)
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
        // after a repair the plan follows the figures until its questions are shown
        model.isPlanActive && [.found, .repair].contains(step(of: model))
    }

    // MARK: What the user does

    /// Every button of the frame, ⌘S and Esc.
    func perform(_ action: SimpleAction, session: AnalysisSession) {
        let model = session.optimization
        if action == .anotherBook, let repair = session.repair, repair.hasAnswersToLose {
            leavingRepair = repair.id
            return
        }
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

/// Tells the desk what the window shows, in both views.
struct SimpleDeskRefresh: ViewModifier {
    let desk: SimpleDesk
    let session: AnalysisSession
    let mode: ViewMode

    func body(content: Content) -> some View {
        content
            .onChange(of: mode, initial: true) { desk.attend(session, mode: mode) }
            .onChange(of: mode) { desk.follow(session, mode: mode) }
    }
}
