/// The way back, for the check of a copy adapted from Google Sheets (ADR-0015, item 4): was the new formula made from
/// the old one by a rule of card GSHEET-002, and what is lost by it? Both formulas are read side by side. Nothing of the
/// module, its tables or the lexer is used, so a mistake there does not repeat itself here.
enum GoogleFormulaCheck {
    /// The saved value of a cell with a formula.
    enum Saved: Equatable {
        case number(String)
        case text(String)
        case boolean(Bool)
        case error(String)
    }

    /// What was done to a formula, the mildest first: the last one gives the line its kind.
    enum Step: Int, Comparable {
        case prefix, argument, order, braces

        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    /// `step` nil: the two are the same.
    struct Rewrite: Equatable {
        let loss: ContentLoss
        let step: Step?
        var consequences: Set<ContentConsequence> = []
    }

    /// `IFERROR(__xludf.DUMMYFUNCTION("source"),constant)`: what Google writes for a formula Excel has no function for.
    struct StandIn: Equatable {
        /// The formula as it was in Google.
        let source: String
        /// Another cell of a result: there never was a formula in it.
        let isRest: Bool
        let constant: Saved
    }

    /// nil: the new formula is none of the old one, or was left half done.
    static func rewrite(from old: String, to new: String) -> Rewrite? {
        guard let old = GoogleFormulaReader.read(old), let new = GoogleFormulaReader.read(new) else { return nil }
        var match = GoogleFormulaMatch()
        guard match.same(old, new, []) else { return nil }
        return Rewrite(loss: match.loss, step: match.step, consequences: match.consequences)
    }

    /// The loss of a formula that became a value.
    ///
    /// Of a stand-in the caller has to know that no name and no macro is called `DUMMYFUNCTION`, and that no formula
    /// asks this cell whether it holds one: `FrozenFormulas`.
    static func loss(from old: String, saved: Saved, to new: Saved) -> ContentLoss? {
        guard let stand = standIn(old) else {
            // the value of a living formula: only as it was, an error is none, and Excel has to have a reason
            if case .error = saved { return nil }
            return saved == new && isForeign(old) ? .formula : nil
        }
        switch (stand.constant, saved) {
        case (.number(let a), .number(let b)): guard let a = Double(a), a == Double(b) else { return nil }
        default: guard stand.constant == saved else { return nil }
        }
        if case .text(let text) = saved, case .error(let error) = new {
            let known = ["#N/A", "#REF!", "#VALUE!", "#DIV/0!", "#NAME?", "#NUM!", "#NULL!"]
            return text == error && known.contains(text) ? .data : nil
        }
        guard saved == new else { return nil }
        return stand.isRest ? ContentLoss.none : .formula
    }

    /// Something in the formula is not written the way Excel wants it.
    private static func isForeign(_ formula: String) -> Bool {
        GoogleFormulaReader.read(formula).map(GoogleFormulaMatch.isForeign) ?? false
    }

    /// `IFERROR(__xludf.DUMMYFUNCTION("…"),constant)`, byte for byte.
    static func standIn(_ formula: String) -> StandIn? {
        let head = "IFERROR(__xludf.DUMMYFUNCTION(\""
        guard formula.hasPrefix(head), formula.hasSuffix(")") else { return nil }
        let rest = Array(formula.utf8.dropFirst(head.utf8.count).dropLast())
        guard let quote = closingQuote(rest, from: 0), rest[quote...].starts(with: "\"),".utf8) else { return nil }
        let source = String(decoding: rest[..<quote], as: UTF8.self).replacing("\"\"", with: "\"")
        func found(_ constant: Saved) -> StandIn {
            StandIn(source: source, isRest: source == "\"COMPUTED_VALUE\"", constant: constant)
        }
        let constant = Array(rest[(quote + 3)...])
        if constant.first == UInt8(ascii: "\"") {
            guard closingQuote(constant, from: 1) == constant.count - 1 else { return nil }
            let text = String(decoding: constant[1..<(constant.count - 1)], as: UTF8.self)
            return found(.text(text.replacing("\"\"", with: "\"")))
        }
        let text = String(decoding: constant, as: UTF8.self)
        if text == "TRUE" || text == "FALSE" { return found(.boolean(text == "TRUE")) }
        // `Double` would also read `nan`, `0x1p3` and `infinity`
        guard text.utf8.allSatisfy({ "0123456789.+-Ee".utf8.contains($0) }), Double(text)?.isFinite == true else {
            return nil
        }
        return found(.number(text))
    }

