// Where Excel would reduce an array to one value (card GSHEET-002, section 2.3b). In an ordinary formula an array that
// stands in an argument for one value, or beside an operator, is reduced to its first item: `COUNTA(IFERROR(SORT(…),""))`
// is 1. An array formula calculates all of it, and that is how Google writes such a cell itself.

import XLCore

struct GoogleArrayUse {
    enum Answer: Equatable {
        /// Nothing is lost in an ordinary formula, or only the first item is shown anyway.
        case ordinary
        /// `isWide`: the formula itself answers with an array, and not only a piece of it.
        case array(isWide: Bool)
        /// Excel is known to calculate it as Google does; an array formula is there to be sure.
        case precaution(isWide: Bool)
        /// A range stands where one value is wanted: Google may have taken the cell of the same row, and an array
        /// formula would take the first one.
        case unclear
    }

    private enum Kind: Int {
        case single
        /// One cell or many: a name, `OFFSET`.
        case unknown
        /// Of more than one cell.
        case area
        case array
        /// An array behind a name of `LET` or `LAMBDA`: any operator takes its first item, `@r*2`.
        case named
        /// Went through a function that calculates every item inside of `SUMPRODUCT`.
        case kept
        /// An array that an ordinary formula has reduced to its first item, or may have.
        case reduced

        static func || (a: Kind, b: Kind) -> Kind { a.rawValue < b.rawValue ? b : a }
    }

    private struct Place {
        /// By the name in lower case: what a parameter of `LAMBDA` or a name of `LET` holds.
        var names: [String: Kind] = [:]
        /// Operators calculate whole arrays here: `SUMPRODUCT(A1:A3*B1:B3)`.
        var isTyped = false
        /// Inside of a function that makes Google calculate whole arrays.
        var isSpilling = false
        /// Inside of a function where Google is sure to do so, ranges in the place of one value included.
        var isWhole = false
        /// Straight inside of `SUMPRODUCT`, with functions for single values between at most.
        var isSumproduct = false
    }

    private static func names(_ text: String) -> Set<String> {
        Set(text.split { $0 == " " || $0 == "\n" }.map(String.init))
    }

