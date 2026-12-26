import Foundation
import Observation
import XLCore
import XLModules
import XLReport

/// Why there is neither a report nor a running analysis. Words for it come from the views.
public enum IntakeNotice: Sendable, Equatable {
    case folder
    case notAFile  // a URL of another scheme, e.g. from `onOpenURL`
    case analysisFailed  // the service threw; a failure of one module is part of the report
}

/// One window: takes a file, runs the analysis, keeps its result (design 1.7 §2, §3).
@MainActor @Observable
public final class AnalysisSession {
    public enum State: Sendable {
        case empty
        case analyzing(AnalysisProgress)
        case report(AnalysisResult)  // also for a refused file: the policy of the snapshot says so
        case notice(IntakeNotice)
    }

    /// Starts the access to a file the user chose and returns what ends it.
    typealias Access = @Sendable (URL) -> @Sendable () -> Void
    /// The service of the optimization of a file: its preflight result and the path it was opened from.
    typealias OptimizationFactory = @Sendable (PreflightResult, URL) -> any OptimizationService
    /// The repair of a file Excel may not open, from the same two; nil: this one is not for us to repair.
    typealias RepairFactory = @Sendable (PreflightResult, URL, ContentMode) -> (any ContentRepairing)?
    /// The service of the optimization of a corrected workbook, with what was agreed to before the repair.
    typealias CorrectedFactory = @Sendable (RepairedBook, Set<WriteConfirmation>) -> any OptimizationService

    public private(set) var state: State = .empty
    /// Set when several files came at once and only the first one was opened: how many came.
    public private(set) var openedFirstOf: Int?
    /// Something that is not a file came over a report or a running analysis, which stay.
    public private(set) var refused: IntakeNotice?
    /// The name of a file the disk has not answered about for a while (a network volume that is slow or hung):
    /// the screen says so and offers "Cancel"; what is on the screen stays until the answer (review small-0.3.1, В-2).
    public private(set) var opening: String?
    /// Which file the report on the screen is of.
    @ObservationIgnored private(set) var source: SourceMark?
    /// The optimization of the file of the report on the screen: made when the report has an open package, gone
    /// with the file (design 2.7 §4). nil for a refused file, and for one that is to be repaired until it is: a copy
    /// that keeps a known reason not to open is not made (design 7.2). Then it is that of the corrected workbook.
    public var optimization: OptimizationModel? {
        guard let repair else { return current }
        guard case .repaired = repair.state else { return nil }
        return corrected
    }
    /// Of the file as it is; waits while the workbook is adapted by choice.
    private var current: OptimizationModel?
    /// Of the corrected workbook.
    private var corrected: OptimizationModel?
    /// Of the corrected workbook, kept for its report after the file is gone.
    @ObservationIgnored private(set) var repairedPreflight: PreflightResult?
    /// Of a file Excel may not open; nil for any other, and as long as there is nobody to repair it.
    public private(set) var repair: ContentModel?
    /// The replacements for a workbook of Google Sheets that Excel opens as it is; `repair` too once the person has
    /// chosen them. nil: none.
    public private(set) var adaptation: ContentModel?
    /// Where the file of the report was opened from, kept in memory only while the report is on the screen
    /// (design 2.7 O-1): the save panel opens in its folder and names the copy after it; "analyze again" uses it.
    @ObservationIgnored private(set) var sourceURL: URL?
    /// The language of the screen and of the Markdown export.
    public let language: ReportLanguage

