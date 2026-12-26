import Foundation
import SwiftUI
import Synchronization
import Testing
import XLCore
import XLReport

@testable import XLApp

/// Answers for the user at the save panel: what it returns, and what it was asked and told.
@MainActor
final class StubPanel: SavePanel {
    var answers: [URL?]
    private(set) var requests: [SavePanelRequest] = []
    private(set) var refusals: [(title: String, message: String)] = []

    init(_ answers: [URL?]) { self.answers = answers }

    func choose(_ request: SavePanelRequest) async -> URL? {
        requests.append(request)
        return answers.isEmpty ? nil : answers.removeFirst()
    }

    func refuse(title: String, message: String) async {
        refusals.append((title, message))
    }
}

/// The real service; `execute` stops inside the first `validating` event, when the temporary file is whole
/// and on the disk, until the test lets it go.
struct BlockingAtValidation: OptimizationService {
    let inner: any OptimizationService
    let reached: DispatchSemaphore
    let go: DispatchSemaphore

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
        let once = OnceFlag()
        // The wait below blocks its thread. It must not be a thread of the shared pool of Swift: with a few
        // cores (a CI runner) several such tests would hold the whole pool, and the sleeps and the other writes
        // that the tests need to go on would never get a thread. So the write runs on a queue of its own.
        let outcome: Result<ExecutionReport, ExecutionError> = await withTaskExecutorPreference(BlockingWork.executor) {
            do throws(ExecutionError) {
                return .success(
                    try await inner.execute(selection, granted: granted, to: target) { phase, done, total in
                        progress(phase, done, total)
                        if phase == .validating, once.take() {
                            reached.signal()
                            go.wait()
                        }
                    })
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }
    func cancel() async { await inner.cancel() }
}

/// Runs the jobs of a task on a concurrent dispatch queue, not on the cooperative pool: a job that waits for a
/// semaphore holds a thread of this queue only.
final class BlockingWork: TaskExecutor {
    static let executor = BlockingWork()
    private let queue = DispatchQueue(label: "xlopt.tests.blocking-work", attributes: .concurrent)

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        queue.async { unowned.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

final class OnceFlag: Sendable {
    private let taken = Mutex(false)
    func take() -> Bool {
        taken.withLock { value in
            let first = !value
            value = true
            return first
        }
    }
}

/// The `<target>.xlopt-<uuid>.tmp` files of this target name that the writer has on the disk now (the system
/// temp folder of replacements); the name is the test's own, so writes of other tests do not count.
private func temporaryWrites(of target: String) -> Set<String> {
    let probe = try? FileManager.default.url(
        for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: FileManager.default.temporaryDirectory,
        create: true)
    guard let probe else { return [] }
    defer { try? FileManager.default.removeItem(at: probe) }
    let root = probe.deletingLastPathComponent()
    let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    var found: Set<String> = []
    while let url = walker?.nextObject() as? URL {
        let name = url.lastPathComponent
        if name.hasPrefix(target + ".xlopt-"), name.hasSuffix(".tmp") { found.insert(url.path) }
    }
    return found
}

@MainActor
@Suite struct OptimizeFlowTests {
    private func flow(_ session: AnalysisSession, _ model: OptimizationModel, _ panel: StubPanel) throws
        -> OptimizeSaveFlow
    {
        OptimizeSaveFlow(model: model, target: try #require(session.copyTarget), panel: panel, language: .en)
    }

    @Test func confirmationThenPanelThenWriteThenResult() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("META-001/pos_printer_settings.xlsx")
        let before = try sha(file)
        let (session, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        let printer = try #require(
            model.proposal?.opportunities.first { $0.confirmations.contains(.printerSettingsReset) })
        model.toggle(printer.id)
        await model.settle()

        // 1. the sheet: the words come from the presenter, "Continue" needs every tick
        model.requestSave()
        guard case .confirming(let required) = model.phase, let proposal = model.proposal else {
            Issue.record("phase \(model.phase)")
            return
        }
        let sheet = ConfirmationPresenter(language: .en).presentation(
            of: required, sheets: proposal.printerSheetCount(for: model.selection))
        #expect(sheet.items.map(\.confirmation).contains(.printerSettingsReset))
        #expect(!sheet.isComplete(granted: []))
        #expect(sheet.isComplete(granted: Set(required)))
        model.confirm(Set(required))

        // 2. the panel: name, extension and folder come from the source
        let target = folder.url.appending(path: "copy.xlsx")
        let panel = StubPanel([target])
        await (try flow(session, model, panel)).run()
        let request = try #require(panel.requests.first)
        #expect(request.name == "pos_printer_settings (optimized).xlsx")
        #expect(request.fileExtension == "xlsx")
        #expect(request.directory.standardizedFileURL.path == folder.url.standardizedFileURL.path)
        #expect(panel.refusals.isEmpty)

        // 3. the write and the result
        guard case .writing = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        await model.writeTask?.value
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(report.l1.passed)
        #expect(try sha(file) == before)
        for language in ReportLanguage.allCases {
            let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)
            #expect(screen.fileName == "copy.xlsx")
        }
    }

    @Test func cancellingThePanelGoesBackToThePlanAndWritesNothing() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (session, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        model.requestSave()

        let panel = StubPanel([nil])
        await (try flow(session, model, panel)).run()

        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["pos_calcchain.xlsx"])
    }