    private static func closingQuote(_ bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "\"") {
                guard index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\"") else { return index }
                index += 1
            }
            index += 1
        }
        return nil
    }
}

private indirect enum GoogleFormulaNode: Equatable {
    /// Letters, digits, `_ . $ \ ?` and all outside ASCII: a name, a number, an address.
    case word(String)
    /// A string, a name in quotes, something in square brackets, a blank or a sign.
    case other(String)
    case call(String, [[GoogleFormulaNode]])
    case parentheses([[GoogleFormulaNode]])
    /// Rows of cells.
    case braces([[[GoogleFormulaNode]]])
}

private struct GoogleFormulaReader {
    private let bytes: [UInt8]
    private var index = 0
    private var depth = 0

    /// nil: the brackets or the quotes do not match, or it is nested deeper than Excel allows.
    static func read(_ formula: String) -> [GoogleFormulaNode]? {
        var reader = GoogleFormulaReader(bytes: Array(formula.utf8))
        guard let nodes = reader.nodes(until: []), reader.index == reader.bytes.count else { return nil }
        return nodes
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    /// Stops in front of one of the signs.
    private mutating func nodes(until ends: Set<UInt8>) -> [GoogleFormulaNode]? {
        var found: [GoogleFormulaNode] = []
        while index < bytes.count, !ends.contains(bytes[index]) {
            let start = index
            switch bytes[index] {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard skipQuoted() else { return nil }
                found.append(.other(text(from: start)))
            case UInt8(ascii: "["):
                guard skipBrackets() else { return nil }
                found.append(.other(text(from: start)))
            case UInt8(ascii: "("):
                guard let rows = list(closedBy: UInt8(ascii: ")"), rows: false) else { return nil }
                let arguments = rows.first ?? []
                if case .word(let name) = found.last {
                    found[found.count - 1] = .call(name, arguments)
                } else {
                    found.append(.parentheses(arguments))
                }
            case UInt8(ascii: "{"):
                guard let rows = list(closedBy: UInt8(ascii: "}"), rows: true) else { return nil }
                found.append(.braces(rows))
            case UInt8(ascii: ")"), UInt8(ascii: "}"), UInt8(ascii: "]"): return nil
            case let byte where Self.isWord(byte):
                while index < bytes.count, Self.isWord(bytes[index]) { index += 1 }
                found.append(.word(text(from: start)))
            default:
                index += 1
                found.append(.other(text(from: start)))
            }
        }
        return found
    }

    private mutating func list(closedBy end: UInt8, rows: Bool) -> [[[GoogleFormulaNode]]]? {
        depth += 1
        defer { depth -= 1 }
        guard depth <= 64 else { return nil }
        let comma = UInt8(ascii: ",")
        let semicolon = UInt8(ascii: ";")
        let ends: Set<UInt8> = rows ? [end, comma, semicolon] : [end, comma]
        var found: [[[GoogleFormulaNode]]] = [[]]
        repeat {
            if index < bytes.count, bytes[index] == semicolon { found.append([]) }
            index += 1
            guard let item = nodes(until: ends), index < bytes.count else { return nil }
            found[found.count - 1].append(item)
        } while bytes[index] != end
        index += 1
        return found
    }

    private mutating func skipQuoted() -> Bool {
        let quote = bytes[index]
        index += 1
        while index < bytes.count {
            index += 1
            if bytes[index - 1] == quote {
                guard index < bytes.count, bytes[index] == quote else { return true }
                index += 1
            }
        }
        return false
    }

    private mutating func skipBrackets() -> Bool {
        var open = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "'") {
                index += 1
            } else if byte == UInt8(ascii: "[") {
                open += 1
            } else if byte == UInt8(ascii: "]") {
                open -= 1
                if open == 0 { return true }
            }
        }
        return false
    }

    private func text(from start: Int) -> String { String(decoding: bytes[start..<index], as: UTF8.self) }

    private static func isWord(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122, 0x80...: true
        default: "_.$\\?".utf8.contains(byte)
        }
    }
}

