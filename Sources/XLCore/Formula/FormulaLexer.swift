/// One token of a formula as the file stores it (A1 notation, the text of `<f>` after XML unescaping).
///
/// The tokens of a formula cover it without a gap and without an overlap: the bytes of all `range`s, in order, are the
/// formula (`FormulaLexer.tokens` guarantees it for every input, even a broken one). The offsets are UTF-8 offsets.
package struct FormulaToken: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// Blanks between tokens (also the intersection operator).
        case whitespace
        /// The text inside the quotes of a string literal, still with `""` doubled.
        case string
        /// A numeric literal: `12`, `.5`, `1.5E-3`. The sign is an operator, not a part of it.
        case number
        /// `TRUE` or `FALSE` outside a call.
        case boolean
        /// An error literal: `#REF!`, `#N/A`, `#DIV/0!`.
        case error
        /// The name of a function, without the `(`: `SUM`, `_xlfn.XLOOKUP`.
        case function
        /// A cell, a column or a row of a reference: `$A$1`, `B`, `3`. The `:` between the ends is an `.op`.
        case reference
        /// A sheet name in front of `!`; without the quotes, with `''` still doubled when `quoted`.
        case sheetName(quoted: Bool)
        /// The number `N` of an external reference `[N]Sheet!A1` (without the brackets).
        case externalIndex
        /// Something like `C:\dir\[Book.xlsx]` in front of a sheet name in quotes: a path, the old form of a link.
        case externalPath
        /// The name of a table in front of `[` of a structured reference.
        case tableName
        /// The name of a column in a structured reference, without the brackets, with `'` escapes still in.
        case structuredColumn
        /// A name that is none of the above: a defined name, or a table name without `[`.
        case definedName
        /// Brackets, quotes, `!`, a table specifier (`#Data`, `@`), array braces and separators.
        case syntax
        /// An operator: `+ - * / ^ & = < > <= >= <> % : , ; ( ) @` and the spill `#`.
        case op
        /// A character the lexer does not know: it stays as it is.
        case other
    }

    package var kind: Kind
    package var range: Range<Int>
}

