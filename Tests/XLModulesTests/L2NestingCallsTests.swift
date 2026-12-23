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
            "INDIRECT", "indirect", "HYPERLINK", "HyperLink", "EVALUATE", "TextRef", "RUN", "Goto", "GET.NAME", "names",
            "FORMULA", "ON.TIME", "consolidate", "_xlfn.", "_xleta.", "_xlabcdefgh.", "_XLwS.", "_xl", "(", "(", "(",
            ")", ",", " ", "\n", "\u{A0}", "\u{2009}",
            "\u{205F}", "\u{1680}", "\"A1\"", "\"#\"", "\"", "&", "A1", "x", "_", ".", "Имя", "S!", "'S 1'!", "[1]",
        ]
        let search = WordSearch(names: Self.table([("Rate", "1")]), hasLinks: false)
        var found = 0
        for _ in 0..<200_000 {
            let text = Self.random(pieces, 1...8)
            for isFormula in [true, false] {
                var mentions = RemovedNames.Found()
                var copy = text
                copy.withUTF8 { RemovedNames([1]).find(calledIn: $0, &mentions, readsMacros: isFormula) }
                let calls = mentions.calls
                guard !calls.isEmpty else { continue }
                found += 1
                let collector = WordCollector(search)
                if isFormula { collector.formula(text, .plain) } else { collector.other(text) }
                let use = collector.finish()
                #expect(!calls.contains(.indirect) || use.computesIndirect, "\(text)")
                #expect(!calls.contains(.address) || use.computesAddress, "\(text)")
            }
        }
        #expect(found > 1_000)
    }

    /// Every function by itself, as a formula calls it: neither side has one the other lacks.
    @Test func bothHaveTheSameFunctions() {
        let search = WordSearch(names: Self.table([("Rate", "1")]), hasLinks: false)
        let functions = [
            "INDIRECT", "EVALUATE", "TEXTREF", "FORMULA", "FORMULA.ARRAY", "FORMULA.FILL", "FORMULA.GOTO",
            "FORMULA.CONVERT", "FORMULA.REPLACE", "DEFINE.NAME", "SET.NAME", "DELETE.NAME", "GET.NAME", "GET.DEF",
            "NAMES", "LIST.NAMES", "APPLY.NAMES", "RUN", "GOTO", "SELECT", "CONSOLIDATE", "ON.KEY", "ON.TIME",
            "ON.DATA", "ON.RECALC", "ON.ENTRY", "ON.DOUBLECLICK", "ON.SHEET", "ON.WINDOW", "ASSIGN.TO.OBJECT",
            "ASSIGN.TO.TOOL",
        ]
        let others = [
            "GET.CELL", "GET.FORMULA", "GET.WORKBOOK", "REFTEXT", "ABSREF", "SET.VALUE", "SUM", "FORMULA.FIND",
        ]
        for (function, isComputed) in functions.map({ ($0, true) }) + others.map({ ($0, false) }) {
            for name in [function, function.lowercased(), "_xlfn." + function, "_xlfn._xlws." + function] {
                for (arguments, isCall) in [("(A1)", isComputed), ("(\"Rate\")", false), ("s(A1)", false)] {
                    let text = "1+\(name)\(arguments)"
                    let collector = WordCollector(search)
                    collector.formula(text, .plain)
                    #expect(collector.finish().computesIndirect == isCall, "the module: \(text)")
                    #expect(L2Formula.computedCalls(text).contains(.indirect) == isCall, "L2: \(text)")
                }
            }
        }
    }

    /// L2 holds by its own list what is reserved, a macro or not one word: never more than the module.
    @Test func aNameL2KeepsForAFeatureIsOneOfTheModule() {
        let pieces = [
            "_xl", "Slicer_", "Срез_", "NativeTimeline_", "Timeline_", "ExternalData", "solver_", "Print_Area",
            "Criteria",
            "a", "1", "_", ".", " ", "+", "\u{A0}", "\u{205F}", "'", "Ж", "\\", "?", "[1]", "!",
        ]
        var held = 0
        for _ in 0..<100_000 {
            let name = Self.random(pieces, 1...3)
            guard ReservedNames.isReserved(name) else { continue }
            held += 1
            let table = Self.table([(name, "S!$A$1")])
            var bodies = NameBodies()
            bodies.add("S!$A$1", table) { _ in }
            let use = NameUse.decide(table, bodies, BookMentions(texts: table.textCount))
            #expect(use.reasons[0] != nil, "\(name)")
        }
        #expect(held > 1_000)
        let bodies = [
            "GET.CELL", "GET.", "get.x", "EVALUATE", "_xlfn.", "_xleta.", "(", " ", "A1", "\"", "x", ".", ")", "S!",
            "[1]",
            "'S 1'!",
        ]
        held = 0
        for _ in 0..<100_000 {
            let body = Self.random(bodies, 1...4)
            guard L2Formula.callsMacroFunction(body) else { continue }
            held += 1
            #expect(NameBody.callsXLM(body), "\(body)")
        }
        #expect(held > 1_000)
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