private struct GoogleFormulaMatch {
    private(set) var loss = ContentLoss.none
    private(set) var step: GoogleFormulaCheck.Step?
    private(set) var consequences: Set<ContentConsequence> = []

    private typealias Node = GoogleFormulaNode
    private typealias Argument = [GoogleFormulaNode]

    private static let plain = names(
        """
        MINIFS MAXIFS IFS SWITCH SEQUENCE LET LAMBDA MAP REDUCE SCAN BYROW BYCOL MAKEARRAY XLOOKUP XMATCH IFNA XOR DAYS
        ISOWEEKNUM UNICHAR UNICODE ISFORMULA CEILING.MATH FLOOR.MATH FORECAST.LINEAR COVARIANCE.P COVARIANCE.S
        MODE.MULT MODE.SNGL NORM.DIST NORM.INV NORM.S.DIST NORM.S.INV PERCENTILE.EXC PERCENTILE.INC QUARTILE.EXC
        QUARTILE.INC RANK.AVG RANK.EQ STDEV.P STDEV.S VAR.P VAR.S
        """)
    /// The answer may differ from that of Google.
    private static let noticeable = names(
        """
        TEXTJOIN CONCAT UNIQUE FORMULATEXT VSTACK HSTACK TOCOL TOROW TAKE DROP CHOOSECOLS CHOOSEROWS WRAPROWS WRAPCOLS
        """)
    /// What the answer of Excel differs in; all other functions of `noticeable` make zeros of blank cells.
    private static let differences: [String: Set<ContentConsequence>] = [
        "TEXTJOIN": [.numbersInText], "CONCAT": [.numbersInText], "FORMULATEXT": [.formulaLanguage],
        "UNIQUE": [.letterCase, .blankIsZero],
    ]
    /// The fewest and the most arguments, where Excel does not take any number from one up.
    private static let limits: [(least: Int, most: Int, names: Set<String>)] = [
        (1, 1, names("ISFORMULA FORMULATEXT UNICHAR UNICODE ISOWEEKNUM NORM.S.INV")),
        (1, 3, names("UNIQUE TOCOL TOROW CEILING.MATH FLOOR.MATH")), (1, 4, ["SEQUENCE"]),
        (
            2, 2,
            names(
                """
                IFNA DAYS NORM.S.DIST COVARIANCE.P COVARIANCE.S PERCENTILE.EXC PERCENTILE.INC QUARTILE.EXC
                QUARTILE.INC BYROW BYCOL
                """)
        ), (2, 3, names("TAKE DROP WRAPROWS WRAPCOLS RANK.AVG RANK.EQ")), (2, 4, ["XMATCH"]),
        (2, 255, names("IFS MAP CHOOSECOLS CHOOSEROWS")),
        (3, 3, names("MAKEARRAY REDUCE SCAN NORM.INV FORECAST.LINEAR")), (3, 6, ["XLOOKUP"]),
        (3, 255, names("MINIFS MAXIFS SWITCH TEXTJOIN")), (4, 4, ["NORM.DIST"]),
    ]
    /// Excel does not open a workbook with these written the way of Google.
    private static let closing: Set<String> = ["SORT", "FILTER"]

    private static func names(_ text: String) -> Set<String> {
        Set(text.split { $0 == " " || $0 == "\n" }.map(String.init))
    }

    private mutating func add(_ loss: ContentLoss, _ step: GoogleFormulaCheck.Step) -> Bool {
        self.loss = max(self.loss, loss)
        self.step = max(self.step ?? step, step)
        return true
    }

    /// Whether Excel takes this function with so many arguments. `f()` has one, and it is empty.
    private static func takes(_ name: String, _ arguments: [Argument]) -> Bool {
        let count = arguments.count == 1 && trimmed(arguments[0]).isEmpty ? 0 : arguments.count
        let limit = limits.first { $0.names.contains(name) }
        guard count >= limit?.least ?? 1, count <= limit?.most ?? 255 else { return false }
        if name == "IFS" { return count.isMultiple(of: 2) }
        return !(name == "MINIFS" || name == "MAXIFS") || !count.isMultiple(of: 2)
    }

