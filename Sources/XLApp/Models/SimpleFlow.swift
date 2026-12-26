import Observation
import XLCore

// The steps of the simple view over `AnalysisSession` and `OptimizationModel` (design 6.1, sections 2, 4 and 5).

/// Where the user is and what the buttons do. The choice, the notice and the phase stay with the model; here is only
/// what the model does not know: which of the steps 2 and 3 is on the screen, the tick of the signature (there is no
/// operation behind it) and how many checks in a row have refused a copy.
///
/// The window keeps one flow for its whole life, also while the advanced view is on the screen. All it remembers is
/// about one model: with another workbook every question here answers as at the start.
@MainActor @Observable
public final class SimpleFlow {
    private struct Memory {
        weak var model: OptimizationModel?
        /// The step 3 rather than the step 2; the step 4 follows from the phase and leaves this as it was.
        var isAtPermissions = false
        /// Of a corrected workbook: its figures have come, and the questions stay as they are from now on.
        var isSettled = false
        var isSigned = false
        var showsSignatureHint = false
        var signatureHints = 0
        /// Checks that refused a copy one after another, the one on the screen included once it `isRefusalCounted`.
        var refusals = 0
        var isRefusalCounted = false
        /// What the last save of the simple view was asked with.
        var asked: Asked?
        /// While a retry leaves something out: what it began from and what it has left.
        var retried: Retried?
        /// The step 3 came on the screen, or a save was pressed too early after that.
        var readingSince: ContinuousClock.Instant?
    }

    private struct Retried {
        let before: Set<OpportunityID>
        let left: Set<OpportunityID>
    }

    /// The questions that were on the screen when the user pressed "Save the Copy…", and what was selected then.
    private struct Asked {
        let selection: Set<OpportunityID>
        let questions: Set<String>
    }

    private static let compression = OpportunityID(rawValue: "PKG-001")

    private var memory = Memory()
    /// "Next" and "Save the Copy…" stand in one place and have one key: a save counts only when the questions have
    /// been on the screen for so long. Zero, for the tests without a screen: always.
    @ObservationIgnored private let reading: Duration

    public convenience init() { self.init(reading: .milliseconds(500)) }

    init(reading: Duration) { self.reading = reading }

    private func memory(of model: OptimizationModel) -> Memory {
        memory.model === model ? memory : Memory(model: model)
    }

    private func remember(_ model: OptimizationModel, _ change: (inout Memory) -> Void) {
        var next = memory(of: model)
        change(&next)
        memory = next
    }

    // MARK: What the screens ask

    /// Never `.book`: the empty window and the analysis are not drawn by the simple view.
    /// `isRepaired`: the workbook has a repair, so without a model it is at that step.
    public func step(plan: SimplePlan?, model: OptimizationModel?, isRepaired: Bool = false) -> SimpleStep {
        guard let model else { return isRepaired ? .repair : .found }
        if model.repaired != nil { return stepAfterRepair(plan: plan, model: model) }
        switch model.phase {
        case .loading, .unavailable:
            return .found
        case .plan, .confirming, .choosingTarget:
            return memory(of: model).isAtPermissions && plan?.needsPermissions == true ? .permissions : .found
        case .writing, .result, .nothingToOptimize, .failed:
            return .copy
        }
    }

    /// There is no step "Findings": the questions come by themselves, or else the copy is all that is left. Until the
    /// figures are there the repair is not over for the user.
    private func stepAfterRepair(plan: SimplePlan?, model: OptimizationModel) -> SimpleStep {
        switch model.phase {
        case .loading: return .repair
        case .plan, .confirming, .choosingTarget:
            guard let plan, memory(of: model).isSettled else { return .repair }
            return plan.needsPermissions ? .permissions : .copy
        case .unavailable, .writing, .result, .nothingToOptimize, .failed: return .copy
        }
    }

    /// The tick of a question is the selection itself, also when it was made in the advanced view.
    public func isOn(_ question: SimpleQuestion, model: OptimizationModel) -> Bool {
        question.opportunities.isEmpty
            ? memory(of: model).isSigned : !question.opportunities.isDisjoint(with: model.selection)
    }

    /// The identifiers of the ticked questions.
    public func ticked(plan: SimplePlan, model: OptimizationModel) -> Set<String> {
        Set(plan.questions.filter { isOn($0, model: model) }.map(\.id))
    }

    /// "Save the Copy…" was pressed without the tick at the signature.
    public func showsSignatureHint(model: OptimizationModel?) -> Bool {
        model.map { memory(of: $0).showsSignatureHint } ?? false
    }

    /// Grows with every such press: the hint is spoken and the focus moves again even if the hint is already there.
    public func signatureHints(model: OptimizationModel?) -> Int {
        model.map { memory(of: $0).signatureHints } ?? 0
    }

