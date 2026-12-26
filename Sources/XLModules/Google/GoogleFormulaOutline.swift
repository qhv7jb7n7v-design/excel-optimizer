import XLCore

/// The calls and the braces of a formula, by indices of tokens.
struct GoogleFormulaOutline {
    struct Call {
        /// The token of the name, and that of the closing `)`.
        let token: Int
        fileprivate(set) var close: Int
        /// `_xlfn.`, in lower case.
        let prefix: String
        /// In capitals.
        let name: String
        fileprivate(set) var arguments: [Range<Int>] = []
    }

    struct Brace {
        let open: Int
        fileprivate(set) var close: Int
        /// Split at `;`, then at `,`.
        fileprivate(set) var rows: [[Range<Int>]] = [[]]
        fileprivate(set) var rowSeparators: [Int] = []
        fileprivate(set) var isConstant = true
    }

    private(set) var calls: [Call] = []
    private(set) var braces: [Brace] = []
    let tokens: [FormulaToken]
    private let bytes: [UInt8]

    /// More than Excel takes (64 levels). `GoogleFormulaCheck` reads by recursion and has the same limit.
    static let maxDepth = 64

    private enum Open {
        case call(Int)
        case brace(Int)
        case parenthesis, bracket
    }

    /// nil: the brackets do not match, or stand too deep.
    init?(_ formula: String, _ bytes: [UInt8]) {
        tokens = FormulaLexer.tokens(of: formula)
        self.bytes = bytes
        var open: [(kind: Open, start: Int)] = []
        for (index, token) in tokens.enumerated() {
            guard token.range.count == 1, token.kind == .op || token.kind == .syntax else {
                if token.kind == .function {
                    let (prefix, name) = Self.parts(text(index))
                    calls.append(Call(token: index, close: index, prefix: prefix, name: name))
                }
                if !Self.isConstant(token) { markBraces(open) }
                continue
            }
            let sign = bytes[token.range.lowerBound]
            switch sign {
            case UInt8(ascii: "("):
                let isCall = index > 0 && tokens[index - 1].kind == .function
                if !isCall { markBraces(open) }
                open.append((isCall ? .call(calls.count - 1) : .parenthesis, index + 1))
            case UInt8(ascii: "["): open.append((.bracket, index + 1))
            case UInt8(ascii: "{"):
                markBraces(open)
                open.append((.brace(braces.count), index + 1))
                braces.append(Brace(open: index, close: index))
            case UInt8(ascii: ","), UInt8(ascii: ";"):
                guard let last = open.last else { break }
                switch last.kind {
                case .call(let call) where sign == UInt8(ascii: ","): calls[call].arguments.append(last.start..<index)
                case .brace(let brace):
                    braces[brace].rows[braces[brace].rows.count - 1].append(last.start..<index)
                    if sign == UInt8(ascii: ";") {
                        braces[brace].rows.append([])
                        braces[brace].rowSeparators.append(index)
                    }
                default: continue
                }
                open[open.count - 1].start = index + 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                guard let last = open.popLast() else { return nil }
                switch (last.kind, sign) {
                case (.call(let call), UInt8(ascii: ")")):
                    calls[call].close = index
                    let isEmpty = calls[call].arguments.isEmpty && isBlank(last.start..<index)
                    if !isEmpty { calls[call].arguments.append(last.start..<index) }
                case (.brace(let brace), UInt8(ascii: "}")):
                    braces[brace].close = index
                    braces[brace].rows[braces[brace].rows.count - 1].append(last.start..<index)
                case (.parenthesis, UInt8(ascii: ")")), (.bracket, UInt8(ascii: "]")): break
                default: return nil
                }
            case UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "\""): break
            default: markBraces(open)
            }
            if open.count > Self.maxDepth { return nil }
        }
        guard open.isEmpty else { return nil }
    }

    /// Marks the innermost brace. Those around it hold a brace, which is no constant either.
    private mutating func markBraces(_ open: [(kind: Open, start: Int)]) {
        guard !braces.isEmpty else { return }
        for item in open.reversed() {
            if case .brace(let index) = item.kind { braces[index].isConstant = false }
        }
    }

    private static func isConstant(_ token: FormulaToken) -> Bool {
        switch token.kind {
        case .whitespace, .string, .number, .boolean, .error: true
        default: false
        }
    }

    /// `_xlfn._xlws.SORT` → `_xlfn._xlws.` and `SORT`.
    private static func parts(_ text: String) -> (prefix: String, name: String) {
        var rest = Substring(text)
        while rest.prefix(3).lowercased() == "_xl", let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
        }
        return (text[..<rest.startIndex].lowercased(), rest.uppercased())
    }

    func text(_ token: Int) -> String { String(decoding: bytes[tokens[token].range], as: UTF8.self) }

    /// Without the blanks at both ends; nil: nothing but blanks.
    func trimmed(_ range: Range<Int>) -> Range<Int>? {
        guard let first = range.first(where: { tokens[$0].kind != .whitespace }),
            let last = range.last(where: { tokens[$0].kind != .whitespace })
        else { return nil }
        return first..<(last + 1)
    }

    func isBlank(_ range: Range<Int>) -> Bool { trimmed(range) == nil }

    /// The one token of an argument.
    func single(_ range: Range<Int>) -> Int? {
        guard let inner = trimmed(range), inner.count == 1 else { return nil }
        return inner.lowerBound
    }

    /// The text of an argument that is one string and nothing else.
    func string(_ range: Range<Int>) -> String? {
        guard let inner = trimmed(range), inner.count == 3, tokens[inner.lowerBound + 1].kind == .string else {
            return nil
        }
        return text(inner.lowerBound + 1).replacing("\"\"", with: "\"")
    }

    /// The size of `A1`, `A1:B2`, `Sheet!A1:B2` or `'A sheet'!A1:B2`; nil: anything else.
    func size(_ range: Range<Int>) -> (width: Int, height: Int)? {
        guard var rest = trimmed(range) else { return nil }
        func isSign(_ index: Int, _ sign: String) -> Bool { index < rest.upperBound && text(index) == sign }
        if isSign(rest.lowerBound, "'") {
            guard rest.count > 4, case .sheetName = tokens[rest.lowerBound + 1].kind, isSign(rest.lowerBound + 2, "'"),
                isSign(rest.lowerBound + 3, "!")
            else { return nil }
            rest = (rest.lowerBound + 4)..<rest.upperBound
        } else if case .sheetName = tokens[rest.lowerBound].kind {
            guard rest.count > 2, isSign(rest.lowerBound + 1, "!") else { return nil }
            rest = (rest.lowerBound + 2)..<rest.upperBound
        }
        guard rest.count == 1 || rest.count == 3 && isSign(rest.lowerBound + 1, ":"),
            let a = cell(rest.lowerBound), let b = cell(rest.upperBound - 1)
        else { return nil }
        return (abs(a.column - b.column) + 1, abs(a.row - b.row) + 1)
    }

    func isCell(_ token: Int) -> Bool { cell(token) != nil }

    private func cell(_ token: Int) -> (column: Int, row: Int)? {
        guard tokens[token].kind == .reference, FormulaLexer.isCell(bytes[tokens[token].range]) else { return nil }
        var column = 0
        var row = 0
        for byte in bytes[tokens[token].range] where byte != UInt8(ascii: "$") {
            if 48...57 ~= byte { row = row * 10 + Int(byte - 48) } else { column = column * 26 + Int(byte & 0x1F) }
        }
        return (column, row)
    }
}
