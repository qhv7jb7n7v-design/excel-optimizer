import Foundation
import Synchronization
import Testing
import XLCore
import XLReport

@testable import XLApp

// What the simple view asks of the model (card 1.1-01): a save with a consent given on the screen, several
// operations at once, a retry without some of them, "do not do this" in the sheet.

/// What reached `execute`, and how the writes end: by `errors` in turn, then for real.
private final class WriteLog: Sendable {
    struct Entry: Equatable {
        let selection: Set<OpportunityID>
        let granted: Set<WriteConfirmation>
    }
    private let state: Mutex<(entries: [Entry], errors: [ExecutionError])>

    init(errors: [ExecutionError] = []) { state = Mutex(([], errors)) }

    var entries: [Entry] { state.withLock { $0.entries } }

    fileprivate func note(_ entry: Entry) -> ExecutionError? {
        state.withLock {
            $0.entries.append(entry)
            return $0.errors.isEmpty ? nil : $0.errors.removeFirst()
        }
    }
}

private struct LoggedService: OptimizationService {
    let inner: any OptimizationService
    let log: WriteLog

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
        if let error = log.note(.init(selection: selection, granted: granted)) { throw error }
        return try await inner.execute(selection, granted: granted, to: target, progress: progress)
    }
    func cancel() async { await inner.cancel() }
}

/// The phase without its report or error.
private enum Stage: Equatable {
    case plan, choosing, writing, result, failed, other
    case confirming([WriteConfirmation])
}

extension OptimizationModel {
    fileprivate var stage: Stage {
        switch phase {
        case .plan: .plan
        case .confirming(let required): .confirming(required)
        case .choosingTarget: .choosing
        case .writing: .writing
        case .result: .result
        case .failed: .failed
        case .loading, .unavailable, .nothingToOptimize: .other
        }
    }

    fileprivate func needing(_ confirmation: WriteConfirmation) -> Set<OpportunityID> {
        Set(proposal?.opportunities.filter { $0.confirmations.contains(confirmation) }.map(\.id) ?? [])
    }
}

private let printerBook = "META-001/pos_printer_settings.xlsx"
private let signedBook = "META-001/pos_printer_settings_signed.xlsx"
private let namesBook = "NAME-001/pos_groups_all.xlsx"
private let linksBook = "LINK-001/pos_after_names.xlsx"
private let macroBook = "RANGE-002/pos_macro_book.xlsm"
private let wontOpenBook = "GSHEET-001/pos_wont_open.xlsx"

private let broken = OpportunityID(rawValue: "NAME-001.broken")
private let ordinary = OpportunityID(rawValue: "NAME-001.ordinary")
private let links = OpportunityID(rawValue: "LINK-001")

@MainActor
@Suite struct OptimizationModelSimpleTests {
    /// The settled model of a copy of `fixture`; what it writes is in `log`.
    private func opened(
        _ fixture: String, in folder: Workfolder, log: WriteLog = WriteLog()
    ) async throws -> (session: AnalysisSession, model: OptimizationModel) {
        let (session, found) = await openedSession(try folder.copy(fixture)) { LoggedService(inner: $0, log: log) }
        let model = try #require(found)
        await model.settle()
        return (session, model)
    }

    // MARK: A save with a consent

    @Test func aFullConsentSkipsTheSheetAndReachesTheWriteWithoutTheRest() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        let printer = model.needing(.printerSettingsReset)
        try #require(!printer.isEmpty)
        model.select(printer, true)