    /// What to offer after the error on the screen; nil: only "Back". `suspects` are the operations the failed check
    /// (L2) points at.
    public func retry(suspects: Set<OpportunityID>, model: OptimizationModel) -> SimpleRetry? {
        guard case .failed(let failure) = model.phase, let refusal = Self.refusal(failure),
            // the compression comes back also when the user has cleared it: it changes no content
            model.selection != [Self.compression], !model.notOffered.contains(Self.compression),
            model.proposal?.opportunities.contains(where: { $0.id == Self.compression }) == true
        else { return nil }
        let memory = memory(of: model)
        let isFirst = memory.refusals - (memory.isRefusalCounted ? 1 : 0) == 0
        // a suspect that is not selected, or the compression itself, names nothing that could be left out
        guard refusal == .semantics, isFirst, suspects.count == 1, let suspect = suspects.first,
            suspect != Self.compression, model.selection.contains(suspect), model.selection.count > 1
        else { return .packOnly }
        return .without(suspect)
    }

    /// The questions of the step 3 are on the screen.
    func permissionsAppeared(model: OptimizationModel?) {
        guard let model else { return }
        remember(model) { $0.readingSince = .now }
    }

    private enum Refusal { case package, semantics }

    /// The check of the copy said no. A source that changed under the write is not that: its button is "Open again".
    private static func refusal(_ failure: OptimizeFailure) -> Refusal? {
        switch failure {
        case .execution(.semanticsChanged):
            .semantics
        case .execution(.auditFailed):
            .package
        case .execution(.validationFailed):
            // which failures of L1 are about the source is decided there; the language does not matter
            ExecutionFailurePresenter(language: .en).presentation(failure).action == .reopenSource ? nil : .package
        default:
            nil
        }
    }

    // MARK: What the user does

    /// A click on the checkbox of a question.
    public func toggle(_ question: SimpleQuestion, model: OptimizationModel) {
        guard case .plan = model.phase else { return }
        guard question.opportunities.isEmpty else {
            model.select(question.opportunities, !isOn(question, model: model))
            return
        }
        remember(model) {
            $0.isSigned.toggle()
            $0.showsSignatureHint = false
        }
    }

    /// Every button of the frame and ⌘S. "Open in Excel" and "Show in Finder" are not here: nothing in the steps
    /// changes with them, the window does them.
    public func perform(_ action: SimpleAction, plan: SimplePlan?, session: AnalysisSession) {
        let model = session.optimization
        phaseChanged(plan: plan, model: model)
        if let repair = session.repair, step(plan: plan, model: model, isRepaired: true) == .repair {
            perform(action, repair: repair, session: session)
            return
        }
        switch action {
        case .next: next(plan: plan, model: model)
        case .back: back(plan: plan, session: session)
        case .save: save(plan: plan, model: model)
        case .cancelWrite: model?.cancelWrite()
        case .retry(let way): retry(way, plan: plan, model: model)
        case .chooseTargetAgain:
            if let model, let plan, case .failed = model.phase {
                model.backToPlan()
                requestAgain(plan: plan, model: model)
            }
        case .reopen: session.reopenSource()
        case .anotherBook: session.close()
        case .adapt: session.adapt()
        case .openInExcel, .showInFinder: break
        }
        phaseChanged(plan: plan, model: model)
    }

    /// The step "Repair" has the same buttons with a meaning of its own (design 7.2, section 2).
    private func perform(_ action: SimpleAction, repair: ContentModel, session: AnalysisSession) {
        switch action {
        case .next: repair.repair()
        case .back: if !session.leaveAdaptation() { repair.back() }
        case .cancelWrite:
            switch repair.state {
            case .listing: session.close()  // no list to go back to
            case .repaired: repair.back()  // the figures were on their way
            case .choosing, .blocked, .working, .failed: repair.cancel()
            }
        case .reopen: session.reopenSource()
        case .anotherBook: session.close()
        case .save, .retry, .chooseTargetAgain, .openInExcel, .showInFinder, .adapt: break
        }
    }

    /// The window calls it when the phase of the model changes and when the need for the step 3 does. Without it the
    /// steps are still right, but a refusal that the user left in the advanced view is not counted, and the tick of
    /// the signature outlives the saved copy.
    public func phaseChanged(plan: SimplePlan?, model: OptimizationModel?) {
        guard let model else { return }
        restoreAfterRetry(model)
        remember(model) { memory in
            if plan != nil, model.isFigured { memory.isSettled = true }
            var isRefused = false
            switch model.phase {
            case .plan where plan?.needsPermissions == false:
                // the last question went (its operation was cleared): it does not bring the step back later
                memory.isAtPermissions = false
                memory.showsSignatureHint = false
            case .result:
                memory.refusals = 0
                memory.isSigned = false  // the consent was for the copy that is saved now
                memory.asked = nil
                memory.retried = nil
            case .nothingToOptimize:
                memory.refusals = 0
            case .failed(let failure):
                isRefused = Self.refusal(failure) != nil
                if isRefused, !memory.isRefusalCounted { memory.refusals += 1 }
            case .loading, .unavailable, .plan, .confirming, .choosingTarget, .writing:
                break
            }
            memory.isRefusalCounted = isRefused
        }
    }

