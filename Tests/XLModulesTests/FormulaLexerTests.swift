import Testing

@testable import XLModules

/// Formulas of the cells: the first part is copied from the workbooks of `Tests/Corpus/public/` (poi, calamine,
/// closedxml: only the formula text, nothing else of the files), the second is written to cover each syntax of
/// ECMA-376 Part 1, 18.17.2, and some broken ones that a lexer must still take.
private let formulas: [String] = [
    "\"#REF!\"",
    "#REF!$A$1",
    "1/0",
    "5/0",
    "A0",
    "A1:B1 D1:D9",
    "AVERAGE(\"a\",\"b\")",
    "C3",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Measures].[Sum of Amount]\")",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Measures].[Sum of Price]\")",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Range].[Pastry].&[Baclava]\")",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Range].[Pastry].&[Cake]\")",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Range].[Pastry].&[Pie]\")",
    "CUBEMEMBER(\"ThisWorkbookDataModel\",\"[Range].[Pastry].[All]\",\"Grand Total\")",
    "CUBEVALUE(\"ThisWorkbookDataModel\",$A4,B$3)",
    "D2/E2",
    "Data!$A$1:$C$4",
    "S1!$A$1:$B$2",
    "S2!$A$1:$C$3",
    "SUM(#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000,#REF!$A$1:$Z$1000)",
    "SUM(A7:C7)",
    "VLOOKUP(B1,B1,B1,3)",
    "[1]Feuil8!A1",
    "SUM(A1:B2)",
    "IF(A1>0,\"yes\",\"no\")",
    "'My Sheet'!$A$1",
    "'It''s'!B2",
    "Sheet1:Sheet3!A1",
    "'Sheet 1:Sheet 3'!A1:B2",
    "[1]Sheet1!A1",
    "'[1]Sheet 1'!A1",
    "[2]!ExtName",
    "Table1[Col]",
    "Table1[[#Data],[Col 1]]",
    "Table1[[#This Row],[a]:[b]]",
    "Table1[@Col]",
    "Table1[@[Col 1]]",
    "Table1[Col '#1]",
    "Table1[#Headers]",
    "Table1[[#Totals],[Sales]]",
    "SUM(Table1[[Sales]:[Tax]])",
    "[@Col]*2",
    "{1,2;3,4}",
    "{\"a\",\"b\";\"c\",\"d\"}",
    "1.5E-3*2",
    ".5+1",
    "SUM(A:A)",
    "SUM($A:$C)",
    "SUM(1:1)",
    "SUM($1:$3)",
    "Sheet1!A:A",
    "Sheet1!1:3",
    "SUM(A1#)",
    "IFERROR(A1/0,#N/A)",
    "IF(A1=#DIV/0!,#NAME?,#VALUE!)",
    "Sheet1!#REF!",
    "_xlfn.XLOOKUP(A1,B:B,C:C)",
    "LOG10(100)+ATAN2(1,2)",
    "AND(TRUE,FALSE)",
    "\"a\"\"b\"",
    "\"\"",
    "A1<>B1",
    "A1<=B1",
    "50%",
    "-A1^2",
    "\"text\"&A1&\"more\"",
    "SUMIFS(Таблица1[Сумма],Таблица1[Месяц],\"январь\")",
    "'Лист 1'!A1",
    "Лист2!B2:C3",
    "MyName",
    "Sheet1!MyName",
    "'C:\\dir\\[Book.xlsx]Sheet1'!A1",
    "XFD1048576",
    "XFE1",
    "1E5+2e-3",
    "INDEX(Sheet1!$A:$A,MATCH(\"x\",Sheet1!$B:$B,0))",
    "IF(1,\"a\",)",
    "'Q1 2020'!A1+'Q2 2020'!A1",
    "2019!A1",
    "SUM('Sheet 1'!A1:A9,Sheet2!B1)",
    "A1+\"open string",
    "'unterminated",
    "Table1[unclosed",
    "{1,2",
]

