import Testing

@testable import XLCore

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

@Suite("FormulaLexer")
struct FormulaLexerTests {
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
        for pattern in ["'", "''x", "x'", "'a'b"] {
            let text = "x" + String(repeating: pattern, count: (1 << 20) / pattern.utf8.count)
            let (tokens, searched) = FormulaLexer.scan(text)
            #expect(tokens.last?.range.upperBound == text.utf8.count)
            // the work of the searches, not the clock: quadratic code is over this by orders of magnitude
            #expect(searched > 0)
            #expect(searched <= 8 * text.utf8.count, "\(pattern): \(searched) bytes searched")
        }
    }

    @Test("external references")
    func external() {
        #expect(dump("[1]Sheet1!A1") == ["ext:1", "sheet:Sheet1", "ref:A1"])
        #expect(dump("'[1]Sheet 1'!A1") == ["ext:1", "sheet':Sheet 1", "ref:A1"])
        #expect(dump("[2]!ExtName") == ["ext:2", "name:ExtName"])
        #expect(dump("'C:\\dir\\[Book.xlsx]Sheet1'!A1") == ["path:C:\\dir\\[Book.xlsx]", "sheet':Sheet1", "ref:A1"])
    }

    @Test(
        "a blank of Unicode parts words",
        arguments: ["\u{A0}", "\u{2009}", "\u{202F}", "\u{3000}", "\u{85}", "\u{1680}"])
    func blanksOfUnicode(blank: String) {
        #expect(dump("1+\(blank)[3]Data!A1") == ["num:1", "ext:3", "sheet:Data", "ref:A1"])
        #expect(dump("\(blank)'[3]Data'!A1\(blank)") == ["ext:3", "sheet':Data", "ref:A1"])
        #expect(dump("[3]!Rate\(blank)[2]A:B!C1") == ["ext:3", "name:Rate", "ext:2", "sheet:A", "sheet:B", "ref:C1"])
        #expect(dump("A1\(blank)B:B\(blank)1.5\(blank)RAND()") == ["ref:A1", "ref:B", "ref:B", "num:1.5", "fn:RAND"])
        #expect(dump("Tab\(blank)Итог") == ["name:Tab", "name:Итог"])
        let kinds = FormulaLexer.tokens(of: "A1\(blank)\(blank)B1").map(\.kind)
        #expect(kinds == [.reference, .other, .other, .reference])
    }

    @Test("a book number before a sheet in quotes, and one glued to a word")
    func bookNumbers() {
        #expect(dump("[2]'Лист 1'!A1") == ["ext:2", "sheet':Лист 1", "ref:A1"])
        #expect(
            dump("SUM([2]S!A1,-[3]S!A1)") == ["fn:SUM", "ext:2", "sheet:S", "ref:A1", "ext:3", "sheet:S", "ref:A1"])
        #expect(dump("Tab[2]S!A1") == ["table:Tab", "col:2", "sheet:S", "ref:A1"])
        #expect(dump("Tab[1][2]S!A1") == ["table:Tab", "col:1", "col:2", "sheet:S", "ref:A1"])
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
}

@Suite struct BracketNumberTests {
    private func meanings(_ formula: String) -> [BracketNumber.Meaning] {
        BracketNumber.all(in: formula).map(\.meaning)
    }

    @Test(arguments: [
        "[3]Data!A1", "1+\u{A0}[3]Data!A1", "1+\u{2009}[3]Data!A1", "\u{202F}[3]!Name", "SUM(\u{3000}[3]A:B!C1)",
        "Name\u{A0}[3]Data!A1", "\u{A0}'[3]My Data'!A1", "[3]'My Data'!A1", "\u{A0}[3]'My Data'!A1", "-[3]Лист!A1",
        "{1}[3]S!A1", "\"a\"[3]S!A1",
    ])
    func aSheetAfterItMakesALink(formula: String) { #expect(meanings(formula) == [.link]) }

    @Test(arguments: [
        "Tab1[3]", "Tab1[[#All],[3]]", "Tab1[[#This Row],[3]:[b]]", "Tab1[@[3]]", "Таблица1[3]+1", "Tab1[3] Data!A1",
        "\"[3]Data!A1\"", "INDIRECT(\"\u{A0}[3]Data!A1\")",
    ])
    func aColumnOrATextStays(formula: String) { #expect(meanings(formula) == [.text]) }

    /// The link stays where it is.
    @Test(arguments: [
        "Tab1[3]Data!A1", "Tab1[3]'My Data'!A1", "Tab1[3]!Name", "x?[3]Data!A1", "[3]\u{A0}Data!A1",
        "[3]Мой\u{A0}Лист!A1",
        "Tab1[[3]Data!A1]", "[3]", "1+[3]", "[[#All],[3]]", "[3] Data!A1", "\u{200B}[3]Data!A1", "'C:\\[3]Data'!A1",
        "Tab1[[3]",
    ])
    func whatIsNotClearIsUnknown(formula: String) { #expect(meanings(formula) == [.unknown]) }

    @Test func eachIsReadByItsOwnTable() {
        #expect(
            meanings("Tab1[2]+[2]+[2]S!A1+Tab1[[2]:[3]]*[[2]]") == [.text, .unknown, .link, .text, .text, .unknown])
    }
}
