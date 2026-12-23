import XLPackage

/// What `SheetCutter` found on one sheet. One reading gives the numbers of every choice the user can make: RANGE-001
/// alone, RANGE-002 alone, and both (design 3.2, section 2.3). It holds no addresses of the workbook but `usedArea`.
package struct SheetTally: Sendable, Hashable {
    // RANGE-001; the same whether RANGE-002 is selected or not
    package internal(set) var cells: Int64 = 0
    /// Rows that go with RANGE-001 alone. With both selected they are part of `rowsTogether`.
    package internal(set) var cellRows: Int64 = 0
    /// Source bytes cut for RANGE-001: its cells and the shells of `cellRows`. The new `dimension` is not counted.
    package internal(set) var cellBytes: Int64 = 0
    /// The rectangle around every cell that stays after RANGE-001; nil: no cell stays (`dimension` becomes `A1`).
    package internal(set) var usedArea: CellArea?

    // RANGE-002; zeros without an `input`
    package internal(set) var styledRows: Int64 = 0
    package internal(set) var styledColumns: Int64 = 0
    package internal(set) var removedColumns: Int64 = 0
    /// Rows that go with RANGE-002 alone.
    package internal(set) var rowsAlone: Int64 = 0
    /// All rows that go with both selected.
    package internal(set) var rowsTogether: Int64 = 0
    /// Source bytes cut for RANGE-002 alone.
    package internal(set) var lineBytesAlone: Int64 = 0
    /// Its share when RANGE-001 is selected too: also the shells of the rows only both can remove (ADR-0012, item 5).
    package internal(set) var lineBytesTogether: Int64 = 0

    /// Empty cells past the data that stay.
    package internal(set) var keptCells = Kept()
    /// Rows and `col` elements past the data that keep their style.
    package internal(set) var keptRows = Kept()
    package internal(set) var keptColumns = Kept()

    /// How many patches `locate` would make, the new `dimension` included; `elements`, `formats` and
    /// `numbers` are not counted.
    package internal(set) var patches = PatchCounts()

    /// Source bytes cut by `SheetEdit.elements`, one number for each edit.
    package internal(set) var elementBytes: [Int64] = []

    /// `SheetEdit.numbers` (LINK-001): the numbers of its moves in the source, those of removed rules too.
    package internal(set) var linkNumbers = 0
    /// How much longer the new digits are than the old ones; negative: shorter. Not in `FormatTally.sizeChange`.
    package internal(set) var linkNumberGrowth: Int64 = 0

    /// For the three choices. Both together may need fewer patches than either: a row that goes is one patch.
    package struct PatchCounts: Sendable, Hashable {
        /// RANGE-001 alone, RANGE-002 alone, both.
        package internal(set) var cells = 0
        package internal(set) var lines = 0
        package internal(set) var together = 0

        var largest: Int { max(cells, lines, together) }
    }

    package struct Kept: Sendable, Hashable {
        /// By protected area, and `otherMarkup`.
        package internal(set) var reasons: [KeptReason: Int64] = [:]
        /// Kept by RANGE-002 only: data validation.
        package internal(set) var input: Int64 = 0
        /// `col` elements over both the data and the tail.
        package internal(set) var crossesData: Int64 = 0
        /// Kept for their look, one entry for each pair of visible classes.
        package internal(set) var styles: [KeptStyle] = []

        package var total: Int64 {
            reasons.values.reduce(0, +) + input + crossesData + styles.reduce(0) { $0 + $1.count }
        }
    }

    /// `VisibleStyles.whyKept(style:insteadOf:)` of the two indices gives the reason of all `count`.
    package struct KeptStyle: Sendable, Hashable {
        /// `cellXfs` index of the first one met; -1: the number in the file cannot be read.
        package let style: Int
        /// `cellXfs` index of what would show in its place; -1 as above.
        package let fallback: Int
        package internal(set) var count: Int64
    }

    /// What `CellTrim.expected` must be.
    package var cellCounts: CellTrimCounts { CellTrimCounts(cells: cells, rows: cellRows) }

    /// What `LineStyleTrim.expected` must be.
    package var lineCounts: LineStyleCounts {
        LineStyleCounts(
            rows: styledRows, columns: styledColumns, removedColumns: removedColumns, removedRowsAlone: rowsAlone,
            removedRowsWithCells: rowsTogether)
    }
}

/// The visible classes of `SheetBasis` as the cutter compares them.
struct StyleClasses {
    static let unknown = UInt32.max
    /// Stands for an index that cannot be read: equal to nothing, itself included.
    static let unreadable = -1

    private let classes: [UInt32]

    init(_ classes: [UInt32]) { self.classes = classes }

    func number(_ style: Int) -> UInt32 {
        classes.indices.contains(style) ? classes[style] : Self.unknown
    }

    /// An unknown class is equal to nothing, the same index included: L2 does not take such a change either.
    func looksSame(_ style: Int, _ other: Int) -> Bool {
        let known = number(style)
        return known != Self.unknown && known == number(other)
    }
}