    @Test func theSourceAndAForeignExtensionAreRefusedWithWordsAndThePanelOpensAgain() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let link = folder.url.appending(path: "link.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let (session, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        model.requestSave()

        let good = folder.url.appending(path: "copy.xlsx")
        let panel = StubPanel([file, link, folder.url.appending(path: "copy.xlsm"), good])
        await (try flow(session, model, panel)).run()

        #expect(panel.requests.count == 4)
        #expect(panel.refusals.count == 3)
        let target = try #require(session.copyTarget)
        #expect(panel.refusals[0].message == target.text(.isSource))
        #expect(panel.refusals[1].message == target.text(.isSource))
        #expect(panel.refusals[2].message == target.text(.wrongExtension(expected: "xlsx")))
        #expect(panel.refusals[2].message.contains(".xlsx"))
        // nothing was written for a refusal: the write started only for the good place
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted() == [
                "copy.xlsx", "link.xlsx", "pos_calcchain.xlsx",
            ])
    }

    @Test func aRefusalLeavesNoCopyAndNoFailureScreenWhileThePanelStillAsks() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (session, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        model.requestSave()

        let panel = StubPanel([file, nil])  // refused once, then the user cancels
        await (try flow(session, model, panel)).run()

        #expect(panel.refusals.count == 1)
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["pos_calcchain.xlsx"])
    }

    /// Closing the window is a cancel without a question (design 2.7 §3.5).
    @Test(arguments: [false, true])
    func cancellingTheWriteRemovesTheTemporaryFileAndLeavesNoCopy(byClosing: Bool) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let reached = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let (session, found) = await openedSession(file) {
            BlockingAtValidation(inner: $0, reached: reached, go: go)
        }
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        let name = "cancelled-\(UUID().uuidString).xlsx"
        let target = folder.url.appending(path: name)
        await (try flow(session, model, StubPanel([target]))).run()

        // the writer is inside the check of the result: the temporary file is whole and on the disk
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                reached.wait()
                done.resume()
            }
        }
        let during = temporaryWrites(of: name)
        #expect(during.count == 1, "\(during)")
        #expect(try await until { if case .writing(let p) = model.phase { p.phase == .validating } else { false } })
        if byClosing {
            await hostedWindow(session).close()
            #expect(session.optimization == nil)
        } else {
            model.cancelWrite()
        }
        go.signal()
        await model.writeTask?.value

        if !byClosing {
            guard case .plan = model.phase else {
                Issue.record("phase \(model.phase)")
                return
            }
            #expect(model.notice == .writeCancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(temporaryWrites(of: name).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["pos_calcchain.xlsx"])
    }

    @Test func commandSIsThereOnlyWhileThePlanCanBeSaved() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (_, found) = await openedSession(file)
        let model = try #require(found)

        #expect(OptimizeFlow.saveAction(for: nil) == nil)
        #expect(OptimizeFlow.saveAction(for: model) == nil)  // the plan is still loading
        await model.settle()
        let action = try #require(OptimizeFlow.saveAction(for: model))

        for id in model.selection { model.toggle(id) }  // nothing selected
        #expect(OptimizeFlow.saveAction(for: model) == nil)
        for id in model.proposal?.defaultSelection ?? [] { model.toggle(id) }
        await model.settle()

        action.run()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(OptimizeFlow.saveAction(for: model) == nil)  // off the plan: ⌘S does nothing
    }

    @Test(arguments: [ExecutionPhase.verifyingSource, .writing, .validating, .committing], ReportLanguage.allCases)
    func theProgressNamesTheStepAndOnlyTheCommitCannotBeCancelled(
        phase: ExecutionPhase, language: ReportLanguage
    ) {
        let screen = WriteProgressScreen(WriteProgress(phase: phase, done: 50, total: 200), language: language)

        #expect(!screen.step.isEmpty && !screen.step.hasPrefix("ui."))
        #expect(screen.canCancel == (phase != .committing))
        #expect(screen.fraction == (phase == .committing ? nil : 0.25))
        #expect(screen.spoken.hasPrefix(screen.step))
        let empty = WriteProgressScreen(WriteProgress(phase: phase, done: 0, total: 0), language: language)
        #expect(empty.fraction == nil)
        #expect(rendered(OptimizeProgressView(screen: screen, cancel: {})) != nil)
    }

    @Test(arguments: ReportLanguage.allCases)
    func theSheetDrawsInBothLanguages(language: ReportLanguage) {
        let presentation = ConfirmationPresenter(language: language).presentation(
            of: WriteConfirmation.allCases, sheets: 2)
        let sheet = OptimizeConfirmSheet(
            presentation: presentation, text: ReportText(language: language), proceed: { _ in }, cancel: {})
        #expect(rendered(sheet) != nil)
        #expect(!ReportText(language: language)(.optimizeConfirmSheetTitle).hasPrefix("ui."))
    }

    @Test(arguments: ReportLanguage.allCases)
    func theSectionDrawsTheWriteTheResultAndTheError(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let gate = Latch()
        let entered = Latch()
        let (_, found) = await openedSession(file) { Waiting(inner: $0, entered: entered, gate: gate) }
        let model = try #require(found)
        await model.settle()
        let context = OptimizeContext(
            model: model, source: PlanSource(name: "pos_calcchain.xlsx", size: nil), showInFinder: { _ in })
        let text = ReportText(language: language)

        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await entered.wait()
        #expect(rendered(OptimizeSection(context: context, text: text)) != nil)  // writing
        await gate.open()
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(rendered(OptimizeSection(context: context, text: text)) != nil)  // result

        model.backToPlan()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsm"))  // a foreign extension
        guard case .failed = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(rendered(OptimizeSection(context: context, text: text)) != nil)  // error
    }
}
