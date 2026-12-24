// What Excel does not understand in a formula that Google Sheets wrote (card GSHEET-001, 2.2). The rules are those that
// were checked in Excel 16.118 for Mac with Russian settings, 23 and 24.12.2026.

import XLCore

struct GoogleMarks: OptionSet, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }
    init(_ kind: GoogleKind) { rawValue = 1 << UInt32(GoogleKind.allCases.firstIndex(of: kind) ?? 0) }

    static let all = GoogleKind.allCases.map { (kind: $0, mark: GoogleMarks($0)) }
    /// Excel does not open a workbook with such a formula.
    static let wontOpen = GoogleMarks([
        .init(.xlwsNoPrefix), .init(.parameterName), .init(.parameterNoPrefix), .init(.rangeInBraces),
    ])
    static let textFormats = GoogleMarks([.init(.textLetters), .init(.textError), .init(.textSilent)])
}

/// One formula: its kinds and the functions that are the reason, by names of the lists below only.
struct GoogleVerdict: Hashable, Sendable {
    var marks: GoogleMarks = []
    var functions: [String] = []

    var isEmpty: Bool { marks.isEmpty }
}

enum GoogleForms {
    /// Functions of Excel that a file has to spell with `_xlfn.` ([MS-XLSX] 2.2.2, Functions). Those checked in Excel are
    /// named in the card; statistical ones with a dot (`NORM.DIST`) are not here, how Google writes them is not known.
    static let future: Set<String> = [
        "AGGREGATE", "ANCHORARRAY", "ARRAYTOTEXT", "BYCOL", "BYROW", "CHOOSECOLS", "CHOOSEROWS", "CONCAT", "DROP",
        "EXPAND", "FILTER", "FORMULATEXT", "HSTACK", "IFNA", "IFS", "IMAGE", "ISFORMULA", "LAMBDA", "LET", "MAKEARRAY",
        "MAP", "MAXIFS", "MINIFS", "RANDARRAY", "REDUCE", "SCAN", "SEQUENCE", "SHEET", "SHEETS", "SORT", "SORTBY",
        "SWITCH", "TAKE", "TEXTAFTER", "TEXTBEFORE", "TEXTJOIN", "TEXTSPLIT", "TOCOL", "TOROW", "UNIQUE",
        "VALUETOTEXT", "VSTACK", "WRAPCOLS", "WRAPROWS", "XLOOKUP", "XMATCH", "XOR",
    ]
    static let googleOnly: Set<String> = [
        "ARRAYFORMULA", "ARRAY_CONSTRAIN", "COUNTUNIQUE", "COUNTUNIQUEIFS", "FLATTEN", "GOOGLEFINANCE",
        "GOOGLETRANSLATE", "DETECTLANGUAGE", "IMPORTDATA", "IMPORTFEED", "IMPORTHTML", "IMPORTRANGE", "IMPORTXML",
        "ISEMAIL", "ISURL", "ISDATE", "JOIN", "QUERY", "REGEXMATCH", "SORTN", "SPARKLINE", "SPLIT",
    ]
    /// Those that stand in a frozen formula; any other name may be the user's and is not repeated.
    private static let frozenNames = future.union(googleOnly).union(["REGEXEXTRACT", "REGEXREPLACE"])
    static let otherFunction = "other"

    /// - Parameter isExport: the workbook comes from Google as it is; otherwise only `_xludf.` says something.
    static func verdict(_ tokens: [FormulaToken], _ bytes: [UInt8], isExport: Bool) -> GoogleVerdict {
        let formula = Formula(tokens, bytes)
        var verdict = GoogleVerdict()
        if formula.calls.contains(where: { $0.prefix.hasSuffix("_xludf.") }) {
            verdict.marks.insert(GoogleMarks(.unknownSaved))
            verdict.functions += formula.calls.filter { $0.prefix.hasSuffix("_xludf.") }.map { known($0.name) }
        }
        if let wrapper = formula.calls.first(where: { $0.name == "__XLUDF.DUMMYFUNCTION" }) {
            let source = formula.string(wrapper.arguments.first)
            if source == "\"COMPUTED_VALUE\"" {
                verdict.marks.insert(GoogleMarks(.frozenRest))
            } else {
                verdict.marks.insert(GoogleMarks(.frozen))
                let inner = Formula(source ?? "").calls.map(\.name).filter(frozenNames.contains)
                verdict.functions += inner.isEmpty ? [otherFunction] : inner
            }
        } else if isExport {
            add(formula, to: &verdict)
        }
        verdict.functions = Array(Set(verdict.functions)).sorted()
        return verdict
    }

    private static func known(_ name: String) -> String { frozenNames.contains(name) ? name : otherFunction }

    private static func add(_ formula: Formula, to verdict: inout GoogleVerdict) {
        let plain = Set(formula.calls.filter(\.prefix.isEmpty).map(\.name))
        func mark(_ kind: GoogleKind, _ functions: Set<String> = []) {
            verdict.marks.insert(GoogleMarks(kind))
            verdict.functions += functions
        }
        // the two that need `_xlfn._xlws.`
        let sorting = plain.intersection(["SORT", "FILTER"])
        if !sorting.isEmpty { mark(.xlwsNoPrefix, sorting) }
        for call in formula.calls where call.name == "LAMBDA" || call.name == "LET" {
            let parameters = formula.parameters(of: call)
            if call.prefix.isEmpty {
                if parameters.contains(where: isRowColumn) { mark(.parameterName, [call.name]) }
            } else if parameters.contains(where: { !$0.lowercased().hasPrefix("_xl") }) {
                mark(.parameterNoPrefix, [call.name])
            }
        }
        if formula.hasRangeInBraces { mark(.rangeInBraces) }
        let google = plain.intersection(googleOnly)
        if !google.isEmpty { mark(.googleOnly, google) }
        let new = plain.intersection(future)
        if !new.isEmpty, verdict.marks.isDisjoint(with: .wontOpen) { mark(.noPrefix, new) }
        for call in formula.calls where call.name == "TEXT" && call.arguments.count == 2 {
            if let format = formula.string(call.arguments[1]), let kind = kind(ofFormat: format) { mark(kind) }
        }
    }

