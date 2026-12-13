/// How much of the text of a file a collector holds: the strings, and their UTF-8 bytes. A part compresses a
/// thousand times, so whatever grows with its elements is bounded; past a limit the part is `limitExceeded`.
struct Kept: Sendable, Equatable {
    var items = 0
    var bytes = 0

    mutating func add(_ value: String) {
        add(Kept(items: 1, bytes: value.utf8.count))
    }

    mutating func add(_ other: Kept) {
        items += other.items
        bytes += other.bytes
    }

    func exceeds(_ limit: Kept) -> Bool {
        items > limit.items || bytes > limit.bytes
    }
}

/// The limits of the collectors. Real workbooks stay far below each.
enum KeptLimits {
    // one part
    static let workbookList = Kept(items: 100_000, bytes: 4 << 20)  // `pivotCache`, `externalReference`
    static let definedNames = Kept(items: 1_000_000, bytes: 32 << 20)
    static let cellRefs = Kept(items: 1_000_000, bytes: 16 << 20)  // of comments and of thread roots
    static let pivotCacheIds = Kept(items: 100_000, bytes: 4 << 20)
    static let headerFooterIds = Kept(items: 1_000, bytes: 1 << 20)
    // all parts of a workbook together
    static let allCellRefs = Kept(items: 2_000_000, bytes: 32 << 20)
    static let allPivotCacheIds = Kept(items: 500_000, bytes: 16 << 20)
    static let allImageReferences = Kept(items: 500_000, bytes: 8 << 20)  // design 1.6 T6
}
