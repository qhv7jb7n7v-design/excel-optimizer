/// A-02. A stub until wave 2 of design 1.6: reads nothing and reports nothing.
public struct StructureAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-02")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<WorkbookStructure> {
        AnalyzerOutput(report: WorkbookStructure())
    }
}
