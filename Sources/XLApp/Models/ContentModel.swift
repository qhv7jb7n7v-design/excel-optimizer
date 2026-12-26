import Foundation
import Observation
import XLCore

/// The repair of the workbook on the screen (design 7.2, section 3): the list, the ticks, the names of the sheets and
/// the corrected temporary file. What follows it, an ordinary optimization, is made of `book`.
@MainActor @Observable
public final class ContentModel {
    public private(set) var state: RepairState = .listing
    public private(set) var answers = RepairAnswers()
    /// Of the list, with what is typed; the list itself is read again only before a repair.
    public private(set) var questions: [RepairQuestion] = []
    public private(set) var wasCancelled = false
    /// The checkboxes whose tick a new name took away; until they are ticked again.
    public private(set) var revised: Set<ConsentKind> = []
    /// Where to look after a repair that did not begin; until the next answer.
    public private(set) var attention: RepairAttention?
    /// The corrected workbook, kept until other answers are repaired or the file is given back.
    public private(set) var book: RepairedBook?

    /// Of this repair, for the window that opened it.
    let id = UUID()
    public let isSigned: Bool
    /// The workbook opens as it is: the person may do without all of this.
    public let isOptional: Bool
    @ObservationIgnored private let expected: ContentMode
    /// The workbook has formulas of Google Sheets that this repair leaves alone.
    @ObservationIgnored private let leavesGoogle: Bool
    /// The corrected workbook that takes the place of the one before; nil: that one is gone, another is being made.
    @ObservationIgnored var onBook: (@MainActor (RepairedBook?) -> Void)?
    @ObservationIgnored private let repairing: any ContentRepairing
    @ObservationIgnored private let hasMacros: Bool
    /// The first suggestions: a name put back to its suggestion is no answer.
    @ObservationIgnored private var suggested: [SheetKey: String] = [:]
    /// The names the core did not take though `SheetNameRule` did.
    @ObservationIgnored private var refused: [SheetKey: (name: String, problem: SheetNameProblem)] = [:]
    /// The fixes of the questions with a field: the only ones to make anew with every letter typed.
    @ObservationIgnored private var named: [ContentFix] = []
    /// The answers that the list on the screen, and the corrected file, are for.
    @ObservationIgnored private var listedAnswers = ContentAnswers()
    @ObservationIgnored private var bookAnswers: ContentAnswers?
    /// Changes with every start and end: what an older task brings is dropped.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var isShutDown = false
    /// The last one started; the next begins after it, so the session never does two things at once. Tests wait for it.
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    public init(
        repairing: any ContentRepairing, hasMacros: Bool, isSigned: Bool, isOptional: Bool = false,
        expected: ContentMode = .repair, leavesGoogle: Bool = false
    ) {
        self.isOptional = isOptional
        self.leavesGoogle = leavesGoogle
        self.expected = expected
        self.repairing = repairing
        self.hasMacros = hasMacros
        self.isSigned = isSigned
        QuitGuard.shared.register(self)
        list()
    }

    deinit {
        guard !isShutDown else { return }
        task?.cancel()
        let (task, repairing) = (task, repairing)
        Task {
            await task?.value
            await repairing.discard()
        }
    }

    // MARK: What the screen asks

    /// Every checkbox is ticked and every name may be used. The core checks the same once more.
    public var canRepair: Bool {
        guard !isShutDown, case .choosing = state, !questions.isEmpty else { return false }
        return answers.accepted.isSuperset(of: questions.map(\.kind)) && (!isSigned || answers.signatureAccepted)
            && questions.allSatisfy { $0.names.allSatisfy { $0.problem == nil } }
    }

    public var isWorking: Bool {
        if case .working = state { true } else { false }
    }

    /// Another workbook would take the ticks and the typed names away. Not after the repair: they have done their work.
    var hasAnswersToLose: Bool {
        switch state {
        case .choosing, .blocked, .failed: answers != RepairAnswers()
        case .listing, .working, .repaired: false
        }
    }

    public func input(fileName: String, causes: [RepairCause]) -> RepairInput {
        RepairInput(
            fileName: fileName, state: state, answers: answers, causes: causes, questions: questions,
            isSigned: isSigned, wasCancelled: wasCancelled, revised: revised, attention: attention,
            isOptional: isOptional, expected: expected, leavesGoogle: leavesGoogle)
    }

