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
    public let memo: AnalysisMemo  // results of the passes over the sheets (ADR-0012, 7)

    public init(
        format: FormatInfo, policy: FormatPolicy, index: PackageIndex, graph: PackageGraph,
        ownership: PartOwnership, sheets: SheetDirectory, limits: ReadLimits,
        budget: DecompressionBudget, log: any CoreLog, memo: AnalysisMemo = AnalysisMemo()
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
        self.memo = memo
    }
}

public enum PartOwner: Codable, Sendable, Hashable {
    case workbook  // reachable from the root without any sheet
    case sheet(PartName)  // reachable only through this sheet
    case sharedBetweenSheets  // reachable only through two or more sheets
    case unreachable  // orphan
}

/// JSON: `{"kind": <case name>}`, plus `"sheet"` for `sheet` (ADR-0008).
extension PartOwner {
    private enum Kind: String, Codable { case workbook, sheet, sharedBetweenSheets, unreachable }
    private enum CodingKeys: String, CodingKey { case kind, sheet }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .workbook: self = .workbook
        case .sheet: self = .sheet(try container.decode(PartName.self, forKey: .sheet))
        case .sharedBetweenSheets: self = .sharedBetweenSheets
        case .unreachable: self = .unreachable
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .workbook:
            try container.encode(Kind.workbook, forKey: .kind)
        case .sheet(let part):
            try container.encode(Kind.sheet, forKey: .kind)
            try container.encode(part, forKey: .sheet)
        case .sharedBetweenSheets:
            try container.encode(Kind.sharedBetweenSheets, forKey: .kind)
        case .unreachable:
            try container.encode(Kind.unreachable, forKey: .kind)
        }
    }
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
    /// The package Preflight opened, so that analyzers read the same file; nil together with `context`.
    public let package: (any ReadOnlyPackage)?

    public init(
        format: FormatInfo, policy: FormatPolicy, findings: [Finding], context: AnalysisContext?,
        package: (any ReadOnlyPackage)? = nil
    ) {
        self.package = package
        self.format = format
        self.policy = policy
        self.findings = findings
        self.context = context
    }
}
