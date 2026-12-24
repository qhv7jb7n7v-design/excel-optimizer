// What a defined name is made of (techcard NAME-001, 1 and 2.1): the key names are compared by, the words a body
// mentions, its link numbers and its kind. Words and kinds follow `Tools/name001_measure.py`.

import Foundation

/// The key two names are compared by, wider than Excel may be, so that a doubt keeps a name: `ß` = `ss`,
/// `İ` = `ı` = `i`, `ς` = `σ`, a letter with its accent apart is the same letter (`fold` of the reference).
package enum NameKey {
    package static func of(_ text: String) -> [UInt8] {
        var key: [UInt8] = []
        var text = text
        text.withUTF8 { append($0, to: &key) }
        return key
    }

    /// Appends the key of the UTF-8 text `word`. ASCII and Cyrillic go byte by byte, anything else through `general`.
    package static func append(_ word: UnsafeBufferPointer<UInt8>, to out: inout [UInt8]) {
        let start = out.count
        var i = 0
        while i < word.count {
            let byte = word[i]
            if byte < 0x80 {
                out.append(byte &- 65 < 26 ? byte | 0x20 : byte)
                i += 1
                continue
            }
            // U+0400…U+052F: the lead bytes D0…D4
            if byte >= 0xD0, byte <= 0xD4, i + 1 < word.count {
                let scalar = Int(byte & 0x1F) << 6 | Int(word[i + 1] & 0x3F)
                let index = scalar - firstTabled
                if index >= 0, index < table.count, table[index] != 0 {
                    out.append(UInt8(table[index] >> 8))
                    out.append(UInt8(table[index] & 0xFF))
                    i += 2
                    continue
                }
            }
            out.removeSubrange(start...)
            out.append(contentsOf: general(String(decoding: word, as: UTF8.self)).utf8)
            return
        }
    }

    private static let firstTabled = 0x400

    /// The keys of U+0400…U+052F as two UTF-8 bytes, taken from `general`; 0: the key has another length.
    private static let table: [UInt16] = (firstTabled..<0x530).map { value in
        guard let scalar = Unicode.Scalar(value) else { return 0 }
        let key = Array(general(String(scalar)).utf8)
        return key.count == 2 ? UInt16(key[0]) << 8 | UInt16(key[1]) : 0
    }

    /// The keys of a text that is not made of words, as read from a binary part: as it is and with its accents joined.
    /// What stands behind a name there may be noise that looks like an accent.
    package static func ofBinary(_ text: String) -> [UInt8] {
        let apart = general(text, joined: false)
        let joined = Self.joined(apart)
        return apart.utf8.elementsEqual(joined.utf8) ? Array(joined.utf8) : Array(apart.utf8) + [0] + joined.utf8
    }

    /// Lower, upper, lower, then `i` + U+0307 (the lower form of `İ`) is `i`; `joined`: in the form NFC.
    package static func general(_ text: String, joined: Bool = true) -> String {
        let folded = text.lowercased().uppercased().lowercased()
        guard folded.utf8.contains(where: { $0 >= 0x80 }) else { return folded }
        var result = String.UnicodeScalarView()
        var afterI = false
        for scalar in folded.unicodeScalars {
            if !(afterI && scalar == "\u{307}") { result.append(scalar) }
            afterI = scalar == "i"
        }
        return joined ? Self.joined(String(result)) : String(result)
    }

    /// Below U+0300, whose first byte is 0xCC, there is nothing to join.
    private static func joined(_ folded: String) -> String {
        folded.utf8.contains { $0 >= 0xCC } ? folded.precomposedStringWithCanonicalMapping : folded
    }
}