    /// Whose words speak of it.
    var mode: ContentMode { input(fileName: "", causes: []).mode }

    /// There is something to offer for a workbook that opens as it is. If a formula of it cannot be replaced, or
    /// nothing has to be, the ordinary way is all there is, and "Problems" says the rest.
    var isOffered: Bool {
        if case .choosing = state { isOptional } else { false }
    }

    /// What the ordinary step "Findings" and "Problems" say of the replacements a person may do without.
    var offer: Offer? {
        guard isOptional else { return nil }
        return switch state {
        case .listing: .checking
        case .choosing: .open
        case .blocked: .impossible
        case .working, .repaired, .failed: nil
        }
    }

    /// `checking`: the list is still being made, and may turn out empty.
    enum Offer { case checking, open, impossible }

    // MARK: Answers

    /// `.saveList` changes nothing here: it needs a panel, which the window has.
    public func perform(_ action: RepairAction) {
        guard !isShutDown, case .choosing = state else { return }
        switch action {
        case .accept(let kind, let isOn):
            guard questions.contains(where: { $0.kind == kind }) else { return }
            if isOn {
                answers.accepted.insert(kind)
                revised.remove(kind)
            } else {
                answers.accepted.remove(kind)
            }
        case .acceptSignature(let isOn): answers.signatureAccepted = isSigned && isOn
        case .rename(let sheet, let name):
            guard let first = suggested[sheet] else { return }
            answers.sheetNames[sheet] = name == first ? nil : name
            renameInQuestions()
        case .saveList: return
        }
        wasCancelled = false
        attention = nil
    }

    // MARK: The repair

    /// "Repair the Workbook". Answers that are repaired already are not repaired twice.
    public func repair() {
        guard canRepair, case .choosing(let proposal) = state else { return }
        let wanted = ContentAnswers(sheetNames: answers.sheetNames)
        wasCancelled = false
        attention = nil
        if let book, bookAnswers == wanted {
            state = .repaired(proposal, book.report)
            return
        }
        // the session makes another file in place of this one
        book = nil
        bookAnswers = nil
        onBook?(nil)
        state = .working(proposal, RepairProgress(phase: .fixing, fraction: 0))
        start { model, run in await model.repair(proposal, wanted, run: run) }
    }

    /// Stops the repair: the ticks stay. Stops the making of the list too, but then there is nothing to go back to and
    /// the window leaves the workbook.
    public func cancel() {
        switch state {
        case .working(let proposal, _):
            task?.cancel()
            run += 1
            wasCancelled = true
            state = .choosing(proposal)
        case .listing: task?.cancel()
        case .choosing, .blocked, .repaired, .failed: break
        }
    }

    /// From an error or from the steps after the repair, to the checkboxes as they were.
    public func back() {
        guard !isShutDown else { return }
        switch state {
        case .repaired(let proposal, _), .failed(let proposal?, _): state = .choosing(proposal)
        case .listing, .choosing, .blocked, .working, .failed(nil, _): break
        }
    }

    /// The corrected file is gone. Back to the checkboxes as they were; the same answers make another one.
    func repairAgain() {
        guard !isShutDown, case .repaired = state else { return }
        book = nil
        bookAnswers = nil
        back()
    }

    /// The copy is saved: the temporary file goes, the list of changes stays on the screen.
    public func releaseFile() {
        guard !isShutDown, !isWorking else { return }
        book = nil
        bookAnswers = nil
        discard()
    }

    /// Another workbook, a closed window: nothing goes on and no temporary file is left.
    public func shutDown() {
        guard !isShutDown else { return }
        isShutDown = true
        run += 1
        book = nil
        task?.cancel()
        discard()
    }

    /// For the end of the program: when this returns, the temporary file is gone.
    public func shutDownAndWait() async {
        shutDown()
        await task?.value
    }

    // MARK: Work

    /// `work` runs after what was started before it. The end of the program waits for it.
    private func start(_ work: @escaping @MainActor (ContentModel, Int) async -> Void) {
        run += 1
        let run = run
        let previous = task
        task = QuitGuard.shared.guarded(owner: self, cleans: true) { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.run == run else { return }
            await work(self, run)
        }
    }