    /// Every argument may be an array or a range.
    private static let takesArrays = names(
        """
        SUM COUNT COUNTA AVERAGE AVERAGEA MIN MAX MINA MAXA PRODUCT MEDIAN MODE MODE.SNGL MODE.MULT STDEV STDEVP STDEVA
        STDEVPA STDEV.S STDEV.P VAR VARP VARA VARPA VAR.S VAR.P SUMSQ DEVSQ AVEDEV GEOMEAN HARMEAN KURT SKEW GCD LCM
        MULTINOMIAL AND OR XOR CONCAT TEXTJOIN SUMPRODUCT MMULT TRANSPOSE MINVERSE MDETERM FREQUENCY CORREL COVAR
        COVARIANCE.S COVARIANCE.P PEARSON RSQ SLOPE INTERCEPT STEYX SUMX2MY2 SUMX2PY2 SUMXMY2 ROWS COLUMNS ROW COLUMN
        NPV TREND GROWTH LINEST LOGEST UNIQUE SORT SORTBY FILTER TOCOL TOROW VSTACK HSTACK CHOOSECOLS CHOOSEROWS
        COUNTBLANK ISFORMULA FORMULATEXT ISREF AREAS LAMBDA LET
        """)
    /// Only these, from 0.
    private static let arrayArguments: [String: Set<Int>] = {
        var table: [String: Set<Int>] = [:]
        func add(_ numbers: Set<Int>, _ text: String) { for name in names(text) { table[name] = numbers } }
        add(
            [0],
            """
            INDEX LARGE SMALL PERCENTILE PERCENTILE.INC PERCENTILE.EXC QUARTILE QUARTILE.INC QUARTILE.EXC TRIMMEAN ZTEST
            PERCENTRANK COUNTIF OFFSET IRR MIRR TAKE DROP WRAPROWS WRAPCOLS EXPAND BYROW BYCOL
            """)
        add([0, 2], "SUMIF AVERAGEIF")
        add([1], "VLOOKUP HLOOKUP MATCH XMATCH RANK RANK.EQ RANK.AVG CELL REDUCE SCAN")
        add([1, 2], "LOOKUP XLOOKUP FORECAST FORECAST.LINEAR XNPV")
        add([0, 1], "XIRR")
        add([2], "NETWORKDAYS WORKDAY")
        add(Set(1...255), "SUBTOTAL")
        add(Set(2...255), "AGGREGATE")
        let odd = Set(stride(from: 1, through: 255, by: 2))
        add(odd.union([0]), "SUMIFS AVERAGEIFS MINIFS MAXIFS")
        add(Set(stride(from: 0, through: 254, by: 2)), "COUNTIFS")
        add(Set(0...254), "MAP")
        return table
    }()
    /// The answer is an array, and Google calculates whole arrays inside of them.
    private static let spilling = names(
        """
        SORT SORTBY UNIQUE FILTER SEQUENCE RANDARRAY VSTACK HSTACK TAKE DROP CHOOSECOLS CHOOSEROWS TOCOL TOROW WRAPROWS
        WRAPCOLS EXPAND TEXTSPLIT MAP BYROW BYCOL SCAN MAKEARRAY
        """)
    private static let arrays = spilling.union(
        names("TRANSPOSE MMULT MINVERSE MUNIT FREQUENCY LINEST LOGEST TREND GROWTH MODE.MULT"))
    /// In Google they work as `ARRAYFORMULA` does.
    private static let whole = names("FILTER SORT SUMPRODUCT INDEX")
    private static let typed = names("SUMPRODUCT MMULT MDETERM MINVERSE LOOKUP INDEX FILTER")
    /// Inside of `SUMPRODUCT` they calculate every item of a range; `IF` and `IFERROR` do not.
    private static let keeping = names(
        """
        ABS ROUND ROUNDUP ROUNDDOWN INT TRUNC MOD SIGN SQRT POWER EXP LN LOG LOG10 CEILING FLOOR LEN LEFT RIGHT MID UPPER
        LOWER TRIM SUBSTITUTE FIND SEARCH VALUE EXACT TEXT YEAR MONTH DAY WEEKDAY HOUR MINUTE DATE ISNUMBER ISTEXT ISBLANK
        ISERROR ISNA N COUNTIF COUNTIFS SUMIF SUMIFS
        """)
    /// They hand on a range as it is, in these arguments.
    private static let choosing: [String: Int] = ["IF": 1, "CHOOSE": 1, "IFS": 0, "SWITCH": 1]

    private let outline: GoogleFormulaOutline
    private var calls: [Int: GoogleFormulaOutline.Call] = [:]
    private var braces: [Int: GoogleFormulaOutline.Brace] = [:]
    private var isReduced = false
    /// Not only where Excel is known to keep all items.
    private var isLost = false
    private var hasArea = false

    static func answer(_ outline: GoogleFormulaOutline) -> Answer {
        // without one of them there is no array; `REDUCE` may start with a range
        guard
            outline.calls.contains(where: {
                arrays.contains($0.name) || whole.contains($0.name) || $0.name == "REDUCE"
            }) || outline.braces.contains(where: { !$0.isConstant })
        else { return .ordinary }
        var use = GoogleArrayUse(outline)
        let whole = use.kind(of: 0..<outline.tokens.count, Place())
        guard use.isReduced else { return .ordinary }
        if use.hasArea { return .unclear }
        let isWide = whole.rawValue >= Kind.array.rawValue
        return use.isLost ? .array(isWide: isWide) : .precaution(isWide: isWide)
    }

    private init(_ outline: GoogleFormulaOutline) {
        self.outline = outline
        for call in outline.calls { calls[call.token] = call }
        for brace in outline.braces { braces[brace.open] = brace }
    }