/// A tokenizer of the formulas of the cells (ECMA-376 Part 1, 18.17.2 «Formulas»; the grammar of structured
/// references is in the same clause). The lexer is total: no input fails, an unknown byte becomes `.other`.
///
/// Where the text does not say which of two readings holds, the lexer reads it the way Excel does when it writes a
/// file; these places are the «не проверено» of the format notes:
/// - `[N]` followed by a name, plain or in quotes, and `!`, or by `!`, is an external index, unless it is glued to a
///   word or a bracket before it; any other `[…]` is a structured reference;
/// - a blank of Unicode parts words, as in `NameBody`; it is `.other`, since how Excel reads it is not known;
/// - a name before `[` is a table name; a name before `(` is a function; `A1(` is a function too (`LOG10(`);
/// - an unquoted sheet name is a run of letters, digits, `_`, `.`, `\` and any non-ASCII character that is no blank
///   before `!`;
/// - `Sheet1:Sheet3!` is one 3D prefix, `Sheet1:Sheet3` without `!` is a range of two names;
/// - `#` right after a reference, a name, `)` or `]` is the spill operator, otherwise it starts an error literal.
///
/// Not supported (they are read as `.other` or `.definedName` and stay untouched): R1C1 notation (never stored in a
/// file), the `LET`/`LAMBDA` parameter syntax (read as names, which is right), a space in a function name.
package enum FormulaLexer {
    package static func tokens(of formula: String) -> [FormulaToken] {
        scan(formula).tokens
    }

    /// `tokens(of:)` with the work of the auxiliary searches (`closingQuote`, `lastOfOddRun`, `indexOf`): the bytes
    /// they looked at. A test holds it to a multiple of the length, which a busy machine does not change.
    static func scan(_ formula: String) -> (tokens: [FormulaToken], searched: Int) {
        var scanner = Scanner(bytes: Array(formula.utf8))
        scanner.run()
        return (scanner.tokens, scanner.searched)
    }

    /// The text of a token (the formula is the one the tokens came from).
    package static func text(of token: FormulaToken, in formula: String) -> String {
        let bytes = Array(formula.utf8)
        return String(decoding: bytes[token.range], as: UTF8.self)
    }

    /// Whether `text` reads as a cell, with an optional `$` before the column and before the row: `A1`, `$XFD$1048576`.
    package static func isCell(_ text: ArraySlice<UInt8>) -> Bool {
        var i = text.startIndex
        let end = text.endIndex
        if i < end, text[i] == dollar { i += 1 }
        var column = 0
        var letters = 0
        while i < end, letters < 4, let v = letterValue(text[i]) {  // more than 3 letters is no column, and no overflow
            column = column * 26 + v
            letters += 1
            i += 1
        }
        guard (1...3).contains(letters), column <= 16_384 else { return false }
        if i < end, text[i] == dollar { i += 1 }
        var row = 0
        var digits = 0
        while i < end, isDigit(text[i]) {
            row = row * 10 + Int(text[i] - 48)
            digits += 1
            i += 1
            if digits > 7 { return false }
        }
        return i == end && digits > 0 && row >= 1 && row <= 1_048_576
    }

    /// `A`, `$XFD`: a column of a range `A:A`.
    static func isColumn(_ text: ArraySlice<UInt8>) -> Bool {
        var i = text.startIndex
        if i < text.endIndex, text[i] == dollar { i += 1 }
        var column = 0
        var letters = 0
        while i < text.endIndex, letters < 4, let v = letterValue(text[i]) {
            column = column * 26 + v
            letters += 1
            i += 1
        }
        return i == text.endIndex && (1...3).contains(letters) && column <= 16_384
    }

    /// `1`, `$1048576`: a row of a range `1:1`.
    static func isRow(_ text: ArraySlice<UInt8>) -> Bool {
        var i = text.startIndex
        if i < text.endIndex, text[i] == dollar { i += 1 }
        var row = 0
        var digits = 0
        while i < text.endIndex, isDigit(text[i]) {
            row = row * 10 + Int(text[i] - 48)
            digits += 1
            i += 1
            if digits > 7 { return false }
        }
        return i == text.endIndex && digits > 0 && row >= 1 && row <= 1_048_576
    }

    static let dollar = UInt8(ascii: "$")

    static func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }

    /// 1…26 for `A`…`Z` in either case.
    static func letterValue(_ b: UInt8) -> Int? {
        if b >= 65 && b <= 90 { return Int(b) - 64 }
        if b >= 97 && b <= 122 { return Int(b) - 96 }
        return nil
    }

    /// The length of the blank of Unicode at `i`: U+0085, U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F,
    /// U+205F, U+3000; 0: something else.
    package static func blank<Bytes: RandomAccessCollection>(_ bytes: Bytes, at i: Int) -> Int
    where Bytes.Element == UInt8, Bytes.Index == Int {
        guard i >= 0, i + 1 < bytes.count, 0xC2...0xE3 ~= bytes[i] else { return 0 }
        let second = bytes[i + 1]
        if bytes[i] == 0xC2 { return second == 0x85 || second == 0xA0 ? 2 : 0 }
        guard bytes[i] >= 0xE1, i + 2 < bytes.count else { return 0 }
        let third = bytes[i + 2]
        switch (bytes[i], second) {
        case (0xE1, 0x9A), (0xE3, 0x80): return third == 0x80 ? 3 : 0
        case (0xE2, 0x80): return third <= 0x8A || third == 0xA8 || third == 0xA9 || third == 0xAF ? 3 : 0
        case (0xE2, 0x81): return third == 0x9F ? 3 : 0
        default: return 0
        }
    }

    /// Whether a blank of Unicode ends at `i`.
    package static func isAfterBlank<Bytes: RandomAccessCollection>(_ bytes: Bytes, _ i: Int) -> Bool
    where Bytes.Element == UInt8, Bytes.Index == Int {
        blank(bytes, at: i - 2) == 2 || blank(bytes, at: i - 3) == 3
    }

    /// A byte of a name: a letter, a digit, `_`, `.`, `\`, or a byte of a non-ASCII character. A blank of Unicode
    /// takes more than one byte to tell and passes here.
    package static func isNameByte(_ b: UInt8) -> Bool {
        letterValue(b) != nil || isDigit(b) || b == 95 || b == 46 || b == 92 || b >= 0x80
    }
}

