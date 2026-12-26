import SwiftUI
import XLCore
import XLReport

/// What the simple view works with: both live as long as the window.
struct SimpleContext {
    let session: AnalysisSession
    let desk: SimpleDesk
    /// Only the step "Repair", opened from the report of the advanced view.
    var isOverReport = false
}

/// The simple view of one file (design 6.1): asks the desk where the user is, the presenter for the words, and draws
/// the screen of the step in the frame. The sheet of confirmations and the save panel belong to `OptimizeFlow`.
struct SimpleRootView: View {
    let context: SimpleContext
    let report: ReportScreen
    let policy: FormatPolicy
    let source: PlanSource
    let language: ReportLanguage

    @State private var throttle = ThrottleBox()
    @Environment(\.saveRepairList) private var saveList

    private var model: OptimizationModel? { context.session.optimization }
    private var desk: SimpleDesk { context.desk }
    private var words: Localizer { Localizer(language: language) }

    var body: some View {
        let shown = shown
        SimpleChrome(model: shown.chrome, localizer: Localizer(language: language), perform: perform) {
            switch shown.screen {
            case .repair(let screen): RepairView(screen: screen, perform: perform)
            case .ready(let screen): RepairReadyView(screen: screen)
            case .found(let screen):
                SimpleFoundView(screen: screen, perform: perform)
            case .permissions(let screen):
                SimplePermissionsView(screen: screen, hintPresses: desk.flow.signatureHints(model: model)) {
                    desk.toggle($0, $1, model: model)
                }
                .onAppear { desk.flow.permissionsAppeared(model: model) }
            case .copy(let screen):
                SimpleCopyView(screen: screen, saveList: { perform(.saveList) })
            }
        }
        .navigationTitle(report.file.name)
        .alert(
            words.t(.repairLeaveTitle),
            isPresented: Binding(
                get: { desk.asksToLeave(context.session) },
                set: { if !$0 { desk.answerToLeave(false, session: context.session) } })
        ) {
            Button(words.t(.simpleAnother), role: .destructive) {
                desk.answerToLeave(true, session: context.session)
            }
            Button(words.t(.optimizeConfirmCancel), role: .cancel) {}
        } message: {
            Text(words.t(.repairLeaveText))
        }
        .preference(key: SimpleSaveOffered.self, value: offersSave(shown.chrome))
        .focusedSceneValue(\.simpleQuestions, questionsAction(shown.screen))
        .onChange(of: repairMoment) { before, now in
            if now == .attention, let input = repairInput {
                if let said = ContentPresenter(language: language).attentionWords(input) { Announcement.post(said) }
            } else if let said = Self.words(from: before, to: now) {
                Announcement.post(words.t(said))
            }
        }
        // the figure turns exact after a tick or at the start: said, but not more often than every 2 s
        .onChange(of: model?.estimateStatus) { _, status in
            guard status == .exact, let model, case .plan = model.phase,
                let words = OptimizeAnnouncement.exactTotal(of: model.planScreen(source: source, language: language)),
                throttle.throttle.allows()
            else { return }
            Announcement.post(words)
        }
    }

    private func perform(_ action: SimpleAction) {
        if context.isOverReport, desk.leavesRepair(action, session: context.session) { return }
        desk.perform(action, session: context.session)
    }

    private func perform(_ action: RepairAction) {
        guard let input = repairInput else { return }
        if case .saveList = action {
            saveList(input)
        } else {
            context.session.repair?.perform(action)
        }
    }

    // MARK: What the repair says by itself

    /// The start of a repair and its error are said by the screen, the rest here.
    enum RepairMoment { case none, listing, choice, attention, cancelled, working, blocked, ready }

    var repairMoment: RepairMoment {
        guard let repair = context.session.repair else { return .none }
        switch repair.state {
        case .listing: return .listing
        case .choosing: return repair.wasCancelled ? .cancelled : repair.attention == nil ? .choice : .attention
        case .blocked: return .blocked
        case .working: return .working
        case .repaired: return desk.step(of: model) == .repair ? .working : model?.isPlanActive == true ? .ready : .none
        case .failed: return .none
        }
    }

    static func words(from before: RepairMoment, to now: RepairMoment) -> UIKey? {
        switch now {
        case .cancelled: .repairCancelled
        case .choice where before == .listing: .repairTitle
        case .blocked: .repairCantTitle
        case .ready where before == .working: .repairNotSaved
        case .none, .listing, .choice, .attention, .working, .ready: nil
        }
    }

    private var repairInput: RepairInput? {
        context.session.repair?.input(fileName: source.name, causes: ContentPresenter.causes(in: report))
    }

    // MARK: Screens

    enum Screen {
        case found(SimpleFoundScreen)
        case permissions(SimplePermissionsScreen)
        case copy(SimpleCopyScreen)
        case repair(RepairScreen)
        case ready(RepairReadyScreen)
    }

