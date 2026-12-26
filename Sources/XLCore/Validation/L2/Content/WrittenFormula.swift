import XLPackage

/// The text of a formula as the second opinion reads it: just enough to tell a name of a sheet, a quoted text, an error
/// and an address. It shares no code with the lexer of the operations and the modules, so that both can be wrong only
/// by themselves.
struct WrittenFormula {
    enum Kind {
        case text  // "..." with its quotes
        case error  // #REF!
        case sheet  // up to the "!", which is part of it
        case bracket  // [...] with all inside: a column of a table, or `{...}`: an array
        case word  // letters, digits, "_", ".", "$"
        case other  // one byte
    }

    struct Piece {
        let kind: Kind
        let bytes: ArraySlice<UInt8>

        var string: String { String(decoding: bytes, as: UTF8.self) }
        func isByte(_ character: Character) -> Bool { bytes.count == 1 && bytes.first == character.asciiValue }
    }

    /// `[1]`, `[Book.xlsx]` before the name; a name, or both ends of `First:Last`.
    struct SheetName {
        let book: String?
        let names: [String]
        let isQuoted: Bool
    }

    let pieces: [Piece]

    init(_ text: String) {
        let bytes = Array(text.utf8)
        var pieces: [Piece] = []
        var index = 0
        while index < bytes.count {
            let (kind, end) = Self.piece(bytes, index)
            pieces.append(Piece(kind: kind, bytes: bytes[index..<end]))
            index = end
        }
        self.pieces = pieces
    }

    private static let errors = [
        "#REF!", "#N/A", "#NAME?", "#DIV/0!", "#NULL!", "#NUM!", "#VALUE!", "#SPILL!", "#CALC!", "#FIELD!", "#BLOCKED!",
        "#CONNECT!", "#GETTING_DATA",
    ].map { Array($0.utf8) }

    private static func piece(_ bytes: [UInt8], _ start: Int) -> (Kind, Int) {
        switch bytes[start] {
        case UInt8(ascii: "\""): return (.text, quoted(bytes, start))
        case UInt8(ascii: "'"):
            let end = quoted(bytes, start)
            return isMark(bytes, end) ? (.sheet, end + 1) : (.other, start + 1)
        case UInt8(ascii: "#"):
            for error in errors where bytes[start...].starts(with: error) { return (.error, start + error.count) }
            return (.other, start + 1)
        case UInt8(ascii: "["):
            let end = nested(bytes, start, UInt8(ascii: "["), UInt8(ascii: "]"))
            let name = names(bytes, end)
            return isMark(bytes, name) ? (.sheet, name + 1) : (.bracket, end)
        case UInt8(ascii: "{"): return (.bracket, nested(bytes, start, UInt8(ascii: "{"), UInt8(ascii: "}")))
        case let byte where isWord(byte):
            let end = names(bytes, start)
            if isMark(bytes, end), !bytes[start..<end].contains(UInt8(ascii: "$")) { return (.sheet, end + 1) }
            return (.word, word(bytes, start))
        default: return (.other, start + 1)
        }
    }

    private static func isMark(_ bytes: [UInt8], _ index: Int) -> Bool {
        index < bytes.count && bytes[index] == UInt8(ascii: "!")
    }