        model.requestSave(granted: [.printerSettingsReset, .signedPackage, .definedNameRemoval])
        #expect(model.stage == .choosing)
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(model.stage == .result)
        #expect(log.entries.map(\.granted) == [[.printerSettingsReset]])
        #expect(log.entries.first?.selection.isSuperset(of: printer) == true)
    }

    @Test func anIncompleteConsentOpensTheSheetWithTheWholeList() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (_, model) = try await opened(signedBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        let all: [WriteConfirmation] = [.printerSettingsReset, .signedPackage]
        try #require(model.requiredConfirmations == all)

        for given: Set<WriteConfirmation> in [[], [.signedPackage], [.printerSettingsReset], [.definedNameRemoval]] {
            model.requestSave(granted: given)
            #expect(model.stage == .confirming(all), "\(given)")
            // half a consent is not added to the ticks of the sheet
            model.confirm(Set(all.dropLast()))
            model.confirm(Set(all.dropFirst()))
            #expect(model.stage == .confirming(all), "\(given)")
            model.save(to: folder.url.appending(path: "copy.xlsx"))
            model.backToPlan()
        }
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        #expect(model.stage == .plan)
        #expect(log.entries.isEmpty)
    }

    /// Both ways to the panel are one: the flow of the window asks for a place once, and the same is written.
    @Test(arguments: [true, false])
    func thePanelComesAfterAConsentOnTheScreenAsAfterTheSheet(onScreen: Bool) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (session, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        if onScreen {
            model.requestSave(granted: [.printerSettingsReset])
        } else {
            model.requestSave()
            #expect(model.stage == .confirming([.printerSettingsReset]))
            model.confirm([.printerSettingsReset, .signedPackage])
        }
        #expect(model.stage == .choosing)
        #expect(model.notice == nil && model.isChoosing)

        let panel = StubPanel([folder.url.appending(path: "copy.xlsx")])
        await OptimizeFlow.chooseTarget(model: model, target: session.copyTarget, panel: panel, language: .en)
        await model.writeTask?.value
        #expect(panel.requests.count == 1)
        #expect(model.stage == .result)
        #expect(log.entries.map(\.granted) == [[.printerSettingsReset]])
    }

    @Test func aNoticeAboutOpeningNeedsToBeReadBeforeTheSheetIsSkipped() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(wontOpenBook, in: folder)
        let required = model.requiredConfirmations
        let all = Set(WriteConfirmation.allCases)

        model.requestSave(granted: all)
        #expect(model.stage == .confirming(required))
        model.backToPlan()
        model.requestSave(granted: all, openingAcknowledged: true)
        #expect(model.stage == .choosing)
        model.backToPlan()
        model.requestSave(granted: all)  // reading it once is for that save only
        #expect(model.stage == .confirming(required))
    }

    @Test func aReadNoticeIsNoConsent() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(printerBook, in: folder)
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [], openingAcknowledged: true)
        #expect(model.stage == .confirming([.printerSettingsReset]))
    }

    @Test func aSaveWithAConsentStartsOnlyWhereTheOrdinaryOneDoes() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(printerBook, in: folder)
        let all = Set(WriteConfirmation.allCases)
        model.select(model.selection, false)
        #expect(model.selection.isEmpty)
        model.requestSave(granted: all)
        #expect(model.stage == .plan, "nothing is selected")

        let (_, damaged) = try await opened("PKG-001/neg_crc_mismatch.xlsx", in: folder)
        damaged.requestSave(granted: all)
        #expect(damaged.stage == .plan || damaged.stage == .other)
    }

    // MARK: A consent is for one write

    @Test func aConsentDoesNotCoverWhatIsSelectedAfterIt() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(namesBook, in: folder)
        model.select([broken], true)
        let given: Set<WriteConfirmation> = [.definedNameRemoval]
        model.requestSave(granted: given)
        #expect(model.stage == .choosing)

        // under the panel the selection does not move
        let chosen = model.selection
        model.select([ordinary], true)
        #expect(model.selection == chosen)

        model.backToPlan()
        model.select([ordinary], true)
        model.requestSave(granted: given)
        #expect(model.stage == .confirming([.definedNameRemoval, .plainNameRemoval]))
    }

    @Test(arguments: [ExecutionError.cancelled, .io(errno: 5)])
    func aConsentEndsWithACancelledOrFailedWrite(_ error: ExecutionError) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog(errors: [error])
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [.printerSettingsReset])
        let target = folder.url.appending(path: "copy.xlsx")
        model.save(to: target)
        await model.writeTask?.value
        #expect(model.stage == (error == .cancelled ? .plan : .failed))

        model.save(to: target)  // no way back to a write past a new request
        #expect(model.stage == (error == .cancelled ? .plan : .failed))
        model.backToPlan()
        model.requestSave()
        #expect(model.stage == .confirming([.printerSettingsReset]))
        model.save(to: target)
        #expect(log.entries.count == 1)
    }

    @Test func aSecondWriteAsksAgain() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [.printerSettingsReset])
        model.save(to: folder.url.appending(path: "one.xlsx"))
        await model.writeTask?.value
        #expect(model.stage == .result)

        model.save(to: folder.url.appending(path: "two.xlsx"))
        #expect(model.stage == .result)
        model.backToPlan()
        model.requestSave(granted: [])
        #expect(model.stage == .confirming([.printerSettingsReset]))
        #expect(log.entries.count == 1)

        // and a write that needs no consent carries none of the old one
        model.backToPlan()
        model.select(model.needing(.printerSettingsReset), false)
        model.requestSave()
        try #require(model.stage == .choosing)
        model.save(to: folder.url.appending(path: "two.xlsx"))
        await model.writeTask?.value
        #expect(log.entries.last?.granted == [])
    }

    @Test func aConsentDoesNotGoOverToAnotherBook() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (session, model) = try await opened(printerBook, in: folder, log: log)
        let printer = model.needing(.printerSettingsReset)
        model.select(printer, true)
        model.requestSave(granted: [.printerSettingsReset])
        #expect(model.stage == .choosing)

        let other = try folder.copy(signedBook)
        session.open([other])  // under the panel another file is not taken
        await session.task?.value
        #expect(session.optimization === model && model.stage == .choosing)
        model.backToPlan()
        session.open([other])
        await session.task?.value
        // the old model is over: whoever still holds it cannot write with it
        model.requestSave(granted: [.printerSettingsReset])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        model.select(printer, true)
        model.retry(without: [])
        model.drop(.printerSettingsReset)
        #expect(model.stage == .other)
        #expect(log.entries.isEmpty)

        let next = try #require(session.optimization)
        await next.settle()
        #expect(next !== model)
        #expect(next.selection.isDisjoint(with: next.needing(.printerSettingsReset)))
        next.requestSave()
        #expect(next.stage == .confirming([.signedPackage]))
    }

    // MARK: Several operations at once

    @Test func theOperationsOfAQuestionGoInAndOutTogether() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(linksBook, in: folder)
        let start = model.selection
        let offered = Set(model.proposal?.opportunities.map(\.id) ?? [])
        let question = offered.intersection([broken, OpportunityID(rawValue: "NAME-001.external"), links])
        try #require(question.count > 1 && question.contains(links))

        model.select(question, true)
        #expect(model.selection == start.union(question))
        #expect(model.estimateStatus == .refining)
        #expect(model.separate[links]?.isMeasured != true, "the figure was for other names")
        await model.settle()
        #expect(model.estimateStatus == .exact)
        #expect(model.writeSelection.isSuperset(of: question))

        model.select(question, true)  // again: nothing changes, nothing is counted again
        #expect(model.estimateStatus == .exact)
        model.select(question, false)
        #expect(model.selection == start)
        model.select([OpportunityID(rawValue: "NOT-A-MODULE")], true)
        #expect(model.selection == start)
    }

    /// The card of the extended view and the selection agree: no group is ticked there and left out of the copy,
    /// and a later click does not select what looks cleared.
    @Test func theTicksOfTheNamesFollowTheSelection() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(namesBook, in: folder)
        model.toggle(ordinary)  // a tick inside a card that is off
        #expect(model.nameTicks == [.broken, .ordinary])

        model.select([broken], true)
        #expect(model.selection.contains(broken) && !model.selection.contains(ordinary))
        #expect(model.nameTicks == [.broken])
        model.select([ordinary], true)
        #expect(model.nameTicks == [.broken, .ordinary])
        model.select([ordinary], false)
        #expect(model.nameTicks == [.broken])

        // the card as a whole
        model.select([NameCardID.card], false)
        #expect(model.selection.isDisjoint(with: [broken, ordinary, NameCardID.card]))
        #expect(model.nameTicks == [.broken], "kept for the next time")
        model.select([NameCardID.card], true)
        #expect(model.selection.contains(broken))
        #expect(model.selection.isDisjoint(with: [ordinary, NameCardID.card]))
    }

    // MARK: Retry

    @Test func aRetryLeavesTheRefusedOperationsOut() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog(errors: [.unwritable(reason: "x")])
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        let printer = model.needing(.printerSettingsReset)
        let start = model.selection
        model.select(printer, true)
        model.requestSave(granted: [.printerSettingsReset])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(model.stage == .failed)

        model.retry(without: printer)
        #expect(model.stage == .plan)
        #expect(model.selection == start)
        model.requestSave(granted: [])  // at once, before the figures
        #expect(model.stage == .choosing)
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(model.stage == .result)
        #expect(log.entries.last == .init(selection: start, granted: []))
    }

    @Test func aRetryWithTheSameOperationsNeedsTheConsentAgain() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog(errors: [.io(errno: 5)])
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        let chosen = model.selection
        model.requestSave(granted: [.printerSettingsReset])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value

        model.retry(without: [])
        #expect(model.stage == .plan && model.selection == chosen)
        model.requestSave(granted: [])
        #expect(model.stage == .confirming([.printerSettingsReset]))
    }

    @Test func aRetryIsForAnErrorOnlyAndMayLeaveNothing() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog(errors: [.io(errno: 5)])
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        let chosen = model.selection
        model.retry(without: chosen)
        #expect(model.selection == chosen, "from the plan")
        model.requestSave()
        model.retry(without: chosen)
        #expect(model.stage == .choosing && model.selection == chosen, "from the panel")

        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        model.retry(without: chosen)
        #expect(model.stage == .plan && model.selection.isEmpty && !model.canSave)
        model.requestSave(granted: Set(WriteConfirmation.allCases))
        #expect(model.stage == .plan)
    }

    // MARK: "Do not do this"

    @Test func aDroppedActionLeavesTheSheetAndTheLastOneOpensThePanel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (_, model) = try await opened(namesBook, in: folder, log: log)
        let start = model.selection
        model.select([broken, ordinary], true)
        model.requestSave()
        #expect(model.stage == .confirming([.definedNameRemoval, .plainNameRemoval]))

        model.drop(.plainNameRemoval)
        #expect(model.stage == .confirming([.definedNameRemoval]))
        #expect(model.selection == start.union([broken]))
        #expect(model.nameTicks == [.broken])
        model.confirm([.plainNameRemoval])  // what was dropped does not stand for the rest
        #expect(model.stage == .confirming([.definedNameRemoval]))

        model.drop(.definedNameRemoval)
        #expect(model.stage == .choosing)
        #expect(model.selection == start)
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(log.entries == [.init(selection: start, granted: [])])
    }

    @Test func aSignatureCannotBeDropped() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(signedBook, in: folder)
        let start = model.selection
        model.select(model.needing(.printerSettingsReset), true)
        let chosen = model.selection
        model.drop(.printerSettingsReset)  // no sheet yet
        #expect(model.stage == .plan && model.selection == chosen)

        model.requestSave()
        model.drop(.signedPackage)
        model.drop(.definedNameRemoval)  // not in the sheet
        #expect(model.stage == .confirming([.printerSettingsReset, .signedPackage]))
        #expect(model.selection == chosen)
        model.drop(.printerSettingsReset)
        #expect(model.stage == .confirming([.signedPackage]))
        #expect(model.selection == start)
    }

    @Test func droppingTheOnlyOperationReturnsToThePlan() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(printerBook, in: folder)
        let printer = model.needing(.printerSettingsReset)
        model.select(model.selection, false)
        model.select(printer, true)
        model.requestSave()
        try #require(model.stage == .confirming([.printerSettingsReset]))
        model.drop(.printerSettingsReset)
        #expect(model.stage == .plan)
        #expect(model.selection.isEmpty && !model.canSave)
    }

    /// In a book with macros one operation may need several confirmations: its other items go with it, but one that
    /// a remaining operation needs stays.
    @Test func whatOtherOperationsNeedStaysInTheSheet() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened(macroBook, in: folder)
        let styled = model.needing(.futureInputFormat)
        try #require(!styled.isEmpty && styled.isSubset(of: model.needing(.usedRangeChange)))
        model.select(styled, true)
        model.requestSave()
        guard case .confirming(let before) = model.stage else {
            Issue.record("stage \(model.stage)")
            return
        }
        #expect(before.contains(.futureInputFormat) && before.contains(.usedRangeChange))
        model.drop(.futureInputFormat)
        #expect(model.selection.isDisjoint(with: styled))
        let rest = model.requiredConfirmations
        #expect(!rest.contains(.futureInputFormat))
        #expect(model.stage == (rest.isEmpty ? .choosing : .confirming(rest)))
    }

    /// The same way as `requestSave()`: a sheet with the notice alone is `.confirming([])`.
    @Test func aNoticeAboutOpeningKeepsTheSheetAfterTheLastDrop() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, first) = try await opened(printerBook, in: folder)
        guard case .report(let result) = session.state else {
            Issue.record("no report")
            return
        }
        let mark = try #require(session.source)
        // no fixture has both the notice and an operation to drop: any finding stands for the notice
        let notice = try #require(
            result.snapshot.modules.flatMap(\.findings).first ?? first.proposal?.findings.first)
        let preflight = try #require(result.preflight)
        let file = folder.url.appending(path: "pos_printer_settings.xlsx")
        let model = OptimizationModel(
            service: SessionService(preflight: preflight, sourceURL: file), source: mark, opening: [notice])
        await model.settle()
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [], openingAcknowledged: true)
        model.drop(.printerSettingsReset)
        #expect(model.stage == .confirming([]))
        model.confirm([])
        #expect(model.stage == .choosing)
    }

    /// Execution named a confirmation the plan does not know: it stays in the sheet whatever is dropped.
    @Test func whatExecutionAskedForIsNotLostWithADrop() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog(errors: [.confirmationMissing([.iterativeCalculation])])
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [.printerSettingsReset])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        #expect(model.stage == .confirming([.iterativeCalculation, .printerSettingsReset]))
        model.drop(.iterativeCalculation)  // no selected operation is known to need it
        #expect(model.stage == .confirming([.iterativeCalculation, .printerSettingsReset]))
        model.drop(.printerSettingsReset)
        #expect(model.stage == .confirming([.iterativeCalculation]))
    }

    /// Links that stay anyway are not asked about; dropping something else does not bring the question up.
    @Test func aDropBringsNoNewQuestionAboutLinksThatStay() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened("LINK-001/pos_groups_link_held.xlsx", in: folder)
        let start = model.selection
        model.select([ordinary, links], true)
        await model.settle()
        try #require(model.selection.contains(links) && !model.writeSelection.contains(links))
        model.requestSave()
        #expect(model.stage == .confirming([.definedNameRemoval, .plainNameRemoval]))
        model.drop(.plainNameRemoval)
        #expect(model.stage == .choosing)
        #expect(model.selection == start)
    }

    /// The window goes away under the panel: the consent goes with the model.
    @Test func aConsentEndsWithTheModel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let log = WriteLog()
        let (_, model) = try await opened(printerBook, in: folder, log: log)
        model.select(model.needing(.printerSettingsReset), true)
        model.requestSave(granted: [.printerSettingsReset])
        model.shutDown()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        #expect(model.stage == .other)
        #expect(log.entries.isEmpty)
    }
}
