import Crypto
import Foundation

public enum Sensitivity: String, Codable, Sendable {
    case address  // external link / external image target
    case userName  // sheet, table, pivot, defined name, codeName
    case content  // text of a cell or a formula (ADR-0015): hidden in every export but the list of changes
}

public enum ExportProfile: String, Sendable {
    case interface  // full values; in-memory only, never written by xlopt
    case userJSON  // U-03, `xlopt analyze --json`: addresses and contents hashed, names in clear
    case corpus  // `xlopt analyze --corpus`: addresses and names hashed
}

public struct Redaction: Sendable {
    public let profile: ExportProfile
    public let key: SymmetricKey?  // HMAC-SHA-256 truncated to 16 hex; nil only for .interface

    public init(profile: ExportProfile, key: SymmetricKey?) {
        self.profile = profile
        self.key = key
    }

    /// A key of 32 random bytes that lives as long as this value: hashes of one export can't be matched
    /// with those of another.
    public static func random(profile: ExportProfile) -> Redaction {
        Redaction(profile: profile, key: SymmetricKey(size: .bits256))
    }

    /// The text as this policy lets it leave the process: the value, or its keyed hash. JSON and Markdown
    /// both go through here. Throws when the value has to be hidden and there is no key.
    public func exported(_ text: SensitiveText) throws(RedactionError) -> String {
        guard hides(text.sensitivity) else { return text.value }
        guard let key else { throw RedactionError.missingKey }
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.value.utf8), using: key)
        return code.prefix(8).map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }

    func hides(_ sensitivity: Sensitivity) -> Bool {
        switch profile {
        case .interface: false
        case .userJSON: sensitivity != .userName
        case .corpus: true
        }
    }
}

public enum RedactionError: Error, Sendable, Equatable {
    case missingKey
}

extension CodingUserInfoKey {
    public static let redaction: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "redaction") else {
            preconditionFailure("CodingUserInfoKey rejected a constant name")
        }
        return key
    }()
}

/// Holds the real value in memory; the encoder hides it according to the export policy.
/// Encoding without a policy fails: a forgotten policy must not leak a name or an address.
public struct SensitiveText: Codable, Sendable, Hashable {
    public let value: String
    public let sensitivity: Sensitivity

    public init(value: String, sensitivity: Sensitivity) {
        self.value = value
        self.sensitivity = sensitivity
    }

    private enum CodingKeys: String, CodingKey { case value, sensitivity }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(exportedValue(encoder), forKey: .value)
        try container.encode(sensitivity, forKey: .sensitivity)
    }

    private func exportedValue(_ encoder: any Encoder) throws -> String {
        let context = EncodingError.Context(
            codingPath: encoder.codingPath, debugDescription: "No redaction policy or key for SensitiveText")
        guard let redaction = encoder.userInfo[.redaction] as? Redaction else {
            throw EncodingError.invalidValue("<sensitive>", context)
        }
        do {
            return try redaction.exported(self)
        } catch {
            throw EncodingError.invalidValue("<sensitive>", context)
        }
    }
}
