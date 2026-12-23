import Foundation
import Testing

@testable import XLPackage

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let formulaName = XMLName(.spreadsheetML, "f")
private let attributeName = XMLName(nil, "m")
private let vocabulary = XMLVocabulary([formulaName, attributeName])

/// The numbers in brackets of a text, without the brackets.
private func numbers(in text: String) -> [Range<Int>] {
    let bytes = Array(text.utf8)
    var result: [Range<Int>] = []
    var index = 0
    while index < bytes.count {
        index += 1
        guard bytes[index - 1] == UInt8(ascii: "[") else { continue }
        let start = index
        while index < bytes.count, SplicePatch.isDigit(bytes[index]) { index += 1 }
        if index > start, index < bytes.count, bytes[index] == UInt8(ascii: "]") { result.append(start..<index) }
    }
    return result
}

/// Reads each `<f>` and its `m` attribute with SAX2, asks `RawFormula` for every number, and patches the part.
private final class Renumberer: XMLTagHandler {
    let change: (Int) -> Int
    var patches = SplicePatchList()
    var texts: [String] = []
    var refused = 0
    var failure: SplicePatchError?
    private var text = ""

    init(_ change: @escaping (Int) -> Int) {
        self.change = change
    }

    private func renumber(_ text: String, _ range: Range<Int64>, _ place: RawFormula.Place, _ window: XMLTagWindow) {
        texts.append(text)
        guard RawFormula.mayHoldNumber(text), let raw = window.bytes(range) else { return }
        let formula = RawFormula(raw, at: range.lowerBound, in: place, text: text)
        for number in numbers(in: text) {
            guard let digits = formula.digits(number),
                let old = Int(String(decoding: Array(text.utf8)[number], as: UTF8.self))
            else {
                refused += 1
                continue
            }
            do throws(SplicePatchError) {
                try patches.add(SplicePatch(.digits, digits, replacement: Array(String(change(old)).utf8)))
            } catch {
                failure = error
            }
        }
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard element.name == vocabulary.id(of: formulaName) else { return .proceed }
        if let name = vocabulary.id(of: attributeName), let value = element.attribute(name),
            let span = window.attribute(name, of: element, tag)
        {
            renumber(value, span.value, .attribute, window)
        }
        text = ""
        window.hold(from: tag.start)
        return .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        text = value
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard name == vocabulary.id(of: formulaName) else { return .proceed }
        renumber(text, element.content, .content, window)
        window.release()
        return .proceed
    }
}

private func part(_ body: String) -> String {
    "\u{FEFF}<w xmlns=\"\(main)\">\(body)</w>"
}

/// The part with its numbers changed, and how many of them could not be.
private func renumbered(_ body: String, _ change: @escaping (Int) -> Int) throws -> (body: String, refused: Int) {
    let bytes = Array(part(body).utf8)
    let handler = Renumberer(change)
    _ = try XMLTagWalk.run(
        handler, over: MemoryByteSource(bytes), vocabulary: vocabulary, tracked: [formulaName],
        detailed: [formulaName], limits: ReadLimits())
    #expect(handler.failure == nil)
    let source = PatchedSource(MemoryByteSource(bytes), patches: handler.patches)
    var output: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 100)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { break }
        output += buffer[..<count]
    }
    let text = String(decoding: output, as: UTF8.self)
    let empty = part("")
    let head = empty.utf8.count - "</w>".utf8.count
    #expect(text.utf8.prefix(head).elementsEqual(empty.utf8.prefix(head)))
    return (String(decoding: text.utf8.dropFirst(head).dropLast("</w>".utf8.count), as: UTF8.self), handler.refused)
}

@Suite struct RawFormulaTests {
    /// Read with SAX2, patched, compared byte for byte.
    @Test func onlyTheDigitsChange() throws {
        let cases: [(String, String)] = [
            ("<f>[9]A!B1</f>", "<f>[10]A!B1</f>"),
            ("<f>[100]A!B1</f>", "<f>[7]A!B1</f>"),
            (
                "<f>&apos;[9]Лист 1&apos;!A1+&#39;[100]漢😀&#x27;!A1</f>",
                "<f>&apos;[10]Лист 1&apos;!A1+&#39;[7]漢😀&#x27;!A1</f>"
            ),
            ("<f>\"é\"&amp;[9]A!B1&amp;[9]!Имя</f>", "<f>\"é\"&amp;[10]A!B1&amp;[10]!Имя</f>"),
            ("<f>\r\n[9]A!B1 +\t\r\n\r[100]A!B1\n</f>", "<f>\r\n[10]A!B1 +\t\r\n\r[7]A!B1\n</f>"),
            ("<f m=\"&quot;ж&quot;&amp;'[9]A'!B1\"/>", "<f m=\"&quot;ж&quot;&amp;'[10]A'!B1\"/>"),
            ("<f m = '\r\n[9]!M\t&#10;[100]!M'>[9]A!B1</f >", "<f m = '\r\n[10]!M\t&#10;[7]!M'>[10]A!B1</f >"),
            ("<f>[9][9][100]</f>", "<f>[10][10][7]</f>"),
            // no number: nothing to do
            ("<f>T[[#Data],[x]]+9</f>", "<f>T[[#Data],[x]]+9</f>"), ("<f/>", "<f/>"),
        ]
        for (source, expected) in cases {
            let result = try renumbered(source) { $0 == 9 ? 10 : 7 }
            #expect(result.body.utf8.elementsEqual(expected.utf8), "\(source) gave \(result.body)")
            #expect(result.refused == 0, "\(source)")
        }
    }

