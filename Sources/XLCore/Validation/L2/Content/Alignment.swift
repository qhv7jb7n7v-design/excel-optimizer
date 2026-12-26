import XLPackage

/// From the stretches of `PartPair` to what has changed in them: steps 3 and 4 of design 7.1, section 4. It knows no
/// plan either.
///
/// A pair of stretches is compared down to the attribute (`ElementComparison`). Stretches of one side only are put
/// together to whole elements and then matched by what they hold (`ChildMatch`): the same bytes elsewhere among the
/// siblings were moved, the same name with other content was changed, the rest is gone or new. Which of several true
/// accounts is told does not matter for safety, because nothing is left out of any of them. Where no account can be
/// put together, that is an error.
enum Alignment {
    /// `body` gets the changes piece by piece: those inside of elements first, in the order of the part, then what was
    /// moved, is gone or new. At least one, if the versions differ at all. Memory: one change, and all that is gone or
    /// new, up to `PairWalk.Limits.bytes`.
    static func forEachChange(
        _ pair: PartPair, in books: PairedBooks, _ body: ([ObservedChange]) throws(PairWalkError) -> Void
    ) throws(PairWalkError) {
        guard !pair.isSame else { return }
        // another encoding is another file, whatever it says
        if pair.isEncodingChanged { try body([ObservedChange(path: [], what: .markup)]) }
        guard !pair.changes.isEmpty else { return }
        var walk = PartAlignment(pair)
        if !walk.isWhole {
            guard let changes = walk.wholeUnits() else { throw PairWalkError(reason: .tooManyChanges, side: nil) }
            walk = PartAlignment(PartPair(pair, changes: changes))
        }
        var isTold = false
        func tell(_ changes: [ObservedChange]) throws(PairWalkError) {
            guard !changes.isEmpty else { return }
            isTold = true
            try body(changes)
        }
        try walk.pair.forEachChange(in: books) { change throws(PairWalkError) in
            do throws(PairWalkError.Reason) {
                try walk.take(change)
            } catch {
                throw PairWalkError(reason: error, side: nil)
            }
            try tell(walk.collect())
        }
        do throws(PairWalkError.Reason) {
            try walk.finish()
        } catch {
            throw PairWalkError(reason: error, side: nil)
        }
        try tell(walk.collect())
        // the bytes differ somewhere
        if !isTold { try body([ObservedChange(path: [], what: .markup)]) }
    }
}

/// The stretches of one version as a tree of two levels.
private struct Outline {
    let part: PartStretches
    /// The elements of the first level.
    let units: [Range<Int>]

    init(_ part: PartStretches) {
        self.part = part
        var units: [Range<Int>] = []
        var start = 0
        for (index, stretch) in part.stretches.enumerated() {
            switch stretch.kind {
            case .section: units.append(index..<(index + 1))
            case .sectionStart: start = index
            case .sectionEnd: units.append(start..<(index + 1))
            case .prolog, .root, .item, .row, .rootEnd, .epilogue: break
            }
        }
        self.units = units
    }

    /// The unit a stretch belongs to; nil: outside of all.
    func unit(of stretch: Int) -> Int? {
        var (low, high) = (0, units.count)
        while low < high {
            let middle = (low + high) / 2
            if units[middle].upperBound <= stretch { low = middle + 1 } else { high = middle }
        }
        return low < units.count && units[low].contains(stretch) ? low : nil
    }

    func name(_ stretch: Int) -> [UInt8] {
        let one = part.stretches[stretch]
        return part.names[one.kind == .row ? part.rowName : one.detail]
    }

    func localName(_ stretch: Int) -> String { ElementTree.split(name(stretch)[...]).local }

    func isSame(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        a.count == b.count
            && zip(a, b).allSatisfy { part.stretches[$0].hasBytes(of: part.stretches[$1]) }
    }
}

private struct PartAlignment {
    let pair: PartPair
    private let old: Outline
    private let new: Outline
    /// For every stretch of the copy the one of the source it is a version of, or -1.
    private var partner: [Int32]
    private(set) var isWhole = true

    /// Elements of one side, by the unit of the source they are children of; -1: they are units.
    private struct Rest {
        var old: [(index: Int, element: ObservedElement)] = []
        var new: [(index: Int, element: ObservedElement)] = []
    }
    private var rests: [Int: Rest] = [:]
    private var restBytes = 0
    /// Blanks before a tag differ there. It is right only if a neighbour is gone, new or moved.
    private var blanks: Set<Int> = []

