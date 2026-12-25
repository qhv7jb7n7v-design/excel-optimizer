// The calculation chain (card A-09, K8): Excel opens no workbook whose chain leads to a cell without a formula. The
// other cells of an array formula stand in the chain too, though the formula is written in the first one only.

import XLCore
import XLPackage

/// Up to 64 cells of one column, a bit for each: a formula filled down a column takes a quarter of a byte per cell.
struct ChainBlock: Sendable, Equatable {
    /// The sheet, the band of 64 rows and the column; blocks are sorted by it.
    let key: UInt64
    var rows: UInt64

    init(sheet: UInt32, row: Int, column: Int) {
        key = Self.key(sheet: sheet, row: row, column: column)
        rows = 1 << UInt64(row & 63)
    }

    static let maxSheet: UInt32 = 1 << 28

    @inline(__always)
    static func key(sheet: UInt32, row: Int, column: Int) -> UInt64 {
        UInt64(sheet) << 32 | UInt64(row >> 6) << 15 | UInt64(column)
    }

    /// Of the band and the column alone.
    static let placeMask: UInt64 = 1 << 32 - 1

    var firstRow: Int { Int((key & Self.placeMask) >> 15) << 6 }
    var column: Int { Int(key & 0x7FFF) }
}

/// The cells of the chain by sheet. It is empty for a workbook without one.
struct CalcChainOpening: Sendable {
    private var blocks: [ChainBlock] = []
    /// `sheetId` of the sheets that have one of their own: the chain names sheets by it.
    private var sheets: [PartName: UInt32] = [:]
    /// The part was not read to its end, or it is too long: nothing is known.
    private(set) var isUnread = false

    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> CalcChainOpening {
        try await context.memo.value(for: MemoKey<CalcChainOpening>("OPENING.calcChain")) {
            var found = CalcChainOpening()
            guard let main = context.format.mainPart, let part = context.graph.parts(of: main, "calcChain").first
            else { return found }
            do {
                let pass = ChainPass()
                _ = try readXML(
                    package.stream(part), vocabulary: ChainPass.vocabulary, limits: context.limits, handler: pass)
                found.isUnread = pass.list.isOverLimit
                if !found.isUnread { found.blocks = pass.list.finish() }
                if !found.blocks.isEmpty { found.sheets = numbers(of: context.sheets.entries) }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                found.isUnread = true
            }
            return found
        }
    }

    private static func numbers(of entries: [SheetEntry]) -> [PartName: UInt32] {
        var found: [PartName: UInt32] = [:]
        var uses: [UInt32: Int] = [:]
        var parts: [PartName: Int] = [:]
        for entry in entries {
            if let part = entry.part { parts[part, default: 0] += 1 }
            guard case .value(let number) = entry.sheetId else { continue }
            uses[number, default: 0] += 1
            if let part = entry.part { found[part] = number }
        }
        return found.filter { parts[$0.key] == 1 && uses[$0.value] == 1 }
    }

    /// The cells of one sheet; none if it is not clear which sheet is meant.
    func cells(of part: PartName) -> ArraySlice<ChainBlock> {
        guard let sheet = sheets[part], sheet < ChainBlock.maxSheet else { return [] }
        let first = ChainBlock.key(sheet: sheet, row: 0, column: 0)
        let start = blocks[...].firstIndex(from: first)
        return blocks[start..<blocks[start...].firstIndex(from: first | ChainBlock.placeMask + 1)]
    }
}

