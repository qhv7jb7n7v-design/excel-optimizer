public enum CompressionMethod: UInt16, Sendable, Codable {
    case stored = 0
    case deflated = 8
}

/// A byte range of the file.
public struct ByteRange: Codable, Sendable, Hashable, Comparable {
    public let offset, length: Int64

    public init(offset: Int64, length: Int64) {
        self.offset = offset
        self.length = length
    }

    public static func < (lhs: ByteRange, rhs: ByteRange) -> Bool {
        (lhs.offset, lhs.length) < (rhs.offset, rhs.length)
    }
}

public struct ZipEntryInfo: Sendable, Hashable {
    public let part: PartName?  // nil for directory entries ("xl/")
    public let entryName: String  // as written (CP437 or UTF-8 by flag bit 11), before "\" → "/"
    public let method: CompressionMethod
    public let flags: UInt16
    public let crc32: UInt32  // from the central directory, also with bit 3
    public let compressedSize, uncompressedSize: Int64
    public let localHeader: ByteRange  // 30 + name + extra
    public let dataDescriptorLength: Int64  // 0, 12, 16, 20 or 24
    public let centralRecord: ByteRange  // 46 + name + extra + comment

    /// Bytes that disappear with the entry: local header + data + descriptor + central record (A-01 §2.2).
    public var footprint: Int64 {
        localHeader.length + compressedSize + dataDescriptorLength + centralRecord.length
    }
}

public enum ArchiveRecordKind: String, Codable, Sendable { case endOfCentralDirectory, zip64End, zip64Locator }

public struct ArchiveRecord: Sendable, Hashable {
    public let kind: ArchiveRecordKind
    public let range: ByteRange
}

/// Entries, footprints, methods, CRC, zip64, unaccounted ranges (F-02).
public struct PackageIndex: Sendable {
    public let fileSize: Int64
    public let entries: [ZipEntryInfo]  // central-directory order
    public let physicalOrder: [Int]  // indices into `entries`, by local header offset
    public let archiveRecords: [ArchiveRecord]  // EOCD (with comment), ZIP64 EOCD, locator; file order
    public let unaccounted: [ByteRange]  // sorted: prefix, gaps, tail after EOCD comment
    public let isZip64: Bool  // EOCD64 or locator or any central 0x0001 extra (as the F-01 reference)
    public let hasBackslashNames: Bool
    /// Without bit 3 a local header states CRC and sizes too, and here some differ from the directory.
    public let hasLocalHeaderMismatch: Bool

    /// Raw header values for the writer of 0.2 (ADR-0001, property 1), parallel to `entries`.
    package let raw: RawZipArchive

    private let entryIndex: [String: Int]

    init(
        raw: RawZipArchive, entries: [ZipEntryInfo], physicalOrder: [Int], archiveRecords: [ArchiveRecord],
        unaccounted: [ByteRange], hasBackslashNames: Bool, hasLocalHeaderMismatch: Bool, entryIndex: [String: Int]
    ) {
        fileSize = Int64(raw.fileSize)
        self.raw = raw
        self.entries = entries
        self.physicalOrder = physicalOrder
        self.archiveRecords = archiveRecords
        self.unaccounted = unaccounted
        isZip64 =
            raw.zip64End != nil || raw.zip64Locator != nil || raw.entries.contains { $0.hasCentralZip64Extra }
        self.hasBackslashNames = hasBackslashNames
        self.hasLocalHeaderMismatch = hasLocalHeaderMismatch
        self.entryIndex = entryIndex
    }

    /// Sorted, without directory entries.
    public var parts: [PartName] {
        entries.compactMap(\.part).sorted()
    }

    /// ASCII case-insensitive (OPC part name equivalence).
    public func entry(for part: PartName) -> ZipEntryInfo? {
        position(of: part).map { entries[$0] }
    }

    func position(of part: PartName) -> Int? {
        entryIndex[Self.key(part.rawValue)]
    }

    static func key(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(name.unicodeScalars.count)
        for scalar in name.unicodeScalars {
            if ("A"..."Z").contains(scalar), let lower = Unicode.Scalar(scalar.value + 32) {
                scalars.append(lower)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}
