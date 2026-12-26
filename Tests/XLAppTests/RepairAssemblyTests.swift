import AppKit
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Card 1.2-07: the roads of the repair through the session, the steps and both views. The repair is a stand-in; the
// analysis, the optimization of the "corrected" workbook and the write are real.

/// The name of a sheet is not among them: `ContentModelTests` has the names.
private let openingBook = "A-09/pos_anchor_empty.xlsx"

/// A workbook nothing more can be taken off: the copy that the ordinary way makes of a fixture.
private func compactBook(in folder: Workfolder) async throws -> URL {
    let source = AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")
    let preflight = try #require(try await RunnerService().run(source, progress: { _ in }).preflight)
    let service = SessionService(preflight: preflight, sourceURL: source)
    let target = folder.url.appending(path: "compact.xlsx")
    _ = try await service.execute(
        service.proposals().defaultSelection, granted: [], to: target, progress: { _, _, _ in })
    return target
}

@MainActor private final class Bench {
    let folder: Workfolder
    let file: URL
    let temporary: URL
    let stub: StubRepair
    let session: AnalysisSession
    let desk = SimpleDesk(
        excel: ExcelOpener(application: { nil }, launch: { _, _ in nil }), threshold: .zero,
        flow: SimpleFlow(reading: .zero), reveal: { _ in })
    var mode: ViewMode

    /// `fixture`: what the repair gives; nil: a workbook with nothing to gain.
    init(
        _ fixture: String? = nil, book: String = openingBook, mode: ViewMode = .simple,
        errors: [ContentError?] = [], gate: Latch? = nil, listGate: Latch? = nil,
        list: @escaping @Sendable (ContentAnswers) throws(ContentError) -> ContentProposal = { _ in RepairSamples.many }
    ) async throws {
        let folder = try Workfolder()
        self.folder = folder
        self.mode = mode
        file = try folder.copy(book)
        temporary = folder.url.appending(path: "corrected.xlsx")
        let corrected = if let fixture { AnalysisFixtures.url(fixture) } else { try await compactBook(in: folder) }
        let size = try #require(try corrected.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let stub = StubRepair(
            errors: errors, gate: gate, listGate: listGate, file: corrected,
            temporary: temporary, sizes: (source: 900_000, corrected: Int64(size)), list: list)
        self.stub = stub
        session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access, repair: { _, _, _ in stub })
        session.open([file])
        await session.task?.value
        if listGate == nil { await session.repair?.task?.value }
        refresh()
    }

    var model: OptimizationModel? { session.optimization }
    var step: SimpleStep { root.shown.chrome.current }
    var moment: RepairSpeech.Moment { RepairSpeech.moment(session, desk, mode) }
    var hasTemporary: Bool { FileManager.default.fileExists(atPath: temporary.path) }

    /// As the window: again until nothing changes.
    func refresh() {
        for _ in 1...2 { desk.refresh(model: model, mode: mode, sourceSize: session.result?.file.size) }
    }

    func press(_ action: SimpleAction) {
        refresh()
        desk.perform(action, session: session)
        refresh()
    }

    func tickAll() {
        for question in session.repair?.questions ?? [] { session.repair?.perform(.accept(question.kind, true)) }
    }

    /// The ticks, "Repair the Workbook", and the figures of the corrected workbook.
    func repair() async {
        tickAll()
        press(.next)
        await session.repair?.task?.value
        refresh()
        await model?.settle()
        refresh()
    }

    var root: SimpleRootView { root(.en) }

    func root(_ language: ReportLanguage) -> SimpleRootView {
        guard let result = session.result else { fatalError("no report") }
        return SimpleRootView(
            context: SimpleContext(session: session, desk: desk, isOverReport: mode == .advanced),
            report: ReportPresenter(language: language).screen(result), policy: result.snapshot.policy,
            source: PlanSource(name: result.file.name.value, size: result.file.size), language: language)
    }

    func write(_ name: String = "copy.xlsx") async throws -> ExecutionReport {
        let model = try #require(model)
        guard case .choosingTarget = model.phase else { throw ExportError.noReport }
        model.save(to: folder.url.appending(path: name))
        await model.writeTask?.value
        await session.repair?.task?.value
        refresh()
        guard case .result(let report) = model.phase else {
            Issue.record("\(model.phase)")
            throw ExportError.noReport
        }
        return report
    }

    func finish() async {
        session.close()
        folder.remove()
    }
}

