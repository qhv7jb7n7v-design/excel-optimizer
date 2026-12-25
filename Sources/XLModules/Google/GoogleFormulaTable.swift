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

    static let sortPrefix = "_xlfn._xlws."

    /// The second argument Google lets out and Excel does not.
    static let defaults: [String: (argument: String, loss: GoogleLoss, reason: GoogleReason)] = [
        "ROUND": ("0", .none, .defaultArgument), "ROUNDUP": ("0", .none, .defaultArgument),
        "ROUNDDOWN": ("0", .none, .defaultArgument), "CEILING": ("1", .none, .defaultArgument),
        "FLOOR": ("1", .none, .defaultArgument), "IFERROR": ("\"\"", .formula, .emptyText),
    ]

    /// The values of `<v>` with `t="e"`: ECMA-376 Part 1, 18.17.3. `#ERROR!` is a word of Google only.
    static let errors: Set<String> = [
        "#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A",
    ]
}
