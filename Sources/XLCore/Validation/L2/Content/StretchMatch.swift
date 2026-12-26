import Crypto
import XLPackage

/// Stretches that have no equal on the other side. One of the ranges may be empty: something was put in or is gone.
struct StretchChange: Sendable, Equatable {
    private let first: (UInt32, UInt32)
    private let count: (UInt32, UInt32)

    init(source: Range<Int>, copy: Range<Int>) {
        first = (UInt32(source.lowerBound), UInt32(copy.lowerBound))
        count = (UInt32(source.count), UInt32(copy.count))
    }

    var source: Range<Int> { Int(first.0)..<(Int(first.0) + Int(count.0)) }
    var copy: Range<Int> { Int(first.1)..<(Int(first.1) + Int(count.1)) }

    static func == (a: StretchChange, b: StretchChange) -> Bool { a.first == b.first && a.count == b.count }
}

/// Which children a list of fixes takes away or puts in. It only helps to find what belongs together where the two
/// versions alone leave too many ways: the answer is checked like any other, stretch by stretch.
struct MatchHint: Sendable {
    /// The children of one element, by their places in the source.
    struct List: Sendable {
        var gone: Set<Int> = []
        /// How many new ones come before this place.
        var new: [Int: Int] = [:]

        /// For every child of the copy its place in the source; nil: a new one. nil: the list does not fit.
        func order(_ count: Int) -> [Int?]? {
            guard gone.allSatisfy({ $0 < count }), new.keys.allSatisfy({ 0...count ~= $0 }) else { return nil }
            var order: [Int?] = []
            for index in 0...count {
                order += Array(repeating: nil, count: new[index] ?? 0)
                if index < count, !gone.contains(index) { order.append(index) }
            }
            return order
        }
    }

    /// By the place of the element among those of the first level; nil: of the root.
    var lists: [Int?: List] = [:]
}

/// Step 3: which stretch of the source is which of the copy. Whatever the way a pair was found, one rule holds:
/// the stretches outside `changes` are the same bytes in the same order. So a poor correspondence can give a longer
/// list, but cannot hide a difference.
///
/// First the elements of the first level are matched as wholes, then the children of those that changed: so an element
/// that is gone is named whole, though its neighbour may start and end with the same bytes. Rows go by their number.
/// The rest is matched with the fewest insertions and removals; what is left between two equal ones is paired by name
/// where that leaves no doubt, and otherwise stays one change of several stretches.
struct StretchMatch {
    private typealias Stretch = PartStretches.Stretch

    /// One stretch, or an element of the first level from its start tag to its end tag.
    private struct Unit {
        let digest: (UInt64, UInt64)
        /// The same for two versions of one element, as far as its name tells.
        let signature: Int
        let range: Range<Int>

        func hasBytes(of other: Unit) -> Bool { digest == other.digest }
    }

    private let source: [Stretch]
    private let copy: [Stretch]
    /// The names of the copy as those of the source; -1: the source has no such name.
    private let names: [Int]
    private let limit: Int
    private var changes: [StretchChange] = []

    static func changes(
        _ source: PartStretches, _ copy: PartStretches, limit: Int, hint: MatchHint? = nil
    ) throws(PairWalkError.Reason) -> [StretchChange] {
        var match = StretchMatch(source, copy, limit: limit)
        do throws(PairWalkError.Reason) {
            try match.run()
        } catch {
            guard case .tooManyChanges = error, let hint else { throw error }
            match.changes = []
            try match.run(hint)
        }
        return match.changes
    }

    private init(_ source: PartStretches, _ copy: PartStretches, limit: Int) {
        self.source = source.stretches
        self.copy = copy.stretches
        self.limit = limit
        var known: [[UInt8]: Int] = [:]
        for (index, name) in source.names.enumerated() { known[name] = index }
        names = copy.names.map { known[$0] ?? -1 }
    }

    private mutating func run() throws(PairWalkError.Reason) {
        // most of a part is the same: only what is between needs units
        var (first, n, m) = (0, source.count, copy.count)
        while first < min(n, m), source[first].hasBytes(of: copy[first]) { first += 1 }
        while n > first, m > first, source[n - 1].hasBytes(of: copy[m - 1]) { (n, m) = (n - 1, m - 1) }
        guard first < n || first < m else { return }
        // out to where both have whole elements again
        while first > 0, !startsElement(source, first) || !startsElement(copy, first) { first -= 1 }
        while n < source.count, !startsElement(source, n) || !startsElement(copy, m) { (n, m) = (n + 1, m + 1) }
        try align(first..<n, first..<m, whole: true)
    }

    // MARK: with a hint