    private static func isWord(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x80...0xFF: true
        case UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "$"), UInt8(ascii: "\\"), UInt8(ascii: "?"): true
        default: false
        }
    }

    private static func word(_ bytes: [UInt8], _ start: Int) -> Int {
        bytes[start...].firstIndex { !isWord($0) } ?? bytes.count
    }

    /// `Name` or `First:Last`, if a "!" follows the second one.
    private static func names(_ bytes: [UInt8], _ start: Int) -> Int {
        let end = word(bytes, start)
        guard end > start, end < bytes.count, bytes[end] == UInt8(ascii: ":") else { return end }
        let last = word(bytes, end + 1)
        return last > end + 1 && isMark(bytes, last) ? last : end
    }

    /// After the closing quote; a doubled one is a character.
    private static func quoted(_ bytes: [UInt8], _ start: Int) -> Int {
        var index = start + 1
        while index < bytes.count {
            if bytes[index] == bytes[start] {
                guard index + 1 < bytes.count, bytes[index + 1] == bytes[start] else { return index + 1 }
                index += 1
            }
            index += 1
        }
        return bytes.count
    }

    private static func nested(_ bytes: [UInt8], _ start: Int, _ opening: UInt8, _ closing: UInt8) -> Int {
        var (depth, index) = (0, start)
        while index < bytes.count {
            switch bytes[index] {
            case opening: depth += 1
            case closing:
                depth -= 1
                if depth == 0 { return index + 1 }
            case UInt8(ascii: "'") where opening == UInt8(ascii: "["): index += 1  // the next one is a character
            case UInt8(ascii: "\"") where opening == UInt8(ascii: "{"):
                index = quoted(bytes, index)
                continue
            default: break
            }
            index += 1
        }
        return bytes.count
    }

    // MARK: names of sheets

    static func sheet(_ piece: Piece) -> SheetName? {
        guard piece.kind == .sheet else { return nil }
        var text = String(decoding: piece.bytes.dropLast(), as: UTF8.self)
        let isQuoted = text.utf8.first == UInt8(ascii: "'")
        if isQuoted { text = String(text.dropFirst().dropLast()).replacing("''", with: "'") }
        var book: String?
        if text.utf8.first == UInt8(ascii: "["), let end = text.firstIndex(of: "]") {
            book = String(text[...end])
            text = String(text[text.index(after: end)...])
        }
        return SheetName(
            book: book, names: text.split(separator: ":", omittingEmptySubsequences: false).map(String.init),
            isQuoted: isQuoted)
    }

    var sheets: [SheetName] { pieces.compactMap(Self.sheet) }

    /// Excel reads `A1!B2` or `Two words!B2` otherwise than `'A1'!B2`.
    static func mayStandWithoutQuotes(_ name: String) -> Bool {
        guard let first = name.utf8.first, !(0x30...0x39 ~= first), first != UInt8(ascii: "."),
            name.utf8.allSatisfy({ isWord($0) && $0 != UInt8(ascii: "$") }), !isPlace(name)
        else { return false }
        return true
    }

    /// `A1`, `R1C1`, `RC`, `C`.
    private static func isPlace(_ name: String) -> Bool {
        let letters = name.utf8.prefix { 0x41...0x5A ~= $0 & 0xDF }
        let digits = name.utf8.dropFirst(letters.count)
        if (1...3).contains(letters.count), !digits.isEmpty, digits.allSatisfy({ 0x30...0x39 ~= $0 }) { return true }
        var rest = Array(name.lowercased().utf8)[...]
        for mark in [UInt8(ascii: "r"), UInt8(ascii: "c")] where rest.first == mark {
            rest = rest.dropFirst().drop { 0x30...0x39 ~= $0 }
        }
        return rest.isEmpty
    }

    // MARK: addresses

    enum Reference { case cell, column, row }

    /// `$A$1`, `A`, `$1`; nil: something else.
    static func reference(_ word: ArraySlice<UInt8>) -> Reference? {
        var rest = word
        func skipMark(_ rest: inout ArraySlice<UInt8>) {
            if rest.first == UInt8(ascii: "$") { rest = rest.dropFirst() }
        }
        skipMark(&rest)
        let letters = rest.prefix { 0x41...0x5A ~= $0 & 0xDF }
        rest = rest.dropFirst(letters.count)
        if letters.count > 3 { return nil }
        if !letters.isEmpty {
            if rest.isEmpty { return .column }
            skipMark(&rest)
        }
        guard (1...7).contains(rest.count), rest.allSatisfy({ 0x30...0x39 ~= $0 }) else { return nil }
        return letters.isEmpty ? .row : .cell
    }

    /// A word with "$" that is no address: `$f5a$5`, `$#REF!.$A$1`. Excel does not open a workbook with one.
    var hasBadAddress: Bool {
        pieces.contains {
            $0.kind == .word && $0.bytes.contains(UInt8(ascii: "$")) && Self.reference($0.bytes) == nil
        }
    }

    /// The indexes of the pieces where an address begins that names no sheet; `A1:B2` begins once.
    var bareReferences: [Int] {
        pieces.indices.filter { index in
            guard pieces[index].kind == .word, Self.reference(pieces[index].bytes) == .cell || isRange(at: index)
            else { return false }
            if index + 1 < pieces.count, pieces[index + 1].isByte("(") || pieces[index + 1].kind == .bracket {
                return false
            }
            guard index > 0 else { return true }
            return pieces[index - 1].kind != .sheet && !pieces[index - 1].isByte(":")
        }
    }

    /// `$A:$C`, `$1:$3`.
    private func isRange(at index: Int) -> Bool {
        guard index + 2 < pieces.count, pieces[index + 1].isByte(":"), pieces[index + 2].kind == .word,
            let first = Self.reference(pieces[index].bytes), let last = Self.reference(pieces[index + 2].bytes)
        else { return false }
        return first == last
    }

    /// The text without quotes, arrays and columns, cut at every one of these bytes outside of parentheses.
    func split(at separator: Character) -> [[Piece]] {
        var (parts, depth): ([[Piece]], Int) = ([[]], 0)
        for piece in pieces {
            if piece.isByte("(") { depth += 1 }
            if piece.isByte(")") { depth -= 1 }
            if depth == 0, piece.isByte(separator) { parts.append([]) } else { parts[parts.count - 1].append(piece) }
        }
        return parts
    }

    /// `Sheet!$A$1:$B$2`, and nothing else.
    static func isArea(_ pieces: [Piece]) -> Bool {
        var rest = pieces[...]
        while rest.first?.isByte(" ") == true { rest = rest.dropFirst() }
        while rest.last?.isByte(" ") == true { rest = rest.dropLast() }
        if rest.first?.kind == .sheet { rest = rest.dropFirst() }
        let words = Array(rest)
        switch words.count {
        case 1: return words[0].kind == .word && reference(words[0].bytes) == .cell
        case 3:
            guard words[0].kind == .word, words[1].isByte(":"), words[2].kind == .word,
                let first = reference(words[0].bytes), let last = reference(words[2].bytes)
            else { return false }
            return first == last
        default: return false
        }
    }

    static func text(_ pieces: [Piece]) -> String {
        String(decoding: pieces.flatMap { Array($0.bytes) }, as: UTF8.self)
    }
}

