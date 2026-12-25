import Foundation
import Synchronization
import Testing
import XLCore
import XLReport

@testable import XLApp

// The steps of the simple view (card 1.1-03) over the real session and model; only the end of a write is made up.

/// What reached `execute`, and how the writes end: by `errors` in turn (nil: for real), then for real. A closed `gate` holds a write.
private final class WriteScript: Sendable {
    struct Entry: Equatable {
        let selection: Set<OpportunityID>
        let granted: Set<WriteConfirmation>
    }
    private let state: Mutex<(entries: [Entry], errors: [ExecutionError?])>
    let gate: Latch?

    init(_ errors: [ExecutionError?] = [], gate: Latch? = nil) {
        state = Mutex(([], errors))
        self.gate = gate
    }

    var entries: [Entry] { state.withLock { $0.entries } }

    fileprivate func note(_ entry: Entry) -> ExecutionError? {
        state.withLock {
            $0.entries.append(entry)
            return $0.errors.isEmpty ? nil : $0.errors.removeFirst()
        }
    }
}

private struct SimpleFlowService: OptimizationService {
    let inner: any OptimizationService
    let script: WriteScript

    func proposals() async -> PlanProposal { await inner.proposals() }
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
        let error = script.note(.init(selection: selection, granted: granted))
        await script.gate?.wait()
        if let error { throw error }
        return try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
}

private enum Stage: Equatable {
    case loading, plan, choosing, writing, result, nothing, failed, unavailable
    case confirming([WriteConfirmation])
}

extension OptimizationModel {
    fileprivate var at: Stage {
        switch phase {
        case .loading: .loading
        case .unavailable: .unavailable
        case .plan: .plan
        case .confirming(let required): .confirming(required)
        case .choosingTarget: .choosing
        case .writing: .writing
        case .result: .result
        case .nothingToOptimize: .nothing
        case .failed: .failed
        }
    }
}

private let printerBook = "META-001/pos_printer_settings.xlsx"
private let signedBook = "META-001/pos_printer_settings_signed.xlsx"
private let namesBook = "NAME-001/pos_groups_all.xlsx"
private let wontOpenBook = "GSHEET-001/pos_wont_open.xlsx"

private let compression = OpportunityID(rawValue: "PKG-001")
private let broken = OpportunityID(rawValue: "NAME-001.broken")
private let ordinary = OpportunityID(rawValue: "NAME-001.ordinary")

private let l2 = ExecutionError.semanticsChanged(
    L2Report(
        sheetsChecked: 1,
        differences: [L2Difference(part: PartName(rawValue: "xl/worksheets/sheet1.xml"), check: .content, row: 5)]))
private let l1 = ExecutionError.validationFailed(
    L1Report(failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 3, duration: Fixed1(rounding: 0)))
private let l1OfTheSource = ExecutionError.validationFailed(
    L1Report(
        failures: [L1Failure(.sourceUnchanged, .digestDiffers)], partsChecked: 3, duration: Fixed1(rounding: 0)))

/// A book on the screen of the simple view. The plan is made by hand: which questions there are is not decided here.
@MainActor
private struct Bench {
    let folder: Workfolder
    let session: AnalysisSession
    let model: OptimizationModel
    let script: WriteScript
    let flow: SimpleFlow

    init(_ fixture: String, _ script: WriteScript = WriteScript(), reading: Duration = .zero) async throws {
        self.script = script
        flow = SimpleFlow(reading: reading)
        folder = try Workfolder()
        let (session, found) = await openedSession(try folder.copy(fixture)) {
            SimpleFlowService(inner: $0, script: script)
        }
        self.session = session
        model = try #require(found)
        await model.settle()
    }

    /// A question about `ids` with the consents that these operations need.
    func question(_ id: String, _ kind: SimpleQuestion.Kind, _ ids: Set<OpportunityID>) throws -> SimpleQuestion {
        let operations = model.proposal?.opportunities.filter { ids.contains($0.id) } ?? []
        try #require(operations.count == ids.count && !ids.isEmpty)
        return SimpleQuestion(
            id: id, kind: kind, opportunities: ids, grants: Set(operations.flatMap(\.confirmations)),
            savedBytes: nil, isRequired: false, fixesOpening: false)
    }

