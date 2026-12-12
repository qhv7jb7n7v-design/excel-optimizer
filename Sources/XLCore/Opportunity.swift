// The shape from Plan.md, unused in 0.1 and to be revised by an ADR at the start of 0.2.
// The supporting types below are placeholders that only make it compile.

public enum RiskLevel: String, Codable, Sendable { case low, medium, high }

public struct OpportunityCategory: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

public struct SizeEstimate: Codable, Sendable, Hashable {
    public let bytes: Int64
    public let confidence: Fixed1
}

public struct ValidationCheck: Codable, Sendable, Hashable {
    public let id: String
}

public struct OptimizationOpportunity: Codable, Identifiable, Sendable {
    public let id: String  // STYLE-001
    public let category: OpportunityCategory
    public let title, description: LocalizedText
    public let affected: Set<ObjectRef>  // to compute overlaps
    public let risk: RiskLevel
    public let estimate: SizeEstimate
    public let dependsOn, conflictsWith: [String]
    public let requiresConfirmation: Bool
    public let validation: [ValidationCheck]
}
