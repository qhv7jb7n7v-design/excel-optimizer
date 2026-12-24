// What a sheet mentions, for the operations on names and links (design 4.2, 4.2): which defined names, which external
// links by their number, and whether an address is computed. Found in the one reading of the sheet (`SheetScanner`).
// Every doubt goes one way: the name or the link stays.

import XLCore
import XLPackage

/// Of one sheet, or of the part of a book one reader has seen.
struct WordUse: Sendable, Equatable {
    /// The texts of `NameTable` that stand somewhere, by number.
    var texts = TextSet()
    var links = LinkUse()
    /// `INDIRECT(` in a formula.
    var callsIndirect = false
    /// Its address is not one text constant, or that of `EVALUATE` and its like is not: it may call any name
    /// (NAME-001, 2.3).
    var computesIndirect = false
    /// The same of `HYPERLINK(`: its target may be named by the text of a cell.
    var computesAddress = false
}

/// Which `[N]` stand where; only numbers up to `limit`, sorted.
struct LinkUse: Sendable, Equatable {
    /// More links than that are not worked on (design 4.2, 8).
    static let limit: UInt32 = 20_000

    /// Met anywhere: these links stay.
    var held: [UInt32] = []
    /// Met, among other places, where the number is not edited: these links must not move.
    var fixed: [UInt32] = []
    /// How often a number stands where it is edited: `NumberedPart.counts`.
    var counts: [LinkCount] = []
}

/// Numbers of texts, 0 ..< `count`: bits, or a list when that is shorter. A book has up to 122 thousand names and may
/// have hundreds of sheets that mention few of them.
struct TextSet: Sendable, Equatable {
    private var bits: [UInt64] = []
    private var list: [UInt32] = []

    init() {}

    fileprivate init(_ bits: [UInt64]) {
        let count = bits.reduce(0) { $0 + $1.nonzeroBitCount }
        if count * 2 >= bits.count {
            self.bits = bits
        } else {
            list.reserveCapacity(count)
            Self.visit(bits) { list.append(UInt32($0)) }
        }
    }

    func contains(_ text: Int) -> Bool {
        if text >> 6 < bits.count { return bits[text >> 6] & 1 << UInt64(text & 63) != 0 }
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle] < text { low = middle + 1 } else { high = middle }
        }
        return low < list.count && list[low] == text
    }

    /// In order.
    func visit(_ body: (Int) -> Void) {
        Self.visit(bits, body)
        for text in list { body(Int(text)) }
    }

    private static func visit(_ bits: [UInt64], _ body: (Int) -> Void) {
        for (index, word) in bits.enumerated() {
            var rest = word
            while rest != 0 {
                body(index << 6 + rest.trailingZeroBitCount)
                rest &= rest - 1
            }
        }
    }
}

/// What to look for in a workbook. A book without names and links is not searched at all.
struct WordSearch: Sendable {
    /// nil: there are none, or they cannot be read, and then nothing is offered.
    let names: NameTable?
    let hasLinks: Bool

    init(names: NameTable?, hasLinks: Bool) {
        self.names = names.flatMap { $0.textCount > 0 ? $0 : nil }
        self.hasLinks = hasLinks
    }

    var isEmpty: Bool { names == nil && !hasLinks }

    /// Found once per workbook. A failure to read the names is the finding of those who need them, not of a sheet.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> WordSearch {
        try await context.memo.value(for: MemoKey<WordSearch>("NAME.search")) {
            var names: NameTable?
            do {
                names = try await WorkbookNames.load(from: package, context: context).table
            } catch is PartReadError {
            } catch is AnalysisMemoError {
            }
            let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
            var hasLinks = false
            if case .part(let workbook) = main?.target {
                hasLinks = context.graph.relationships(from: workbook).contains { $0.kind.rawValue == "externalLink" }
            }
            return WordSearch(names: names, hasLinks: hasLinks)
        }
    }
}

/// Gathers a `WordUse` while a part is read.
final class WordCollector {
    /// Whether the digits of a number that `FormulaLexer` takes for a link can be edited where they stand.
    enum Spelling {
        /// Decided by `settle`, when the bytes of the formula are known.
        case pending
        /// Written digit by digit.
        case plain
        /// The place is closed, or the part is not edited at all.
        case closed
    }

