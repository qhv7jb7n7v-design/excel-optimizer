/// Stable module identifier, e.g. "F-01", "A-02", "PKG-001".
public struct ModuleID: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func < (lhs: ModuleID, rhs: ModuleID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Localizable message: String Catalog key + typed arguments. Core never resolves it;
/// App and CLI do (ADR-0004: no String(localized:) in Core).
public struct LocalizedText: Codable, Sendable, Hashable {
    public let key: String  // "finding.A-02.hiddenSheets"
    public let arguments: [TextArgument]

    public init(key: String, arguments: [TextArgument] = []) {
        self.key = key
        self.arguments = arguments
    }
}

public enum TextArgument: Codable, Sendable, Hashable {
    case integer(Int64)
    case byteCount(Int64)  // formatted per locale: "12,3 МБ" / "12.3 MB"
    case part(PartName)  // never redacted: part names carry no user data
    case sensitive(SensitiveText)  // sheet, table, name, address: redacted per export policy
    case literal(String)  // fixed technical token only, e.g. "ZIP64"
}

/// JSON: `{"kind": <case name>, <one named field>}` (ADR-0008).
extension TextArgument {
    private enum Kind: String, Codable { case integer, byteCount, part, sensitive, literal }
    private enum CodingKeys: String, CodingKey { case kind, value, bytes, part, text, token }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .integer: self = .integer(try container.decode(Int64.self, forKey: .value))
        case .byteCount: self = .byteCount(try container.decode(Int64.self, forKey: .bytes))
        case .part: self = .part(try container.decode(PartName.self, forKey: .part))
        case .sensitive: self = .sensitive(try container.decode(SensitiveText.self, forKey: .text))
        case .literal: self = .literal(try container.decode(String.self, forKey: .token))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .integer(let value):
            try container.encode(Kind.integer, forKey: .kind)
            try container.encode(value, forKey: .value)
        case .byteCount(let bytes):
            try container.encode(Kind.byteCount, forKey: .kind)
            try container.encode(bytes, forKey: .bytes)
        case .part(let part):
            try container.encode(Kind.part, forKey: .kind)
            try container.encode(part, forKey: .part)
        case .sensitive(let text):
            try container.encode(Kind.sensitive, forKey: .kind)
            try container.encode(text, forKey: .text)
        case .literal(let token):
            try container.encode(Kind.literal, forKey: .kind)
            try container.encode(token, forKey: .token)
        }
    }
}
