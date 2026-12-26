// The small checks of card A-09 that several parts share.

import XLCore
import XLPackage

/// Whether the text of a numeric cell is a number, byte by byte: `\s*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?\s*`.
/// `NaN`, `INF` and `1,5` are not; `1E400` is.
struct NumberCheck: Sendable, Equatable {
    private enum State: UInt8 {
        /// No value is read; the value has no text.
        case idle, empty
        case spaceBefore, sign, whole, fraction, bareDot, exponent, exponentSign, exponentDigits, spaceAfter, wrong
    }

    private var state = State.idle
    /// A character of several bytes; it may be cut between two pieces.
    private var character: UInt32 = 0
    private var bytesLeft: UInt8 = 0

    /// For a value that has some text: an empty one is no fault.
    var isFault: Bool {
        switch state {
        case .idle, .empty, .whole, .fraction, .exponentDigits, .spaceAfter: false
        default: true
        }
    }

    mutating func start() {
        self = NumberCheck()
        state = .empty
    }

    mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
        // nearly every number is digits with a dot at most, in one piece
        if state == .empty, let plain = Self.plain(bytes) {
            state = plain
            return
        }
        for byte in bytes {
            switch byte {
            case 0x30...0x39: digit()
            case 0x20, 0x09, 0x0A, 0x0D: space()
            case UInt8(ascii: "."):
                switch state {
                case .empty, .spaceBefore, .sign: state = .bareDot
                case .whole: state = .fraction
                default: state = .wrong
                }
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                switch state {
                case .empty, .spaceBefore: state = .sign
                case .exponent: state = .exponentSign
                default: state = .wrong
                }
            case UInt8(ascii: "e"), UInt8(ascii: "E"):
                state = state == .whole || state == .fraction ? .exponent : .wrong
            case 0x80...: extended(byte)
            default: state = .wrong
            }
            if state == .wrong { return }
        }
    }

    @inline(__always)
    private static func plain(_ bytes: UnsafeBufferPointer<UInt8>) -> State? {
        guard let first = bytes.first, first &- 0x30 < 10 else { return nil }
        var hasDot = false
        for byte in bytes where byte &- 0x30 >= 10 {
            if hasDot || byte != UInt8(ascii: ".") { return nil }
            hasDot = true
        }
        return hasDot ? .fraction : .whole
    }

    private mutating func digit() {
        switch state {
        case .empty, .spaceBefore, .sign, .whole: state = .whole
        case .bareDot, .fraction: state = .fraction
        case .exponent, .exponentSign, .exponentDigits: state = .exponentDigits
        default: state = .wrong
        }
    }

    private mutating func space() {
        switch state {
        case .empty, .spaceBefore: state = .spaceBefore
        case .whole, .fraction, .exponentDigits, .spaceAfter: state = .spaceAfter
        default: state = .wrong
        }
    }

    /// Digits and spaces of other alphabets are not taken for a fault: what Excel does with them is not known.
    private mutating func extended(_ byte: UInt8) {
        if byte >= 0xC0 {
            bytesLeft = byte >= 0xF0 ? 3 : byte >= 0xE0 ? 2 : 1
            character = UInt32(byte) & (0x3F >> UInt32(bytesLeft))
            return
        }
        guard bytesLeft > 0 else {
            state = .wrong
            return
        }
        character = character << 6 | UInt32(byte & 0x3F)
        bytesLeft -= 1
        guard bytesLeft == 0 else { return }
        let properties = Unicode.Scalar(character)?.properties
        if properties?.numericType == .decimal {
            digit()
        } else if properties?.isWhitespace == true {
            space()
        } else {
            state = .wrong
        }
    }
}

enum OpeningText {
    /// The longest name of a sheet, in `length`.
    static let maxSheetName = 31

    /// The length of a text as Excel counts it: UTF-16 units. A character cut between two pieces is counted once.
    static func units(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        bytes.reduce(0) { $0 + ($1 & 0xC0 == 0x80 ? 0 : $1 >= 0xF0 ? 2 : 1) }
    }

    /// The same for a whole text, with `_xHHHH_` as the one character it stands for.
    static func length(of text: String) -> Int {
        var text = text
        return text.withUTF8 { bytes in
            var escapes = EscapeCount()
            escapes.read(bytes)
            return units(bytes) - escapes.saved
        }
    }

    /// A number as programs write it, spaces around allowed; nil: something else.
    static func number(_ text: String?) -> Double? {
        guard let text else { return nil }
        return Double(String(text.drop { $0.isWhitespace }.reversed().drop { $0.isWhitespace }.reversed()))
    }

    /// The first range of a `sqref` in our spelling.
    static func firstRange(_ sqref: String?) -> String? {
        sqref?.split(whereSeparator: \.isWhitespace).first.flatMap { KeepAreas.area(String($0))?.reference }
    }
}

/// `_xHHHH_` in a text that comes in pieces: Excel writes characters XML does not have so.
struct EscapeCount: Sendable {
    /// How many units the text is shorter in Excel.
    private(set) var saved = 0
    /// How much of the pattern the last bytes are.
    private var matched = 0

    mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
        if matched == 0, !bytes.contains(UInt8(ascii: "_")) { return }
        for byte in bytes {
            let fits: Bool
            switch matched {
            case 0, 6: fits = byte == UInt8(ascii: "_")
            case 1: fits = byte == UInt8(ascii: "x")
            default: fits = 0x30...0x39 ~= byte || 0x41...0x46 ~= byte & 0xDF
            }
            if fits, matched == 6 {
                saved += 6
                matched = 0
            } else {
                matched = fits ? matched + 1 : byte == UInt8(ascii: "_") ? 1 : 0
            }
        }
    }
}

