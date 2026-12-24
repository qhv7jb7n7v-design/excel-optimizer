import Foundation
import XLPackage

// Which part `[N]` leads to, for L2 (design 4.2, section 7; ADR-0013, item 7). Nothing here is shared with the code
// that writes: the tables come from the two workbooks, the list of places and the search for numbers are its own.
// Otherwise a mistake of the edit would be repeated by its check.

/// The links of the source and of the copy, matched by part and not by address: two links may have one address and
/// different saved data.
struct LinkTargets: Sendable, Equatable {
    enum Origin: Equatable {
        /// The number leads where it led in the source, or it is the number of no link in either book.
        case same
        /// The number the same part had in the source.
        case number(UInt32)
        /// The source had a link of this number, the copy has none.
        case lost
    }

    /// By the number in the copy, from 1: the number in the source.
    private let origins: [UInt32]
    private let sourceCount: Int

    /// - Parameter removed: numbers of the source, from 1.
    ///
    /// nil: the copy does not have exactly the other links, in their order, with the same parts.
    init?(source: [PartName?], copy: [PartName?], removed: Set<UInt32>) {
        let kept = source.indices.map { UInt32($0 + 1) }.filter { !removed.contains($0) }
        guard source.count - kept.count == removed.count, kept.count == copy.count,
            zip(kept, copy).allSatisfy({ source[Int($0) - 1]?.asciiLowercased == $1?.asciiLowercased })
        else { return nil }
        origins = kept
        sourceCount = source.count
    }

    /// No number changed.
    var isIdentity: Bool { origins.count == sourceCount }

    func origin(of number: UInt32) -> Origin {
        guard number > 0, Int(number) <= sourceCount else { return .same }
        guard Int(number) <= origins.count else { return .lost }
        let source = origins[Int(number) - 1]
        return source == number ? .same : .number(source)
    }

    /// Whether every number in the formula leads where it led. For a part nobody edited.
    func keepsAll(in formula: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !isIdentity, formula.contains(UInt8(ascii: "[")) else { return true }
        var keeps = true
        L2Formula.scan(
            formula, word: { _ in }, number: { number, _ in if origin(of: number) != .same { keeps = false } })
        return keeps
    }

    /// The bytes of a formula of the copy as they stand in the part, with the numbers of the source: a right copy
    /// gives the very bytes of the source. nil: nothing changes. A number that leads nowhere becomes `[-]`, which no
    /// source has.
    func translated(_ raw: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        // `[` itself may be written as a reference
        guard !isIdentity, raw.contains(where: { $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "&") }) else {
            return nil
        }
        var result: [UInt8]?
        var taken = 0
        func replace(_ number: UInt32, _ digits: Range<Int>) {
            let text: [UInt8]
            switch origin(of: number) {
            case .same: return
            case .number(let source): text = Array(String(source).utf8)
            case .lost: text = [UInt8(ascii: "-")]
            }
            result = (result ?? []) + raw[taken..<digits.lowerBound] + text
            taken = digits.upperBound
        }
        if raw.contains(where: { $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: "<") }) {
            let text = L2Text(raw)
            text.bytes.withUnsafeBufferPointer { bytes in
                L2Formula.scan(
                    bytes, word: { _ in },
                    number: { number, digits in
                        replace(number, text.starts[digits.lowerBound]..<text.starts[digits.upperBound])
                    })
            }
        } else {
            L2Formula.scan(raw, word: { _ in }, number: replace)
        }
        result?.append(contentsOf: raw[taken...])
        return result
    }
}

/// The text of a piece of markup without elements, and where each of its bytes comes from.
private struct L2Text {
    private(set) var bytes: [UInt8] = []
    /// One more than `bytes`: the end.
    private(set) var starts: [Int] = []

