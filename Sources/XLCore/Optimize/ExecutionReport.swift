import Foundation

/// What Execution wrote (design 2.2, 4.1, step 9): sizes, what happened to every planned part, L1, codecs, time.
/// Attribution of the saving to opportunities (design 2.2, 6.2) is the dry run's (T14): the part outcomes here
/// are its input.
public struct ExecutionReport: Codable, Sendable, Equatable {
    public let target: URL
    /// Sorted.
    public let selected: [OpportunityID]
    public let sourceSize: Int64
    public let resultSize: Int64
    /// Of the source, as `SourceIntegrity` computed it and L1-8 confirmed before the commit.
    public let sourceSHA256: String
    /// One per planned part, in the order of the plan (sorted by part).
    public let parts: [PartOutcome]
    /// ZIP64 records or fields were added because a value no longer fitted in 32 bits.
    public let becameZip64: Bool
    public let l1: L1Report
    /// "libdeflate 1.27 level 9; zlib <version> level 6 above 256 MiB".
    public let codecs: String
    public let durations: PhaseDurations

    public var saved: Int64 { sourceSize - resultSize }
}

public struct PartOutcome: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case deleted
        /// PKG-001: the new deflate is strictly smaller.
        case recompressed
        /// PKG-001: copied raw, the new deflate was not smaller.
        case notSmaller
        /// Content changed by cuts, always re-deflated.
        case edited
    }

    public let part: PartName
    public let kind: Kind
    public let compressedBefore: Int64
    /// 0 for a deleted part.
    public let compressedAfter: Int64
    public let uncompressedBefore: Int64
    public let uncompressedAfter: Int64
    /// Local header + data + descriptor + directory record in the source (A-01 §2.2): what a deletion saves.
    public let footprintBefore: Int64
}

/// Seconds per phase, informative (not for golden JSON).
public struct PhaseDurations: Codable, Sendable, Equatable {
    public let verifyingSource: Fixed1
    public let writing: Fixed1
    public let validating: Fixed1
    public let committing: Fixed1
}
