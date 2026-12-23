// Design 4.2, T6: the key of a name, the words and the kind of a body and the table of names. The expected values are
// those of `Tools/name001_measure.py` (`fold`, `TOK`, `body_kind`, `group`).

import Foundation
import Testing

@testable import XLCore
@testable import XLModules

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private func table(_ definitions: String) throws -> NameTable {
    let xml = "<workbook xmlns=\"\(main)\"><definedNames>\(definitions)</definedNames></workbook>"
    return try NameTable.read(MemoryByteSource(Array(xml.utf8)), limits: ReadLimits())
}

private func definition(_ name: String, _ body: String = "1", _ attributes: String = "") -> String {
    "<definedName name=\"\(name)\" \(attributes)>\(body)</definedName>"
}

private func words(_ body: String) -> [String] {
    var found: [String] = []
    NameBody.words(of: body) { found.append(String(decoding: $0, as: UTF8.self)) }
    return found
}

@Suite struct NameTableTests {
    @Test(arguments: [
        ("Total", "TOTAL"), ("Ставка", "СТАВКА"), ("Ёмкость", "ёМКОСТЬ"), ("Straße", "STRASSE"), ("Straße", "STRAẞE"),
        ("İd", "id"), ("ıd", "ID"), ("σ", "ς"), ("Σ", "ς"), ("ﬁx", "FIX"),
        ("Caf\u{E9}", "CAFE\u{301}"), ("Йод", "и\u{306}од"), ("Ёж", "е\u{308}ж"),
    ])
    func sameKey(first: String, second: String) {
        #expect(NameKey.of(first) == NameKey.of(second))
    }

    @Test(arguments: [("а", "a"), ("е", "ё"), ("и", "й"), ("Dışı", "Disa"), ("é", "e"), ("a_1", "a1")])
    func otherKey(first: String, second: String) {
        #expect(NameKey.of(first) != NameKey.of(second))
    }

    /// The byte table for ASCII and Cyrillic gives what the general way gives, also in mixed words.
    @Test func theShortWayIsTheGeneralOne() {
        let scalars = (0x20..<0x530).compactMap(Unicode.Scalar.init) + ["\u{307}", "İ", "ß", "中", "ẞ"]
        var generator = SystemRandomNumberGenerator()
        var texts = scalars.map { String($0) }
        for _ in 0..<3_000 {
            var text = ""
            for _ in 0..<6 { text.unicodeScalars.append(scalars.randomElement(using: &generator)!) }
            texts.append(text)
        }
        for text in texts {
            #expect(NameKey.of(text) == Array(NameKey.general(text).utf8), "\(text.unicodeScalars.map(\.value))")
        }
    }

    @Test(arguments: [
        ("Sheet1!$A$1+Total", ["sheet1"]), ("'It''s [1]'!Rate", ["it's [1]"]), ("First:Last!x", ["first", "last"]),
        ("Tab['#]+Rate+'!S'!A1", ["!s"]),
        ("[1]Far!x+'[2]Far too'!x+[3]!x", []), ("[0]!x+[0]Here!x+'[0]Here too'!x", ["here", "here too"]),
        ("\"Text!x\"&Total", []), ("Макросы!R1", ["макросы"]),
    ])
    func sheetsOfABody(body: String, sheets: [String]) {
        #expect(NameBody.sheets(of: body) == Set(sheets.map { Array($0.utf8) }))
    }

    @Test(arguments: [
        ("Sheet1!$A$1+Total", ["A", "1", "Total"]),
        ("'My sheet'!Rate*2", ["Rate", "2"]),
        ("First:Last!x", ["First", "x"]),  // or a range from the name `First` to a cell of the sheet `Last`
        ("SUM(Rate:Sheet1!B5)", ["SUM", "Rate", "B5"]),  // other programs; Excel 16.118 writes the next two
        ("SUM(Start1:'Лист1'!B5)", ["SUM", "Start1", "B5"]),
        ("SUM(Лист1!B1:Start1)", ["SUM", "B1", "Start1"]),
        ("[1]Rate:Sheet1!B5+'Rate:Sheet1'!B5+'[1]Rate:S'!x", ["B5"]),
        ("[0]Rate:Sheet1!B5", ["B5"]),
        ("Tab['#]+Rate+'!S'!A1", ["Tab", "Rate", "A1"]),  // `'` escapes in a heading and opens no title
        ("Tab[5\"]&Rate&\"!x\"", ["Tab", "5", "Rate", "x"]),  // `"` in a heading opens no text
        ("Tab[[#This Row],['[a'']]]*Rate", ["Tab", "his", "Row", "a", "Rate"]),
        ("[[[Rate+'S'!x", ["Rate", "x"]),
        ("INDIRECT(\"Sum_\"&A1)", ["INDIRECT", "Sum_", "A1"]),
        ("\"a \"\"b\"\" c\"", ["a", "b", "c"]),
        ("\"open", ["open"]),
        ("#REF!+#N/A+x", ["x"]),
        ("[1]Sheet!Name+[2]!Other+'[3]S 1'!A1", []),
        ("[0]!Mine+'[0]S'!Too", ["Mine", "Too"]),
        ("Tab[[#Data],[Col 1]]", ["Tab", "ata", "Col", "1"]),  // `#D` is an error value to the reference
        ("a\u{A0}b\u{3000}c", ["a", "b", "c"]),
    ])
    func wordsOfABody(body: String, expected: [String]) {
        #expect(words(body) == expected)
    }