    @ObservationIgnored private let service: any AnalysisService
    @ObservationIgnored private let access: Access
    @ObservationIgnored private let makeOptimization: OptimizationFactory
    @ObservationIgnored private let makeRepair: RepairFactory?
    @ObservationIgnored private let makeCorrected: CorrectedFactory
    /// Ends the access to the file; kept while the report is on the screen, because the copy is made from it
    /// (O-1): no URL is stored for later and no bookmark is made. Called once.
    @ObservationIgnored private var release: (@Sendable () -> Void)?
    /// The number of the current run: what an older one sends or returns is dropped.
    @ObservationIgnored private var generation = 0
    /// The analysis started last.
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    /// The look at the file that precedes an analysis: the disk is asked off the main actor (a network volume that
    /// hangs must not freeze the window). It ends together with the analysis it started.
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    /// The number of the last `open`: a look at the file that is not the last is dropped.
    @ObservationIgnored private var probeTicket = 0
    /// Raises `opening` when the look at the file takes longer than `openingDelay`.
    @ObservationIgnored private var openingTimer: Task<Void, Never>?
    @ObservationIgnored private let openingDelay: Duration
    @ObservationIgnored private let look: @Sendable (URL) -> FileFacts
    /// The last `open` with everything it started; tests wait for it.
    @ObservationIgnored var task: Task<Void, Never>? { probeTask ?? analysisTask }

    public convenience init(service: any AnalysisService = RunnerService(), language: ReportLanguage) {
        self.init(service: service, language: language, corrected: .shared)
    }

    /// The session of the program with its corrected files in `corrected`. A test that counts them has a place of its
    /// own: other tests of the same process repair workbooks too.
    convenience init(
        service: any AnalysisService = RunnerService(), language: ReportLanguage, corrected: RepairWorkspace
    ) {
        self.init(
            service: service, language: language, access: Self.securityScope,
            repair: { Self.repairSession($0, $1, $2, in: corrected) })
    }

    /// The repair of the program. nil: no copy of this file may be written (.xlsb, Strict, an add-in), and the ordinary
    /// way says why. Only looks at what is known already; the work is not on the main actor.
    nonisolated static func repairSession(
        _ source: PreflightResult, _ url: URL, _ mode: ContentMode,
        in workspace: RepairWorkspace = .shared
    ) -> (any ContentRepairing)? {
        try? RepairSession(
            source: source, sourceURL: url, fixer: WorkbookFixer(mode: mode), optimizers: ModuleCatalog.optimizers05,
            audit: OpeningAudit { ProblemCatalog.topic(of: $0) == .opening }, workspace: workspace)
    }

    /// `repair`: nil only in tests, where nobody repairs.
    init(
        service: any AnalysisService, language: ReportLanguage, access: @escaping Access,
        optimization: @escaping OptimizationFactory = { SessionService(preflight: $0, sourceURL: $1) },
        repair: RepairFactory? = nil,
        corrected: @escaping CorrectedFactory = { SessionService(repaired: $0, granted: $1) },
        openingDelay: Duration = .milliseconds(300), look: @escaping @Sendable (URL) -> FileFacts = { FileFacts($0) }
    ) {
        self.openingDelay = openingDelay
        self.look = look
        self.service = service
        self.language = language
        self.access = access
        self.makeOptimization = optimization
        self.makeRepair = repair
        self.makeCorrected = corrected
    }

    /// A closed window stops what it started: the analysis, and the optimization with a write that may be on its
    /// way (design 2.7 §3.5): the model is told, it does not wait to be freed.
    isolated deinit {
        analysisTask?.cancel()
        probeTask?.cancel()
        openingTimer?.cancel()
        current?.shutDown()
        corrected?.shutDown()
        repair?.shutDown()
        adaptation?.shutDown()
        release?()
    }