@MainActor @Suite(.serialized) struct RepairAssemblyTests {
    // MARK: Nobody to repair: 1.1 to the letter

    @Test func withoutAFactoryTheWayIsThatOf11() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy(openingBook))
        let model = try #require(found)
        await model.settle()
        #expect(session.repair == nil && model.repaired == nil && !model.opening.isEmpty)
        #expect(session.copyTarget?.defaultName == "pos_anchor_empty (optimized).xlsx")
        let desk = SimpleDesk(threshold: .zero, flow: SimpleFlow(reading: .zero))
        desk.refresh(model: model, mode: .simple, sourceSize: nil)
        #expect(desk.step(of: model) == .found)
        #expect(!desk.isRepairOpen(in: session))
    }

    @Test func aSoundWorkbookIsNotOfferedARepair() async throws {
        let bench = try await Bench(book: "PKG-003/pos_calcchain.xlsx")
        #expect(bench.session.repair == nil && bench.model != nil)
        #expect(bench.stub.proposals.isEmpty)
        #expect(bench.session.copyTarget?.defaultName == "pos_calcchain (optimized).xlsx")
        await bench.finish()
    }

    /// The factory may also say that a workbook is not for it.
    @Test func aFactoryThatDeclinesLeavesTheOrdinaryWay() async throws {
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access, repair: { _, _, _ in nil })
        session.open([AnalysisFixtures.url(openingBook)])
        await session.task?.value
        #expect(session.repair == nil && session.optimization != nil)
        session.close()
    }

    // MARK: Nothing to ask, nothing to gain

    @Test func aRepairedWorkbookIsSavedAsItIs() async throws {
        let bench = try await Bench()
        let before = try sha(bench.file)
        // the first screen is the repair, and there is nothing to save yet
        guard case .repair(.choice) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        #expect(bench.model == nil && bench.step == .repair && bench.session.copyTarget == nil)
        bench.press(.save)
        bench.press(.next)  // a tick is missing
        #expect(bench.stub.repairs.isEmpty)

        await bench.repair()
        let model = try #require(bench.model)
        #expect(bench.hasTemporary && bench.step == .copy)
        guard case .ready(let ready) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        // "before" is the workbook the person opened
        let bytes = Localizer(language: .en).byteCount(900_000)
        #expect(ready.sizes.sizes.hasPrefix(bytes))
        #expect(model.selection.isEmpty && model.canSave)
        #expect(bench.session.copyTarget?.defaultName == "pos_anchor_empty (fixed).xlsx")

        bench.press(.save)
        let report = try await bench.write()
        #expect(report.sourceSize == 900_000 && report.sourceSHA256 == "00")
        #expect(report.savings.reduce(report.overhead) { $0 + $1.bytes } == report.saved)
        #expect(!bench.hasTemporary && bench.stub.discards == 1)
        #expect(try sha(bench.file) == before)
        guard case .copy(.saved(let saved)) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        // of the checks only what is true from the original on: the comparison with the corrected workbook says nothing
        #expect(!saved.lines.contains { $0.text == Localizer(language: .en).t(.optimizeResultSemanticsNotNeeded) })
        #expect(saved.repair != nil && saved.sizes.sizes.hasPrefix(bytes))
        #expect(bench.root.shown.chrome.isDone)
        try checkReport(bench, report)
        bench.press(.anotherBook)
        #expect(bench.session.isEmpty && bench.session.repair == nil)
        #expect(!bench.stub.overlapped)
        await bench.finish()
    }

    /// From the workbook the person opened to the copy, with the fixes and without a text of the workbook.
    private func checkReport(_ bench: Bench, _ executed: ExecutionReport) throws {
        #expect(bench.session.hasOptimizationReport)
        let repair = try #require(bench.session.repair)
        guard case .repaired(let proposal, let repaired) = repair.state else {
            Issue.record("\(repair.state)")
            return
        }
        for kind in ExportKind.allCases {
            let file = try bench.session.exportOptimization(kind)
            #expect(file.defaultName == "pos_anchor_empty (repair report).\(kind.fileExtension)")
            #expect(file.warning == .optimizeExportRepairWarning)
            let text = String(decoding: file.data, as: UTF8.self)
            #expect(text.contains("Prices") && !text.contains("FLOOR") && !text.contains("terms of the delivery"))
            #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: bench.file) }
        }
        let report = try JSONDecoder().decode(
            ContentRepairReport.self, from: try bench.session.exportOptimization(.json).data)
        #expect(report.sizes.source == 900_000 && report.sizes.copy == executed.resultSize)
        #expect(report.sizes.corrected == repaired.correctedSize && report.fixCount == proposal.fixes.count)
        #expect(report.optimization.outcome == .written && report.optimization.sizes?.after == executed.resultSize)
    }

    /// The write goes on without a gain only after a repair.
    @Test func theOrdinaryWorkbookStillNeedsAGain() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, found) = await openedSession(try await compactBook(in: folder))
        let model = try #require(found)
        await model.settle()
        #expect(!model.canSave)
        model.requestSave()
        #expect(!model.isChoosing)
    }

    // MARK: Questions

    @Test func theQuestionsFollowTheRepairAndBackLeadsToIt() async throws {
        let bench = try await Bench("META-001/pos_printer_settings_signed.xlsx")
        await bench.repair()
        #expect(bench.step == .permissions)
        let steps = bench.root.shown.chrome.steps
        #expect(steps == SimpleStep.repairCases)
        let first = try #require(bench.model)

        bench.press(.back)
        #expect(bench.step == .repair && bench.model == nil && bench.hasTemporary)
        #expect(bench.session.repair?.canRepair == true)  // the ticks are where they were
        bench.press(.next)  // the same answers: nothing is repaired twice, the choice is kept
        #expect(bench.model === first && bench.step == .permissions && bench.stub.repairs.count == 1)

        // nothing but the required signature is ticked: saved as it is
        let plan = try #require(bench.desk.plan(for: first))
        for question in plan.questions where question.isRequired { bench.desk.toggle(question.id, true, model: first) }
        bench.press(.save)
        _ = try await bench.write()
        #expect(!bench.hasTemporary)
        await bench.finish()
    }

    /// The consent given before the repair goes with the write and is not asked for again.
    @Test func theSignatureIsAskedAboutOnce() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let stub = StubRepair(file: try folder.copy("PKG-001/pos_signed.xlsx"))
        let book = try await stub.repair(
            ContentAnswers(), accepted: [], granted: [], progress: NoRepairProgress())
        let asking = SessionService(repaired: book)
        #expect(await asking.proposals().confirmations == [.signedPackage])
        let service = SessionService(repaired: book, granted: [.signedPackage])
        #expect(await service.proposals().confirmations.isEmpty)
        let target = folder.url.appending(path: "copy.xlsx")
        await #expect(throws: ExecutionError.self) {
            try await asking.execute([], granted: [], to: target) { _, _, _ in }
        }
        _ = try await service.execute([], granted: [], to: target) { _, _, _ in }
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Ways out

    @Test func aCancelledRepairKeepsTheTicks() async throws {
        let gate = Latch()
        let bench = try await Bench(gate: gate)
        bench.tickAll()
        bench.press(.next)
        #expect(bench.session.repair?.isWorking == true)
        #expect(bench.moment == .working)
        bench.press(.cancelWrite)
        await gate.open()
        await bench.session.repair?.task?.value
        #expect(bench.moment == .cancelled)
        #expect(bench.session.repair?.canRepair == true && bench.model == nil && !bench.hasTemporary)
        await bench.finish()
    }

    /// Esc stops the repair; once more, it is "Another Workbook", which asks before the ticks are gone.
    @Test func escTwiceDoesNotLoseTheTicks() async throws {
        let gate = Latch()
        let bench = try await Bench(gate: gate)
        let session = bench.session
        bench.tickAll()
        bench.press(.next)
        bench.press(try #require(bench.root.shown.chrome.back).action)
        await gate.open()
        await session.repair?.task?.value
        bench.press(try #require(bench.root.shown.chrome.back).action)
        #expect(bench.desk.asksToLeave(session) && session.repair?.canRepair == true)
        bench.desk.answerToLeave(false, session: session)
        #expect(!bench.desk.asksToLeave(session) && session.repair?.canRepair == true)
        bench.press(.anotherBook)
        bench.desk.answerToLeave(true, session: session)
        #expect(session.isEmpty && !bench.desk.asksToLeave(session))
        await bench.finish()
    }

    /// Nothing is ticked, or the ticks have done their work: no question.
    @Test func nothingToLoseIsNotAskedAbout() async throws {
        let untouched = try await Bench()
        untouched.press(.anotherBook)
        #expect(untouched.session.isEmpty)
        await untouched.finish()

        let named = try await Bench()
        named.session.repair?.perform(.rename(RepairSamples.sheet, "Sales"))
        named.press(.anotherBook)
        #expect(!named.session.isEmpty && named.desk.asksToLeave(named.session))
        await named.finish()

        let saved = try await Bench()
        await saved.repair()
        saved.press(.save)
        _ = try await saved.write()
        saved.press(.anotherBook)
        #expect(saved.session.isEmpty)
        await saved.finish()
    }

    @Test func cancellingTheListLeavesTheWorkbook() async throws {
        let gate = Latch()
        let bench = try await Bench(listGate: gate)
        #expect(bench.moment == .listing)
        bench.press(.cancelWrite)
        #expect(bench.session.isEmpty && bench.session.repair == nil)
        await gate.open()
        await bench.finish()
    }

    @Test func anErrorOfTheRepairLeadsBackToTheTicks() async throws {
        let bench = try await Bench(errors: [.execution(.diskFull(needed: 2_000_000, available: 1_000))])
        bench.tickAll()
        bench.press(.next)
        await bench.session.repair?.task?.value
        guard case .repair(.stopped(let stopped)) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        // nobody has chosen the place of the temporary file
        #expect(stopped.reason.contains("Free some space") && !stopped.reason.contains("another"))
        bench.press(.back)
        await bench.repair()
        #expect(bench.step == .copy && bench.model?.canSave == true)
        await bench.finish()
    }

    @Test func whatCannotBeRepairedIsNotSaved() async throws {
        let bench = try await Bench(list: { _ in RepairSamples.blocked })
        guard case .repair(.cannot) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        #expect(bench.model == nil && bench.root.shown.chrome.primary?.action == .anotherBook)
        await bench.finish()
    }

    /// A new file and "Another Workbook": the corrected file goes.
    @Test(arguments: ["open", "close"]) func nothingIsLeftOfTheCorrectedFile(way: String) async throws {
        let bench = try await Bench()
        await bench.repair()
        let repair = try #require(bench.session.repair)
        #expect(bench.hasTemporary)
        if way == "open" {
            bench.session.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
            await bench.session.task?.value
            #expect(bench.session.repair == nil && bench.model != nil)
        } else {
            bench.session.close()
        }
        await repair.task?.value
        #expect(!bench.hasTemporary)
        await bench.finish()
    }

    @Test func aFreedSessionDropsTheCorrectedFile() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let temporary = folder.url.appending(path: "corrected.xlsx")
        let stub = StubRepair(temporary: temporary, list: { _ in RepairSamples.one })
        var session: AnalysisSession? = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access, repair: { _, _, _ in stub })
        session?.open([AnalysisFixtures.url(openingBook)])
        await session?.task?.value
        await session?.repair?.task?.value
        session?.repair?.perform(.accept(.record, true))
        session?.repair?.repair()
        await session?.repair?.task?.value
        #expect(FileManager.default.fileExists(atPath: temporary.path))
        session = nil
        #expect(try await until { !FileManager.default.fileExists(atPath: temporary.path) })
    }

    /// Nothing is asked, but the advanced view has more: the step says so, by the threshold of a question.
    @Test(arguments: [(openingBook, XLCore.ContentMode.repair), ("GSHEET-002/pos_missing_argument.xlsx", .adapt)])
    func whatIsLeftForTheAdvancedViewIsSaidBeforeTheCopy(book: String, mode: XLCore.ContentMode) async throws {
        let list = mode == .adapt ? GoogleSamples.all : RepairSamples.many
        let bench = try await Bench("RANGE-001/pos_formatting_only.xlsx", book: book, list: { _ in list })
        #expect(bench.session.repair?.mode == mode)
        await bench.repair()
        guard case .ready(let ready) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        let plan = try #require(bench.desk.plan(for: bench.model))
        let l = Localizer(language: .en)
        #expect(plan.hasMoreInAdvanced && plan.questions.isEmpty)
        #expect(
            ready.lines.map(\.text) == [
                l.t(mode == .adapt ? .googleNotSaved : .repairNotSaved),
                l.t(.simplePermMoreAdvanced, [.literal(l.byteCount(plan.advancedOnlyBytes))]),
            ])
        await bench.finish()
    }

    // MARK: The end of the program

    @Test func quittingAsksAboutARunningRepairOnly() async throws {
        let gate = Latch()
        let bench = try await Bench(gate: gate)
        let repair = try #require(bench.session.repair)
        bench.tickAll()
        bench.press(.next)
        #expect(QuitGuard.shared.mustWait)
        let stays = await QuitGuard.shared.prepareToQuit(among: [], repairs: [repair]) { false }
        #expect(!stays && repair.isWorking)
        await gate.open()
        await repair.task?.value
        #expect(bench.hasTemporary && QuitGuard.shared.mustWait)

        // the corrected file only waits: no question, but it is removed before the program goes
        var asked = false
        let may = await QuitGuard.shared.prepareToQuit(among: [], repairs: [repair]) {
            asked = true
            return false
        }
        #expect(may && !asked && !bench.hasTemporary)
        await bench.finish()
    }

    @Test func quittingStopsARepairThatRuns() async throws {
        let gate = Latch()
        let bench = try await Bench(gate: gate)
        let repair = try #require(bench.session.repair)
        bench.tickAll()
        bench.press(.next)
        async let may = QuitGuard.shared.prepareToQuit(among: [], repairs: [repair]) { true }
        #expect(try await until { !repair.isWorking || repair.task?.isCancelled == true || !repair.canRepair })
        await gate.open()
        #expect(await may)
        #expect(!bench.hasTemporary)
        await bench.finish()
    }

    // MARK: The blocker that a repair takes away

    /// The theme or the part of a sheet is missing: no ordinary copy may be written, and the repair is what helps.
    @Test(arguments: ["pos_theme_missing", "pos_sheet_link_target"])
    func aBrokenRelationshipLeadsToTheRepair(book: String) async throws {
        let bench = try await Bench(book: "REPAIR-001/\(book).xlsx")
        let result = try #require(bench.session.result)
        #expect(result.snapshot.policy.writeBlockers == [.brokenRelationship])
        let repair = try #require(bench.session.repair)
        #expect(bench.model == nil && bench.step == .repair)
        // the report does not say that no copy can be saved, unless a cause is not ours to fix
        let localizer = Localizer(language: .en)
        let screen = ReportPresenter(language: .en).screen(result)
        let lifted = VerdictPresentation(
            policy: try #require(result.snapshot.policy.repairable), localizer: localizer)
        let overview = ReportOverview(
            screen: screen, text: ReportText(language: .en),
            repair: RepairContext(model: repair, open: {}, verdict: lifted))
        #expect(screen.verdict.verdict == .analysisOnly)
        #expect(overview.verdict.verdict == .supported && overview.verdict.blockers.isEmpty)
        let words = Announcement.words(
            for: bench.session.state, openedFirstOf: nil, hasRepair: true, localizer: localizer)
        #expect(words?.contains(lifted.title) == true)

        // the whole road, to a copy
        await bench.repair()
        let model = try #require(bench.model)
        #expect(bench.step == .copy && model.canSave)
        bench.press(.save)
        _ = try await bench.write()
        #expect(bench.step == .copy)
        await bench.finish()
    }

    @Test func aCauseThatCannotBeFixedKeepsTheVerdict() async throws {
        let bench = try await Bench(
            book: "REPAIR-001/pos_theme_missing.xlsx", list: { _ in RepairSamples.blocked })
        let result = try #require(bench.session.result)
        let lifted = VerdictPresentation(
            policy: try #require(result.snapshot.policy.repairable), localizer: Localizer(language: .en))
        let overview = ReportOverview(
            screen: ReportPresenter(language: .en).screen(result), text: ReportText(language: .en),
            repair: RepairContext(model: try #require(bench.session.repair), open: {}, verdict: lifted))
        #expect(overview.verdict.verdict == .analysisOnly && !overview.verdict.blockers.isEmpty)
        await bench.finish()
    }

    /// The same workbook under a wrong extension: a repair would not take that away.
    @Test func anotherBlockerClosesTheRepair() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = folder.url.appending(path: "renamed.xlsm")
        try FileManager.default.copyItem(at: AnalysisFixtures.url("REPAIR-001/pos_theme_missing.xlsx"), to: file)
        let stub = StubRepair { _ throws(ContentError) in RepairSamples.many }
        let session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access, repair: { _, _, _ in stub })
        session.open([file])
        await session.task?.value
        let result = try #require(session.result)
        #expect(Set(result.snapshot.policy.writeBlockers) == [.brokenRelationship, .extensionMismatch])
        #expect(result.snapshot.policy.repairable == nil)
        #expect(ReportPresenter(language: .en).screen(result).mayNotOpen)
        #expect(session.repair == nil && stub.proposals.isEmpty)
        // the ordinary way, which refuses the workbook
        await session.optimization?.settle()
        #expect(session.optimization?.canSave != true)
        session.close()
    }

    // MARK: The advanced view

    @Test func theRoadFromTheReportAndBack() async throws {
        let bench = try await Bench(mode: .advanced)
        let (session, desk) = (bench.session, bench.desk)
        #expect(!desk.isRepairOpen(in: session))
        desk.openRepair(of: session)
        #expect(desk.isRepairOpen(in: session))
        // the way out is the report, not another workbook
        #expect(bench.root.shown.chrome.back?.action == .back)
        #expect(desk.leavesRepair(.back, session: session))
        #expect(!desk.isRepairOpen(in: session) && !session.isEmpty)

        desk.openRepair(of: session)
        await bench.repair()
        // repaired: the plan is in the report, and it saves the corrected workbook
        #expect(!desk.isRepairOpen(in: session))
        let model = try #require(bench.model)
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "x", size: 1), language: .en))
        #expect(screen.canSave && screen.total?.sourceSize == 900_000)
        #expect(OptimizeFlow.saveAction(for: model) != nil)
        model.requestSave()
        let report = try await bench.write()
        let context = OptimizeContext(model: model, source: PlanSource(name: "x", size: 1))
        let result = OptimizeSection.resultScreen(report, outcome: .saved, context: context, language: .en)
        #expect(result.semantics == Localizer(language: .en).t(.repairDoneSame))
        #expect(session.hasOptimizationReport)
        // the repair is a row of its own, as in the report
        let corrected = try #require(model.repaired).corrected
        #expect(result.rows.first?.id == "repair" && result.rows.first?.bytes == 900_000 - corrected)
        #expect(result.rows.reduce(0) { $0 + $1.bytes } == result.savedBytes)
        // what was fixed is on the result here too, and can be saved
        let input = try #require(session.repair).input(fileName: "x.xlsx", causes: [])
        for language in ReportLanguage.allCases {
            let part = ContentPresenter(language: language).savedPart(input)
            #expect(part.list.rows.count == RepairSamples.many.fixes.count && part.list.save != nil)
            func section(_ context: OptimizeContext) -> some View {
                OptimizeSection(context: context, text: ReportText(language: language))
                    .environment(
                        \.optimizationExport,
                        OptimizationExport(
                            localizer: Localizer(language: language), action: ReportExportAction { _ in },
                            warning: session.optimizationReportWarning))
            }
            var full = context
            full.repair = session.repair
            let name = "repair-result-advanced-\(language.rawValue)"
            let plain = try #require(rendered(section(context).frame(width: 700)))
            let listed = try #require(rendered(section(full).frame(width: 700)))
            #expect(listed.height > plain.height)
            try drawSimpleEverywhere(ScrollView { section(full) }, name)
        }
        // "Back to the plan": its file is gone, so the way leads to the ticks
        model.backToPlan()
        #expect(bench.model == nil && desk.isRepairOpen(in: session))
        #expect(session.repair?.canRepair == true)
        await bench.finish()
    }

    /// The view is switched while the repair runs: its progress stays in sight, and its end is said.
    @Test func aRepairThatRunsIsShownInTheOtherView() async throws {
        let gate = Latch()
        let bench = try await Bench(gate: gate)
        bench.tickAll()
        bench.press(.next)
        bench.mode = .advanced
        bench.desk.follow(bench.session, mode: .advanced)
        #expect(bench.desk.isRepairOpen(in: bench.session) && bench.moment == .working)
        guard case .repair(.working) = bench.root.shown.screen else {
            Issue.record("\(bench.root.shown.screen)")
            return
        }
        await gate.open()
        await bench.session.repair?.task?.value
        await bench.model?.settle()
        #expect(!bench.desk.isRepairOpen(in: bench.session) && bench.moment == .ready)
        #expect(
            RepairSpeech.words(from: .working, to: .ready, bench.session)
                == "The fixes are ready, but the copy is not saved yet.")
        await bench.finish()
    }

    @Test func theReportOffersTheRepair() async throws {
        let bench = try await Bench(mode: .advanced)
        let result = try #require(bench.session.result)
        let repair = try #require(bench.session.repair)
        for language in ReportLanguage.allCases {
            let screen = ReportPresenter(language: language).screen(result)
            let text = ReportText(language: language)
            for section: ReportScreen.Section in [.findings, .optimize] {
                let offered = ReportSectionContent(
                    screen: screen, section: section, text: text, repair: RepairContext(model: repair, open: {}))
                let name = "repair-report-\(section)-\(language.rawValue)"
                try drawSimpleEverywhere(ScrollView { offered }, name)
            }
        }
        await bench.finish()
    }

    @Test func theWholeRoadIsDrawn() async throws {
        let bench = try await Bench("META-001/pos_printer_settings_signed.xlsx")
        func draw(_ name: String) throws {
            for language in ReportLanguage.allCases {
                for size in simpleSizes {
                    let root = bench.root(language).frame(minWidth: size.width, minHeight: size.height)
                    let shot = try drawSimple(
                        root, "road-\(name)-\(language.rawValue)-\(Int(size.width))", size: size, dark: false)
                    let picture = try #require(NSBitmapImageRep(data: shot.picture))
                    #expect(picture.size == size, "\(name): the frame does not fit")
                }
            }
        }
        try draw("choice")
        await bench.repair()
        try draw("permissions")
        await bench.finish()

        let plain = try await Bench()
        await plain.repair()
        try draw2(plain, "ready")
        plain.press(.save)
        _ = try await plain.write()
        try draw2(plain, "saved")
        await plain.finish()
    }

    private func draw2(_ bench: Bench, _ name: String) throws {
        for size in simpleSizes {
            let root = bench.root(.ru).frame(minWidth: size.width, minHeight: size.height)
            _ = try drawSimple(root, "road-\(name)-ru-\(Int(size.width))", size: size, dark: false)
        }
    }

    // MARK: Words

    @Test func theNameOfTheCopyIsTheSameInBothLanguages() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        for language in ReportLanguage.allCases {
            func name(_ source: URL) -> String {
                CopyTarget(source: source, mark: SourceMark(file), language: language, isRepaired: true).defaultName
            }
            #expect(name(folder.url.appending(path: "Бюджет.xlsx")) == "Бюджет (fixed).xlsx")
            let long = name(folder.url.appending(path: String(repeating: "Ж", count: 200) + ".xlsx"))
            #expect(long.utf8.count <= 255 && long.hasSuffix("Ж (fixed).xlsx"))
        }
    }

    @Test func aNameThatMayNotBeUsedIsNotShownAsTheResult() throws {
        let input = try RepairSamples.input(.choosing(RepairSamples.many), sheetName: RepairSamples.longName)
        guard case .choice(let choice)? = ContentPresenter(language: .en).screen(input) else {
            Issue.record("no choice")
            return
        }
        let row = try #require(choice.rows.first { $0.id == .sheetName })
        #expect(row.names.first?.error != nil && row.list.rows.first?.after == "\u{2014}")
    }

    @Test func theErrorOfACellIsInTheLanguageOfExcel() throws {
        let input = try RepairSamples.input(.choosing(RepairSamples.numerous))
        for (language, shown) in [(ReportLanguage.ru, "#ЧИСЛО!"), (.en, "#NUM!")] {
            let presenter = ContentPresenter(language: language)
            guard case .choice(let choice)? = presenter.screen(input) else {
                Issue.record("no choice")
                return
            }
            #expect(choice.rows.first?.list.rows.first?.after == shown)
            #expect(presenter.listFile(input).records.first?[2] == "#NUM!")
        }
    }

    @Test func theListIsNotWrittenOverTheWorkbook() throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let book = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let list = ContentListFile(name: "x", header: ["a"], records: [["=1"]])
        let link = folder.url.appending(path: "list.csv")
        try FileManager.default.linkItem(at: book, to: link)
        let before = try sha(book)
        for target in [book, link] {
            #expect(throws: ExportError.protectedTarget) {
                try RepairListWriter.write(list, to: target, sparing: [SourceMark(book)])
            }
        }
        #expect(try sha(book) == before)
        let other = folder.url.appending(path: "other.csv")
        try RepairListWriter.write(list, to: other, sparing: [SourceMark(book)])
        #expect(try Data(contentsOf: other) == ContentListCSV.data(list))
    }
}
