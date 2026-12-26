// New texts for old ones: number formats, names of fonts, headers, areas of names, lists of validations. Each answers
// nil when there is more than one way to correct the text, or none.

import XLCore
import XLPackage

enum RepairTexts {
    /// Excel takes these for no number, whatever program wrote them (card REPAIR-001, 2.1, 4).
    static func isNoNumber(_ text: String) -> Bool {
        var word = trimmed(text.lowercased())
        if let sign = word.first, sign == "-" || sign == "+" { word.removeFirst() }
        return ["nan", "inf", "infinity"].contains(word)
    }

    // MARK: characters

    /// One character of the file: `_xHHHH_`, or a character with both halves of a pair.
    private static func atom(at start: String.Index, in text: String) -> (end: String.Index, units: Int) {
        let scalars = text.unicodeScalars
        if scalars[start] == "_", let end = scalars.index(start, offsetBy: 7, limitedBy: scalars.endIndex) {
            let code = Array(scalars[start..<end])
            if code[1] == "x", code[6] == "_", code[2...5].allSatisfy({ $0.isASCII && $0.properties.isASCIIHexDigit }) {
                return (end, 1)
            }
        }
        return (scalars.index(after: start), scalars[start].value > 0xFFFF ? 2 : 1)
    }

    /// A number that points into a list, spaces around allowed as in `OpeningText.number`; nil: something else, which is
    /// never to be taken for "no number".
    static func index(_ text: String) -> Int? {
        let spaces: Set<Character> = [" ", "\t", "\n", "\r", "\r\n"]
        guard let first = text.firstIndex(where: { !spaces.contains($0) }),
            let last = text.lastIndex(where: { !spaces.contains($0) })
        else { return nil }
        return Int(text[first...last])
    }

    /// The longest start of the text of at most `limit` UTF-16 units that splits no character.
    static func cut(_ text: String, to limit: Int) -> String {
        var end = text.startIndex
        var length = 0
        while end < text.endIndex {
            let next = atom(at: end, in: text)
            guard length + next.units <= limit else { break }
            length += next.units
            end = next.end
        }
        return String(text.unicodeScalars[..<end])
    }

    /// The first font of a list like that of a web page, or the start of the name.
    static func fontName(_ name: String) -> String {
        let first = String(trimmed(name.prefix { $0 != ";" }))
        return !first.isEmpty && OpeningText.length(of: first) <= 31 ? first : cut(name, to: 31)
    }

    private static func trimmed(_ text: some StringProtocol) -> Substring {
        var rest = Substring(text)
        while rest.first?.isWhitespace == true { rest.removeFirst() }
        while rest.last?.isWhitespace == true { rest.removeLast() }
        return rest
    }

    /// The longest start of a header within its limit that splits no code: `&"Arial,Bold"`, `&K00FF00`, `&12`, `&D`.
    static func header(_ text: String, limit: Int = 255) -> String {
        var end = text.startIndex
        var length = 0
        while end < text.endIndex {
            let next = headerAtom(at: end, in: text)
            guard length + next.units <= limit else { break }
            length += next.units
            end = next.end
        }
        return String(text.unicodeScalars[..<end])
    }

    private static func headerAtom(at start: String.Index, in text: String) -> (end: String.Index, units: Int) {
        let scalars = text.unicodeScalars
        let first = atom(at: start, in: text)
        guard scalars[start] == "&", first.end < scalars.endIndex else { return first }
        func isDigit(_ scalar: Unicode.Scalar) -> Bool { "0"..."9" ~= scalar }
        var end = first.end
        switch scalars[end] {
        case "\"":
            guard let close = scalars[scalars.index(after: end)...].firstIndex(of: "\"") else {
                // no end of the quote: the rest is one code
                end = scalars.endIndex
                break
            }
            end = scalars.index(after: close)
        case "K":
            let code = Array(scalars[scalars.index(after: end)...].prefix(6))
            let isColor = code.count == 6 && code.allSatisfy { $0.isASCII && $0.properties.isASCIIHexDigit }
            let isTheme =
                code.count == 6 && isDigit(code[0]) && isDigit(code[1]) && (code[2] == "+" || code[2] == "-")
                && code[3...].allSatisfy(isDigit)
            end = scalars.index(end, offsetBy: isColor || isTheme ? 7 : 1)
        case "0"..."9": end = scalars[end...].firstIndex { !isDigit($0) } ?? scalars.endIndex
        default:
            let second = atom(at: end, in: text)
            return (second.end, 1 + second.units)
        }
        return (end, OpeningText.length(of: String(scalars[start..<end])))
    }