    /// One file at a time: the first of `urls`. A running analysis is cancelled. No URL is kept after the
    /// analysis, no bookmark is made.
    public func open(_ urls: [URL]) {
        guard let file = urls.first else { return }
        if optimization?.isWriting == true {
            optimization?.noteFileWhileWriting()  // a copy is being written: wait or cancel it (design 2.7 §3.5)
            return
        }
        guard file.isFileURL else {
            refuse(.notAFile)
            return
        }
        let release = access(file)
        probeTicket += 1
        let ticket = probeTicket
        let count = urls.count
        opening = nil
        openingTimer?.cancel()
        let delay = openingDelay
        openingTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, ticket == probeTicket else { return }
            opening = file.lastPathComponent
        }
        let look = look
        probeTask = Task { [weak self] in
            // the questions to the disk (folder? size? which file?) are answered off the main actor
            let facts = await OffMain.run { look(file) }
            // the window is not held while the analysis runs: a closed window must be freed and stop it
            guard let analysis = self?.proceed(facts, file: file, count: count, ticket: ticket, release: release)
            else {
                if self == nil { release() }
                return
            }
            await analysis.value
        }
    }

    /// What follows the look at the file: nothing (the file was dropped or refused) or the analysis that began.
    private func proceed(
        _ facts: FileFacts?, file: URL, count: Int, ticket: Int, release: @escaping @Sendable () -> Void
    ) -> Task<Void, Never>? {
        guard ticket == probeTicket else {
            release()  // overtaken by a later file, which owns the waiting now
            return nil
        }
        openingTimer?.cancel()
        opening = nil
        guard let facts else {
            release()  // cancelled
            return nil
        }
        if let optimization, optimization.isChoosing {
            release()  // the user is at a sheet or a panel of the copy: it is not taken away from them
            return nil
        }
        if optimization?.isWriting == true {
            release()  // a write began while the disk was asked
            optimization?.noteFileWhileWriting()
            return nil
        }
        if facts.isDirectory {
            release()
            refuse(.folder)
            return nil
        }
        supersede()
        // a file that cannot be looked at goes on: Preflight says why as a finding
        openedFirstOf = count > 1 ? count : nil
        start(file, size: facts.size, mark: facts.mark, release: release)
        return analysisTask
    }

    /// What the disk says about a file that is opened: a folder or not, its size, which file it is.
    struct FileFacts: Sendable {
        let isDirectory: Bool
        let size: Int64?
        let mark: SourceMark

        init(isDirectory: Bool, size: Int64?, mark: SourceMark) {
            self.isDirectory = isDirectory
            self.size = size
            self.mark = mark
        }

        init(_ file: URL) {
            let values = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            isDirectory = values?.isDirectory == true
            size = values?.fileSize.map(Int64.init)
            mark = SourceMark(file)
        }
    }

    /// Stops a running analysis or closes a notice. A report stays.
    public func cancel() {
        if opening != nil {
            // the disk is still being asked: forget the file, the screen stays as it was
            probeTicket += 1
            probeTask?.cancel()
            openingTimer?.cancel()
            opening = nil
            return
        }
        switch state {
        case .analyzing, .notice:
            probeTicket += 1  // a look at a file that is on its way is dropped
            supersede()
            state = .empty
        case .empty, .report:
            break
        }
    }

    /// Back to the empty window: the report, its optimization and a file on its way are gone. Not during a write and not
    /// at a sheet or a panel of the copy: the user ends those first.
    public func close() {
        guard optimization?.isWriting != true, optimization?.isChoosing != true else { return }
        end()
    }

    /// The window is closed: all that `deinit` does, and at once. SwiftUI keeps the state of a closed window, and with it
    /// this session, as long as the program runs; the corrected file of a repair, a copy of somebody's data, and the
    /// access to the original must not stay that long. A write is cancelled (design 2.7 §3.5). A window that is
    /// shown again is an empty one.
    func windowClosed() { end() }

    private func end() {
        probeTicket += 1  // a look at a file that is on its way is dropped
        probeTask?.cancel()
        openingTimer?.cancel()
        opening = nil
        supersede()
        source = nil
        state = .empty
    }

    /// A missed drop does not take the report or the analysis away.
    private func refuse(_ notice: IntakeNotice) {
        switch state {
        case .analyzing, .report:
            refused = notice
        case .empty, .notice:
            supersede()
            state = .notice(notice)
        }
    }

    private func supersede() {
        analysisTask?.cancel()
        current?.shutDown()
        current = nil
        corrected?.shutDown()
        corrected = nil
        repair?.shutDown()
        repair = nil
        adaptation?.shutDown()
        adaptation = nil
        repairedPreflight = nil
        sourceURL = nil
        // a running analysis reads the file until it ends: its own task ends the access then (see `finish`)
        if case .analyzing = state {} else { release?() }
        release = nil
        generation += 1
        openedFirstOf = nil
        refused = nil
    }

    private func start(_ file: URL, size: Int64?, mark: SourceMark, release: @escaping @Sendable () -> Void) {
        let run = generation
        let once = Once(release)
        self.release = once.call
        state = .analyzing(
            AnalysisProgress(fileName: file.lastPathComponent, fileSize: size, modules: service.modules))
        // the callback comes from the tasks of the modules; the stream brings the events to the main actor
        let (events, continuation) = AsyncStream.makeStream(of: AnalysisEvent.self)
        let reader = Task { [weak self] in
            for await event in events { self?.receive(event, of: run) }
        }
        analysisTask = Task { [weak self, service] in
            let outcome: State
            do {
                outcome = .report(try await service.run(file) { continuation.yield($0) })
            } catch is CancellationError {
                outcome = .empty
            } catch {
                outcome = .notice(.analysisFailed)
            }
            continuation.finish()
            await reader.value
            if let self {
                self.finish(outcome, of: run, file: file, source: mark, release: once)
            } else {
                once.call()
            }
        }
    }

    private func receive(_ event: AnalysisEvent, of run: Int) {
        guard run == generation, case .analyzing(var progress) = state else { return }
        progress.apply(event)
        state = .analyzing(progress)
    }

    private func finish(_ outcome: State, of run: Int, file: URL, source mark: SourceMark, release once: Once) {
        guard run == generation else {
            once.call()
            return
        }
        source = mark
        state = outcome
        if case .report(let result) = outcome, let preflight = result.preflight, result.snapshot.policy.canAnalyze {
            // the access stays: the copy is read from the file (O-1)
            sourceURL = file
            let findings = result.snapshot.modules.flatMap(\.findings)
            let opening = findings.filter { ProblemCatalog.topic(of: $0) == .opening }
            let hasAdaptable = findings.contains { ProblemCatalog.isAdaptable($0.code.rawValue) }
            // a repair asks for nothing that Excel can open the workbook without: what else Google left is another list
            let mode: ContentMode = Self.isOfGoogle(opening) ? .adapt : .repair
            if !opening.isEmpty, preflight.policy.repairable != nil,
                let repairing = makeRepair?(preflight, file, mode)
            {
                repair = makeRepairModel(
                    repairing, of: result, preflight, expected: mode, leavesGoogle: mode == .repair && hasAdaptable)
                return
            }
            // the report of A-05 goes with it: the plan reads no sheet for what the analysis already knows
            current = OptimizationModel(
                service: makeOptimization(preflight, file), source: mark, analyzed: AnalyzedRanges(result.snapshot),
                opening: opening, isOpeningChecked: OpeningWarning.isChecked(result.snapshot.modules))
            if opening.isEmpty, hasAdaptable, let repairing = makeRepair?(preflight, file, .adapt) {
                adaptation = makeRepairModel(repairing, of: result, preflight, isOptional: true, expected: .adapt)
            }
        } else {
            once.call()
            release = nil
        }
    }

    // MARK: The repair

    private func makeRepairModel(
        _ repairing: any ContentRepairing, of result: AnalysisResult, _ preflight: PreflightResult,
        isOptional: Bool = false, expected: ContentMode, leavesGoogle: Bool = false
    ) -> ContentModel {
        let model = ContentModel(
            repairing: repairing,
            hasMacros: SimplePresenter.hasMacros(ReportPresenter(language: language).screen(result)),
            isSigned: preflight.policy.writeConfirmations.contains(.signedPackage),
            isOptional: isOptional, expected: expected, leavesGoogle: leavesGoogle)
        model.onBook = { [weak self] in self?.take($0) }
        return model
    }

    /// The corrected workbook is optimized like any other; it may also be saved as it is.
    private func take(_ book: RepairedBook?) {
        corrected?.shutDown()
        corrected = nil
        repairedPreflight = book?.preflight
        guard let book, let repair, let source, case .report(let result) = state else { return }
        let model = OptimizationModel(
            service: makeCorrected(book, repair.isSigned ? [.signedPackage] : []),
            source: source, analyzed: AnalyzedRanges(result.snapshot),
            repaired: RepairedSizes(source: book.report.sourceSize, corrected: book.report.correctedSize),
            renamed: Self.sheetNames(of: book.preflight))
        model.onSaved = { [weak repair] in repair?.releaseFile() }
        model.onRepairAgain = { [weak repair] in repair?.repairAgain() }
        corrected = model
    }

    /// Only the formulas of Google Sheets keep Excel from opening it, as far as the findings tell: `ROUND(A1)` is
    /// among the causes of others too.
    static func isOfGoogle(_ opening: [Finding]) -> Bool {
        let codes = Set(opening.map(\.code.rawValue))
        return codes.contains("GSHEET-001.mayNotOpen")
            && codes.isSubset(of: ["GSHEET-001.mayNotOpen", "A-09.missingArgument", "A-09.argumentCount"])
    }

    /// Whether "Adapt for Excel" may be pressed: not over a write, a sheet or a panel of the ordinary copy.
    var canAdapt: Bool {
        adaptation?.isOffered == true && repair == nil && current?.isWriting != true && current?.isChoosing != true
    }

    /// The person has chosen the replacements: from here on it is the road of a repair.
    func adapt() {
        guard canAdapt else { return }
        repair = adaptation
    }

    /// Back from the checkboxes to the workbook as it is; the ticks stay for the next time. False: there is no such
    /// way from here.
    @discardableResult
    func leaveAdaptation() -> Bool {
        guard let repair, repair === adaptation else { return false }
        switch repair.state {
        case .choosing, .blocked, .failed(nil, _): self.repair = nil
        case .listing, .working, .repaired, .failed: return false
        }
        return true
    }

    /// Whether `returnToBook` has a way to go: the replacements are made, and nothing is being written.
    var canReturnToBook: Bool {
        guard let repair, repair === adaptation, case .repaired = repair.state, let corrected else { return false }
        return !corrected.isWriting && !corrected.isChoosing
    }

    /// "Go Back to the Workbook without the Changes" of the advanced view: both steps back of the simple one at once.
    /// The ticks and the corrected file stay for the next time.
    func returnToBook() {
        guard canReturnToBook else { return }
        repair?.back()
        leaveAdaptation()
    }

    private static func sheetNames(of preflight: PreflightResult) -> [PartName: String] {
        let named = (preflight.context?.sheets.entries ?? []).compactMap { entry -> (PartName, String)? in
            guard let part = entry.part, case .value(let name) = entry.name else { return nil }
            return (part, name.value)
        }
        return Dictionary(named, uniquingKeysWith: { first, _ in first })
    }

    /// Name, folder and checks of the place of the optimized copy; nil when the file has no optimization.
    var copyTarget: CopyTarget? {
        guard optimization != nil, let sourceURL, let source else { return nil }
        return CopyTarget(source: sourceURL, mark: source, language: language, isRepaired: repair != nil)
    }

    /// Analyzes the file of the report again (the action of an error that the file itself caused).
    func reopenSource() {
        guard let sourceURL, optimization?.isWriting != true else { return }
        open([sourceURL])
    }

    /// Ends the access once, whoever comes first: the end of the window, a new file, an analysis without a report.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?

        init(_ action: @escaping @Sendable () -> Void) {
            self.action = action
        }

        func call() {
            lock.lock()
            let current = action
            action = nil
            lock.unlock()
            current?()
        }
    }

    /// In the sandbox a file from a drop or a panel may need this; for any other URL it does nothing.
    private static let securityScope: Access = { file in
        let started = file.startAccessingSecurityScopedResource()
        return {
            if started { file.stopAccessingSecurityScopedResource() }
        }
    }
}
