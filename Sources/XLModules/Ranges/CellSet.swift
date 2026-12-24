import XLCore

/// Work done so far, in rectangles looked at. The bound does not depend on the machine: a sheet gives the same
/// answer everywhere.
struct WorkBudget {
    /// Also thrown when the task is cancelled: who catches it asks `Task.checkCancellation` first.
    struct Exceeded: Error {}

    /// How much work may pass between two looks at the cancellation of the task: some milliseconds.
    private static let cancellationStep = 1 << 16

    private(set) var left: Int
    private var nextLook: Int

    init(_ limit: Int) {
        left = limit
        nextLook = limit - Self.cancellationStep
    }

    /// Below zero it stays there: whoever comes later gets nothing.
    mutating func spend(_ amount: Int) throws(Exceeded) {
        guard left >= 0 else { throw Exceeded() }
        left -= amount
        if left < 0 { throw Exceeded() }
        if left < nextLook {
            nextLook = left - Self.cancellationStep
            if Task.isCancelled { throw Exceeded() }
        }
    }
}

/// Finds the rectangles that share a cell with a given one. A rectangle lies on the level of its height, in the one
/// or two buckets of rows it touches, so neighbours in rows are found without looking at all the others.
struct AreaIndex<Value> {
    private struct Level {
        var buckets: [Int: [Int]] = [:]
        /// All of the level in the order they came, for a query taller than the buckets are many.
        var all: [Int] = []
    }

    private var entries: [(area: CellArea, value: Value)] = []
    private var levels: [Level?] = Array(repeating: nil, count: 21)  // 2^20 rows

    mutating func insert(_ area: CellArea, _ value: Value) {
        let number = entries.count
        entries.append((area, value))
        var level = 0
        while level < levels.count - 1, 1 << level < area.lastRow - area.firstRow + 1 { level += 1 }
        var changed = levels[level] ?? Level()
        levels[level] = nil  // the arrays are not copied
        changed.all.append(number)
        for bucket in Set([area.firstRow >> level, area.lastRow >> level]) {
            changed.buckets[bucket, default: []].append(number)
        }
        levels[level] = changed
    }

    /// Whether `body` accepts one of the rectangles that share a cell with `area`. One may be shown twice.
    func contains(
        sharing area: CellArea, _ work: inout WorkBudget,
        where body: (CellArea, Value, inout WorkBudget) throws(WorkBudget.Exceeded) -> Bool
    ) throws(WorkBudget.Exceeded) -> Bool {
        func search(_ numbers: [Int], _ work: inout WorkBudget) throws(WorkBudget.Exceeded) -> Bool {
            try work.spend(numbers.count)
            for number in numbers where entries[number].area.intersects(area) {
                if try body(entries[number].area, entries[number].value, &work) { return true }
            }
            return false
        }
        for (shift, level) in levels.enumerated() {
            guard let level else { continue }
            let first = area.firstRow >> shift
            let last = area.lastRow >> shift
            if last - first >= level.buckets.count {
                if try search(level.all, &work) { return true }
                continue
            }
            try work.spend(last - first + 1)
            for bucket in first...last {
                if let numbers = level.buckets[bucket], try search(numbers, &work) { return true }
            }
        }
        return false
    }
}

/// The cells of a `sqref` that grows. The rectangles keep the order they are written in; a new one is joined with
/// those it shares a whole edge with, and the joined one takes the earliest place (as the reference does).
struct CellSet {
    private enum Side { case top, bottom, left, right }
    private struct Edge: Hashable {
        let side: Side
        /// The ends of the edge along itself, and where it lies.
        let from, to, at: Int
    }

    /// A search in the index against a look at one rectangle.
    static let searchCost = 16

    private var slots: [CellArea?] = []
    private var index = AreaIndex<Int>()  // also what is gone: checked against `slots`
    private var edges: [Edge: [Int]] = [:]
    private(set) var count = 0
    private(set) var firstRow = Int.max
    private(set) var firstColumn = Int.max

    /// The rectangles as they are, joined or overlapping or not.
    init(_ areas: [CellArea]) {
        for area in areas { put(area, at: nil) }
    }

    var areas: [CellArea] { slots.compactMap { $0 } }

    /// The cells of `areas` that the set does not hold.
    func missing(from areas: [CellArea], _ work: inout WorkBudget) throws(WorkBudget.Exceeded) -> [CellArea] {
        var result: [CellArea] = []
        for area in areas {
            try work.spend(Self.searchCost)
            var cuts: Set<Int> = []
            _ = try index.contains(sharing: area, &work) { found, slot, _ in
                if slots[slot] == found { cuts.insert(slot) }
                return false
            }
            var pieces = [area]
            for slot in cuts.sorted() {
                guard let cut = slots[slot], !pieces.isEmpty else { continue }
                try work.spend(pieces.count)
                pieces = pieces.flatMap { $0.subtracting(cut) }
            }
            result += pieces
        }
        return result
    }

    /// Adds a rectangle none of whose cells the set holds.
    mutating func add(_ area: CellArea, _ work: inout WorkBudget) throws(WorkBudget.Exceeded) {
        try work.spend(Self.searchCost)
        var area = area
        var place: Int?
        while let slot = try neighbour(of: area, &work), let other = slots[slot] {
            remove(slot, other)
            area = area.boundingBox(with: other)
            place = min(place ?? slot, slot)
        }
        put(area, at: place)
    }

    func hasNeighbour(of area: CellArea, _ work: inout WorkBudget) throws(WorkBudget.Exceeded) -> Bool {
        try neighbour(of: area, &work) != nil
    }