    private func discard() {
        let previous = task
        let repairing = repairing
        task = QuitGuard.shared.guarded(owner: self, cleans: true) {
            await previous?.value
            await repairing.discard()
        }
    }

    private func list() {
        start { model, run in
            let outcome = await model.read(ContentAnswers())
            guard model.run == run else { return }
            switch outcome {
            case .failure(.notRepairable(let leftovers)):
                model.state = .blocked(ContentProposal(fixes: [], leftovers: leftovers))
            case .failure(.cancelled): break
            case .failure(let error): model.state = .failed(nil, error)
            case .success(let proposal):
                let made = await model.makeQuestions(proposal, isFirst: true)
                guard model.run == run else { return }
                model.show(proposal, made, listedFor: ContentAnswers())
            }
        }
    }

    private func read(_ answers: ContentAnswers) async -> Result<ContentProposal, ContentError> {
        let repairing = repairing
        do throws(ContentError) { return .success(try await repairing.proposal(answers)) } catch {
            return .failure(error)
        }
    }

    /// The list is on the screen, or it says why there is no repair.
    private func show(
        _ proposal: ContentProposal, _ made: Result<Made, ContentError>, listedFor answers: ContentAnswers
    ) {
        listedAnswers = answers
        switch made {
        case .success(let made):
            questions = made.questions
            named = made.named
            if let first = made.suggested { suggested = first }
        case .failure(let error):
            questions = []
            named = []
            state = .failed(nil, error)
            return
        }
        if !proposal.leftovers.isEmpty || proposal.hasTooManyEdits {
            state = .blocked(proposal)
        } else if proposal.fixes.isEmpty {
            state = .failed(nil, .nothingToFix)
        } else {
            state = .choosing(proposal)
        }
    }

    private func repair(_ shown: ContentProposal, _ wanted: ContentAnswers, run: Int) async {
        var proposal = shown
        if wanted != listedAnswers {
            // another name of a sheet: the consent was to what the list said, so it must still say it
            switch await read(wanted) {
            case .failure(let error): return finish(.failure(error), shown, wanted, run: run)
            case .success(let new): proposal = new
            }
            guard self.run == run else { return }
            // the other name is to blame: the way back is to the list as it was
            if !proposal.leftovers.isEmpty {
                return finish(.failure(.notRepairable(proposal.leftovers)), shown, wanted, run: run)
            }
            if proposal.hasTooManyEdits {
                return finish(.failure(.tooManyEdits(proposal.editCount)), shown, wanted, run: run)
            }
            let made = await makeQuestions(proposal, before: questions)
            guard self.run == run else { return }
            show(proposal, made, listedFor: wanted)
            guard case .choosing = state else { return }
            if case .success(let made) = made {
                revised = Set(made.questions.map(\.kind)).subtracting(made.unchanged)
                answers.accepted.formIntersection(made.unchanged)
            }
            guard canRepair else {
                attention = questions.first { revised.contains($0.kind) }.map { .question($0.kind) }
                return
            }
            state = .working(proposal, RepairProgress(phase: .fixing, fraction: 0))
        }
        let accepted = answers.accepted.intersection(questions.map(\.kind))
        let (events, continuation) = AsyncStream.makeStream(of: RepairProgress.self)
        let reader = Task { [weak self] in
            for await event in events { self?.receive(event, run: run) }
        }
        let outcome: Result<RepairedBook, ContentError>
        do throws(ContentError) {
            outcome = .success(
                try await repairing.repair(
                    wanted, accepted: accepted, granted: isSigned ? [.signedPackage] : [],
                    progress: StreamedProgress(continuation: continuation)))
        } catch {
            outcome = .failure(error)
        }
        continuation.finish()
        await reader.value
        if self.run != run, !isShutDown, case .success = outcome {
            // cancelled when the file was ready: nobody will ask for it. The next work waits for this task.
            await repairing.discard()
            return
        }
        finish(outcome, proposal, wanted, run: run)
    }

    private func receive(_ event: RepairProgress, run: Int) {
        guard self.run == run, case .working(let proposal, let shown) = state, event.fraction >= shown.fraction else {
            return
        }
        state = .working(proposal, event)
    }

