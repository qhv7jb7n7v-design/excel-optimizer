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
    /// A range of one sheet, "B2" or "B2:C9" as the sheet writes it (design 5.2, section 9).
    case cellRange(sheet: SheetKey, ref: String)
    // later: .styleRecord(collection:index:), .definedName(scope:name:)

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
        case (.cellRange(let ls, let lr), .cellRange(let rs, let rr)):
            ls == rs ? lr < rr : ls < rs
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
        case .cellRange: 4
        }
    }
}

/// JSON: `{"kind": <case name>, <named fields>}` (ADR-0008).
extension ObjectRef {
    private enum Kind: String, Codable { case part, relationship, sheet, imageUsage, cellRange }
    private enum CodingKeys: String, CodingKey { case kind, part, source, id, sheet, relationshipId, ref }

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
        case .cellRange:
            self = .cellRange(
                sheet: try container.decode(SheetKey.self, forKey: .sheet),
                ref: try container.decode(String.self, forKey: .ref))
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
        case .cellRange(let sheet, let ref):
            try container.encode(Kind.cellRange, forKey: .kind)
            try container.encode(sheet, forKey: .sheet)
            try container.encode(ref, forKey: .ref)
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

    private enum CodingKeys: String, CodingKey { case code, severity, message, subjects }
    private enum TopicKey: String, CodingKey { case topic }

    /// As the synthesized form, and "topic" when the encoder was given `FindingTopics` that knows the finding.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(severity, forKey: .severity)
        try container.encode(message, forKey: .message)
        try container.encode(subjects, forKey: .subjects)
        let topics = encoder.userInfo[.findingTopics] as? FindingTopics
        var extra = encoder.container(keyedBy: TopicKey.self)
        try extra.encodeIfPresent(topics?.topic(self), forKey: .topic)
    }
}

/// Which section of "Problems" a finding belongs to. The catalog of codes is above Core (`ProblemCatalog` of
/// XLReport); Core only writes what it is told into JSON.
public struct FindingTopics: Sendable {
    public let topic: @Sendable (Finding) -> String?

    public init(_ topic: @escaping @Sendable (Finding) -> String?) {
        self.topic = topic
    }
}

extension CodingUserInfoKey {
    public static let findingTopics: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "findingTopics") else {
            preconditionFailure("CodingUserInfoKey rejected a constant name")
        }
        return key
    }()
}