    var shown: (chrome: SimpleChromeModel, screen: Screen) {
        if let input = repairInput { return shownRepair(input) }
        let presenter = SimplePresenter(language: language)
        let plan = desk.plan(for: model)
        let screen = model?.planScreen(source: source, language: language)
        let hasMacros = SimplePresenter.hasMacros(report)
        let step = desk.step(of: model)
        let finding = presenter.finding(
            policy: policy, unavailable: unavailable, screen: screen, plan: plan, threshold: desk.threshold)
        var input = SimpleChromeInput(
            step: step, finding: finding, plan: plan, screen: screen, fileName: source.name,
            notice: model?.notice, excelFailure: desk.excelFailure)

        if step == .copy, let model,
            let state = presenter.copyState(
                model.phase, screen: model.savedPlanScreen(source: source, language: language),
                retry: desk.flow.retry(suspects: desk.suspects(of: model), model: model))
        {
            input.copy = state
            if case .result = model.phase { input.isExcelInstalled = desk.isExcelInstalled }
            return (presenter.chrome(input), .copy(presenter.copy(state, plan: plan, hasMacros: hasMacros)))
        }
        if step == .permissions, let model, let plan {
            let ticked = desk.flow.ticked(plan: plan, model: model)
            let permissions = presenter.permissions(
                plan, selection: model.selection,
                isSignatureTicked: plan.questions.contains { $0.kind == .signature && ticked.contains($0.id) },
                showsSignatureHint: desk.flow.showsSignatureHint(model: model), screen: screen, hasMacros: hasMacros)
            return (presenter.chrome(input), .permissions(permissions))
        }
        return (
            presenter.chrome(input),
            .found(presenter.found(finding, plan: plan, screen: screen, report: report, hasMacros: hasMacros))
        )
    }

    /// The road of a workbook that has a repair: its step, and after it the steps of 1.1 with the words of design 7.2.
    private func shownRepair(_ input: RepairInput) -> (chrome: SimpleChromeModel, screen: Screen) {
        let words = ContentPresenter(language: language)
        if let screen = words.screen(input), let frame = words.chrome(input) {
            return (context.isOverReport ? words.overReport(frame) : frame, .repair(screen))
        }
        let presenter = SimplePresenter(language: language)
        let plan = desk.plan(for: model)
        let step = desk.step(of: model)
        let stopped = (words.uncheckedChrome(fileName: source.name), Screen.copy(.stopped(words.uncheckedCopy)))
        guard let model, step != .repair else {
            return words.settling(input).map { ($0.chrome, .repair($0.screen)) } ?? stopped
        }
        let screen = model.planScreen(source: source, language: language)
        let hasMacros = SimplePresenter.hasMacros(report)
        let asks = plan?.needsPermissions == true
        var frame = SimpleChromeInput(
            step: step, finding: .optimizable, plan: plan, screen: screen, fileName: source.name, notice: model.notice,
            excelFailure: desk.excelFailure)

        if let state = presenter.copyState(
            model.phase, screen: model.savedPlanScreen(source: source, language: language),
            retry: desk.flow.retry(suspects: desk.suspects(of: model), model: model))
        {
            frame.copy = state
            if case .result = model.phase { frame.isExcelInstalled = desk.isExcelInstalled }
            var copy = presenter.copy(state, plan: plan, hasMacros: hasMacros)
            if case .saved(let saved) = copy { copy = .saved(words.saved(saved, input: input)) }
            return (words.chrome(repaired: presenter.chrome(frame), step: .copy, asks: asks), .copy(copy))
        }
        // a damaged temporary file; the words of 1.1 would be about the original
        guard let screen, let total = screen.total, screen.availability == .plan,
            !screen.banners.contains(where: { $0.kind == .error })
        else { return stopped }
        if step == .permissions, let plan {
            // the signature was asked about before the repair
            let permissions = presenter.permissions(
                plan, selection: model.selection, isSignatureTicked: false, showsSignatureHint: false, screen: screen,
                hasMacros: hasMacros)
            return (words.chrome(repaired: presenter.chrome(frame), step: step, asks: true), .permissions(permissions))
        }
        return (
            words.readyChrome(
                fileName: source.name, isChecking: screen.isLocked, notice: presenter.news(frame)),
            .ready(words.ready(sizes: presenter.sizes(total)))
        )
    }

    /// A file that the format itself refuses has no model; whatever the policy says then, there is nothing to wait for.
    private var unavailable: OptimizeUnavailable? {
        guard let model else { return .blocked([]) }
        if case .unavailable(let reason) = model.phase { return reason }
        return nil
    }

    // MARK: Menu

    /// ⌘S is the main button of the steps before a write; on the step 2 it leads to the questions first.
    private func offersSave(_ chrome: SimpleChromeModel) -> Bool {
        guard model?.isPlanActive == true, let primary = chrome.primary else { return false }
        return primary.isEnabled && (primary.action == .next || primary.action == .save)
    }

    private func questionsAction(_ screen: Screen) -> SimpleQuestionsAction? {
        guard case .permissions(let permissions) = screen, model?.isPlanActive == true else { return nil }
        return SimpleQuestionsAction(
            items: (permissions.questions + permissions.advanced).map {
                SimpleQuestionsAction.Item(id: $0.id, title: $0.title, isOn: $0.isOn)
            },
            toggle: { desk.toggle($0, $1, model: model) })
    }
}

private struct SimpleSaveOffered: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// ⌘S of the simple view. `OptimizeFlow` gives the menu the save of the advanced view, which knows neither the steps nor
/// the consents of the questions. Of two values for one key the outer one wins, unless it is nil; so this stands
/// outside `OptimizeFlow` and is not nil while that one offers its own.
struct SimpleSaveCommand: ViewModifier {
    let desk: SimpleDesk
    let session: AnalysisSession
    let mode: ViewMode
    @State private var isOffered = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(SimpleSaveOffered.self) { [$isOffered] in $isOffered.wrappedValue = $0 }
            .focusedSceneValue(\.optimizeSave, action)
    }

    private var action: OptimizeSaveAction? {
        guard mode == .simple, isOffered || session.optimization?.canSave == true else { return nil }
        return OptimizeSaveAction { desk.perform(.save, session: session) }
    }
}