// MARK: - the scanner

private struct Scanner {
    let b: [UInt8]
    var i = 0
    var tokens: [FormulaToken] = []
    /// See `FormulaLexer.scan(_:)`: one addition per search.
    var searched = 0
    /// The run of quotes last measured by `closingQuote(after:)`.
    private var quoteRun = 0..<0
    /// The last search of `lastOfOddRun(from:)`: from `from` on, the first run of odd length ends at `last`.
    private var oddRun: (from: Int, last: Int)?

    init(bytes: [UInt8]) { b = bytes }

    private typealias Kind = FormulaToken.Kind

    private mutating func emit(_ kind: Kind, _ from: Int, _ to: Int) {
        guard to > from else { return }
        tokens.append(FormulaToken(kind: kind, range: from..<to))
    }

    private func at(_ k: Int) -> UInt8? { k >= 0 && k < b.count ? b[k] : nil }

    private func isName(_ k: Int) -> Bool {
        guard let byte = at(k), FormulaLexer.isNameByte(byte) else { return false }
        return byte < 0x80 || FormulaLexer.blank(b, at: k) == 0
    }

    private func isNameOrDollar(_ k: Int) -> Bool { isName(k) || at(k) == FormulaLexer.dollar }

    /// The last token that is not a blank.
    private var previous: FormulaToken? { tokens.last { $0.kind != .whitespace } }

    private var previousIsOperand: Bool {
        guard let last = tokens.last else { return false }  // adjacent only: `A1#`, not `A1 #`
        switch last.kind {
        case .reference, .definedName, .structuredColumn, .tableName: return true
        case .syntax, .op: return [UInt8(ascii: ")"), UInt8(ascii: "]")].contains(b[last.range.upperBound - 1])
        default: return false
        }
    }

    mutating func run() {
        while i < b.count { step() }
    }