private func dump(_ formula: String) -> [String] {
    let bytes = Array(formula.utf8)
    return FormulaLexer.tokens(of: formula).compactMap { token in
        let text = String(decoding: bytes[token.range], as: UTF8.self)
        let kind: String
        switch token.kind {
        case .whitespace: return nil
        case .string: kind = "str"
        case .number: kind = "num"
        case .boolean: kind = "bool"
        case .error: kind = "err"
        case .function: kind = "fn"
        case .reference: kind = "ref"
        case .sheetName(let quoted): kind = quoted ? "sheet'" : "sheet"
        case .externalIndex: kind = "ext"
        case .externalPath: kind = "path"
        case .tableName: kind = "table"
        case .structuredColumn: kind = "col"
        case .definedName: kind = "name"
        case .syntax, .op, .other: return nil
        }
        return "\(kind):\(text)"
    }
}

/// Letters become `q`, digits `7`; every other byte stays: the same length, the same shape.
private func mask(_ text: String, letters: Character = "q", digits: Character = "7") -> String {
    String(
        text.map { c -> Character in
            if c.isLetter { return letters }
            if c.isNumber { return digits }
            return c
        })
}

@Suite("FormulaLexer")
struct FormulaLexerTests {
    @Test("at least 60 formulas, tokens cover each without a gap and the identity rewrite is the formula")
    func roundTrip() throws {
        #expect(formulas.count >= 60)
        for formula in formulas {
            var next = 0
            for token in FormulaLexer.tokens(of: formula) {
                #expect(token.range.lowerBound == next, "gap in \(formula)")
                #expect(!token.range.isEmpty)
                next = token.range.upperBound
            }
            #expect(next == formula.utf8.count, "\(formula)")
            #expect(try FormulaLexer.rewrite(formula, FormulaReplacements()) == formula)
        }
    }

