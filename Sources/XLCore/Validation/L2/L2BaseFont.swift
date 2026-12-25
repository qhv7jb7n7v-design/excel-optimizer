/// How much of the base font a row has (RANGE-001 §2.3a). `L2RowHeights` names only the fonts that may raise a row above
/// it. A row whose style, or whose columns and cells, all have smaller fonts is lower, and one place of the base font
/// more or less changes it; the same goes for a row with nothing but other fonts, whose height the file does not tell.
struct L2BaseFont {
    /// The largest size of the base face in a row; -1: none of its places has that face.
    typealias Size = Int64

    private struct Count {
        var width = 0
        var inRow = 0
        var inRest = 0
    }

    private let styles: L2Styles
    /// The columns, by the size of their font.
    private var counts: [Size: Count] = [:]
    /// The sizes, from the largest.
    private var sizes: [Size] = []
    private var bounds: [(last: Int, size: Size)] = []
    /// Of a row without an element.
    private var bare: Size = -1

    private var rowSize: Size?
    private var segment = 0
    private var touched: Set<Size> = []
    private var cells = (all: 0, left: 0)
    private var found: (all: Size, left: Size) = (-1, -1)

    init(_ styles: L2Styles) { self.styles = styles }

    func size(_ style: Int) -> Size { styles.baseSize(style).map(Size.init) ?? -1 }

    /// The columns come in their order, without a gap.
    mutating func add(columns: ClosedRange<Int>, style: Int) {
        let size = size(style)
        if let last = bounds.last, last.size == size {
            bounds[bounds.count - 1].last = columns.upperBound
        } else {
            bounds.append((columns.upperBound, size))
        }
        counts[size, default: Count()].width += columns.count
    }

    /// - Returns: empty if some column has the base font.
    mutating func finishColumns() -> [UInt8] {
        sizes = counts.keys.sorted(by: >)
        bare = sizes.first ?? -1
        return bare == full ? [] : bytes(bare)
    }

    private var full: Size { styles.baseSize.map(Size.init) ?? -1 }

    mutating func startRow(style: Int?) {
        rowSize = style.map(size)
        for size in touched {
            counts[size]?.inRow = 0
            counts[size]?.inRest = 0
        }
        touched.removeAll(keepingCapacity: true)
        segment = 0
        cells = (0, 0)
        found = (-1, -1)
    }

    /// - Parameters:
    ///   - isMeasured: false: its place does not hold up the row.
    ///   - isLeft: the edit leaves the cell.
    mutating func add(cell style: Int, in column: Int, isMeasured: Bool, isLeft: Bool) {
        let size = isMeasured ? size(style) : -1
        cells.all += 1
        found.all = max(found.all, size)
        if isLeft {
            cells.left += 1
            found.left = max(found.left, size)
        }
        guard rowSize == nil, bounds.count > 1 else { return }
        while segment < bounds.count - 1, bounds[segment].last < column { segment += 1 }
        let behind = bounds[segment].size
        touched.insert(behind)
        counts[behind]?.inRow += 1
        if isLeft { counts[behind]?.inRest += 1 }
    }

    /// A cell that was not left is after all.
    mutating func leave(cell style: Int, in column: Int, isMeasured: Bool) {
        cells.left += 1
        if isMeasured { found.left = max(found.left, size(style)) }
        guard rowSize == nil, let behind = bounds.first(where: { column <= $0.last }) else { return }
        counts[behind.size]?.inRest += 1
    }

    /// The places without a cell.
    private func behind(_ cells: Int, _ count: KeyPath<Count, Int>) -> Size {
        if let rowSize { return cells < L2Reference.lastColumn ? rowSize : -1 }
        if bounds.count == 1 { return cells < L2Reference.lastColumn ? bare : -1 }
        return sizes.first { size in counts[size].map { $0[keyPath: count] < $0.width } ?? false } ?? -1
    }

    private var size: Size { max(found.all, behind(cells.all, \.inRow)) }

    /// The edit leaves the row the size it has.
    var isLeftAsItIs: Bool { size == max(found.left, behind(cells.left, \.inRest)) }

    /// - Returns: empty if it is that of a row without an element.
    func endRow() -> [UInt8] {
        let size = size
        return size == bare ? [] : bytes(size)
    }

    private func bytes(_ size: Size) -> [UInt8] {
        [3] + withUnsafeBytes(of: size.littleEndian) { Array($0) }
    }
}
