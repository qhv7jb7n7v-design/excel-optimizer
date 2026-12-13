/// A-01. A stub until wave 2 of design 1.6: reads nothing and reports nothing.
public struct WeightMapAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-01")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<WeightMap> {
        AnalyzerOutput(report: WeightMap())
    }
}
