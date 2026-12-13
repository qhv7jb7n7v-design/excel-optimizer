/// A-03. A stub until wave 2 of design 1.6: reads nothing and reports nothing.
public struct ImagesAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-03")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<ImagesReport> {
        AnalyzerOutput(report: ImagesReport())
    }
}
