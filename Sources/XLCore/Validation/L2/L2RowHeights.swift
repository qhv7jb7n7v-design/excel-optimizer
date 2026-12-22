/// The fonts Excel measures a row by (RANGE-001 §2.3a), as the difference from a row without an element. Of every face
/// the largest size counts among the places that hold up a row. The other places, with turned or wrapped text or merged
/// over rows, are named by font and alignment where nothing holds the row up to them: two empty places alike make the
/// row as high as one. A row costs what its own cells cost, however
/// many fonts the columns have, and gives a few bytes a font, however long the names are.
struct L2RowHeights {
    /// A line of `L2Styles` at places that do not hold up the row.
    private struct Item: Hashable {
        enum Place: Int { case empty, content, merged }
        let line: L2Styles.Line
        let place: Place
    }

    private struct ColumnFont {
        let line: L2Styles.Line
        let holds: Bool
        var width: Int
        var covered = 0
    }

    private let styles: L2Styles

    // the columns; a face is a number of `L2Styles`, below 0 a font that cannot be told
    private var columns: [ColumnFont] = []
    private var slots: [L2Styles.Line: Int] = [:]
    /// Slots of the fonts that hold, by face, the largest size first.
    private var slotsOfFace: [Int: [Int]] = [:]
    private var bare: [Int: UInt32] = [:]
    /// Slots of the others.
    private var looseSlots: [Int] = []

    // the row being read
    private var isFixed = false
    private var rowLine: L2Styles.Line?
    /// Lines of its cells that hold.
    private var found: [L2Styles.Line] = []
    /// Its cells that do not.
    private var loose: Set<Item> = []
    private var touched: [Int] = []
    private var full: [Int] = []
    private var cells = 0

    /// Sheets have many rows of few kinds.
    private var known: [[Int]: [UInt8]] = [:]
    private static let knownRows = 4_096
    private static let knownItems = 32
    /// A row with a style hides the fonts of all columns: up to so many are named one by one.
    private static let namedFonts = 64

    /// Fonts looked at so far: what the rows cost.
    private(set) var steps = 0

    init(_ styles: L2Styles) {
        self.styles = styles
    }

    // MARK: columns

    /// - Returns: the number to give with the cells of these columns; nil if their font raises nothing.
    mutating func add(columns width: Int, line: L2Styles.Line) -> Int? {
        guard line != 0 else { return nil }
        if let slot = slots[line] {
            columns[slot].width += width
            return slot
        }
        slots[line] = columns.count
        columns.append(ColumnFont(line: line, holds: styles.holds(line), width: width))
        return columns.count - 1
    }

    /// - Returns: what a row without an element is measured by; empty: the Normal style.
    mutating func finishColumns() -> [UInt8] {
        for slot in columns.indices {
            if columns[slot].holds {
                slotsOfFace[styles.face(of: columns[slot].line), default: []].append(slot)
            } else {
                looseSlots.append(slot)
            }
        }
        for (face, slots) in slotsOfFace {
            let sorted = slots.sorted { styles.size(of: columns[$0].line) > styles.size(of: columns[$1].line) }
            slotsOfFace[face] = sorted
            bare[face] = sorted.first.map { styles.size(of: columns[$0].line) }
        }
        return bytes(ofFaces: bare.map { ($0.key, $0.value) })
            + bytes(ofPlaces: looseSlots.map { (Item(line: columns[$0].line, place: .empty), true) })
    }

    // MARK: rows

    mutating func startRow(isFixed: Bool, line: L2Styles.Line?) {
        self.isFixed = isFixed
        rowLine = line
        found.removeAll(keepingCapacity: true)
        if !loose.isEmpty { loose.removeAll(keepingCapacity: true) }
        for slot in touched { columns[slot].covered = 0 }
        touched.removeAll(keepingCapacity: true)
        full.removeAll(keepingCapacity: true)
        cells = 0
    }

    /// - Parameters:
    ///   - isAside: its place does not hold up the row, whatever the style.
    ///   - slot: of its column.
    mutating func add(cell line: L2Styles.Line, isAside: Bool, isEmpty: Bool, slot: Int?) {
        guard !isFixed else { return }
        cells += 1
        if line != 0 { add(line, at: isAside ? .merged : isEmpty ? .empty : .content) }
        guard rowLine == nil, let slot else { return }
        if columns[slot].covered == 0 { touched.append(slot) }
        columns[slot].covered += 1
        if columns[slot].covered == columns[slot].width { full.append(slot) }
    }

    private mutating func add(_ line: L2Styles.Line, at place: Item.Place) {
        if place == .merged || !styles.holds(line) {
            loose.insert(Item(line: line, place: place))
        } else if !found.prefix(Self.knownItems).contains(line) {
            // a few are looked up, the rest are sorted out at the end
            found.append(line)
        }
    }

