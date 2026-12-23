import Testing
import XLCore

@testable import XLModules

/// `FormulaRewriter` over a corpus of formulas; the syntax the lexer reads is tested in `XLCoreTests`.
///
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

/// Letters become `q`, digits `7`; every other byte stays: the same length, the same shape.
private func mask(_ text: String, letters: Character = "q", digits: Character = "7") -> String {
    String(
        text.map { c -> Character in
            if c.isLetter { return letters }
            if c.isNumber { return digits }
            return c
        })
}

@Suite("FormulaRewriter")
struct FormulaRewriterTests {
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

    /// The codes of `SUBTOTAL` and `AGGREGATE` are not data: Excel does not open a total row whose code changed
    /// (L3 0.2.1, p110 and p112); every other number is replaced.
    @Test func codesOfSubtotalAndAggregateStay() throws {
        let replacements = FormulaReplacements(number: { _ in "7" })
        let cases: [(String, String)] = [
            ("SUBTOTAL(109,T[a])+5", "SUBTOTAL(109,T[a])+7"),
            ("subtotal( 101 ,A1:A3)", "subtotal( 101 ,A1:A3)"),
            ("_xlfn.AGGREGATE(9, 4,A1:A3,2)", "_xlfn.AGGREGATE(9, 4,A1:A3,7)"),
            ("SUBTOTAL(9,1,2)", "SUBTOTAL(9,7,7)"),
            ("SUBTOTAL(-9,A1)", "SUBTOTAL(-7,A1)"),
            ("SUM(109,SUBTOTAL(3,A1))", "SUM(7,SUBTOTAL(3,A1))"),
            ("SUBTOTAL", "SUBTOTAL"),
        ]
        for (formula, expected) in cases {
            #expect(try FormulaLexer.rewrite(formula, replacements) == expected, "\(formula)")
        }
    }
}