    func printer() throws -> SimpleQuestion {
        let ids = model.proposal?.opportunities.filter { $0.confirmations.contains(.printerSettingsReset) }.map(\.id)
        return try question("printer", .printer, Set(ids ?? []))
    }

    func plan(_ questions: [SimpleQuestion]) -> SimplePlan {
        SimplePlan(automatic: [compression], questions: questions, advancedOnly: [], advancedOnlyBytes: 0)
    }

    func step(_ plan: SimplePlan) -> SimpleStep { flow.step(plan: plan, model: model) }
    func perform(_ action: SimpleAction, _ plan: SimplePlan) {
        flow.perform(action, plan: plan, session: session)
    }

    /// The user chose a place; the write runs to its end.
    func write(_ plan: SimplePlan, to name: String = "copy.xlsx") async {
        model.save(to: folder.url.appending(path: name))
        flow.phaseChanged(plan: plan, model: model)
        await model.writeTask?.value
        flow.phaseChanged(plan: plan, model: model)
    }
}

private let signature = SimpleQuestion(
    id: "signature", kind: .signature, opportunities: [], grants: [.signedPackage], savedBytes: nil,
    isRequired: true, fixesOpening: false)

@MainActor
@Suite struct SimpleFlowTests {
    // MARK: Steps

    @Test func theWholeWayWithAPermission() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        #expect(bench.step(plan) == .found)
        bench.perform(.next, plan)
        #expect(bench.step(plan) == .permissions)
        #expect(bench.flow.ticked(plan: plan, model: bench.model).isEmpty)

        bench.flow.toggle(printer, model: bench.model)
        #expect(bench.flow.ticked(plan: plan, model: bench.model) == ["printer"])
        #expect(bench.model.selection.isSuperset(of: printer.opportunities))
        bench.flow.toggle(printer, model: bench.model)
        #expect(bench.model.selection.isDisjoint(with: printer.opportunities))
        bench.flow.toggle(printer, model: bench.model)

        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
        #expect(bench.step(plan) == .permissions, "the panel is over the same step")
        await bench.write(plan)
        #expect(bench.model.at == .result)
        #expect(bench.step(plan) == .copy)
        #expect(bench.script.entries.map(\.granted) == [[.printerSettingsReset]])