    /// - Parameter scope: the parameters seen here, in lower case.
    mutating func same(_ old: [GoogleFormulaNode], _ new: [GoogleFormulaNode], _ scope: Set<String>) -> Bool {
        var next = 0
        for node in old {
            guard next < new.count else { return false }
            switch node {
            case .word(let text):
                guard case .word(let changed) = new[next] else { return false }
                let isParameter = scope.contains(text.lowercased())
                guard changed == (isParameter ? "_xlpm." + text : text) else { return false }
                if isParameter { _ = add(.none, .prefix) }
            case .other: guard new[next] == node else { return false }
            case .parentheses(let items):
                guard case .parentheses(let changed) = new[next], same(items, changed, scope) else { return false }
            case .call(let name, let arguments):
                guard case .call(let changed, let others) = new[next], !scope.contains(name.lowercased()),
                    sameCall((name, arguments), (changed, others), scope)
                else { return false }
            case .braces(let rows):
                if !Self.hasReferences(rows) {
                    guard new[next] == node else { return false }
                } else if case .call(let name, let arguments) = new[next], rows.count > 1 || rows[0].count > 1 {
                    guard isStack(name, arguments, of: rows) else { return false }
                } else {
                    // `{A1:B2}`: only the braces go
                    let item = Self.trimmed(rows[0][0])
                    guard rows.count == 1, rows[0].count == 1, Self.size(item) != nil else { return false }
                    let end = next + rows[0][0].count
                    guard end <= new.count, Array(new[next..<end]) == rows[0][0] else { return false }
                    next = end
                    consequences.insert(.blankIsZero)
                    _ = add(.formula, .braces)
                    continue
                }
            }
            next += 1
        }
        return next == new.count
    }

    private mutating func same(_ old: [Argument], _ new: [Argument], _ scope: Set<String>) -> Bool {
        guard old.count == new.count else { return false }
        for (a, b) in zip(old, new) where !same(a, b, scope) { return false }
        return true
    }

    /// Whether Excel would not take it as it is, or would answer otherwise than Google did: only then a value may stand
    /// in its place.
    static func isForeign(_ nodes: [GoogleFormulaNode]) -> Bool {
        nodes.contains { node in
            switch node {
            case .word, .other: return false
            case .parentheses(let items): return items.contains(where: isForeign)
            case .braces(let rows): return hasReferences(rows)
            case .call(let name, let arguments):
                let name = name.uppercased()
                let single = ["INDEX", "ROUND", "ROUNDUP", "ROUNDDOWN", "CEILING", "FLOOR", "IFERROR"]
                return closing.contains(name) || plain.contains(name) || noticeable.contains(name)
                    || ["TEXT", "_XLFN.LAMBDA", "_XLFN.LET"].contains(name)
                    || arguments.count == 1 && single.contains(name) || arguments.contains(where: isForeign)
            }
        }
    }

    // MARK: calls

    private mutating func sameCall(
        _ old: (name: String, arguments: [Argument]), _ new: (name: String, arguments: [Argument]),
        _ scope: Set<String>
    ) -> Bool {
        var name = old.name.uppercased()
        if Self.closing.contains(name) {
            return name == "SORT" && new.name == "_xlfn._xlws." + old.name
                && sameSort(old.arguments, new.arguments, scope)
        }
        if Self.plain.contains(name) || Self.noticeable.contains(name) {
            guard new.name == "_xlfn." + old.name, Self.takes(name, new.arguments) else { return false }
            _ = add(Self.noticeable.contains(name) ? .noticeable : .none, .prefix)
            if Self.noticeable.contains(name) { consequences.formUnion(Self.differences[name] ?? [.blankIsZero]) }
        } else {
            guard new.name == old.name else { return false }
            if name.hasPrefix("_XLFN.") { name = String(name.dropFirst(6)) }
        }
        if name == "LAMBDA" || name == "LET" {
            return sameNames(isLet: name == "LET", old.arguments, new.arguments, scope)
        }
        if old.arguments.count == 1, !Self.trimmed(old.arguments[0]).isEmpty {
            let missing: (argument: Argument, loss: ContentLoss)? =
                switch name {
                case "ROUND", "ROUNDUP", "ROUNDDOWN": ([.word("0")], .none)
                case "CEILING", "FLOOR": ([.word("1")], .none)
                case "IFERROR": ([.other("\"\"")], .formula)
                // written with the prefix by somebody else it stays as it is
                case "IFNA" where new.name != old.name: ([.other("\"\"")], .formula)
                case "NORM.S.DIST" where new.name != old.name: ([.word("TRUE")], .none)
                default: nil
                }
            if let missing {
                if missing.loss == .formula { consequences.insert(.emptyText) }
                return new.arguments.count == 2 && new.arguments[1] == missing.argument && add(missing.loss, .argument)
                    && same(old.arguments[0], new.arguments[0], scope)
            }
            if name == "INDEX" { return false }
        }
        return same(old.arguments, new.arguments, scope)
    }

