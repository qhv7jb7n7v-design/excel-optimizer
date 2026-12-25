import XLCore
import XLPackage

/// The diagnosis of a written file (design 7.1 §2): whatever "Problems" lists under "the workbook may not open in
/// Excel", found in the result, forbids to save it. It does not matter whether the source had the cause and it was left
/// over, or the repair made it. Runs for both writes, so it looks at the file on the disk, never at what was found before.
public struct OpeningAudit: ResultAudit {
    /// The analyzers whose findings may be such causes; a test holds them against the topic.
    public static let analyzers: [any Analyzer] = [
        WeightMapAnalyzer(), StructureAnalyzer(), FormulaAnalyzer(), GoogleSheetsAnalyzer(), OpeningAnalyzer(),
    ]

    /// Formulas nobody has looked into: longer or deeper than Excel takes them.
    private static let unchecked: Set<String> = ["A-08.unchecked", "A-08.uncheckedPlaces"]

    private let analyzers: [any Analyzer]
    private let isCause: @Sendable (Finding) -> Bool

    /// - Parameter isCause: the topic `opening` of "Problems": `ProblemCatalog.topic(of: $0) == .opening`. The one list
    ///   of causes is there, so this one is not given by default.
    public init(
        analyzers: [any Analyzer] = OpeningAudit.analyzers, isCause: @escaping @Sendable (Finding) -> Bool
    ) {
        self.analyzers = analyzers
        self.isCause = isCause
    }

    /// A cancelled task gets some answer: the caller has to look at the cancellation first.
    public func audit(_ result: PreflightResult) async -> [AuditFailure] { await examine(result).failures }

    /// The same with the findings themselves, for those who tell what stands in the way.
    public func examine(_ workbook: PreflightResult) async -> (causes: [Finding], failures: [AuditFailure]) {
        guard workbook.policy.canAnalyze, let package = workbook.package, let context = workbook.context else {
            return ([], [.unreadable(nil)])
        }
        var causes: [Finding] = []
        var failures: [AuditFailure] = []
        func add(_ failure: AuditFailure) {
            if !failures.contains(failure) { failures.append(failure) }
        }
        for finding in workbook.findings where isCause(finding) { causes.append(finding) }
        for analyzer in analyzers {
            guard let (findings, isPartial) = await Self.run(analyzer, package, context) else {
                add(.unreadable(nil))
                continue
            }
            causes += findings.filter(isCause)
            for finding in findings where Self.unchecked.contains(finding.code.rawValue) {
                add(.unreadable(Self.part(of: finding)))
            }
            if isPartial { add(.unreadable(nil)) }
        }
        var order: [FindingCode] = []
        var counts: [FindingCode: Int] = [:]
        for finding in causes {
            if counts[finding.code] == nil { order.append(finding.code) }
            counts[finding.code, default: 0] += 1
        }
        return (causes, order.map { .causeRemains($0, count: counts[$0] ?? 1) } + failures)
    }

    /// nil: the analyzer gave up.
    private static func run(
        _ analyzer: some Analyzer, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async -> (findings: [Finding], isPartial: Bool)? {
        guard let output = try? await analyzer.analyze(package, context: context) else { return nil }
        return (output.findings, (output.report as? OpeningReport)?.isPartial == true)
    }

    private static func part(of finding: Finding) -> PartName? {
        if case .sheet(.part(let part))? = finding.subjects.first { part } else { nil }
    }
}
