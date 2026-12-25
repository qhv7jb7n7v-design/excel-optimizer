/// PKG-001: recompress the parts of the package with libdeflate level 9 and keep each result only if it is
/// strictly smaller. Content stays the same byte for byte. LOW risk.
///
/// This is detection only (ADR-0010 §1): every candidate gets `recompressIfSmaller`; Execution compresses,
/// compares sizes and copies the rest raw, so the estimate and the written file cannot differ (design 2.2, 6.1).
public struct PackageRecompression: Optimizer {
    public let id = ModuleID(rawValue: "PKG-001")
    static let opportunityID = OpportunityID(rawValue: "PKG-001")

    /// Techcard §5–6: the median share of an Excel workbook that PKG-001 saves, before any dry-run.
    static let heuristicShare = 0.24
    /// "Approximately": a rule of thumb from the corpus, not a measurement.
    static let heuristicConfidence = Fixed1(rounding: 0.5)

    private let factory = FindingFactory(module: ModuleID(rawValue: "PKG-001"))

    public init() {}

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        // A workbook that may not be written gets no opportunity; the blocker is shown by F-01 and A-01.
        guard context.policy.writeScope != .none, context.policy.writeBlockers.isEmpty else {
            return OptimizerOutput()
        }
        let split = RecompressionCandidates(
            index: context.index, trash: context.graph.trashItems, limits: context.limits)
        var findings = split.skipped.map { skipped in
            factory.finding(
                "partSkipped", .info, arguments: [.part(skipped.part), .literal(skipped.reason.rawValue)],
                subjects: [.part(skipped.part)])
        }
        guard !split.candidates.isEmpty else {
            findings.append(factory.finding("nothingToGain", .info))
            return OptimizerOutput(findings: findings)
        }
        let changeSet = ChangeSet(split.candidates.map { PartChange(part: $0, action: .recompressIfSmaller) })
        let opportunity = OptimizationOpportunity(
            id: Self.opportunityID, risk: .low,
            heuristic: heuristic(candidateBytes: split.candidateCompressedBytes, fileSize: context.index.fileSize),
            changeSet: changeSet)
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    /// 24 % of the file, but never more than the candidates weigh: a book of stored pictures cannot give a quarter.
    func heuristic(candidateBytes: Int64, fileSize: Int64) -> SizeEstimate {
        let share = Int64((Double(fileSize) * Self.heuristicShare).rounded(.down))
        return SizeEstimate(bytes: min(share, candidateBytes), confidence: Self.heuristicConfidence)
    }
}