        bench.perform(.back, plan)
        #expect(bench.model.at == .result, "no way back from a saved copy")
        bench.perform(.anotherBook, plan)
        #expect(bench.session.isEmpty && bench.session.optimization == nil)
    }

    @Test func withoutQuestionsTheStepIsSkipped() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let plan = bench.plan([])
        bench.perform(.next, plan)
        #expect(bench.step(plan) == .found)
        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
        #expect(bench.step(plan) == .found)
        await bench.write(plan)
        #expect(bench.script.entries.map(\.granted) == [[]])
    }

    @Test func theStepsOfABookWithoutAPlan() async throws {
        let flow = SimpleFlow()
        #expect(flow.step(plan: nil, model: nil) == .found)
        #expect(!flow.showsSignatureHint(model: nil))

        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy(printerBook))
        let loading = try #require(found)
        if case .loading = loading.phase { #expect(flow.step(plan: nil, model: loading) == .found) }
        await loading.settle()

        // refused: a report without a model; "Back" and "Another workbook" are the same there
        for action: SimpleAction in [.back, .anotherBook] {
            session.open([AnalysisFixtures.url("F-01/neg_random.xlsx")])
            await session.task?.value
            try #require(session.result != nil && session.optimization == nil)
            flow.perform(action, plan: nil, session: session)
            #expect(session.isEmpty)
        }
    }

    /// ⌘S goes the way of the button: on the step 2 it leads to the questions, ticked or not.
    @Test func aSaveNeverPassesTheQuestionsBy() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.model.select(printer.opportunities, true)  // in the advanced view
        bench.perform(.save, plan)
        #expect(bench.model.at == .plan)
        #expect(bench.step(plan) == .permissions)
        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
    }

    @Test func backGoesOneStepAndThenClosesTheBook() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let plan = bench.plan([try bench.printer()])
        bench.perform(.next, plan)
        bench.perform(.back, plan)
        #expect(bench.step(plan) == .found && bench.session.result != nil)
        bench.perform(.back, plan)
        #expect(bench.session.isEmpty)
        #expect(bench.model.at == .loading, "the old model is over")
    }

    /// The questions of the advanced view went: the step 3 goes, and does not come back by itself.
    @Test func theStepGoesWithItsLastQuestion() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let plan = bench.plan([try bench.printer()])
        bench.perform(.next, plan)
        #expect(bench.step(bench.plan([])) == .found)
        #expect(bench.step(plan) == .permissions, "the way back from the advanced view is to the same step")
        bench.flow.phaseChanged(plan: bench.plan([]), model: bench.model)
        #expect(bench.step(plan) == .found)
    }

    // MARK: The signature

    @Test func withoutTheTickAtTheSignatureThereIsAHintAndNoWrite() async throws {
        let bench = try await Bench(signedBook)
        defer { bench.folder.remove() }
        let plan = bench.plan([signature])
        bench.perform(.next, plan)
        #expect(!bench.flow.showsSignatureHint(model: bench.model))
        for press in 1...2 {
            bench.perform(.save, plan)
            #expect(bench.model.at == .plan && bench.step(plan) == .permissions)
            #expect(bench.flow.showsSignatureHint(model: bench.model))
            #expect(bench.flow.signatureHints(model: bench.model) == press)
        }
        bench.flow.toggle(signature, model: bench.model)
        #expect(!bench.flow.showsSignatureHint(model: bench.model))
        #expect(bench.flow.isOn(signature, model: bench.model))
        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
        await bench.write(plan)
        #expect(bench.script.entries.map(\.granted) == [[.signedPackage]])
        #expect(!bench.flow.isOn(signature, model: bench.model), "the consent was for that copy")
    }

    @Test func nothingOutlivesTheBook() async throws {
        let bench = try await Bench(signedBook)
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([signature, printer])
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        bench.flow.toggle(signature, model: bench.model)
        bench.flow.toggle(printer, model: bench.model)

        bench.session.open([try bench.folder.copy("META-001/pos_printer_settings.xlsx")])
        await bench.session.task?.value
        let next = try #require(bench.session.optimization)
        // before anybody has told the flow about the new book
        #expect(bench.flow.step(plan: plan, model: next) == .found)
        #expect(bench.flow.ticked(plan: plan, model: next).isEmpty)
        #expect(!bench.flow.showsSignatureHint(model: next) && bench.flow.signatureHints(model: next) == 0)
        await next.settle()
        #expect(bench.flow.ticked(plan: plan, model: next).isEmpty)
    }

    // MARK: The consent

    /// The main test of the card. The consequences of removing broken names are all among those of removing ordinary
    /// ones. The user ticks the question about the ordinary names only; the broken ones got into the selection
    /// elsewhere, and the consent that was given must not pass for them.
    @Test func aConsentIsNotStretchedOverAnOperationNobodyWasAskedAbout() async throws {
        let bench = try await Bench(namesBook)
        defer { bench.folder.remove() }
        let names = try bench.question("names", .names, [ordinary])
        let other = try bench.question("adv.NAME-001.broken", .fromAdvanced, [broken])
        try #require(!other.grants.isEmpty && other.grants.isSubset(of: names.grants))
        bench.model.select([broken, ordinary], true)
        let required = bench.model.requiredConfirmations
        try #require(Set(required) == names.grants, "the kinds alone would let it pass")

        let partial = bench.plan([names])
        bench.perform(.next, partial)
        bench.perform(.save, partial)
        #expect(bench.model.at == .confirming(required))
        #expect(bench.step(partial) == .permissions, "the sheet is over the step")
        bench.model.backToPlan()

        // the same in the block of the advanced view: shown and ticked, so no sheet
        let whole = bench.plan([names, other])
        bench.perform(.save, whole)
        #expect(bench.model.at == .choosing)
        bench.model.backToPlan()

        // and without that operation the one question is enough
        bench.model.select([broken], false)
        bench.perform(.save, partial)
        #expect(bench.model.at == .choosing)
        #expect(bench.script.entries.isEmpty)
    }

    /// Two ticked questions, and the one an operation is in does not say all that this operation does.
    @Test func aQuestionThatDoesNotNameAConsequenceDoesNotGiveIt() async throws {
        let bench = try await Bench(namesBook)
        defer { bench.folder.remove() }
        let whole = try bench.question("adv.NAME-001.ordinary", .fromAdvanced, [ordinary])
        try #require(whole.grants == [.definedNameRemoval, .plainNameRemoval])
        let half = SimpleQuestion(
            id: whole.id, kind: whole.kind, opportunities: whole.opportunities, grants: [.plainNameRemoval],
            savedBytes: nil, isRequired: false, fixesOpening: false)
        bench.model.select([broken, ordinary], true)
        let plan = bench.plan([try bench.question("names", .names, [broken]), half])
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        #expect(bench.model.at == .confirming([.definedNameRemoval, .plainNameRemoval]))
    }

    /// Whatever is in the selection: no sheet means that every operation with a consequence is in a ticked question.
    @Test func everyMediumOperationIsCoveredOrTheSheetComes() async throws {
        let bench = try await Bench(namesBook)
        defer { bench.folder.remove() }
        let medium = bench.model.proposal?.opportunities.filter { !$0.confirmations.isEmpty }.map(\.id) ?? []
        try #require(medium.count > 1)
        for asked in medium {
            let plan = bench.plan([try bench.question("q", .names, [asked])])
            for selected in medium {
                bench.model.select(Set(medium), false)
                bench.model.select([asked, selected], true)
                await bench.model.settle()
                guard bench.model.writeSelection.isSuperset(of: [asked, selected]) else { continue }
                bench.perform(.next, plan)
                bench.perform(.save, plan)
                #expect((bench.model.at == .choosing) == (asked == selected), "\(asked) \(selected)")
                bench.model.backToPlan()
            }
        }
    }

    @Test func thePlansMistakeAboutTheSignatureEndsInTheSheet() async throws {
        let bench = try await Bench(signedBook)
        defer { bench.folder.remove() }
        bench.perform(.save, bench.plan([]))
        #expect(bench.model.at == .confirming([.signedPackage]))
    }

    /// "May not open in Excel" is said on the step 2: no sheet for it.
    @Test func theNoticeAboutOpeningIsRead() async throws {
        let bench = try await Bench(wontOpenBook)
        defer { bench.folder.remove() }
        try #require(bench.model.requiredConfirmations.isEmpty && bench.model.canSave)
        bench.perform(.save, bench.plan([]))
        #expect(bench.model.at == .choosing)
    }

    /// The panel belongs to the window, which asks by the phase: the flow brings no second one, and a cancelled
    /// panel leaves the step and the ticks.
    @Test func thePanelIsAskedForOnceAndItsCancelKeepsTheStep() async throws {
        let bench = try await Bench(printerBook)
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.perform(.next, plan)
        bench.flow.toggle(printer, model: bench.model)
        bench.perform(.save, plan)
        let panel = StubPanel([nil, bench.folder.url.appending(path: "copy.xlsx")])
        for request in 1...2 {
            await OptimizeFlow.chooseTarget(
                model: bench.model, target: bench.session.copyTarget, panel: panel, language: .en)
            #expect(panel.requests.count == request)
            if request == 1 {
                #expect(bench.model.at == .plan && bench.step(plan) == .permissions)
                #expect(bench.flow.ticked(plan: plan, model: bench.model) == ["printer"])
                bench.perform(.save, plan)
            }
        }
        await bench.model.writeTask?.value
        #expect(bench.model.at == .result)
    }

    // MARK: The write

    @Test func aCancelledWriteReturnsToTheStepWithTheTicks() async throws {
        let gate = Latch()
        let bench = try await Bench(signedBook, WriteScript([.cancelled], gate: gate))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([signature, printer])
        bench.perform(.next, plan)
        bench.flow.toggle(signature, model: bench.model)
        bench.flow.toggle(printer, model: bench.model)
        bench.perform(.save, plan)
        bench.model.save(to: bench.folder.url.appending(path: "copy.xlsx"))
        #expect(bench.step(plan) == .copy)
        for action: SimpleAction in [.back, .next, .save, .anotherBook, .retry(.packOnly), .chooseTargetAgain] {
            bench.perform(action, plan)
            #expect(bench.model.at == .writing, "\(action)")
        }
        #expect(bench.session.optimization === bench.model)
        bench.flow.toggle(signature, model: bench.model)
        bench.perform(.cancelWrite, plan)
        await gate.open()
        await bench.model.writeTask?.value

        #expect(bench.step(plan) == .permissions)
        #expect(bench.model.notice == .writeCancelled)
        #expect(bench.flow.ticked(plan: plan, model: bench.model) == ["signature", "printer"])
        bench.perform(.back, plan)
        #expect(bench.step(plan) == .found && bench.model.notice == nil)
    }

    @Test func aRetryLeavesTheSuspectOutAndGoesStraightToThePanel() async throws {
        let bench = try await Bench(signedBook, WriteScript([l2]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let suspect = try #require(printer.opportunities.first)
        let plan = bench.plan([signature, printer])
        let start = bench.model.selection
        bench.perform(.next, plan)
        bench.flow.toggle(signature, model: bench.model)
        bench.flow.toggle(printer, model: bench.model)
        bench.perform(.save, plan)
        await bench.write(plan)
        #expect(bench.model.at == .failed && bench.step(plan) == .copy)
        let way = try #require(bench.flow.retry(suspects: [suspect], model: bench.model))
        #expect(way == .without(suspect))
        #expect(bench.script.entries.count == 1, "nothing goes on by itself")

        bench.perform(.retry(way), plan)
        #expect(bench.model.at == .choosing, "the tick at the signature still stands")
        await bench.write(plan)
        #expect(bench.model.at == .result)
        #expect(bench.script.entries.last == .init(selection: start, granted: [.signedPackage]))
    }

    @Test func backFromAnErrorIsToTheStepBeforeTheWrite() async throws {
        let bench = try await Bench(printerBook, WriteScript([.io(errno: 5), l2]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.perform(.next, plan)
        bench.flow.toggle(printer, model: bench.model)
        for _ in 1...2 {
            bench.perform(.save, plan)
            await bench.write(plan)
            #expect(bench.step(plan) == .copy)
            bench.perform(.back, plan)
            #expect(bench.model.at == .plan && bench.step(plan) == .permissions)
            #expect(bench.flow.ticked(plan: plan, model: bench.model) == ["printer"])
        }
    }

    @Test func anotherPlaceAsksForThePanelAgainWithTheSameConsent() async throws {
        let bench = try await Bench(printerBook, WriteScript([.targetNotRegularFile]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.perform(.next, plan)
        bench.flow.toggle(printer, model: bench.model)
        bench.perform(.save, plan)
        await bench.write(plan)
        #expect(bench.flow.retry(suspects: [], model: bench.model) == nil)
        bench.perform(.chooseTargetAgain, plan)
        #expect(bench.model.at == .choosing)
        await bench.write(plan)
        #expect(bench.script.entries.map(\.granted) == [[.printerSettingsReset], [.printerSettingsReset]])
    }

    @Test func theFileIsOpenedAgain() async throws {
        let bench = try await Bench(printerBook, WriteScript([.sourceChanged]))
        defer { bench.folder.remove() }
        let plan = bench.plan([])
        bench.perform(.save, plan)
        await bench.write(plan)
        bench.perform(.reopen, plan)
        await bench.session.task?.value
        let next = try #require(bench.session.optimization)
        #expect(next !== bench.model)
        #expect(bench.flow.step(plan: plan, model: next) == .found)
        await next.settle()
    }

    /// The write began in the advanced view: its sheet was for one write, and the simple view has shown nothing.
    @Test func aRetryOfAWriteOfTheAdvancedViewAsksWithTheSheet() async throws {
        let bench = try await Bench(namesBook, WriteScript([l2, l2]))
        defer { bench.folder.remove() }
        let plan = bench.plan([
            try bench.question("names", .names, [broken]),
            try bench.question("adv.NAME-001.ordinary", .fromAdvanced, [ordinary]),
        ])
        bench.model.select([broken, ordinary], true)
        bench.model.requestSave()
        bench.model.confirm([.definedNameRemoval, .plainNameRemoval])
        await bench.write(plan)
        #expect(bench.step(plan) == .copy)
        bench.perform(.retry(.without(ordinary)), plan)
        #expect(bench.model.at == .confirming([.definedNameRemoval]))
        bench.model.backToPlan()

        // asked here about one of them, then saved there with both: the other one was not asked about here
        bench.flow.phaseChanged(plan: plan, model: bench.model)
        bench.model.select([ordinary], false)
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
        bench.model.backToPlan()
        bench.model.select([ordinary], true)
        bench.model.requestSave()
        bench.model.confirm([.definedNameRemoval, .plainNameRemoval])
        await bench.write(plan)
        bench.perform(.retry(.without(broken)), plan)
        #expect(bench.model.at == .confirming([.definedNameRemoval, .plainNameRemoval]))
    }

    // MARK: SimpleRetry

    /// `suspects` by name; "printer" is the operation of the printer. nil: only "Back".
    @Test(
        arguments: [
            (l2, ["printer"], "without"), (l2, [], "pack"), (l2, ["printer", "RANGE-001"], "pack"),
            (l2, ["RANGE-001"], "pack"), (l2, ["PKG-001"], "pack"), (l1, ["printer"], "pack"), (l1, [], "pack"),
            (l1OfTheSource, ["printer"], nil), (.io(errno: 5), ["printer"], nil), (.sourceChanged, [], nil),
            (.unwritable(reason: "x"), ["printer"], nil),
        ] as [(ExecutionError, [String], String?)])
    func whatIsOfferedAfterTheFirstError(_ error: ExecutionError, _ names: [String], _ way: String?) async throws {
        let bench = try await Bench(printerBook, WriteScript([error]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let suspect = try #require(printer.opportunities.first)
        bench.model.select(printer.opportunities, true)
        #expect(bench.flow.retry(suspects: [suspect], model: bench.model) == nil, "no error yet")
        let plan = bench.plan([printer])
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        bench.model.save(to: bench.folder.url.appending(path: "copy.xlsx"))
        await bench.model.writeTask?.value

        let suspects = Set(names.map { $0 == "printer" ? suspect : OpportunityID(rawValue: $0) })
        let expected: SimpleRetry? = way.map { $0 == "without" ? .without(suspect) : .packOnly }
        #expect(bench.flow.retry(suspects: suspects, model: bench.model) == expected)
        // the same once the window has said that the phase changed, however often
        for _ in 1...2 {
            bench.flow.phaseChanged(plan: plan, model: bench.model)
            #expect(bench.flow.retry(suspects: suspects, model: bench.model) == expected)
        }
    }

    @Test func afterTheSecondRefusalOnlyTheCompressionIsOffered() async throws {
        let bench = try await Bench(namesBook, WriteScript([l2, .io(errno: 5), l2, l2]))
        defer { bench.folder.remove() }
        let names = try bench.question("names", .names, [broken, ordinary])
        let plan = bench.plan([names])
        bench.perform(.next, plan)
        bench.flow.toggle(names, model: bench.model)
        bench.perform(.save, plan)
        await bench.write(plan)
        #expect(bench.flow.retry(suspects: [ordinary], model: bench.model) == .without(ordinary))
        bench.perform(.retry(.without(ordinary)), plan)
        await bench.write(plan)
        #expect(bench.flow.retry(suspects: [broken], model: bench.model) == nil, "the disk")
        bench.perform(.back, plan)
        #expect(bench.model.selection.isSuperset(of: [broken, ordinary]), "nothing was saved without it")
        bench.perform(.save, plan)
        await bench.write(plan)
        #expect(bench.flow.retry(suspects: [broken], model: bench.model) == .packOnly, "the check, twice")

        bench.perform(.retry(.packOnly), plan)
        #expect(bench.model.at == .choosing && bench.model.selection == [compression])
        await bench.write(plan)
        #expect(bench.model.at == .failed)
        #expect(bench.flow.retry(suspects: [broken], model: bench.model) == nil, "nothing is left to leave out")
        #expect(bench.script.entries.last == .init(selection: [compression], granted: []))
    }

    /// A copy that is saved in between, or another workbook: the next refusal is the first one again.
    @Test func aSavedCopyEndsTheRowOfRefusals() async throws {
        let bench = try await Bench(printerBook, WriteScript([l2, nil, l2]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let suspect = try #require(printer.opportunities.first)
        let plan = bench.plan([printer])
        bench.perform(.next, plan)
        bench.flow.toggle(printer, model: bench.model)
        bench.perform(.save, plan)
        await bench.write(plan)
        bench.perform(.retry(.without(suspect)), plan)
        await bench.write(plan, to: "one.xlsx")
        try #require(bench.model.at == .result)

        bench.model.backToPlan()  // only the advanced view has this button
        bench.model.select(printer.opportunities, true)
        bench.model.requestSave(granted: printer.grants)
        await bench.write(plan, to: "two.xlsx")
        #expect(bench.model.at == .failed)
        #expect(bench.flow.retry(suspects: [suspect], model: bench.model) == .without(suspect))

        let other = try await Bench(printerBook, WriteScript([l2]))
        defer { other.folder.remove() }
        other.model.select(printer.opportunities, true)
        other.model.requestSave(granted: printer.grants)
        await other.write(plan)
        #expect(bench.flow.retry(suspects: [suspect], model: other.model) == .without(suspect))
    }

    /// The user has cleared the compression: a copy without the cleaning brings it back and takes nothing else.
    @Test func withoutTheCleaningTheCompressionComesBack() async throws {
        let bench = try await Bench(printerBook, WriteScript([l2]))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.model.select([compression], false)
        bench.model.select(printer.opportunities, true)
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        await bench.write(plan)
        #expect(bench.model.at == .failed)
        #expect(bench.model.selection == printer.opportunities)
        #expect(bench.flow.retry(suspects: printer.opportunities, model: bench.model) == .packOnly)
        bench.perform(.retry(.packOnly), plan)
        #expect(bench.model.at == .choosing && bench.model.selection == [compression])
        await bench.write(plan)
        #expect(bench.model.at == .result)
        #expect(bench.script.entries.last == .init(selection: [compression], granted: []))
    }

    /// Every way out of a retry that brings no copy: the choice of the user is as it was, the notice stays.
    @Test(arguments: [true, false], ["cancel", "error", "write", "twice"])
    func aRetryWithoutACopyGivesTheChoiceBack(isNamed: Bool, end: String) async throws {
        let second: ExecutionError = end == "twice" ? l2 : end == "write" ? .cancelled : .io(errno: 5)
        let bench = try await Bench(namesBook, WriteScript([l2, second]))
        defer { bench.folder.remove() }
        let names = try bench.question("names", .names, [broken, ordinary])
        let plan = bench.plan([names])
        bench.perform(.next, plan)
        bench.flow.toggle(names, model: bench.model)
        let chosen = bench.model.selection
        try #require(chosen.isSuperset(of: [compression, broken, ordinary]))
        bench.perform(.save, plan)
        await bench.write(plan)
        bench.perform(.retry(isNamed ? .without(ordinary) : .packOnly), plan)
        #expect(bench.model.at == .choosing)
        #expect(bench.model.selection == (isNamed ? chosen.subtracting([ordinary]) : [compression]))
        switch end {
        case "cancel":
            bench.model.backToPlan()  // the panel
            bench.flow.phaseChanged(plan: plan, model: bench.model)
        case "write":
            await bench.write(plan)
            #expect(bench.model.notice == .writeCancelled)
        case "twice" where isNamed:
            await bench.write(plan)
            bench.perform(.retry(.packOnly), plan)
            #expect(bench.model.selection == [compression])
            bench.model.backToPlan()
            bench.flow.phaseChanged(plan: plan, model: bench.model)
        default:
            await bench.write(plan)
            #expect(bench.model.at == .failed)
            bench.perform(.back, plan)
        }
        #expect(bench.model.at == .plan && bench.step(plan) == .permissions)
        #expect(bench.model.selection == chosen)
        #expect(bench.flow.ticked(plan: plan, model: bench.model) == ["names"])
        // once: what the user clears now stays cleared
        bench.flow.toggle(names, model: bench.model)
        bench.flow.phaseChanged(plan: plan, model: bench.model)
        #expect(bench.model.selection == chosen.subtracting([broken, ordinary]))
    }

    /// "Do not do this" in the sheet of a retry is a choice too.
    @Test func whatTheSheetDroppedDoesNotComeBack() async throws {
        let bench = try await Bench(namesBook, WriteScript([l2]))
        defer { bench.folder.remove() }
        let plan = bench.plan([
            try bench.question("names", .names, [broken]),
            try bench.question("adv.NAME-001.ordinary", .fromAdvanced, [ordinary]),
        ])
        bench.model.select([broken, ordinary], true)
        bench.model.requestSave()  // in the advanced view, so the retry asks with the sheet
        bench.model.confirm([.definedNameRemoval, .plainNameRemoval])
        await bench.write(plan)
        bench.perform(.retry(.without(broken)), plan)
        try #require(bench.model.at == .confirming([.definedNameRemoval, .plainNameRemoval]))
        bench.model.drop(.plainNameRemoval)
        bench.model.backToPlan()
        bench.flow.phaseChanged(plan: plan, model: bench.model)
        #expect(bench.model.selection.contains(broken) && !bench.model.selection.contains(ordinary))
    }

    // MARK: Two presses

    @Test func aSaveCountsOnlyWhenTheQuestionsHaveBeenOnTheScreen() async throws {
        let bench = try await Bench(printerBook, reading: .milliseconds(150))
        defer { bench.folder.remove() }
        let printer = try bench.printer()
        let plan = bench.plan([printer])
        bench.model.select(printer.opportunities, true)
        for _ in 1...3 {
            bench.perform(.save, plan)
            #expect(bench.model.at == .plan && bench.step(plan) == .permissions, "not drawn yet")
        }
        bench.flow.permissionsAppeared(model: bench.model)
        bench.perform(.save, plan)
        #expect(bench.model.at == .plan, "just drawn")
        try await Task.sleep(for: .milliseconds(200))
        bench.perform(.save, plan)
        #expect(bench.model.at == .choosing)
        bench.model.backToPlan()

        // the same after "Back"; without questions there is nothing to read
        bench.perform(.back, plan)
        bench.perform(.next, plan)
        bench.perform(.save, plan)
        #expect(bench.model.at == .plan)
        bench.perform(.back, plan)
        bench.perform(.save, bench.plan([]))
        #expect(bench.model.at != .plan)
    }
}
