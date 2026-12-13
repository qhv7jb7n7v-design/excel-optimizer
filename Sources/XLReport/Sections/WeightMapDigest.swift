import XLCore
import XLModules

/// The facts of A-01 that the screen and the Markdown section show (design 1.7 §3, §5). Raw numbers and
/// values: wording, formatting and escaping belong to whoever shows them.
public struct WeightMapDigest: Sendable {
    public static let topPartCount = 10

    public struct Category: Sendable {
        public let category: WeightCategory
        public let footprint, compressedSize, uncompressedSize: Int64
        public let partCount: Int
        public let share: Double  // of the file, 0...1
    }

    public let fileSize: Int64
    public let categories: [Category]  // the heaviest first
    public let parts: [PartWeight]  // all of them, the heaviest first
    public let sheets: [SheetWeight]  // the heaviest first; name unavailable → show `part`
    public let unaccountedBytes: Int64

    public var topParts: [PartWeight] { Array(parts.prefix(Self.topPartCount)) }

    public init(_ map: WeightMap) {
        fileSize = map.fileSize
        categories = map.categories.map { row in
            Category(
                category: row.category, footprint: row.footprint, compressedSize: row.compressedSize,
                uncompressedSize: row.uncompressedSize, partCount: row.partCount,
                share: map.fileSize > 0 ? Double(row.footprint) / Double(map.fileSize) : 0)
        }.sorted { ($1.footprint, $0.category) < ($0.footprint, $1.category) }
        parts = map.parts.sorted { ($1.footprint, $0.name) < ($0.footprint, $1.name) }
        // equal weights stay in tab order
        sheets = map.sheets.enumerated().sorted {
            ($1.element.footprint, $0.offset) < ($0.element.footprint, $1.offset)
        }.map(\.element)
        unaccountedBytes = map.unaccounted.reduce(0) { $0 + $1.length }
    }
}