    init(_ raw: UnsafeBufferPointer<UInt8>) {
        var index = 0
        while index < raw.count {
            switch raw[index] {
            case UInt8(ascii: "&"):
                let end = raw[index...].firstIndex(of: UInt8(ascii: ";")) ?? raw.count
                for byte in Self.reference(raw[(index + 1)..<max(end, index + 1)]) {
                    bytes.append(byte)
                    starts.append(index)
                }
                index = min(end + 1, raw.count)
            case UInt8(ascii: "<"):
                let rest = raw[index...]
                if rest.starts(with: "<![CDATA[".utf8) {
                    index += 9
                    while index < raw.count, !raw[index...].starts(with: "]]>".utf8) {
                        bytes.append(raw[index])
                        starts.append(index)
                        index += 1
                    }
                    index = min(index + 3, raw.count)
                } else {
                    // a comment or an instruction says nothing; an element cannot stand in a formula
                    let close: [UInt8] = rest.starts(with: "<!--".utf8) ? Array("-->".utf8) : [UInt8(ascii: ">")]
                    while index < raw.count, !raw[index...].starts(with: close) { index += 1 }
                    index = min(index + close.count, raw.count)
                }
            default:
                bytes.append(raw[index])
                starts.append(index)
                index += 1
            }
        }
        starts.append(raw.count)
    }

    private static func reference(_ name: Slice<UnsafeBufferPointer<UInt8>>) -> [UInt8] {
        switch String(decoding: name.prefix(12), as: UTF8.self) {
        case "amp": return [UInt8(ascii: "&")]
        case "lt": return [UInt8(ascii: "<")]
        case "gt": return [UInt8(ascii: ">")]
        case "quot": return [UInt8(ascii: "\"")]
        case "apos": return [UInt8(ascii: "'")]
        case let text where text.hasPrefix("#x"):
            return scalar(UInt32(text.dropFirst(2), radix: 16))
        case let text where text.hasPrefix("#"): return scalar(UInt32(text.dropFirst()))
        default: return []
        }
    }

    private static func scalar(_ value: UInt32?) -> [UInt8] {
        value.flatMap(Unicode.Scalar.init).map { Array(String(Character($0)).utf8) } ?? []
    }
}

/// Where formulas stand. Elements by name in every namespace that has formulas, attributes on any element: wider than
/// the places the edit knows, so that a place it forgot is still looked at. `x14:formula1` and the like only wrap an
/// `xm:f`. `hyperlink/@location` is no formula, but reads as one and may be a name.
enum L2Places {
    static let texts: [XMLName] = {
        let namespaces: [XMLNamespace] = [
            .spreadsheetML, .chart, .chart2012, .chartEx, .excel2006, .vmlExcel, .spreadsheetDrawing,
        ]
        let names = [
            "f", "formula", "formula1", "formula2", "definedName", "calculatedColumnFormula", "totalsRowFormula",
            "FmlaMacro", "FmlaLink", "FmlaRange", "FmlaGroup", "FmlaPict", "FmlaTxbx",
        ]
        // `c15:sqref`: the module only holds its number, so here it must be the one it was
        return namespaces.flatMap { namespace in names.map { XMLName(namespace, $0) } } + [XMLName(.chart2012, "sqref")]
    }()

    static let attributes: [XMLName] = [
        "macro", "textlink", "link", "linkedCell", "listFillRange", "formula", "fmlaLink", "fmlaRange", "fmlaGroup",
        "fmlaTxbx", "fmlaMacro", "fmlaPict", "location",
    ].map { XMLName(nil, $0) }

    /// The places in the ids of one vocabulary, which must hold both lists.
    struct Lookup: Sendable {
        private let texts: Set<XMLNameID>
        let attributes: [XMLNameID]

        init(_ vocabulary: XMLVocabulary) {
            texts = Set(L2Places.texts.compactMap(vocabulary.id(of:)))
            attributes = L2Places.attributes.compactMap(vocabulary.id(of:))
        }

        func isText(_ name: XMLNameID?) -> Bool { name.map(texts.contains) ?? false }

