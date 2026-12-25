import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

@Suite struct OpeningCheckTests {
    @Test func addressesExcelDoesNotUnderstand() {
        for bad in ["$f5a$5", "$#REF!.$A$1", "$Sheet1.A1", "A$", "$", "SUM($A$1,$ABCD$1)", "$A$1$", "$A$12345678"] {
            #expect(OpeningFormula(bad).hasBadAddress, "\(bad)")
            #expect(OpeningFormula.mayTell(bad), "\(bad)")
        }
        for good in [
            "$A$1", "A$1", "$A1", "$a$1", "$A:$C", "$1:$3", "SUM(Sheet1!$A$1:$B$2)", "'It''s $x'!$A$1", "\"$x\"&A1",
            "Table1[$x]", "$A$1%+$B$2^2", "IF($A1>0,$B$1&\"$\",0)",
        ] { #expect(!OpeningFormula(good).hasBadAddress, "\(good)") }
        // the shortcut knows the ordinary ones
        for plain in ["SUM(Sheet1!$A$1:$B$2)", "$A:$C", "$1:$3", "IF($C2>0,VLOOKUP(A$2,$A$1:$D$50,3),YEAR(A1))"] {
            #expect(!OpeningFormula.mayTell(plain), "\(plain)")
        }
    }

    @Test func argumentsOfTheRoundingFunctions() {
        for bad in ["FLOOR(A1)", "CEILING(1,2,3)", "SUM(floor(SUM(1,2)))", "CEILING()", "FLOOR({1,2})"] {
            #expect(OpeningFormula(bad).hasWrongArguments, "\(bad)")
            #expect(OpeningFormula.mayTell(bad), "\(bad)")
        }
        for good in [
            "FLOOR(A1,2)", "CEILING(SUM(1,2,3),2)", "FLOOR.MATH(1)", "_xlfn.CEILING.MATH(1,2,3)", "MYFLOOR(1)",
            "FLOOR(\"a,b\",2)", "'FLOOR'(1)", "FLOOR",
        ] { #expect(!OpeningFormula(good).hasWrongArguments, "\(good)") }
    }

    @Test func formsOfNames() {
        for bare in ["A1", "$A$1:$B$2", "SUM(A1)", "Sheet1!A1,B2"] {
            #expect(OpeningFormula(bare).hasBareCell, "\(bare)")
        }
        for placed in [
            "Sheet1!$A$1:$B$2", "\"A1\"", "LOG10(5)", "Таблица[A1]", "[1]Лист!A1", "A1!B2", "XFE1", "A1048577",
            "A:A", "$1:$1", "Name1x", "5",
            // letters with marks of their own, and what nobody knows in a formula
            "\u{0921}\u{0947}A1", "\u{041A}\u{0418}\u{0306}A1", "e\u{0301}B2", "\u{2122}A1", "A1\u{1F600}",
            "\u{20AC}A1+1",
        ] { #expect(!OpeningFormula(placed).hasBareCell, "\(placed)") }
        #expect(OpeningFormula("S!$A:$B;S!$1:$2").hasSemicolon)
        #expect(!OpeningFormula("{1;2}").hasSemicolon && !OpeningFormula("\";\"").hasSemicolon)
        #expect(OpeningFormula("Table1[Column]").hasTableReference && OpeningFormula("Таблица1[a]").hasTableReference)
        #expect(!OpeningFormula("[1]S!A1").hasTableReference && !OpeningFormula("\"T[a]\"").hasTableReference)
        #expect(OpeningFormula("#REF!!$A$1").hasLostSheet && !OpeningFormula("#REF!").hasLostSheet)
        #expect(!OpeningFormula("\"#REF!!\"").hasLostSheet)
    }

    /// A word with a sign nobody knows is not judged at all.
    @Test func signsNobodyKnows() {
        for text in ["\u{2122}$A$1", "$x\u{2122}", "\u{2122}FLOOR(1)", "\u{1F600}Table[a]"] {
            #expect(OpeningFormula(text) == OpeningFormula("5"), "\(text)")
        }
        // the words around it still are
        #expect(OpeningFormula("\u{2122}+A1").hasBareCell && OpeningFormula("\u{00A0}A1").hasBareCell)
    }

    /// What `mayTell` leaves out has nothing to tell.
    @Test func theShortcutMissesNothing() {
        let signs = [
            "$", "$", "A", "B", "xy", "ABCD", "1", "12345678", "(", ")", ",", ";", ":", "!", "'", "\"", "[", "]", "{",
            "}", ".", "_", "#", " ", "+", "é", "\u{00A0}", "?", "\\", "FLOOR(", "CEILING(", "FLOOR.", "%",
        ]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<60_000 {
            let text = (0..<Int.random(in: 1...9, using: &random)).compactMap { _ in signs.randomElement() }.joined()
            let formula = OpeningFormula(text)
            if formula.hasBadAddress || formula.hasWrongArguments { #expect(OpeningFormula.mayTell(text), "\(text)") }
        }
    }

    @Test func numbers() {
        func isFault(_ pieces: String...) -> Bool {
            var check = NumberCheck()
            check.start()
            for var piece in pieces { piece.withUTF8 { check.read($0) } }
            return check.isFault
        }
        for good in ["1", "-1.5", "+.5", "1.", "1E400", "1e-5", " 12 ", "\n1\n", "0.1E+7", ""] {
            #expect(!isFault(good), "\(good)")
        }
        for bad in ["NaN", "INF", "-INF", "1,5", "1.2.3", "1e", "-", ".", "1 2", " ", "1e5.0", "0x10", "1-"] {
            #expect(isFault(bad), "\(bad)")
        }
        #expect(!isFault("1", "2.", "5", "E1") && isFault("1", ",5") && isFault("1.5", ".5"))
        #expect(!NumberCheck().isFault)
    }

    /// Against every pair, one by one: an area counts when it meets another one that stands before it.
    @Test func mergedAreas() throws {
        for _ in 0..<2_000 {
            let areas = (0..<Int.random(in: 0...8)).map { _ in
                let (row, column) = (Int.random(in: 1...9), Int.random(in: 1...6))
                return CellArea(
                    firstRow: row, firstColumn: column, lastRow: row + Int.random(in: 0...3),
                    lastColumn: column + Int.random(in: 0...2))
            }
            func meet(_ a: CellArea, _ b: CellArea) -> Bool {
                a.firstRow <= b.lastRow && b.firstRow <= a.lastRow && a.firstColumn <= b.lastColumn
                    && b.firstColumn <= a.lastColumn
            }
            let isWrong = areas.indices.contains { i in areas[..<i].contains { meet($0, areas[i]) } }
            let found = try MergeOverlap.ranges(areas)
            #expect(found.isEmpty == !isWrong, "\(areas.map(\.reference))")
            #expect(found.allSatisfy { area in areas.contains(area) })
        }
    }

    @Test func quotesOfNumberFormats() {
        for bad in ["\"kg", "0\"a\"\"b", "0 \"kg\" \"", "[Red]\"x"] {
            #expect(StyleOpeningCheck.hasOpenQuote(bad), "\(bad)")
        }
        for good in ["0.00", "0\\\"", "_\"0", "*\"0", "0\"kg\"", "[$\"-409]0", "\"\"", "0\\", "[Red"] {
            #expect(!StyleOpeningCheck.hasOpenQuote(good), "\(good)")
        }
    }

    @Test func aFormatOfOpenBracketsIsReadOnce() {
        let clock = ContinuousClock()
        let start = clock.now
        let brackets = String(repeating: "[", count: 1 << 20)
        #expect(!StyleOpeningCheck.hasOpenQuote(brackets))
        #expect(StyleOpeningCheck.hasOpenQuote(brackets + "\"x"))
        #expect(StyleOpeningCheck.hasOpenQuote(brackets + "]\"x"))
        #expect(clock.now - start < timeLimit(5))
    }

    @Test func theSearchForOverlapsCanBeStopped() async {
        let areas = (1...10_000).map { CellArea(firstRow: $0, firstColumn: 1, lastRow: $0, lastColumn: 2) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MergeOverlap.ranges(areas).count
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func columnsAsBits() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var (bits, set) = (ColumnSet(), Set<Int>())
            for _ in 0..<3 {
                var other = ColumnSet()
                for _ in 0..<Int.random(in: 0...6, using: &random) {
                    let column = Int.random(in: 1...300, using: &random)
                    other.insert(column)
                    set.insert(column)
                }
                bits.formUnion(other)
            }
            #expect((0...400).allSatisfy { bits.contains($0) == set.contains($0) })
            #expect(bits.isEmpty == set.isEmpty)
        }
        var edges = ColumnSet()
        for column in [0, -1, 16_385, Int.max] { edges.insert(column) }
        #expect(edges.isEmpty && !edges.contains(-1) && !edges.contains(Int.max))
        edges.insert(16_384)
        #expect(edges.contains(16_384))
    }

    /// The search with vectors says of a formula what the plain one, byte by byte, does.
    @Test func theFastSearchForSignsIsTheSame() {
        func plain(_ formula: String) -> Bool {
            let bytes = Array(formula.utf8).map { 0x41...0x5A ~= $0 ? $0 | 0x20 : $0 }
            func holds(_ word: String, _ at: Int) -> Bool { bytes[at...].starts(with: Array(word.utf8)) }
            var hasBracket = false
            for index in bytes.indices {
                if holds("#ref!", index) || holds("_xludf.", index) { return true }
                if bytes[index] == UInt8(ascii: "[") {
                    if index + 1 < bytes.count, 0x30...0x39 ~= bytes[index + 1] { return true }
                    hasBracket = true
                } else if bytes[index] == UInt8(ascii: "]") {
                    hasBracket = false
                } else if hasBracket, holds(".xl", index) {
                    return true
                }
            }
            return false
        }
        let pieces = [
            "#", "#REF!", "#ref", "[", "]", "[1]", "[a", "_", "_xludf.", "_XLUDF.", "_xl", ".xl", ".XLSX", "$", "\"",
            "[[",
            "é", "\u{1F600}",
        ]
        let filler = Array("ABCDEFxyz0123456789+-*/(),!: ~^\\WY{}")
        var random = SystemRandomNumberGenerator()
        var told = 0
        for _ in 0..<20_000 {
            var text = ""
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                text += String((0..<Int.random(in: 0...20, using: &random)).compactMap { _ in filler.randomElement() })
                if Bool.random() { text += pieces.randomElement() ?? "" }
            }
            let expected = plain(text)
            told += expected ? 1 : 0
            #expect(FormulaJudge.mayTell(text) == expected, "\(text)")
            let bytes = Array(text.utf8)
            let first = bytes.firstIndex { [0x23, 0x5B, 0x5F].contains($0) } ?? bytes.count
            #expect(bytes.withUnsafeBufferPointer { FormulaJudge.firstSign(in: $0) } <= first, "\(text)")
        }
        #expect(told > 500)
    }

    @Test func lengthsAreUnitsOfUTF16AfterEscapes() {
        #expect(OpeningText.length(of: "a_x000a_b") == 3)
        #expect(OpeningText.length(of: "__x000A_") == 2)
        #expect(OpeningText.length(of: "_x000A") == 6 && OpeningText.length(of: "_X000A_") == 7)
        #expect(OpeningText.length(of: "_x0041_x0041_") == 7)
        #expect(OpeningText.length(of: "\u{1F600}я") == 3)
    }

    @Test func trashItems() {
        func isTrash(_ name: String) -> Bool { PartName(rawValue: name).isTrashItem }
        #expect(isTrash("/[trash]/0000.dat") && isTrash("/[Trash]/00aF.DAT"))
        for other in [
            "/[trash]/readme.txt", "/[trash]/000.dat", "/[trash]/00000.dat", "/[trash]/000g.dat", "/x/[trash]/0000.dat",
            "[trash]/0000.dat", "/[trash]/0000.dat/x", "/trash/0000.dat",
        ] { #expect(!isTrash(other), "\(other)") }
    }
}