    /// Operands between operators, each of one or more tokens: `Data!A1:B2`, `(A1,B2)`, `LAMBDA(…)(…)`.
    private mutating func kind(of range: Range<Int>, _ place: Place) -> Kind {
        var operands: [Kind] = []
        var operand: Kind?
        var isCalculated = false
        var lambda: GoogleFormulaOutline.Call?
        var index = range.lowerBound
        func add(_ kind: Kind) { operand = operand.map { $0 || kind } ?? kind }
        while index < range.upperBound {
            let token = outline.tokens[index]
            let start = index
            index += 1
            if let call = calls[start] {
                index = call.close + 1
                if call.name == "LAMBDA" {
                    lambda = call
                    continue
                }
                add(kind(of: call, place))
                continue
            }
            switch token.kind {
            case .reference: add(outline.isCell(start) ? .single : .area)
            case .definedName: add(place.names[outline.text(start).lowercased()] ?? .unknown)
            case .tableName, .structuredColumn: add(.unknown)
            case .op, .syntax:
                switch outline.text(start) {
                case "(":
                    let end = closing(start, before: range.upperBound)
                    if let call = lambda {
                        add(applied(call, to: start + 1..<end, place))
                        lambda = nil
                    } else {
                        add(kind(of: start + 1..<end, place))
                    }
                    index = end + 1
                case "{":
                    if let brace = braces[start] {
                        index = brace.close + 1
                        add(brace.isConstant ? .single : Self.isAlone(brace) ? .area : .array)
                    }
                case ":", ",": add(.area)
                case "+", "-", "*", "/", "^", "&", "=", "<", ">", "<=", ">=", "<>", "%":
                    isCalculated = true
                    if let kind = operand { operands.append(kind) }
                    operand = nil
                default: break
                }
            default: break
            }
        }
        if let kind = operand { operands.append(kind) }
        guard isCalculated else { return operands.first ?? .single }
        var result = Kind.single
        for kind in operands {
            if place.isTyped, [.unknown, .area, .array].contains(kind) {
                result = result || .array
            } else {
                result = result || one(kind, place, isKeeping: true)
            }
        }
        return result
    }

    /// Something that stands where one value is wanted.
    private mutating func one(_ kind: Kind, _ place: Place, isKeeping: Bool) -> Kind {
        let isKept = isKeeping && place.isSumproduct
        switch kind {
        case .single: return .single
        case .unknown:
            hasArea = true
            return .single
        case .area where place.isWhole:
            isReduced = true
            if isKept { return .kept }
            isLost = true
            return .reduced
        case .area:
            hasArea = true
            if place.isSpilling { (isReduced, isLost) = (true, true) }
            return .single
        case .array, .kept: return isKept ? .kept : .reduced
        case .named, .reduced: return .reduced
        }
    }