        func hasFormula(_ element: borrowing XMLStartElement) -> Bool {
            guard element.attributeCount > 0 else { return false }
            for name in attributes where element.hasAttribute(name) { return true }
            return false
        }
    }

    /// The start tag of the copy with the numbers of the source; nil: nothing changes. `attributes` is scratch.
    static func translated(
        tag bytes: UnsafeBufferPointer<UInt8>, _ targets: LinkTargets, _ attributes: inout [L2Attribute]
    ) -> [UInt8]? {
        guard bytes.contains(where: { $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "&") }),
            L2Tag.scan(bytes, into: &attributes)
        else { return nil }
        var result: [UInt8]?
        var taken = 0
        for attribute in attributes where !attribute.hasPrefix {
            let name = bytes[attribute.name]
            guard Self.attributes.contains(where: { name.elementsEqual($0.localName.utf8) }),
                let value = targets.translated(UnsafeBufferPointer(rebasing: bytes[attribute.value]))
            else { continue }
            result = (result ?? []) + bytes[taken..<attribute.value.lowerBound] + value
            taken = attribute.value.upperBound
        }
        result?.append(contentsOf: bytes[taken...])
        return result
    }
}

/// The words and the link numbers of a formula. A number is `[digits]` in front of `!` or of a sheet and `!`, inside
/// quotes too, but not in a text constant and not as the column of a table. A word is what may call a name of this
/// book: no title of a sheet, no name of another book, no column; of a text constant every word (`INDIRECT("Name")`).
enum L2Formula {
    /// Ranges are of `bytes`; that of a number holds its digits. One pass; a quote or a bracket that nothing closes
    /// ends it: Excel reads no such formula.
    static func scan(
        _ bytes: UnsafeBufferPointer<UInt8>, word: (Range<Int>) -> Void, number: (UInt32, Range<Int>) -> Void
    ) {
        /// After the `!` at `bang`: a name of another book is no word.
        func past(_ bang: Int, _ link: (value: UInt32?, digits: Range<Int>)?) -> Int {
            guard let link else { return bang + 1 }
            if let value = link.value { number(value, link.digits) }
            // `[0]` is this book
            let isOwn = link.digits.count == 1 && bytes[link.digits.lowerBound] == UInt8(ascii: "0")
            return isOwn ? bang + 1 : wordEnd(bytes, from: bang + 1)
        }
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\""):
                guard let close = closingQuote(bytes, of: index) else { return }
                words(bytes, in: (index + 1)..<close, word)
                index = close + 1
            case UInt8(ascii: "'"):
                guard let close = closingQuote(bytes, of: index) else { return }
                if close + 1 < bytes.count, bytes[close + 1] == UInt8(ascii: "!") {
                    index = past(close + 1, link(bytes, at: index + 1))
                } else {
                    index = close + 1
                }
            case UInt8(ascii: "#"):
                // an error value; its `!` is no sheet's
                index += 1
                guard index < bytes.count, bytes[index] &- 65 < 26 else { continue }
                var end = index
                while end < bytes.count,
                    bytes[end] &- 65 < 26 || bytes[end] &- 48 < 10 || bytes[end] == UInt8(ascii: "_")
                        || bytes[end] == UInt8(ascii: "/")
                { end += 1 }
                if end < bytes.count, bytes[end] == UInt8(ascii: "!") || bytes[end] == UInt8(ascii: "?") {
                    index = end + 1
                } else if end == bytes.count || separator(bytes, at: end) > 0 {
                    index = end
                }
            case UInt8(ascii: "["):
                let isColumn =
                    index > 0 && (bytes[index - 1] == UInt8(ascii: "]") || !endsSeparator(bytes, before: index))
                if !isColumn, let link = link(bytes, at: index),
                    let bang = bang(bytes, from: link.digits.upperBound + 1)
                {
                    index = past(bang, link)
                } else {
                    guard let close = closingBracket(bytes, of: index) else { return }
                    index = close + 1
                }
            default:
                let gap = separator(bytes, at: index)
                if gap > 0 {
                    index += gap
                } else if let bang = bang(bytes, from: index) {
                    // two sheets, or a range from a name to a cell: `Name:Sheet!B5`
                    let first = wordEnd(bytes, from: index)
                    if bytes[first] == UInt8(ascii: ":") { word(index..<first) }
                    index = bang + 1
                } else {
                    let end = wordEnd(bytes, from: index)
                    word(index..<end)
                    index = end
                }
            }
        }
    }

    /// Every run between separators: a text constant, the source of a macro or a query.
    static func words(_ bytes: UnsafeBufferPointer<UInt8>, in range: Range<Int>, _ word: (Range<Int>) -> Void) {
        var index = range.lowerBound
        while index < range.upperBound {
            let gap = separator(bytes, at: index)
            if gap > 0 {
                index += gap
                continue
            }
            let start = index
            while index < range.upperBound, separator(bytes, at: index) == 0 { index += 1 }
            word(start..<index)
        }
    }

    /// `[digits]` at `start`. The value is nil past `UInt32`: no link has such a number.
    private static func link(
        _ bytes: UnsafeBufferPointer<UInt8>, at start: Int
    ) -> (value: UInt32?, digits: Range<Int>)? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "[") else { return nil }
        var end = start + 1
        var value: UInt64 = 0
        while end < bytes.count, bytes[end] &- 48 < 10 {
            value = min(value * 10 + UInt64(bytes[end] - 48), 1 << 32)
            end += 1
        }
        guard end > start + 1, end < bytes.count, bytes[end] == UInt8(ascii: "]") else { return nil }
        return (UInt32(exactly: value), (start + 1)..<end)
    }

    /// The `!` after nothing, `Sheet`, `Sheet:Sheet` or a title in quotes at `start`.
    private static func bang(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var end = start
        if start < bytes.count, bytes[start] == UInt8(ascii: "'") {
            guard let close = closingQuote(bytes, of: start) else { return nil }
            end = close + 1
        } else {
            end = wordEnd(bytes, from: start)
            if end > start, end < bytes.count, bytes[end] == UInt8(ascii: ":") {
                let second = wordEnd(bytes, from: end + 1)
                if second > end + 1 { end = second }
            }
        }
        return end < bytes.count && bytes[end] == UInt8(ascii: "!") ? end : nil
    }

    /// The quote that closes the one at `open`; two in a row are one of the text.
    private static func closingQuote(_ bytes: UnsafeBufferPointer<UInt8>, of open: Int) -> Int? {
        let quote = bytes[open]
        var index = open + 1
        while index < bytes.count {
            if bytes[index] == quote {
                guard index + 1 < bytes.count, bytes[index + 1] == quote else { return index }
                index += 1
            }
            index += 1
        }
        return nil
    }

    /// In a reference to a table `'` keeps the next character from being one of the grammar.
    private static func closingBracket(_ bytes: UnsafeBufferPointer<UInt8>, of open: Int) -> Int? {
        var depth = 0
        var index = open
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "'"): index += 1
            case UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
            index += 1
        }
        return nil
    }

    private static func wordEnd(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var end = start
        while end < bytes.count, separator(bytes, at: end) == 0 { end += 1 }
        return end
    }

    /// The length of the separator at `index`; 0: a byte of a word. Of the blanks of Unicode only those people type
    /// or paste: no-break ones, U+2000 to U+200A and U+3000. Another one hides a name here and not from the module.
    private static func separator(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int {
        let byte = bytes[index]
        if byte < 0x80 { return separators[Int(byte)] ? 1 : 0 }
        guard byte == 0xC2 || byte == 0xE2 || byte == 0xE3, index + 1 < bytes.count else { return 0 }
        if byte == 0xC2 { return bytes[index + 1] == 0xA0 ? 2 : 0 }
        guard index + 2 < bytes.count, bytes[index + 1] == 0x80 else { return 0 }
        let last = bytes[index + 2]
        return byte == 0xE2 ? (0x80...0x8A ~= last || last == 0xAF ? 3 : 0) : (last == 0x80 ? 3 : 0)
    }

    private static func endsSeparator(_ bytes: UnsafeBufferPointer<UInt8>, before index: Int) -> Bool {
        (1...3).contains { index >= $0 && separator(bytes, at: index - $0) == $0 }
    }

    private static let separators: [Bool] = {
        var table = [Bool](repeating: false, count: 128)
        for byte in 0...32 { table[byte] = byte >= 28 || 9...13 ~= byte }
        for byte in "()[]{}!'\":;,+-*/^&=<>%@#$|~`".utf8 { table[Int(byte)] = true }
        return table
    }()
}

