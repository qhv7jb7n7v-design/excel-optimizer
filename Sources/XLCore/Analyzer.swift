public protocol AnalyzerReport: Encodable, Sendable {
    static var schemaVersion: Int { get }
}

public protocol Analyzer: Sendable {
    associatedtype Report: AnalyzerReport
    var id: ModuleID { get }
    /// Runs whenever policy.canAnalyze; the module itself degrades by context.format.kind.
    func analyze(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> AnalyzerOutput<Report>
}

public struct AnalyzerOutput<Report: AnalyzerReport>: Sendable {
    public let report: Report
    public let findings: [Finding]
    public let opportunities: [OptimizationOpportunity]  // always empty in 0.1

    public init(report: Report, findings: [Finding] = [], opportunities: [OptimizationOpportunity] = []) {
        self.report = report
        self.findings = findings
        self.opportunities = opportunities
    }
}