/// The fonts of `SheetBasis`, and the ones that hold up the row being read: of its style and of the cells that stay.
struct RowFonts {
    private let fonts: [StyleFont]
    private var held: [StyleFont] = []
    /// Of empty cells that hold up the row for their like only.
    private var loose: [StyleFont] = []
    /// Past so many faces the row has no memory for more: its cells stay.
    private static let limit = 64

    init(_ fonts: [StyleFont]) { self.fonts = fonts }

    func font(_ style: Int) -> StyleFont {
        fonts.indices.contains(style) ? fonts[style] : .unknown
    }

    func isSame(_ style: Int, _ other: Int) -> Bool {
        let own = font(style)
        return own != .unknown && own == font(other)
    }

    mutating func startRow() {
        if !held.isEmpty { held.removeAll(keepingCapacity: true) }
        if !loose.isEmpty { loose.removeAll(keepingCapacity: true) }
    }

    mutating func hold(_ style: Int, isEmpty: Bool) {
        let font = font(style)
        guard font != .quiet, font != .unknown, !holds(font) else { return }
        guard font.manner == 0 else {
            if isEmpty, loose.count < Self.limit { loose.append(font) }
            return
        }
        held.removeAll { $0.face == font.face }
        if held.count < Self.limit { held.append(font) }
    }

    /// The row is as high without a cell of this style.
    func holds(_ style: Int) -> Bool { holds(font(style)) }

    private func holds(_ font: StyleFont) -> Bool {
        font == .quiet || font != .unknown && held.contains { $0.face == font.face && $0.size >= font.size }
            || font != .unknown && loose.contains(font)
    }
}

/// Counts patches as `SplicePatchList` joins them, without keeping any: a cut goes on where the last one of its kind
/// ended. The cuts must come in the order of the document.
struct PatchCounter {
    private(set) var count = 0
    private var kind = SplicePatch.Kind.value
    private var end: Int64 = -1

    /// `pieces` cuts that do not touch each other, the first one at the start of `range`, the last one at its end.
    mutating func add(_ kind: SplicePatch.Kind, _ range: Range<Int64>, pieces: Int = 1) {
        let goesOn = kind == self.kind && range.lowerBound == end
        count += goesOn ? pieces - 1 : pieces
        self.kind = kind
        end = range.upperBound
    }
}

/// Counts kept elements by pair of classes. Neighbours are mostly alike, so the last pair is looked at first.
struct KeptStyleCounter {
    private struct Pair: Hashable {
        let style, fallback: UInt32
    }

    private var indices: [Pair: Int] = [:]
    private(set) var styles: [SheetTally.KeptStyle] = []
    private var last = 0

    mutating func add(_ style: Int, insteadOf fallback: Int, _ classes: StyleClasses) {
        if last < styles.count, styles[last].style == style, styles[last].fallback == fallback {
            styles[last].count += 1
            return
        }
        let pair = Pair(style: classes.number(style), fallback: classes.number(fallback))
        if let index = indices[pair] {
            last = index
            styles[index].count += 1
        } else {
            last = styles.count
            indices[pair] = last
            styles.append(SheetTally.KeptStyle(style: style, fallback: fallback, count: 1))
        }
    }
}

/// Which protected area covers a column (or the whole line) at the current row. Areas come by first row, the rows
/// ascend, so the last covered row is all there is to remember; the check of a cell takes constant time.
struct AreaCover {
    /// `row` is the last covered one; `code` tells the reason. Two are kept, so that the reason of the area met
    /// first is given while it lasts.
    private struct Slot {
        var firstEnd: Int32 = 0
        var lastEnd: Int32 = 0
        var firstCode: UInt8 = 0
        var lastCode: UInt8 = 0
    }

    private var slots: [Slot]

    init(count: Int) { slots = [Slot](repeating: Slot(), count: count) }

    /// The area starts at `row` or above it, and lasts to `end`.
    mutating func cover(_ range: ClosedRange<Int>, from row: Int, to end: Int, code: UInt8) {
        let row = Int32(clamping: row)
        let end = Int32(clamping: end)
        guard end >= row else { return }
        for index in range {
            if slots[index].firstEnd < row {
                if slots[index].lastEnd >= row {
                    slots[index].firstEnd = slots[index].lastEnd
                    slots[index].firstCode = slots[index].lastCode
                } else {
                    slots[index].firstEnd = end
                    slots[index].firstCode = code
                }
            }
            if slots[index].lastEnd < end {
                slots[index].lastEnd = end
                slots[index].lastCode = code
            }
        }
    }

    func code(at index: Int, row: Int) -> UInt8? {
        let slot = slots[index]
        if Int(slot.firstEnd) >= row { return slot.firstCode }
        return Int(slot.lastEnd) >= row ? slot.lastCode : nil
    }
}