extension ArraySlice<ChainBlock> {
    /// The first block that is not before `key`.
    fileprivate func firstIndex(from key: UInt64) -> Int {
        var (low, high) = (startIndex, endIndex)
        while low < high {
            let middle = (low + high) / 2
            if self[middle].key < key { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// Puts the cells of the chain, which come in any order, into blocks. A chain along the rows makes a block for each cell
/// at first: they are put together before the list grows to twice its size.
struct ChainBlockList {
    /// 16 bytes each. A chain with more is not looked at.
    static let maxBlocks = 1 << 21

    private var blocks: [ChainBlock] = []
    private var room = 1 << 16
    private(set) var isOverLimit = false

    mutating func add(sheet: UInt32, row: Int, column: Int) {
        let block = ChainBlock(sheet: sheet, row: row, column: column)
        if let last = blocks.indices.last, blocks[last].key == block.key {
            blocks[last].rows |= block.rows
            return
        }
        if blocks.count == room {
            join()
            if blocks.count > Self.maxBlocks / 2 { isOverLimit = true }
            room = max(room, blocks.count * 2)
        }
        blocks.append(block)
    }

    mutating func finish() -> [ChainBlock] {
        join()
        return blocks
    }

    private mutating func join() {
        blocks.sort { $0.key < $1.key }
        var last = 0
        for index in blocks.indices.dropFirst() {
            if blocks[index].key == blocks[last].key {
                blocks[last].rows |= blocks[index].rows
            } else {
                last += 1
                blocks[last] = blocks[index]
            }
        }
        if !blocks.isEmpty { blocks.removeSubrange((last + 1)...) }
    }
}

private final class ChainPass: XMLEventHandler {
    static let vocabulary = XMLVocabulary([XMLName(.spreadsheetML, "c"), XMLName(nil, "r"), XMLName(nil, "i")])

    private let cell = vocabulary.id(of: XMLName(.spreadsheetML, "c"))
    private let place = vocabulary.id(of: XMLName(nil, "r"))
    private let sheet = vocabulary.id(of: XMLName(nil, "i"))

    var list = ChainBlockList()
    /// Of the cells that come now; nil: not said yet.
    private var current: UInt32?

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.depth == 1, let name = element.name, name == cell, let place, let sheet else { return .proceed }
        switch element.integer(sheet) {
        case .absent: break
        case .value(let number): current = UInt32(exactly: number).flatMap { $0 < ChainBlock.maxSheet ? $0 : nil }
        case .invalid: current = nil
        }
        guard let current, let address = element.cellAddress(place).value else { return .proceed }
        list.add(sheet: current, row: address.row, column: address.column)
        return list.isOverLimit ? .stop : .proceed
    }
}

/// Strikes the formulas of a sheet out of its part of the chain.
struct ChainCheck {
    private var blocks: ArraySlice<ChainBlock>
    /// Where the band of the last formula begins, and where that formula was looked for.
    private var band = -1
    private var bandStart = 0
    private var next = 0
    private var ranges: [CellArea] = []

    init(_ blocks: ArraySlice<ChainBlock>) { self.blocks = blocks }

    /// Along a row the blocks are met one after another.
    mutating func formula(row: Int, column: Int) {
        guard let first = blocks.first else { return }
        if row >> 6 != band {
            band = row >> 6
            let key = first.key & ~ChainBlock.placeMask | ChainBlock.key(sheet: 0, row: row, column: 0)
            bandStart = blocks.firstIndex(from: key)
            next = bandStart
        }
        let place = ChainBlock.key(sheet: 0, row: row, column: column)
        if next == blocks.endIndex || blocks[next].key & ChainBlock.placeMask > place { next = bandStart }
        while next < blocks.endIndex, blocks[next].key & ChainBlock.placeMask < place { next += 1 }
        guard next < blocks.endIndex, blocks[next].key & ChainBlock.placeMask == place else { return }
        blocks[next].rows &= ~(1 << UInt64(row & 63))
    }

    /// A formula that gives values to all of `area`.
    mutating func add(_ area: CellArea) { ranges.append(area) }

    func finish(into facts: inout OpeningFacts) throws(CancellationError) {
        guard blocks.contains(where: { $0.rows != 0 }), var search = try UncoveredCells(ranges) else { return }
        var start = blocks.startIndex
        while start < blocks.endIndex {
            let row = blocks[start].firstRow
            var end = start
            var rows: UInt64 = 0
            while end < blocks.endIndex, blocks[end].firstRow == row {
                rows |= blocks[end].rows
                end += 1
            }
            while rows != 0 {
                let bit = UInt64(rows.trailingZeroBitCount)
                rows &= rows - 1
                if Task.isCancelled { throw CancellationError() }
                for block in blocks[start..<end] where block.rows & 1 << bit != 0 {
                    let cell = XMLCellAddress(row: row + Int(bit), column: block.column)
                    if search.isUncovered(cell) { facts.add(.calcChain, cell.text) }
                }
            }
            start = end
        }
    }
}
