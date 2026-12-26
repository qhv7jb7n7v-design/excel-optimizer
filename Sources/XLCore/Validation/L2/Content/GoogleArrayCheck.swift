import XLPackage

/// Whether the new formula of a cell calculates in Excel what it did in Google, or has to be an array formula for it
/// (card GSHEET-002, section 2.3b). Read from the formula of the copy; nothing of the module is used.
///
/// The value of every piece is followed up: how many items it has, and whether Excel has dropped all but the first on
/// the way. It matters only where a function asks for all of them.
struct GoogleArrayCheck {
    enum Need: Equatable {
        case none
        /// `isWide`: the answer of the formula is a list itself, and the cell shows the first item.
        case array(isWide: Bool)
        /// A range where one value is wanted: which cell of it Google took is not known. Or a list that a function looks
        /// up item by item in Google, and by its first item in every formula we can write.
        case unknown
    }

    private struct Value {
        var isRange = false
        /// A name or `OFFSET`: one cell or many.
        var isOpen = false
        var isList = false
        /// A list behind a parameter: an operator takes its first item even in `SUMPRODUCT`.
        var isNamed = false
        /// Only the first item of a list is left.
        var isCut = false
        /// `{1;2}`.
        var isSet = false
        /// Cut by a function that looks up: an array formula does not bring the other items back.
        var isMissed = false

        var isSeveral: Bool { isList || isCut || isSet || isMissed }

        static let one = Value()
        static let range = Value(isRange: true)
        static let open = Value(isOpen: true)
        static let list = Value(isList: true)

        func and(_ other: Value) -> Value {
            Value(
                isRange: isRange || other.isRange, isOpen: isOpen || other.isOpen, isList: isList || other.isList,
                isNamed: isNamed || other.isNamed, isCut: isCut || other.isCut,
                isSet: isSet || other.isSet, isMissed: isMissed || other.isMissed)
        }
    }

    private struct Context {
        var names: [String: Value] = [:]
        var keepsLists = false
        var isInsideList = false
        /// Google takes every range as a whole here.
        var isWhole = false
    }

    private typealias Node = GoogleFormulaNode

    /// Whether an array formula answers with less than Google did.
    static func arrayLoses(_ formula: String) -> Bool {
        guard let nodes = GoogleFormulaReader.read(formula) else { return true }
        var check = GoogleArrayCheck()
        _ = check.value(nodes, Context(isWhole: true))
        return check.missesItems
    }

    static func need(of formula: String) -> Need {
        // brackets that do not match: `rewrite` has refused them
        guard let nodes = GoogleFormulaReader.read(formula) else { return .unknown }
        var check = GoogleArrayCheck()
        let whole = check.value(nodes, Context())
        if check.missesItems { return .unknown }
        guard check.losesItems else { return .none }
        return check.meetsRange ? .unknown : .array(isWide: whole.isList || whole.isCut)
    }

    private var losesItems = false
    private var missesItems = false
    private var meetsRange = false

    // MARK: functions

    /// How a function takes its arguments: `a` a list or a range, `1` one value, `r` one value, but a range goes
    /// through; the last letter is for all that follow.
    private static let arguments: [String: [Character]] = {
        var table: [String: [Character]] = [:]
        func add(_ pattern: String, _ names: String) {
            for name in names.split(whereSeparator: \.isWhitespace) { table[String(name)] = Array(pattern) }
        }
        add(
            "a",
            """
            AND AREAS AVEDEV AVERAGE AVERAGEA CHOOSECOLS CHOOSEROWS COLUMN COLUMNS CONCAT CORREL COUNT COUNTA COUNTBLANK
            COVAR COVARIANCE.P COVARIANCE.S DEVSQ FILTER FORMULATEXT FREQUENCY GCD GEOMEAN GROWTH HARMEAN HSTACK
            INTERCEPT ISFORMULA ISREF KURT LCM LINEST LOGEST MAX MAXA MDETERM MEDIAN MIN MINA MINVERSE MMULT MODE
            MODE.MULT MODE.SNGL MULTINOMIAL NPV OR PEARSON PRODUCT ROW ROWS RSQ SKEW SLOPE SORT SORTBY STDEV STDEV.P
            STDEV.S STDEVA STDEVP STDEVPA STEYX SUM SUMPRODUCT SUMSQ SUMX2MY2 SUMX2PY2 SUMXMY2 TEXTJOIN TOCOL TOROW
            TRANSPOSE TREND UNIQUE VAR VAR.P VAR.S VARA VARP VARPA VSTACK XOR MAP
            """)
        add(
            "a1",
            """
            BYCOL BYROW COUNTIF DROP EXPAND INDEX IRR LARGE MIRR OFFSET PERCENTILE PERCENTILE.EXC PERCENTILE.INC
            PERCENTRANK QUARTILE QUARTILE.EXC QUARTILE.INC SMALL TAKE TRIMMEAN WRAPCOLS WRAPROWS ZTEST
            """)
        add("a1a1", "AVERAGEIF SUMIF")
        add("aa1", "XIRR")
        add("1a1", "CELL HLOOKUP MATCH RANK RANK.AVG RANK.EQ REDUCE SCAN VLOOKUP XMATCH")
        add("1aa1", "FORECAST FORECAST.LINEAR LOOKUP XLOOKUP XNPV")
        add("11a1", "NETWORKDAYS WORKDAY")
        add("1a", "SUBTOTAL")
        add("11a", "AGGREGATE")
        add("1r", "CHOOSE IF SWITCH")
        add("r", "IFS")
        return table
    }()