    /// A unit whose start tag is on one side only, as far as it has been read.
    private struct Open {
        let first: Int  // stretch
        let around: [[UInt8]]
        var bytes: [UInt8]
    }
    private var openOld: Open?
    private var openNew: Open?
    private var comparison = ElementComparison()

    init(_ pair: PartPair) {
        self.pair = pair
        old = Outline(pair.source)
        new = Outline(pair.copy)
        partner = [Int32](repeating: -1, count: pair.copy.stretches.count)
        var (i, j) = (0, 0)
        for change in pair.changes {
            while i < change.source.lowerBound, j < change.copy.lowerBound {
                partner[j] = Int32(i)
                (i, j) = (i + 1, j + 1)
            }
            if change.source.count == 1, change.copy.count == 1, isOneElement(i, j) { partner[j] = Int32(i) }
            (i, j) = (change.source.upperBound, change.copy.upperBound)
        }
        while i < pair.source.stretches.count, j < partner.count {
            partner[j] = Int32(i)
            (i, j) = (i + 1, j + 1)
        }
        isWhole = new.units.allSatisfy(isWhole)
    }

    private func isOneElement(_ i: Int, _ j: Int) -> Bool {
        let (one, other) = (pair.source.stretches[i], pair.copy.stretches[j])
        guard one.kind == other.kind else { return false }
        return switch one.kind {
        case .prolog, .epilogue, .root, .rootEnd, .sectionEnd: true
        case .row: one.detail == other.detail
        case .section, .sectionStart, .item: old.name(i) == new.name(j)
        }
    }

    /// A unit whose start tag has a partner has the end tag of the same one, and no child from elsewhere.
    private func isWhole(_ unit: Range<Int>) -> Bool {
        guard unit.count > 1 else { return true }
        let first = Int(partner[unit.lowerBound])
        guard first >= 0, let other = old.unit(of: first).map({ old.units[$0] }) else {
            return unit.allSatisfy { partner[$0] < 0 }
        }
        return Int(partner[unit.upperBound - 1]) == other.upperBound - 1
            && unit.allSatisfy { partner[$0] < 0 || other.contains(Int(partner[$0])) }
    }

    /// Changes that cut no unit in two. nil: something outside of the units is not in order.
    func wholeUnits() -> [StretchChange]? {
        /// Units that are the same in both, stretch by stretch.
        var equal: [(old: Int, new: Int)] = []
        for (index, unit) in new.units.enumerated() {
            let first = Int(partner[unit.lowerBound])
            guard first >= 0, let other = old.unit(of: first), old.units[other].lowerBound == first,
                old.units[other].count == unit.count, other > equal.last?.old ?? -1,
                zip(old.units[other], unit).allSatisfy({
                    pair.source.stretches[$0].hasBytes(of: pair.copy.stretches[$1])
                })
            else { continue }
            equal.append((other, index))
        }
        guard let firstOld = old.units.first, let lastOld = old.units.last, let firstNew = new.units.first,
            let lastNew = new.units.last
        else { return nil }
        var changes = pair.changes.filter {
            $0.source.upperBound <= firstOld.lowerBound && $0.copy.upperBound <= firstNew.lowerBound
        }
        var (i, j) = (0, 0)
        for (a, b) in equal + [(old.units.count, new.units.count)] {
            let source = place(i, old.units)..<place(a, old.units)
            let copy = place(j, new.units)..<place(b, new.units)
            if !source.isEmpty || !copy.isEmpty { changes.append(StretchChange(source: source, copy: copy)) }
            (i, j) = (a + 1, b + 1)
        }
        return changes
            + pair.changes.filter {
                $0.source.lowerBound >= lastOld.upperBound && $0.copy.lowerBound >= lastNew.upperBound
            }
    }

    private func place(_ index: Int, _ units: [Range<Int>]) -> Int {
        index < units.count ? units[index].lowerBound : units.last?.upperBound ?? 0
    }

    mutating func collect() -> [ObservedChange] {
        defer { comparison = ElementComparison() }
        return comparison.found
    }

    // MARK: one change

