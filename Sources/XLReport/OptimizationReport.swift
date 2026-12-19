import Foundation

// The report of `xlopt optimize` (design 2.2, section 7): what was offered, what was chosen, what the dry run
// and the write gave, and why nothing was written when nothing was. One value for Markdown and JSON.
//
// Stable (ADR-0007, item 8): every list is sorted, nothing depends on the clock or the order of the optimizers;
// the seconds of L1 and of the phases are left out on purpose.

/// How the run ended; the exit code follows from it (0, 2, 4, 5, 6).
public enum OptimizationOutcome: String, Codable, Sendable {
    /// The copy was written and L1 passed.
    case written
    /// `--dry-run`: the exact estimate, nothing written.
    case dryRun
    /// Nothing is offered, or nothing selected saves a byte: no file is written.
    case nothingToOptimize
    /// The file is not a workbook this version reads.
    case rejected
    /// The book may not be written (`writeBlockers`, a damaged source).
    case blocked
    /// A MEDIUM operation or the policy asks for a confirmation that was not given.
    case confirmationRequired
    /// L1 refused the result: no file was written.
    case validationFailed
}

public struct OptimizationPolicyEntry: Codable, Sendable, Hashable {
    public let verdict: DisplayVerdict
    public let writeScope: WriteScope
    /// Sorted by raw value.
    public let writeBlockers: [WriteBlocker]
    /// What the selection needs besides the blockers: the policy's own and the operations', sorted.
    public let confirmationsRequired: [WriteConfirmation]
    public let confirmationsGranted: [WriteConfirmation]

    public init(
        verdict: DisplayVerdict, writeScope: WriteScope, writeBlockers: [WriteBlocker],
        confirmationsRequired: [WriteConfirmation], confirmationsGranted: [WriteConfirmation]
    ) {
        self.verdict = verdict
        self.writeScope = writeScope
        self.writeBlockers = writeBlockers.sorted { $0.rawValue < $1.rawValue }
        self.confirmationsRequired = confirmationsRequired.sorted()
        self.confirmationsGranted = confirmationsGranted.sorted()
    }
}

public struct OptimizationEntry: Codable, Sendable, Hashable {
    public enum Verdict: String, Codable, Sendable {
        /// The estimate says the operation takes bytes off.
        case saves
        /// The dry run says it takes none: "not offered".
        case nothingToGain
    }

    public let id: OpportunityID
    public let risk: RiskLevel
    public let confirmations: [WriteConfirmation]
    public let selected: Bool
    /// The rough figure the optimizer gave before the dry run.
    public let heuristic: SizeEstimate?
    /// Bytes the dry run takes off for this operation; exact (the dry run is the write with a counter). Only
    /// with `--dry-run`, and in "nothing to optimize" after a write that was measured and not committed.
    public let estimate: Int64?
    /// Bytes the written copy lost for this operation, as `ExecutionReport.savings` says (the same attribution
    /// as the dry run's); nil in a dry run and when nothing was written.
    public let actual: Int64?
    public let verdict: Verdict?

    public init(
        id: OpportunityID, risk: RiskLevel, confirmations: [WriteConfirmation], selected: Bool,
        heuristic: SizeEstimate?, estimate: Int64?, actual: Int64?, verdict: Verdict?
    ) {
        self.id = id
        self.risk = risk
        self.confirmations = confirmations.sorted()
        self.selected = selected
        self.heuristic = heuristic
        self.estimate = estimate
        self.actual = actual
        self.verdict = verdict
    }
}

public struct OptimizationSizes: Codable, Sendable, Hashable {
    public let before: Int64
    /// Written (or, in a dry run, estimated) size; nil when no copy is made.
    public let after: Int64?
    /// "Service": what the saving holds besides the operations (dropped descriptors, directory, ZIP64).
    public let overhead: Int64?

    public init(before: Int64, after: Int64?, overhead: Int64?) {
        self.before = before
        self.after = after
        self.overhead = overhead
    }
}

/// L1 without its clock.
public struct OptimizationL1: Codable, Sendable, Hashable {
    public let passed: Bool
    public let partsChecked: Int
    public let failures: [L1Failure]

    public init(_ report: L1Report) {
        passed = report.passed
        partsChecked = report.partsChecked
        failures = report.failures
    }
}

public struct OptimizationReport: Codable, Sendable {
    public static let version = 1

    public let optimizationReportVersion: Int
    public let xloptVersion: String
    public let outcome: OptimizationOutcome
    public let format: FormatInfo
    public let policy: OptimizationPolicyEntry
    /// Sorted.
    public let selected: [OpportunityID]
    /// Sorted by id.
    public let opportunities: [OptimizationEntry]
    public let sizes: OptimizationSizes?
    /// SHA-256 of the source, when the check of its parts ran.
    public let sourceSHA256: String?
    public let l1: OptimizationL1?
    public let codecs: String?
    /// What happened to every planned part (dry run: as it would).
    public let parts: [PartOutcome]
    public let findings: [Finding]

    public init(
        xloptVersion: String, outcome: OptimizationOutcome, format: FormatInfo, policy: OptimizationPolicyEntry,
        selected: [OpportunityID], opportunities: [OptimizationEntry], sizes: OptimizationSizes?,
        sourceSHA256: String?, l1: OptimizationL1?, codecs: String?, parts: [PartOutcome], findings: [Finding]
    ) {
        optimizationReportVersion = Self.version
        self.xloptVersion = xloptVersion
        self.outcome = outcome
        self.format = format
        self.policy = policy
        self.selected = selected.sorted()
        self.opportunities = opportunities.sorted { $0.id < $1.id }
        self.sizes = sizes
        self.sourceSHA256 = sourceSHA256
        self.l1 = l1
        self.codecs = codecs
        self.parts = parts.sorted { $0.part < $1.part }
        self.findings = Self.ordered(findings)
    }

    /// No repeats, and an order that does not depend on which optimizer finished first.
    private static func ordered(_ findings: [Finding]) -> [Finding] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.userInfo[.redaction] = Redaction(profile: .interface, key: nil)
        var keyed: [(key: String, finding: Finding)] = []
        var seen: Set<String> = []
        for finding in findings {
            let body = (try? encoder.encode(finding)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let key = finding.code.rawValue + "\u{0}" + body
            if seen.insert(key).inserted { keyed.append((key, finding)) }
        }
        return keyed.sorted { $0.key < $1.key }.map(\.finding)
    }
}
