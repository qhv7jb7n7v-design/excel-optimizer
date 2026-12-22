/// Walks the zones of a sheet: rectangles inside which the set of covering ranges does not change (RANGE-003 §11,
/// item 2; design 3.2, section 5.4). Rows are swept from top to bottom, and inside a band of rows the columns from
/// left to right, so a range costs work only where it lies. No pair of ranges is ever compared.
///
/// The rules of one block share its ranges, so a block is one group here and is never spelled out rule by rule. All
/// work is counted, before it is done and in units that do not depend on the machine.
package enum FormatZones {
    /// The most work one sheet may cost, both versions together; more is not checked and the copy is refused. Pass 1
    /// of the analysis asks `pairs(of:)` the same question and does not offer such a sheet. The heaviest sheet of the
    /// corpus stays more than a hundred times below.
    package static let pairLimit = 20_000_000

    /// The work of `sweep` over the rules, one list of ranges for each: "range × rule" of every block, the ranges
    /// active in every band of rows, and "zone × rule". Past `limit` it stops counting, the result is then only
    /// known to be larger. A cancelled task gets what was counted so far: the caller checks for it.
    package static func pairs(of rules: [[CellArea]], limit: Int = pairLimit) -> Int {
        var work = 0
        _ = sweep(groups(of: rules), limit: limit, work: &work, visit: nil)
        return work
    }

    /// Rules with the same ranges.
    struct Group {
        let areas: [CellArea]
        /// Ascending; no rule is in two groups.
        var owners: [Int]
    }

    struct Zone {
        /// The upper left cell.
        let row, column: Int
        /// The rules that cover the zone, ascending, each once.
        let owners: [Int]
    }

    enum Ending { case finished, stopped, overLimit, cancelled }

    /// Rules with equal lists become one group. The rules of a block come one after another, on one array, which is
    /// compared at no cost.
    static func groups(of rules: [[CellArea]]) -> [Group] {
        var groups: [Group] = []
        for (owner, areas) in rules.enumerated() {
            if let last = groups.last, last.areas == areas {
                groups[groups.count - 1].owners.append(owner)
            } else {
                groups.append(Group(areas: areas, owners: [owner]))
            }
        }
        return joined(groups)
    }

    /// Groups with equal lists as one, wherever they stand: the work of a sheet then depends on its ranges only, and
    /// the analysis and L2 count the same.
    static func joined(_ groups: [Group]) -> [Group] {
        var places: [[CellArea]: Int] = [:]
        var result: [Group] = []
        for group in groups {
            if let place = places[group.areas] {
                result[place].owners += group.owners
            } else {
                places[group.areas] = result.count
                result.append(group)
            }
        }
        for place in result.indices { result[place].owners.sort() }
        return result
    }

    /// "Range × rule" of every group: what writing them all out would take. Never overflows.
    static func product(_ groups: some Sequence<(Int, Int)>) -> Int {
        var sum = 0
        for (ranges, rules) in groups {
            let (part, tooLarge) = ranges.multipliedReportingOverflow(by: rules)
            let (next, overflow) = sum.addingReportingOverflow(part)
            if tooLarge || overflow { return .max }
            sum = next
        }
        return sum
    }

    private struct Strip: Equatable {
        let first, last, group: Int

        static func < (lhs: Strip, rhs: Strip) -> Bool {
            (lhs.first, lhs.last, lhs.group) < (rhs.first, rhs.last, rhs.group)
        }
    }

    /// Visits every zone some area covers. A band of rows with the same groups in the same columns as the band
    /// before it is not visited again, but it is counted. `visit` returns false to stop; without `visit` the work is
    /// only counted.
    static func sweep(_ groups: [Group], limit: Int, work: inout Int, visit: ((Zone) -> Bool)?) -> Ending {
        // before anything is built: a small file can stand for a list no memory holds
        work = product(groups.lazy.map { ($0.areas.count, $0.owners.count) })
        guard work <= limit else { return .overLimit }
        var areas: [(area: CellArea, group: Int)] = []
        var marks: [Int] = []
        for (number, group) in groups.enumerated() where !group.owners.isEmpty {
            for area in group.areas where area.firstRow <= area.lastRow && area.firstColumn <= area.lastColumn {
                areas.append((area, number))
                marks.append(area.firstRow)
                marks.append(area.lastRow + 1)
            }
        }
        areas.sort { $0.area.firstRow < $1.area.firstRow }
        marks = sortedUnique(marks)
        var next = 0
        var active: [(lastRow: Int, strip: Strip)] = []
        var previous: [Strip] = []
        var strips: [Strip] = []
        var checked = 0
        for (index, row) in marks.enumerated() where index + 1 < marks.count {
            // the ranges that end here were counted in the band before, those that begin here are counted now
            active.removeAll { $0.lastRow < row }
            while next < areas.count, areas[next].area.firstRow == row {
                let area = areas[next].area
                active.append(
                    (area.lastRow, Strip(first: area.firstColumn, last: area.lastColumn, group: areas[next].group)))
                next += 1
            }
            guard spend(active.count, of: limit, &work) else { return .overLimit }
            if work - checked >= cancellationStep {
                checked = work
                if Task.isCancelled { return .cancelled }
            }
            strips.removeAll(keepingCapacity: true)
            for item in active { strips.append(item.strip) }
            strips.sort(by: <)
            guard strips != previous else { continue }
            swap(&strips, &previous)
            let ending = sweepColumns(previous, of: groups, row: row, limit: limit, work: &work, visit: visit)
            guard ending == .finished else { return ending }
        }
        return .finished
    }

    /// How much work may pass between two looks at the cancellation of the task: some milliseconds.
    private static let cancellationStep = 1 << 16

    private static func spend(_ amount: Int, of limit: Int, _ work: inout Int) -> Bool {
        let (sum, overflow) = work.addingReportingOverflow(amount)
        work = overflow ? .max : sum
        return work <= limit
    }

    private static func sweepColumns(
        _ strips: [Strip], of groups: [Group], row: Int, limit: Int, work: inout Int, visit: ((Zone) -> Bool)?
    ) -> Ending {
        var marks: [Int] = []
        marks.reserveCapacity(strips.count * 2)
        for strip in strips {
            marks.append(strip.first)
            marks.append(strip.last + 1)
        }
        marks = sortedUnique(marks)
        let endings = strips.sorted { $0.last < $1.last }
        var starting = 0
        var ending = 0
        var times: [Int: Int] = [:]  // of the active groups: two ranges of one group may overlap
        var rules = 0
        var checked = work
        for column in marks {
            while ending < endings.count, endings[ending].last < column {
                let group = endings[ending].group
                ending += 1
                guard let count = times[group] else { continue }
                times[group] = count > 1 ? count - 1 : nil
                if count == 1 { rules -= groups[group].owners.count }
            }
            while starting < strips.count, strips[starting].first == column {
                let group = strips[starting].group
                starting += 1
                times[group, default: 0] += 1
                if times[group] == 1 { rules += groups[group].owners.count }
            }
            guard rules > 0 else { continue }
            // before the list of the zone is made
            guard spend(rules, of: limit, &work) else { return .overLimit }
            if work - checked >= cancellationStep {
                checked = work
                if Task.isCancelled { return .cancelled }
            }
            guard let visit else { continue }
            var owners: [Int]
            if times.count == 1, let group = times.keys.first {
                owners = groups[group].owners
            } else {
                owners = []
                owners.reserveCapacity(rules)
                for group in times.keys { owners += groups[group].owners }
                owners.sort()
            }
            guard visit(Zone(row: row, column: column, owners: owners)) else { return .stopped }
        }
        return .finished
    }

    private static func sortedUnique(_ values: [Int]) -> [Int] {
        var result: [Int] = []
        for value in values.sorted() where result.last != value { result.append(value) }
        return result
    }

    /// Numbers that stand for a set of cells: the same cells always give the same ones, however they are cut into
    /// ranges. They go to `emit` one by one, so nothing is held for a set with many bands. False: more than `limit`
    /// active ranges over all bands, counted in `work`, or a cancelled task.
    static func canonical(_ areas: [CellArea], limit: Int, work: inout Int, emit: (Int) -> Void) -> Bool {
        let sorted = areas.sorted()
        let marks = sortedUnique(areas.flatMap { [$0.firstRow, $0.lastRow + 1] })
        var next = 0
        var active: [CellArea] = []
        var band: (first: Int, last: Int, columns: [ClosedRange<Int>])?
        func finish() {
            guard let band else { return }
            emit(band.first)
            emit(band.last)
            emit(band.columns.count)
            for columns in band.columns {
                emit(columns.lowerBound)
                emit(columns.upperBound)
            }
        }
        var checked = work
        for (row, after) in zip(marks, marks.dropFirst()) {
            active.removeAll { $0.lastRow < row }
            while next < sorted.count, sorted[next].firstRow == row {
                active.append(sorted[next])
                next += 1
            }
            guard spend(active.count, of: limit, &work) else { return false }
            if work - checked >= cancellationStep {
                checked = work
                if Task.isCancelled { return false }
            }
            let columns = L2AreaCursor.columns(of: active)
            guard !columns.isEmpty else { continue }
            if let last = band, last.last == row - 1, last.columns == columns {
                band?.last = after - 1
            } else {
                finish()
                band = (row, after - 1, columns)
            }
        }
        finish()
        return true
    }
}
