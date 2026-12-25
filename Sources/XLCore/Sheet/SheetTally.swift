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
        guard !font.raisesNothing, font != .unknown, !holds(font) else { return }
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
        font.raisesNothing || font != .unknown && held.contains { $0.face == font.face && $0.size >= font.size }
            || font != .unknown && loose.contains(font)
    }
}

/// Whether the row that is read keeps a place of the base font, and if it has none, the largest smaller size of that
/// face (RANGE-001, 2.3a). `RowFonts` takes the base font for something every row has; a row whose style, or whose
/// columns and cells, all have another font does not have it, and such a row is lower.
struct BaseFontPlaces {
    /// 0: no font of the base face, or its place does not hold up the row; `full`: the base font or a larger size.
    typealias Rank = UInt64
    private static let full = Rank.max

    private var ranks: [Rank] = []
    /// By column, the number of its rank in `levels`; -1: rank 0.
    private var levelOfColumn: [Int] = []
    /// The ranks of the columns, the highest first, and how many columns have each.
    private var levels: [(rank: Rank, width: Int)] = []

    // the row, as it is and without the cells that go
    private var style: Rank?
    private var covered: [Int] = []
    private var coveredByRest: [Int] = []
    private var touched: [Int] = []
    private var cells = 0
    private var rest = 0
    private var top: Rank = 0
    private var topOfRest: Rank = 0

    init(_ fonts: [StyleFont]) { ranks = fonts.map(Self.rank) }

    private static func rank(_ font: StyleFont) -> Rank {
        if font.isLower { return Rank(font.size) + 1 }
        return font.face == 0 && font.manner == 0 ? full : 0
    }

    func rank(_ style: Int) -> Rank { ranks.indices.contains(style) ? ranks[style] : 0 }

    /// `styles` by column; index 0 is no column.
    mutating func setColumns(_ styles: [Int]) {
        let ofColumns = styles.map(rank)
        var widths: [Rank: Int] = [:]
        for rank in ofColumns.dropFirst() where rank > 0 { widths[rank, default: 0] += 1 }
        levels = widths.sorted { $0.key > $1.key }.map { (rank: $0.key, width: $0.value) }
        let numbers = Dictionary(uniqueKeysWithValues: levels.enumerated().map { ($1.rank, $0) })
        levelOfColumn = ofColumns.map { numbers[$0] ?? -1 }
        covered = [Int](repeating: 0, count: levels.count)
        coveredByRest = covered
    }

    mutating func startRow(style: Int?) {
        self.style = style.map(rank)
        for level in touched {
            covered[level] = 0
            coveredByRest[level] = 0
        }
        touched.removeAll(keepingCapacity: true)
        cells = 0
        rest = 0
        top = 0
        topOfRest = 0
    }

    /// - Parameter holds: false: Excel does not measure the row by its place.
    mutating func add(cell style: Int, in column: Int, holds: Bool, goes: Bool) {
        let rank = holds ? rank(style) : 0
        cells += 1
        top = max(top, rank)
        if !goes {
            rest += 1
            topOfRest = max(topOfRest, rank)
        }
        guard self.style == nil, levelOfColumn.indices.contains(column) else { return }
        let level = levelOfColumn[column]
        guard level >= 0 else { return }
        if covered[level] == 0 { touched.append(level) }
        covered[level] += 1
        if !goes { coveredByRest[level] += 1 }
    }

    /// One of the cells that go comes back.
    mutating func giveBack(cell style: Int, in column: Int, holds: Bool) {
        rest += 1
        topOfRest = max(topOfRest, holds ? rank(style) : 0)
        guard self.style == nil, levelOfColumn.indices.contains(column), levelOfColumn[column] >= 0 else { return }
        coveredByRest[levelOfColumn[column]] += 1
    }

    /// The row is as high by the base face without the cells that go.
    func staysAsHigh() -> Bool {
        max(top, behind(cells, covered)) == max(topOfRest, behind(rest, coveredByRest))
    }

