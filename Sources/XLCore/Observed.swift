import Foundation

public enum UnavailableReason: String, Codable, Sendable, CaseIterable {
    case binaryPart  // .xlsb level A (A-02)
    case malformed  // XML error, DTD, CRC mismatch in this part
    case limitExceeded  // ADR-0001 / ADR-0003 limits
    case partMissing  // relationship target not in the package
    case notInThisVersion  // known, not implemented yet (EMF frame, group scaling: A-03 → 0.4)
    case unknownDisplaySize  // image size on sheet could not be determined (A-03)
}

extension PartReadError {
    /// The one mapping used by all modules.
    public var unavailableReason: UnavailableReason {
        switch self {
        case .missing: .partMissing
        case .limitExceeded: .limitExceeded
        case .crcMismatch, .sizeMismatch, .inflate, .xml, .dtdForbidden, .io: .malformed
        }
    }
}

/// "In the file / not in the file / there but not readable".
/// JSON: the value itself, `null`, or `{"unavailable": reason}`.
public enum Observed<Value: Codable & Sendable>: Codable, Sendable {
    case value(Value)
    case absent  // not in the file (element optional and missing)
    case unavailable(UnavailableReason)  // in the file, but not readable / not by this version

    private enum CodingKeys: String, CodingKey { case unavailable }

    public init(from decoder: any Decoder) throws {
        if try decoder.singleValueContainer().decodeNil() {
            self = .absent
        } else if let container = try? decoder.container(keyedBy: CodingKeys.self),
            container.allKeys.count == 1
        {
            self = .unavailable(try container.decode(UnavailableReason.self, forKey: .unavailable))
        } else {
            self = .value(try decoder.singleValueContainer().decode(Value.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .value(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .absent:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .unavailable(let reason):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(reason, forKey: .unavailable)
        }
    }
}

extension Observed: Equatable where Value: Equatable {}
extension Observed: Hashable where Value: Hashable {}

/// A number with one decimal place, stored as tenths so that reports are byte-stable across platforms.
public struct Fixed1: Codable, Sendable, Hashable, Comparable {
    public let tenths: Int64

    public init(rounding value: Double) {
        let scaled = (value * 10).rounded(.toNearestOrEven)
        tenths = Int64(exactly: scaled) ?? 0  // NaN, infinity and out-of-range values become 0
    }

    public init(from decoder: any Decoder) throws {
        self.init(rounding: try decoder.singleValueContainer().decode(Double.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(
            Decimal(sign: tenths < 0 ? .minus : .plus, exponent: -1, significand: Decimal(tenths.magnitude)))
    }

    public static func < (lhs: Fixed1, rhs: Fixed1) -> Bool {
        lhs.tenths < rhs.tenths
    }
}