/// Functions that take an address from elsewhere, so that no formula says which name it calls.
struct L2Calls: OptionSet, Sendable {
    let rawValue: UInt8
    /// `INDIRECT` or `EVALUATE` of anything but one text constant: any name.
    static let indirect = L2Calls(rawValue: 1)
    /// `HYPERLINK` of the same: a name that is the text of a cell.
    static let address = L2Calls(rawValue: 2)
    /// A query reads the list of all names.
    static let list = L2Calls(rawValue: 4)
}

extension L2Formula {
    private static let addressFunctions: [(name: StaticString, calls: L2Calls)] = [
        ("indirect", .indirect), ("evaluate", .indirect), ("textref", .indirect), ("hyperlink", .address),
    ]
    /// Of Excel 4.0: they take a formula, a name or a macro as a text, or give the list of names. By length.
    private static let macroFunctions: [Int: [StaticString]] = {
        let names: [StaticString] = [
            "run", "goto", "names", "select", "on.key", "formula", "on.time", "on.data", "get.def", "on.entry",
            "set.name", "get.name", "on.sheet", "on.recalc", "on.window", "list.names", "apply.names", "define.name",
            "delete.name", "consolidate", "formula.fill", "formula.goto", "formula.array", "on.doubleclick",
            "assign.to.tool", "formula.convert", "formula.replace", "assign.to.object",
        ]
        return Dictionary(grouping: names, by: \.utf8CodeUnitCount)
    }()

