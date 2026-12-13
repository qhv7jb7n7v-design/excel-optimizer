import Foundation
import Testing
import XLModules

// Design 1.6 §6: public API only. In release, with a real workbook:
// XLOPT_BENCH_FILE=<path> Tools/test.sh -c release --filter XLModulesBenchmarks

private let benchFile = ProcessInfo.processInfo.environment["XLOPT_BENCH_FILE"]

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

@Suite struct AnalyzerBenchmarkTests {
    @Test(.enabled(if: benchFile != nil))
    func wholeAnalysis() async throws {
        let path = try #require(benchFile)
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await runner.run(URL(filePath: path))
        print("analysis: \(clock.now - start)")
        #expect(result.snapshot.modules.allSatisfy { $0.status == .completed })
    }
}