    /// The highest rank of the places without a cell.
    private func behind(_ cells: Int, _ covered: [Int]) -> Rank {
        if let style { return cells < XMLCellAddress.maxColumn ? style : 0 }
        return levels.indices.first { covered[$0] < levels[$0].width }.map { levels[$0].rank } ?? 0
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
///
/// Areas are written out by columns up to `columnLimit`; what comes later is kept by groups of columns, so that many
/// wide areas one upon another cost about as much as their text. The reason given is then the one of the area that
/// reaches the farthest down, unless one written out still lasts.
struct AreaCover {
    /// Four thousand areas as wide as the sheet.
    static let columnLimit = 1 << 26

    /// `row` is the last covered one; `code` tells the reason. Two are kept, so that the reason of the area met
    /// first is given while it lasts.
    private struct Slot {
        var firstEnd: Int32 = 0
        var lastEnd: Int32 = 0
        var firstCode: UInt8 = 0
        var lastCode: UInt8 = 0
    }

    private var slots: [Slot]
    private var columnsLeft: Int
    private var later: GroupedCover?

    init(count: Int, columnLimit: Int = columnLimit) {
        slots = [Slot](repeating: Slot(), count: count)
        columnsLeft = columnLimit
    }

    /// The area starts at `row` or above it, and lasts to `end`.
    mutating func cover(_ range: ClosedRange<Int>, from row: Int, to end: Int, code: UInt8) {
        let row = Int32(clamping: row)
        let end = Int32(clamping: end)
        guard end >= row else { return }
        guard columnsLeft >= range.count else {
            if later == nil { later = GroupedCover(count: slots.count) }
            later?.cover(range, to: end, code: code)
            return
        }
        columnsLeft -= range.count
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
        if Int(slot.lastEnd) >= row { return slot.lastCode }
        return later?.code(at: index, row: row)
    }
}

/// The farthest area over every column. A group an area covers whole is written once, so an area costs at most the
/// number of groups and two groups of columns.
private struct GroupedCover {
    private static let size = 128  // the root of the columns of a sheet

    private struct End {
        var row: Int32 = 0
        var code: UInt8 = 0

        mutating func reach(_ row: Int32, _ code: UInt8) {
            if self.row < row { (self.row, self.code) = (row, code) }
        }
    }

    private var columns: [End]
    private var groups: [End]

    init(count: Int) {
        columns = [End](repeating: End(), count: count)
        groups = [End](repeating: End(), count: count / Self.size + 1)
    }

    mutating func cover(_ range: ClosedRange<Int>, to end: Int32, code: UInt8) {
        var index = range.lowerBound
        while index <= range.upperBound {
            if index.isMultiple(of: Self.size), range.upperBound - index >= Self.size - 1 {
                groups[index / Self.size].reach(end, code)
                index += Self.size
            } else {
                columns[index].reach(end, code)
                index += 1
            }
        }
    }

    func code(at index: Int, row: Int) -> UInt8? {
        let own = columns[index]
        let group = groups[index / Self.size]
        let end = own.row >= group.row ? own : group
        return Int(end.row) >= row ? end.code : nil
    }
}

/// Columns not taken yet: every one is given out once, however often the areas repeat it.
struct FreeColumns {
    /// Where to look for the next free one; itself if it is free. One more than there are columns: the end.
    private var next: [Int]

    init(count: Int) { next = Array(0...count) }

    mutating func take(_ range: ClosedRange<Int>, _ body: (Int) -> Void) {
        var column = free(from: range.lowerBound)
        while column <= range.upperBound {
            body(column)
            next[column] = column + 1
            column = free(from: column + 1)
        }
    }

    private mutating func free(from start: Int) -> Int {
        var end = start
        while next[end] != end { end = next[end] }
        var column = start
        while next[column] != end, column != end { (column, next[column]) = (next[column], end) }
        return end
    }
}