    private let names: NameTable?
    private let hasLinks: Bool

    private var met: [UInt64]
    private var scratch: [UInt8] = []
    private var use = WordUse()
    private var held: Set<UInt32> = []
    private var fixed: Set<UInt32> = []
    private var counts: [UInt32: Int] = [:]
    private var waiting: [(text: String, numbers: [BracketNumber])] = []
    /// Texts of `names` somebody else looks for, by number; empty: none.
    private let watched: [UInt64]
    private var metWatched = false
    private var tokens: [FormulaToken]?

    init(_ search: WordSearch, watched: [UInt64] = []) {
        self.watched = watched
        names = search.names
        hasLinks = search.hasLinks
        met = [UInt64](repeating: 0, count: ((search.names?.textCount ?? 0) + 63) >> 6)
    }

    var readsLinks: Bool { hasLinks }
    var hasWaiting: Bool { !waiting.isEmpty }

    /// What was found out about one formula, so that its other reader does not take it apart again.
    struct Seen {
        /// Whether a word of it may be a watched name; nil: names are not looked for.
        let mayName: Bool?
        /// nil: they were not needed.
        let tokens: [FormulaToken]?
    }

    /// The text of a formula, wherever formulas stand.
    @discardableResult
    func formula(_ text: String, _ spelling: Spelling) -> Seen {
        metWatched = false
        tokens = nil
        add(text, spelling)
        return Seen(mayName: names == nil ? nil : metWatched, tokens: tokens)
    }

    private func add(_ text: String, _ spelling: Spelling) {
        if names != nil {
            NameBody.words(of: text, note)
            noteCalls(text, isFormula: true)
        }
        guard hasLinks else { return }
        let numbers = BracketNumber.all(in: text, tokens: &tokens).filter { 1...LinkUse.limit ~= $0.number }
        guard !numbers.isEmpty else { return }
        var pending: [BracketNumber] = []
        for number in numbers {
            held.insert(number.number)
            switch (number.meaning, spelling) {
            case (.text, _): break
            case (.link, .plain): counts[number.number, default: 0] += 1
            case (.link, .pending): pending.append(number)
            case (.link, .closed), (.unknown, _): fixed.insert(number.number)
            }
        }
        if !pending.isEmpty { waiting.append((text, pending)) }
    }

    /// The bytes of the element whose formulas are `pending`, from `offset` on; nil: they are not known.
    func settle(_ raw: [UInt8]?, at offset: Int64) {
        for (text, numbers) in waiting {
            let places = raw.map { RawFormula($0, at: offset, in: .content, text: text) }
            for number in numbers {
                if places?.digits(number.range) != nil {
                    counts[number.number, default: 0] += 1
                } else {
                    fixed.insert(number.number)
                }
            }
        }
        waiting.removeAll()
    }

    /// A text or an attribute that is no formula we know: every word counts, and a number in it cannot move. It may be
    /// a formula all the same, as `cfvo/@val` is.
    func other(_ text: String) {
        if names != nil { noteCalls(text, isFormula: false) }
        var text = text
        text.withUTF8 { bytes in
            if names != nil { NameBody.plainWords(of: bytes, note) }
            if hasLinks { noteNumbers(bytes) }
        }
    }

    /// Every attribute of an element. `isPlain` is asked only about a formula that may hold a number: whether nothing
    /// in the tag is written as a character reference.
    func attributes(
        of element: borrowing XMLStartElement, _ places: FormulaPlaces.Lookup, isPlain: () -> Bool
    ) {
        let formulas = element.name.map { places.attributes(of: $0) } ?? []
        element.forEachAttribute { name, _, value in
            guard let place = formulas.first(where: { $0.name == name }) else { return other(value) }
            let isEdited = place.access == .edited && hasLinks && RawFormula.mayHoldNumber(value) && isPlain()
            formula(value, isEdited ? .plain : .closed)
        }
    }

    func finish() -> WordUse {
        settle(nil, at: 0)
        use.texts = TextSet(met)
        use.links = LinkUse(
            held: held.sorted(), fixed: fixed.sorted(),
            counts: counts.sorted { $0.key < $1.key }.map { LinkCount(number: $0.key, count: $0.value) })
        return use
    }

    // MARK: -

