// The heading cells of tables (card A-09, K2) and their names (K9). Excel opens a workbook only if every heading cell
// holds the name of its column as a text; the case does not matter. Only a table the sheet names in `tableParts` counts.

import XLCore
import XLPackage

/// Texts of headings, compared as leniently as can be: a doubt is no fault.
enum HeadingText {
    /// The longest text that is compared, in bytes; the name of a column has 255 characters at most.
    static let maxBytes = 4_096

    /// `_xHHHH_` as its character, runs of spaces and line breaks as one space, none at the ends, and the key two names
    /// of the workbook are compared by.
    static func key(_ text: String) -> [UInt8] {
        var text = text
        return text.withUTF8 { key($0) }
    }

    static func key(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        var key: [UInt8] = []
        append(bytes, to: &key)
        return key
    }

    /// The same, for the many texts that are no heading: no strings for a plain one.
    static func append(_ bytes: UnsafeBufferPointer<UInt8>, to key: inout [UInt8]) {
        if isPlain(bytes) { NameKey.append(bytes, to: &key) } else { key += keyOfOther(bytes) }
    }

    /// Single spaces between words, no escape, and none of the characters that begin like a wide space.
    private static func isPlain(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var isAfterSpace = true
        for byte in bytes {
            switch byte {
            case 0x20:
                if isAfterSpace { return false }
                isAfterSpace = true
                continue
            case 0..<0x20, UInt8(ascii: "_"), 0x7F, 0xC2, 0xE1...0xE3: return false
            default: isAfterSpace = false
            }
        }
        return !isAfterSpace
    }