    /// The same rule as without one: whatever is not in `changes` has the same bytes. A wrong hint makes them more.
    private mutating func run(_ hint: MatchHint) throws(PairWalkError.Reason) {
        let old = units(0..<source.count, isCopy: false, whole: true)
        let new = units(0..<copy.count, isCopy: true, whole: true)
        /// The number of an element of the first level among its siblings.
        var numbers: [Int?] = []
        var count = 0
        for unit in old {
            let isElement = [.section, .sectionStart].contains(source[unit.range.lowerBound].kind)
            numbers.append(isElement ? count : nil)
            if isElement { count += 1 }
        }
        // what stands before the first element and after the last one is no child
        let first = numbers.firstIndex { $0 != nil } ?? old.count
        let list = hint.lists[nil] ?? MatchHint.List()
        guard count > 0, let inside = list.order(count) else { throw .tooManyChanges }
        let order =
            (0..<first).map(Optional.some) + inside.map { $0.map { $0 + first } }
            + ((first + count)..<old.count).map(Optional.some)
        guard order.count == new.count else { throw .tooManyChanges }

        var next = 0
        for (unit, index) in zip(new, order) {
            guard let index else {
                let place = next < old.count ? old[next].range.lowerBound : source.count
                add(place..<place, unit.range)
                continue
            }
            let place = unit.range.lowerBound
            for gone in old[next..<index] { add(gone.range, place..<place) }
            next = index + 1
            let one = old[index]
            if one.hasBytes(of: unit) { continue }
            guard one.range.count > 1, unit.range.count > 1 else {
                try addPair(one, unit)
                continue
            }
            try addPair(one, unit, hint.lists[numbers[index]] ?? MatchHint.List())
        }
        for gone in old[next...] { add(gone.range, copy.count..<copy.count) }
    }

    /// Two versions of an element of the first level.
    private mutating func addPair(
        _ old: Unit, _ new: Unit, _ list: MatchHint.List
    ) throws(PairWalkError.Reason) {
        let inside = (old: old.range.dropFirst().dropLast(), new: new.range.dropFirst().dropLast())
        guard !Self.isAscending(source[inside.old]) || !Self.isAscending(copy[inside.new]) else {
            return try addPair(old, new)
        }
        guard let order = list.order(inside.old.count), order.count == inside.new.count else { throw .tooManyChanges }
        addIfDifferent(old.range.lowerBound, new.range.lowerBound)
        var next = inside.old.lowerBound
        for (j, index) in zip(inside.new, order) {
            guard let index else {
                add(next..<next, j..<(j + 1))
                continue
            }
            let i = inside.old.lowerBound + index
            if next < i { add(next..<i, j..<j) }
            next = i + 1
            addIfDifferent(i, j)
        }
        if next < inside.old.upperBound {
            add(next..<inside.old.upperBound, inside.new.upperBound..<inside.new.upperBound)
        }
        addIfDifferent(old.range.upperBound - 1, new.range.upperBound - 1)
    }

    /// True at the end as well.
    private func startsElement(_ side: [Stretch], _ index: Int) -> Bool {
        guard index < side.count else { return true }
        return switch side[index].kind {
        case .item, .row, .sectionEnd: false
        default: true
        }
    }

    // MARK: units

    /// `whole`: an element of the first level is one unit. Every stretch of `range` is in one.
    private func units(_ range: Range<Int>, isCopy: Bool, whole: Bool) -> [Unit] {
        let side = isCopy ? copy : source
        var units: [Unit] = []
        var index = range.lowerBound
        while index < range.upperBound {
            var end = index + 1
            if whole, side[index].kind == .sectionStart {
                while end < range.upperBound, side[end - 1].kind != .sectionEnd { end += 1 }
            }
            units.append(
                Unit(
                    digest: end == index + 1 ? side[index].digest : Self.digest(side[index..<end]),
                    signature: signature(side[index], isCopy: isCopy), range: index..<end))
            index = end
        }
        return units
    }

    private static func digest(_ stretches: ArraySlice<Stretch>) -> (UInt64, UInt64) {
        var hasher = SHA256()
        for stretch in stretches {
            withUnsafeBytes(of: stretch.digest) { hasher.update(bufferPointer: $0) }
        }
        return hasher.finalize().withUnsafeBytes {
            ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        }
    }

    private func signature(_ stretch: Stretch, isCopy: Bool) -> Int {
        let detail = isCopy && stretch.kind != .row ? names[stretch.detail] : stretch.detail
        // a start tag and a whole element of one name are the same element: `<a/>` got a child
        let kind: PartStretches.Kind = stretch.kind == .sectionStart ? .section : stretch.kind
        // an unknown name is like no other, and may still stand for more than one
        return detail < 0 ? -1 - stretch.detail : detail << 4 | Int(kind.rawValue)
    }

    // MARK: the correspondence

