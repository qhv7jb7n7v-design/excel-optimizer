import XLPackage

/// Which child of the source is which of the copy. Any answer is a true account of the difference, a poor one only a
/// longer one: what is left over on a side is told as removed or new, and nothing is passed over.
struct ChildMatch {
    /// In the order of the copy.
    private(set) var pairs: [(old: Int, new: Int)] = []
    private(set) var removed: [Int] = []
    private(set) var inserted: [Int] = []

    /// More cells than this in a table of costs are refused.
    private static let mostCells = 1 << 20

    /// `isEqual`: the two say the same in the same bytes. Equal ones are paired first, in the longest common order; the
    /// rest by name and likeness; what still has no pair, wherever it stands: it was moved.
    init(
        _ old: [ObservedElement], _ new: [ObservedElement], isEqual: (Int, Int) -> Bool
    ) throws(PairWalkError.Reason) {
        var (first, n, m) = (0, old.count, new.count)
        while first < min(n, m), isEqual(first, first) { first += 1 }
        while n > first, m > first, isEqual(n - 1, m - 1) { (n, m) = (n - 1, m - 1) }
        var equal = (0..<first).map { ($0, $0) }
        equal += try Self.common(first..<n, first..<m, isEqual)
        equal += (0..<(old.count - n)).map { (n + $0, m + $0) }

        var (i, j) = (0, 0)
        for (a, b) in equal + [(old.count, new.count)] {
            if i < a, j < b { pairs += try Self.alike(old, new, i..<a, j..<b) }
            if a < old.count { pairs.append((a, b)) }
            (i, j) = (a + 1, b + 1)
        }
        collectRest(old.count, new.count)
        guard !removed.isEmpty else { return }
        if inserted.isEmpty {
            // of equal ones side by side the first stay, whichever the search has found
            let kept = Self.leftmost(pairs.map(\.old)) { isEqualTwin(old, $0, $1) }
            for index in pairs.indices { pairs[index].old = kept[index] }
        } else {
            addMoved(old, new, isEqual)
        }
        collectRest(old.count, new.count)
    }

    var isInOrder: Bool { zip(pairs, pairs.dropFirst()).allSatisfy { $0.old < $1.old } }

    /// The same sequence as early as it can stand. `kept` ascends; two are one if `isSame`.
    static func leftmost(_ kept: [Int], isSame: (Int, Int) -> Bool) -> [Int] {
        var next = 0
        return kept.map { index in
            var place = next
            while place < index, !isSame(place, index) { place += 1 }
            next = place + 1
            return place
        }
    }

    /// Where a new child stands, as children of the source: between the one before it and the one after.
    func gap(before new: Int, of count: Int) -> ClosedRange<Int> {
        let after = pairs.last { $0.new < new }.map { $0.old + 1 } ?? 0
        let before = pairs.first { $0.new > new }?.old ?? count
        return min(after, before)...before
    }

    private mutating func collectRest(_ n: Int, _ m: Int) {
        let old = Set(pairs.map(\.old))
        let new = Set(pairs.map(\.new))
        removed = (0..<n).filter { !old.contains($0) }
        inserted = (0..<m).filter { !new.contains($0) }
    }

    private mutating func addMoved(_ old: [ObservedElement], _ new: [ObservedElement], _ isEqual: (Int, Int) -> Bool) {
        var rest = inserted
        var gone: [Int] = []
        for i in removed {
            if let place = rest.firstIndex(where: { isEqual(i, $0) }) {
                pairs.append((i, rest.remove(at: place)))
            } else {
                gone.append(i)
            }
        }
        // moved and changed: the only one of its name on both sides
        for i in gone where gone.count(where: { Self.isOneName(old[$0], old[i]) }) == 1 {
            let places = rest.indices.filter { Self.isOneName(new[rest[$0]], old[i]) }
            if places.count == 1, let place = places.first { pairs.append((i, rest.remove(at: place))) }
        }
        pairs.sort { $0.new < $1.new }
    }

    static func isOneName(_ a: ObservedElement, _ b: ObservedElement) -> Bool {
        isSameText(a.name, b.name) && isSameText(a.uri, b.uri)
    }