    mutating func take(_ change: ChangedStretches) throws(PairWalkError.Reason) {
        let ranges = pair.changes[change.index]
        if let one = change.source.first, let other = change.copy.first, change.source.count == 1,
            change.copy.count == 1, partner[ranges.copy.lowerBound] >= 0
        {
            return try comparePair(one, other, ranges.source.lowerBound)
        }
        // elements between two places that match
        var gone: [(parent: Int, index: Int, element: ObservedElement)] = []
        for content in change.source + change.copy {
            switch content.kind {
            case .prolog, .epilogue: comparison.add([], .markup)
            // `<a/>` on the other side
            case .rootEnd where !ElementComparison.isWritten(Self.head(content.bytes)): blanks.insert(-1)
            case .rootEnd: comparison.add([], .markup)
            default: break
            }
        }
        for (index, content) in zip(ranges.source, change.source) {
            if let (first, element) = try Self.whole(content, index, &openOld) {
                let isInside = content.kind == .item || content.kind == .row
                gone.append((isInside ? parent(ofOld: index) : -1, first, element))
            }
        }
        var fresh: [(parent: Int, index: Int, element: ObservedElement)] = []
        for (index, content) in zip(ranges.copy, change.copy) {
            if let (first, element) = try Self.whole(content, index, &openNew) {
                let isInside = content.kind == .item || content.kind == .row
                fresh.append((isInside ? parent(ofNew: index) : -1, first, element))
            }
        }
        for parent in Set(gone.map(\.parent)).union(fresh.map(\.parent)).sorted() {
            let (a, b) = (gone.filter { $0.parent == parent }, fresh.filter { $0.parent == parent })
            for one in a { rests[parent, default: Rest()].old.append((one.index, one.element)) }
            for one in b { rests[parent, default: Rest()].new.append((one.index, one.element)) }
            // rows come by the thousand and have their numbers: none of them waits for the end
            if a.count + b.count == 1, (a.first ?? b.first)?.element.name == "row", parent >= 0 {
                try settle(parent)
            } else {
                restBytes += (a + b).reduce(0) { $0 + $1.element.bytes.count }
            }
        }
        guard restBytes + (openOld?.bytes.count ?? 0) + (openNew?.bytes.count ?? 0) <= 2 * pair.limits.bytes else {
            throw .tooLong
        }
    }

    /// Two versions of one stretch.
    private mutating func comparePair(
        _ one: StretchContent, _ other: StretchContent, _ index: Int
    ) throws(PairWalkError.Reason) {
        switch one.kind {
        case .prolog, .epilogue:
            comparison.add([], .markup)
        case .root, .sectionStart:
            let around = one.kind == .root ? [[], []] : [one.rootTag, other.rootTag]
            guard let a = ElementTree(one.bytes, around: [around[0]], isOpen: true),
                let b = ElementTree(other.bytes, around: [around[1]], isOpen: true)
            else { throw .unreadable(nil) }
            let place = one.kind == .root ? nil : old.unit(of: index)
            try compare(
                ObservedElement(tree: a, node: 0), ObservedElement(tree: b, node: 0), place.map { [step($0)] } ?? [],
                in: -1)
        case .sectionEnd, .rootEnd:
            let parent = one.kind == .rootEnd ? -1 : parent(ofOld: index)
            compareLead(Self.head(one.bytes), Self.head(other.bytes), parent)
            if Self.head(one.bytes).elementsEqual(Self.head(other.bytes)) { comparison.add(path(parent), .markup) }
        case .section, .item, .row:
            guard let a = Self.element(one), let b = Self.element(other) else { throw .unreadable(nil) }
            let parent = one.kind == .section ? -1 : parent(ofOld: index)
            try compare(a, b, path(parent) + [step(index, in: parent)], in: parent)
        }
    }

    private mutating func compare(
        _ a: ObservedElement, _ b: ObservedElement, _ path: [NodeStep], in parent: Int
    ) throws(PairWalkError.Reason) {
        compareLead(a.tree.lead(a.node), b.tree.lead(b.node), parent)
        // `<a/>` and the start tag `<a>`: its children are told by themselves
        let (x, y) = (a.tree.startTag(a.node), b.tree.startTag(b.node))
        if a.bytes.count == x.count, b.bytes.count == y.count,
            x.dropLast().elementsEqual(y.dropLast(2)) && y.dropLast().last == 0x2F
                || y.dropLast().elementsEqual(x.dropLast(2)) && x.dropLast().last == 0x2F
        {
            blanks.insert(-1)
            return
        }
        try comparison.compare(a, b, path)
    }