    private func finish(
        _ outcome: Result<RepairedBook, ContentError>, _ proposal: ContentProposal, _ wanted: ContentAnswers, run: Int
    ) {
        guard self.run == run, !isShutDown else { return }
        switch outcome {
        case .success(let made):
            book = made
            bookAnswers = wanted
            onBook?(made)
            state = .repaired(proposal, made.report)
        case .failure(.cancelled):
            wasCancelled = true
            state = .choosing(proposal)
        case .failure(.invalidSheetName(let sheet, let problem)) where suggested[sheet] != nil:
            // the person can put it right, at the field
            refused[sheet] = (answers.sheetNames[sheet] ?? suggested[sheet] ?? "", problem)
            renameInQuestions()
            attention = .name(sheet)
            state = .choosing(proposal)
        case .failure(let error): state = .failed(proposal, error)
        }
    }

    // MARK: Questions

    /// What the list gives the screen.
    private struct Made: Sendable {
        let questions: [RepairQuestion]
        let named: [ContentFix]
        /// Of the first list only.
        let suggested: [SheetKey: String]?
        /// The checkboxes that say what they said before.
        let unchanged: Set<ConsentKind>
    }

    /// The names in the fields. A list made for other names suggests those: the field keeps what the person sees in it.
    private struct Fields: Sendable {
        var typed: [SheetKey: String]
        let refused: [SheetKey: (name: String, problem: SheetNameProblem)]
        let hasMacros: Bool

        func questions(_ fixes: [ContentFix]) throws(ContentError) -> [RepairQuestion] {
            try ContentQuestions.questions(fixes, typed: typed, hasMacros: hasMacros).map { question in
                guard !question.names.isEmpty else { return question }
                return RepairQuestion(
                    kind: question.kind, changes: question.changes,
                    names: question.names.map { name in
                        guard name.problem == nil, let refusal = refused[name.sheet], refusal.name == name.typed else {
                            return name
                        }
                        return RepairSheetName(
                            sheet: name.sheet, oldName: name.oldName, typed: name.typed, problem: refusal.problem)
                    }, additions: question.additions)
            }
        }
    }

    private var fields: Fields {
        Fields(
            typed: suggested.merging(answers.sheetNames) { _, answer in answer }, refused: refused,
            hasMacros: hasMacros)
    }

    private func makeQuestions(
        _ proposal: ContentProposal, isFirst: Bool = false, before: [RepairQuestion] = []
    ) async -> Result<Made, ContentError> {
        await Self.make(proposal, fields, isFirst: isFirst, before: before)
    }

    /// Not on the main actor: a list may have half a million fixes, which are seconds.
    @concurrent private nonisolated static func make(
        _ proposal: ContentProposal, _ fields: Fields, isFirst: Bool, before: [RepairQuestion]
    ) async -> Result<Made, ContentError> {
        do throws(ContentError) {
            let first = isFirst ? suggestions(proposal) : nil
            var fields = fields
            if let first { fields.typed = first }
            let questions = try fields.questions(proposal.fixes)
            let kinds = Set(questions.filter { !$0.names.isEmpty }.map(\.kind))
            return .success(
                Made(
                    questions: questions,
                    named: kinds.isEmpty
                        ? []
                        : proposal.fixes.filter { $0.kind.consent(for: $0.loss).map(kinds.contains) == true },
                    suggested: first, unchanged: Set(questions.filter(before.contains).map(\.kind))))
        } catch {
            return .failure(error)
        }
    }

    /// A name was typed, or refused by the core.
    private func renameInQuestions() {
        guard let made = try? fields.questions(named) else { return }
        questions = questions.map { old in made.first { $0.kind == old.kind } ?? old }
    }

    private nonisolated static func suggestions(_ proposal: ContentProposal) -> [SheetKey: String] {
        var names: [SheetKey: String] = [:]
        for fix in proposal.fixes {
            if case .sheetName(let sheet, let suggested, _)? = fix.input { names[sheet] = suggested }
        }
        return names
    }
}

private struct StreamedProgress: RepairProgressReceiver {
    let continuation: AsyncStream<RepairProgress>.Continuation

    func report(_ progress: RepairProgress) { continuation.yield(progress) }
}
