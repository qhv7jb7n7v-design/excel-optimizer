import Crypto
import XLPackage

/// The normal form of one sheet (design 3.2, section 5.2): what its user sees and computes, as digests. Allowed
/// edits leave it the same; the form of the source and the form of the copy are compared, and neither knows the
/// rule by which cells were removed. Beside it are the numbers and digests that `DeclaredChanges` compares.
struct SheetForm: Sendable {
    /// Digests of the rows of one group; nil: nothing was written, which equals a group that is not there.
    struct Group: Sendable, Equatable {
        /// Every cell but an empty plain one: address and bytes.
        var content: [UInt8]?
        /// Per row: where the visible key differs from that of the columns.
        var visibleStyle: [UInt8]?
        var rowAttributes: [UInt8]?
        /// The bytes of the rows, for the source without the declared cuts.
        var declared: [UInt8]?
    }

    struct FormatBlock: Sendable, Equatable {
        let digest: [UInt8]
        /// As written, between the quotes.
        let sqref: [UInt8]
        let rules: Int
    }

    /// What the declared edit takes from the source by L2's own count.
    struct Tally: Sendable, Equatable {
        var cells: Int64 = 0
        var rowsOfCells: Int64 = 0
        var styledRows: Int64 = 0
        var rowsOfStyles: Int64 = 0
        /// Rows that go when both range operations are applied.
        var rowsOfBoth: Int64 = 0
        var columns: Int64 = 0
        var removedColumns: Int64 = 0
    }

    /// By number of the block of `blockRows` rows, or by row for a detailed reading.
    var groups: [Int: Group] = [:]
    var columnLooks: [UInt8] = []
    var columnAttributes: [UInt8] = []
    var otherElements: [UInt8] = []
    /// `pageSetup/@r:id` values; the elements without them are part of `otherElements`.
    var pageSetupIDs: [String] = []
    var boundary = DataBoundary(maxRow: 0, maxColumn: 0)
    /// The rectangle of all `c` elements; nil without one.
    var cells: CellArea?
    /// `dimension/@ref` as written; nil without the element.
    var dimension: [UInt8]?
    var formatBlocks: [FormatBlock] = []
    /// `conditionalFormatting` somewhere below a child of the root, as in `mc:AlternateContent`.
    var hasNestedFormatting = false
    /// The bytes outside the rows, for the source without the declared cuts.
    var declaredOutside: [UInt8] = []
    var tally = Tally()

    /// Merges and links of the sheet; nil: a reference could not be read.
    var areas: [CellArea]?
    /// The merges among them; nil: some cannot be read.
    var merges: [CellArea]?
    /// Data validation, the x14 kind too; nil: a reference could not be read.
    var inputAreas: [CellArea]?

    /// For `FormatRules`: a small document with the root tag of the sheet, every
    /// `conditionalFormatting` child and `extLst`. Only if asked for.
    var formatting: [UInt8]?

    static let blockRows = 1_024

    /// The checks of the normal form alone, without a plan (also for `xlopt validate`). `groupIsRow` tells what
    /// the numbers of the groups are. Conditional formatting is compared by its bytes unless `comparesFormatting`
    /// is false: then `FormatRules` compares the rules.
    func differences(
        in copy: SheetForm, part: PartName, groupIsRow: Bool = false, comparesFormatting: Bool = true
    ) -> [L2Difference] {
        var found: [L2Difference] = []
        func add(_ check: L2Check, _ row: Int? = nil) {
            found.append(L2Difference(part: part, check: check, row: row))
        }
        for key in differingGroups(in: copy) {
            let row = groupIsRow ? key : key * Self.blockRows + 1
            let (old, new) = (groups[key] ?? Group(), copy.groups[key] ?? Group())
            if old.content != new.content { add(.content, row) }
            if old.visibleStyle != new.visibleStyle { add(.visibleStyle, row) }
            if old.rowAttributes != new.rowAttributes { add(.rowAttributes, row) }
        }
        if columnLooks != copy.columnLooks { add(.visibleStyle) }
        if columnAttributes != copy.columnAttributes { add(.columnAttributes) }
        // a printer setting may be dropped (META-001), never exchanged or added
        if otherElements != copy.otherElements || !copy.keepsOrder(of: pageSetupIDs) { add(.otherElements) }
        if boundary != copy.boundary { add(.boundary) }
        if copy.dimension != dimension, !copy.dimensionMatchesCells { add(.dimension) }
        if comparesFormatting, formatBlocks != copy.formatBlocks { add(.formatRules) }
        return found
    }

    /// Groups with any difference, the declared bytes included, in ascending order.
    func differingGroups(in copy: SheetForm) -> [Int] {
        Set(groups.keys).union(copy.groups.keys).filter { groups[$0] != copy.groups[$0] }.sorted()
    }

    /// `dimension/@ref` is the rectangle of the cells, `A1` for a sheet without any (RANGE-001 §2.7).
    var dimensionMatchesCells: Bool {
        guard let dimension, let areas = L2Reference.areas(dimension), areas.count == 1 else { return false }
        return areas.first == cells ?? CellArea(firstRow: 1, firstColumn: 1, lastRow: 1, lastColumn: 1)
    }

    private func keepsOrder(of source: [String]) -> Bool {
        var rest = source[...]
        for id in pageSetupIDs {
            guard let index = rest.firstIndex(where: { $0.utf8.elementsEqual(id.utf8) }) else { return false }
            rest = rest[(index + 1)...]
        }
        return true
    }
}

/// SHA-256 of bytes that come in small pieces.
struct L2Digest {
    private static let capacity = 64 << 10
    private var hasher = SHA256()
    private(set) var buffer: [UInt8] = []
    private(set) var isEmpty = true

    init() {
        buffer.reserveCapacity(Self.capacity + 4_096)
    }

    mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }
        isEmpty = false
        if bytes.count >= Self.capacity {
            flush()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(bytes))
            return
        }
        buffer.append(contentsOf: bytes)
        if buffer.count >= Self.capacity { flush() }
    }

    mutating func append(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { append($0) }
    }

    /// A number in four bytes: rows, columns and lengths of a part fit.
    mutating func append(_ number: Int) {
        isEmpty = false
        let value = UInt32(truncatingIfNeeded: number)
        buffer.append(UInt8(truncatingIfNeeded: value))
        buffer.append(UInt8(truncatingIfNeeded: value >> 8))
        buffer.append(UInt8(truncatingIfNeeded: value >> 16))
        buffer.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private mutating func flush() {
        guard !buffer.isEmpty else { return }
        buffer.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        buffer.removeAll(keepingCapacity: true)
    }

    /// The digest of what was written since the last call, nil for nothing.
    mutating func finish() -> [UInt8]? {
        guard !isEmpty else { return nil }
        flush()
        let digest = Array(hasher.finalize())
        hasher = SHA256()
        isEmpty = true
        return digest
    }
}