    private mutating func compareLead(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>, _ parent: Int) {
        if a.elementsEqual(b) { return }
        if ElementComparison.isWritten(a) || ElementComparison.isWritten(b) {
            comparison.add(path(parent), .markup)
        } else {
            blanks.insert(parent)
        }
    }

    /// What stands before an end tag.
    private static func head(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        bytes[..<(bytes.lastIndex(of: 0x3C) ?? bytes.endIndex)]
    }

    private static func element(_ content: StretchContent) -> ObservedElement? {
        let around = content.kind == .section ? [content.rootTag] : [content.rootTag, content.sectionTag]
        return ElementTree(content.bytes, around: around).flatMap(single)
    }

    private static func single(_ tree: ElementTree) -> ObservedElement? {
        tree.tops.count == 1 ? ObservedElement(tree: tree, node: tree.tops[0]) : nil
    }

    /// An element that is complete with this stretch, and its first stretch; nil: it goes on, or it is none.
    private static func whole(
        _ content: StretchContent, _ index: Int, _ open: inout Open?
    ) throws(PairWalkError.Reason) -> (first: Int, element: ObservedElement)? {
        if var unit = open {
            unit.bytes += content.bytes
            open = unit
            guard content.kind == .sectionEnd else { return nil }
            open = nil
            guard let element = ElementTree(unit.bytes, around: unit.around).flatMap(single) else {
                throw .unreadable(nil)
            }
            return (unit.first, element)
        }
        switch content.kind {
        case .sectionStart:
            open = Open(first: index, around: [content.rootTag], bytes: content.bytes)
            return nil
        case .section, .item, .row:
            guard let element = element(content) else { throw .unreadable(nil) }
            return (index, element)
        case .prolog, .epilogue, .rootEnd: return nil
        case .root, .sectionEnd: throw .tooManyChanges
        }
    }

    // MARK: places

    private func parent(ofOld stretch: Int) -> Int { old.unit(of: stretch) ?? -1 }

    /// The unit of the source that the copy's unit is a version of.
    private func parent(ofNew stretch: Int) -> Int {
        guard let unit = new.unit(of: stretch) else { return -1 }
        let first = partner[new.units[unit].lowerBound]
        return first < 0 ? -1 : parent(ofOld: Int(first))
    }

    private func step(_ unit: Int) -> NodeStep { NodeStep(old.localName(old.units[unit].lowerBound), unit) }

    private func path(_ parent: Int) -> [NodeStep] { parent < 0 ? [] : [step(parent)] }

    /// The step from the parent to the child that starts with this stretch.
    private func step(_ stretch: Int, in parent: Int) -> NodeStep {
        if parent < 0 { return step(old.unit(of: stretch) ?? 0) }
        return NodeStep(old.localName(stretch), stretch - old.units[parent].lowerBound - 1)
    }

    private func unit(ofCopyFor parent: Int) -> Int {
        let start = Int32(old.units[parent].lowerBound)
        return new.units.firstIndex { partner[$0.lowerBound] == start } ?? -1
    }

    /// The children of a unit, or the units, as stretches.
    private func children(_ side: Outline, _ unit: Int) -> [Range<Int>] {
        unit < 0 ? side.units : side.units[unit].dropFirst().dropLast().map { $0..<($0 + 1) }
    }

    // MARK: what has no partner

    mutating func finish() throws(PairWalkError.Reason) {
        guard openOld == nil, openNew == nil else { throw .tooManyChanges }
        for parent in rests.keys.sorted() { try settle(parent) }
        for parent in blanks.sorted() { comparison.add(path(parent), .markup) }
    }

