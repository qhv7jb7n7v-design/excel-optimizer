import Testing
import XLModules

private struct EmptyReport: AnalyzerReport {
    static let schemaVersion = 1
}

private struct EmptyAnalyzer: Analyzer {
    let id = ModuleID(rawValue: "T-00")

    func analyze(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> AnalyzerOutput<EmptyReport> {
        AnalyzerOutput(report: EmptyReport())
    }
}

@Suite struct ModulesSmokeTests {
    @Test func analyzerContractIsUsableOutsideCore() {
        let analyzer: any Analyzer = EmptyAnalyzer()
        #expect(analyzer.id.rawValue == "T-00")
        #expect(AnalyzerOutput(report: EmptyReport()).opportunities.isEmpty)
    }
}