    /// The call of the function whose name is at `word`, if its address is computed. `readsMacros`: also of the
    /// functions of macros, which stand in formulas only.
    static func computedCall(
        _ bytes: UnsafeBufferPointer<UInt8>, _ word: Range<Int>, readsMacros: Bool
    ) -> L2Calls {
        var open = word.upperBound
        // most words are no functions
        if open < bytes.count, bytes[open] != UInt8(ascii: "(") { open = past(blanks: bytes, from: open) }
        let isCall = open < bytes.count && bytes[open] == UInt8(ascii: "(")
        guard isCall || bytes[word.lowerBound] == UInt8(ascii: "_") else { return [] }
        let (function, isValue) = withoutPrefixes(bytes, word)
        if let known = addressFunctions.first(where: { equals(bytes, function, $0.name) }) {
            // `_xleta.INDIRECT` is handed on as a value, with no address to look at
            guard isCall else { return isValue ? known.calls : [] }
            return constantEnd(bytes, after: open) == nil ? known.calls : []
        }
        guard readsMacros, open == word.upperBound, isCall,
            macroFunctions[function.count]?.contains(where: { equals(bytes, function, $0) }) == true
        else { return [] }
        return constantEnd(bytes, after: open).map { bytes[$0] == UInt8(ascii: ")") } == true ? [] : .indirect
    }

    /// Of a whole body.
    static func computedCalls(_ body: String) -> L2Calls {
        var calls: L2Calls = []
        var body = body
        body.withUTF8 { bytes in
            scan(
                bytes, word: { calls.formUnion(computedCall(bytes, $0, readsMacros: true)) }, number: { _, _ in })
        }
        return calls
    }

