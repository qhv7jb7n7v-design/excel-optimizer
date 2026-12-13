import Synchronization

/// Limits against zip bombs and runaway XML (ADR-0001, ADR-0003).
public struct ReadLimits: Codable, Sendable {
    public var maxEntries = 100_000
    public var maxCentralDirectoryBytes: Int64 = 8 << 20
    public var maxMetadataPartBytes: Int64 = 8 << 20  // [Content_Types].xml, .rels
    public var maxRelationships = 200_000  // of the whole package: each one costs memory many times its bytes
    public var maxPartUncompressedBytes: Int64 = 4 << 30  // decompression only
    // ADR-0009: real parts above 1 MiB reach 100:1; smaller ones are bounded by their size alone
    public var maxCompressionRatio: Int64 = 200
    public var ratioCheckAfterBytes: Int64 = 1 << 20
    public var maxTotalUncompressedBytes: Int64 = 16 << 30  // per analysis
    public var defaultPrefixBytes: Int64 = 8 << 20
    public var maxTextAccumulationBytes = 1 << 20  // ADR-0003 rule 5
    public var xmlChunkBytes = 64 << 10
    public var maxBytesAfterXMLError: Int64 = 64 << 20  // read on to find a CRC or inflate error
    public var maxXMLDepth = 256  // libxml2 does not limit nesting in SAX mode
    public var maxUnknownNamespaces = 4_096  // distinct URIs outside the vocabulary, per part
    public var maxConcurrentPartReads = 4  // min(4, cores) at runtime (A2-5)

    public init() {}
}

/// Thread-safe counter for the total decompression limit.
public final class DecompressionBudget: Sendable {
    private let limit: Int64
    private let consumed = Atomic<Int64>(0)

    public init(limit: Int64) {
        self.limit = limit
    }

    /// Returns false once the limit is crossed; the caller marks the part limitExceeded.
    public func consume(_ bytes: Int64) -> Bool {
        consumed.wrappingAdd(bytes, ordering: .relaxed).newValue <= limit
    }
}