    /// The longest common subsequence, each pair as early as it can be.
    private static func common(
        _ old: Range<Int>, _ new: Range<Int>, _ isEqual: (Int, Int) -> Bool
    ) throws(PairWalkError.Reason) -> [(Int, Int)] {
        guard !old.isEmpty, !new.isEmpty else { return [] }
        let width = new.count + 1
        guard old.count * width <= mostCells else { throw .tooManyChanges }
        // lengths of the rests
        var length = [Int32](repeating: 0, count: (old.count + 1) * width)
        var equal = [Bool](repeating: false, count: old.count * width)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                let here = i * width + j
                equal[here] = isEqual(old.lowerBound + i, new.lowerBound + j)
                length[here] = equal[here] ? length[here + width + 1] + 1 : max(length[here + width], length[here + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var (i, j) = (0, 0)
        while i < old.count, j < new.count {
            let here = i * width + j
            if equal[here] {
                pairs.append((old.lowerBound + i, new.lowerBound + j))
                (i, j) = (i + 1, j + 1)
            } else if length[here + 1] >= length[here + width] {
                j += 1
            } else {
                i += 1
            }
        }
        return pairs
    }

    /// Pairs of one local name at the least cost: a pair of quite different ones is still cheaper than one gone and one
    /// new.
    private static func alike(
        _ old: [ObservedElement], _ new: [ObservedElement], _ oldRange: Range<Int>, _ newRange: Range<Int>
    ) throws(PairWalkError.Reason) -> [(old: Int, new: Int)] {
        if oldRange.count == newRange.count,
            zip(oldRange, newRange).allSatisfy({ isSameText(old[$0].name, new[$1].name) }),
            oldRange.count == 1 || Set(oldRange.map { old[$0].name }).count == oldRange.count
        {
            return zip(oldRange, newRange).map { ($0, $1) }
        }
        let width = newRange.count + 1
        guard oldRange.count * width <= mostCells >> 4 else { throw .tooManyChanges }
        var costs = [Int](repeating: 0, count: (oldRange.count + 1) * width)
        var pairCosts = [Int?](repeating: nil, count: costs.count)
        for i in stride(from: oldRange.count, through: 0, by: -1) {
            for j in stride(from: newRange.count, through: 0, by: -1) {
                let here = i * width + j
                if i == oldRange.count {
                    costs[here] = (newRange.count - j) * 10
                    continue
                }
                if j == newRange.count {
                    costs[here] = (oldRange.count - i) * 10
                    continue
                }
                var best = min(costs[here + 1], costs[here + width]) + 10
                if let cost = cost(old[oldRange.lowerBound + i], new[newRange.lowerBound + j]) {
                    pairCosts[here] = cost
                    best = min(best, costs[here + width + 1] + cost)
                }
                costs[here] = best
            }
        }
        var pairs: [(old: Int, new: Int)] = []
        var (i, j) = (0, 0)
        while i < oldRange.count, j < newRange.count {
            let here = i * width + j
            if let cost = pairCosts[here], costs[here] == costs[here + width + 1] + cost {
                pairs.append((oldRange.lowerBound + i, newRange.lowerBound + j))
                (i, j) = (i + 1, j + 1)
            } else if costs[here] == costs[here + 1] + 10 {
                j += 1
            } else {
                i += 1
            }
        }
        return pairs
    }

    /// 1...19 for two versions of what may be one element; nil: another name.
    private static func cost(_ old: ObservedElement, _ new: ObservedElement) -> Int? {
        guard isSameText(old.name, new.name) else { return nil }
        let (a, b) = (old.attributes, new.attributes)
        var count = isSameText(old.uri, new.uri) ? 1 : 4
        for one in a where !b.contains(where: { $0.name == one.name && isSameText($0.value, one.value) }) { count += 2 }
        for one in b where !a.contains(where: { $0.name == one.name }) { count += 2 }
        let (x, y) = (old.children, new.children)
        if x.isEmpty, y.isEmpty {
            if !isSameText(old.text, new.text) { count += 2 }
        } else if x.count != y.count {
            count += 2 + min(abs(x.count - y.count), 4)
        } else if zip(x, y).contains(where: { !$0.bytes.elementsEqual($1.bytes) }) {
            count += 2
        }
        return min(count, 19)
    }
}

private func isEqualTwin(_ all: [ObservedElement], _ i: Int, _ j: Int) -> Bool {
    // of one tree, and so with the same prefixes around
    all[i].bytes.elementsEqual(all[j].bytes)
}

/// Two versions of one element, down to the attribute, the text and the cell.
struct ElementComparison {
    private(set) var found: [ObservedChange] = []

    mutating func add(_ path: [NodeStep], _ what: ObservedChange.What) {
        found.append(ObservedChange(path: path, what: what))
    }

    /// Both have the same local name. `path`: of the element.
    mutating func compare(
        _ old: ObservedElement, _ new: ObservedElement, _ path: [NodeStep]
    ) throws(PairWalkError.Reason) {
        let isSameContext = old.tree.bindings(of: old.node) == new.tree.bindings(of: new.node)
        if isSameContext, isSameBytes(old.bytes, new.bytes) { return }
        guard let oldURI = old.tree.uri(old.node), let newURI = new.tree.uri(new.node),
            let a = old.tree.attributes(old.node), let b = new.tree.attributes(new.node),
            let declared = old.tree.declarations(old.node), let redeclared = new.tree.declarations(new.node),
            let oldText = old.tree.text(old.node), let newText = new.tree.text(new.node)
        else { throw .unreadable(nil) }
        let before = found.count

        if !isSameText(newURI, oldURI) {
            add(path, .namespace(old: oldURI, new: newURI))
        } else if !old.tree.writtenName(old.node).elementsEqual(new.tree.writtenName(new.node)) {
            add(path, .markup)
        }
        if declared != redeclared { add(path, .declarations) }
        compareAttributes(a, b, path)
        if found.count == before, !Self.isSameTag(old, new) { add(path, .markup) }

        if isRow(old, path), isRow(new, path) {
            try compareRow(old, new, path)
        } else if old.tree.hasChildren(old.node) || new.tree.hasChildren(new.node) {
            try compareChildren(old, new, path, isSameContext)
        } else if !isSameText(oldText, newText) {
            add(path, .text(old: oldText, new: newText))
        } else if !old.tree.pieces(old.node)[0].elementsEqual(new.tree.pieces(new.node)[0]) {
            add(path, .markup)
        }
        // the bytes are not the same, so there is something to say
        if found.count == before { add(path, .markup) }
    }

    /// What the bytes `<a b="1"` say, whether `>` or `/>` follows.
    private static func isSameTag(_ old: ObservedElement, _ new: ObservedElement) -> Bool {
        func body(_ element: ObservedElement) -> ArraySlice<UInt8> {
            let tag = element.tree.startTag(element.node).dropLast()
            let name = element.tree.writtenName(element.node).endIndex
            return tag[name...].last == 0x2F ? tag[name...].dropLast() : tag[name...]
        }
        return body(old).elementsEqual(body(new))
    }

    mutating func compareAttributes(
        _ old: [ElementTree.Attribute], _ new: [ElementTree.Attribute], _ path: [NodeStep]
    ) {
        func other(_ one: ElementTree.Attribute, in all: [ElementTree.Attribute]) -> ElementTree.Attribute? {
            all.first { isSameText($0.local, one.local) && isSameText($0.uri, one.uri) }
        }
        var isRewritten = false
        for one in old {
            let name = ObservedName(uri: one.uri, local: one.local)
            guard let now = other(one, in: new) else {
                add(path, .attribute(name, old: one.value, new: nil))
                continue
            }
            if !isSameText(one.value, now.value) {
                add(path, .attribute(name, old: one.value, new: now.value))
            } else if !one.raw.elementsEqual(now.raw) {
                isRewritten = true
            }
            if !one.name.elementsEqual(now.name) { isRewritten = true }
        }
        for one in new where other(one, in: old) == nil {
            add(path, .attribute(ObservedName(uri: one.uri, local: one.local), old: nil, new: one.value))
        }
        let kept = old.filter { other($0, in: new) != nil }.map(\.local)
        if isRewritten || kept != new.filter({ other($0, in: old) != nil }).map(\.local) { add(path, .markup) }
    }

    // MARK: children

    private mutating func compareChildren(
        _ old: ObservedElement, _ new: ObservedElement, _ path: [NodeStep], _ isSameContext: Bool
    ) throws(PairWalkError.Reason) {
        let (a, b) = (old.children, new.children)
        let match = try ChildMatch(a, b) { isSameContext && isSameBytes(a[$0].bytes, b[$1].bytes) }
        for i in match.removed { add(path + [NodeStep(a[i].name, i)], .removed(a[i])) }
        for j in match.inserted {
            addNew(b[j], path, match.gap(before: j, of: a.count), isInOrder: Self.isInOrder(b, j))
        }
        if !match.isInOrder { add(path, .reordered(match.pairs.map(\.old))) }

        let isMoved = !match.removed.isEmpty || !match.inserted.isEmpty || !match.isInOrder
        compareBetween(old, new, path, isMoved: isMoved)
        for pair in match.pairs {
            try compare(a[pair.old], b[pair.new], path + [NodeStep(a[pair.old].name, pair.old)])
        }
    }

    /// The bytes between the children. Blanks may go or stay with a child that is gone, new or moved.
    private mutating func compareBetween(
        _ old: ObservedElement, _ new: ObservedElement, _ path: [NodeStep], isMoved: Bool
    ) {
        let (a, b) = (old.tree.pieces(old.node), new.tree.pieces(new.node))
        if a.count == b.count, zip(a, b).allSatisfy({ $0.elementsEqual($1) }) { return }
        let (x, y) = (a.filter(Self.isWritten), b.filter(Self.isWritten))
        if x.count == y.count, zip(x, y).allSatisfy({ $0.elementsEqual($1) }) {
            if !isMoved { add(path, .markup) }
        } else if isSameText(old.text, new.text) {
            add(path, .markup)
        } else {
            add(path, .text(old: old.text, new: new.text))
        }
    }

    static func isWritten(_ piece: ArraySlice<UInt8>) -> Bool { !piece.allSatisfy(XMLText.isBlank) }

    /// `path`: of the parent. `isInOrder`: a row that stands between a lower and a higher one.
    mutating func addNew(
        _ element: ObservedElement, _ path: [NodeStep], _ gap: ClosedRange<Int>, isInOrder: Bool
    ) {
        let whole = path + [NodeStep(element.name, gap.upperBound)]
        guard isRow(element, whole), let number = element.attribute("r").flatMap({ Int($0) }),
            let cells = Self.cells(element)
        else {
            add(path, .inserted(element, before: gap))
            return
        }
        let isPlain =
            isInOrder && element.attributes.count == 1 && !Self.hasOther(element)
            && zip(cells, cells.dropFirst()).allSatisfy { $0.address < $1.address }
        add(path, .row(number, isPlain: isPlain))
        for cell in cells {
            add(path, .cell(cell.address, CellChange(old: nil, new: Self.form(cell.element), isMore: false)))
        }
    }

    private static func isInOrder(_ rows: [ObservedElement], _ index: Int) -> Bool {
        func number(_ index: Int) -> Int? {
            rows.indices.contains(index) ? rows[index].attribute("r").flatMap { Int($0) } : nil
        }
        guard let here = number(index) else { return false }
        return number(index - 1) ?? 0 < here && here < number(index + 1) ?? .max
    }

    // MARK: rows

    private func isRow(_ element: ObservedElement, _ path: [NodeStep]) -> Bool {
        path.count == 2 && path[0].name == "sheetData" && element.isNamed(.spreadsheetML, "row")
    }

    private struct Cell {
        let address: CellAddress
        let index: Int
        let element: ObservedElement
        let isAddressed: Bool
    }

    /// Every child of the row, if they are cells and no address comes twice; else nil. A cell without one follows the
    /// cell before it.
    private static func cells(_ row: ObservedElement) -> [Cell]? {
        guard let number = row.attribute("r").flatMap({ Int($0) }) else { return nil }
        var cells: [Cell] = []
        var column = 0
        var seen: Set<CellAddress> = []
        for (index, element) in row.children.enumerated() {
            guard element.isNamed(.spreadsheetML, "c") else { return nil }
            var address = CellAddress(row: number, column: column + 1)
            let text = element.attribute("r")
            if let text {
                address = Array(text.utf8).withUnsafeBufferPointer { XMLCellAddress($0) }
                    .flatMap { CellAddress(row: $0.row, column: $0.column) }
            }
            guard let address, address.row == number, seen.insert(address).inserted else { return nil }
            column = address.column
            cells.append(Cell(address: address, index: index, element: element, isAddressed: text != nil))
        }
        return cells
    }

    private mutating func compareRow(
        _ old: ObservedElement, _ new: ObservedElement, _ path: [NodeStep]
    ) throws(PairWalkError.Reason) {
        let isSameContext = old.tree.bindings(of: old.node) == new.tree.bindings(of: new.node)
        guard let a = Self.cells(old), let b = Self.cells(new),
            a.first?.address.row ?? 0 == b.first?.address.row ?? 0
                || a.isEmpty || b.isEmpty
        else {
            try compareChildren(old, new, path, isSameContext)
            return
        }
        let places = Dictionary(uniqueKeysWithValues: b.enumerated().map { ($1.address, $0) })
        var order: [(new: Int, old: Int)] = []
        var isChanged = false
        for cell in a {
            guard let place = places[cell.address] else {
                add(path, .cell(cell.address, CellChange(old: Self.form(cell.element), new: nil, isMore: false)))
                isChanged = true
                continue
            }
            order.append((place, cell.index))
            let other = b[place]
            // the same address, but the bytes that say it are gone or new
            let isMore = cell.isAddressed != other.isAddressed
            if isMore || !isSameContext || !isSameBytes(cell.element.bytes, other.element.bytes) {
                try compareCell(cell.element, other.element, cell.address, cell.index, path, isMore: isMore)
            }
        }
        let known = Set(a.map(\.address))
        for (place, cell) in b.enumerated() where !known.contains(cell.address) {
            let isInOrder =
                (place == 0 || b[place - 1].address < cell.address)
                && (place + 1 == b.count || cell.address < b[place + 1].address)
            add(path, .cell(cell.address, CellChange(old: nil, new: Self.form(cell.element), isMore: !isInOrder)))
            isChanged = true
        }
        order.sort { $0.new < $1.new }
        let isInOrder = zip(order, order.dropFirst()).allSatisfy { $0.old < $1.old }
        if !isInOrder { add(path, .reordered(order.map(\.old))) }
        compareBetween(old, new, path, isMoved: isChanged || !isInOrder)
    }

    private mutating func compareCell(
        _ old: ObservedElement, _ new: ObservedElement, _ address: CellAddress, _ index: Int, _ row: [NodeStep],
        isMore: Bool
    ) throws(PairWalkError.Reason) {
        var inside = ElementComparison()
        try inside.compare(old, new, [])
        guard isMore || !inside.found.isEmpty else { return }
        let isOther = inside.found.contains { !Self.isOfCell($0) } || Self.isAmbiguous(old) || Self.isAmbiguous(new)
        add(
            row,
            .cell(address, CellChange(old: Self.form(old), new: Self.form(new), isMore: isMore || isOther)))
    }

    /// A change that `ObservedCell` tells.
    private static func isOfCell(_ change: ObservedChange) -> Bool {
        func isPart(_ element: ObservedElement) -> Bool {
            element.isNamed(.spreadsheetML, "f") || element.isNamed(.spreadsheetML, "v")
                || element.isNamed(.spreadsheetML, "is")
        }
        switch change.what {
        case .attribute(let name, _, _):
            guard let step = change.path.first else { return name.uri.isEmpty && name.local == "t" }
            return change.path.count == 1 && step.name == "f" && name.uri.isEmpty || isInline(change)
        case .text: return change.path.count == 1 && ["f", "v"].contains(change.path[0].name) || isInline(change)
        case .removed(let element): return change.path.count == 1 && isPart(element) || isInline(change)
        case .inserted(let element, _):
            return change.path.isEmpty && isPart(element) && isPlain(element) || isInline(change)
        case .namespace, .reordered, .cell, .row, .declarations, .markup: return false
        }
    }

    private static func isInline(_ change: ObservedChange) -> Bool { change.path.first?.name == "is" }

    /// Told whole: an `is`, a bare `v`, an `f` without children.
    private static func isPlain(_ element: ObservedElement) -> Bool {
        switch element.name {
        case "v": element.count == 1 && element.attributes.isEmpty
        case "f": element.count == 1 && element.attributes.allSatisfy(\.name.uri.isEmpty)
        default: true
        }
    }

    /// `ObservedCell` has room for one of each.
    private static func isAmbiguous(_ cell: ObservedElement) -> Bool {
        let names = cell.children.filter { $0.isNamed(.spreadsheetML, $0.name) }.map(\.name)
        return ["f", "v", "is"].contains { name in names.count { $0 == name } > 1 }
    }

    /// nil: there is none, or the row cannot be told by addresses.
    static func cell(_ address: CellAddress, of row: ObservedElement) -> ObservedCell? {
        cells(row)?.first { $0.address == address }.map { form($0.element) }
    }

    private static func hasOther(_ element: ObservedElement) -> Bool {
        element.tree.pieces(element.node).contains(where: isWritten)
    }

    static func form(_ element: ObservedElement) -> ObservedCell {
        let children = element.children
        func first(_ name: String) -> ObservedElement? { children.first { $0.isNamed(.spreadsheetML, name) } }
        let formula = first("f").map { formula in
            ObservedCell.Formula(
                text: formula.text,
                attributes: Dictionary(
                    formula.attributes.map { ($0.name.local, $0.value) }, uniquingKeysWith: { first, _ in first }))
        }
        return ObservedCell(
            type: element.attribute("t"), formula: formula, value: first("v")?.text, inline: first("is"),
            element: element)
    }
}

private func isSameBytes(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Bool {
    a.count == b.count && a.elementsEqual(b)
}