    @Test("random bytes never break the cover of the tokens")
    func fuzz() {
        let alphabet = Array("ABZ$a19.:!'\"[]{}()#@,;+-*/ \t<>=%^&_\\EeTRUE".utf8) + [0xD0, 0xB0, 0xFF]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for _ in 0..<4_000 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let count = Int(state >> 59)
            var bytes: [UInt8] = []
            for _ in 0..<count + 1 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes.append(alphabet[Int(state >> 33) % alphabet.count])
            }
            let formula = String(decoding: bytes, as: UTF8.self)
            var next = 0
            for token in FormulaLexer.tokens(of: formula) {
                #expect(token.range.lowerBound == next)
                next = token.range.upperBound
            }
            #expect(next == formula.utf8.count)
        }
    }

    @Test("a replacement touches strings, numbers, sheet names and columns, and nothing else")
    func maskKeepsTheRest() throws {
        let replacements = FormulaReplacements(
            string: { mask($0, letters: "x", digits: "9") }, number: { mask($0, letters: "E") },
            sheetName: { mask($0, digits: "q") }, column: { mask($0, letters: "z") }, externalPath: { mask($0) })
        var changed = 0
        for formula in formulas {
            let result = try FormulaLexer.rewrite(formula, replacements)
            #expect(result.count == formula.count, "length of \(formula)")
            let before = FormulaLexer.tokens(of: formula)
            let after = FormulaLexer.tokens(of: result)
            #expect(before.map(\.kind) == after.map(\.kind), "kinds of \(formula) → \(result)")
            let old = Array(formula.utf8)
            let new = Array(result.utf8)
            for (a, b) in zip(before, after) {
                switch a.kind {
                case .string, .number, .sheetName, .structuredColumn, .externalPath:
                    if old[a.range] != new[b.range] { changed += 1 }
                default:
                    #expect(old[a.range] == new[b.range], "untouched token of \(formula) → \(result)")
                }
            }
        }
        #expect(changed > 40)
    }

    // MARK: syntax

    @Test("A1 references, functions, numbers, operators")
    func basics() {
        #expect(dump("SUM(A1:B2)") == ["fn:SUM", "ref:A1", "ref:B2"])
        #expect(dump("LOG10(100)+ATAN2(1,2)") == ["fn:LOG10", "num:100", "fn:ATAN2", "num:1", "num:2"])
        #expect(dump("$A$1+XFD1048576") == ["ref:$A$1", "ref:XFD1048576"])
        #expect(dump("XFE1+A0") == ["name:XFE1", "name:A0"])  // beyond the grid: names
        #expect(dump("1.5E-3*.5+1E5+2e+3") == ["num:1.5E-3", "num:.5", "num:1E5", "num:2e+3"])
        #expect(dump("50%") == ["num:50"])
        #expect(dump("AND(TRUE,false)") == ["fn:AND", "bool:TRUE", "bool:false"])
        let ranges = ["ref:A", "ref:A", "ref:$A", "ref:$C", "ref:1", "ref:1", "ref:$1", "ref:$3"]
        #expect(dump("A:A+$A:$C+1:1+$1:$3") == ranges)
        #expect(dump("A1:B2 C3:D4") == ["ref:A1", "ref:B2", "ref:C3", "ref:D4"])
        #expect(dump("2D") == ["name:2D"])
        #expect(FormulaLexer.tokens(of: "").isEmpty)
        // a long run of letters is a name; it does not overflow the column arithmetic
        #expect(dump("[93]!CreateRangeName") == ["ext:93", "name:CreateRangeName"])
        #expect(dump("ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ1") == ["name:ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ1"])
    }

    @Test("strings with doubled quotes, also open ones")
    func strings() {
        #expect(dump("\"a\"\"b\"&\"\"") == ["str:a\"\"b"])
        #expect(dump("A1&\"open") == ["ref:A1", "str:open"])
        #expect(dump("\"#REF!\"") == ["str:#REF!"])  // inside a string it is no error
    }

    @Test("errors and the spill operator")
    func errors() {
        #expect(dump("IFERROR(A1/0,#N/A)") == ["fn:IFERROR", "ref:A1", "num:0", "err:#N/A"])
        let formula = "#DIV/0!+#NAME?+#VALUE!+#NULL!+#NUM!+#REF!"
        let expected = ["err:#DIV/0!", "err:#NAME?", "err:#VALUE!", "err:#NULL!", "err:#NUM!", "err:#REF!"]
        #expect(dump(formula) == expected)
        #expect(dump("Sheet1!#REF!") == ["sheet:Sheet1", "err:#REF!"])
        #expect(dump("SUM(A1#)") == ["fn:SUM", "ref:A1"])
        #expect(FormulaLexer.tokens(of: "A1#").map(\.kind) == [.reference, .op])
    }

    @Test("sheet names: plain, quoted, doubled quotes, 3D, non-ASCII")
    func sheets() {
        #expect(dump("Sheet1!A1") == ["sheet:Sheet1", "ref:A1"])
        #expect(dump("'My Sheet'!$A$1") == ["sheet':My Sheet", "ref:$A$1"])
        #expect(dump("'It''s'!B2") == ["sheet':It''s", "ref:B2"])
        #expect(dump("Sheet1:Sheet3!A1") == ["sheet:Sheet1", "sheet:Sheet3", "ref:A1"])
        #expect(dump("'Sheet 1:Sheet 3'!A1:B2") == ["sheet':Sheet 1", "sheet':Sheet 3", "ref:A1", "ref:B2"])
        #expect(dump("'Лист 1'!A1+Лист2!B2") == ["sheet':Лист 1", "ref:A1", "sheet:Лист2", "ref:B2"])
        #expect(dump("Sheet1!A:A+Sheet1!1:3") == ["sheet:Sheet1", "ref:A", "ref:A", "sheet:Sheet1", "ref:1", "ref:3"])
        #expect(dump("Sheet1!MyName") == ["sheet:Sheet1", "name:MyName"])
        #expect(dump("2019!A1") == ["sheet:2019", "ref:A1"])
        #expect(dump("A1:B2") == ["ref:A1", "ref:B2"])  // no `!`: a range, not a 3D prefix
        // a run of quotes: pairs are skipped from each quote on, an odd one left over closes the name
        #expect(dump("'''!A1") == ["ref:A1"])  // an empty quoted name, `''!`
        #expect(dump("x''''A1+'a''b'!C3") == ["name:x", "ref:A1", "sheet':a''b", "ref:C3"])
    }

    @Test("quotes that never close a sheet name are read in linear time")
    func quotesInLinearTime() {
        let start = ContinuousClock.now
        for pattern in ["'", "''x", "x'", "'a'b"] {
            let text = "x" + String(repeating: pattern, count: (1 << 20) / pattern.utf8.count)
            let tokens = FormulaLexer.tokens(of: text)
            #expect(tokens.last?.range.upperBound == text.utf8.count)
        }
        #expect(ContinuousClock.now - start < timeLimit(4))
    }

    @Test("external references")
    func external() {
        #expect(dump("[1]Sheet1!A1") == ["ext:1", "sheet:Sheet1", "ref:A1"])
        #expect(dump("'[1]Sheet 1'!A1") == ["ext:1", "sheet':Sheet 1", "ref:A1"])
        #expect(dump("[2]!ExtName") == ["ext:2", "name:ExtName"])
        #expect(dump("'C:\\dir\\[Book.xlsx]Sheet1'!A1") == ["path:C:\\dir\\[Book.xlsx]", "sheet':Sheet1", "ref:A1"])
    }

    @Test("structured references")
    func structured() {
        #expect(dump("Table1[Col]") == ["table:Table1", "col:Col"])
        #expect(dump("Table1[[#Data],[Col 1]]") == ["table:Table1", "col:Col 1"])
        #expect(dump("Table1[[#This Row],[a]:[b]]") == ["table:Table1", "col:a", "col:b"])
        #expect(dump("Table1[@[Col 1]]+[@Col]") == ["table:Table1", "col:Col 1", "col:Col"])
        #expect(dump("Table1[Col '#1]") == ["table:Table1", "col:Col '#1"])
        #expect(dump("Table1[#Headers]") == ["table:Table1"])
        #expect(dump("Table1[[#Totals],[Sales]]") == ["table:Table1", "col:Sales"])
        let formula = "SUMIFS(Таблица1[Сумма],Таблица1[Месяц],\"январь\")"
        let expected = ["fn:SUMIFS", "table:Таблица1", "col:Сумма", "table:Таблица1", "col:Месяц", "str:январь"]
        #expect(dump(formula) == expected)
    }

    @Test("array constants")
    func arrays() {
        #expect(dump("{1,2;3,4}") == ["num:1", "num:2", "num:3", "num:4"])
        #expect(dump("{\"a\",\"b\";\"c\",#N/A,TRUE}") == ["str:a", "str:b", "str:c", "err:#N/A", "bool:TRUE"])
    }

    // MARK: rewrite

    @Test("what a replacement receives and what it writes back")
    func rewriteValues() throws {
        var strings: [String] = []
        var sheets: [String] = []
        var columns: [String] = []
        let replacements = FormulaReplacements(
            string: {
                strings.append($0)
                return mask($0)
            },
            sheetName: {
                sheets.append($0)
                return mask($0)
            },
            column: {
                columns.append($0)
                return mask($0)
            })
        let out = try FormulaLexer.rewrite(
            "IF('It''s'!A1=\"a\"\"b\",Sheet1!B1,Table1[Col '#1])", replacements)
        #expect(strings == ["a\"b"])
        #expect(sheets == ["It's", "Sheet1"])
        #expect(columns == ["Col #1"])
        #expect(out == "IF('qq''q'!A1=\"q\"\"q\",qqqqq7!B1,Table1[qqq '#7])")
    }

    @Test("a replacement that cannot stand there is refused")
    func refused() {
        #expect(throws: FormulaRewriteError.self) {
            try FormulaLexer.rewrite("Sheet1!A1", FormulaReplacements(sheetName: { _ in "A B" }))
        }
        #expect(throws: FormulaRewriteError.self) {
            try FormulaLexer.rewrite("Sheet1!A1", FormulaReplacements(sheetName: { _ in "XY12" }))
        }
        #expect(throws: FormulaRewriteError.self) {
            try FormulaLexer.rewrite("'a b'!A1", FormulaReplacements(sheetName: { _ in "" }))
        }
        #expect(throws: FormulaRewriteError.self) {
            try FormulaLexer.rewrite("1+2", FormulaReplacements(number: { _ in "1+2" }))
        }
        #expect(throws: FormulaRewriteError.self) {
            try FormulaLexer.rewrite("T[a]", FormulaReplacements(column: { _ in "" }))
        }
        // a quoted name may take any text; the quote is doubled
        #expect((try? FormulaLexer.rewrite("'a b'!A1", FormulaReplacements(sheetName: { _ in "x'y" }))) == "'x''y'!A1")
    }
}
