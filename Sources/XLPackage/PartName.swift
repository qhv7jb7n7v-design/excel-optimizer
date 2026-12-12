/// Normalized OPC part name; mapping to ZIP entry names (percent-encoding) is F-03's job.
public struct PartName: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func < (lhs: PartName, rhs: PartName) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
