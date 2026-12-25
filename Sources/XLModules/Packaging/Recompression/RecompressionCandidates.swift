// PKG-001 (techcard §2): which entries are offered for recompression and which are left alone, and why.
// Decided from the package index alone: nothing is read or compressed here.

public enum SkipReason: String, Codable, Sendable, Hashable, CaseIterable {
    /// Method 0: ADR-0002, rule 4. Never taken, whatever it would gain: L1-5 would refuse the whole save
    /// (review 2.3, М-1), and the entries are JPEG, embedded workbooks and the like.
    case stored
    /// The part is at least `maxPartUncompressedBytes` (4 GiB) unpacked: no replacement is made.
    case partTooLargeToReplace
    /// Over the ratio limit of ADR-0009: the part cannot be read for recompression. Copied raw.
    case limitExceeded
}

public struct SkippedPart: Codable, Sendable, Hashable, Comparable {
    public let part: PartName
    public let reason: SkipReason

    public init(part: PartName, reason: SkipReason) {
        self.part = part
        self.reason = reason
    }

    public static func < (lhs: SkippedPart, rhs: SkippedPart) -> Bool {
        (lhs.part, lhs.reason.rawValue) < (rhs.part, rhs.reason.rawValue)
    }
}

/// The split of the file entries of a package.
public struct RecompressionCandidates: Sendable, Equatable {
    /// Deflated entries nothing speaks against, sorted. Whether one gets smaller is for Execution to find out.
    public let candidates: [PartName]
    /// Sorted by part.
    public let skipped: [SkippedPart]
    /// Sum of the compressed sizes of the candidates.
    public let candidateCompressedBytes: Int64

    /// Pure function of the index and the limits. `trash` (`PackageGraph.trashItems`) is no part of the workbook and is
    /// copied as it is.
    public init(index: PackageIndex, trash: Set<PartName>, limits: ReadLimits) {
        var candidates: [PartName] = []
        var skipped: [SkippedPart] = []
        var bytes: Int64 = 0
        for entry in index.entries {
            guard let part = entry.part, !trash.contains(part) else { continue }  // or a directory entry
            if let reason = Self.skipReason(
                method: entry.method, compressed: entry.compressedSize, uncompressed: entry.uncompressedSize,
                limits: limits)
            {
                skipped.append(SkippedPart(part: part, reason: reason))
            } else {
                candidates.append(part)
                bytes += entry.compressedSize
            }
        }
        self.candidates = candidates.sorted()
        self.skipped = skipped.sorted()
        candidateCompressedBytes = bytes
    }

    static func skipReason(
        method: CompressionMethod, compressed: Int64, uncompressed: Int64, limits: ReadLimits
    ) -> SkipReason? {
        if method != .deflated { return .stored }
        if uncompressed >= limits.maxPartUncompressedBytes { return .partTooLargeToReplace }
        // The ratio rule of the reader (ADR-0009)
        if !limits.acceptsRatio(uncompressed: uncompressed, compressed: compressed) { return .limitExceeded }
        return nil
    }
}
