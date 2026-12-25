import Foundation

/// Why L2 refused the corrected workbook. No texts of the workbook here.
public struct ContentL2Failure: Codable, Sendable, Hashable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        case undeclared  // a difference that is not on the list
        case notApplied  // on the list, but nothing differs there
        case otherText  // the copy says something else than was shown
        case heavierLoss  // the change loses more than was shown
        case forgottenMention  // the old name of a sheet or a table is left in a place nobody was told about
        case orphanGroup  // cells of a shared formula without their main cell
        case calculationChain  // a formula is gone, but `calcChain` stayed: Excel would not open the copy
        case recalculation  // Excel is asked to calculate without need, or not asked though a value is gone
        case unreadable
        case tooDifferent  // the two versions cannot be paired within the limits
    }

    public let reason: Reason
    public let part: PartName?
    /// The fix to blame, where that can be said.
    public let culprit: FixID?

    public init(reason: Reason, part: PartName? = nil, culprit: FixID? = nil) {
        self.reason = reason
        self.part = part
        self.culprit = culprit
    }
}

public struct ContentL2Report: Codable, Sendable, Hashable {
    /// All parts of both packages.
    public let checkedParts: Int
    public let differences: Int
    public let failures: [ContentL2Failure]

    public var passed: Bool { failures.isEmpty }

    public init(checkedParts: Int, differences: Int, failures: [ContentL2Failure]) {
        self.checkedParts = checkedParts
        self.differences = differences
        self.failures = failures
    }
}

/// A result that must not be saved, though L1 and L2 passed.
public enum AuditFailure: Sendable, Hashable {
    /// The diagnosis still finds a cause, or a new one.
    case causeRemains(FindingCode, count: Int)
    /// It could not read a part, so it cannot say that no cause is left.
    case unreadable(PartName?)
}

/// A check of the written file by a module, before the commit of either write.
public protocol ResultAudit: Sendable {
    /// Empty: the file may be saved.
    func audit(_ result: PreflightResult) async -> [AuditFailure]
}

/// The workbook the person opened. The second write reads the corrected temporary file, but must not touch this one
/// either.
public struct SourceOrigin: Sendable, Hashable {
    public let url: URL
    public let identity: FileIdentity
    public let sha256: String

    public init(url: URL, identity: FileIdentity, sha256: String) {
        self.url = url
        self.identity = identity
        self.sha256 = sha256
    }
}

/// What the first write did. The sizes of the saved copy are in the report of the second.
public struct ContentReport: Sendable {
    public let mode: ContentMode
    /// As confirmed, in the order of the proposal. Holds texts of the workbook: only the list of changes shows them.
    public let fixes: [ContentFix]
    public let sourceSize: Int64
    /// May be more than the source.
    public let correctedSize: Int64
    public let sourceSHA256: String
    public let correctedSHA256: String
    public let askedToRecalculate: Bool
    public let removedCalculationChain: Bool
    public let l1: L1Report
    public let l2: ContentL2Report

    public init(
        mode: ContentMode, fixes: [ContentFix], sourceSize: Int64, correctedSize: Int64, sourceSHA256: String,
        correctedSHA256: String, askedToRecalculate: Bool, removedCalculationChain: Bool, l1: L1Report,
        l2: ContentL2Report
    ) {
        self.mode = mode
        self.fixes = fixes
        self.sourceSize = sourceSize
        self.correctedSize = correctedSize
        self.sourceSHA256 = sourceSHA256
        self.correctedSHA256 = correctedSHA256
        self.askedToRecalculate = askedToRecalculate
        self.removedCalculationChain = removedCalculationChain
        self.l1 = l1
        self.l2 = l2
    }
}
