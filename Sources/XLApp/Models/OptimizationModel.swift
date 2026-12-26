import Foundation
import Observation
import XLCore
import XLModules
import XLReport

/// Why the section has no plan (design 2.7 §3.2, "Unavailable").
public enum OptimizeUnavailable: Sendable, Equatable {
    /// The format does not allow a copy (`policy.writeBlockers`: analysis only, an add-in, ...).
    case blocked([WriteBlocker])
    /// The opportunities cannot be merged into a plan: an optimizer error.
    case planProblem(PlanError)
    /// Nothing to offer; `failedModules` says whether optimizers did not answer.
    case nothingOffered(failedModules: [ModuleID])
}

/// The source against the CRC check that runs before any choice of place.
public enum IntegrityStatus: Sendable, Equatable {
    case checking
    case sound
    /// Parts whose checksum is wrong or could not be proven: a copy would carry the damage on.
    case damaged([PartName])
    /// The check itself failed (disk): says nothing about the file; Execution checks again.
    case unknown
}

public enum EstimateStatus: Sendable, Equatable {
    /// The heuristic only.
    case rough
    /// A dry run is on its way.
    case refining
    /// The dry run of this selection.
    case exact
    /// The dry run failed; saving still works, Execution counts itself.
    case unavailable
}

public struct WriteProgress: Sendable, Equatable {
    public var phase: ExecutionPhase
    public var done: Int64
    public var total: Int64
}

/// Why a write ended without a copy, other than a cancellation or nothing to gain.
public enum OptimizeFailure: Sendable, Equatable {
    case execution(ExecutionError)
    /// The target does not have the extension of the source.
    case targetExtension
    /// The target leads to the source: by name, a link or a hard link (НФТ-1).
    case targetIsSource
    /// The corrected workbook went from the temporary folder before the copy was saved.
    case repairedFileGone
}

public enum OptimizeNotice: Sendable, Equatable {
    case writeCancelled
    /// A file came during a write; the window does not take it (design 2.7 §3.5).
    case waitForWrite
}

/// The optimization of the file of one report: plan, estimate, confirmations, write (design 2.7 §4).
/// `AnalysisSession` owns it, creates it after a report with a package and drops it with the file.
@MainActor @Observable
public final class OptimizationModel {
    public enum Phase: Sendable {
        case loading
        case unavailable(OptimizeUnavailable)
        case plan
        case confirming([WriteConfirmation])
        case choosingTarget
        case writing(WriteProgress)
        case result(ExecutionReport)
        case nothingToOptimize(ExecutionReport)
        case failed(OptimizeFailure)
    }

    public private(set) var phase: Phase = .loading
    public private(set) var proposal: PlanProposal?
    public private(set) var selection: Set<OpportunityID> = []
    /// The groups of names ticked inside the card of the names. They go into the selection while the card is ticked;
    /// MEDIUM operations are never selected by themselves (НФТ-5).
    public private(set) var nameTicks: Set<NameGroup> = []
    /// The list of names and links on the screen; closed with the model.
    @ObservationIgnored private var openList: NamesListModel?
    public private(set) var estimateStatus: EstimateStatus = .rough
    public private(set) var integrity: IntegrityStatus = .checking
    public private(set) var notice: OptimizeNotice?
    /// The figure of the selection until the dry run answers.
    public private(set) var heuristic: HeuristicEstimate?
    /// The dry run of the current selection; nil until it answers.
    public private(set) var estimate: SavingsEstimate?
    /// What every offered operation saves alone: "if selected" figures and "not offered".
    public private(set) var separate: [OpportunityID: PlanSeparate] = [:]
    /// The sum of the selected ones alone; nil until it is known for this selection.
    public private(set) var selected: PlanAmount?
    /// The same over everything offered; it does not depend on the selection.
    public private(set) var gross: PlanAmount?
    /// "Was N, will be M" of the operations counted in things.
    public private(set) var counts: [OpportunityID: [OptimizationCount]] = [:]
    /// Why the range operations do not reach some sheet or the workbook, from the analysis.
    public private(set) var reasons: [Finding] = []