    private func closing(_ open: Int, before end: Int) -> Int {
        var depth = 0
        for index in open..<end where outline.tokens[index].kind == .op || outline.tokens[index].kind == .syntax {
            switch outline.text(index) {
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
        }
        return end
    }

    // MARK: calls

    private mutating func kind(of call: GoogleFormulaOutline.Call, _ outer: Place) -> Kind {
        let name = call.name
        if name == "LET" { return named(call, outer) }
        var place = outer
        place.isTyped = Self.typed.contains(name)
        if Self.spilling.contains(name) { place.isSpilling = true }
        if Self.whole.contains(name) { place.isWhole = true }
        if name == "SUMPRODUCT" { place.isSumproduct = true }

        let own = Self.arrayArguments[name]
        var kinds: [Kind] = []
        /// Of the arguments for one value.
        var rest = Kind.single
        var handedOn = Kind.single
        for (number, argument) in call.arguments.enumerated() {
            if number == call.arguments.count - 1, let lambda = lambda(argument) {
                kinds.append(body(of: lambda, for: name, kinds, place))
                continue
            }
            let isArray = Self.takesArrays.contains(name) || own?.contains(number) == true
            var inside = place
            if !isArray { inside.isTyped = false }
            if isArray, name != "SUMPRODUCT" { inside.isSumproduct = false }
            let kind = kind(of: argument, inside)
            kinds.append(kind)
            if isArray {
                if kind == .kept { isReduced = true }
                // Excel reads `TRANSPOSE(@A1:C1)`; an array there stays whole, and an array formula does no harm
                if kind == .reduced || name == "TRANSPOSE" && kind != .single { (isReduced, isLost) = (true, true) }
            } else if let first = Self.choosing[name], number >= first, kind == .area || kind == .unknown {
                handedOn = handedOn || kind
            } else {
                rest = rest || one(kind, place, isKeeping: Self.keeping.contains(name))
            }
        }
        if rest == .reduced || rest == .kept { return rest }
        if Self.arrays.contains(name) { return .array }
        switch name {
        case "INDEX": return indexed(call, kinds)
        case "REDUCE":
            let sum = (kinds.first ?? .single) || (kinds.last ?? .single)
            return sum == .named ? .array : sum == .kept ? .reduced : sum
        case "OFFSET", "INDIRECT": return .unknown
        default: return handedOn
        }
    }

    /// `INDEX(array, 2, 3)` is one cell; without a number, or with 0, it is a whole row or column.
    private func indexed(_ call: GoogleFormulaOutline.Call, _ kinds: [Kind]) -> Kind {
        guard let source = kinds.first, source != .single else { return .single }
        let numbers = call.arguments.dropFirst().map { argument in
            outline.single(argument).flatMap { Int(outline.text($0)) } ?? (outline.isBlank(argument) ? 0 : nil)
        }
        if numbers.contains(0) { return source }
        if source == .area || source == .unknown || numbers.count > 1 && !numbers.contains(nil) { return .single }
        return source
    }

    // MARK: LET and LAMBDA

    private mutating func named(_ call: GoogleFormulaOutline.Call, _ outer: Place) -> Kind {
        var place = outer
        place.isTyped = false
        guard let body = call.arguments.last else { return .single }
        for index in stride(from: 0, to: call.arguments.count - 1, by: 2) {
            let value = kind(of: call.arguments[index + 1], place)
            bind(call.arguments[index], value, &place)
        }
        return kind(of: body, place)
    }

    private func bind(_ argument: Range<Int>, _ kind: Kind, _ place: inout Place) {
        guard let token = outline.single(argument) else { return }
        place.names[outline.text(token).lowercased()] = kind == .array ? .named : kind == .kept ? .reduced : kind
    }

    private func lambda(_ argument: Range<Int>) -> GoogleFormulaOutline.Call? {
        guard let inner = outline.trimmed(argument), let call = calls[inner.lowerBound], call.name == "LAMBDA",
            call.close == inner.upperBound - 1
        else { return nil }
        return call
    }

    /// The `LAMBDA` that a function calls for every item, row or column.
    private mutating func body(
        of lambda: GoogleFormulaOutline.Call, for name: String, _ kinds: [Kind], _ outer: Place
    ) -> Kind {
        var place = outer
        place.isTyped = false
        for (number, argument) in lambda.arguments.dropLast().enumerated() {
            var kind = Kind.single
            if name == "BYROW" || name == "BYCOL" { kind = .array }
            // what has been put together so far
            if name == "REDUCE" || name == "SCAN", number == 0, kinds.first != .single || makesArrays(lambda) {
                kind = .array
            }
            bind(argument, kind, &place)
        }
        return lambda.arguments.last.map { self.kind(of: $0, place) } ?? .single
    }

    private func makesArrays(_ lambda: GoogleFormulaOutline.Call) -> Bool {
        let inside = lambda.token...lambda.close
        return outline.calls.contains { inside ~= $0.token && Self.arrays.contains($0.name) }
            || outline.braces.contains { inside ~= $0.open && !$0.isConstant && !Self.isAlone($0) }
    }

    /// `{A1:B2}`.
    private static func isAlone(_ brace: GoogleFormulaOutline.Brace) -> Bool {
        brace.rows.count == 1 && brace.rows[0].count == 1
    }

    /// `LAMBDA(a,b,a+b)(1,2)`.
    private mutating func applied(_ lambda: GoogleFormulaOutline.Call, to list: Range<Int>, _ outer: Place) -> Kind {
        var place = outer
        place.isTyped = false
        var values: [Kind] = []
        var start = list.lowerBound
        var index = start
        while index <= list.upperBound {
            if index == list.upperBound || outline.text(index) == "," {
                values.append(kind(of: start..<index, place))
                start = index + 1
            } else if let call = calls[index] {
                index = call.close
            } else if let brace = braces[index] {
                index = brace.close
            } else if outline.text(index) == "(" {
                index = closing(index, before: list.upperBound)
            }
            index += 1
        }
        for (argument, value) in zip(lambda.arguments.dropLast(), values) { bind(argument, value, &place) }
        return lambda.arguments.last.map { kind(of: $0, place) } ?? .single
    }
}