    private static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static let dynamic = words(
        """
        BYCOL BYROW CHOOSECOLS CHOOSEROWS DROP EXPAND FILTER HSTACK MAKEARRAY MAP RANDARRAY SCAN SEQUENCE SORT SORTBY
        TAKE TEXTSPLIT TOCOL TOROW UNIQUE VSTACK WRAPCOLS WRAPROWS
        """)
    private static let older = words(
        "FREQUENCY GROWTH LINEST LOGEST MINVERSE MMULT MODE.MULT MUNIT TRANSPOSE TREND")

    /// `list`: the argument of a function in pairs, `MINIFS(range, range, criterion, …)`.
    private static func mode(_ name: String, _ index: Int) -> Character {
        switch name {
        case "MINIFS", "MAXIFS", "SUMIFS", "AVERAGEIFS": return index == 0 || !index.isMultiple(of: 2) ? "a" : "1"
        case "COUNTIFS": return index.isMultiple(of: 2) ? "a" : "1"
        default:
            guard let pattern = arguments[name], let last = pattern.last else { return "1" }
            return index < pattern.count ? pattern[index] : last
        }
    }

    private static func bare(_ name: String) -> String {
        var name = name.uppercased()[...]
        while name.hasPrefix("_XL"), let dot = name.firstIndex(of: ".") { name = name[name.index(after: dot)...] }
        return String(name)
    }

    // MARK: values

    private mutating func value(_ nodes: [GoogleFormulaNode], _ context: Context) -> Value {
        var parts: [[GoogleFormulaNode]] = [[]]
        for node in nodes {
            if case .other(let sign) = node, sign.utf8.count == 1, "+-*/^&=<>%".contains(sign) {
                parts.append([])
            } else {
                parts[parts.count - 1].append(node)
            }
        }
        guard parts.count > 1 else { return operand(nodes, context) }
        return parts.reduce(.one) { sum, part in
            let value = operand(part, context)
            if context.keepsLists, !value.isCut, !value.isNamed, !value.isMissed {
                return sum.and(value.isRange || value.isOpen || value.isList ? .list : value)
            }
            return sum.and(single(value, context))
        }
    }

    private mutating func single(_ value: Value, _ context: Context) -> Value {
        if value.isMissed { return Value(isMissed: true) }
        if value.isList || value.isCut { return Value(isCut: true) }
        if value.isRange, context.isWhole {
            losesItems = true
            return Value(isCut: true)
        }
        if value.isRange || value.isOpen {
            meetsRange = true
            if value.isRange, context.isInsideList { losesItems = true }
        }
        return Value(isSet: value.isSet)
    }

