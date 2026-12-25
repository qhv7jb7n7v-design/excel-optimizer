import AppKit
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Card 1.1-07: the frame with the real screens of real books at every step.

/// The real service; the write ends with `error` when there is one.
private struct FailingWrite: OptimizationService {
    let inner: any OptimizationService
    let error: ExecutionError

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
    ) async throws(ExecutionError) -> ExecutionReport { throw error }
    func cancel() async { await inner.cancel() }
}

@MainActor private struct Stand {
    let folder: Workfolder
    let session: AnalysisSession
    let desk: SimpleDesk
    var model: OptimizationModel? { session.optimization }

    /// The books here are of a few kilobytes: by the thresholds of the app all of them are compact.
    init(
        _ fixture: String, excel: URL? = nil, excelSays: String? = nil,
        threshold: SimpleQuestions.Threshold = .zero, wrap: @escaping ServiceWrap = { $0 }
    ) async throws {
        let folder = try Workfolder()
        try await self.init(
            folder, try folder.copy(fixture), excel: excel, excelSays: excelSays, threshold: threshold, wrap: wrap)
    }

    init(
        _ folder: Workfolder, _ file: URL, excel: URL? = nil, excelSays: String? = nil,
        threshold: SimpleQuestions.Threshold = .zero, wrap: @escaping ServiceWrap = { $0 }
    ) async throws {
        self.folder = folder
        session = await openedSession(file, wrap: wrap).session
        desk = SimpleDesk(
            excel: ExcelOpener(application: { excel }, launch: { _, _ in excelSays }), threshold: threshold,
            flow: SimpleFlow(reading: .zero), reveal: { _ in })
        await model?.settle()
        refresh()
    }

    func refresh() {
        desk.refresh(model: model, mode: .simple, sourceSize: session.result?.file.size)
    }

    func press(_ action: SimpleAction) {
        desk.perform(action, session: session)
        refresh()
    }

    func root(_ language: ReportLanguage) throws -> SimpleRootView {
        let result = try #require(session.result)
        return SimpleRootView(
            context: SimpleContext(session: session, desk: desk),
            report: ReportPresenter(language: language).screen(result), policy: result.snapshot.policy,
            source: PlanSource(name: result.file.name.value, size: result.file.size), language: language)
    }

    /// The whole write to a place in the folder of the test; no panel.
    func write() async throws {
        let model = try #require(model)
        guard case .choosingTarget = model.phase else {
            Issue.record("no place is asked for: \(model.phase)")
            return
        }
        model.save(to: folder.url.appending(path: "Книга (оптимизировано).\(session.sourceURL?.pathExtension ?? "")"))
        refresh()
        await model.writeTask?.value
        refresh()
    }

    func draw(_ name: String, step: SimpleStep) throws {
        #expect(desk.step(of: model) == step, "\(name)")
        for language in ReportLanguage.allCases {
            for size in simpleSizes {
                // as the window does it: without the least width the text would be measured one letter wide
                let root = try root(language).frame(minWidth: size.width, minHeight: size.height)
                for dark in [false, true] {
                    let shot = try drawSimple(
                        root, "root-\(name)-\(language.rawValue)-\(Int(size.width))-\(dark ? "dark" : "light")",
                        size: size, dark: dark)
                    let picture = try #require(NSBitmapImageRep(data: shot.picture))
                    #expect(picture.size == size, "\(name): the frame does not fit")
                }
            }
        }
    }
}

private let signedBook = "META-001/pos_printer_settings_signed.xlsx"
private let printer = OpportunityID(rawValue: "META-001.printerSettings")

@MainActor @Suite(.serialized) struct RenderSimpleRootTests {
    @Test(arguments: [
        ("refused", "F-01/neg_lo_xls_biff8.xls"), ("noBook", "F-01/neg_random.xlsx"),
        ("addIn", "F-01/pos_xlam_addin.xlam"),
        ("macros", "RANGE-001/pos_macro_book.xlsm"), ("mayNotOpen", "GSHEET-001/pos_wont_open.xlsx"),
    ])
    func found(name: String, fixture: String) async throws {
        let stand = try await Stand(fixture)
        defer { stand.folder.remove() }
        try stand.draw("found-\(name)", step: .found)
        if ["refused", "noBook", "addIn"].contains(name) {
            let chrome = try stand.root(.en).shown.chrome
            #expect(chrome.primary?.action == .anotherBook && chrome.primary?.isEnabled == true)
        }
    }

