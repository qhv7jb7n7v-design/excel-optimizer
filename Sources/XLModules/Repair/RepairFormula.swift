// New texts for formulas: another name of a sheet (8), a sheet in front of an address (13), rounding (14). Everything
// goes by the tokens of `FormulaLexer`; what they do not tell for certain is not corrected.

import XLCore
import XLPackage

/// A formula as tokens and bytes.
struct RepairFormula {
    let bytes: [UInt8]
    let tokens: [FormulaToken]

    init(_ text: String) {
        bytes = Array(text.utf8)
        tokens = FormulaLexer.tokens(of: text)
    }

    private func isByte(_ token: Int, _ character: Unicode.Scalar) -> Bool {
        guard tokens.indices.contains(token) else { return false }
        let range = tokens[token].range
        return range.count == 1 && UInt32(bytes[range.lowerBound]) == character.value
    }

    func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

    /// The formula with other bytes in some places; `pieces` in order.
    private func replacing(_ pieces: [(range: Range<Int>, text: String)]) -> String {
        var out: [UInt8] = []
        var last = 0
        for piece in pieces {
            out += bytes[last..<piece.range.lowerBound]
            out += piece.text.utf8
            last = piece.range.upperBound
        }
        out += bytes[last...]
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: 8

    /// `Data!`, `'My data'!`, `Jan:Dec!`, of this workbook or another one.
    struct SheetPrefix {
        /// Without the `!`, with the quotes.
        let range: Range<Int>
        /// One, or both ends of `Jan:Dec`; without the quotes and with single apostrophes.
        let names: [String]
        let isQuoted: Bool
        let isExternal: Bool
    }

    var sheetPrefixes: [SheetPrefix] {
        var found: [SheetPrefix] = []
        var index = 0
        while index < tokens.count {
            guard case .sheetName(let isQuoted) = tokens[index].kind else {
                index += 1
                continue
            }
            let first = index
            var ends = [tokens[first].range]
            if isByte(first + 1, ":"), first + 2 < tokens.count, case .sheetName(isQuoted) = tokens[first + 2].kind {
                ends.append(tokens[first + 2].range)
                index += 2
            }
            index += 1
            let quote = isQuoted ? 1 : 0
            // the book stands inside the quotes, or before them
            var before = first - 1
            var isExternal = isBook(before)
            if isQuoted, isByte(before, "'") {
                before -= 1
                isExternal = isBook(before)
            }
            let lower = (isExternal ? tokens[first].range.lowerBound : ends[0].lowerBound - quote)
            let upper = (ends.last?.upperBound ?? ends[0].upperBound) + quote
            guard lower >= 0, upper <= bytes.count else { continue }
            found.append(
                SheetPrefix(
                    range: lower..<upper,
                    names: ends.map { isQuoted ? text($0).replacing("''", with: "'") : text($0) },
                    isQuoted: isQuoted, isExternal: isExternal))
        }
        return found
    }

    /// `[1]`, `C:\[Book.xlsx]`.
    private func isBook(_ token: Int) -> Bool {
        guard tokens.indices.contains(token) else { return false }
        return tokens[token].kind == .externalPath
            || isByte(token, "]") && token > 0 && tokens[token - 1].kind == .externalIndex
    }

    /// With new names of sheets of this workbook. nil: none of them stands there.
    func renaming(_ newName: (String) -> String?) -> String? {
        var pieces: [(Range<Int>, String)] = []
        for prefix in sheetPrefixes where !prefix.isExternal {
            guard prefix.names.contains(where: { newName($0) != nil }) else { continue }
            let names = prefix.names.map { newName($0) ?? $0 }
            var better = names.joined(separator: ":")
            if prefix.isQuoted || names.contains(where: Self.needsQuotes) {
                better = "'" + better.replacing("'", with: "''") + "'"
            }
            pieces.append((prefix.range, better))
        }
        return pieces.isEmpty ? nil : replacing(pieces)
    }

    /// The text constants, without the quotes.
    var strings: [String] { tokens.filter { $0.kind == .string }.map { text($0.range) } }

    /// The formula without text constants, sheets of other workbooks and columns of tables: a name that is still
    /// there was not understood.
    var remainder: String {
        var pieces = tokens.filter { [.string, .structuredColumn, .externalPath].contains($0.kind) }.map(\.range)
        pieces += sheetPrefixes.filter(\.isExternal).map(\.range)
        return replacing(pieces.sorted { $0.lowerBound < $1.lowerBound }.map { ($0, "") })
    }

    /// Whether a name of a sheet has to stand in quotes in front of `!`.
    static func needsQuotes(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || first.properties.isAlphabetic,
            name.unicodeScalars.allSatisfy({
                $0 == "_" || $0 == "." || $0.properties.isAlphabetic || $0.properties.numericType != nil
            })
        else { return true }
        return FormulaLexer.isCell(Array(name.utf8)[...]) || isRowColumn(name)
    }

    /// `R1C1`, `RC`, `C12`, `r`.
    private static func isRowColumn(_ name: String) -> Bool {
        var rest = name.uppercased()[...]
        for letter in ["R", "C"] as [Character] where rest.first == letter {
            rest = rest.dropFirst().drop { ("0"..."9").contains($0) }
        }
        return rest.isEmpty
    }

    static func prefix(_ sheet: String) -> String {
        needsQuotes(sheet) ? "'" + sheet.replacing("'", with: "''") + "'!" : sheet + "!"
    }

    // MARK: 13

    enum BareCells {
        /// Before each of these offsets the name of a sheet is missing.
        case found([Int])
        /// Some of them without `$`: they move with the cell the name is used in.
        case relative
        case unclear
    }

    var bareCells: BareCells {
        var found: [Int] = []
        var isRelative = false
        var index = 0
        while index < tokens.count {
            defer { index += 1 }
            guard tokens[index].kind == .reference else { continue }
            let first = tokens[index].range
            let hasSheet = isByte(index - 1, "!")
            var corners = [first]
            if isByte(index + 1, ":"), index + 2 < tokens.count, tokens[index + 2].kind == .reference {
                corners.append(tokens[index + 2].range)
                index += 2
            }
            if hasSheet { continue }
            guard first.lowerBound == 0 || bytes[first.lowerBound - 1] != UInt8(ascii: ":"),
                corners.allSatisfy({ FormulaLexer.isCell(bytes[$0]) })
            else { return .unclear }
            for corner in corners {
                let dollar = UInt8(ascii: "$")
                if bytes[corner].first != dollar || !bytes[corner].dropFirst().contains(dollar) { isRelative = true }
            }
            found.append(first.lowerBound)
        }
        if found.isEmpty { return .unclear }
        return isRelative ? .relative : .found(found)
    }

    func inserting(_ prefix: String, at offsets: [Int]) -> String {
        replacing(offsets.map { ($0..<$0, prefix) })
    }

    // MARK: 14

    enum Rounding {
        case fine
        /// `FLOOR(x, 1, 0)` → `_xlfn.FLOOR.MATH(x, 1, 0)`, every such call of the formula.
        case better(String)
        /// No argument, or more than three.
        case unclear
    }

    var rounding: Rounding {
        var pieces: [(Range<Int>, String)] = []
        for (index, token) in tokens.enumerated() where token.kind == .function {
            let name = text(token.range).uppercased()
            guard name == "FLOOR" || name == "CEILING", let count = argumentCount(after: index), count != 2 else {
                continue
            }
            guard count == 1 || count == 3 else { return .unclear }
            pieces.append((token.range, "_xlfn.\(name).MATH"))
        }
        return pieces.isEmpty ? .fine : .better(replacing(pieces))
    }

    /// 0: nothing stands between the parentheses. nil: they do not close.
    private func argumentCount(after function: Int) -> Int? {
        var depth = 0
        var commas = 0
        var isFilled = false
        for index in tokens.indices.dropFirst(function + 1) where tokens[index].kind != .whitespace {
            let isOpen = isByte(index, "(") || isByte(index, "{") || isByte(index, "[")
            if isByte(index, ")") || isByte(index, "}") || isByte(index, "]") {
                depth -= 1
                if depth == 0 { return isFilled || commas > 0 ? commas + 1 : 0 }
            } else if depth == 1, isByte(index, ",") {
                commas += 1
            } else if depth > 0 {
                isFilled = true
            }
            if isOpen { depth += 1 }
        }
        return nil
    }
}