    /// The earliest rectangle that makes one rectangle with `area`.
    private func neighbour(of area: CellArea, _ work: inout WorkBudget) throws(WorkBudget.Exceeded) -> Int? {
        let sides = [
            Edge(side: .bottom, from: area.firstColumn, to: area.lastColumn, at: area.firstRow - 1),
            Edge(side: .top, from: area.firstColumn, to: area.lastColumn, at: area.lastRow + 1),
            Edge(side: .right, from: area.firstRow, to: area.lastRow, at: area.firstColumn - 1),
            Edge(side: .left, from: area.firstRow, to: area.lastRow, at: area.lastColumn + 1),
        ]
        var first: Int?
        for side in sides {
            guard let slots = edges[side] else { continue }
            try work.spend(slots.count)
            if let slot = slots.min() { first = min(first ?? slot, slot) }
        }
        return first
    }

    private static func edges(of area: CellArea) -> [Edge] {
        [
            Edge(side: .top, from: area.firstColumn, to: area.lastColumn, at: area.firstRow),
            Edge(side: .bottom, from: area.firstColumn, to: area.lastColumn, at: area.lastRow),
            Edge(side: .left, from: area.firstRow, to: area.lastRow, at: area.firstColumn),
            Edge(side: .right, from: area.firstRow, to: area.lastRow, at: area.lastColumn),
        ]
    }

    private mutating func put(_ area: CellArea, at place: Int?) {
        let slot = place ?? slots.count
        if place == nil { slots.append(area) } else { slots[slot] = area }
        index.insert(area, slot)
        for edge in Self.edges(of: area) { edges[edge, default: []].append(slot) }
        count += 1
        firstRow = min(firstRow, area.firstRow)
        firstColumn = min(firstColumn, area.firstColumn)
    }

    private mutating func remove(_ slot: Int, _ area: CellArea) {
        slots[slot] = nil
        for edge in Self.edges(of: area) { edges[edge]?.removeAll { $0 == slot } }
        count -= 1
    }

    /// The same cells always give the same list: bands of rows, columns joined within a band.
    static func canonical(_ areas: [CellArea], _ work: inout WorkBudget) throws(WorkBudget.Exceeded) -> [CellArea] {
        guard areas.count > 1 else { return areas }
        let sorted = areas.sorted()
        let marks = Set(areas.map(\.firstRow) + areas.map { $0.lastRow + 1 }).sorted()
        var next = 0
        var active: [CellArea] = []
        var result: [CellArea] = []
        var band: (rows: ClosedRange<Int>, spans: [ClosedRange<Int>])?
        func close() {
            guard let band else { return }
            result += band.spans.map {
                CellArea(
                    firstRow: band.rows.lowerBound, firstColumn: $0.lowerBound, lastRow: band.rows.upperBound,
                    lastColumn: $0.upperBound)
            }
        }
        for (row, end) in zip(marks, marks.dropFirst()) {
            active.removeAll { $0.lastRow < row }
            while next < sorted.count, sorted[next].firstRow == row {
                active.append(sorted[next])
                next += 1
            }
            try work.spend(active.count)
            var spans: [ClosedRange<Int>] = []
            for area in active.sorted(by: { $0.firstColumn < $1.firstColumn }) {
                if let last = spans.last, area.firstColumn <= last.upperBound + 1 {
                    spans[spans.count - 1] = last.lowerBound...max(last.upperBound, area.lastColumn)
                } else {
                    spans.append(area.firstColumn...area.lastColumn)
                }
            }
            if let open = band, open.spans == spans {  // also two empty ones: they give nothing
                band = (open.rows.lowerBound...(end - 1), spans)
            } else {
                close()
                band = (row...(end - 1), spans)
            }
        }
        close()
        return result
    }
}

extension CellArea {
    func intersects(_ other: CellArea) -> Bool {
        firstRow <= other.lastRow && other.firstRow <= lastRow && firstColumn <= other.lastColumn
            && other.firstColumn <= lastColumn
    }

    func boundingBox(with other: CellArea) -> CellArea {
        CellArea(
            firstRow: min(firstRow, other.firstRow), firstColumn: min(firstColumn, other.firstColumn),
            lastRow: max(lastRow, other.lastRow), lastColumn: max(lastColumn, other.lastColumn))
    }

    /// The cells outside `cut`: above, below, to the left, to the right.
    func subtracting(_ cut: CellArea) -> [CellArea] {
        guard intersects(cut) else { return [self] }
        let top = max(firstRow, cut.firstRow)
        let bottom = min(lastRow, cut.lastRow)
        var rest: [CellArea] = []
        func add(_ rows: (Int, Int), _ columns: (Int, Int)) {
            guard rows.0 <= rows.1, columns.0 <= columns.1 else { return }
            rest.append(CellArea(firstRow: rows.0, firstColumn: columns.0, lastRow: rows.1, lastColumn: columns.1))
        }
        add((firstRow, top - 1), (firstColumn, lastColumn))
        add((bottom + 1, lastRow), (firstColumn, lastColumn))
        add((top, bottom), (firstColumn, cut.firstColumn - 1))
        add((top, bottom), (cut.lastColumn + 1, lastColumn))
        return rest
    }

    /// As a `sqref` names it: `A1`, `A1:B3`; whole columns and rows with both corners, as Excel writes them.
    var reference: String {
        let first = Self.letters(firstColumn) + String(firstRow)
        if firstRow == lastRow, firstColumn == lastColumn { return first }
        return first + ":" + Self.letters(lastColumn) + String(lastRow)
    }

    private static func letters(_ column: Int) -> String {
        var column = column
        var bytes: [UInt8] = []
        while column > 0 {
            bytes.append(UInt8(ascii: "A") + UInt8((column - 1) % 26))
            column = (column - 1) / 26
        }
        return String(decoding: bytes.reversed(), as: UTF8.self)
    }
}