    /// The plan the copy was made from, kept for the screen of the result ("what was not done", "was N"): the views
    /// are made again when the user leaves the section, and late figures may change the plan. Without the source,
    /// which the screen gives. It goes with the model, so another book never sees it.
    private var writtenPlan: PlanInput?
    /// What the written copy no longer has; nil until there is one.
    private(set) var cleanup: Cleanup?

    /// The names of the sheets the analysis read, with those the repair changed.
    var sheetNames: [PartName: String] {
        let named = analyzed.sheets.compactMap { sheet -> (PartName, String)? in
            if case .value(let name) = sheet.name { (sheet.part, name.value) } else { nil }
        }
        return Dictionary(named, uniquingKeysWith: { first, _ in first }).merging(renamed) { _, new in new }
    }

    /// The workbook was corrected first: it may be saved as it is, with nothing selected and nothing to gain.
    @ObservationIgnored let repaired: RepairedSizes?
    @ObservationIgnored private let renamed: [PartName: String]
    /// The copy is written.
    @ObservationIgnored var onSaved: (@MainActor () -> Void)?
    /// "Back to the plan" when the temporary file of a corrected workbook is gone: saved, or lost.
    @ObservationIgnored var onRepairAgain: (@MainActor () -> Void)?

    @ObservationIgnored private let service: any OptimizationService
    @ObservationIgnored private let source: SourceMark
    @ObservationIgnored private let analyzed: AnalyzedRanges
    @ObservationIgnored private let debounce: Duration
    /// Changes with every new estimate request and at shutdown: older answers are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isShutDown = false
    /// What the analysis said about the workbook not opening in Excel; said once more before a copy is saved.
    @ObservationIgnored let opening: [Finding]
    /// Whether all of the workbook was looked at for `opening`.
    @ObservationIgnored let isOpeningChecked: Bool
    @ObservationIgnored private var granted: Set<WriteConfirmation> = []
    @ObservationIgnored private var writeRun = 0
    /// proposals → source check; tests wait for it.
    @ObservationIgnored private(set) var prepareTask: Task<Void, Never>?
    /// Reads the figures of the last selection; tests wait for it.
    @ObservationIgnored private(set) var estimateTask: Task<Void, Never>?
    @ObservationIgnored private(set) var writeTask: Task<Void, Never>?

    public init(
        service: any OptimizationService, source: SourceMark, analyzed: AnalyzedRanges = AnalyzedRanges(),
        debounce: Duration = .milliseconds(250), opening: [Finding] = [],
        isOpeningChecked: Bool = true, repaired: RepairedSizes? = nil, renamed: [PartName: String] = [:]
    ) {
        self.repaired = repaired
        self.renamed = renamed
        self.opening = opening
        self.isOpeningChecked = isOpeningChecked
        self.service = service
        self.source = source
        self.analyzed = analyzed
        self.debounce = debounce
        prepareTask = Task { [weak self] in await self?.prepare() }
        QuitGuard.shared.register(self)
    }

    deinit {
        prepareTask?.cancel()
        estimateTask?.cancel()
        writeTask?.cancel()
        let service = service
        Task { await service.cancel() }
    }

    // MARK: What the screen asks

    public var isWriting: Bool {
        if case .writing = phase { true } else { false }
    }

    /// The disk has not answered for a while about the place the user chose (a network volume that is slow or
    /// hung): the window says so and offers "Cancel" (review small-0.3.1, М-2).
    public internal(set) var isCheckingPlace = false

    /// A sheet of confirmations or a panel of the copy is open: the user is in the middle of saving.
    var isChoosing: Bool {
        switch phase {
        case .confirming, .choosingTarget: true
        default: false
        }
    }

    /// Operations the dry run found useless: shown as "not offered", not selectable.
    public var notOffered: Set<OpportunityID> {
        PlanPresenter.notOffered(separate)
    }