    /// `GET.CELL(`, `EVALUATE(`: a name with one is a macro.
    static func callsMacroFunction(_ body: String) -> Bool {
        guard body.utf8.contains(UInt8(ascii: "(")) else { return false }
        var isFound = false
        var body = body
        body.withUTF8 { bytes in
            scan(
                bytes,
                word: { word in
                    guard word.upperBound < bytes.count, bytes[word.upperBound] == UInt8(ascii: "(") else { return }
                    let function = withoutPrefixes(bytes, word).function
                    let get = function.lowerBound..<min(function.lowerBound + 4, function.upperBound)
                    let isGet =
                        function.count > 4 && equals(bytes, get, "get.")
                        && bytes[get.upperBound..<function.upperBound].allSatisfy {
                            $0 | 0x20 &- 97 < 26 || $0 == UInt8(ascii: ".")
                        }
                    if isGet || equals(bytes, function, "evaluate") { isFound = true }
                }, number: { _, _ in })
        }
        return isFound
    }

    /// The name of a function without `_xlfn.`, `_xlws.` and the like; `isValue`: the last of them was `_xleta.`.
    private static func withoutPrefixes(
        _ bytes: UnsafeBufferPointer<UInt8>, _ word: Range<Int>
    ) -> (function: Range<Int>, isValue: Bool) {
        var start = word.lowerBound
        var isValue = false
        while start + 3 < word.upperBound, bytes[start] == UInt8(ascii: "_"), bytes[start + 1] | 0x20 == 0x78,
            bytes[start + 2] | 0x20 == 0x6C
        {
            var end = start + 3
            while end < word.upperBound, end - start < 11, bytes[end] | 0x20 &- 97 < 26 { end += 1 }
            guard end < word.upperBound, bytes[end] == UInt8(ascii: ".") else { break }
            isValue = end - start == 6 && equals(bytes, (start + 3)..<end, "eta")
            start = end + 1
        }
        return (start..<word.upperBound, isValue)
    }

    /// Where the `,` or `)` after the one text constant behind the bracket is; nil: there is something else.
    private static func constantEnd(_ bytes: UnsafeBufferPointer<UInt8>, after open: Int) -> Int? {
        var index = past(blanks: bytes, from: open + 1)
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\""), let close = closingQuote(bytes, of: index) else {
            return nil
        }
        index = past(blanks: bytes, from: close + 1)
        let isWhole = index < bytes.count && (bytes[index] == UInt8(ascii: ",") || bytes[index] == UInt8(ascii: ")"))
        return isWhole ? index : nil
    }

    private static func equals(
        _ bytes: UnsafeBufferPointer<UInt8>, _ word: Range<Int>, _ name: StaticString
    ) -> Bool {
        word.count == name.utf8CodeUnitCount
            && name.withUTF8Buffer { name in word.allSatisfy { bytes[$0] | 0x20 == name[$0 - word.lowerBound] } }
    }

    /// Every blank of Unicode counts, or a constant behind one would look computed.
    private static func past(blanks bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var index = start
        while index < bytes.count {
            if 9...13 ~= bytes[index] || 28...32 ~= bytes[index] {
                index += 1
            } else if bytes[index] == 0xC2, index + 1 < bytes.count, [0x85, 0xA0].contains(bytes[index + 1]) {
                index += 2
            } else if 0xE1...0xE3 ~= bytes[index], index + 2 < bytes.count,
                String(decoding: bytes[index..<(index + 3)], as: UTF8.self).unicodeScalars.first?.properties
                    .isWhitespace == true
            {
                index += 3
            } else {
                break
            }
        }
        return index
    }
}

/// How L2 folds a name: without case, with the accents joined (NFC), as Excel takes `й` for `й` written as two marks.
enum L2Fold {
    static func of(_ text: String) -> String {
        joined(caseless(text))
    }