/// The body of one defined name, read once. Nothing of the text is kept.
package struct NameBody: Equatable, Sendable {
    /// The first of these that applies (`body_kind` of the reference).
    package enum Kind: UInt8, Sendable {
        /// A macro of Excel 4.0 or of VBA: by the attributes of the name or a `GET.*`, `EVALUATE` call.
        case macro
        case empty
        /// `[N]` of another book in front of a sheet or a name.
        case external
        /// Only `#REF!`, with a sheet or without.
        case refError
        /// `#REF!` inside an expression.
        case partRefError
        case ordinary
    }

    /// How often `[number]` stands where it is renumbered: in front of a sheet or a name, not in a string.
    package struct Number: Equatable, Sendable {
        package var number: UInt32
        package var count: Int
    }

    package var kind: Kind
    /// The books the body refers to (`[N]!`, `[N]Sheet!`, `'[N]Sheet'!`, N ≠ 0), sorted.
    package var links: [UInt32]
    /// Every `[N]` of the body, also in strings and in columns of tables: each holds its link. Sorted.
    package var brackets: [UInt32]
    /// The part of `brackets` that moves when links before them are removed, sorted by number.
    package var numbers: [Number]

    /// - Parameter isMacro: `function`, `vbProcedure` or `xlm` of the name is set.
    package init(_ body: String, isMacro: Bool = false) {
        var body = body
        var brackets: Set<UInt32> = []
        let links = body.withUTF8 { bytes in
            if bytes.contains(UInt8(ascii: "[")) { brackets = Self.anyBrackets(bytes) }
            return Self.links(bytes)
        }
        self.links = links.sorted()
        self.brackets = brackets.union(links).sorted()
        numbers = brackets.isEmpty ? [] : Self.renumbered(body)
        kind = Self.kind(of: body, isMacro: isMacro, hasLinks: !links.isEmpty)
    }

    /// `kind` alone: what the table of names keeps, without collecting the numbers.
    package static func kind(of body: String, isMacro: Bool = false) -> Kind {
        var body = body
        let hasLinks = body.withUTF8 { !links($0).isEmpty }
        return kind(of: body, isMacro: isMacro, hasLinks: hasLinks)
    }

    private static func links(_ bytes: UnsafeBufferPointer<UInt8>) -> Set<UInt32> {
        var links: Set<UInt32> = []
        if bytes.contains(UInt8(ascii: "[")) { scan(bytes, word: { _ in }, link: { links.insert($0) }) }
        return links
    }

    private static func kind(of body: String, isMacro: Bool, hasLinks: Bool) -> Kind {
        if isMacro || callsXLM(body) { return .macro }
        if trimmed(body).isEmpty { return .empty }
        if hasLinks { return .external }
        if body.utf8.contains(UInt8(ascii: "#")) {
            if isOnlyRefError(body) { return .refError }
            if holdsRefError(body) { return .partRefError }
        }
        return .ordinary
    }

    /// `#REF!` anywhere, in upper case, by bytes: the search of the library takes hundreds of steps for a byte.
    ///
    /// `whole`: only as characters of their own, as `String.contains` finds it: not with an accent on the `!`.
    package static func holdsRefError(_ text: String, whole: Bool = false) -> Bool {
        var copy = text
        // nil: there is one that stands at a byte of another alphabet
        let found: Bool? = copy.withUTF8 { bytes in
            var isDoubtful = false
            var index = 4
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "!"), bytes[index - 1] == UInt8(ascii: "F"),
                    bytes[index - 2] == UInt8(ascii: "E"), bytes[index - 3] == UInt8(ascii: "R"),
                    bytes[index - 4] == UInt8(ascii: "#")
                {
                    let isApart =
                        (index == 4 || bytes[index - 5] < 0x80) && (index + 1 == bytes.count || bytes[index + 1] < 0x80)
                    if isApart || !whole { return true }
                    isDoubtful = true
                }
                index += 1
            }
            return isDoubtful ? nil : false
        }
        return found ?? text.contains("#REF!")
    }

    /// The group of the list the user ticks.
    package static func listing(_ kind: Kind, isHidden: Bool) -> NameGroup {
        switch kind {
        case .refError, .partRefError: .broken
        case .external: .external
        case .macro, .empty, .ordinary: isHidden ? .hidden : .ordinary
        }
    }

    /// The words of a formula that can be names: of the names themselves, after `Sheet!` of this book and inside
    /// strings. Sheet titles, error values and names of other books are none.
    ///
    /// `isKnown` is asked about the text between the brackets of a column; true: its words are not visited. `isDone`
    /// gets it after they were. The formulas of a table repeat a few headings in every row.
    package static func words(
        of body: String,
        isKnown: (UnsafeBufferPointer<UInt8>) -> Bool = { _ in false },
        isDone: (UnsafeBufferPointer<UInt8>) -> Void = { _ in },
        _ visit: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        var body = body
        body.withUTF8 { scan($0, word: visit, link: { _ in }, isKnown: isKnown, isDone: isDone) }
    }

    /// Every run of bytes between separators, quotes not told apart: for a text that is not read as a formula.
    package static func plainWords(of bytes: UnsafeBufferPointer<UInt8>, _ visit: (UnsafeBufferPointer<UInt8>) -> Void)
    {
        var i = 0
        while i < bytes.count {
            let end = wordEnd(bytes, from: i)
            if end > i {
                visit(UnsafeBufferPointer(rebasing: bytes[i..<end]))
                i = end
            } else {
                i += separator(bytes, at: i)
            }
        }
    }

    /// Whether `name` reads as one word; a search by words never finds another one.
    package static func isOneWord(_ name: String) -> Bool {
        var name = name
        return name.withUTF8 { !$0.isEmpty && wordEnd($0, from: 0) == $0.count }
    }

    /// `GET.*(` or `EVALUATE(`, with `_xlfn.` or without, any blank before the bracket, also inside a string: that
    /// blocks more than it must, never less.
    package static func callsXLM(_ body: String) -> Bool {
        var text = body
        guard text.withUTF8({ holds($0, "get.") || holds($0, "evaluate") }) else { return false }
        return body.range(
            of: #"(?<![\w.])(?:_xl[a-z]*\.)*(?:GET\.[A-Z.]+|EVALUATE)[\s\x0B\x1C-\x1F\x85]*\("#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Whether it may call a function that takes an address as a text: a cheap test before the calls are read.
    package static func mayCallAddress(_ body: String) -> Bool {
        var body = body
        return body.withUTF8 { $0.contains(UInt8(ascii: "(")) || holds($0, "_xleta.") }
    }

    /// The keys of the sheets of this book that stand in front of `!`, in formulas; both ends of `First:Last!`.
    package static func sheets(of body: String) -> Set<[UInt8]> {
        var body = body
        var keys: Set<[UInt8]> = []
        body.withUTF8 { bytes in
            scan(
                bytes, word: { _ in }, link: { _ in },
                sheet: { title in
                    // `''` is one quote; no title holds ":"
                    let title = String(decoding: title, as: UTF8.self).replacing("''", with: "'")
                    for part in title.split(separator: ":") { keys.insert(NameKey.of(String(part))) }
                })
        }
        return keys
    }

    /// Whether `bytes` hold `word`, a lower case ASCII text, without regard to case.
    private static func holds(_ bytes: UnsafeBufferPointer<UInt8>, _ word: StaticString) -> Bool {
        let count = word.utf8CodeUnitCount
        guard bytes.count >= count else { return false }
        return word.withUTF8Buffer { wanted in
            // plain loops: this runs over every byte of every name, and a debug build pays for each closure
            let first = wanted[0]
            let end = bytes.count - count
            var start = 0
            while start <= end {
                if folded(bytes[start]) == first {
                    var matched = 1
                    while matched < count, folded(bytes[start + matched]) == wanted[matched] { matched += 1 }
                    if matched == count { return true }
                }
                start += 1
            }
            return false
        }
    }

    private static func folded(_ byte: UInt8) -> UInt8 { byte &- 65 < 26 ? byte | 0x20 : byte }

    // MARK: kinds

    private static func trimmed(_ body: String) -> Substring.UnicodeScalarView {
        var scalars = Substring(body).unicodeScalars
        while let first = scalars.first, isSpace(first) { scalars.removeFirst() }
        while let last = scalars.last, isSpace(last) { scalars.removeLast() }
        return scalars
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 9...13, 28...32, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: true
        default: false
        }
    }

    /// `#REF!`, `Sheet!#REF!` or `'Sheet 1'!#REF!` and nothing else.
    private static func isOnlyRefError(_ body: String) -> Bool {
        let text = Array(String(Substring(trimmed(body))).utf8)
        let error = Array("#REF!".utf8)
        guard text.count >= error.count, text.suffix(error.count).elementsEqual(error) else { return false }
        var sheet = text.dropLast(error.count)
        guard let bang = sheet.popLast() else { return true }
        guard bang == UInt8(ascii: "!") else { return false }
        let quote = UInt8(ascii: "'")
        if sheet.first != quote { return !sheet.contains(quote) && !sheet.contains(UInt8(ascii: "!")) }
        guard sheet.count >= 2, sheet.last == quote else { return false }
        var run = 0
        for byte in sheet.dropFirst().dropLast() {
            if byte == quote {
                run += 1
            } else {
                if run % 2 == 1 { return false }
                run = 0
            }
        }
        return run % 2 == 0
    }

    // MARK: link numbers

    /// `[` and one to five digits and `]`, anywhere.
    private static func anyBrackets(_ bytes: UnsafeBufferPointer<UInt8>) -> Set<UInt32> {
        var found: Set<UInt32> = []
        for i in bytes.indices where bytes[i] == UInt8(ascii: "[") {
            if let index = bracket(bytes, at: i), index.end - i <= 7 { found.insert(index.number) }
        }
        return found
    }

    private static func renumbered(_ body: String) -> [Number] {
        let bytes = Array(body.utf8)
        var counts: [UInt32: Int] = [:]
        for token in FormulaLexer.tokens(of: body) where token.kind == .externalIndex {
            let digits = String(decoding: bytes[token.range], as: UTF8.self)
            if let number = UInt32(digits), number != 0 { counts[number, default: 0] += 1 }
        }
        return counts.sorted { $0.key < $1.key }.map { Number(number: $0.key, count: $0.value) }
    }

    /// `[digits]` at `i`; `end` is past the `]`. A number too large is the largest.
    private static func bracket(
        _ bytes: UnsafeBufferPointer<UInt8>, at i: Int
    ) -> (number: UInt32, isZero: Bool, end: Int)? {
        guard i < bytes.count, bytes[i] == UInt8(ascii: "[") else { return nil }
        var j = i + 1
        var number: UInt64 = 0
        while j < bytes.count, bytes[j] &- 48 < 10 {
            number = min(number * 10 + UInt64(bytes[j] - 48), UInt64(UInt32.max))
            j += 1
        }
        guard j > i + 1, j < bytes.count, bytes[j] == UInt8(ascii: "]") else { return nil }
        // the reference tells the book itself by the text "0"
        return (UInt32(number), j == i + 2 && bytes[i + 1] == UInt8(ascii: "0"), j + 1)
    }

    // MARK: the scan (`TOK` of the reference)

    /// Words and book numbers of a formula. Linear: a run of bytes is read at most twice.
    private static func scan(
        _ bytes: UnsafeBufferPointer<UInt8>, word: (UnsafeBufferPointer<UInt8>) -> Void, link: (UInt32) -> Void,
        sheet: (UnsafeBufferPointer<UInt8>) -> Void = { _ in },
        isKnown: (UnsafeBufferPointer<UInt8>) -> Bool = { _ in false },
        isDone: (UnsafeBufferPointer<UInt8>) -> Void = { _ in }
    ) {
        var i = 0
        var strings = Quotes(bytes, UInt8(ascii: "\""))
        var sheets = Quotes(bytes, UInt8(ascii: "'"))
        var isUnclosed = false
        while i < bytes.count {
            let byte = bytes[i]
            // most of a formula: words with no `!` behind them, and punctuation that opens nothing
            if byte >= 0x80 || !isASCIISeparator(byte) {
                let end = wordEnd(bytes, from: i)
                if end > i, !mayBePrefix(bytes, end: end) {
                    word(UnsafeBufferPointer(rebasing: bytes[i..<end]))
                    i = end
                    continue
                }
            } else if !opens(byte) {
                i += 1
                continue
            }
            if byte == UInt8(ascii: "\"") {
                if let close = strings.closing(i) {
                    plainWords(of: UnsafeBufferPointer(rebasing: bytes[(i + 1)..<close]), word)
                    i = close + 1
                } else {
                    i += 1
                }
                continue
            }
            if let end = errorEnd(bytes, from: i) {
                i = end
                continue
            }
            if let end = prefixed(bytes, at: i, word: word, link: link, sheet: sheet, quotes: &sheets) {
                i = end
                continue
            }
            if byte == UInt8(ascii: "["), !isUnclosed {
                // Excel reads no formula with a bracket left open; one search to its end is enough
                guard let close = columnEnd(bytes, from: i) else {
                    isUnclosed = true
                    continue
                }
                let column = UnsafeBufferPointer(rebasing: bytes[(i + 1)..<close])
                if !isKnown(column) {
                    columnWords(column, word)
                    isDone(column)
                }
                i = close + 1
                continue
            }
            let end = wordEnd(bytes, from: i)
            if end > i {
                word(UnsafeBufferPointer(rebasing: bytes[i..<end]))
                i = end
            } else {
                i += separator(bytes, at: i)
            }
        }
    }

    /// Whether `!` stands behind the word that ends at `end`, or behind the next one after a `:`.
    private static func mayBePrefix(_ bytes: UnsafeBufferPointer<UInt8>, end: Int) -> Bool {
        guard end < bytes.count else { return false }
        if bytes[end] == UInt8(ascii: "!") { return true }
        guard bytes[end] == UInt8(ascii: ":") else { return false }
        let second = wordEnd(bytes, from: end + 1)
        return second < bytes.count && bytes[second] == UInt8(ascii: "!")
    }

    /// The separators `scan` looks behind: `"`, `#`, `'`, `!`, `[`.
    private static func opens(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "#"), UInt8(ascii: "'"), UInt8(ascii: "!"), UInt8(ascii: "["): true
        default: false
        }
    }

    /// The index past `#REF!` and the like at `start`, or past the first letters of `#Data` of a table.
    private static func errorEnd(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard bytes[start] == UInt8(ascii: "#"), start + 1 < bytes.count, bytes[start + 1] &- 65 < 26 else {
            return nil
        }
        var i = start + 2
        while i < bytes.count, bytes[i] &- 65 < 26 || bytes[i] &- 48 < 10 || bytes[i] == 95 || bytes[i] == 47 {
            i += 1
        }
        if i < bytes.count, bytes[i] == UInt8(ascii: "!") || bytes[i] == UInt8(ascii: "?") { i += 1 }
        return i
    }

    /// The `]` that closes the `[` at `open`. In a column of a table `'` takes the meaning from the next character, and
    /// `"` has none.
    private static func columnEnd(_ bytes: UnsafeBufferPointer<UInt8>, from open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < bytes.count {
            switch bytes[i] {
            case UInt8(ascii: "'"): i += 1
            case UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// The heading of a column calls no name, but its words count: that only keeps a name.
    private static func columnWords(
        _ bytes: UnsafeBufferPointer<UInt8>, _ word: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        var i = 0
        while i < bytes.count {
            if let end = errorEnd(bytes, from: i) {
                i = end
                continue
            }
            let end = wordEnd(bytes, from: i)
            if end > i {
                word(UnsafeBufferPointer(rebasing: bytes[i..<end]))
                i = end
            } else {
                i += separator(bytes, at: i)
            }
        }
    }

    /// `[N]Sheet!word`, `'…'!word`, `Sheet:Sheet!word`, `!word` at `start`; the index past it, or nil. `Sheet:Sheet!`
    /// may also be a range from a name to a cell, `Name:Sheet!B5`: the first word of it counts.
    private static func prefixed(
        _ bytes: UnsafeBufferPointer<UInt8>, at start: Int, word: (UnsafeBufferPointer<UInt8>) -> Void,
        link: (UInt32) -> Void, sheet: (UnsafeBufferPointer<UInt8>) -> Void, quotes: inout Quotes
    ) -> Int? {
        var i = start
        var book: (number: UInt32, isZero: Bool)?
        if let index = bracket(bytes, at: start), startsAfterSeparator(bytes, start) {
            book = (index.number, index.isZero)
            i = index.end
        }
        var title = i..<i
        if i < bytes.count, bytes[i] == UInt8(ascii: "'") {
            guard let close = quotes.closing(i) else { return nil }
            title = (i + 1)..<close
            if book == nil, let index = bracket(bytes, at: i + 1) {
                book = (index.number, index.isZero)
                title = min(index.end, close)..<close
            }
            i = close + 1
        } else {
            var end = wordEnd(bytes, from: i)
            if end > i, end < bytes.count, bytes[end] == UInt8(ascii: ":") {
                let second = wordEnd(bytes, from: end + 1)
                if second > end + 1 {
                    if book == nil, second < bytes.count, bytes[second] == UInt8(ascii: "!") {
                        word(UnsafeBufferPointer(rebasing: bytes[i..<end]))
                    }
                    end = second
                }
            }
            title = i..<end
            i = end
        }
        guard i < bytes.count, bytes[i] == UInt8(ascii: "!") else { return nil }
        i += 1
        let end = wordEnd(bytes, from: i)
        if let book, !book.isZero {
            link(book.number)
        } else {
            if !title.isEmpty { sheet(UnsafeBufferPointer(rebasing: bytes[title])) }
            if end > i { word(UnsafeBufferPointer(rebasing: bytes[i..<end])) }
        }
        return end
    }

    private static func startsAfterSeparator(_ bytes: UnsafeBufferPointer<UInt8>, _ i: Int) -> Bool {
        guard i > 0 else { return true }
        let last = bytes[i - 1]
        if last == UInt8(ascii: "[") || last == UInt8(ascii: "]") { return false }
        if last < 0x80 { return separator(bytes, at: i - 1) > 0 }
        // a blank of two or three bytes ends here
        return (i >= 2 && separator(bytes, at: i - 2) == 2) || (i >= 3 && separator(bytes, at: i - 3) == 3)
    }

    private static func wordEnd(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var i = start
        while i < bytes.count {
            let byte = bytes[i]
            if byte < 0x80 {
                if isASCIISeparator(byte) { return i }
            } else if byte == 0xC2 || 0xE1...0xE3 ~= byte, separator(bytes, at: i) > 0 {
                return i
            }
            i += 1
        }
        return i
    }

    /// Tab…CR, 0x1C…0x1F, blank and ``()[]{}!'":;,+-*/^&=<>%@#$|~` ``: a bit for each byte, tested for every byte of
    /// every formula.
    private static func isASCIISeparator(_ byte: UInt8) -> Bool {
        let bits: UInt64 = byte < 64 ? 0x7C00_BFFF_F000_3E00 : 0x7800_0001_6800_0001
        return bits >> UInt64(byte & 63) & 1 != 0
    }

    /// The length of the separator at `i`: punctuation of formulas or a blank of Unicode; 0: a byte of a word.
    private static func separator(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int) -> Int {
        let byte = bytes[i]
        if byte < 0x80 { return isASCIISeparator(byte) ? 1 : 0 }
        guard i + 1 < bytes.count else { return 0 }
        let second = bytes[i + 1]
        if byte == 0xC2 { return second == 0x85 || second == 0xA0 ? 2 : 0 }
        guard byte >= 0xE1, byte <= 0xE3, i + 2 < bytes.count else { return 0 }
        let third = bytes[i + 2]
        switch (byte, second) {
        case (0xE1, 0x9A): return third == 0x80 ? 3 : 0
        case (0xE2, 0x80): return third <= 0x8A || third == 0xA8 || third == 0xA9 || third == 0xAF ? 3 : 0
        case (0xE2, 0x81): return third == 0x9F ? 3 : 0
        case (0xE3, 0x80): return third == 0x80 ? 3 : 0
        default: return 0
        }
    }
}

/// Where a text in quotes ends: at the first quote after the opening one that is not one of a pair; when nothing
/// does, the first quote of the last pair closes, as the regular expression of the reference backtracks. The scan only
/// moves forward and both searches are remembered, so that a long run of quotes is not read once per quote.
private struct Quotes {
    private let bytes: UnsafeBufferPointer<UInt8>
    private let quote: UInt8
    /// The run of quotes measured last.
    private var run = 0..<0
    /// From `from` on, the first run of odd length ends at `last`; `bytes.count`: there is none.
    private var odd: (from: Int, last: Int)?
    private var lastQuote: Int?

    init(_ bytes: UnsafeBufferPointer<UInt8>, _ quote: UInt8) {
        self.bytes = bytes
        self.quote = quote
    }

    /// - Parameter open: the position of a quote.
    mutating func closing(_ open: Int) -> Int? {
        if !run.contains(open) {
            var end = open
            while end < bytes.count, bytes[end] == quote { end += 1 }
            run = open..<end
        }
        let inside = run.upperBound - open - 1  // quotes of the run after the opening one
        if inside % 2 == 1 { return run.upperBound - 1 }
        let found = lastOfOddRun(from: run.upperBound)
        if found < bytes.count { return found }
        if let last = last(), last >= run.upperBound { return last - 1 }
        return inside >= 2 ? run.upperBound - 2 : nil
    }

    private mutating func lastOfOddRun(from: Int) -> Int {
        if let odd, odd.from <= from, from <= odd.last { return odd.last }
        var i = from
        var last = bytes.count
        while i < bytes.count {
            guard bytes[i] == quote else {
                i += 1
                continue
            }
            var end = i
            while end < bytes.count, bytes[end] == quote { end += 1 }
            if (end - i) % 2 == 1 {
                last = end - 1
                break
            }
            i = end
        }
        odd = (from, last)
        return last
    }

    private mutating func last() -> Int? {
        if lastQuote == nil { lastQuote = bytes.lastIndex(of: quote) ?? -1 }
        return lastQuote.flatMap { $0 < 0 ? nil : $0 }
    }
}