    /// What the copy is written from: the selection, without the links when the dry run found none of them goes
    /// with these names. There is nothing to ask about then, and the write asks for every operation it is given.
    var writeSelection: Set<OpportunityID> {
        guard let removal, removal.removedLinks.isEmpty else { return selection }
        let links = proposal?.opportunities.filter { $0.changeSet.book?.part == .links }.map(\.id) ?? []
        let rest = selection.subtracting(links)
        return rest.isEmpty ? selection : rest
    }

    /// The confirmations the copy needs: those of the format and of the selected operations.
    public var requiredConfirmations: [WriteConfirmation] {
        guard let proposal else { return [] }
        var all = Set(proposal.confirmations)
        for opportunity in proposal.opportunities where writeSelection.contains(opportunity.id) {
            all.formUnion(opportunity.confirmations)
        }
        return all.sorted()
    }

    public var canSave: Bool {
        guard case .plan = phase, !selection.isEmpty || repaired != nil else { return false }
        switch integrity {
        case .checking, .damaged: return false
        case .sound, .unknown: break
        }
        if repaired == nil, estimateStatus == .exact, let estimate, !estimate.isWorthWriting { return false }
        return true
    }

    /// The source is checked, and the figures of the selection have come or will not.
    var isFigured: Bool {
        switch integrity {
        case .checking: return false
        case .damaged: return true  // nothing asks for them
        case .sound, .unknown: break
        }
        return estimateStatus == .exact || estimateStatus == .unavailable
    }

    public func isSelectable(_ id: OpportunityID) -> Bool {
        guard case .plan = phase else { return false }
        if id == NameCardID.card {
            guard !offeredNameGroups.isEmpty else { return false }
        } else {
            guard proposal?.opportunities.contains(where: { $0.id == id }) == true else { return false }
        }
        if case .damaged = integrity { return false }
        return !notOffered.contains(id)
    }

    // MARK: Result

    /// The plan as it was when the write started; nil before the first write.
    func savedPlanScreen(source: PlanSource, language: ReportLanguage) -> PlanScreen? {
        writtenPlan.map { PlanPresenter(language: language).screen($0.with(source: source)) }
    }

    // MARK: Plan

    public func toggle(_ id: OpportunityID) {
        guard isSelectable(id) else { return }
        notice = nil
        let before = selection
        if id == NameCardID.card {
            let ticked = offeredNameGroups.filter(nameTicks.contains).map(NameOptimizer.opportunityID)
            if selection.isDisjoint(with: nameIDs) {
                selection.formUnion(ticked)
            } else {
                selection.subtract(nameIDs)
            }
        } else if let group = offeredNameGroups.first(where: { NameOptimizer.opportunityID(of: $0) == id }) {
            // the card as it was: a tick inside a card that is not ticked selects nothing
            let isOn = !selection.isDisjoint(with: nameIDs)
            nameTicks.formSymmetricDifference([group])
            if isOn {
                selection.formSymmetricDifference([id])
            }
        } else {
            selection.formSymmetricDifference([id])
        }
        selectionChanged(from: before)
    }

    /// Ticks or clears the operations of one question of the simple view together. Only for an action of the user:
    /// MEDIUM operations are never selected by themselves (НФТ-5). What `toggle(_:)` would refuse is left out.
    public func select(_ ids: Set<OpportunityID>, _ isOn: Bool) {
        let allowed = ids.filter(isSelectable)
        guard !allowed.isEmpty else { return }
        notice = nil
        if isOn {
            // the card of the names stands for its ticked groups
            let ticked = offeredNameGroups.filter(nameTicks.contains).map(NameOptimizer.opportunityID)
            let added = allowed.contains(NameCardID.card) ? allowed.union(ticked) : allowed
            setSelection(selection.union(added.subtracting([NameCardID.card])))
        } else {
            setSelection(selection.subtracting(operations(allowed)))
        }
    }

    /// `ids` with the card of the names replaced by all of its operations.
    private func operations(_ ids: Set<OpportunityID>) -> Set<OpportunityID> {
        ids.contains(NameCardID.card) ? ids.union(nameIDs).subtracting([NameCardID.card]) : ids
    }