    /// For the text of a binary part: as it is and joined, as noise behind a name may look like an accent.
    static func ofBinary(_ text: String) -> String {
        let apart = caseless(text)
        let joined = joined(apart)
        return apart.utf8.elementsEqual(joined.utf8) ? apart : apart + "\0" + joined
    }

    /// Lower case alone tells `ß` from `SS` and `ς` from `σ`: the way goes through the capitals, and `ẞ`, a capital
    /// already, is made small first. `İ` is taken for `i`, with the dot that is left over: Excel tells them apart, but
    /// whoever removes names may not.
    private static func caseless(_ text: String) -> String {
        let small = text.lowercased()
        guard small.utf8.contains(where: { $0 >= 0x80 }) else { return small }
        let folded = small.uppercased().lowercased()
        guard folded.utf8.contains(0xCC) else { return folded }
        // by bytes: as a character, `i` with a dot and one more accent would be another letter
        return String(decoding: withoutDots(Array(folded.utf8)), as: UTF8.self)
    }

    /// U+0307 behind `i` is left out. By hand: `replacing` of the library costs hundreds of steps a byte, and the
    /// compiled code of a project is all noise.
    private static func withoutDots(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            out.append(bytes[index])
            let hasDot = index + 2 < bytes.count && bytes[index + 1] == 0xCC && bytes[index + 2] == 0x87
            index += bytes[index] == 0x69 && hasDot ? 3 : 1
        }
        return out
    }

    /// Nothing is joined below U+0300, whose first byte is 0xCC.
    private static func joined(_ text: String) -> String {
        text.utf8.contains { $0 >= 0xCC } ? text.precomposedStringWithCanonicalMapping : text
    }
}

/// The names a plan removes, by a hash of their text by `L2Fold`: 8 bytes a name. Two texts with
/// one hash could only refuse a copy, never let one pass.
struct RemovedNames: Sendable {
    private var hashes: Set<UInt64> = []

    /// Names of the copy that lead to a computed address: who mentions one makes the call.
    private var callers: [UInt64: L2Calls] = [:]

    init(_ hashes: some Sequence<UInt64>, callers: [UInt64: L2Calls] = [:]) {
        self.hashes = Set(hashes)
        self.callers = callers
    }

    /// For the body of a name: whether that name is in use is not known there.
    var withoutCallers: RemovedNames {
        var names = self
        names.callers = [:]
        return names
    }

    var isEmpty: Bool { hashes.isEmpty }

    /// Which of them were found, by hash, as many as `limit`: what is kept does not grow with the mentions. The write
    /// asks for one, which is enough to refuse; `xlopt validate` names them.
    struct Found: Sendable, Equatable {
        let limit: Int
        private(set) var hashes: Set<UInt64> = []
        /// Functions with a computed address on the way.
        var calls: L2Calls = []

        init(limit: Int = 1) {
            self.limit = limit
        }

        var isEmpty: Bool { hashes.isEmpty }
        var isFull: Bool { hashes.count >= limit }

        mutating func add(_ hash: UInt64) {
            if !isFull { hashes.insert(hash) }
        }
    }

    /// Adds those a formula of the copy calls, and the functions with a computed address. `readsMacros`: see
    /// `L2Formula.computedCall`.
    func find(calledIn formula: UnsafeBufferPointer<UInt8>, _ found: inout Found, readsMacros: Bool = false) {
        L2Formula.scan(
            formula,
            word: { word in
                add(formula, word, to: &found)
                found.calls.formUnion(L2Formula.computedCall(formula, word, readsMacros: readsMacros))
            }, number: { _, _ in })
    }

    /// Adds the one whose text this is.
    func find(named text: String, _ found: inout Found) {
        add(Self.hash(of: text), to: &found)
    }

