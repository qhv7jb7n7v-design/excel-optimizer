import Foundation
import Observation
import XLCore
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

    public private(set) var state: State = .empty
    /// Set when several files came at once and only the first one was opened: how many came.
    public private(set) var openedFirstOf: Int?
    /// Something that is not a file came over a report or a running analysis, which stay.
    public private(set) var refused: IntakeNotice?
    /// Which file the report on the screen is of.
    @ObservationIgnored private(set) var source: SourceMark?
    /// The language of the screen and of the Markdown export.
    public let language: ReportLanguage

    @ObservationIgnored private let service: any AnalysisService
    @ObservationIgnored private let access: Access
    /// The number of the current run: what an older one sends or returns is dropped.
    @ObservationIgnored private var generation = 0
    /// The last analysis started; tests wait for it.
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    public convenience init(service: any AnalysisService = RunnerService(), language: ReportLanguage) {
        self.init(service: service, language: language, access: Self.securityScope)
    }

    init(service: any AnalysisService, language: ReportLanguage, access: @escaping Access) {
        self.service = service
        self.language = language
        self.access = access
    }

    deinit {
        task?.cancel()  // a closed window does not go on reading
    }

    /// One file at a time: the first of `urls`. A running analysis is cancelled. No URL is kept after the
    /// analysis, no bookmark is made.
    public func open(_ urls: [URL]) {
        guard let file = urls.first else { return }
        guard file.isFileURL else {
            refuse(.notAFile)
            return
        }
        let release = access(file)
        let values = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if values?.isDirectory == true {
            release()
            refuse(.folder)
            return
        }
        supersede()
        // a file that cannot be looked at goes on: Preflight says why as a finding
        openedFirstOf = urls.count > 1 ? urls.count : nil
        start(file, size: values?.fileSize.map(Int64.init), release: release)
    }

    /// Stops a running analysis or closes a notice. A report stays.
    public func cancel() {
        switch state {
        case .analyzing, .notice:
            supersede()
            state = .empty
        case .empty, .report:
            break
        }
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
        task?.cancel()
        generation += 1
        openedFirstOf = nil
        refused = nil
    }

    private func start(_ file: URL, size: Int64?, release: @escaping @Sendable () -> Void) {
        let run = generation
        let mark = SourceMark(file)
        state = .analyzing(
            AnalysisProgress(fileName: file.lastPathComponent, fileSize: size, modules: service.modules))
        // the callback comes from the tasks of the modules; the stream brings the events to the main actor
        let (events, continuation) = AsyncStream.makeStream(of: AnalysisEvent.self)
        let reader = Task { [weak self] in
            for await event in events { self?.receive(event, of: run) }
        }
        task = Task { [weak self, service] in
            let outcome: State
            do {
                outcome = .report(try await service.run(file) { continuation.yield($0) })
            } catch is CancellationError {
                outcome = .empty
            } catch {
                outcome = .notice(.analysisFailed)
            }
            release()
            continuation.finish()
            await reader.value
            self?.finish(outcome, of: run, source: mark)
        }
    }

    private func receive(_ event: AnalysisEvent, of run: Int) {
        guard run == generation, case .analyzing(var progress) = state else { return }
        progress.apply(event)
        state = .analyzing(progress)
    }

    private func finish(_ outcome: State, of run: Int, source mark: SourceMark) {
        guard run == generation else { return }
        source = mark
        state = outcome
    }

    /// In the sandbox a file from a drop or a panel may need this; for any other URL it does nothing.
    private static let securityScope: Access = { file in
        let started = file.startAccessingSecurityScopedResource()
        return {
            if started { file.stopAccessingSecurityScopedResource() }
        }
    }
}