    private mutating func align(
        _ oldRange: Range<Int>, _ newRange: Range<Int>, whole: Bool
    ) throws(PairWalkError.Reason) {
        let old = units(oldRange, isCopy: false, whole: whole)
        let new = units(newRange, isCopy: true, whole: whole)
        /// The stretches of some units; for none of them the place where they would stand.
        func span(_ units: [Unit], _ range: Range<Int>, _ all: Range<Int>) -> Range<Int> {
            func place(_ index: Int) -> Int { index < units.count ? units[index].range.lowerBound : all.upperBound }
            return place(range.lowerBound)..<place(range.upperBound)
        }
        var (i, j) = (0, 0)
        var (n, m) = (old.count, new.count)
        while i < n, j < m, old[i].hasBytes(of: new[j]) { (i, j) = (i + 1, j + 1) }
        while n > i, m > j, old[n - 1].hasBytes(of: new[m - 1]) { (n, m) = (n - 1, m - 1) }
        guard i < n, j < m else {
            try addGap(old[i..<n], new[j..<m], span(old, i..<n, oldRange), span(new, j..<m, newRange))
            return
        }
        // the same elements, some of them changed: no shorter list of insertions and removals may exist
        var replaced: Int?
        if n - i == m - j {
            let different = (0..<(n - i)).filter { !old[i + $0].hasBytes(of: new[j + $0]) }
            if different.allSatisfy({ old[i + $0].signature == new[j + $0].signature }) { replaced = different.count }
        }
        let most = replaced.map { min(2 * $0 - 1, limit) } ?? limit
        if let equal = try Self.commonUnits(old[i..<n], new[j..<m], limit: most) {
            for (a, b) in equal + [(n, m)] {
                try addGap(old[i..<a], new[j..<b], span(old, i..<a, oldRange), span(new, j..<b, newRange))
                (i, j) = (a + 1, b + 1)
            }
        } else if replaced != nil {
            while i < n {
                if !old[i].hasBytes(of: new[j]) { try addPair(old[i], new[j]) }
                (i, j) = (i + 1, j + 1)
            }
        } else {
            throw .tooManyChanges
        }
    }

    /// Nothing in the two slices is equal in the order found.
    private mutating func addGap(
        _ old: ArraySlice<Unit>, _ new: ArraySlice<Unit>, _ oldRange: Range<Int>, _ newRange: Range<Int>
    ) throws(PairWalkError.Reason) {
        var (i, j) = (oldRange.lowerBound, newRange.lowerBound)
        let (n, m) = (oldRange.upperBound, newRange.upperBound)
        guard i < n, j < m else {
            add(i..<n, j..<m)
            return
        }
        var pairs: [(Unit, Unit)]?
        if old.count == new.count, zip(old, new).allSatisfy({ $0.signature == $1.signature }) {
            pairs = Array(zip(old, new))
        } else {
            pairs = Self.pairsByName(old, new)
        }
        guard let pairs else {
            if n - i > old.count || m - j > new.count {
                // whole elements leave a doubt; their parts may not
                try align(i..<n, j..<m, whole: false)
            } else {
                changes.append(StretchChange(source: i..<n, copy: j..<m))
            }
            return
        }
        for (one, other) in pairs {
            add(i..<one.range.lowerBound, j..<j)
            add(one.range.lowerBound..<one.range.lowerBound, j..<other.range.lowerBound)
            try addPair(one, other)
            (i, j) = (one.range.upperBound, other.range.upperBound)
        }
        add(i..<n, j..<j)
        add(n..<n, j..<m)
    }

    /// The elements of the same name, if no name comes twice on a side and they stand in the same order; else nil.
    private static func pairsByName(_ old: ArraySlice<Unit>, _ new: ArraySlice<Unit>) -> [(Unit, Unit)]? {
        var places: [Int: Unit] = [:]
        for unit in new where places.updateValue(unit, forKey: unit.signature) != nil { return nil }
        var seen: Set<Int> = []
        var pairs: [(Unit, Unit)] = []
        for unit in old {
            guard seen.insert(unit.signature).inserted else { return nil }
            guard let other = places[unit.signature] else { continue }
            if let last = pairs.last, last.1.range.lowerBound >= other.range.lowerBound { return nil }
            pairs.append((unit, other))
        }
        return pairs
    }

    /// Two versions of one element that are not the same.
    private mutating func addPair(_ old: Unit, _ new: Unit) throws(PairWalkError.Reason) {
        guard old.range.count > 1 || new.range.count > 1 else { return add(old.range, new.range) }
        guard old.range.count > 1, new.range.count > 1 else {
            return try align(old.range, new.range, whole: false)
        }
        addIfDifferent(old.range.lowerBound, new.range.lowerBound)
        let inside = (old: old.range.dropFirst().dropLast(), new: new.range.dropFirst().dropLast())
        if Self.isAscending(source[inside.old]), Self.isAscending(copy[inside.new]) {
            alignRows(inside.old, inside.new)
        } else {
            try align(inside.old, inside.new, whole: false)
        }
        addIfDifferent(old.range.upperBound - 1, new.range.upperBound - 1)
    }

