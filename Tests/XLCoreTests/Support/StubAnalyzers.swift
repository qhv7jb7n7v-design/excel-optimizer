import Foundation
import Synchronization

@testable import XLCore

/// Reports every kind of value and the findings that go with it.
struct FullStub: Analyzer {
    let id: ModuleID

    init(_ id: String = "X-01") {
        self.id = ModuleID(rawValue: id)
    }

    func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<SampleReport> {
        AnalyzerOutput(report: .standard, findings: sampleFindings())
    }
}

struct FailingStub: Analyzer {
    struct BrokenInvariant: Error {
        let detail = SampleReport.sheet  // must not reach the report
    }

    let id: ModuleID

    init(_ id: String = "X-02") {
        self.id = ModuleID(rawValue: id)
    }

    func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<SampleReport> {
        throw BrokenInvariant()
    }
}

/// Reads the workbook part one byte at a time, slowly, until it is cancelled.
final class SlowStub: Analyzer {
    let id = ModuleID(rawValue: "X-03")
    let started: AsyncStream<Void>
    private let announce: AsyncStream<Void>.Continuation
    private let ignoresCancellation: Bool
    private let reads = Mutex(0)

    init(ignoresCancellation: Bool = false) {
        (started, announce) = AsyncStream.makeStream()
        self.ignoresCancellation = ignoresCancellation
    }

    /// Chunks read after the task was seen cancelled.
    var readsAfterCancellation: Int { reads.withLock { $0 } }

    func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<SampleReport> {
        let main = context.format.mainPart ?? PartName(rawValue: "/xl/workbook.xml")
        let stream = try package.stream(main)
        var byte = [UInt8](repeating: 0, count: 1)
        var more = true
        while more {
            let cancelled = Task.isCancelled
            if cancelled {
                if ignoresCancellation { break }
                throw CancellationError()
            }
            try byte.withUnsafeMutableBytes { more = try stream.read(into: $0) > 0 }
            if Task.isCancelled { reads.withLock { $0 += 1 } }
            announce.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return AnalyzerOutput(report: .standard)
    }
}
