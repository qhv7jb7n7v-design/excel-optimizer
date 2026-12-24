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
    /// Functions of Excel that a file has to spell with `_xlfn.`: the table of [MS-XLSX] 2.2.3, whole. Four of that table
    /// are spelled without it and are not here: `NETWORKDAYS.INTL`, `WORKDAY.INTL`, `ECMA.CEILING`, `ISO.CEILING`.
    static let future = tabled.union(untabled)
    private static let tabled: Set<String> = [
        "ACOT", "ACOTH", "AGGREGATE", "ARABIC", "BASE", "BETA.DIST", "BETA.INV", "BINOM.DIST",
        "BINOM.DIST.RANGE", "BINOM.INV", "BITAND", "BITLSHIFT", "BITOR", "BITRSHIFT", "BITXOR", "BYCOL",
        "BYROW", "CEILING.MATH", "CEILING.PRECISE", "CHISQ.DIST", "CHISQ.DIST.RT", "CHISQ.INV",
        "CHISQ.INV.RT", "CHISQ.TEST", "CHOOSECOLS", "CHOOSEROWS", "COMBINA", "CONCAT", "CONFIDENCE.NORM",
        "CONFIDENCE.T", "COT", "COTH", "COVARIANCE.P", "COVARIANCE.S", "CSC", "CSCH", "DAYS", "DECIMAL",
        "DROP", "ERF.PRECISE", "ERFC.PRECISE", "EXPAND", "EXPON.DIST", "F.DIST", "F.DIST.RT", "F.INV",
        "F.INV.RT", "F.TEST", "FIELDVALUE", "FILTER", "FILTERXML", "FLOOR.MATH", "FLOOR.PRECISE",
        "FORECAST.ETS", "FORECAST.ETS.CONFINT", "FORECAST.ETS.SEASONALITY", "FORECAST.ETS.STAT",
        "FORECAST.LINEAR", "FORMULATEXT", "GAMMA", "GAMMA.DIST", "GAMMA.INV", "GAMMALN.PRECISE", "GAUSS",
        "HSTACK", "HYPGEOM.DIST", "IFNA", "IFS", "IMCOSH", "IMCOT", "IMCSC", "IMCSCH", "IMSEC", "IMSECH",
        "IMSINH", "IMTAN", "ISFORMULA", "ISOMITTED", "ISOWEEKNUM", "LAMBDA", "LET", "LOGNORM.DIST",
        "LOGNORM.INV", "MAKEARRAY", "MAP", "MAXIFS", "MINIFS", "MODE.MULT", "MODE.SNGL", "MUNIT",
        "NEGBINOM.DIST", "NORM.DIST", "NORM.INV", "NORM.S.DIST", "NORM.S.INV", "NUMBERVALUE", "PDURATION",
        "PERCENTILE.EXC", "PERCENTILE.INC", "PERCENTRANK.EXC", "PERCENTRANK.INC", "PERMUTATIONA", "PHI",
        "POISSON.DIST", "PQSOURCE", "PY", "PYTHON_STR", "PYTHON_TYPE", "PYTHON_TYPENAME", "QUARTILE.EXC",
        "QUARTILE.INC", "QUERYSTRING", "RANDARRAY", "RANK.AVG", "RANK.EQ", "REDUCE", "RRI", "SCAN", "SEC",
        "SECH", "SEQUENCE", "SHEET", "SHEETS", "SKEW.P", "SORT", "SORTBY", "STDEV.P", "STDEV.S", "SWITCH",
        "T.DIST", "T.DIST.2T", "T.DIST.RT", "T.INV", "T.INV.2T", "T.TEST", "TAKE", "TEXTAFTER",
        "TEXTBEFORE", "TEXTJOIN", "TEXTSPLIT", "TOCOL", "TOROW", "UNICHAR", "UNICODE", "UNIQUE", "VAR.P",
        "VAR.S", "VSTACK", "WEBSERVICE", "WEIBULL.DIST", "WRAPCOLS", "WRAPROWS", "XLOOKUP", "XOR", "Z.TEST",
    ]
    /// Newer than that table: the list of functions of Microsoft Support gives them a year (card GSHEET-001, 2.3).
    /// `ANCHORARRAY` is how a file spells `A1#`.
    private static let untabled: Set<String> = [
        "ANCHORARRAY", "ARRAYTOTEXT", "DETECTLANGUAGE", "ENCODEURL", "GROUPBY", "IMAGE", "PERCENTOF",
        "PIVOTBY", "REGEXEXTRACT", "REGEXREPLACE", "REGEXTEST", "TRANSLATE", "TRIMRANGE", "VALUETOTEXT",
        "XMATCH",
    ]
    static let googleOnly: Set<String> = [
        "ARRAYFORMULA", "ARRAY_CONSTRAIN", "COUNTUNIQUE", "COUNTUNIQUEIFS", "FLATTEN", "GOOGLEFINANCE",
        "GOOGLETRANSLATE", "IMPORTDATA", "IMPORTFEED", "IMPORTHTML", "IMPORTRANGE", "IMPORTXML",
        "ISEMAIL", "ISURL", "ISDATE", "JOIN", "QUERY", "REGEXMATCH", "SORTN", "SPARKLINE", "SPLIT",
    ]
    /// Those that stand in a frozen formula; any other name may be the user's and is not repeated.
    private static let frozenNames = future.union(googleOnly)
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

    /// An address in the R1C1 style that is none in the A1 style: `r`, `c`, `rc`, `r5c`, `r1c1`. `r5`, `c5` and `rc5`
    /// are cells of the columns R, C and RC, and Excel opens a workbook with them.
    static func isRowColumn(_ name: String) -> Bool {
        var rest = Substring(name.lowercased())
        if rest == "r" || rest == "c" { return true }
        guard rest.popFirst() == "r" else { return false }
        let row = rest.prefix { ("0"..."9").contains($0) }
        rest = rest.dropFirst(row.count)
        guard rest.popFirst() == "c" else { return false }
        return rest.isEmpty || !row.isEmpty && rest.allSatisfy { ("0"..."9").contains($0) }
    }

    /// What a Russian Excel makes of a format written for an English one; nil: the same, or nothing is known.
    static func kind(ofFormat format: String) -> GoogleKind? {
        var codes = ""
        /// Not looked for again when there is none: `[[[[…` would be read once per bracket.
        var unclosed: Set<Character> = []
        var rest = Substring(format.lowercased())
        while let next = rest.popFirst() {
            switch next {
            case "\\": rest = rest.dropFirst()
            case "\"", "[":
                guard !unclosed.contains(next), let end = rest.firstIndex(of: next == "[" ? "]" : "\"") else {
                    unclosed.insert(next)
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
        while rest.prefix(3).lowercased() == "_xl", let dot = rest.firstIndex(of: ".") {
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
        let found = head(of: argument)
        guard found.count == 3, found[1].kind == .string else { return nil }
        return String(decoding: bytes[found[1].range], as: UTF8.self).replacing("\"\"", with: "\"")
    }

    /// The first four tokens besides the blanks. An argument holds all that stands inside it, so whoever reads it whole
    /// reads nested calls once for every level.
    private func head(of argument: Range<Int>) -> [FormulaToken] {
        Array(tokens[argument].lazy.filter { $0.kind != .whitespace }.prefix(4))
    }

    /// The names of the parameters of a `LAMBDA` or a `LET`; `[x]` is an optional one. Something longer is no name: its
    /// start is given, with an ending no name has.
    func parameters(of call: Call) -> [String] {
        let names = call.arguments.dropLast()
        let chosen = call.name == "LET" ? names.enumerated().filter { $0.offset % 2 == 0 }.map(\.element) : Array(names)
        return chosen.map { argument in
            let found = head(of: argument)
            guard let first = found.first, let last = found.last else { return "" }
            let text = String(decoding: bytes[first.range.lowerBound..<last.range.upperBound], as: UTF8.self)
            return String(text.filter { !"[] \t\r\n".contains($0) }) + (found.count > 3 ? "…" : "")
        }
    }
}