    @Test(arguments: [
        ("#REF!", NameBody.Kind.refError), ("Sheet1!#REF!", .refError), ("'O''Brien'!#REF!", .refError),
        (" #REF! ", .refError), ("SUM(#REF!,A1)", .partRefError), ("A!B!#REF!", .partRefError),
        ("'a'b'!#REF!", .partRefError), ("\"#REF!\"", .partRefError), ("[3]Sheet!#REF!", .external),
        ("'[2]S 1'!A1", .external), ("[1]!Name", .external), ("[0]!Name", .ordinary), ("\"[1]\"", .ordinary),
        ("Table1[1]", .ordinary), ("GET.CELL(7,A1)", .macro), ("1+\u{A0}get.cell(7,A1)", .macro),
        ("EVALUATE\u{A0}(A1)", .macro), ("EVALUATE\u{85}\t\n(A1)", .macro), ("_xlfn.EVALUATE(A1)", .macro),
        ("\u{3000}_xlfn.GET.WORKBOOK\u{2009}(1)", .macro), ("My.EVALUATE(A1)", .ordinary), ("EVALUATED(A1)", .ordinary),
        ("", .empty), (" \n ", .empty), ("0.2", .ordinary),
    ])
    func kindOfABody(body: String, kind: NameBody.Kind) {
        #expect(NameBody(body).kind == kind)
    }

    @Test func linkNumbersOfABody() {
        let body = NameBody("[2]S!A1+'[10]S'!B1+[2]!n+\"[7]\"+Tab[5]+[0]!m")
        #expect(body.links == [2, 10])
        #expect(body.brackets == [0, 2, 5, 7, 10])
        #expect(body.numbers == [.init(number: 2, count: 2), .init(number: 10, count: 1)])
    }

    @Test func listingOfNames() throws {
        let names = try table(
            definition("broken", "#REF!", "hidden=\"1\"") + definition("external", "[1]S!A1", "hidden=\"1\"")
                + definition("plain") + definition("kept", "1", "hidden=\"true\"")
                + definition("macro", "#REF!", "function=\"1\"") + "<definedName name=\"empty\"/>"
                + definition("after"))
        #expect(
            (0..<names.count).map { names.listing(of: $0) } == [
                .broken, .external, .ordinary, .hidden, .ordinary, .ordinary, .ordinary,
            ])
        #expect(names.kinds[5] == .empty)
        #expect(names.text(of: "AFTER") == Int(names.textOf[6]))
    }

    @Test func textsScopesAndDuplicates() throws {
        let names = try table(
            definition("Rate") + definition("RATE", "1", "localSheetId=\"0\"")
                + definition("rate", "1", "localSheetId=\"0\"") + definition("Straße") + definition("STRASSE")
                + definition("two words") + definition("x", "1", "localSheetId=\"-1\"") + definition("X"))
        #expect(names.count == 8)
        #expect(names.textCount == 4)
        #expect(names.textOf == [0, 0, 0, 1, 1, 2, 3, 3])
        #expect(names.scopes == [-1, 0, 0, -1, -1, -1, NameTable.unreadableScope, -1])
        // `Straße` and `STRASSE` share a key but are two names for Excel
        #expect(names.flags.map { $0.contains(.duplicate) } == [false, true, true, false, false, false, false, false])
        #expect(names.flags.map { $0.contains(.notOneWord) }.firstIndex(of: true) == 5)
        #expect(names.text(of: "nothing") == nil)
        #expect(Array(names.key(ofText: 1)) == Array("strasse".utf8))
    }

    @Test func manyNamesStayFound() throws {
        let names = try table((0..<5_000).map { definition("Имя_\($0)") }.joined())
        #expect(names.textCount == 5_000)
        var scratch: [UInt8] = []
        for i in 0..<5_000 {
            var word = "ИМЯ_\(i)"
            #expect(word.withUTF8 { names.text(ofWord: $0, scratch: &scratch) } == i)
        }
    }

    /// Long runs of quotes and brackets are read once, not once per character.
    @Test(.timeLimit(.minutes(1))) func hostileBodiesAreLinear() {
        for piece in ["'", "\"\"", "'a''", "\"a\"\"", "[1]", "[", "['", "[a]", "a[[b]", "#", "'x'!", "a:", "\u{3000}"] {
            let body = String(repeating: piece, count: 400_000)
            #expect(NameBody(body).kind != .empty || piece == "\u{3000}")
            _ = words(body)
        }
    }

    /// The fixtures of NAME-001: the group of every name as the reference gives it.
    @Test(arguments: [
        ("pos_groups_all.xlsx", ["ordinary", "broken"]),
        ("pos_hidden.xlsx", ["hidden", "ordinary"]),
        ("neg_unusual_case.xlsx", nil),
    ])
    func fixtures(name: String, listings: [String]?) async throws {
        let gate = await preflight(Fixtures.url("NAME-001/\(name)"), limits: ReadLimits(), log: NoLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let found = try await WorkbookNames.load(from: package, context: context)
        #expect(found.table.count > 0)
        if let listings {
            #expect((0..<found.table.count).map { "\(found.table.listing(of: $0))" }.sorted() == listings.sorted())
        } else {
            // `İd`, `ıd` and `Straße` are found by their plainer spellings
            for word in ["id", "STRASSE"] { #expect(found.table.text(of: word) != nil) }
        }
    }
}

private struct NoLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}