    /// The first word of a text; nil when it takes a closer look: an escape, another alphabet than Latin and Russian,
    /// or a space before the text.
    static func firstWord(_ bytes: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8>? {
        var end = 0
        while end < bytes.count, bytes[end] > 0x20 {
            switch bytes[end] {
            case UInt8(ascii: "_"), 0x7F, 0xC0...0xCF, 0xD2...0xFF: return nil
            default: end += 1
            }
        }
        return end == 0 ? nil : UnsafeBufferPointer(rebasing: bytes[..<end])
    }

    private static func keyOfOther(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        let plain = bytes.contains(UInt8(ascii: "_")) ? unescaped(bytes) : String(decoding: bytes, as: UTF8.self)
        let words = plain.split { $0.isWhitespace }
        return NameKey.of(words.count == 1 ? String(words[0]) : words.joined(separator: " "))
    }

    private static func unescaped(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        var units: [UInt16] = []
        let text = Array(String(decoding: bytes, as: UTF8.self).utf16)
        var index = 0
        while index < text.count {
            if text[index] == 0x5F, index + 6 < text.count, text[index + 1] == 0x78, text[index + 6] == 0x5F,
                let unit = UInt16(String(decoding: text[(index + 2)...(index + 5)], as: UTF16.self), radix: 16)
            {
                units.append(unit)
                index += 7
            } else {
                units.append(text[index])
                index += 1
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// What rules K2 and K9 need of one table.
struct TableHeadings: Sendable, Equatable {
    /// The heading row; nil: the table has none, or its place cannot be read.
    var row: Int?
    var firstColumn = 0
    /// The names of the columns by `HeadingText.key`, left to right; nil: the file gives none.
    var names: [[UInt8]?] = []
    /// Excel reads the name of the table as the address of a cell.
    var isMisnamed = false
    /// The range of the table.
    var place: String?
}

extension TableHeadings {
    /// `T1`, `xfd1048576`, `T01`, and the other style of addresses: `C`, `RC`, `R1`, `R1C1`. Not `XFE1`, `A1048577`, `A0`.
    static func isAddress(_ name: String) -> Bool {
        var name = name
        return name.withUTF8 { isCell($0) || isRowAndColumn($0) }
    }

    private static func isCell(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let letters = bytes.prefix { 0x41...0x5A ~= $0 & 0xDF }
        guard 1...3 ~= letters.count else { return false }
        let column = letters.reduce(0) { $0 * 26 + Int($1 & 0x1F) }
        return column <= XMLCellAddress.maxColumn
            && number(bytes[letters.endIndex...]).map { 1...XMLCellAddress.maxRow ~= $0 } ?? false
    }

    private static func isRowAndColumn(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var rest = bytes[...]
        guard !rest.isEmpty else { return false }
        for (letter, last) in [("R", XMLCellAddress.maxRow), ("C", XMLCellAddress.maxColumn)] {
            guard let first = rest.first, first & 0xDF == letter.utf8.first else { continue }
            let digits = rest.dropFirst().prefix { 0x30...0x39 ~= $0 }
            if !digits.isEmpty, !(number(digits).map { 1...last ~= $0 } ?? false) { return false }
            rest = rest[digits.endIndex...]
        }
        return rest.isEmpty
    }

    /// nil: no digits, something else among them, or more than any address has.
    private static func number(_ digits: Slice<UnsafeBufferPointer<UInt8>>) -> Int? {
        guard !digits.isEmpty, digits.allSatisfy({ 0x30...0x39 ~= $0 }) else { return nil }
        let number = digits.drop { $0 == 0x30 }
        return number.count > 7 ? nil : number.reduce(0) { $0 * 10 + Int($1 & 0xF) }
    }
}

/// What stands in the heading cells of one sheet, and the judgement at its end.
struct HeadingCheck {
    /// A table of the sheet, by the relationships that lead to it.
    struct Table: Sendable, Equatable {
        let ids: Set<String>
        let headings: TableHeadings
    }

    enum Kind { case string, text, number, other }

    private enum Content {
        case empty, other, unknown
        case text([UInt8])
        /// A number, or the number of a shared string.
        case number([UInt8])
        case string(Int)
    }

    private struct Cell: Hashable { let row, column: Int }

    private let tables: [Table]
    private let strings: StringOpening?
    private var columns: [Int: ColumnSet] = [:]
    private var cells: [Cell: Content] = [:]
    private var named: Set<String> = []

    private var kind = Kind.other
    private var hasFormula = false
    private var text: [UInt8] = []
    private var isLong = false

    init(_ setup: SheetOpeningSetup) {
        tables = setup.tables
        strings = setup.strings
        for table in tables {
            guard let row = table.headings.row else { continue }
            for column in table.headings.names.indices {
                columns[row, default: ColumnSet()].insert(table.headings.firstColumn + column)
            }
        }
    }

    func isHeading(row: Int) -> Bool { columns[row] != nil }
    func isHeading(row: Int, column: Int) -> Bool { columns[row]?.contains(column) == true }

    /// `tablePart/@r:id`.
    mutating func name(_ id: String) { named.insert(id) }

    mutating func open(_ kind: Kind) {
        self.kind = kind
        hasFormula = false
        isLong = false
        text.removeAll(keepingCapacity: true)
    }

    mutating func addFormula() { hasFormula = true }

    mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
        if text.count + bytes.count > HeadingText.maxBytes { isLong = true } else { text.append(contentsOf: bytes) }
    }

    mutating func close(row: Int, column: Int) {
        let content: Content
        if hasFormula {
            content = .unknown  // what Excel does with a formula there is not known
        } else if isLong {
            content = kind == .string ? .unknown : .other
        } else if text.isEmpty {
            content = .empty
        } else {
            switch kind {
            case .string: content = Int(String(decoding: text, as: UTF8.self)).map { .string($0) } ?? .unknown
            case .text: content = .text(text.withUnsafeBufferPointer { HeadingText.key($0) })
            case .number: content = .number(text)
            case .other: content = .unknown
            }
        }
        cells[Cell(row: row, column: column)] = content
    }

    func finish(into facts: inout OpeningFacts, isClear: Bool) {
        for table in tables where !table.ids.isDisjoint(with: named) {
            let headings = table.headings
            if headings.isMisnamed { facts.add(.tableName, headings.place) }
            guard isClear, let row = headings.row else { continue }
            for (offset, name) in headings.names.enumerated() {
                let column = headings.firstColumn + offset
                guard let name, !name.isEmpty,
                    let rule = fault(cells[Cell(row: row, column: column)] ?? .empty, name)
                else { continue }
                facts.add(rule, XMLCellAddress(row: row, column: column).text)
            }
        }
    }

    private func fault(_ content: Content, _ name: [UInt8]) -> OpeningRule? {
        switch content {
        case .empty: return .emptyHeading
        case .other: return .otherHeading
        case .unknown: return nil
        case .text(let text): return text == name ? nil : text.isEmpty ? .emptyHeading : .otherHeading
        // the number 2026 above a column "2026" was not checked in Excel
        case .number(let text): return text == name ? nil : .otherHeading
        case .string(let number):
            // a number out of the list is a fault of its own
            guard let strings, let headings = strings.headings, 0..<strings.count ~= number else { return nil }
            guard let text = headings[number] else { return .otherHeading }
            return text == name ? nil : text.isEmpty ? .emptyHeading : .otherHeading
        }
    }
}
