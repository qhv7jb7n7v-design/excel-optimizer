import Crypto
import Foundation

public enum Sensitivity: String, Codable, Sendable {
    case address  // external link / external image target
    case userName  // sheet, table, pivot, defined name, codeName
}

public enum ExportProfile: String, Sendable {
    case interface  // full values; in-memory only, never written by xlopt
    case userJSON  // U-03, `xlopt analyze --json`: addresses hashed, names in clear
    case corpus  // `xlopt analyze --corpus`: addresses and names hashed
}

public struct Redaction: Sendable {
    public let profile: ExportProfile
    public let key: SymmetricKey?  // HMAC-SHA-256 truncated to 16 hex; nil only for .interface

    public init(profile: ExportProfile, key: SymmetricKey?) {
        self.profile = profile
        self.key = key
    }

    func hides(_ sensitivity: Sensitivity) -> Bool {
        switch profile {
        case .interface: false
        case .userJSON: sensitivity == .address
        case .corpus: true
        }
    }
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
        guard redaction.hides(sensitivity) else { return value }
        guard let key = redaction.key else {
            throw EncodingError.invalidValue("<sensitive>", context)
        }
        let code = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)
        return code.prefix(8).map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }
}