    private func note(_ word: UnsafeBufferPointer<UInt8>) {
        guard let text = names?.text(ofWord: word, scratch: &scratch) else { return }
        met[text >> 6] |= 1 << UInt64(text & 63)
        if !watched.isEmpty, watched[text >> 6] & 1 << UInt64(text & 63) != 0 { metWatched = true }
    }

    /// `[` and digits and `]`, whatever stands around.
    private func noteNumbers(_ bytes: UnsafeBufferPointer<UInt8>) {
        var index = 0
        while index < bytes.count {
            index += 1
            guard bytes[index - 1] == UInt8(ascii: "[") else { continue }
            let start = index
            var number: UInt32 = 0
            while index < bytes.count, bytes[index] &- 48 < 10 {
                number = min(number * 10 + UInt32(bytes[index] - 48), LinkUse.limit + 1)
                index += 1
            }
            guard index > start, index < bytes.count, bytes[index] == UInt8(ascii: "]") else { continue }
            if 1...LinkUse.limit ~= number {
                held.insert(number)
                fixed.insert(number)
            }
        }
    }

    // MARK: computed addresses

    /// What of `WordUse` the calls of a formula set.
    struct Calls: OptionSet, Sendable {
        let rawValue: UInt8
        static let hasIndirect = Calls(rawValue: 1)
        static let computesIndirect = Calls(rawValue: 2)
        static let computesAddress = Calls(rawValue: 4)
    }

    private func noteCalls(_ formula: String, isFormula: Bool) {
        if use.computesIndirect, use.computesAddress { return }
        let calls = Self.calls(in: formula, isFormula: isFormula)
        if calls.contains(.hasIndirect) { use.callsIndirect = true }
        if calls.contains(.computesIndirect) { use.computesIndirect = true }
        if calls.contains(.computesAddress) { use.computesAddress = true }
    }

    /// One look at every byte: most formulas have none of the functions, and a book has millions of them.
    ///
    /// As `INDIRECT` of the reference reads it, inside a text constant too. A blank of Unicode is a blank here too: a
    /// call missed here may cost a name in use. `isFormula`: the functions of macros count too; in a loose text
    /// `Run (` is a word of a sentence.
    static func calls(in formula: String, isFormula: Bool) -> Calls {
        var calls: Calls = []
        var formula = formula
        formula.withUTF8 { bytes in
            for index in bytes.indices {
                switch bytes[index] | 0x20 {
                case UInt8(ascii: "i"):
                    guard let call = call(of: "indirect", at: index, in: bytes) else { continue }
                    if call != .ofFunction { calls.insert(.hasIndirect) }
                    if call != .constant { calls.insert(.computesIndirect) }
                case UInt8(ascii: "h"):
                    if let call = call(of: "hyperlink", at: index, in: bytes), call != .constant {
                        calls.insert(.computesAddress)
                    }
                // a formula, or a reference, made of a text
                case UInt8(ascii: "e"):
                    if let call = call(of: "evaluate", at: index, in: bytes), call != .constant {
                        calls.insert(.computesIndirect)
                    }
                case UInt8(ascii: "t"):
                    if let call = call(of: "textref", at: index, in: bytes), call != .constant {
                        calls.insert(.computesIndirect)
                    }
                case UInt8(ascii: "(") where isFormula && index > 0:
                    if isMacroCall(bytes, open: index) { calls.insert(.computesIndirect) }
                default: break
                }
            }
        }
        return calls
    }

    private enum Call {
        /// The address is one text constant.
        case constant
        case computed
        /// `_xleta.INDIRECT`: the function handed on as a value, with no address to look at.
        case ofFunction
    }