    /// A gain of a few bytes and small questions: no "2.5 KB → 2.5 KB" and nothing to tick.
    @Test(arguments: [
        ("compactAlmost", signedBook, false), ("compactMayNotOpen", "GSHEET-001/pos_wont_open.xlsx", true),
        ("compactFormula", "A-09/pos_formula_arguments.xlsx", true),
    ])
    func almostNothingToTake(name: String, fixture: String, mayNotOpen: Bool) async throws {
        let stand = try await Stand(fixture, threshold: .standard)
        defer { stand.folder.remove() }
        try stand.draw("found-\(name)", step: .found)
        let shown = try stand.root(.en).shown
        #expect(shown.chrome.primary?.action == .anotherBook)
        #expect(!shown.chrome.steps.contains(.permissions), "a signature with no copy to consent to")
        guard case .found(let screen) = shown.screen else { return }
        let l = Localizer(language: .en)
        #expect((screen.sizeTitle ?? screen.title) == l.t(.simpleCompactTitle) && screen.sizes == nil)
        #expect(screen.lines.first?.text == l.t(.simpleCompactAlmost))
        #expect((screen.opening?.reasons.isEmpty == false) == mayNotOpen)
        // the advanced view still saves it
        #expect(stand.model?.canSave == true)
    }

    /// The copy itself is a book with nothing left to take.
    @Test func compact() async throws {
        let first = try await Stand("PKG-001/pos_weak_deflate.xlsx")
        defer { first.folder.remove() }
        first.press(.save)
        try await first.write()
        guard case .result(let report)? = first.model?.phase else {
            Issue.record("no copy")
            return
        }
        let stand = try await Stand(first.folder, report.target)
        try stand.draw("found-compact", step: .found)
        #expect(try stand.root(.en).shown.chrome.primary?.action == .anotherBook)
    }

    /// The way of a signed book to a saved copy, and Excel that does not open it.
    @Test func theWholeWay() async throws {
        let stand = try await Stand(signedBook, excel: URL(filePath: "/Excel.app"), excelSays: "The disk is gone.")
        defer { stand.folder.remove() }
        try stand.draw("found", step: .found)
        stand.press(.next)
        try stand.draw("permissions", step: .permissions)
        stand.press(.save)
        try stand.draw("permissions-hint", step: .permissions)
        stand.desk.toggle("signature", true, model: stand.model)
        stand.desk.toggle("printer", true, model: stand.model)
        await stand.model?.settle()
        try stand.draw("permissions-ticked", step: .permissions)
        stand.press(.save)
        try await stand.write()
        try stand.draw("saved", step: .copy)
        #expect(try stand.root(.en).shown.chrome.isDone)

        stand.press(.openInExcel)
        #expect(try await until { stand.desk.excelFailure != nil })
        try stand.draw("saved-excelFailed", step: .copy)
        stand.press(.anotherBook)
        #expect(stand.session.isEmpty && stand.desk.excelFailure == nil)
    }

    @Test func writing() async throws {
        let reached = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let stand = try await Stand("RANGE-001/pos_tail_rows.xlsx") {
            BlockingAtValidation(inner: $0, reached: reached, go: go)
        }
        defer { stand.folder.remove() }
        stand.press(.save)
        let model = try #require(stand.model)
        model.save(to: stand.folder.url.appending(path: "copy.xlsx"))
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                reached.wait()
                done.resume()
            }
        }
        #expect(
            try await until {
                if case .writing(let progress) = model.phase { progress.phase == .validating } else { false }
            })
        stand.refresh()
        try stand.draw("writing", step: .copy)
        #expect(try stand.root(.en).shown.chrome.back?.action == .cancelWrite)
        go.signal()
        await model.writeTask?.value
    }

    /// L2 names the operation: the button leaves out exactly that one, with the consent that is left. It names none: only
    /// the compression is left.
    @Test(arguments: [true, false])
    func theCheckRefuses(isNamed: Bool) async throws {
        let report = L2Report(
            sheetsChecked: 1,
            differences: [L2Difference(part: PartName(rawValue: "xl/worksheets/sheet1.xml"), check: .content, row: 5)],
            suspects: isNamed ? [printer] : [])
        let stand = try await Stand(signedBook) { FailingWrite(inner: $0, error: .semanticsChanged(report)) }
        defer { stand.folder.remove() }
        stand.press(.next)
        stand.desk.toggle("signature", true, model: stand.model)
        stand.desk.toggle("printer", true, model: stand.model)
        stand.press(.save)
        try await stand.write()
        let way = isNamed ? SimpleRetry.without(printer) : .packOnly
        #expect(try stand.root(.en).shown.chrome.primary?.action == .retry(way))
        try stand.draw(isNamed ? "failed-without" : "failed-packOnly", step: .copy)
        stand.press(.retry(way))
        #expect(stand.model?.selection.contains(printer) == false)
        try await stand.write()
        // only the compression was in the second copy: nothing more to leave out
        #expect(try stand.root(.en).shown.chrome.primary == nil)
        #expect(try stand.root(.en).shown.chrome.back?.action == .back)
    }
}