    /// Adds those the text of a cell may lead a `HYPERLINK` to: the whole of it, with a sheet or without, or any word
    /// after `#`.
    func find(inCell text: String, _ found: inout Found) {
        if let mark = text.firstIndex(of: "#") { find(mentionedIn: String(text[text.index(after: mark)...]), &found) }
        let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = whole.lastIndex(of: "!").map { whole[whole.index(after: $0)...] } ?? whole[...]
        guard !name.isEmpty, name.utf8.count <= 4 * 255 else { return }
        // the title of a column has a blank or a dash where the name has "_"
        for name in [String(name), String(name.map { $0 == " " || $0 == "-" ? "_" : $0 })] {
            find(named: name, &found)
        }
    }

    /// Adds those that are words of a binary part, in single bytes or in UTF-16 from either offset.
    func find(inBinary bytes: [UInt8], _ found: inout Found) {
        var readings = [String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0 < 32 ? 32 : $0) }))]
        for start in 0...1 {
            let units = stride(from: start, to: bytes.count - 1, by: 2).map {
                max(UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8, 32)
            }
            readings.append(String(decoding: units, as: UTF16.self))
        }
        for reading in readings { find(mentionedIn: reading, &found) }
    }

    /// Adds those that are words of a macro or a query.
    func find(mentionedIn text: String, _ found: inout Found) {
        var text = text
        text.withUTF8 { bytes in L2Formula.words(bytes, in: bytes.indices) { add(bytes, $0, to: &found) } }
    }

    private func add(_ bytes: UnsafeBufferPointer<UInt8>, _ word: Range<Int>, to found: inout Found) {
        guard !found.isFull else { return }
        add(Self.hash(UnsafeBufferPointer(rebasing: bytes[word])), to: &found)
    }

    private func add(_ hash: UInt64, to found: inout Found) {
        if hashes.contains(hash) { found.add(hash) }
        if !callers.isEmpty, let calls = callers[hash] { found.calls.formUnion(calls) }
    }

    /// Whether a formula of the copy calls one of them.
    func areCalled(in formula: UnsafeBufferPointer<UInt8>) -> Bool {
        var found = Found()
        find(calledIn: formula, &found)
        return !found.isEmpty
    }

    /// Whether one of them is a word of a macro or a query.
    func areMentioned(in text: String) -> Bool {
        var found = Found()
        find(mentionedIn: text, &found)
        return !found.isEmpty
    }

    static func hash(of name: String) -> UInt64 {
        var name = name
        return name.withUTF8 { hash($0) }
    }

    /// FNV-1a of `L2Fold`. ASCII and Russian letters are folded byte by byte.
    static func hash(_ word: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var hash = seed
        var index = 0
        while index < word.count {
            let byte = word[index]
            if byte < 0x80 {
                add(byte &- 65 < 26 ? byte | 0x20 : byte, to: &hash)
                index += 1
            } else if byte == 0xD0 || byte == 0xD1, index + 1 < word.count {
                // U+0400…U+047F; capitals are U+0400…U+042F and, from U+0460 on, others that are left to `lowercased`
                let second = word[index + 1]
                switch (byte, second) {
                case (0xD0, 0x80..<0x90): add(0xD1, second + 0x10, to: &hash)
                case (0xD0, 0x90..<0xA0): add(0xD0, second + 0x20, to: &hash)
                case (0xD0, 0xA0..<0xB0): add(0xD1, second - 0x20, to: &hash)
                case (0xD0, _), (0xD1, ..<0xA0): add(byte, second, to: &hash)
                default: return general(word)
                }
                index += 2
            } else {
                return general(word)
            }
        }
        return hash
    }

    private static let seed: UInt64 = 0xCBF2_9CE4_8422_2325

    private static func add(_ byte: UInt8, to hash: inout UInt64) {
        hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3
    }

    private static func add(_ first: UInt8, _ second: UInt8, to hash: inout UInt64) {
        add(first, to: &hash)
        add(second, to: &hash)
    }

    private static func general(_ word: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var hash = seed
        for byte in L2Fold.of(String(decoding: word, as: UTF8.self)).utf8 { add(byte, to: &hash) }
        return hash
    }
}
