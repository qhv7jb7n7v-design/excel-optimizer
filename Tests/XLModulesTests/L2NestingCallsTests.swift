import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// L2 never holds a name the module lets go (design 4.2, 7.2): computed addresses, dead names and
// accents. The two share no code; `L2NestingTests` has the places and the words.

@Suite struct L2NestingCallsTests {
    private static func random(_ pieces: [String], _ count: ClosedRange<Int>) -> String {
        (0..<Int.random(in: count)).map { _ in pieces.randomElement() ?? "" }.joined()
    }

    private static func table(_ names: [(name: String, body: String)]) -> NameTable {
        var builder = NameTable.Builder()
        for one in names {
            builder.add(one.name, localSheetId: nil, isHidden: false, isMacro: false, body: one.body)
        }
        return builder.finished()
    }

    @Test func aComputedAddressOfL2IsOneOfTheModule() {
        let pieces = [
            "INDIRECT", "indirect", "HYPERLINK", "HyperLink", "_xlfn.", "(", ")", ",", " ", "\n", "\u{A0}", "\u{2009}",
            "\u{205F}", "\u{1680}", "\"A1\"", "\"#\"", "\"", "&", "A1", "x", "_", ".", "Имя", "S!", "'S 1'!", "[1]",
        ]
        let search = WordSearch(names: Self.table([("Rate", "1")]), hasLinks: false)
        var found = 0
        for _ in 0..<200_000 {
            let text = Self.random(pieces, 1...8)
            var calls: L2Calls = []
            var mentions = RemovedNames.Found()
            var copy = text
            copy.withUTF8 { RemovedNames([1]).find(calledIn: $0, &mentions, &calls) }
            guard !calls.isEmpty else { continue }
            found += 1
            for isFormula in [true, false] {
                let collector = WordCollector(search)
                if isFormula { collector.formula(text, .plain) } else { collector.other(text) }
                let use = collector.finish()
                #expect(!calls.contains(.indirect) || use.computesIndirect, "\(text)")
                #expect(!calls.contains(.address) || use.computesAddress, "\(text)")
            }
        }
        #expect(found > 1_000)
    }

    @Test func aLiveNameOfL2IsOneOfTheModule() {
        let pieces = [
            "#REF!", "S!", "'S 1'!", "'It''s'!", "[1]", "[1]S!", "'[1]S'!", "A1", "+", " ", "\u{A0}", "'", "\"", "(",
            ")",
        ]
        for _ in 0..<200_000 {
            let body = Self.random(pieces, 1...4)
            if NameBody.kind(of: body) == .refError { #expect(RemovedNameKinds.isOnlyError(body), "\(body)") }
        }
    }

    /// With accents joined and apart, in either case.
    @Test func twoFormsThatAreOneNameForL2AreOneForTheModule() {
        let pieces = [
            "a", "É", "e\u{301}", "й", "и\u{306}", "Й", "ё", "Е\u{308}", "ß", "ς", "Σ", "İ", "ı", "\u{AC00}",
            "\u{1100}\u{1161}",
        ]
        var same = 0
        for _ in 0..<200_000 {
            let (first, second) = (Self.random(pieces, 1...2), Self.random(pieces, 1...2))
            guard first != second || !first.utf8.elementsEqual(second.utf8),
                RemovedNames.hash(of: first) == RemovedNames.hash(of: second)
            else { continue }
            same += 1
            #expect(NameKey.of(first) == NameKey.of(second), "\(first) \(second)")
        }
        #expect(same > 100)
    }
}
