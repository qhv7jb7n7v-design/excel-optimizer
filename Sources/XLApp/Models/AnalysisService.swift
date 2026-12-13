import Foundation
import XLCore
import XLModules

/// What the session needs from the core; tests hand in stubs (design 1.7 §3).
public protocol AnalysisService: Sendable {
    /// The modules a run goes through, sorted: the total of the progress.
    var modules: [ModuleID] { get }

    /// Analyzes one file, read-only. `progress` is called from any task, also after a cancellation.
    func run(_ file: URL, progress: @escaping @Sendable (AnalysisEvent) -> Void) async throws -> AnalysisResult
}

/// `AnalysisRunner` with the modules of the release.
public struct RunnerService: AnalysisService {
    private let analyzers: [any Analyzer]
    private let limits: ReadLimits

    public init(analyzers: [any Analyzer] = ModuleCatalog.release01, limits: ReadLimits = ReadLimits()) {
        self.analyzers = analyzers
        self.limits = limits
    }

    public var modules: [ModuleID] {
        Set(analyzers.map { $0.id }).sorted()
    }

    public func run(
        _ file: URL, progress: @escaping @Sendable (AnalysisEvent) -> Void
    ) async throws -> AnalysisResult {
        let runner = AnalysisRunner(analyzers: analyzers, limits: limits, log: SilentLog())
        return try await runner.run(file, progress: progress)
    }
}

/// The app keeps no log: a message of the core may quote the file (NFR-6).
private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}