/// The new names of sheets, to be taken back out of a text (design 7.1, section 5).
struct SheetRenames {
    struct Pair {
        let old: String
        let new: String
    }

    let pairs: [Pair]

    /// Whether `new` may stand where the sheet was called `old`. The names of a formula have no `_xHHHH_`.
    func leads(_ old: String, to new: String) -> Bool {
        pairs.contains { pair in
            (Self.isSame(old, pair.old) || Self.isSame(old, WrittenText.decoded(pair.old)))
                && (isSameText(new, pair.new) || isSameText(new, WrittenText.decoded(pair.new)))
        }
    }

    static func isSame(_ a: String, _ b: String) -> Bool { isSameText(a.lowercased(), b.lowercased()) }

    /// `new` with the names of sheets as `old` writes them, each at its own place. Whatever else has changed stays, so
    /// the caller sees it.
    func restored(_ new: String, toward old: String) -> (text: String, count: Int) {
        guard !pairs.isEmpty else { return (new, 0) }
        let (before, after) = (WrittenFormula(old), WrittenFormula(new))
        let places = before.pieces.filter { $0.kind == .sheet }
        guard places.count == after.pieces.count(where: { $0.kind == .sheet }) else { return (new, 0) }
        var (bytes, next, count): ([UInt8], Int, Int) = ([], 0, 0)
        for piece in after.pieces {
            guard piece.kind == .sheet else {
                bytes += piece.bytes
                continue
            }
            let place = places[next]
            next += 1
            if !place.bytes.elementsEqual(piece.bytes), isRenamed(place, piece) {
                bytes += place.bytes
                count += 1
            } else {
                bytes += piece.bytes
            }
        }
        return (String(decoding: bytes, as: UTF8.self), count)
    }

