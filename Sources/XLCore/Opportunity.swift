// Optimizer and opportunity, ADR-0010 §1 (replaces the stub of Plan.md kept in 0.1).

public enum RiskLevel: String, Codable, Sendable, Comparable {
    case low, medium, high

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        switch self {
        case .low: 0
        case .medium: 1
        case .high: 2
        }
    }
}

/// A rough figure shown before the dry-run (PKG-001: 24 % of the file, "approximate").
public struct SizeEstimate: Codable, Sendable, Hashable {
    public let bytes: Int64
    public let confidence: Fixed1

    public init(bytes: Int64, confidence: Fixed1) {
        self.bytes = bytes
        self.confidence = confidence
    }
}

/// What an opportunity is worth (ADR-0012 §4). `tidy` (RANGE-002, RANGE-003) is worth writing even when the
/// copy is no smaller.
public enum Benefit: String, Codable, Sendable { case size, tidy }

/// "PKG-001", "PKG-003", "META-001.thumbnail", "META-001.printerSettings".
public struct OpportunityID: RawRepresentable, Codable, Sendable, Hashable, Comparable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func < (lhs: OpportunityID, rhs: OpportunityID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// The module part of the id: "META-001.thumbnail" → "META-001".
    public var module: ModuleID {
        ModuleID(rawValue: rawValue.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rawValue)
    }
}

/// What an operation saves when `other` is selected with it: both would take the same things, and `other` is counted
/// first.
public struct SizeEstimateAfter: Codable, Sendable, Hashable {
    public let other: OpportunityID
    public let estimate: SizeEstimate

    public init(_ other: OpportunityID, _ estimate: SizeEstimate) {
        self.other = other
        self.estimate = estimate
    }
}

/// One change a module offers. Texts come from `op.<id>.*` keys; the check is the common L1.
public struct OptimizationOpportunity: Codable, Sendable, Hashable, Identifiable {
    public let id: OpportunityID
    public let module: ModuleID
    public let risk: RiskLevel
    public let benefit: Benefit
    /// Its own confirmations (`iterativeCalculation`, `printerSettingsReset`, …); policy ones are added by
    /// the plan.
    public let confirmations: [WriteConfirmation]
    /// LOW → true; MEDIUM and HIGH → false (НФТ-5).
    public let selectedByDefault: Bool
    /// With nothing else selected; `heuristic(with:)` knows what else is.
    public let heuristic: SizeEstimate?
    /// The figure when another operation has already taken a part of the same things.
    public let heuristicAfter: SizeEstimateAfter?
    public let changeSet: ChangeSet

    public init(
        id: OpportunityID, module: ModuleID? = nil, risk: RiskLevel, confirmations: [WriteConfirmation] = [],
        heuristic: SizeEstimate? = nil, heuristicAfter: SizeEstimateAfter? = nil, changeSet: ChangeSet,
        benefit: Benefit = .size
    ) {
        self.id = id
        self.module = module ?? id.module
        self.risk = risk
        self.benefit = benefit
        self.confirmations = Array(Set(confirmations)).sorted()
        selectedByDefault = risk == .low
        self.heuristic = heuristic
        self.heuristicAfter = heuristicAfter
        self.changeSet = changeSet
    }

    /// The module's figure for this operation when `selection` is selected too.
    public func heuristic(with selection: Set<OpportunityID>) -> SizeEstimate? {
        if let after = heuristicAfter, selection.contains(after.other) { return after.estimate }
        return heuristic
    }
}

/// Detection only: no compression, no output (НФТ-3 for this stage).
public protocol Optimizer: Sendable {
    var id: ModuleID { get }
    /// Cheap: reads what it needs through `package` (SAX2, limits of 0.1).
    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput
}

public struct OptimizerOutput: Sendable {
    public let opportunities: [OptimizationOpportunity]
    /// "PKG-001.partSkipped", "META-001.printerSettingsPresent", …
    public let findings: [Finding]
    /// A few of the things an opportunity takes out, for its card.
    public let examples: [OpportunityID: [OperationExample]]

    public init(
        opportunities: [OptimizationOpportunity] = [], findings: [Finding] = [],
        examples: [OpportunityID: [OperationExample]] = [:]
    ) {
        self.opportunities = opportunities
        self.findings = findings
        self.examples = examples.mapValues { Array($0.prefix(OperationExample.limit)) }
    }
}

/// A name of the user's, to be shown and nothing else. Not `Codable` on purpose: so it cannot get into a report.
public struct OperationExample: Sendable, Hashable {
    /// Of one opportunity at most.
    public static let limit = 5

    public let name: String

    public init(name: String) {
        self.name = name
    }
}