    private mutating func sameSort(_ old: [Argument], _ new: [Argument], _ scope: Set<String>) -> Bool {
        guard old.count % 2 == 1, let source = new.first, same(old[0], source, scope), add(.noticeable, .prefix) else {
            return false
        }
        consequences.formUnion([.textOrder, .blankIsZero])
        if old.count == 1 { return new.count == 1 }
        guard new.count == 3 else { return false }
        var columns: [Argument] = []
        var signs: [Argument] = []
        for index in stride(from: 1, to: old.count, by: 2) {
            guard case .word(let column) = Self.only(old[index]), column.utf8.allSatisfy({ 48...57 ~= $0 }),
                case .word(let order) = Self.only(old[index + 1])
            else { return false }
            columns.append([.word(column)])
            switch order.uppercased() {
            case "TRUE", "1": signs.append([.word("1")])
            case "FALSE", "0": signs.append([.other("-"), .word("1")])
            default: return false
            }
        }
        if columns.count > 1 {
            return Self.trimmed(new[1]) == [.braces([columns])] && Self.trimmed(new[2]) == [.braces([signs])]
                && add(.formula, .order)
        }
        guard new[1] == old[1] else { return false }
        if signs[0].count == 1 { return new[2] == old[2] }
        return Self.trimmed(new[2]) == signs[0] && add(.formula, .order)
    }

    /// `LAMBDA(a, b, body)` and `LET(name, value, …, body)`.
    private mutating func sameNames(
        isLet: Bool, _ old: [Argument], _ new: [Argument], _ outer: Set<String>
    ) -> Bool {
        guard old.count == new.count, let body = old.last, let changed = new.last,
            !isLet || old.count % 2 == 1 && old.count > 1
        else { return false }
        var scope = outer
        for index in stride(from: 0, to: old.count - 1, by: isLet ? 2 : 1) {
            guard case .word(let name) = Self.only(old[index]), Self.isParameter(name) else { return false }
            let isWritten = name.lowercased().hasPrefix("_xlpm.")
            let expected = old[index].map { $0 == .word(name) ? Node.word(isWritten ? name : "_xlpm." + name) : $0 }
            guard new[index] == expected else { return false }
            if isLet, !same(old[index + 1], new[index + 1], scope) { return false }
            if !isWritten {
                scope.insert(name.lowercased())
                _ = add(.none, .prefix)
            }
        }
        return same(body, changed, scope)
    }

    /// Neither a cell nor a number; of the addresses in the R1C1 style `r` and `c` only.
    private static func isParameter(_ name: String) -> Bool {
        let bytes = Array(name.lowercased().utf8)
        if name.lowercased().hasPrefix("_xlpm.") { return bytes.count > 6 }
        guard let first = bytes.first, !(48...57 ~= first), !bytes.contains(where: { ".$\\?".utf8.contains($0) }),
            name.uppercased() != "TRUE", name.uppercased() != "FALSE"
        else { return false }
        let letters = bytes.prefix { 97...122 ~= $0 }.count
        if 1...3 ~= letters, letters < bytes.count, bytes[letters...].allSatisfy({ 48...57 ~= $0 }) {
            return cell(name) == nil
        }
        if bytes == [114] || bytes == [99] { return true }
        // r1c1, rc, r5c
        guard first == 114, let c = bytes.dropFirst().firstIndex(where: { !(48...57 ~= $0) }), bytes[c] == 99 else {
            return true
        }
        return !bytes[(c + 1)...].allSatisfy { 48...57 ~= $0 }
    }

