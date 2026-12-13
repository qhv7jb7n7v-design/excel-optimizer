/// The model of techcard A-01: what the bytes of the file consist of.
/// Invariant: the footprints of `categories` add up to `fileSize`.
public struct WeightMap: AnalyzerReport {
    public static let schemaVersion = 1
    public let fileSize: Int64
    public let categoryTableVersion: Int
    public let categories: [CategoryWeight]  // sorted by category; only those with parts or bytes
    public let parts: [PartWeight]  // sorted by name
    public let sheets: [SheetWeight]  // tab order; only sheets that have a part
    public let sharedBetweenSheets: [PartName]
    public let zipStructureBytes: ZipStructureBytes
    public let unaccounted: [ByteRange]
}

public struct CategoryWeight: Codable, Sendable {
    public let category: WeightCategory
    public let footprint, compressedSize, uncompressedSize: Int64
    public let partCount: Int
}

public struct PartWeight: Codable, Sendable {
    public let name: PartName
    public let category: WeightCategory
    public let relationship: RelationshipKind?  // normalized incoming type; nil if nothing live points at it
    public let contentType: String?
    public let compressedSize, uncompressedSize, footprint: Int64
    public let compressionMethod: UInt16
    public let isOrphan: Bool
}

/// The parts only this sheet leads to, the sheet itself included. Weights of sheets do not add up to the file.
public struct SheetWeight: Codable, Sendable {
    public let part: PartName
    public let name: Observed<SensitiveText>  // unavailable → the UI shows the part name
    public let ownedParts: [PartName]
    public let footprint, uncompressedSize: Int64
}

public struct ZipStructureBytes: Codable, Sendable {
    public let perPartHeaders: Int64  // local headers, data descriptors, central records; inside part footprints
    public let archiveRecords: Int64  // end records and directory entries; the `zipOverhead` category
}
