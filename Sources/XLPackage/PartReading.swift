/// Streaming access to one part. Not Sendable: created and consumed inside one task (ADR-0003).
/// The reader itself arrives with F-02 (task 1.4).
public struct PartStream {}

@available(*, unavailable)
extension PartStream: Sendable {}

public enum LimitKind: String, Codable, Sendable { case partSize, ratio, total, text, prefix }

public enum PartReadError: Error, Sendable, Equatable {
    case missing
    case limitExceeded(LimitKind)
    case crcMismatch, sizeMismatch, inflate
    case xml(line: Int, column: Int, offset: Int64)
    case dtdForbidden
    case io(errno: Int32)  // the disk failed, not the data (design 1.4, decision R-4)
}

/// Read-only access; no write API exists on this type (НФТ-3).
public protocol ReadOnlyPackage: Sendable {
    func stream(_ part: PartName) throws(PartReadError) -> PartStream
    func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream
}

/// Entries, footprints, methods, CRC, zip64, unaccounted ranges. Filled in by F-02 (task 1.4).
public struct PackageIndex: Sendable {
    public init() {}
}

/// Content types, normalized relationships, reachability, orphans. Filled in by F-03 (task 1.4).
public struct PackageGraph: Sendable {
    public init() {}
}
