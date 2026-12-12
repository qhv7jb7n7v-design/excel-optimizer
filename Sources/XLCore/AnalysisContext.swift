import Foundation

public struct AnalysisContext: Sendable {
    public let format: FormatInfo  // F-01
    public let policy: FormatPolicy  // F-01
    public let index: PackageIndex  // F-02
    public let graph: PackageGraph  // F-03
    public let ownership: PartOwnership  // A-01 §2.7 definition, computed once
    public let sheets: SheetDirectory  // read once (B-1)
    public let limits: ReadLimits
    public let budget: DecompressionBudget  // shared across all concurrent part reads
    public let log: any CoreLog  // ADR-0004

    public init(
        format: FormatInfo, policy: FormatPolicy, index: PackageIndex, graph: PackageGraph,
        ownership: PartOwnership, sheets: SheetDirectory, limits: ReadLimits,
        budget: DecompressionBudget, log: any CoreLog
    ) {
        self.format = format
        self.policy = policy
        self.index = index
        self.graph = graph
        self.ownership = ownership
        self.sheets = sheets
        self.limits = limits
        self.budget = budget
        self.log = log
    }
}

public enum PartOwner: Codable, Sendable, Hashable {
    case workbook  // reachable from the root without any sheet
    case sheet(PartName)  // reachable only through this sheet
    case sharedBetweenSheets  // reachable only through two or more sheets
    case unreachable  // orphan
}

public struct PartOwnership: Sendable {
    private let owners: [PartName: PartOwner]

    public init(owners: [PartName: PartOwner]) {
        self.owners = owners
    }

    /// A part nobody reached is an orphan.
    public func owner(of part: PartName) -> PartOwner {
        owners[part] ?? .unreachable
    }

    public func parts(ownedBy sheet: PartName) -> [PartName] {
        owners.filter { $0.value == .sheet(sheet) }.keys.sorted()
    }

    public var sharedBetweenSheets: [PartName] {
        owners.filter { $0.value == .sharedBetweenSheets }.keys.sorted()
    }
}

public enum SheetKind: String, Codable, Sendable {
    case worksheet, chartsheet, dialogsheet, macrosheet, intlMacrosheet
}

public enum SheetState: String, Codable, Sendable { case visible, hidden, veryHidden }

public struct SheetDirectory: Sendable {
    public enum Source: String, Codable, Sendable { case workbookXML, bundleSh, partNamesOnly }
    public let source: Source
    public let orderKnown: Bool
    public let entries: [SheetEntry]  // tab order if orderKnown, else part-name order

    public init(source: Source, orderKnown: Bool, entries: [SheetEntry]) {
        self.source = source
        self.orderKnown = orderKnown
        self.entries = entries
    }
}

public struct SheetEntry: Codable, Sendable, Hashable {
    public let index: Int?  // tab position = localSheetId; nil only if !orderKnown
    public let name: Observed<SensitiveText>  // unavailable → UI shows the part name
    public let sheetId: Observed<UInt32>
    public let relationshipId: String?
    public let part: PartName?  // nil if the relationship target is missing
    public let kind: SheetKind?  // by relationship type
    public let state: Observed<SheetState>

    public init(
        index: Int?, name: Observed<SensitiveText>, sheetId: Observed<UInt32>, relationshipId: String?,
        part: PartName?, kind: SheetKind?, state: Observed<SheetState>
    ) {
        self.index = index
        self.name = name
        self.sheetId = sheetId
        self.relationshipId = relationshipId
        self.part = part
        self.kind = kind
        self.state = state
    }
}

public protocol CoreLog: Sendable {
    func debug(_ message: @autoclosure () -> String)
    func warning(_ message: @autoclosure () -> String)
}

public struct PreflightResult: Sendable {
    public let format: FormatInfo
    public let policy: FormatPolicy
    public let findings: [Finding]  // "F-01.*", "F-02.*", "F-03.*"
    public let context: AnalysisContext?  // nil when !policy.canAnalyze

    public init(format: FormatInfo, policy: FormatPolicy, findings: [Finding], context: AnalysisContext?) {
        self.format = format
        self.policy = policy
        self.findings = findings
        self.context = context
    }
}

/// Not implemented until task 1.4: rejects every file without opening it.
public func preflight(_ file: URL, limits: ReadLimits, log: any CoreLog) async -> PreflightResult {
    let finding = Finding(
        code: FindingCode(module: ModuleID(rawValue: "F-01"), name: "notImplemented"),
        severity: .error,
        message: LocalizedText(key: "finding.F-01.notImplemented"))
    return PreflightResult(
        format: FormatInfo(verdict: .unsupported),
        policy: FormatPolicy(verdict: .unsupported, canAnalyze: false, writeScope: .none),
        findings: [finding],
        context: nil)
}