    private func setSelection(_ wanted: Set<OpportunityID>) {
        let before = selection
        selection = wanted
        // a card that is on shows by its ticks what is selected; the ticks of a card that is off stay for later
        if !selection.isDisjoint(with: nameIDs) {
            nameTicks = Set(offeredNameGroups.filter { selection.contains(NameOptimizer.opportunityID(of: $0)) })
        }
        selectionChanged(from: before)
    }

    private func selectionChanged(from before: Set<OpportunityID>) {
        guard selection != before else { return }
        forgetLinksIfNamesChanged(from: before)
        startFigures(debounced: true)
    }

    // MARK: Names and links

    var offeredNameGroups: [NameGroup] {
        NameGroup.allCases.filter { group in
            proposal?.opportunities.contains { $0.id == NameOptimizer.opportunityID(of: group) } == true
        }
    }

    private var nameIDs: Set<OpportunityID> { Set(offeredNameGroups.map(NameOptimizer.opportunityID)) }

    /// What the links add depends on the names that go with them: the old figure is for other names.
    private func forgetLinksIfNamesChanged(from before: Set<OpportunityID>) {
        guard before.intersection(nameIDs) != selection.intersection(nameIDs) else { return }
        for opportunity in proposal?.opportunities ?? [] where opportunity.changeSet.book?.part == .links {
            guard let old = separate[opportunity.id] else { continue }
            separate[opportunity.id] = PlanSeparate(bytes: old.bytes, isMeasured: false, isApproximate: true)
        }
    }

    /// The list of the names and links of the plan; nil when there is none to show.
    func namesList() async -> NamesListModel? {
        guard let proposal, let listed = await service.listSource(), !isShutDown else { return nil }
        openList?.close()
        openList = NamesListModel(source: listed, readers: source.readers, opportunities: proposal.opportunities)
        return openList
    }

    /// What the current selection removes, as the dry run says; nil until it answers.
    var removal: BookOutcome? {
        guard estimateStatus == .exact else { return nil }
        return estimate?.book
    }

    /// Whether `target` leads to the opened file: by name, a link or a hard link (НФТ-1).
    func isSource(_ target: URL) -> Bool { source.isSameFile(as: target) }

    // MARK: Save

    /// nil: nothing says the workbook may not open.
    func openingWarning(language: ReportLanguage) -> OpeningWarning? {
        OpeningWarning(
            opening, localizer: Localizer(language: language), redaction: Redaction(profile: .interface, key: nil))
    }

    /// "Save a copy…": the sheet first, if the selection needs confirmations or there is a notice; then the panel.
    /// A sheet with a notice only is `.confirming([])`.
    public func requestSave() {
        requestSave(granted: [])
    }

    /// The same with the consent the user has just given on the screen (the simple view). The sheet is skipped only
    /// when `given` covers everything this selection needs now and the notice about opening has been read;
    /// otherwise it asks for the whole list. What the selection does not need is not taken along.
    public func requestSave(granted given: Set<WriteConfirmation>, openingAcknowledged: Bool = false) {
        guard !isShutDown, canSave else { return }
        notice = nil
        granted = []  // what was ticked before is not valid for this selection
        let required = requiredConfirmations
        if Set(required).isSubset(of: given), opening.isEmpty || openingAcknowledged {
            chooseTarget(required: required)
        } else {
            phase = .confirming(required)
        }
    }

    /// The user ticked every confirmation of the sheet. Anything missing keeps the sheet.
    public func confirm(_ granted: Set<WriteConfirmation>) {
        guard !isShutDown, case .confirming(let required) = phase, Set(required).isSubset(of: granted) else {
            return
        }
        chooseTarget(required: required)
    }

    /// The only way to the panel. The caller has checked that the user gave all of `required`: exactly that is
    /// granted, for one write.
    private func chooseTarget(required: [WriteConfirmation]) {
        granted = Set(required)
        phase = .choosingTarget
    }

