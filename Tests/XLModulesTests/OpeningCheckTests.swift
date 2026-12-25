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
        ] { #expect(!OpeningFormula(placed).hasBareCell, "\(placed)") }
        #expect(OpeningFormula("S!$A:$B;S!$1:$2").hasSemicolon)
        #expect(!OpeningFormula("{1;2}").hasSemicolon && !OpeningFormula("\";\"").hasSemicolon)
        #expect(OpeningFormula("Table1[Column]").hasTableReference && OpeningFormula("Таблица1[a]").hasTableReference)
        #expect(!OpeningFormula("[1]S!A1").hasTableReference && !OpeningFormula("\"T[a]\"").hasTableReference)
        #expect(OpeningFormula("#REF!!$A$1").hasLostSheet && !OpeningFormula("#REF!").hasLostSheet)
        #expect(!OpeningFormula("\"#REF!!\"").hasLostSheet)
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
    @Test func mergedAreas() {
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
            let found = MergeOverlap.ranges(areas)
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