    /// Each number is written in a way we do not edit, and stays; the plain `[9]` beside a reference is still ours.
    @Test func numbersNotSpelledPlainlyHaveNoAnswer() throws {
        let cases: [(String, String, Int)] = [
            ("<f>&#91;9]A!B1+[9]A!B1</f>", "<f>&#91;9]A!B1+[10]A!B1</f>", 1),
            ("<f>[9&#93;A!B1+[9]A!B1</f>", "<f>[9&#93;A!B1+[10]A!B1</f>", 1),
            ("<f>[&#x39;]A!B1</f>", "<f>[&#x39;]A!B1</f>", 1),
            ("<f>[1&#48;0]A!B1</f>", "<f>[1&#48;0]A!B1</f>", 1),
            ("<f m=\"[&#57;]!M\"/>", "<f m=\"[&#57;]!M\"/>", 1),
            // markup inside: no number of the formula, wherever it stands
            ("<f><![CDATA[[9]A!B1]]></f>", "<f><![CDATA[[9]A!B1]]></f>", 1),
            ("<f>[9]A!B1<!-- [9] --></f>", "<f>[9]A!B1<!-- [9] --></f>", 1),
            ("<f>[9]A!B1+[<!-- -->9]A!B1</f>", "<f>[9]A!B1+[<!-- -->9]A!B1</f>", 2),
            ("<f>[9]A!B1<?pi [9]?></f>", "<f>[9]A!B1<?pi [9]?></f>", 1),
        ]
        for (source, expected, refused) in cases {
            let result = try renumbered(source) { _ in 10 }
            #expect(result.body == expected, "\(source)")
            #expect(result.refused == refused, "\(source)")
        }
    }

    @Test func aRangeThatIsNotANumberHasNoAnswer() {
        let text = "[12]A!B3+T[x4]"
        let formula = RawFormula(Array(text.utf8), at: 1000, in: .content, text: text)
        #expect(formula.digits(1..<3) == 1001..<1003)
        for wrong in [0..<3, 1..<2, 2..<3, 1..<4, 1..<1, 7..<8, 12..<13, 11..<13, 13..<14, 13..<20, 40..<41, 0..<0] {
            #expect(formula.digits(wrong) == nil, "\(wrong)")
        }
    }

    /// Bytes and text of different formulas, and references that are none: refusal, not a wrong offset.
    @Test func bytesThatDoNotReadAsTheTextHaveNoAnswer() {
        for (raw, text) in [
            ("+[1]A!B1", "[1]A!B1"), ("[1]A!B1", "[1]A!B2"), ("&nbsp;[1]A!B1", " [1]A!B1"), ("&[1]A!B1", "&[1]A!B1"),
            ("[1]\u{E9}", "[1]e\u{301}"), ("", "[1]"), ("[1]", ""), ("[1]", "[1]]"),
        ] {
            let formula = RawFormula(Array(raw.utf8), at: 0, in: .content, text: text)
            for range in numbers(in: text) + [1..<2, 2..<3] { #expect(formula.digits(range) == nil, "\(raw)") }
        }
        // white space is told apart by place
        let raw = Array("[1]A!\tB1".utf8)
        #expect(RawFormula(raw, at: 0, in: .content, text: "[1]A!\tB1").digits(1..<2) == 1..<2)
        #expect(RawFormula(raw, at: 0, in: .attribute, text: "[1]A! B1").digits(1..<2) == 1..<2)
        #expect(RawFormula(raw, at: 0, in: .attribute, text: "[1]A!\tB1").digits(1..<2) == nil)
    }

    @Test func onlyABracketWithADigitNeedsATable() {
        for text in ["[1]A!B1", "'[12]A'!B1", "T[2]", "\"[3]\"", "[[4]"] {
            #expect(RawFormula.mayHoldNumber(text), "\(text)")
        }
        for text in ["", "A1+9", "T[x1]", "[", "1[", "[ 1]", "[٣]", "]1"] {
            #expect(!RawFormula.mayHoldNumber(text), "\(text)")
        }
    }

    /// A hostile formula: every number stands behind a reference of its own.
    @Test func thousandsOfNumbersInOneFormula() throws {
        let count = 50_000
        func body(_ number: Int) -> String {
            "<f>" + String(repeating: "&apos;[\(number)]Я&apos;!A1+", count: count) + "1</f>"
        }
        let start = ContinuousClock.now
        let bytes = Array(body(100).utf8).dropFirst(3).dropLast(4)
        let text = String(repeating: "'[100]Я'!A1+", count: count) + "1"
        let formula = RawFormula(Array(bytes), at: 0, in: .content, text: text)
        let ranges = numbers(in: text).compactMap(formula.digits)
        #expect(ranges.count == count)
        #expect(
            ranges.allSatisfy { bytes[(3 + Int($0.lowerBound))..<(3 + Int($0.upperBound))].elementsEqual("100".utf8) })
        #expect(ContinuousClock.now - start < timeLimit(20))
    }
}
