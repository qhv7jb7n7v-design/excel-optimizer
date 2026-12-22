/// Walks the zones of a sheet: rectangles inside which the set of covering ranges does not change (RANGE-003 §11,
/// item 2; design 3.2, section 5.4). Rows are swept from top to bottom, and inside a band of rows the columns from
/// left to right, so a range costs work only where it lies. No pair of ranges is ever compared.
package enum FormatZones {
    /// "Zone × rule" pairs of one version of a sheet; more is not checked and the copy is refused. Pass 1 of the
    /// analysis asks `pairs(of:)` the same question and does not offer such a sheet.
    package static let pairLimit = 20_000_000

    /// The pairs that `sweep` goes through; stops counting past `limit`.
    package static func pairs(of rules: [[CellArea]], limit: Int = pairLimit) -> Int {
        var count = 0
        sweep(rules) { zone in
            count += zone.owners.count
            return count <= limit
        }
        return count
    }

    struct Zone {
        /// The upper left cell.
        let row, column: Int
        /// Indices of the lists that cover the zone, ascending, each once.
        let owners: [Int]
    }

    private struct Strip: Equatable {
        let first, last, owner: Int

        static func < (lhs: Strip, rhs: Strip) -> Bool {
            (lhs.first, lhs.last, lhs.owner) < (rhs.first, rhs.last, rhs.owner)
        }
    }

    /// Visits every zone some area covers. A band of rows with the same owners in the same columns as the band
    /// before it is not visited again. `visit` returns false to stop.
    static func sweep(_ lists: [[CellArea]], visit: (Zone) -> Bool) {
        var areas: [(area: CellArea, owner: Int)] = []
        var marks: [Int] = []
        for (owner, list) in lists.enumerated() {
            for area in list where area.firstRow <= area.lastRow && area.firstColumn <= area.lastColumn {
                areas.append((area, owner))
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
        for (index, row) in marks.enumerated() where index + 1 < marks.count {
            active.removeAll { $0.lastRow < row }
            while next < areas.count, areas[next].area.firstRow == row {
                let area = areas[next].area
                active.append(
                    (area.lastRow, Strip(first: area.firstColumn, last: area.lastColumn, owner: areas[next].owner)))
                next += 1
            }
            strips.removeAll(keepingCapacity: true)
            for item in active { strips.append(item.strip) }
            strips.sort(by: <)
            guard strips != previous else { continue }
            swap(&strips, &previous)
            guard sweepColumns(previous, row: row, visit: visit) else { return }
        }
    }

    private static func sweepColumns(_ strips: [Strip], row: Int, visit: (Zone) -> Bool) -> Bool {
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
        var owners: [Int] = []
        var times: [Int: Int] = [:]  // two ranges of one rule may overlap
        for column in marks {
            while ending < endings.count, endings[ending].last < column {
                let owner = endings[ending].owner
                ending += 1
                guard let count = times[owner] else { continue }
                if count > 1 {
                    times[owner] = count - 1
                } else {
                    times[owner] = nil
                    owners.remove(at: position(of: owner, in: owners))
                }
            }
            while starting < strips.count, strips[starting].first == column {
                let owner = strips[starting].owner
                starting += 1
                if let count = times[owner] {
                    times[owner] = count + 1
                } else {
                    times[owner] = 1
                    owners.insert(owner, at: position(of: owner, in: owners))
                }
            }
            if !owners.isEmpty, !visit(Zone(row: row, column: column, owners: owners)) { return false }
        }
        return true
    }

    /// Where `owner` is, or belongs, in the ascending list.
    private static func position(of owner: Int, in owners: [Int]) -> Int {
        var low = 0
        var high = owners.count
        while low < high {
            let middle = (low + high) / 2
            if owners[middle] < owner { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func sortedUnique(_ values: [Int]) -> [Int] {
        var result: [Int] = []
        for value in values.sorted() where result.last != value { result.append(value) }
        return result
    }

    /// The same cells always give the same numbers, however they are cut into ranges.
    static func canonical(_ areas: [CellArea]) -> [Int] {
        if areas.count == 1, let area = areas.first {
            return [area.firstRow, area.lastRow, area.firstColumn, area.lastColumn]
        }
        var marks = sortedUnique(areas.flatMap { [$0.firstRow, $0.lastRow + 1] })
        let sorted = areas.sorted()
        var next = 0
        var active: [CellArea] = []
        var bands: [(first: Int, last: Int, columns: [ClosedRange<Int>])] = []
        if !marks.isEmpty { marks.append(marks[marks.count - 1]) }
        for (row, after) in zip(marks, marks.dropFirst()) where row < after {
            active.removeAll { $0.lastRow < row }
            while next < sorted.count, sorted[next].firstRow == row {
                active.append(sorted[next])
                next += 1
            }
            let columns = L2AreaCursor.columns(of: active)
            if let last = bands.last, last.last == row - 1, last.columns == columns {
                bands[bands.count - 1].last = after - 1
            } else if !columns.isEmpty {
                bands.append((row, after - 1, columns))
            }
        }
        // the number of columns keeps two sets from giving one row of numbers
        return bands.flatMap { band in
            (bands.count == 1 && band.columns.count == 1 ? [] : [-band.columns.count]) + [band.first, band.last]
                + band.columns.flatMap { [$0.lowerBound, $0.upperBound] }
        }
    }
}
