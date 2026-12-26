// The replacements of card GSHEET-002, 2.1 and 2.2. `GoogleFormulaCheck` has a table of its own on purpose.

enum GoogleFormulaTable {
    struct Entry {
        let prefix: String
        let loss: GoogleLoss
        let reason: GoogleReason
    }

    /// Functions that need nothing but a prefix.
    static let functions: [String: Entry] = {
        var table: [String: Entry] = [:]
        func add(_ names: String, _ loss: GoogleLoss = .none, _ reason: GoogleReason = .prefix) {
            for name in names.split(separator: " ") {
                table[String(name)] = Entry(prefix: "_xlfn.", loss: loss, reason: reason)
            }
        }
        // checked in Excel 16.118 for Mac, 25.12.2026
        add("MINIFS MAXIFS IFS SWITCH SEQUENCE LET LAMBDA MAP REDUCE BYROW XLOOKUP XMATCH")
        add("TEXTJOIN CONCAT", .noticeable, .numbersInText)
        add("UNIQUE", .noticeable, .unique)
        add("FORMULATEXT", .noticeable, .formulaText)
        add("VSTACK HSTACK", .noticeable, .blankCells)
        // the same by the documentation of both
        add("SCAN BYCOL MAKEARRAY IFNA XOR DAYS ISOWEEKNUM UNICHAR UNICODE ISFORMULA CEILING.MATH FLOOR.MATH")
        add("STDEV.S STDEV.P VAR.S VAR.P COVARIANCE.S COVARIANCE.P MODE.SNGL MODE.MULT RANK.AVG RANK.EQ")
        add("NORM.DIST NORM.INV NORM.S.DIST NORM.S.INV PERCENTILE.EXC PERCENTILE.INC QUARTILE.EXC QUARTILE.INC")
        add("FORECAST.LINEAR")
        add("TOCOL TOROW TAKE DROP CHOOSECOLS CHOOSEROWS WRAPROWS WRAPCOLS", .noticeable, .blankCells)
        return table
    }()

    /// Fewer or more arguments than Excel takes: it would not open the workbook with such a formula and the prefix.
    /// Without it the workbook opens and the cell shows an error, as it did in Google.
    static func takes(_ name: String, _ count: Int) -> Bool {
        switch name {
        // pairs, one more in front
        case "MINIFS", "MAXIFS": return count >= 3 && count % 2 == 1
        case "IFS": return count >= 2 && count % 2 == 0
        default: return (counts[name] ?? 1...255).contains(count)
        }
    }

    /// The others take from 1 to 255. After the defaults have been added.
    private static let counts: [String: ClosedRange<Int>] = {
        var table: [String: ClosedRange<Int>] = [:]
        func add(_ range: ClosedRange<Int>, _ names: String) {
            for name in names.split(separator: " ") { table[String(name)] = range }
        }
        add(1...1, "FORMULATEXT ISFORMULA ISOWEEKNUM NORM.S.INV UNICHAR UNICODE")
        add(1...3, "CEILING.MATH FLOOR.MATH TOCOL TOROW UNIQUE")
        add(1...4, "SEQUENCE")
        add(2...2, "BYCOL BYROW COVARIANCE.P COVARIANCE.S DAYS IFNA NORM.S.DIST PERCENTILE.EXC PERCENTILE.INC")
        add(2...2, "QUARTILE.EXC QUARTILE.INC")
        add(2...3, "DROP RANK.AVG RANK.EQ TAKE WRAPCOLS WRAPROWS")
        add(2...4, "XMATCH")
        add(2...255, "CHOOSECOLS CHOOSEROWS MAP")
        add(3...3, "FORECAST.LINEAR MAKEARRAY NORM.INV REDUCE SCAN")
        add(3...6, "XLOOKUP")
        add(3...255, "SWITCH TEXTJOIN")
        add(4...4, "NORM.DIST")
        return table
    }()

    static let sortPrefix = "_xlfn._xlws."

    /// The second argument Google lets out and Excel does not.
    static let defaults: [String: (argument: String, loss: GoogleLoss, reason: GoogleReason)] = [
        "ROUND": ("0", .none, .defaultArgument), "ROUNDUP": ("0", .none, .defaultArgument),
        "ROUNDDOWN": ("0", .none, .defaultArgument), "CEILING": ("1", .none, .defaultArgument),
        "FLOOR": ("1", .none, .defaultArgument), "IFERROR": ("\"\"", .formula, .emptyText),
        // with the prefix; the function of Google is the cumulative one and has no other form
        "IFNA": ("\"\"", .formula, .emptyText), "NORM.S.DIST": ("TRUE", .none, .defaultArgument),
    ]

    /// The values of `<v>` with `t="e"`: ECMA-376 Part 1, 18.17.3. `#ERROR!` is a word of Google only.
    static let errors: Set<String> = [
        "#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A",
    ]
}