    private mutating func step() {
        let c = b[i]
        switch c {
        case 32, 9, 10, 13:
            let s = i
            while let n = at(i), n == 32 || n == 9 || n == 10 || n == 13 { i += 1 }
            emit(.whitespace, s, i)
        case UInt8(ascii: "\""):
            string()
        case UInt8(ascii: "'"):
            quotedSheet()
        case UInt8(ascii: "#"):
            if previousIsOperand {
                emit(.op, i, i + 1)
                i += 1
            } else {
                errorLiteral()
            }
        case UInt8(ascii: "["):
            bracket()
        case UInt8(ascii: "{"), UInt8(ascii: "}"):
            emit(.syntax, i, i + 1)
            i += 1
        case UInt8(ascii: "!"):
            emit(.syntax, i, i + 1)
            i += 1
        case UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "/"), UInt8(ascii: "^"),
            UInt8(ascii: "&"), UInt8(ascii: "="), UInt8(ascii: "%"), UInt8(ascii: ":"), UInt8(ascii: ","),
            UInt8(ascii: ";"), UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "@"):
            emit(.op, i, i + 1)
            i += 1
        case UInt8(ascii: "<"), UInt8(ascii: ">"):
            let s = i
            i += 1
            if let n = at(i), n == UInt8(ascii: "=") || (c == UInt8(ascii: "<") && n == UInt8(ascii: ">")) { i += 1 }
            emit(.op, s, i)
        default:
            if FormulaLexer.isDigit(c) || (c == 46 && at(i + 1).map(FormulaLexer.isDigit) == true) {
                numberOrRowRange()
            } else if isNameOrDollar(i) {
                word()
            } else {
                let end = i + max(1, FormulaLexer.blank(b, at: i))
                emit(.other, i, end)
                i = end
            }
        }
    }

    // MARK: literals

    private mutating func string() {
        emit(.syntax, i, i + 1)
        i += 1
        let s = i
        while i < b.count {
            if b[i] == UInt8(ascii: "\"") {
                if at(i + 1) == UInt8(ascii: "\"") {
                    i += 2
                    continue
                }
                break
            }
            i += 1
        }
        emit(.string, s, i)
        if i < b.count {  // the closing quote; a string that never ends runs to the end
            emit(.syntax, i, i + 1)
            i += 1
        }
    }

    private mutating func errorLiteral() {
        let s = i
        i += 1
        while let n = at(i), FormulaLexer.letterValue(n) != nil || FormulaLexer.isDigit(n) || n == 95 || n == 47 {
            i += 1  // letters, digits, `_` (#GETTING_DATA), `/` (#N/A, #DIV/0!)
        }
        if let n = at(i), n == UInt8(ascii: "!") || n == UInt8(ascii: "?") { i += 1 }
        if i == s + 1 {  // a lone `#`
            emit(.other, s, i)
        } else {
            emit(.error, s, i)
        }
    }

    /// `12`, `.5`, `1.5E-3`; `1:3` and `$1:$3` are a range of rows, `2019!A1` a sheet whose name starts with a digit.
    private mutating func numberOrRowRange() {
        if let p = unquotedPrefix(at: i) {
            prefix(p)
            return
        }
        if pair(at: i) { return }
        let s = i
        var j = i
        while let n = at(j), FormulaLexer.isDigit(n) { j += 1 }
        if at(j) == UInt8(ascii: ".") {
            j += 1
            while let n = at(j), FormulaLexer.isDigit(n) { j += 1 }
        }
        if let e = at(j), e == UInt8(ascii: "E") || e == UInt8(ascii: "e") {
            var k = j + 1
            if let sign = at(k), sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { k += 1 }
            if let d = at(k), FormulaLexer.isDigit(d) {
                while let n = at(k), FormulaLexer.isDigit(n) { k += 1 }
                j = k
            }
        }
        // a digit run that goes on as a name (`2D`, `1abc`) is not a number: read it as a word
        if isName(j) {
            word()
            return
        }
        emit(.number, s, j)
        i = j
    }

    /// A range of columns `A:C`, `$A:$C` or of rows `1:3`, `$1:$3` at `s`: emits the three tokens.
    private mutating func pair(at s: Int) -> Bool {
        var j = s
        while isNameOrDollar(j) { j += 1 }
        guard j > s, at(j) == UInt8(ascii: ":") else { return false }
        var k = j + 1
        while isNameOrDollar(k) { k += 1 }
        guard k > j + 1 else { return false }
        let left = b[s..<j]
        let right = b[(j + 1)..<k]
        guard
            (FormulaLexer.isColumn(left) && FormulaLexer.isColumn(right))
                || (FormulaLexer.isRow(left) && FormulaLexer.isRow(right))
        else { return false }
        emit(.reference, s, j)
        emit(.op, j, j + 1)
        emit(.reference, j + 1, k)
        i = k
        return true
    }

    // MARK: sheet prefixes

    /// `'name'!`, `'[1]name'!`, `'a:b'!`, `'C:\dir\[Book.xlsx]name'!`; anything else with a quote is `.other`.
    private mutating func quotedSheet() {
        let j = closingQuote(after: i)
        guard j < b.count, at(j + 1) == UInt8(ascii: "!") else {
            emit(.other, i, i + 1)
            i += 1
            return
        }
        emit(.syntax, i, i + 1)  // the opening quote
        var k = i + 1
        if at(k) == UInt8(ascii: "["), let close = indexOf(UInt8(ascii: "]"), from: k, before: j) {
            if b[(k + 1)..<close].allSatisfy(FormulaLexer.isDigit), close > k + 1 {
                emit(.syntax, k, k + 1)
                emit(.externalIndex, k + 1, close)
                emit(.syntax, close, close + 1)
            } else {
                emit(.externalPath, k, close + 1)
            }
            k = close + 1
        } else if let open = indexOf(UInt8(ascii: "["), from: k, before: j),
            let close = indexOf(UInt8(ascii: "]"), from: open, before: j)
        {
            emit(.externalPath, k, close + 1)  // `C:\dir\[Book.xlsx]`
            k = close + 1
        }
        // the names, split at `:` (a sheet name cannot contain one)
        var from = k
        while from <= j {
            let colon = indexOf(UInt8(ascii: ":"), from: from, before: j) ?? j
            emit(.sheetName(quoted: true), from, colon)
            if colon < j { emit(.op, colon, colon + 1) }
            from = colon + 1
        }
        emit(.syntax, j, j + 1)  // the closing quote
        emit(.syntax, j + 1, j + 2)  // `!`
        i = j + 2
    }

    /// The quote that closes a name opened by the quote at `open`: the first quote after it that is not one of a
    /// pair `''`, or `b.count`. Linear over the whole formula (22.12.2026): a run of quotes is measured once and
    /// the search for a run of odd length is remembered, so that each quote of a long run does not scan to the end.
    private mutating func closingQuote(after open: Int) -> Int {
        let quote = UInt8(ascii: "'")
        if !quoteRun.contains(open) {
            var end = open
            while end < b.count, b[end] == quote { end += 1 }
            searched += end - open
            quoteRun = open..<end
        }
        // quotes left in the run after `open`: pairs are skipped, an odd one left over closes the name
        if (quoteRun.upperBound - open - 1) % 2 == 1 { return quoteRun.upperBound - 1 }
        return lastOfOddRun(from: quoteRun.upperBound)
    }

    /// The last quote of the first run of an odd number of quotes at or after `from` (`b.count` if none); `from` is
    /// never inside a run. The lexer only moves forward, so one remembered search answers every `from` up to it.
    private mutating func lastOfOddRun(from: Int) -> Int {
        if let known = oddRun, known.from <= from, from <= known.last { return known.last }
        let quote = UInt8(ascii: "'")
        var k = from
        var last = b.count
        while k < b.count {
            guard b[k] == quote else {
                k += 1
                continue
            }
            var end = k
            while end < b.count, b[end] == quote { end += 1 }
            if (end - k) % 2 == 1 {
                last = end - 1
                break
            }
            k = end
        }
        searched += min(last + 1, b.count) - from  // read up to the run that was found, or to the end
        oddRun = (from, last)
        return last
    }

    private mutating func indexOf(_ byte: UInt8, from: Int, before: Int) -> Int? {
        var k = from
        while k < before, b[k] != byte { k += 1 }
        searched += max(0, k - from)
        return k < before ? k : nil
    }

    /// The end of an unquoted sheet prefix `name!` or `name:name!` that starts at `from`, as (names, bang index).
    private func unquotedPrefix(at from: Int) -> (names: [Range<Int>], bang: Int)? {
        var names: [Range<Int>] = []
        var j = from
        while true {
            let s = j
            while isName(j) { j += 1 }
            guard j > s else { return nil }
            names.append(s..<j)
            if at(j) == UInt8(ascii: "!") { return (names, j) }
            if at(j) == UInt8(ascii: ":"), names.count == 1 {
                j += 1
                continue
            }
            return nil
        }
    }

    private mutating func prefix(_ p: (names: [Range<Int>], bang: Int)) {
        for (n, r) in p.names.enumerated() {
            if n > 0 { emit(.op, r.lowerBound - 1, r.lowerBound) }
            emit(.sheetName(quoted: false), r.lowerBound, r.upperBound)
        }
        emit(.syntax, p.bang, p.bang + 1)
        i = p.bang + 1
    }

    // MARK: words

    private mutating func word() {
        if let p = unquotedPrefix(at: i) {
            prefix(p)
            return
        }
        let s = i
        var j = i
        while isNameOrDollar(j) { j += 1 }
        if pair(at: s) { return }
        i = j
        let slice = b[s..<j]
        if at(j) == UInt8(ascii: "(") {
            emit(.function, s, j)
        } else if at(j) == UInt8(ascii: "["), !slice.contains(FormulaLexer.dollar) {
            emit(.tableName, s, j)
            bracket()
        } else if FormulaLexer.isCell(slice) {
            emit(.reference, s, j)
        } else if slice.count == 4 || slice.count == 5, isBoolean(slice) {
            emit(.boolean, s, j)
        } else {
            emit(.definedName, s, j)
        }
    }

    private func isBoolean(_ s: ArraySlice<UInt8>) -> Bool {
        let t = String(decoding: s, as: UTF8.self).uppercased()
        return t == "TRUE" || t == "FALSE"
    }

    // MARK: brackets

    /// `[` at `i`: an external index `[N]` (then a prefix or `!` follows) or a structured reference.
    private mutating func bracket() {
        var j = i + 1
        while let n = at(j), FormulaLexer.isDigit(n) { j += 1 }
        guard j > i + 1, at(j) == UInt8(ascii: "]"), !isGlued else { return group(start: i) }
        let after = j + 1
        let sheet = unquotedPrefix(at: after)
        guard sheet != nil || at(after) == UInt8(ascii: "!") || isQuotedPrefix(at: after) else {
            return group(start: i)
        }
        emit(.syntax, i, i + 1)
        emit(.externalIndex, i + 1, j)
        emit(.syntax, j, j + 1)
        i = after  // a name in quotes is read by the next step
        if let sheet { prefix(sheet) }
    }

    /// Whether the `[` at `i` goes on a word (`Table1[`, also a name with `?`) or a bracket.
    private var isGlued: Bool {
        guard let last = at(i - 1) else { return false }
        if last < 0x80 {
            return FormulaLexer.isNameByte(last) || last == UInt8(ascii: "]") || last == UInt8(ascii: "?")
        }
        return !FormulaLexer.isAfterBlank(b, i)
    }

    /// `'name'!` at `from`, without a book of its own.
    private mutating func isQuotedPrefix(at from: Int) -> Bool {
        guard at(from) == UInt8(ascii: "'"), at(from + 1) != UInt8(ascii: "[") else { return false }
        return at(closingQuote(after: from) + 1) == UInt8(ascii: "!")
    }

    /// The index of the `]` that closes the `[` at `open`; `'` escapes the next byte. nil: it never closes.
    private func closing(of open: Int) -> Int? {
        var depth = 0
        var k = open
        while k < b.count {
            switch b[k] {
            case UInt8(ascii: "'"): k += 1
            case UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 { return k }
            default: break
            }
            k += 1
        }
        return nil
    }

    /// A bracket group at `start`: `[Col]`, `[#Data]`, `[@Col]`, `[[#Data],[Col]]`, `[[A]:[B]]`.
    private mutating func group(start: Int) {
        guard let close = closing(of: start) else {  // never closes: the rest is `.other`
            emit(.other, start, b.count)
            i = b.count
            return
        }
        emit(.syntax, start, start + 1)
        inside(start + 1, close)
        emit(.syntax, close, close + 1)
        i = close + 1
    }

    /// The content of a group: items in brackets split by `,` and `:`, or one bare item.
    private mutating func inside(_ from: Int, _ to: Int) {
        var k = from
        let nested = (from..<to).contains {
            b[$0] == UInt8(ascii: "[") && ($0 == from || b[$0 - 1] != UInt8(ascii: "'"))
        }
        if !nested {
            item(from, to)
            return
        }
        while k < to {
            if b[k] == UInt8(ascii: "["), let c = closing(of: k), c < to {
                emit(.syntax, k, k + 1)
                item(k + 1, c)
                emit(.syntax, c, c + 1)
                k = c + 1
            } else if b[k] == UInt8(ascii: ",") || b[k] == UInt8(ascii: ":") {
                emit(.syntax, k, k + 1)
                k += 1
            } else if b[k] == UInt8(ascii: "[") {  // does not close inside the group
                emit(.other, k, to)
                k = to
            } else {
                let s = k
                while k < to, b[k] != UInt8(ascii: "["), b[k] != UInt8(ascii: ","), b[k] != UInt8(ascii: ":") { k += 1 }
                emit(.syntax, s, k)  // blanks and the like between items
            }
        }
    }

    /// One item: a table specifier, `@`, or a column name; `@Col` and `@[Col]` are the row marker and a column.
    private mutating func item(_ from: Int, _ to: Int) {
        guard to > from else { return }
        let text = String(decoding: b[from..<to], as: UTF8.self).lowercased()
        let specifiers = ["#all", "#data", "#headers", "#totals", "#this row"]
        if specifiers.contains(text) {
            emit(.syntax, from, to)
            return
        }
        var s = from
        if b[s] == UInt8(ascii: "@") {
            emit(.syntax, s, s + 1)
            s += 1
        }
        guard s < to else { return }
        if b[s] == UInt8(ascii: "["), let c = closing(of: s), c == to - 1 {  // `@[Col 1]`
            emit(.syntax, s, s + 1)
            emit(.structuredColumn, s + 1, c)
            emit(.syntax, c, c + 1)
        } else {
            emit(.structuredColumn, s, to)
        }
    }
}
