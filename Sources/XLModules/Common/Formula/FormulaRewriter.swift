import XLCore

/// What a formula rewrite replaces. Each closure takes the text the way the formula means it (without the quotes and
/// without the escapes of the notation) and returns the new text; a closure that is nil leaves its tokens as they are.
/// References, function names, error literals, operators, table names and defined names are never replaced.
struct FormulaReplacements {
    /// A string literal: `"a""b"` is given as `a"b`.
    var string: ((String) -> String)?
    /// A numeric literal as written: `1.5E-3`. The result must read as one number again.
    var number: ((String) -> String)?
    /// A sheet name: `'Sheet ''1'''` is given as `Sheet '1'`. An unquoted name stays unquoted, so its replacement
    /// must be a valid unquoted name (letters, digits, `_`, `.`, `\`, not a cell reference).
    var sheetName: ((String) -> String)?
    /// A column of a structured reference: `Table1[Col '#1]` is given as `Col #1`.
    var column: ((String) -> String)?
    /// The path of an old-style external reference: `C:\dir\[Book.xlsx]`.
    var externalPath: ((String) -> String)?

    init(
        string: ((String) -> String)? = nil, number: ((String) -> String)? = nil,
        sheetName: ((String) -> String)? = nil, column: ((String) -> String)? = nil,
        externalPath: ((String) -> String)? = nil
    ) {
        self.string = string
        self.number = number
        self.sheetName = sheetName
        self.column = column
        self.externalPath = externalPath
    }
}

enum FormulaRewriteError: Error, Equatable {
    /// The replacement of a sheet name cannot stand where the name stood: empty, or not a valid unquoted name.
    case unusableSheetName(String)
    /// The replacement of a number does not read as one numeric literal.
    case unusableNumber(String)
    /// The replacement of a column or a path is empty.
    case unusableText(String)
}

extension FormulaLexer {
    /// The formula with the replacements applied; everything else is copied byte for byte. With no closure set, the
    /// result is the formula itself.
    static func rewrite(_ formula: String, _ replacements: FormulaReplacements) throws -> String {
        let bytes = Array(formula.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var code = FunctionCode.none
        for token in tokens(of: formula) {
            let raw = Array(bytes[token.range])
            let keepsCode = code.step(token.kind, raw)
            let replaced: [UInt8]
            switch token.kind {
            case .number where keepsCode:
                replaced = raw
            case .string:
                replaced =
                    replacements.string.map { Array(escapeQuotes($0(unescapeQuotes(raw)), quote: 34).utf8) } ?? raw
            case .number:
                if let f = replacements.number {
                    let text = f(String(decoding: raw, as: UTF8.self))
                    let again = tokens(of: text)
                    guard again.count == 1, again[0].kind == .number else {
                        throw FormulaRewriteError.unusableNumber(text)
                    }
                    replaced = Array(text.utf8)
                } else {
                    replaced = raw
                }
            case .sheetName(let quoted):
                guard let f = replacements.sheetName else {
                    replaced = raw
                    break
                }
                let name = f(quoted ? unescapeQuotes(raw, quote: 39) : String(decoding: raw, as: UTF8.self))
                if quoted {
                    guard !name.isEmpty else { throw FormulaRewriteError.unusableSheetName(name) }
                    replaced = Array(escapeQuotes(name, quote: 39).utf8)
                } else {
                    let nameBytes = Array(name.utf8)
                    guard !nameBytes.isEmpty, nameBytes.allSatisfy(isNameByte), !FormulaLexer.isCell(nameBytes[...]),
                        tokens(of: name + "!").first?.kind == .sheetName(quoted: false)
                    else { throw FormulaRewriteError.unusableSheetName(name) }
                    replaced = nameBytes
                }
            case .structuredColumn:
                guard let f = replacements.column else {
                    replaced = raw
                    break
                }
                let name = f(unescapeColumn(raw))
                guard !name.isEmpty else { throw FormulaRewriteError.unusableText(name) }
                replaced = Array(escapeColumn(name).utf8)
            case .externalPath:
                guard let f = replacements.externalPath else {
                    replaced = raw
                    break
                }
                let text = f(String(decoding: raw, as: UTF8.self))
                guard !text.isEmpty else { throw FormulaRewriteError.unusableText(text) }
                replaced = Array(text.utf8)
            default:
                replaced = raw
            }
            out.append(contentsOf: replaced)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Where the lexer stands relative to the leading arguments of a function whose first arguments are codes, not
    /// data: the function of `SUBTOTAL(109, …)` (ECMA-376 Part 1, 18.17.7, SUBTOTAL) and the function and the
    /// options of `_xlfn.AGGREGATE(9, 4, …)` (a function of Excel 2010, not in ECMA-376; не проверено по MS-XLSX).
    /// A total row of a table holds `SUBTOTAL` with the code of its `totalsRowFunction`; Excel does not open a copy
    /// whose code is changed (L3 0.2.1, p110 and p112).
    private enum FunctionCode {
        /// Outside such a call; inside one, `codes` is how many leading literal arguments stay.
        case none
        case function(codes: Int)
        case argument(index: Int, codes: Int)
        case afterCode(index: Int, codes: Int)

        private static func codes(of name: [UInt8]) -> Int {
            switch String(decoding: name, as: UTF8.self).uppercased() {
            case "SUBTOTAL": 1
            case "AGGREGATE", "_XLFN.AGGREGATE": 2
            default: 0
            }
        }

        /// Moves past the token; true when the token is one of the codes.
        mutating func step(_ kind: FormulaToken.Kind, _ raw: [UInt8]) -> Bool {
            switch (self, kind) {
            case (_, .function):
                let codes = Self.codes(of: raw)
                self = codes > 0 ? .function(codes: codes) : .none
            case (.function(let codes), .op) where raw == [UInt8(ascii: "(")]:
                self = .argument(index: 0, codes: codes)
            case (.argument, .whitespace), (.afterCode, .whitespace):
                break
            case (.argument(let index, let codes), .number):
                self = .afterCode(index: index, codes: codes)
                return true
            case (.afterCode(let index, let codes), .op) where raw == [UInt8(ascii: ",")] && index + 1 < codes:
                self = .argument(index: index + 1, codes: codes)
            default:
                self = .none
            }
            return false
        }
    }

    /// `""` → `"` (or `''` → `'`).
    private static func unescapeQuotes(_ raw: [UInt8], quote: UInt8 = 34) -> String {
        var out: [UInt8] = []
        var k = 0
        while k < raw.count {
            out.append(raw[k])
            k += (raw[k] == quote && k + 1 < raw.count && raw[k + 1] == quote) ? 2 : 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func escapeQuotes(_ text: String, quote: UInt8) -> String {
        var out: [UInt8] = []
        for byte in text.utf8 {
            out.append(byte)
            if byte == quote { out.append(byte) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static let columnSpecials: [UInt8] = [
        UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "#"), UInt8(ascii: "'"),
    ]

    /// `'#` → `#`: the escape of the notation of structured references.
    private static func unescapeColumn(_ raw: [UInt8]) -> String {
        var out: [UInt8] = []
        var k = 0
        while k < raw.count {
            if raw[k] == UInt8(ascii: "'"), k + 1 < raw.count { k += 1 }
            out.append(raw[k])
            k += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func escapeColumn(_ text: String) -> String {
        var out: [UInt8] = []
        for byte in text.utf8 {
            if columnSpecials.contains(byte) { out.append(UInt8(ascii: "'")) }
            out.append(byte)
        }
        return String(decoding: out, as: UTF8.self)
    }
}
