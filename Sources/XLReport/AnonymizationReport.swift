import Foundation

// The report of `xlopt anonymize` (design 2.6, section 7): numbers and names of the format only. No value of the
// book, no replacement, no name of the source file; the table of what became what is never kept anywhere.
// Stable: every list is sorted, nothing depends on the clock; with `--key-file` the same book gives the same JSON.

/// How the run ended; the exit code follows from it (0, 2, 4, 5, 6).
public enum AnonymizationOutcome: String, Codable, Sendable {
    /// The anonymized copy was written; L1 and the audit passed (the audit does not prove that no data is left).
    case written
    /// The file is not a workbook this version reads.
    case rejected
    /// The copy may not be made (`refusal` says why).
    case blocked
    /// `--confirm signedPackage` is missing.
    case confirmationRequired
    /// L1 or the audit refused the result: no file was written.
    case validationFailed
}

/// How far the command may be trusted (design 2.6, owner's choice of 22.12.2026, review 2.11 variant А):
/// `experimental` — the copy is to be looked over before it is published.
public enum AnonymizationStability: String, Codable, Sendable {
    case experimental
}

/// Why no copy is made: the code of design 2.6 (`opaqueContent`, `unsupportedEncoding`, `writeBlocked`, …) and the
/// names of the parts that cause it. Names of parts of the package, never their content.
public struct AnonymizationRefusalEntry: Codable, Sendable, Hashable {
    public let code: String
    /// Sorted.
    public let parts: [String]

    public init(code: String, parts: [String]) {
        self.code = code
        self.parts = parts.sorted()
    }
}

/// How many parts a kind of rewrite touched (`xml`, `image`, `devmode`, `filler`) or an XML family.
public struct AnonymizationCount: Codable, Sendable, Hashable {
    public let name: String
    public let count: Int

    public init(name: String, count: Int) {
        self.name = name
        self.count = count
    }
}

/// One failure of the audit (A-1 `residue`, A-2 `oldSheetName`, L1-R3 `imageChanged`): a part and a count.
public struct AnonymizationAuditFailureEntry: Codable, Sendable, Hashable {
    public let code: String
    public let part: String?
    public let count: Int

    public init(code: String, part: String?, count: Int) {
        self.code = code
        self.part = part
        self.count = count
    }
}

/// A-3: an attribute that looks like text and was kept, counted by the names of markup.
public struct AnonymizationKeptEntry: Codable, Sendable, Hashable {
    public let element: String
    public let attribute: String
    public let count: Int

    public init(element: String, attribute: String, count: Int) {
        self.element = element
        self.attribute = attribute
        self.count = count
    }
}

/// How many values of the XML parts were replaced, by kind: every occurrence counts (a repeated value as often as it
/// stands). Numbers only. Present only when the copy was written: after a refusal the count would be partial.
public struct AnonymizationReplaced: Codable, Sendable, Hashable {
    /// Cells, shared strings, comments, names of people, properties, unknown XML, placeholders of encoded data.
    public let texts: Int
    /// Cell values, numbers of caches and charts.
    public let numbers: Int
    /// Formulas whose strings, numbers or sheet names were replaced.
    public let formulas: Int
    /// Sheet names wherever they stand.
    public let sheetNames: Int
    /// Paths, URLs, mail addresses.
    public let locations: Int

    public init(texts: Int, numbers: Int, formulas: Int, sheetNames: Int, locations: Int) {
        self.texts = texts
        self.numbers = numbers
        self.formulas = formulas
        self.sheetNames = sheetNames
        self.locations = locations
    }
}

public struct AnonymizationSizes: Codable, Sendable, Hashable {
    public let before: Int64
    /// Nil when no copy is written.
    public let after: Int64?

    public init(before: Int64, after: Int64?) {
        self.before = before
        self.after = after
    }
}

public struct AnonymizationReport: Codable, Sendable {
    public static let version = 1

    public let anonymizationReportVersion: Int
    public let xloptVersion: String
    public let outcome: AnonymizationOutcome
    /// Always `experimental` in 0.2: the audit does not guarantee that no data is left.
    public let stability: AnonymizationStability
    /// `xlsx`, `xlsm`, … as F-01 names the kind; nil when the file is not a workbook.
    public let kind: String?
    public let signed: Bool
    public let scrubOpaque: Bool
    public let refusal: AnonymizationRefusalEntry?
    /// Sorted by raw value.
    public let writeBlockers: [WriteBlocker]
    public let confirmationsRequired: [WriteConfirmation]
    public let confirmationsGranted: [WriteConfirmation]
    /// Parts of the package, and by kind of rewrite / family of XML (sorted by name).
    public let partsTotal: Int
    public let rewrittenByKind: [AnonymizationCount]
    public let xmlByFamily: [AnonymizationCount]
    /// Nil unless the copy was written.
    public let replaced: AnonymizationReplaced?
    public let sizes: AnonymizationSizes?
    public let sourceSHA256: String?
    public let resultSHA256: String?
    public let l1: OptimizationL1?
    public let auditFailures: [AnonymizationAuditFailureEntry]
    public let keptTextLike: [AnonymizationKeptEntry]
    /// A-1 looked for a sample of the words (more than 8 million distinct ones).
    public let auditSampled: Bool

    public init(
        xloptVersion: String, outcome: AnonymizationOutcome, kind: String?, signed: Bool, scrubOpaque: Bool,
        refusal: AnonymizationRefusalEntry? = nil, writeBlockers: [WriteBlocker] = [],
        confirmationsRequired: [WriteConfirmation] = [], confirmationsGranted: [WriteConfirmation] = [],
        partsTotal: Int = 0, rewrittenByKind: [AnonymizationCount] = [], xmlByFamily: [AnonymizationCount] = [],
        replaced: AnonymizationReplaced? = nil, sizes: AnonymizationSizes? = nil, sourceSHA256: String? = nil,
        resultSHA256: String? = nil,
        l1: OptimizationL1? = nil, auditFailures: [AnonymizationAuditFailureEntry] = [],
        keptTextLike: [AnonymizationKeptEntry] = [], auditSampled: Bool = false
    ) {
        anonymizationReportVersion = Self.version
        self.xloptVersion = xloptVersion
        self.outcome = outcome
        stability = .experimental
        self.kind = kind
        self.signed = signed
        self.scrubOpaque = scrubOpaque
        self.refusal = refusal
        self.writeBlockers = writeBlockers.sorted { $0.rawValue < $1.rawValue }
        self.confirmationsRequired = confirmationsRequired.sorted()
        self.confirmationsGranted = confirmationsGranted.sorted()
        self.partsTotal = partsTotal
        self.rewrittenByKind = rewrittenByKind.sorted { $0.name < $1.name }
        self.xmlByFamily = xmlByFamily.sorted { $0.name < $1.name }
        self.replaced = replaced
        self.sizes = sizes
        self.sourceSHA256 = sourceSHA256
        self.resultSHA256 = resultSHA256
        self.l1 = l1
        self.auditFailures = auditFailures.sorted {
            ($0.code, $0.part ?? "", $0.count) < ($1.code, $1.part ?? "", $1.count)
        }
        self.keptTextLike = keptTextLike.sorted { ($0.element, $0.attribute) < ($1.element, $1.attribute) }
        self.auditSampled = auditSampled
    }
}
