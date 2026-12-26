import Foundation
import Testing
import XLCore

@testable import XLReport

@Suite struct ContentListTests {
    private func text(_ file: ContentListFile, separator: Character = ";") -> String {
        String(decoding: ContentListCSV.data(file, separator: separator).dropFirst(3), as: UTF8.self)
    }

    @Test(arguments: ReportLanguage.allCases) func theNameFitsTheDisk(language: ReportLanguage) {
        func name(_ book: String) -> String { ContentListFile([], of: book, language: language).name }
        let long = name(String(repeating: "Ж", count: 118) + ".xlsx")
        #expect((250...251).contains(long.utf8.count) && long.hasPrefix("ЖЖ"))
        #expect(name("..a.xlsx").hasPrefix("a \u{2013} ") && name("...").first?.isLetter == true)
    }

    @Test(arguments: [
        "=1+1", "+1", "-1", "@SUM(A1)", "\t=1", "\r=1", "\n=1", "＝1", "＋1", "－1", "＠a", "=\u{301}1",
        "=HYPERLINK(\"http://x\";\"y\")",
    ])
    func whatASpreadsheetWouldRunGetsAnApostrophe(value: String) throws {
        let piece = try #require(ContentListCSV.pieces(value).first)
        #expect(piece.unicodeScalars.first == "'")
    }

    @Test(arguments: ["Sheet \"A\", B5", "a=1", "", "A1 - B1", "well-known", "1 = 1", "SUM(A1:B2)"])
    func otherCellsStayAsTheyAre(value: String) {
        #expect(ContentListCSV.pieces(value) == [value])
    }

    /// Whatever a program splits the file at, no cell of its begins a formula.
    @Test(arguments: [",", ";", "\t", "|", "\n", "\r\n", ":", "^", " "])
    func noOtherSeparatorMakesAFormula(separator: String) {
        for sign in ["=", "+", "-", "@", "＝"] {
            for between in ["", " ", "\"", "' ", "\u{A0}"] {
                let value = "first" + separator + between + sign + "cmd|'/c calc'!A1"
                for own: Character in [",", ";"] {
                    let file = ContentListFile(name: "x", header: ["a", "b"], records: [[value, value]])
                    // split without regard to the quotes, then the quotes and the blanks are dropped
                    for cell in text(file, separator: own).components(separatedBy: separator) {
                        let start = cell.unicodeScalars.first { !$0.properties.isWhitespace && $0 != "\"" }
                        #expect(start.map { !"=+-@＝".unicodeScalars.contains($0) } ?? true, "\(value) → \(cell)")
                    }
                }
            }
        }
    }

    /// Excel tears a longer field, and a formula could begin at the tear.
    @Test func aCellHoldsWhatExcelTakes() {
        let limit = ContentListCSV.cellLimit
        let whole = String(repeating: "a", count: limit) + "=1+1" + String(repeating: "🙂", count: limit)
        let pieces = ContentListCSV.pieces(whole)
        #expect(pieces.count == 4 && pieces.allSatisfy { $0.utf16.count <= limit })
        #expect(pieces[1].hasPrefix("'=1+1"))
        #expect(pieces.joined().replacing("'", with: "") == whole)
        // the place stands on every row
        let rows = ContentListCSV.rows(["Sheet “A”, B1", whole, "short", ""])
        #expect(rows.count == 4 && rows.allSatisfy { $0[0] == "Sheet “A”, B1" && $0[2] == "short" })
        #expect(ContentListCSV.pieces(String(repeating: "=", count: limit)).allSatisfy { $0.utf16.count <= limit })
    }

    @Test func theFileStartsWithTheMarkAndEscapesEveryRecord() {
        let file = ContentListFile(name: "x", header: ["Place", "Before"], records: [["=A1", "a\nb \"c\""]])
        #expect(ContentListCSV.data(file, separator: ";").starts(with: [0xEF, 0xBB, 0xBF]))
        #expect(text(file) == "\"Place\";\"Before\"\r\n\"'=A1\";\"a\nb \"\"c\"\"\"\r\n")
    }

    @Test func theSeparatorFollowsTheDecimalSign() {
        #expect(ContentListCSV.separator(for: Locale(identifier: "ru_RU")) == ";")
        #expect(ContentListCSV.separator(for: Locale(identifier: "en_US")) == ",")
    }

    @Test func theListOfTheCommandLineHasTheTextsWhole() {
        let file = ContentListFile(ContentSample.fixes.map(ContentListRow.init), of: "Book.xlsx", language: .ru)
        #expect(file.name == "Book – список изменений" && file.records.count == ContentSample.fixes.count)
        #expect(file.header == ["Место", "Было", "Станет", "Что теряется"])
        #expect(file.records[0][0] == "Лист «Цены», B14:B20, ячеек: 7" && !file.records[0][1].isEmpty)
        #expect(file.records[1][1...2] == [ContentSample.formula, "42"])
    }
}
