/// The fonts Excel measures a row by (RANGE-001 §2.3a), as the difference from a row without an element: of every face
/// the largest size counts. A row costs what its own cells cost, however many fonts the columns have, and gives a few
/// bytes a face, however long the names are.
struct L2RowHeights {
    /// A line of `L2Styles` and whether its place is one that Excel may leave out when it measures the row.
    private struct Item: Hashable {
        let line: L2Styles.Line
        let isAside: Bool

        init(_ line: L2Styles.Line, isAside: Bool) {
            self.line = line
            self.isAside = isAside
        }

        /// For sorting and as a key.
        var code: Int { line * 2 + (isAside ? 1 : 0) }
        init(code: Int) { self.init(code >> 1, isAside: code & 1 == 1) }
    }

    private struct Face: Hashable {
        /// Of `L2Styles`; below 0: a font that cannot be told.
        let number: Int
        let isAside: Bool
    }

    private struct ColumnFont {
        let item: Item
        var width: Int
        var covered = 0
    }

    private let styles: L2Styles

    // the columns
    private var columns: [ColumnFont] = []
    private var slots: [Item: Int] = [:]
    /// Slots by face, the largest size first.
    private var slotsOfFace: [Face: [Int]] = [:]
    private var bare: [Face: UInt32] = [:]
    private var asideColumns = 0

    // the row being read
    private var isFixed = false
    private var rowLine: L2Styles.Line?
    /// Codes of the fonts of its cells.
    private var found: [Int] = []
    private var touched: [Int] = []
    private var full: [Int] = []
    private var cells = 0
    private var asideCells = 0

    /// Sheets have many rows of few kinds.
    private var known: [[Int]: [UInt8]] = [:]
    private static let knownRows = 4_096
    private static let knownItems = 32
    /// A row with a style hides the fonts of all columns: up to so many are named one by one.
    private static let namedFaces = 64

    /// Faces looked at so far: what the rows cost.
    private(set) var steps = 0

    init(_ styles: L2Styles) {
        self.styles = styles
    }

    // MARK: columns

    /// - Returns: the number to give with the cells of these columns; nil if their font raises nothing.
    mutating func add(columns width: Int, line: L2Styles.Line, isAside: Bool) -> Int? {
        if isAside { asideColumns += width }
        guard line != 0 else { return nil }
        let item = Item(line, isAside: isAside)
        if let slot = slots[item] {
            columns[slot].width += width
            return slot
        }
        slots[item] = columns.count
        columns.append(ColumnFont(item: item, width: width))
        return columns.count - 1
    }

    /// - Returns: what a row without an element is measured by; empty: the Normal style.
    mutating func finishColumns() -> [UInt8] {
        for slot in columns.indices { slotsOfFace[face(of: columns[slot].item), default: []].append(slot) }
        for (face, slots) in slotsOfFace {
            let sorted = slots.sorted { size(of: columns[$0].item) > size(of: columns[$1].item) }
            slotsOfFace[face] = sorted
            bare[face] = sorted.first.map { size(of: columns[$0].item) }
        }
        return Self.bytes(bare.map { ($0.key, $0.value) }, styles)
    }

    // MARK: rows

    mutating func startRow(isFixed: Bool, line: L2Styles.Line?) {
        self.isFixed = isFixed
        rowLine = line
        found.removeAll(keepingCapacity: true)
        for slot in touched { columns[slot].covered = 0 }
        touched.removeAll(keepingCapacity: true)
        full.removeAll(keepingCapacity: true)
        cells = 0
        asideCells = 0
    }

    /// - Parameters:
    ///   - slot: of its column.
    ///   - isAside: its place, or the column alone.
    mutating func add(cell line: L2Styles.Line, isAside: Bool, slot: Int?, columnIsAside: Bool) {
        guard !isFixed else { return }
        cells += 1
        if columnIsAside { asideCells += 1 }
        if line != 0 {
            let code = Item(line, isAside: isAside).code
            // a few are looked up, the rest are sorted out at the end
            if !found.prefix(Self.knownItems).contains(code) { found.append(code) }
        }
        guard rowLine == nil, let slot else { return }
        if columns[slot].covered == 0 { touched.append(slot) }
        columns[slot].covered += 1
        if columns[slot].covered == columns[slot].width { full.append(slot) }
    }

    /// - Returns: empty if the row is measured like one without an element.
    mutating func endRow() -> [UInt8] {
        guard !isFixed else { return [] }
        if let rowLine, rowLine != 0 {
            if cells - asideCells < L2Reference.lastColumn - asideColumns {
                found.append(Item(rowLine, isAside: false).code)
            }
            if asideCells < asideColumns { found.append(Item(rowLine, isAside: true).code) }
        }
        if found.isEmpty, full.isEmpty, rowLine == nil || bare.isEmpty { return [] }
        guard found.count + full.count <= Self.knownItems else { return difference() }
        found.sort()
        full.sort()
        let key = found + [Int.min + (rowLine == nil ? 0 : 1)] + full
        if let bytes = known[key] { return bytes }
        let bytes = difference()
        if known.count >= Self.knownRows { known.removeAll() }
        known[key] = bytes
        return bytes
    }

    private mutating func difference() -> [UInt8] {
        var tallest: [Face: UInt32] = [:]
        for code in found {
            let item = Item(code: code)
            let face = face(of: item)
            tallest[face] = max(tallest[face] ?? 0, size(of: item))
        }
        steps += found.count + full.count
        var changed: [(Face, UInt32?)] = []
        if rowLine != nil {
            guard bare.count <= Self.namedFaces else {
                return [1] + Self.bytes(tallest.map { ($0.key, $0.value) }, styles)
            }
            steps += bare.count
            changed = tallest.filter { bare[$0.key] != $0.value }.map { ($0.key, $0.value) }
            changed += bare.keys.filter { tallest[$0] == nil }.map { ($0, nil) }
        } else {
            let affected = Set(tallest.keys).union(full.map { face(of: columns[$0].item) })
            for face in affected {
                // the columns before the first one not covered are in `full`
                let column = slotsOfFace[face]?.first { slot in
                    steps += 1
                    return columns[slot].covered < columns[slot].width
                }
                let columnSize = column.map { self.size(of: columns[$0].item) }
                let now = tallest[face].map { max($0, columnSize ?? 0) } ?? columnSize
                if now != bare[face] { changed.append((face, now)) }
            }
        }
        return changed.isEmpty ? [] : [0] + Self.bytes(changed, styles)
    }

    // MARK: fonts

    private func face(of item: Item) -> Face {
        Face(number: styles.face(of: item.line), isAside: item.isAside)
    }

    private func size(of item: Item) -> UInt32 { styles.size(of: item.line) }

    /// The numbers of two books differ, so a face is written by its digest. nil: the face is not there.
    private static func bytes(_ faces: [(Face, UInt32?)], _ styles: L2Styles) -> [UInt8] {
        let items = faces.map { face, size -> [UInt8] in
            var bytes = styles.digest(ofFace: face.number)
            bytes.append((face.isAside ? 2 : 0) + (size == nil ? 1 : 0))
            withUnsafeBytes(of: (size ?? 0).littleEndian) { bytes.append(contentsOf: $0) }
            return bytes
        }
        return Array(items.sorted { $0.lexicographicallyPrecedes($1) }.joined())
    }
}