    /// The items of the sheet that get "Do not do this": those a selected operation asks for. Not what the workbook
    /// asks itself (a signature), nor what only Execution named: the plan cannot tell whose that is.
    var droppable: Set<WriteConfirmation> {
        guard !isShutDown, case .confirming(let asked) = phase, let proposal else { return [] }
        let chosen = proposal.opportunities.filter { selection.contains($0.id) }
        return Set(asked)
            .intersection(chosen.flatMap(\.confirmations))
            .subtracting(proposal.confirmations + [.signedPackage])
    }

    /// "Do not do this" in the sheet: the selected operations that need `confirmation` leave the selection, and the
    /// sheet asks for the rest. Only what is `droppable` can go.
    public func drop(_ confirmation: WriteConfirmation) {
        guard droppable.contains(confirmation), case .confirming(let asked) = phase, let proposal else { return }
        let refused = proposal.opportunities.filter { $0.confirmations.contains(confirmation) }.map(\.id)
        // what only Execution named stays in the list: the plan cannot tell whose it is
        let unexplained = Set(asked).subtracting(requiredConfirmations)
        // links that do not go anyway leave too: with the figures gone the sheet would start to ask about them
        setSelection(writeSelection.subtracting(refused))
        guard !selection.isEmpty || repaired != nil else {
            backToPlan()
            return
        }
        let rest = unexplained.union(requiredConfirmations).sorted()
        if rest.isEmpty, opening.isEmpty {
            chooseTarget(required: rest)
        } else {
            phase = .confirming(rest)
        }
    }

    /// The URL of the save panel. The model refuses what Execution would refuse, to say it plainly; the write
    /// goes through `OptimizationService.execute` only.
    /// `facts` are what the caller already asked the disk off the main actor (`CopyTarget.facts(of:)`); without
    /// them the model asks on the spot.
    public func save(to target: URL, facts: CopyTarget.TargetFacts? = nil) {
        guard !isShutDown, case .choosingTarget = phase else { return }
        let real =
            facts?.realExtension ?? target.resolvingSymlinksInPath().pathExtension.lowercased()
        if real != source.copyExtension {
            phase = .failed(.targetExtension)
            return
        }
        if facts?.isSource ?? source.isSameFile(as: target) {
            phase = .failed(.targetIsSource)
            return
        }
        write(to: target)
    }

    public func cancelWrite() {
        guard case .writing(let progress) = phase, progress.phase != .committing else { return }
        writeTask?.cancel()
    }

    /// For the end of the program: stops a write that can still be stopped and returns when the write is over
    /// and its temporary file is gone. A write already in the commit is not stopped; it is short and atomic, so
    /// this waits for it (design 2.2, 4.2). Without a write it returns at once.
    func cancelWriteAndWait() async {
        guard let task = writeTask, isWriting else { return }
        cancelWrite()
        await task.value
    }

    /// Back from the sheet, the panel, a result or an error. The selection stays.
    public func backToPlan() {
        if repaired != nil, let onRepairAgain {
            switch phase {
            case .result, .failed(.repairedFileGone): return onRepairAgain()
            default: break
            }
        }
        switch phase {
        case .confirming, .choosingTarget, .result, .nothingToOptimize, .failed:
            guard !isShutDown else { return }
            granted = []
            phase = .plan
            dropNotOffered()
        case .loading, .unavailable, .plan, .writing:
            break
        }
    }

    /// After an error: the plan again, without the operations of `ids`. The caller starts the save; it needs a
    /// consent of its own.
    public func retry(without ids: Set<OpportunityID>) {
        guard !isShutDown, case .failed = phase else { return }
        backToPlan()
        setSelection(selection.subtracting(operations(ids)))
    }

    /// Back to a choice the user made before, such as after a retry that brought no copy. Says nothing, so a notice
    /// stays; what cannot be selected any more is left out.
    func reselect(_ ids: Set<OpportunityID>) {
        guard !isShutDown, case .plan = phase else { return }
        setSelection(ids.filter(isSelectable))
    }