    /// Without operators.
    private mutating func operand(_ nodes: [GoogleFormulaNode], _ context: Context) -> Value {
        var found = Value.one
        var rest = nodes[...]
        while let node = rest.popFirst() {
            let next = rest.first
            switch node {
            case .word(let text):
                // the name of a sheet
                if next == .other("!") { continue }
                found = found.and(word(text, context))
            case .other(let text):
                if text == ":" || text == "," { found = found.and(.range) }
                if text.hasPrefix("["), !isBook(next) { found = found.and(.open) }
            case .call(let name, let arguments):
                if Self.bare(name) == "LAMBDA", case .parentheses(let values) = next {
                    rest.removeFirst()
                    found = found.and(applied(arguments, values, context))
                } else {
                    found = found.and(call(Self.bare(name), arguments, context))
                }
            case .parentheses(let items):
                for item in items { found = found.and(value(item, context)) }
                if items.count > 1 { found = found.and(.range) }
            // the copy has none with ranges
            case .braces(let rows):
                if rows.count > 1 || rows.first.map({ $0.count > 1 }) == true { found.isSet = true }
            }
        }
        // `A1:INDEX(…)`
        if found.isMissed { return Value(isMissed: true) }
        if found.isCut { return Value(isCut: true) }
        if found.isList { return Value(isList: true, isNamed: found.isNamed) }
        return found.isRange ? .range : found.isOpen ? .open : Value(isSet: found.isSet)
    }

    /// `[1]Sheet!A1`.
    private func isBook(_ next: GoogleFormulaNode?) -> Bool {
        if case .word = next { true } else { false }
    }

    private func word(_ text: String, _ context: Context) -> Value {
        let low = text.lowercased()
        if let known = context.names[Self.parameter(low)] { return known }
        if ["true", "false"].contains(low) { return .one }
        guard let first = low.utf8.first, !(48...57 ~= first), first != 46 else { return .one }
        let bytes = low.utf8.filter { $0 != 36 }
        let letters = bytes.prefix { 97...122 ~= $0 }.count
        let digits = bytes.dropFirst(letters)
        let isCell = 1...3 ~= letters && 1...7 ~= digits.count && digits.allSatisfy { 48...57 ~= $0 }
        return isCell ? .one : .open
    }

    private static func parameter(_ name: String) -> String {
        name.hasPrefix("_xlpm.") ? String(name.dropFirst(6)) : name
    }

    private mutating func call(_ name: String, _ arguments: [[GoogleFormulaNode]], _ outer: Context) -> Value {
        if name == "LET" { return named(arguments, outer) }
        var context = outer
        if Self.dynamic.contains(name) { context.isInsideList = true }
        if ["FILTER", "INDEX", "SORT", "SUMPRODUCT"].contains(name) { context.isWhole = true }
        let keeps = ["FILTER", "INDEX", "LOOKUP", "MDETERM", "MINVERSE", "MMULT", "SUMPRODUCT"].contains(name)
        var values: [Value] = []
        var isCut = false
        var passed = Value.one
        var isMissed = false
        for (index, argument) in arguments.enumerated() {
            if index == arguments.count - 1, let lambda = Self.lambda(argument) {
                values.append(perItem(lambda, of: name, values, context))
                continue
            }
            let mode = Self.mode(name, index)
            context.keepsLists = keeps && mode == "a"
            let value = value(argument, context)
            values.append(value)
            if Self.looksUp(name, index), misses(value, argument, name, context) {
                isMissed = true
                continue
            }
            switch mode {
            case "a":
                if value.isMissed { missesItems = true }
                if value.isCut { losesItems = true }
                // the one that takes no range in an ordinary formula
                if name == "TRANSPOSE", value.isRange || value.isOpen || value.isList { losesItems = true }
            case "r" where (value.isRange || value.isOpen) && !value.isList && !value.isCut && !value.isMissed:
                passed = passed.and(value)
            default:
                let value = single(value, context)
                if value.isCut { isCut = true }
                if value.isMissed { isMissed = true }
                // the columns `{2,3}`: an array formula brings the others back
                if value.isSet, index == 2, name.hasSuffix("LOOKUP"), name != "XLOOKUP" { isCut = true }
                if value.isSet { passed.isSet = true }
            }
        }
        if isMissed { return Value(isMissed: true) }
        if isCut { return Value(isCut: true) }
        if Self.dynamic.contains(name) || Self.older.contains(name) { return .list }
        switch name {
        case "INDEX": return item(arguments, values)
        case "REDUCE":
            let sum = (values.first ?? .one).and(values.last ?? .one)
            return sum.isMissed ? Value(isMissed: true) : sum.isCut ? Value(isCut: true) : sum.isList ? .list : sum
        case "OFFSET", "INDIRECT": return .open
        default: return passed.isRange ? .range : passed
        }
    }