    /// An address in the R1C1 style that is none in the A1 style: `r`, `c`, `rc5`, `r1c1`. `r5` is both.
    static func isRowColumn(_ name: String) -> Bool {
        var rest = Substring(name.lowercased())
        if rest == "r" || rest == "c" { return true }
        guard rest.popFirst() == "r" else { return false }
        rest = rest.drop { ("0"..."9").contains($0) }
        guard rest.popFirst() == "c" else { return false }
        return rest.allSatisfy { ("0"..."9").contains($0) }
    }

    /// What a Russian Excel makes of a format written for an English one; nil: the same, or nothing is known.
    static func kind(ofFormat format: String) -> GoogleKind? {
        var codes = ""
        var rest = Substring(format.lowercased())
        while let next = rest.popFirst() {
            switch next {
            case "\\": rest = rest.dropFirst()
            case "\"", "[":
                guard let end = rest.firstIndex(of: next == "[" ? "]" : "\"") else {
                    codes.append(next)
                    continue
                }
                rest = rest[rest.index(after: end)...]
            default: codes.append(next)
            }
        }
        if codes.contains("general") { return .textError }
        if codes.contains(where: "ymdhs".contains) { return .textLetters }
        if codes.contains(where: "гмдчс".contains) { return nil }
        return codes.contains(".") ? .textError : codes.contains(",") ? .textSilent : nil
    }
}

/// The calls of a formula with their arguments.
private struct Formula {
    struct Call {
        /// `_xlfn._xlws.`, in lower case.
        let prefix: String
        /// In capitals.
        let name: String
        /// As ranges of tokens.
        var arguments: [Range<Int>] = []
    }

    private(set) var calls: [Call] = []
    private(set) var hasRangeInBraces = false
    private let tokens: [FormulaToken]
    private let bytes: [UInt8]

    init(_ formula: String) { self.init(FormulaLexer.tokens(of: formula), Array(formula.utf8)) }

    init(_ tokens: [FormulaToken], _ bytes: [UInt8]) {
        self.tokens = tokens
        self.bytes = bytes
        /// Every open bracket: the call it belongs to, and where the present argument starts.
        var open: [(call: Int?, start: Int)] = []
        var braces = 0
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .function:
                let (prefix, name) = Self.parts(String(decoding: bytes[token.range], as: UTF8.self))
                calls.append(Call(prefix: prefix, name: name))
            case .op where token.range.count == 1, .syntax where token.range.count == 1:
                switch bytes[token.range.lowerBound] {
                case UInt8(ascii: "("):
                    let isCall = index > 0 && tokens[index - 1].kind == .function
                    open.append((isCall ? calls.count - 1 : nil, index + 1))
                case UInt8(ascii: "["): open.append((nil, index + 1))
                case UInt8(ascii: "{"):
                    open.append((nil, index + 1))
                    braces += 1
                case UInt8(ascii: ","):
                    guard let last = open.last, let call = last.call else { break }
                    calls[call].arguments.append(last.start..<index)
                    open[open.count - 1].start = index + 1
                case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                    if bytes[token.range.lowerBound] == UInt8(ascii: "}") { braces = max(0, braces - 1) }
                    guard let last = open.popLast(), let call = last.call else { break }
                    calls[call].arguments.append(last.start..<index)
                default: break
                }
            default: break
            }
            if braces > 0, !Self.isConstant(token, bytes) { hasRangeInBraces = true }
        }
    }

    /// `_xlfn._xlws.SORT` → `_xlfn._xlws.` and `SORT`. `__xludf.DUMMYFUNCTION` has no prefix: it is a name of Google.
    private static func parts(_ text: String) -> (prefix: String, name: String) {
        var rest = Substring(text)
        while rest.lowercased().hasPrefix("_xl"), let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
        }
        return (text[..<rest.startIndex].lowercased(), rest.uppercased())
    }

    /// What may stand in `{…}`.
    private static func isConstant(_ token: FormulaToken, _ bytes: [UInt8]) -> Bool {
        switch token.kind {
        case .whitespace, .string, .number, .boolean, .error: true
        case .op, .syntax: bytes[token.range].allSatisfy { ",;+-{\"".utf8.contains($0) }
        default: false
        }
    }

    /// The text of an argument that is one string and nothing else.
    func string(_ argument: Range<Int>?) -> String? {
        guard let argument else { return nil }
        let found = tokens[argument].filter { $0.kind != .whitespace }
        guard found.count == 3, found[1].kind == .string else { return nil }
        return String(decoding: bytes[found[1].range], as: UTF8.self).replacing("\"\"", with: "\"")
    }

    /// The names of the parameters of a `LAMBDA` or a `LET`; `[x]` is an optional one.
    func parameters(of call: Call) -> [String] {
        let names = call.arguments.dropLast()
        let chosen = call.name == "LET" ? names.enumerated().filter { $0.offset % 2 == 0 }.map(\.element) : Array(names)
        return chosen.map { argument in
            guard let first = tokens[argument].first, let last = tokens[argument].last else { return "" }
            let text = String(decoding: bytes[first.range.lowerBound..<last.range.upperBound], as: UTF8.self)
            return String(text.filter { !"[] \t\r\n".contains($0) })
        }
    }
}