    /// What a retry left out was left out of that copy only: without a copy the choice of the user comes back. Not what
    /// left the selection since then ("Do not do this" in the sheet).
    private func restoreAfterRetry(_ model: OptimizationModel) {
        guard case .plan = model.phase, let retried = memory(of: model).retried else { return }
        remember(model) { $0.retried = nil }
        model.reselect(retried.before.subtracting(retried.left.subtracting(model.selection)))
    }

    private func next(plan: SimplePlan?, model: OptimizationModel?) {
        guard let model, case .plan = model.phase, plan?.needsPermissions == true else { return }
        model.dismissNotice()
        remember(model) {
            $0.isAtPermissions = true
            $0.readingSince = nil  // until the step is on the screen
        }
    }

    private func back(plan: SimplePlan?, session: AnalysisSession) {
        guard let model = session.optimization else {
            session.close()  // refused: there is no model
            return
        }
        switch model.phase {
        case .plan where model.repaired != nil, .unavailable where model.repaired != nil:
            model.dismissNotice()
            session.repair?.back()
        case .plan where step(plan: plan, model: model) == .permissions:
            model.dismissNotice()
            remember(model) {
                $0.isAtPermissions = false
                $0.showsSignatureHint = false
            }
        case .loading, .unavailable, .plan:
            session.close()
        case .failed, .nothingToOptimize:
            model.backToPlan()  // to the step the write began from
        case .confirming, .choosingTarget, .writing, .result:
            break
        }
    }

    // MARK: Save

    private func save(plan: SimplePlan?, model: OptimizationModel?) {
        guard let model, let plan, case .plan = model.phase else { return }
        guard !plan.needsPermissions || step(plan: plan, model: model) == .permissions else {
            next(plan: plan, model: model)  // ⌘S on the step 2: nobody has read the questions yet
            return
        }
        guard model.canSave, !plan.needsPermissions || isRead(model) else { return }
        guard plan.questions.allSatisfy({ !$0.isRequired || isOn($0, model: model) }) else {
            remember(model) {
                $0.showsSignatureHint = true
                $0.signatureHints += 1
            }
            return
        }
        remember(model) {
            $0.showsSignatureHint = false
            $0.asked = Asked(selection: model.selection, questions: Set(plan.questions.map(\.id)))
        }
        request(plan.questions, model: model)
    }

    /// Whether the step 3 has been on the screen for long enough. A press that came too early starts the wait again, so
    /// a key that is held does not get through.
    private func isRead(_ model: OptimizationModel) -> Bool {
        guard reading > .zero else { return true }
        guard let since = memory(of: model).readingSince else { return false }
        if since.duration(to: .now) >= reading { return true }
        remember(model) { $0.readingSince = .now }
        return false
    }

    /// Leaves out what failed and asks for a place at once, on one press of the user.
    private func retry(_ way: SimpleRetry, plan: SimplePlan?, model: OptimizationModel?) {
        guard let model, let plan, case .failed = model.phase else { return }
        // a second retry in a row still goes back to what the user chose
        let before = memory(of: model).retried?.before ?? model.selection
        switch way {
        case .without(let suspect): model.retry(without: [suspect])
        case .packOnly:
            model.retry(without: model.selection.subtracting([Self.compression]))
            model.select([Self.compression], true)
        }
        remember(model) { $0.retried = Retried(before: before, left: model.selection) }
        requestAgain(plan: plan, model: model)
    }

    /// From an error, where no question is on the screen: only what was asked before this very write counts. A write
    /// that began in the advanced view was agreed to in its sheet, once; so the sheet comes again.
    private func requestAgain(plan: SimplePlan, model: OptimizationModel) {
        // the compression asks for nothing, so its coming back takes no consent away
        let chosen = model.selection.subtracting([Self.compression])
        let asked = memory(of: model).asked.flatMap { chosen.isSubset(of: $0.selection) ? $0.questions : nil }
        request(plan.questions.filter { asked?.contains($0.id) == true }, model: model)
    }

    /// `questions` are those the user has seen. A consent is a kind of consequence and not an operation, so the one a
    /// ticked question gives could pass for an operation nobody was asked about. For such an operation it is taken
    /// back, and the model opens the whole sheet.
    private func request(_ questions: [SimpleQuestion], model: OptimizationModel) {
        let ticked = questions.filter { isOn($0, model: model) }
        var granted = ticked.reduce(into: Set<WriteConfirmation>()) { $0.formUnion($1.grants) }
        for operation in model.proposal?.opportunities ?? [] where model.writeSelection.contains(operation.id) {
            let said = ticked.filter { $0.opportunities.contains(operation.id) }
                .reduce(into: Set<WriteConfirmation>()) { $0.formUnion($1.grants) }
            granted.subtract(Set(operation.confirmations).subtracting(said))
        }
        // that the workbook may not open in Excel is said on the step 2
        model.requestSave(granted: granted, openingAcknowledged: true)
    }
}