    // MARK: ranges in braces

    private static func hasReferences(_ rows: [[Argument]]) -> Bool {
        !rows.joined().joined().allSatisfy { node in
            switch node {
            case .word(let text): text.utf8.first.map { 48...57 ~= $0 || $0 == 46 } ?? false || isLogical(text)
            case .other(let text): text != ":" && text != "!" && !text.hasPrefix("'") && !text.hasPrefix("[")
            case .call, .parentheses, .braces: false
            }
        }
    }

    private static func isLogical(_ text: String) -> Bool { ["TRUE", "FALSE"].contains(text.uppercased()) }

    /// `;` puts one under the other, `,` side by side; the ranges are the same and in the same order.
    private mutating func isStack(_ name: String, _ arguments: [Argument], of rows: [[Argument]]) -> Bool {
        var widths: Set<Int> = []
        for row in rows {
            let sizes = row.map { Self.size(Self.trimmed($0)) }
            guard let first = sizes[0], sizes.allSatisfy({ $0?.height == first.height }) else { return false }
            widths.insert(sizes.reduce(0) { $0 + ($1?.width ?? 0) })
        }
        guard widths.count == 1 else { return false }
        consequences.insert(.blankIsZero)
        func isRow(_ items: [Argument], _ row: [Argument]) -> Bool {
            items.map(Self.trimmed) == row.map(Self.trimmed)
        }
        if rows.count == 1 { return name == "_xlfn.HSTACK" && isRow(arguments, rows[0]) && add(.formula, .braces) }
        guard name == "_xlfn.VSTACK", arguments.count == rows.count else { return false }
        for (argument, row) in zip(arguments, rows) {
            if row.count == 1 {
                guard isRow([argument], row) else { return false }
            } else {
                guard case .call("_xlfn.HSTACK", let items) = Self.only(argument), isRow(items, row) else {
                    return false
                }
            }
        }
        return add(.formula, .braces)
    }

    private static func trimmed(_ nodes: Argument) -> Argument {
        var nodes = nodes[...]
        while case .other(let text) = nodes.first, isBlank(text) { nodes.removeFirst() }
        while case .other(let text) = nodes.last, isBlank(text) { nodes.removeLast() }
        return Array(nodes)
    }

    private static func isBlank(_ text: String) -> Bool { text.utf8.allSatisfy { [32, 9, 10, 13].contains($0) } }

    private static func only(_ argument: Argument) -> Node? {
        let nodes = trimmed(argument)
        return nodes.count == 1 ? nodes[0] : nil
    }

    /// Of `A1`, `A1:B2`, with or without a sheet in front; nil: something else.
    private static func size(_ item: Argument) -> (width: Int, height: Int)? {
        var rest = item[...]
        if rest.count > 2, rest[rest.startIndex + 1] == .other("!") {
            switch rest[rest.startIndex] {
            case .word: break
            case .other(let text): guard text.hasPrefix("'"), !text.contains("[") else { return nil }
            default: return nil
            }
            rest = rest.dropFirst(2)
        }
        guard case .word(let first) = rest.first, case .word(let last) = rest.last, let a = cell(first),
            let b = cell(last), rest.count == 1 || rest.count == 3 && rest[rest.startIndex + 1] == .other(":")
        else { return nil }
        return (max(a.column, b.column) - min(a.column, b.column) + 1, max(a.row, b.row) - min(a.row, b.row) + 1)
    }

    private static func cell(_ text: String) -> (column: Int, row: Int)? {
        var rest = text.uppercased().utf8[...]
        if rest.first == UInt8(ascii: "$") { rest.removeFirst() }
        let letters = rest.prefix { 65...90 ~= $0 }
        rest = rest.dropFirst(letters.count)
        if rest.first == UInt8(ascii: "$") { rest.removeFirst() }
        guard 1...3 ~= letters.count, 1...7 ~= rest.count, rest.allSatisfy({ 48...57 ~= $0 }) else { return nil }
        let column = letters.reduce(0) { $0 * 26 + Int($1) - 64 }
        let row = rest.reduce(0) { $0 * 10 + Int($1) - 48 }
        return column <= 16_384 && 1...1_048_576 ~= row ? (column, row) : nil
    }
}