    private mutating func addIfDifferent(_ i: Int, _ j: Int) {
        if !source[i].hasBytes(of: copy[j]) { add(i..<(i + 1), j..<(j + 1)) }
    }

    /// Rows only, their numbers in order.
    private static func isAscending(_ rows: ArraySlice<Stretch>) -> Bool {
        rows.allSatisfy { $0.kind == .row } && zip(rows, rows.dropFirst()).allSatisfy { $0.detail < $1.detail }
    }

    private mutating func alignRows(_ old: Range<Int>, _ new: Range<Int>) {
        var (i, j) = (old.lowerBound, new.lowerBound)
        while i < old.upperBound || j < new.upperBound {
            let row = i < old.upperBound ? source[i].detail : .max
            let other = j < new.upperBound ? copy[j].detail : .max
            let (one, two) = (row <= other ? 1 : 0, other <= row ? 1 : 0)
            if one == 0 || two == 0 || !source[i].hasBytes(of: copy[j]) { add(i..<(i + one), j..<(j + two)) }
            i += one
            j += two
        }
    }

    /// A pair is one change; so is every stretch that is only on one side.
    private mutating func add(_ old: Range<Int>, _ new: Range<Int>) {
        if old.count == 1, new.count == 1 {
            changes.append(StretchChange(source: old, copy: new))
            return
        }
        for i in old { changes.append(StretchChange(source: i..<(i + 1), copy: new.lowerBound..<new.lowerBound)) }
        for j in new { changes.append(StretchChange(source: old.upperBound..<old.upperBound, copy: j..<(j + 1))) }
    }

    /// The equal pairs left by the fewest insertions and removals (Myers, 1986), in order; nil: more than `limit`.
    private static func commonUnits(
        _ a: ArraySlice<Unit>, _ b: ArraySlice<Unit>, limit: Int
    ) throws(PairWalkError.Reason) -> [(Int, Int)]? {
        let (n, m) = (a.count, b.count)
        guard abs(n - m) <= limit else { return nil }
        let most = min(limit, n + m)
        // for every diagonal k = x - y the furthest x; `trace[d]` keeps those of step d, from -d to d by two
        var furthest = [Int](repeating: 0, count: 2 * most + 3)
        let middle = most + 1
        var trace: [[Int32]] = []
        func isDown(_ k: Int, _ d: Int, _ x: (Int) -> Int) -> Bool { k == -d || (k != d && x(k - 1) < x(k + 1)) }
        for d in 0...most {
            if Task.isCancelled { throw .cancelled }
            var line: [Int32] = []
            line.reserveCapacity(d + 1)
            var isDone = false
            for k in stride(from: -d, through: d, by: 2) {
                var x =
                    d == 0
                    ? 0
                    : isDown(k, d) { furthest[middle + $0] }
                        ? furthest[middle + k + 1] : furthest[middle + k - 1] + 1
                while x < n, x - k < m, x - k >= 0, a[a.startIndex + x].hasBytes(of: b[b.startIndex + x - k]) { x += 1 }
                furthest[middle + k] = x
                line.append(Int32(x))
                if x >= n, x - k >= m {
                    isDone = true
                    break
                }
            }
            if isDone { return path(trace, n, m, d).map { (a.startIndex + $0, b.startIndex + $1) } }
            trace.append(line)
        }
        return nil
    }

    private static func path(_ trace: [[Int32]], _ n: Int, _ m: Int, _ steps: Int) -> [(Int, Int)] {
        var pairs: [(Int, Int)] = []
        var (x, y) = (n, m)
        for d in stride(from: steps, to: 0, by: -1) {
            let line = trace[d - 1]
            func reached(_ k: Int) -> Int { Int(line[(k + d - 1) / 2]) }
            let k = x - y
            let isDown = k == -d || (k != d && reached(k - 1) < reached(k + 1))
            let from = isDown ? k + 1 : k - 1
            let (oldX, oldY) = (reached(from), reached(from) - from)
            // the step itself, then equal ones up to here
            let start = isDown ? oldX : oldX + 1
            while x > start {
                (x, y) = (x - 1, y - 1)
                pairs.append((x, y))
            }
            (x, y) = (oldX, oldY)
        }
        while x > 0, y > 0 {
            (x, y) = (x - 1, y - 1)
            pairs.append((x, y))
        }
        return pairs.reversed()
    }
}
