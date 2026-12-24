// The work of A-08 and GSHEET-001 grows with the text and not faster, and formulas beyond the limits of Excel are told of.

import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

/// Whether twice the work takes about twice the time, not four times. The time is that of this thread, the least of
/// several rounds: other work on the machine slows a round down and never makes it faster.
private func isLinear(_ size: Int, _ work: (Int) throws -> Void) rethrows -> Bool {
    func seconds(_ size: Int) throws -> Double {
        func now() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        let start = now()
        try work(size)
        return now() - start
    }
    var once = Double.infinity
    var twice = Double.infinity
    for _ in 0..<8 {
        once = min(once, try seconds(size))
        twice = min(twice, try seconds(2 * size))
        if twice < 2.8 * once { return true }
    }
    return false
}

private func tokens(_ formula: String) -> ([FormulaToken], [UInt8]) {
    (FormulaLexer.tokens(of: formula), Array(formula.utf8))
}

private func nested(_ open: String, _ close: String, _ depth: Int) -> String {
    String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)
}

private let noNames = FormulaSearch(
    names: nil, sheets: SheetTitles(SheetDirectory(source: .workbookXML, orderKnown: true, entries: [])),
    links: [Bool](repeating: true, count: 4_000), failure: nil)

@Suite(.serialized) struct FormulaGrowthTests {
    /// Below the limits of `FormulaLimits`, which would hide it.
    @Test(arguments: [("LET(a,", ",a)"), ("LET(", ",1,1)"), ("TEXT(1,", ")"), ("TEXT(", ",\"0\")"), ("LAMBDA(", ",1)")])
    func nestedCallsAreReadOnce(open: String, close: String) {
        #expect(
            isLinear(3_000) { depth in
                let (tokens, bytes) = tokens(nested(open, close, depth))
                _ = GoogleForms.verdict(tokens, bytes, isExport: true)
            })
    }

    @Test func aFormatWithOpenBracketsIsReadOnce() {
        #expect(isLinear(8_000) { _ = GoogleForms.kind(ofFormat: String(repeating: "[", count: $0) + "x") })
        #expect(GoogleForms.kind(ofFormat: "[[[yyyy") == .textLetters)
        #expect(GoogleForms.kind(ofFormat: "[Red]0.0") == .textError)
    }

    @Test func aFunctionOfManyPrefixesIsReadOnce() {
        #expect(
            isLinear(8_000) { count in
                let (tokens, bytes) = tokens(String(repeating: "_xl.", count: count) + "SORT(A1)")
                _ = GoogleForms.verdict(tokens, bytes, isExport: true)
            })
    }

    /// Links and cells grow together: once for every cell would be four times the work.
    @Test func linksOfASharedFormulaAreCountedOnce() throws {
        func scan(_ size: Int) throws -> SheetFormulaFacts {
            let formula = (1...size).map { "[\($0)]!a" }.joined(separator: "+")
            let cells = (2...(40 * size)).map {
                "<row r=\"\($0)\"><c r=\"A\($0)\"><f t=\"shared\" si=\"0\"/></c></row>"
            }
            let text =
                "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData><row r=\"1\">"
                + "<c r=\"A1\"><f t=\"shared\" ref=\"A1:A\(40 * size)\" si=\"0\">\(formula)</f></c></row>\(cells.joined())"
                + "</sheetData></worksheet>"
            let found = try SheetScanner.scan(limits: ReadLimits(), formulas: (noNames, 0)) {
                MemoryByteSource(Array(text.utf8))
            }
            return try #require(found.formulas)
        }
        let facts = try scan(100)
        #expect(facts.links.count == 100 && facts.links.values.allSatisfy { $0 == 4_000 })
        #expect(facts.kinds[.link]?.count == 4_000)
        #expect(try isLinear(400) { _ = try scan($0) })
    }

    /// A new text under the same number, and cells whose formula says nothing.
    @Test func sharedFormulasAreCountedByTheirOwnText() {
        var facts = SheetFormulaFacts()
        var shared = SharedVerdicts()
        func verdict(_ links: [UInt32]) -> FormulaVerdict { FormulaVerdict(marks: .link, links: links) }
        shared.declare(0, verdict([1, 2]), in: &facts)
        shared.use(0)
        shared.use(0)
        shared.use(5)
        shared.declare(0, verdict([2]), in: &facts)
        shared.use(0)
        shared.declare(1, FormulaVerdict(), in: &facts)
        shared.use(1)
        shared.finish(in: &facts)
        #expect(facts.links == [1: 2, 2: 3])
    }

    // MARK: names

    private func names(_ bodies: [String], opened: () -> Void = {}) throws -> WorkbookNames {
        let text =
            "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><definedNames>"
            + bodies.enumerated().map { "<definedName name=\"n_\($0)\">\($1)</definedName>" }.joined()
            + "</definedNames></workbook>"
        func source() -> MemoryByteSource {
            opened()
            return MemoryByteSource(Array(text.utf8))
        }
        return try WorkbookNames.read(
            source(), sheets: SheetDirectory(source: .workbookXML, orderKnown: true, entries: []), limits: ReadLimits())
    }

    @Test func whoUsesWhomIsAskedOnlyWhenANameIsBroken() throws {
        var count = 0
        #expect(try names(["1", "n_0+n_2", "n_0"], opened: { count += 1 }).marks == nil)
        #expect(count == 1)
        let found = try #require(try names(["#REF!", "n_0+n_0+n_2", "5", "n_1"], opened: { count += 1 }).marks)
        #expect(count == 3)
        func marks(_ name: String) -> FormulaMarks {
            found.marks(of: QualifiedName(word: name, prefix: .none), on: nil, noNames.sheets)
        }
        #expect(["n_0", "n_1", "n_2", "n_3"].map(marks) == [.brokenName, .brokenName, [], .brokenName])
    }

    @Test func namesThatUseManyNamesTakeLinearTime() throws {
        let linear = try isLinear(2_000) { count in
            // every body uses the next twenty, the last one is broken
            let bodies = (0..<count).map { index in
                index == count - 1
                    ? "#REF!" : (1...20).map { "n_\(min(index + $0, count - 1))" }.joined(separator: "+")
            }
            _ = try #require(try names(bodies).marks)
        }
        #expect(linear)
    }

    // MARK: limits

    @Test func aFormulaBeyondTheLimitsIsNotJudged() {
        var export = noNames
        export.isGoogleExport = true
        func marks(_ formula: String, _ search: FormulaSearch) -> FormulaMarks {
            FormulaJudge(search, sheet: nil).verdict(of: formula).marks
        }
        let deepest = nested("SUM(", ")", 65)
        #expect(marks(deepest + "+#REF!", noNames) == .brokenRef)
        #expect(marks("SUM(" + deepest + ")+#REF!", noNames) == .unchecked)
        #expect(marks("SUM(" + deepest + ")", export) == .unchecked)
        // brackets without a function are no level
        #expect(marks(nested("(", ")", 100) + "+#REF!", noNames) == .brokenRef)

        let long = String(repeating: "1", count: 8_192 - 6)
        #expect(marks(long + "+#REF!", noNames) == .brokenRef)
        #expect(marks(long + "1+#REF!", noNames) == .unchecked)
        // nothing in it to judge
        #expect(marks(long + "1+A1+A2", noNames) == [])
        // characters, not bytes, and without what stands in the file only
        #expect(marks("\"" + String(repeating: "я", count: 8_000) + "\"&#REF!", noNames) == .brokenRef)
        #expect(marks("\"" + String(repeating: "😀", count: 5_000) + "\"&#REF!", noNames) == .unchecked)
        #expect(marks(String(repeating: "_xlfn.X(1)+", count: 1_000) + "#REF!", noNames) == .brokenRef)
    }
}