    private func isRenamed(_ old: WrittenFormula.Piece, _ new: WrittenFormula.Piece) -> Bool {
        guard let before = WrittenFormula.sheet(old), let after = WrittenFormula.sheet(new), before.book == nil,
            after.book == nil, before.names.count == after.names.count,
            after.isQuoted || after.names.allSatisfy(WrittenFormula.mayStandWithoutQuotes)
        else { return false }
        return zip(before.names, after.names).allSatisfy { isSameText($0, $1) || leads($0, to: $1) }
    }
}

/// Texts as Excel counts and cuts them.
enum WrittenText {
    /// Without the blanks of XML around it.
    static func trimmed(_ text: String) -> String {
        let bytes = Array(text.utf8)
        guard let first = bytes.firstIndex(where: { !XMLText.isBlank($0) }),
            let last = bytes.lastIndex(where: { !XMLText.isBlank($0) })
        else { return "" }
        return String(decoding: bytes[first...last], as: UTF8.self)
    }

    /// `_x000a_` is one character of a cell.
    static func decoded(_ text: String) -> String {
        guard text.contains("_x") else { return text }
        var units: [UInt16] = []
        for atom in atoms(text) {
            if let code = escape(atom) { units.append(code) } else { units += Array(atom.utf16) }
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func escape(_ atom: Substring) -> UInt16? {
        atom.utf8.count == 7 && atom.utf8.first == UInt8(ascii: "_")
            ? UInt16(atom.dropFirst(2).dropLast(), radix: 16) : nil
    }

    /// The pieces no cut may divide: a character of Unicode, `_xHHHH_`.
    private static func atoms(_ text: String) -> [Substring] {
        var atoms: [Substring] = []
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            var end = scalars.index(after: index)
            if scalars[index] == "_", let last = scalars.index(index, offsetBy: 7, limitedBy: scalars.endIndex),
                isEscape(scalars[index..<last])
            {
                end = last
            }
            atoms.append(text[index..<end])
            index = end
        }
        return atoms
    }

    private static func isEscape(_ scalars: Substring.UnicodeScalarView.SubSequence) -> Bool {
        let bytes = scalars.map(\.value)
        return bytes[1] == 0x78 && bytes[6] == 0x5F
            && bytes[2..<6].allSatisfy { 0x30...0x39 ~= $0 || 0x41...0x46 ~= $0 || 0x61...0x66 ~= $0 }
    }

    /// UTF-16 units, an escape as one.
    static func length(_ text: String) -> Int {
        text.contains("_x") ? atoms(text).reduce(0) { $0 + size($1) } : text.utf16.count
    }

    private static func size(_ atom: Substring) -> Int { escape(atom) == nil ? atom.utf16.count : 1 }

    /// The longest start of the text within the limit.
    static func start(of text: String, limit: Int) -> String { join(atoms(text), limit) }

    /// The same for a header of a page: no code of it is divided either.
    static func startOfHeader(_ text: String, limit: Int) -> String {
        var (codes, rest): ([Substring], Substring) = ([], text[...])
        while let first = rest.first {
            var end = rest.index(after: rest.startIndex)
            if first == "&", end < rest.endIndex {
                let code = rest[end]
                end = rest.index(after: end)
                switch code {
                case "\"": end = rest[end...].firstIndex(of: "\"").map(rest.index(after:)) ?? rest.endIndex
                case "0"..."9": end = rest[end...].firstIndex { !("0"..."9" ~= $0) } ?? rest.endIndex
                case "K", "k": end = rest.index(end, offsetBy: 6, limitedBy: rest.endIndex) ?? rest.endIndex
                default: break
                }
                codes.append(rest[..<end])
            } else {
                codes += atoms(String(rest[..<end]))
            }
            rest = rest[end...]
        }
        return join(codes, limit)
    }

    private static func join(_ atoms: [Substring], _ limit: Int) -> String {
        var (length, text) = (0, "")
        for atom in atoms {
            length += escape(atom) == nil ? atom.utf16.count : 1
            if length > limit { break }
            text.unicodeScalars.append(contentsOf: atom.unicodeScalars)
        }
        return text
    }

    static func isBlank(_ byte: UInt8?) -> Bool { byte.map(XMLText.isBlank) ?? false }
}