    // MARK: number formats

    /// `0.0"" kNm"` → `0.0" kNm"`: two quotes were written for one. nil: that closes no quote, or there are several ways.
    static func numberFormat(_ code: String) -> String? {
        var found: Set<String> = []
        let bytes = Array(code.utf8)
        let quote = UInt8(ascii: "\"")
        for index in bytes.indices.dropLast(2)
        where bytes[index] == quote && bytes[index + 1] == quote && bytes[index + 2] != quote
            && bytes[index + 2] != UInt8(ascii: ";")
        {
            let better = String(decoding: bytes[..<index] + bytes[(index + 1)...], as: UTF8.self)
            if !StyleOpeningCheck.hasOpenQuote(better), !hasStrayLetters(better) { found.insert(better) }
        }
        return found.count == 1 ? found.first : nil
    }

    /// Letters outside the quotes that mean nothing in a number format: a text that lost its quotes.
    private static func hasStrayLetters(_ code: String) -> Bool {
        var rest = Substring(plainPart(of: code).lowercased())
        while let first = rest.first {
            if let word = ["general", "am/pm", "a/p", "e+", "e-"].first(where: rest.hasPrefix) {
                rest = rest.dropFirst(word.count)
            } else {
                if first.isLetter, !"ymdhsbgnea".contains(first) { return true }
                rest.removeFirst()
            }
        }
        return false
    }

    /// The code without texts, brackets and escaped characters, as `StyleOpeningCheck.hasOpenQuote` reads it.
    private static func plainPart(of code: String) -> String {
        var plain = ""
        var rest = Substring(code)
        while let first = rest.popFirst() {
            switch first {
            case "\"": rest = rest.drop { $0 != "\"" }.dropFirst()
            case "\\", "_", "*": rest = rest.dropFirst()
            case "[":
                if let close = rest.firstIndex(of: "]") { rest = rest[rest.index(after: close)...] }
            default: plain.append(first)
            }
        }
        return plain
    }

    // MARK: references