    /// The call of `word`, a function in lower case, at `start`; nil: there is none.
    private static func call(of word: StaticString, at start: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Call? {
        let length = word.utf8CodeUnitCount
        guard start + length <= bytes.count,
            word.withUTF8Buffer({ word in (1..<length).allSatisfy { bytes[start + $0] | 0x20 == word[$0] } })
        else { return nil }
        let isValue = hasPrefix("_xleta.", before: start, in: bytes)
        if !isValue, isInName(bytes, skipPrefixes(bytes, before: start)) { return nil }
        let open = skipBlanks(bytes, from: start + length)
        guard open < bytes.count, bytes[open] == UInt8(ascii: "(") else { return isValue ? .ofFunction : nil }
        return constantEnd(bytes, at: skipBlanks(bytes, from: open + 1)) != nil ? .constant : .computed
    }

    /// Functions and commands of Excel 4.0 that take a formula, a name or a macro as a text, or give the list of names
    /// (NAME-001, 2.3). By their last letter, for the look back from the bracket.
    private static let macroCalls: [UInt8: [StaticString]] = {
        let names: [StaticString] = [
            "formula", "formula.array", "formula.fill", "formula.goto", "formula.convert", "formula.replace",
            "define.name", "set.name", "delete.name", "get.name", "get.def", "names", "list.names", "apply.names",
            "run", "goto", "select", "consolidate", "on.key", "on.time", "on.data", "on.recalc", "on.entry",
            "on.doubleclick", "on.sheet", "on.window", "assign.to.object", "assign.to.tool",
        ]
        return Dictionary(grouping: names) { name in name.withUTF8Buffer { $0[$0.count - 1] } }
    }()

    /// Whether such a function stands right before the bracket and has more than one text constant to work with. Which
    /// of its arguments is the text is not looked at: a reference holds the names here as well.
    private static func isMacroCall(_ bytes: UnsafeBufferPointer<UInt8>, open: Int) -> Bool {
        guard let names = macroCalls[bytes[open - 1] | 0x20] else { return false }
        for name in names where hasPrefix(name, before: open, in: bytes) {
            guard !isInName(bytes, skipPrefixes(bytes, before: open - name.utf8CodeUnitCount)) else { continue }
            guard let end = constantEnd(bytes, at: skipBlanks(bytes, from: open + 1)) else { return true }
            return bytes[end] != UInt8(ascii: ")")
        }
        return false
    }

    private static func hasPrefix(
        _ prefix: StaticString, before end: Int, in bytes: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let length = prefix.utf8CodeUnitCount
        guard end >= length else { return false }
        return prefix.withUTF8Buffer { prefix in
            (0..<length).allSatisfy {
                let byte = bytes[end - length + $0]
                return (byte &- 65 < 26 ? byte | 0x20 : byte) == prefix[$0]
            }
        }
    }

    /// Whether the byte before `index` belongs to a name.
    private static func isInName(_ bytes: UnsafeBufferPointer<UInt8>, _ index: Int) -> Bool {
        index > 0 && FormulaLexer.isNameByte(bytes[index - 1]) && !FormulaLexer.isAfterBlank(bytes, index)
    }

    /// Where the prefixes `_xlfn.`, `_xlws.` and the like in front of a function start.
    private static func skipPrefixes(_ bytes: UnsafeBufferPointer<UInt8>, before start: Int) -> Int {
        var first = start
        while first > 0, bytes[first - 1] == UInt8(ascii: ".") {
            var index = first - 2
            while index > 0, first - index < 12, (bytes[index] | 0x20) &- 97 < 26 { index -= 1 }
            guard index >= 0, bytes[index] == UInt8(ascii: "_"), index + 2 < first - 1,
                bytes[index + 1] | 0x20 == UInt8(ascii: "x"), bytes[index + 2] | 0x20 == UInt8(ascii: "l")
            else { break }
            first = index
        }
        return first
    }

    /// Where the `,` or `)` after one text constant is; nil: there is something else.
    private static func constantEnd(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Int? {
        let quote = UInt8(ascii: "\"")
        guard start < bytes.count, bytes[start] == quote else { return nil }
        var index = start + 1
        while index < bytes.count {
            if bytes[index] == quote {
                guard index + 1 < bytes.count, bytes[index + 1] == quote else { break }
                index += 1
            }
            index += 1
        }
        index = skipBlanks(bytes, from: index + 1)
        guard index < bytes.count, bytes[index] == UInt8(ascii: ",") || bytes[index] == UInt8(ascii: ")") else {
            return nil
        }
        return index
    }

    private static func skipBlanks(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var index = start
        while index < bytes.count {
            if 0x1C...0x20 ~= bytes[index] || 0x09...0x0D ~= bytes[index] {
                index += 1
            } else {
                let blank = FormulaLexer.blank(bytes, at: index)
                if blank == 0 { break }
                index += blank
            }
        }
        return index
    }
}