    public func dismissNotice() {
        notice = nil
    }

    /// A file came into the window: during a write it is not taken (design 2.7 §3.5).
    func noteFileWhileWriting() {
        notice = .waitForWrite
    }

    /// A new file, a cancelled analysis or a closed window: nothing the model started goes on.
    func shutDown() {
        guard !isShutDown else { return }
        isShutDown = true
        phase = .loading  // a held reference (an open panel, a sheet) sees nothing to save any more
        writtenPlan = nil
        granted = []
        generation += 1
        writeRun += 1
        prepareTask?.cancel()
        estimateTask?.cancel()
        writeTask?.cancel()
        openList?.close()
        openList = nil
        let service = service
        Task { await service.cancel() }
    }

    // MARK: Background chain

    private func prepare() async {
        let offered = await service.proposals()
        guard !Task.isCancelled, !isShutDown else { return }
        proposal = offered
        counts = OptimizationCounts.counts(of: offered.opportunities, sheets: analyzed.sheets)
        reasons = OptimizationCounts.reasons(in: analyzed.findings, sheets: analyzed.sheets)
        // nothing to offer is no obstacle to saving a corrected workbook
        guard offered.canWrite || repaired != nil && offered.blockers.isEmpty && offered.problem == nil else {
            phase = .unavailable(Self.reason(for: offered))
            return
        }
        selection = offered.defaultSelection
        nameTicks = Set(NameOptimizer.groupsTickedByDefault).intersection(offeredNameGroups)
        heuristic = offered.heuristic
        phase = .plan

        do throws(ExecutionError) {
            let report = try await service.verifySource()
            guard !Task.isCancelled, !isShutDown else { return }
            let damaged = (report.damaged + report.unverified).sorted()
            if !damaged.isEmpty {
                integrity = .damaged(damaged)
                return
            }
            integrity = .sound
        } catch {
            guard !Task.isCancelled, !isShutDown, error != .cancelled else { return }
            integrity = .unknown
        }

        // a click during the check has asked already and waits for this chain
        if estimateTask == nil { startFigures(debounced: false) }
    }

    private static func reason(for offered: PlanProposal) -> OptimizeUnavailable {
        if !offered.blockers.isEmpty { return .blocked(offered.blockers) }
        if let problem = offered.problem { return .planProblem(problem) }
        return .nothingOffered(failedModules: offered.failedModules)
    }

    /// The selection changed: the figure becomes rough at once, the stream of the new one follows. With
    /// `debounced`, after a quiet moment: fast clicks do not each walk the file (design 2.7 §4.1).
    private func startFigures(debounced: Bool) {
        estimateTask?.cancel()
        generation += 1
        let run = generation
        let wanted = selection
        estimate = nil
        selected = nil
        estimateStatus = .refining
        let wait = debounced ? debounce : .zero
        estimateTask = Task { [weak self, service] in
            let figure = await service.heuristic(selection: wanted)
            self?.apply(heuristic: figure, run: run)
            if wait > .zero { try? await Task.sleep(for: wait) }
            await self?.prepareTask?.value
            guard !Task.isCancelled, self?.generation == run else { return }
            guard self?.mayEstimate == true else {
                self?.giveUp(run)
                return
            }
            // a write holds the stream back and lets it go on: nothing is asked again after it
            for await figures in await service.figures(for: wanted) {
                self?.apply(figures, run: run, wanted: wanted)
            }
        }
    }

    /// Nothing is going to answer (the source turned out damaged): the figures stop being "refining".
    private func giveUp(_ run: Int) {
        guard run == generation, !isShutDown else { return }
        estimateStatus = .unavailable
    }

    private var mayEstimate: Bool {
        if case .damaged = integrity { false } else { !isShutDown }
    }

    /// What the dry run found useless leaves the selection, but only while the plan is on the screen: under a sheet,
    /// a panel or a write the selection stays as the user left it.
    private func dropNotOffered() {
        guard case .plan = phase, !isShutDown, !selection.isDisjoint(with: notOffered) else { return }
        selection.subtract(notOffered)
        startFigures(debounced: false)
    }