    /// `Data!$A$1;Data!$C$1` → `Data!$A$1,Data!$C$1`; nil: something of it is no area.
    static func areas(_ body: String) -> String? {
        var pieces = [[UInt8]()]
        var quote: UInt8?
        var depth = 0
        for byte in body.utf8 {
            if let open = quote {
                if byte == open { quote = nil }
            } else {
                switch byte {
                case UInt8(ascii: "\""), UInt8(ascii: "'"): quote = byte
                case UInt8(ascii: "{"), UInt8(ascii: "["), UInt8(ascii: "("): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"), UInt8(ascii: ")"): depth -= 1
                case UInt8(ascii: ";") where depth == 0, UInt8(ascii: ",") where depth == 0:
                    pieces.append([])
                    continue
                default: break
                }
            }
            pieces[pieces.count - 1].append(byte)
        }
        let texts = pieces.map { String(decoding: $0, as: UTF8.self) }
        guard quote == nil, depth == 0, texts.allSatisfy(isArea) else { return nil }
        return texts.joined(separator: ",")
    }

    /// `$A$1:$B$2`, `Data!$A:$A`, `'My data'!$A$1`.
    static func isArea(_ text: String) -> Bool {
        var rest = Substring(text)
        if rest.first == "'" {
            var hasEnd = false
            rest.removeFirst()
            while let next = rest.popFirst() {
                guard next == "'" else { continue }
                if rest.first == "'" {
                    rest.removeFirst()
                } else {
                    hasEnd = true
                    break
                }
            }
            guard hasEnd, rest.popFirst() == "!" else { return false }
        } else if let mark = rest.firstIndex(of: "!") {
            guard mark > rest.startIndex,
                rest[..<mark].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
            else { return false }
            rest = rest[rest.index(after: mark)...]
        }
        return KeepAreas.area(String(rest)) != nil
    }

    /// `#REF!!$A$2:$A$4`: nothing but a reference to a sheet that was lost.
    static func isLostArea(_ text: String) -> Bool {
        let mark = "#REF!!"
        return text.hasPrefix(mark) && KeepAreas.area(String(text.dropFirst(mark.count))) != nil
    }

    /// `Table1[Unit price]` → its two names; nil: more than one plain column.
    static func column(_ text: String) -> (table: String, column: String)? {
        guard let start = text.firstIndex(of: "["), text.last == "]", let first = text.first,
            first.isLetter || first == "_"
        else { return nil }
        let table = text[..<start]
        guard table.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) else { return nil }
        var rest = text[text.index(after: start)...].dropLast()
        var column = ""
        while let next = rest.popFirst() {
            switch next {
            case "[", "]", "#", "@": return nil
            case "'":
                guard let escaped = rest.popFirst() else { return nil }
                column.append(escaped)
            default: column.append(next)
            }
        }
        return column.isEmpty ? nil : (String(table), column)
    }

    /// `_x000a_` as the character it stands for.
    static func decoded(_ name: String) -> String {
        var plain = String.UnicodeScalarView()
        var at = name.startIndex
        while at < name.endIndex {
            let next = atom(at: at, in: name)
            let piece = name.unicodeScalars[at..<next.end]
            if piece.count == 7 {
                let code = String(piece.dropFirst(2).prefix(4))
                plain.append(UInt32(code, radix: 16).flatMap(Unicode.Scalar.init) ?? "\u{FFFD}")
            } else {
                plain.append(contentsOf: piece)
            }
            at = next.end
        }
        return String(plain)
    }

    /// What two names of columns are compared by: no case, no escapes, any run of spaces and breaks as one space.
    static func columnKey(_ name: String) -> [UInt8] {
        NameKey.of(decoded(name).split { $0.isWhitespace }.joined(separator: " "))
    }

    /// Whether the name stands in the text as a word of its own. `key`: of `SheetRenames.fold`.
    static func hasWord(_ text: String, _ key: [UInt8]) -> Bool {
        guard !key.isEmpty, text.utf8.count >= key.count else { return false }
        let bytes = SheetRenames.fold(text)
        guard bytes.count >= key.count else { return false }
        return (0...bytes.count - key.count).contains { start in
            guard bytes[start] == key[0], bytes[start..<start + key.count].elementsEqual(key) else { return false }
            let end = start + key.count
            return (start == 0 || !FormulaLexer.isNameByte(bytes[start - 1]))
                && (end == bytes.count || !FormulaLexer.isNameByte(bytes[end]))
        }
    }

    // MARK: totals

    /// The function a totals row has a name for (ECMA-376 Part 1, 18.18.89), if the formula is that function of the
    /// column's own data.
    static func totalsFunction(_ formula: String, table: String, column: String) -> String? {
        let functions = [
            "101": "average", "102": "countNums", "103": "count", "104": "max", "105": "min", "107": "stdDev",
            "109": "sum", "110": "var",
        ]
        let head = "subtotal("
        guard formula.lowercased().hasPrefix(head), formula.last == ")" else { return nil }
        let arguments = formula.dropFirst(head.count).dropLast()
        guard let comma = arguments.firstIndex(of: ","), let function = functions[String(arguments[..<comma])] else {
            return nil
        }
        let reference = String(arguments[arguments.index(after: comma)...])
        // inside its own table a formula may leave the name of the table out
        let full = reference.hasPrefix("[") ? "_" + reference : reference
        guard let found = Self.column(full), columnKey(found.column) == columnKey(column),
            reference.hasPrefix("[") || NameKey.of(found.table) == NameKey.of(table)
        else { return nil }
        return function
    }

    // MARK: errors

    /// Names of errors as a program with a German or a Russian interface writes them.
    static let foreignErrors = [
        "#NV": "#N/A", "#BEZUG!": "#REF!", "#WERT!": "#VALUE!", "#ZAHL!": "#NUM!", "#Н/Д": "#N/A", "#ССЫЛКА!": "#REF!",
        "#ИМЯ?": "#NAME?", "#ДЕЛ/0!": "#DIV/0!", "#ПУСТО!": "#NULL!", "#ЧИСЛО!": "#NUM!", "#ЗНАЧ!": "#VALUE!",
    ]
}
