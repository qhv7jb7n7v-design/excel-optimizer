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
    // ADR-0009, item 1: libxml2 reads a tag in one call and compares its attributes pairwise
    public var maxXMLTagBytes = 4 << 20  // of UTF-16: characters
    public var maxXMLTagAttributes = 1_000  // namespace declarations are counted
    public var maxUnknownNamespaces = 4_096  // distinct URIs outside the vocabulary, per part
    public var maxConcurrentPartReads = 4  // min(4, cores) at runtime (A2-5)
    // Macros (design 4.2, section 8). Past any of them the project counts as not read.
    public var maxVBAProjectBytes: Int64 = 64 << 20  // `vbaProject.bin`
    public var maxVBATextBytes = 64 << 20  // decompressed text of all modules
    public var maxVBAFormBytes = 4 << 20  // the forms are searched once per length of a name
    public var maxVBAModules = 10_000  // modules and forms

    public init() {}

    /// The ratio rule, one for everybody: the reader stops a part by it, the writer never makes a part that breaks
    /// it, and L1 checks the writer (ADR-0009, item 2). `uncompressed`: what has come out so far, or the whole size.
    public func acceptsRatio(uncompressed: Int64, compressed: Int64) -> Bool {
        guard uncompressed > ratioCheckAfterBytes else { return true }
        let (ceiling, overflow) = max(compressed, 1).multipliedReportingOverflow(by: maxCompressionRatio)
        return overflow || uncompressed <= ceiling
    }

    /// The least compressed size `acceptsRatio` takes for this content; 0 if any will do.
    package func leastCompressedSize(uncompressed: Int64) -> Int64 {
        guard !acceptsRatio(uncompressed: uncompressed, compressed: 1) else { return 0 }
        guard maxCompressionRatio > 0 else { return .max }
        return (uncompressed - 1) / maxCompressionRatio + 1
    }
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