    /// - Returns: empty if the row is measured like one without an element.
    mutating func endRow() -> [UInt8] {
        guard !isFixed else { return [] }
        if let rowLine, rowLine != 0, cells < L2Reference.lastColumn {
            add(rowLine, at: .empty)
        }
        let places = loosePlaces()
        return places.isEmpty ? held() : held() + [2] + places
    }

    /// The fonts that hold up the row.
    private mutating func held() -> [UInt8] {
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

    private func tallestCells() -> [Int: UInt32] {
        Dictionary(found.map { (styles.face(of: $0), styles.size(of: $0)) }, uniquingKeysWith: max)
    }

    /// The largest size of a face among the columns no cell covers.
    private mutating func columnSize(_ face: Int) -> UInt32? {
        guard rowLine == nil, let slots = slotsOfFace[face] else { return nil }
        // the slots before the first one not covered are in `full`
        for slot in slots {
            steps += 1
            if columns[slot].covered < columns[slot].width { return styles.size(of: columns[slot].line) }
        }
        return nil
    }

    private mutating func difference() -> [UInt8] {
        let tallest = tallestCells()
        steps += found.count + full.count
        var changed: [(Int, UInt32?)] = []
        if rowLine != nil {
            guard bare.count <= Self.namedFonts else {
                return [1] + bytes(ofFaces: tallest.map { ($0.key, $0.value) })
            }
            steps += bare.count
            changed = tallest.filter { bare[$0.key] != $0.value }.map { ($0.key, $0.value) }
            changed += bare.keys.filter { tallest[$0] == nil }.map { ($0, nil) }
        } else {
            let faces = full.filter { columns[$0].holds }.map { styles.face(of: columns[$0].line) }
            for face in Set(tallest.keys).union(faces) {
                let columnSize = columnSize(face)
                let now = tallest[face].map { max($0, columnSize ?? 0) } ?? columnSize
                if now != bare[face] { changed.append((face, now)) }
            }
        }
        return changed.isEmpty ? [] : [0] + bytes(ofFaces: changed)
    }

    /// The fonts that do not hold and that a row without an element does not have, or that it has and this one has not,
    /// where the row is not held up to them.
    private mutating func loosePlaces() -> [UInt8] {
        if loose.isEmpty, looseSlots.isEmpty { return [] }
        var isWhole = false
        var changed: [(item: Item, isThere: Bool)] = []
        for item in loose {
            // a column of this font somewhere: such a place is there without the cell too
            let isUsual = item.place == .empty && slots[item.line] != nil
            if !isUsual || rowLine != nil && looseSlots.count > Self.namedFonts { changed.append((item, true)) }
        }
        if rowLine == nil {
            for slot in full where !columns[slot].holds {
                let item = Item(line: columns[slot].line, place: .empty)
                if !loose.contains(item) { changed.append((item, false)) }
            }
            steps += full.count
        } else if looseSlots.count <= Self.namedFonts {
            for slot in looseSlots {
                let item = Item(line: columns[slot].line, place: .empty)
                if !loose.contains(item) { changed.append((item, false)) }
            }
            steps += looseSlots.count
        } else {
            isWhole = true
        }
        if changed.isEmpty { return [] }
        steps += changed.count
        let tallest = tallestCells()
        changed.removeAll { item, _ in
            let face = styles.face(of: item.line)
            guard item.line > 0, let held = [tallest[face], columnSize(face)].compactMap({ $0 }).max() else {
                return false
            }
            return held >= styles.size(of: item.line)
        }
        if changed.isEmpty { return [] }
        return [isWhole ? 1 : 0] + bytes(ofPlaces: changed)
    }

    // MARK: bytes

    /// The numbers of two books differ, so a face is written by its digest. nil: the face is not there.
    private func bytes(ofFaces faces: [(face: Int, size: UInt32?)]) -> [UInt8] {
        joined(
            faces.map { face, size in
                [size == nil ? 1 : 0] + styles.digest(ofFace: face) + Self.bytes(Int64(size ?? 0))
            })
    }

    private func bytes(ofPlaces places: [(item: Item, isThere: Bool)]) -> [UInt8] {
        joined(
            places.map { item, isThere in
                let manner = styles.manner(item.line)
                return [UInt8(2 + item.place.rawValue * 2 + (isThere ? 1 : 0))]
                    + styles.digest(ofFace: styles.face(of: item.line)) + Self.bytes(Int64(styles.size(of: item.line)))
                    + Self.bytes(Int64(manner.count)) + manner
            })
    }

    private func joined(_ items: [[UInt8]]) -> [UInt8] {
        Array(items.sorted { $0.lexicographicallyPrecedes($1) }.joined())
    }

    private static func bytes(_ value: Int64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
