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
