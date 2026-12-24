import Foundation
import XLCore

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
        /// It takes no bytes off, but tidies the workbook (RANGE-002, RANGE-003): worth writing all the same.
        case applies
        /// The links would go if the names that hold them did; no copy is written for it alone.
        case waits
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
    /// What the operation takes away, in the words of the workbook (RANGE-002, RANGE-003); nil for the others.
    public let counts: [OptimizationCount]?

    public init(
        id: OpportunityID, risk: RiskLevel, confirmations: [WriteConfirmation], selected: Bool,
        heuristic: SizeEstimate?, estimate: Int64?, actual: Int64?, verdict: Verdict?,
        counts: [OptimizationCount]? = nil
    ) {
        self.id = id
        self.risk = risk
        self.confirmations = confirmations.sorted()
        self.selected = selected
        self.heuristic = heuristic
        self.estimate = estimate
        self.actual = actual
        self.verdict = verdict
        self.counts = counts
    }
}

/// "Was N, will be M" of one kind of thing.
public struct OptimizationCount: Codable, Sendable, Hashable {
    public enum What: String, Codable, Sendable {
        /// Rows past the data with a format of their own.
        case rows
        /// `col` elements past the data with a style.
        case columns
        /// Rules of conditional formatting on the sheets the operation changes.
        case rules
        /// Named styles of cells: all of them before, without the unused ones after.
        case styles
        /// Named styles of cells: all of them before, without those merged into one of the same look after.
        case mergedStyles
    }

    public let what: What
    public let before: Int64
    public let after: Int64

    public init(what: What, before: Int64, after: Int64) {
        self.what = what
        self.before = before
        self.after = after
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

/// The savings of the operations taken one by one (design 3.2, section 6): more than the expected saving when two
/// of them share one. Only with `--dry-run`, which alone compresses every operation by itself.
public struct OptimizationFigures: Codable, Sendable, Hashable {
    /// Every offered operation alone, summed.
    public let gross: Int64
    /// The same over the selected ones.
    public let selected: Int64

    public init(gross: Int64, selected: Int64) {
        self.gross = gross
        self.selected = selected
    }
}

/// What L2 found on the sheets that were changed by rule, and in every part when names or links went.
public struct OptimizationL2: Codable, Sendable, Hashable {
    public let passed: Bool
    public let sheetsChecked: Int
    /// Parts looked through because names or links went; 0 if none did.
    public let partsChecked: Int
    /// Parts, checks and rows, never a value; at most `L2Report.listLimit`.
    public let differences: [L2Difference]
    public let differenceCount: Int

    public init(_ report: L2Report) {
        passed = report.passed
        sheetsChecked = report.sheetsChecked
        partsChecked = report.partsChecked
        differences = report.differences
        differenceCount = report.differenceCount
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

/// What becomes of the names and links with the selection (design 4.2, 6): counts only. The names are in the file of
/// `--removed-list`, and no address is here.
public struct OptimizationBook: Codable, Sendable, Hashable {
    /// The selected groups.
    public let names: [NameGroupOutcome]
    /// Links removed.
    public let links: Int
    /// Why the selected links stay, all of them.
    public let linkRefusal: LinkRefusal?
    /// Links that would go too if every unused name went.
    public let waiting: WaitingLinks?

    public init?(_ outcome: BookOutcome?, waiting: WaitingLinks?) {
        guard let outcome else { return nil }
        names = outcome.groups
        links = outcome.removedLinks.count
        linkRefusal = outcome.linkRefusal
        self.waiting = waiting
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
    /// nil: no sheet was changed by rule and no name or link went, or L2 did not run — never "passed".
    public let l2: OptimizationL2?
    /// Only with `--dry-run`.
    public let figures: OptimizationFigures?
    /// nil: neither names nor links are selected.
    public let book: OptimizationBook?
    public let codecs: String?
    /// What happened to every planned part (dry run: as it would).
    public let parts: [PartOutcome]
    public let findings: [Finding]

    public init(
        xloptVersion: String, outcome: OptimizationOutcome, format: FormatInfo, policy: OptimizationPolicyEntry,
        selected: [OpportunityID], opportunities: [OptimizationEntry], sizes: OptimizationSizes?,
        sourceSHA256: String?, l1: OptimizationL1?, codecs: String?, parts: [PartOutcome], findings: [Finding],
        l2: OptimizationL2? = nil, figures: OptimizationFigures? = nil, book: OptimizationBook? = nil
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
        self.l2 = l2
        self.figures = figures
        self.book = book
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