/// The children of an element that have to come in one order.
struct ElementOrder {
    private var last = 0
    private(set) var isWrong = false

    mutating func add(_ rank: Int?) {
        guard let rank else { return }
        if rank < last { isWrong = true }
        last = max(last, rank)
    }
}

/// One `filters` list of an `autoFilter`, on a sheet or in a table (rules 18 and 19).
struct FilterListCheck {
    private var depth: Int?
    private var hasDate = false
    private var hasEmptyValue = false
    private var isOutOfOrder = false

    mutating func open(at depth: Int) {
        guard self.depth == nil else { return }
        self = FilterListCheck()
        self.depth = depth
    }

    mutating func value(_ value: String?, at depth: Int) {
        guard isChild(depth) else { return }
        if value?.isEmpty ?? true { hasEmptyValue = true }
        if hasDate { isOutOfOrder = true }
    }

    mutating func date(at depth: Int) {
        if isChild(depth) { hasDate = true }
    }

    mutating func close(at depth: Int, into facts: inout OpeningFacts) {
        guard self.depth == depth else { return }
        if hasEmptyValue { facts.add(.emptyFilterValue) }
        if isOutOfOrder { facts.add(.filterOrder) }
        self = FilterListCheck()
    }

    private func isChild(_ depth: Int) -> Bool { self.depth.map { $0 + 1 == depth } ?? false }
}

/// The columns of a range the sweep over the rows is in.
private struct Open {
    let first, last, lastRow: Int
}

extension [Open] {
    /// The first that does not start before `column`.
    fileprivate func position(of column: Int) -> Int {
        var (low, high) = (0, count)
        while low < high {
            let middle = (low + high) / 2
            if self[middle].first < column { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// Merged ranges that have a cell in common (rule 22).
enum MergeOverlap {

    /// The ranges that meet an earlier one, from the top down: a sweep over the rows with the columns of the open
    /// ranges kept sorted, so many ranges side by side cost no more than their sorting.
    static func ranges(_ areas: [CellArea]) throws(CancellationError) -> [CellArea] {
        var found: [CellArea] = []
        var open: [Open] = []  // no two of them meet
        let sorted = areas.sorted { ($0.firstRow, $0.firstColumn) < ($1.firstRow, $1.firstColumn) }
        for (number, area) in sorted.enumerated() {
            if number & 0xFFF == 0, Task.isCancelled { throw CancellationError() }
            var at = open.position(of: area.firstColumn)
            while at > 0, open[at - 1].lastRow < area.firstRow {
                at -= 1
                open.remove(at: at)
            }
            while at < open.count, open[at].first <= area.lastColumn, open[at].lastRow < area.firstRow {
                open.remove(at: at)
            }
            let meetsLeft = at > 0 && open[at - 1].last >= area.firstColumn
            let meetsRight = at < open.count && open[at].first <= area.lastColumn
            if meetsLeft || meetsRight {
                found.append(area)
            } else {
                open.insert(Open(first: area.firstColumn, last: area.lastColumn, lastRow: area.lastRow), at: at)
            }
        }
        return found
    }

}

/// Tells the cells that stand in none of the areas; the cells are asked for from the top down.
struct UncoveredCells {
    private let areas: [CellArea]
    private var open: [Open] = []  // no two of them have a cell in common
    private var next = 0
    private var row = 0
    /// Where the first of `open` ends.
    private var firstEnd = Int.max

    /// nil: some of the areas meet, so it is not clear which cells they give a value to.
    init?(_ areas: [CellArea]) throws(CancellationError) {
        guard try MergeOverlap.ranges(areas).isEmpty else { return nil }
        self.areas = areas.sorted { ($0.firstRow, $0.firstColumn) < ($1.firstRow, $1.firstColumn) }
    }

    mutating func isUncovered(_ cell: XMLCellAddress) -> Bool {
        if cell.row != row {
            row = cell.row
            if firstEnd < row {
                open.removeAll { $0.lastRow < row }
                firstEnd = open.lazy.map(\.lastRow).min() ?? .max
            }
            while next < areas.count, areas[next].firstRow <= row {
                let area = areas[next]
                next += 1
                guard area.lastRow >= row else { continue }
                firstEnd = min(firstEnd, area.lastRow)
                open.insert(
                    Open(first: area.firstColumn, last: area.lastColumn, lastRow: area.lastRow),
                    at: open.position(of: area.firstColumn))
            }
        }
        let at = open.position(of: cell.column + 1)
        return at == 0 || open[at - 1].last < cell.column
    }
}

/// The text of a cell that holds its own string, `c/is` (rule 12): counted as Excel does, never kept. The phonetic one
/// does not count.
struct InlineTextCheck {
    /// One less than for a shared string (`StringOpening.limit`): checked in Excel, in one run and in two (card A-09, 2.1).
    static let limit = 32_767

    private var length = 0
    private var escapes = EscapeCount()
    private var isInRun = false
    /// The depth of the open `t`; -1: none.
    private var textDepth = -1

    /// The text that comes now is shown in the cell.
    var isOpen: Bool { textDepth >= 0 }
    var isTooLong: Bool { length - escapes.saved > Self.limit }

    mutating func start(depth: Int, isText: Bool, isRun: Bool) {
        if depth == 5, isRun { isInRun = true }
        if isText, depth == 5 || depth == 6 && isInRun { textDepth = depth }
    }

    mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard textDepth >= 0 else { return }
        length += OpeningText.units(bytes)
        escapes.read(bytes)
    }

    mutating func end(depth: Int) {
        if depth == textDepth { textDepth = -1 }
        if depth == 5 { isInRun = false }
    }
}
