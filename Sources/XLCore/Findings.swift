public enum SheetKey: Codable, Sendable, Hashable, Comparable {
    case part(PartName)  // normal case: a sheet is identified by its part
    case tabIndex(Int)  // part missing (A-02 sheetPartMissing)

    public static func < (lhs: SheetKey, rhs: SheetKey) -> Bool {
        switch (lhs, rhs) {
        case (.part(let l), .part(let r)): l < r
        case (.tabIndex(let l), .tabIndex(let r)): l < r
        case (.part, .tabIndex): true
        case (.tabIndex, .part): false
        }
    }
}

/// JSON: `{"kind": "part", "part": …}` or `{"kind": "tabIndex", "tabIndex": …}` (ADR-0008).
extension SheetKey {
    private enum Kind: String, Codable { case part, tabIndex }
    private enum CodingKeys: String, CodingKey { case kind, part, tabIndex }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .part: self = .part(try container.decode(PartName.self, forKey: .part))
        case .tabIndex: self = .tabIndex(try container.decode(Int.self, forKey: .tabIndex))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .part(let part):
            try container.encode(Kind.part, forKey: .kind)
            try container.encode(part, forKey: .part)
        case .tabIndex(let index):
            try container.encode(Kind.tabIndex, forKey: .kind)
            try container.encode(index, forKey: .tabIndex)
        }
    }
}

/// Minimal set for 0.1 findings. Extended for optimizers only via ADR.
public enum ObjectRef: Codable, Sendable, Hashable, Comparable {
    case part(PartName)
    case relationship(source: PartName, id: String)
    case sheet(SheetKey)
    case imageUsage(source: PartName, relationshipId: String)
    // 0.3+: .styleRecord(collection:index:), .cellRange(sheet:ref:), .definedName(scope:name:)

    /// Declaration order of the cases, then their values.
    public static func < (lhs: ObjectRef, rhs: ObjectRef) -> Bool {
        switch (lhs, rhs) {
        case (.part(let l), .part(let r)):
            l < r
        case (.relationship(let ls, let li), .relationship(let rs, let ri)):
            (ls, li) < (rs, ri)
        case (.sheet(let l), .sheet(let r)):
            l < r
        case (.imageUsage(let ls, let li), .imageUsage(let rs, let ri)):
            (ls, li) < (rs, ri)
        default:
            lhs.order < rhs.order
        }
    }

    private var order: Int {
        switch self {
        case .part: 0
        case .relationship: 1
        case .sheet: 2
        case .imageUsage: 3
        }
    }
}

/// JSON: `{"kind": <case name>, <named fields>}` (ADR-0008).
extension ObjectRef {
    private enum Kind: String, Codable { case part, relationship, sheet, imageUsage }
    private enum CodingKeys: String, CodingKey { case kind, part, source, id, sheet, relationshipId }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .part:
            self = .part(try container.decode(PartName.self, forKey: .part))
        case .relationship:
            self = .relationship(
                source: try container.decode(PartName.self, forKey: .source),
                id: try container.decode(String.self, forKey: .id))
        case .sheet:
            self = .sheet(try container.decode(SheetKey.self, forKey: .sheet))
        case .imageUsage:
            self = .imageUsage(
                source: try container.decode(PartName.self, forKey: .source),
                relationshipId: try container.decode(String.self, forKey: .relationshipId))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .part(let part):
            try container.encode(Kind.part, forKey: .kind)
            try container.encode(part, forKey: .part)
        case .relationship(let source, let id):
            try container.encode(Kind.relationship, forKey: .kind)
            try container.encode(source, forKey: .source)
            try container.encode(id, forKey: .id)
        case .sheet(let sheet):
            try container.encode(Kind.sheet, forKey: .kind)
            try container.encode(sheet, forKey: .sheet)
        case .imageUsage(let source, let relationshipId):
            try container.encode(Kind.imageUsage, forKey: .kind)
            try container.encode(source, forKey: .source)
            try container.encode(relationshipId, forKey: .relationshipId)
        }
    }
}

/// Namespaced code: "<ModuleID>.<name>", e.g. "A-02.hiddenSheets". Not an enum: a new module
/// must not edit Core.
public struct FindingCode: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(module: ModuleID, name: String) {
        rawValue = "\(module.rawValue).\(name)"
    }

    public static func < (lhs: FindingCode, rhs: FindingCode) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum Severity: String, Codable, Sendable, Comparable {
    case info
    case warning
    case error  // analysis of this module (or of the file, for F-01) was aborted

    public static func < (lhs: Severity, rhs: Severity) -> Bool {
        lhs.rank < rhs.rank
    }

    private var rank: Int {
        switch self {
        case .info: 0
        case .warning: 1
        case .error: 2
        }
    }
}

public struct Finding: Codable, Sendable, Hashable {
    public let code: FindingCode
    public let severity: Severity
    public let message: LocalizedText
    public let subjects: [ObjectRef]  // sorted; empty = whole workbook

    public init(code: FindingCode, severity: Severity, message: LocalizedText, subjects: [ObjectRef] = []) {
        self.code = code
        self.severity = severity
        self.message = message
        self.subjects = subjects.sorted()
    }
}