    private func apply(heuristic figure: HeuristicEstimate, run: Int) {
        guard run == generation, !isShutDown else { return }
        heuristic = figure
    }

    private func apply(_ figures: PlanFigures, run: Int, wanted: Set<OpportunityID>) {
        // a late element of an older stream: the generation and the selection must both agree
        guard run == generation, !isShutDown, wanted == selection, figures.selection == wanted else { return }
        if let answer = figures.estimate, Set(answer.selected) != wanted { return }
        // a measured figure is never replaced by a guess
        separate.merge(figures.separate) { old, new in old.isMeasured && !new.isMeasured ? old : new }
        selected = figures.selected
        gross = figures.gross
        estimate = figures.estimate
        if figures.failed {
            estimateStatus = .unavailable
        } else {
            estimateStatus = figures.estimate != nil || wanted.isEmpty ? .exact : .refining
        }
        dropNotOffered()
    }

    // MARK: Write

    private func write(to target: URL) {
        let chosen = writeSelection
        let confirmed = granted
        granted = []  // a consent is for one write, however it ends
        writtenPlan = planInput(source: PlanSource(name: "", size: nil))
        writeRun += 1
        let run = writeRun
        phase = .writing(WriteProgress(phase: .verifyingSource, done: 0, total: 0))
        // the callback comes from the tasks of the writer; the stream brings the events to the main actor
        let (events, continuation) = AsyncStream.makeStream(of: WriteProgress.self)
        let reader = Task { [weak self] in
            for await event in events { self?.receive(event, of: run) }
        }
        writeTask = QuitGuard.shared.guarded(owner: self) { [weak self, service] in
            let outcome: Result<ExecutionReport, ExecutionError>
            var isGone = false
            do throws(ExecutionError) {
                outcome = .success(
                    try await service.execute(chosen, granted: confirmed, to: target) { phase, done, total in
                        continuation.yield(WriteProgress(phase: phase, done: done, total: total))
                    })
            } catch {
                outcome = .failure(error)
                isGone = await service.isRepairedFileGone()
            }
            continuation.finish()
            await reader.value
            self?.finishWrite(outcome, isGone: isGone, of: run)
        }
    }

    private func markDamagedByExecution() {
        if case .damaged = integrity { return }
        integrity = .damaged([])
    }

    private func receive(_ event: WriteProgress, of run: Int) {
        guard run == writeRun, case .writing = phase else { return }
        phase = .writing(event)
    }

    private func finishWrite(
        _ outcome: Result<ExecutionReport, ExecutionError>, isGone: Bool, of run: Int
    ) {
        guard run == writeRun, !isShutDown else { return }
        switch outcome {
        case .success(let report):
            cleanup = Cleanup(
                report, of: proposal?.opportunities ?? [], sheets: analyzed.sheets,
                findings: proposal?.findings ?? [])
            phase = .result(report)
            onSaved?()
        case .failure(.nothingToGain(let report)):
            phase = .nothingToOptimize(report)
        case .failure(.cancelled):
            notice = .writeCancelled
            phase = .plan
            dropNotOffered()
        case .failure(.confirmationMissing(let missing)):
            // out of step with the plan (a program error): the sheet asks for everything the selection needs
            // and for what Execution named, so that what was ticked is never lost to a loop of sheets
            granted = []
            phase = .confirming(Set(requiredConfirmations).union(missing).sorted())
        case .failure(.blocked(let blockers)):
            // Execution found the damage the check of the source could not: the plan is Blocked, not retried
            if blockers.contains(.crcMismatchInSource) { markDamagedByExecution() }
            phase = .failed(.execution(.blocked(blockers)))
        case .failure(let error):
            // "the original file changed" would be about the workbook of the person
            let isAboutSource =
                ExecutionFailurePresenter(language: .en).presentation(error: error).action == .reopenSource
            phase = .failed(isGone && isAboutSource ? .repairedFileGone : .execution(error))
        }
    }
}