    /// Where a function takes the first of several values whatever the formula is (Excel, 26.12.2026).
    private static func looksUp(_ name: String, _ index: Int) -> Bool {
        switch name {
        case "HLOOKUP", "VLOOKUP", "XLOOKUP": index == 0
        case "INDEX": index == 1 || index == 2
        default: false
        }
    }

    private func misses(
        _ value: Value, _ argument: [GoogleFormulaNode], _ name: String, _ context: Context
    ) -> Bool {
        if value.isSeveral {
            // `N(IF(1,…))` hands `INDEX` one number after the other
            guard name == "INDEX", case .call(let outer, let inner) = Self.only(argument), Self.bare(outer) == "N",
                inner.count == 1, case .call(let test, let parts) = Self.only(inner[0]), Self.bare(test) == "IF",
                let first = parts.first, Self.only(first) == .word("1")
            else { return true }
            return false
        }
        return value.isRange && (context.isWhole || name == "XLOOKUP")
    }

    private func item(_ arguments: [[GoogleFormulaNode]], _ values: [Value]) -> Value {
        guard let source = values.first else { return .one }
        /// nil: calculated.
        let numbers = arguments.dropFirst().map { argument -> Int? in
            let own = argument.filter {
                if case .other(let text) = $0 { !text.allSatisfy(\.isWhitespace) } else { true }
            }
            if own.isEmpty { return 0 }
            guard own.count == 1, case .word(let text) = own[0] else { return nil }
            return Int(text)
        }
        if numbers.contains(0) { return source }
        if !source.isList && !source.isCut && !source.isMissed { return .one }
        return numbers.count > 1 && numbers.allSatisfy { $0 != nil } ? .one : source
    }

    // MARK: names

    private static func only(_ argument: [GoogleFormulaNode]) -> GoogleFormulaNode? {
        let own = argument.filter { if case .other(let text) = $0 { !text.allSatisfy(\.isWhitespace) } else { true } }
        return own.count == 1 ? own[0] : nil
    }

    private static func lambda(_ argument: [GoogleFormulaNode]) -> [[GoogleFormulaNode]]? {
        guard case .call(let name, let parts) = only(argument), bare(name) == "LAMBDA" else { return nil }
        return parts
    }

    private func set(_ argument: [GoogleFormulaNode], _ value: Value, in context: inout Context) {
        if case .word(let name) = Self.only(argument) {
            var value = value
            value.isNamed = value.isList
            context.names[Self.parameter(name.lowercased())] = value
        }
    }

    private mutating func named(_ arguments: [[GoogleFormulaNode]], _ outer: Context) -> Value {
        var context = outer
        context.keepsLists = false
        guard let body = arguments.last else { return .one }
        for index in stride(from: 0, to: arguments.count - 1, by: 2) {
            set(arguments[index], value(arguments[index + 1], context), in: &context)
        }
        return value(body, context)
    }

    private mutating func applied(
        _ lambda: [[GoogleFormulaNode]], _ values: [[GoogleFormulaNode]], _ outer: Context
    ) -> Value {
        var context = outer
        context.keepsLists = false
        let given = values.map { value($0, context) }
        for (name, value) in zip(lambda.dropLast(), given) { set(name, value, in: &context) }
        return lambda.last.map { value($0, context) } ?? .one
    }

    private mutating func perItem(
        _ lambda: [[GoogleFormulaNode]], of name: String, _ values: [Value], _ outer: Context
    ) -> Value {
        var context = outer
        context.keepsLists = false
        for (index, parameter) in lambda.dropLast().enumerated() {
            let isWhole =
                switch name {
                case "BYROW", "BYCOL": true
                case "REDUCE", "SCAN":
                    index == 0
                        && (values.first.map { $0.isList || $0.isCut || $0.isRange || $0.isMissed } ?? true
                            || Self.makesLists(lambda))
                default: false
                }
            set(parameter, isWhole ? .list : .one, in: &context)
        }
        return lambda.last.map { value($0, context) } ?? .one
    }

    private static func makesLists(_ arguments: [[GoogleFormulaNode]]) -> Bool {
        arguments.joined().contains { node in
            switch node {
            case .call(let name, let inner):
                dynamic.contains(bare(name)) || older.contains(bare(name)) || makesLists(inner)
            case .parentheses(let items): makesLists(items)
            case .word, .other, .braces: false
            }
        }
    }
}