    private mutating func settle(_ parent: Int) throws(PairWalkError.Reason) {
        guard var rest = rests.removeValue(forKey: parent) else { return }
        rest.old.sort { $0.index < $1.index }
        rest.new.sort { $0.index < $1.index }
        if let only = rest.old.first ?? rest.new.first, rest.old.count + rest.new.count == 1,
            only.element.name == "row",
            parent >= 0
        {
            // blanks around a row go with it
            blanks.remove(parent)
            settleRow(rest.old.first, rest.new.first, parent)
            return
        }
        blanks.remove(parent)
        let (a, b) = (rest.old.map(\.element), rest.new.map(\.element))
        let match = ChildMatch(a, b) {
            a[$0].tree.outerBindings == b[$1].tree.outerBindings && a[$0].bytes.elementsEqual(b[$1].bytes)
        }
        for pair in match.pairs { partner[rest.new[pair.new].index] = Int32(rest.old[pair.old].index) }

        let siblings = children(old, parent)
        let copies = children(new, parent < 0 ? -1 : unit(ofCopyFor: parent))
        let first = siblings.first?.lowerBound ?? 0
        func place(_ stretch: Int) -> Int { parent < 0 ? old.unit(of: stretch) ?? 0 : stretch - first }
        /// For every child the copy has: which one of the source it is.
        let kept = copies.map { range -> Int? in
            partner[range.lowerBound] < 0 ? nil : place(Int(partner[range.lowerBound]))
        }
        let known = kept.compactMap(\.self)
        let isInOrder = zip(known, known.dropFirst()).allSatisfy(<)

        if rest.new.isEmpty, isInOrder {
            // of equal ones side by side the first stay
            let stay = Set(ChildMatch.leftmost(known) { old.isSame(siblings[$0], siblings[$1]) })
            var gone = rest.old
            for index in siblings.indices where !stay.contains(index) {
                let same = gone.firstIndex { old.isSame(siblings[place($0.index)], siblings[index]) }
                guard let same else { throw .tooManyChanges }
                let element = gone.remove(at: same).element
                comparison.add(path(parent) + [NodeStep(element.name, index)], .removed(element))
            }
            guard gone.isEmpty else { throw .tooManyChanges }
            return
        }
        for index in match.removed {
            let one = rest.old[index]
            comparison.add(path(parent) + [step(one.index, in: parent)], .removed(one.element))
        }
        // between which children of the source each one of the copy stands
        var (nexts, lasts) = ([Int](), [Int]())
        if !match.inserted.isEmpty {
            nexts = [Int](repeating: siblings.count, count: kept.count + 1)
            lasts = [Int](repeating: 0, count: kept.count + 1)
            for index in kept.indices { lasts[index + 1] = kept[index].map { $0 + 1 } ?? lasts[index] }
            for index in kept.indices.reversed() { nexts[index] = kept[index] ?? nexts[index + 1] }
        }
        let places = Dictionary(uniqueKeysWithValues: copies.enumerated().map { ($1.lowerBound, $0) })
        for index in match.inserted {
            let one = rest.new[index]
            guard let here = places[one.index] else { throw .tooManyChanges }
            let (before, after) = (nexts[here + 1], lasts[here])
            comparison.addNew(
                one.element, path(parent), min(after, before)...before,
                isInOrder: isRowInOrder(copies[here].lowerBound))
        }
        if !isInOrder { comparison.add(path(parent), .reordered(known)) }
        for pair in match.pairs {
            let one = rest.old[pair.old]
            try comparison.compare(a[pair.old], b[pair.new], path(parent) + [step(one.index, in: parent)])
        }
    }

    private mutating func settleRow(
        _ gone: (index: Int, element: ObservedElement)?, _ fresh: (index: Int, element: ObservedElement)?,
        _ parent: Int
    ) {
        if let gone { comparison.add(path(parent) + [step(gone.index, in: parent)], .removed(gone.element)) }
        guard let fresh else { return }
        // the place of a row is its number
        let unit = old.units[parent]
        var next = unit.lowerBound + 1
        var index = fresh.index + 1
        while index < partner.count, partner[index] < 0, new.part.stretches[index].kind == .row { index += 1 }
        next = index < partner.count && partner[index] >= 0 ? Int(partner[index]) : unit.upperBound - 1
        let place = next - unit.lowerBound - 1
        comparison.addNew(fresh.element, path(parent), place...place, isInOrder: isRowInOrder(fresh.index))
    }

    private func isRowInOrder(_ stretch: Int) -> Bool {
        let rows = new.part.stretches
        func number(_ index: Int) -> Int? {
            rows.indices.contains(index) && rows[index].kind == .row ? rows[index].detail : nil
        }
        guard let here = number(stretch) else { return false }
        return number(stretch - 1) ?? 0 < here && here < number(stretch + 1) ?? .max
    }
}
