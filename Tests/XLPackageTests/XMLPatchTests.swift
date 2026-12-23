import Foundation
import Testing

@testable import XLPackage

// MARK: - helpers

/// Hands out the bytes in pieces of the given sizes, cycling; may fail after some bytes.
private final class PieceSource: ByteSource {
    private let bytes: [UInt8]
    private let sizes: [Int]
    private let failsAt: Int?
    private var produced = 0
    private var turn = 0

    init(_ bytes: [UInt8], sizes: [Int] = [], failsAt: Int? = nil) {
        self.bytes = bytes
        self.sizes = sizes
        self.failsAt = failsAt
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if let failsAt, produced >= failsAt { throw .crcMismatch }
        let size = sizes.isEmpty ? buffer.count : sizes[turn % sizes.count]
        turn += 1
        let count = min(buffer.count, size, (failsAt ?? bytes.count) - produced)
        guard count > 0 else { return 0 }
        buffer.copyBytes(from: bytes[produced..<produced + count])
        produced += count
        return count
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Everything the source gives, or the error.
private func drain(_ source: PatchedSource, chunk: Int) -> Result<[UInt8], PartReadError> {
    var output: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: chunk)
    while true {
        var outcome: Result<Int, PartReadError> = .success(0)
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: bytes))
            } catch {
                outcome = .failure(error)
            }
        }
        switch outcome {
        case .success(0): return .success(output)
        case .success(let count): output += buffer[..<count]
        case .failure(let error): return .failure(error)
        }
    }
}

private func list(_ patches: [SplicePatch]) throws -> SplicePatchList {
    var list = SplicePatchList()
    for patch in patches { try list.add(patch) }
    return list
}

/// The obvious way to apply patches.
private func applied(_ patches: [SplicePatch], to bytes: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    var position = 0
    for patch in patches {
        result += bytes[position..<Int(patch.range.lowerBound)]
        result += patch.replacement
        position = Int(patch.range.upperBound)
    }
    return result + bytes[position...]
}

private func patch(_ text: String, _ patches: [SplicePatch], sizes: [Int] = [], chunk: Int = 4096) throws -> String {
    let source = PatchedSource(PieceSource(Array(text.utf8), sizes: sizes), patches: try list(patches))
    return String(decoding: try drain(source, chunk: chunk).get(), as: UTF8.self)
}

/// Byte offsets of the first occurrence of `part`.
private func range(of part: String, in text: String) throws -> Range<Int64> {
    let bytes = Array(text.utf8)
    let wanted = Array(part.utf8)
    let first = try #require(bytes.indices.first { bytes[$0...].starts(with: wanted) })
    return Int64(first)..<Int64(first + wanted.count)
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let cellName = XMLName(.spreadsheetML, "c")
private let rowName = XMLName(.spreadsheetML, "row")
private let referenceName = XMLName(nil, "r")
private let styleName = XMLName(nil, "s")
private let relationName = XMLName(.officeRelationships, "id")
private let formulaName = XMLName(.spreadsheetML, "f")
private let vocabulary = XMLVocabulary([cellName, rowName, referenceName, styleName, relationName, formulaName])

/// Writes down everything a walk reports.
private final class WalkRecorder: XMLTagHandler {
    struct Entry: Equatable {
        var name: String?
        var span: XMLElementSpan?  // nil: a start
        var tag: Range<Int64>?
        var reference: XMLAttributeSpan?
        var style: XMLAttributeSpan?
        var text: String?
    }

    var entries: [Entry] = []
    var skips: XMLName?
    var stops: XMLName?
    var collects: XMLName?
    private(set) var held: [String] = []
    var holds: XMLName?

    private func name(_ id: XMLNameID?) -> XMLName? {
        id.map { vocabulary.names[Int($0.rawValue)] }
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let name = name(element.name)
        var entry = Entry(name: name?.localName, tag: tag.range)
        if name == rowName || name == cellName {
            entry.reference = vocabulary.id(of: referenceName).flatMap { window.attribute($0, of: element, tag) }
            entry.style = vocabulary.id(of: styleName).flatMap { window.attribute($0, of: element, tag) }
        }
        entries.append(entry)
        if let name {
            if name == holds { window.hold(from: tag.start) }
            if name == stops { return .stop }
            if name == skips { return .skipChildren }
            if name == collects { return .collectText }
        }
        return .proceed
    }

    func end(_ id: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        entries.append(Entry(name: name(id)?.localName, span: element))
        if let name = name(id), name == holds {
            held.append(String(decoding: window.bytes(element.range) ?? [], as: UTF8.self))
            window.release()
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        entries.append(Entry(name: self.name(name)?.localName, text: value))
        return .proceed
    }
}

private func walk(
    _ bytes: [UInt8], _ recorder: WalkRecorder, sizes: [Int] = [], limits: ReadLimits = ReadLimits(),
    windowLimit: Int = 1 << 20, tamper: ((inout [XMLTagSpan]) -> Void)? = nil
) throws(SpliceError) -> XMLParseSummary {
    try XMLTagWalk.run(
        recorder, over: PieceSource(bytes, sizes: sizes), vocabulary: vocabulary, tracked: [formulaName],
        detailed: [rowName, cellName], limits: limits, windowLimit: windowLimit, tamper: tamper)
}

private func walkError(_ bytes: [UInt8], windowLimit: Int = 1 << 20, sizes: [Int] = []) -> SpliceError? {
    do {
        _ = try walk(bytes, WalkRecorder(), sizes: sizes, windowLimit: windowLimit)
        return nil
    } catch {
        return error
    }
}

private func sheet(_ rows: String) -> String {
    "<worksheet xmlns=\"\(main)\"><sheetData>\(rows)</sheetData></worksheet>"
}

/// Every layout of design 3.2, 8.1: prefixes, both quotes, CR LF, white space, decoys, characters of 2–4 bytes.
private let layouts =
    "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-8\" standalone='yes'?>\r\n"
    + "<x:worksheet xmlns:x=\"\(main)\" xmlns:q='urn:q'>\r\n<!-- <x:row r=\"9\"> > - -- 'é'"
    .replacing(" -- ", with: " - ") + " --><?pi <x:c r=\"A9\"/> ?>"
    + "<x:sheetData >\r\n  <x:row\r\n\tr = '1'  s=\"7\" q:s=\"8\"><x:c r=\"A1\" s='0'/><x:c  s=\"12\"\tr='B1' ></x:c >"
    + "<x:c r=\"C1\" t=\"str\"><x:f>\"é\"&amp;\"漢字😀\"</x:f><x:v>é漢😀</x:v></x:c></x:row>\r\n"
    + "<q:row r=\"5\"><q:c r=\"E5\"/></q:row><x:row r=\"2\"/><x:row r='&#51;' s=\"\"><x:c><![CDATA[<x:c r=\"Z9\"/> ]] ]> ]]></x:c>"
    + "</x:row></x:sheetData></x:worksheet>\r\n<!-- after -->"

// MARK: - the list

@Suite struct SplicePatchListTests {
    @Test func neighbouringCutsAreOnePatch() throws {
        var cuts = SplicePatchList()
        for index in 0..<100_000 { try cuts.add(SplicePatch(.element, Int64(index * 10)..<Int64(index * 10 + 10))) }
        #expect(cuts.patches == [SplicePatch(.element, 0..<1_000_000)])
        #expect(cuts.sizeChange == -1_000_000)
        // from the other side, and the gap between two cuts last
        let backwards = try list([.init(.element, 20..<30), .init(.element, 0..<10), .init(.element, 10..<20)])
        #expect(backwards.patches == [SplicePatch(.element, 0..<30)])
    }

    @Test func differentKindsDoNotMerge() throws {
        let patches = [
            SplicePatch(.attribute, 4..<10), SplicePatch(.element, 10..<20),
            SplicePatch(.element, 20..<30, replacement: Array("<a/>".utf8)),
        ]
        #expect(try list(patches).patches == patches)
        #expect(try list(patches.reversed()).patches == patches)
        #expect(try list(patches).sizeChange == -22)
    }

    @Test func aRowSwallowsTheCutsInsideIt() throws {
        let before = SplicePatch(.element, 0..<5)
        let cells = [
            before, .init(.attribute, 12..<18), .init(.value, 22..<23), .init(.element, 30..<40),
            .init(.element, 45..<50), .init(.insertion, 50..<50, replacement: Array("<c/>".utf8)),
        ]
        var patches = try list(cells)
        #expect(patches.patches.count == 6)
        try patches.add(SplicePatch(.element, 10..<60))
        #expect(patches.patches == [before, SplicePatch(.element, 10..<60)])
        // a cut row right after another one
        try patches.add(SplicePatch(.element, 60..<70))
        #expect(patches.patches == [before, SplicePatch(.element, 10..<70)])
    }

    @Test func anEarlierPatchMayComeLast() throws {
        let dimension = SplicePatch(.value, 5..<9, replacement: Array("A1:B2".utf8))
        let patches = try list([.init(.element, 20..<30), .init(.element, 40..<50), dimension])
        #expect(patches.patches.first == dimension)
        #expect(patches.patches.count == 3)
    }

    @Test func insertionsStandBetweenTheirNeighbours() throws {
        let insertion = SplicePatch(.insertion, 10..<10, replacement: Array("<a/>".utf8))
        let left = SplicePatch(.element, 5..<10)
        let right = SplicePatch(.element, 10..<15)
        for order in [[insertion, left, right], [left, right, insertion], [right, insertion, left]] {
            if order[0] == left {
                // already one cut: the insertion is inside it
                #expect(throws: SplicePatchError.overlap) { try list(order) }
            } else {
                #expect(try list(order).patches == [left, insertion, right])
            }
        }
        #expect(throws: SplicePatchError.overlap) { try list([insertion, insertion]) }
    }

    @Test func overlapsAreRefusedAndChangeNothing() throws {
        let base = [SplicePatch(.element, 10..<20), SplicePatch(.attribute, 30..<40)]
        for wrong: SplicePatch in [
            .init(.element, 5..<11), .init(.element, 19..<25), .init(.element, 12..<15), .init(.attribute, 10..<20),
            .init(.value, 32..<33), .init(.attribute, 25..<45), .init(.element, 15..<45),
            .init(.insertion, 15..<15, replacement: Array("<a/>".utf8)),
        ] {
            var patches = try list(base)
            #expect(throws: SplicePatchError.overlap, "\(wrong)") { try patches.add(wrong) }
            #expect(patches.patches == base)
        }
    }

    @Test func malformedPatchesAreRefused() {
        for wrong: SplicePatch in [
            .init(.element, 5..<5), .init(.element, -1..<5), .init(.attribute, 5..<5),
            .init(.element, 0..<5, replacement: Array("a".utf8)), .init(.insertion, 5..<5),
            .init(.insertion, 5..<6, replacement: Array("<a/>".utf8)),
            .init(.attribute, 0..<5, replacement: Array("r=\"1\"".utf8)),
            .init(.value, 0..<5, replacement: Array("a\"b".utf8)), .init(.value, 0..<5, replacement: Array("a'b".utf8)),
            .init(.value, 0..<5, replacement: Array("a<b".utf8)), .init(.value, 0..<5, replacement: Array("a&b".utf8)),
            .init(.value, 0..<5, replacement: [0x41, 0x0A]), .init(.digits, 5..<6),
            .init(.digits, 5..<5, replacement: Array("1".utf8)), .init(.digits, 5..<6, replacement: Array("1]".utf8)),
            .init(.digits, 5..<6, replacement: Array("-1".utf8)), .init(.digits, 5..<6, replacement: Array("٣".utf8)),
        ] {
            #expect(throws: SplicePatchError.malformed, "\(wrong)") { try list([wrong]) }
        }
    }

    @Test func digitsMeetOtherPatches() throws {
        // <f>[9]A!B1</f>
        let digits = SplicePatch(.digits, 4..<5, replacement: Array("10".utf8))
        for wrong: SplicePatch in [
            digits, .init(.digits, 3..<5, replacement: Array("1".utf8)), .init(.value, 4..<9),
            .init(.attribute, 2..<5), .init(.element, 0..<14),
        ] {
            if wrong.kind != .element {
                #expect(throws: SplicePatchError.overlap, "\(wrong)") { try list([digits, wrong]) }
            }
            #expect(throws: SplicePatchError.overlap, "\(wrong)") { try list([wrong, digits]) }
        }
        // the element around it goes, and the number with it; the other way round is a mistake
        let element = SplicePatch(.element, 0..<14)
        #expect(try list([digits, element]).patches == [element])
        // numbers are never joined
        let next = SplicePatch(.digits, 7..<8, replacement: Array("1".utf8))
        #expect(try list([next, digits]).patches == [digits, next])
        #expect(try list([next, digits]).sizeChange == 1)
    }

    @Test func theLimitCountsPatchesAfterMerging() throws {
        var patches = SplicePatchList(limit: 2)
        try patches.add(.init(.element, 0..<5))
        try patches.add(.init(.element, 5..<10))
        try patches.add(.init(.element, 20..<25))
        #expect(throws: SplicePatchError.tooMany) { try patches.add(.init(.element, 30..<35)) }
        try patches.add(.init(.element, 10..<20))
        #expect(patches.patches == [SplicePatch(.element, 0..<25)])
    }

    /// Random element cuts in random order against a plain set of bytes.
    @Test func randomCutsAgreeWithASet() throws {
        var random = SplitMix64(state: 0x3_2026_1222)
        for _ in 0..<500 {
            var patches = SplicePatchList()
            var removed = Set<Int64>()
            for _ in 0..<30 {
                let lower = Int64.random(in: 0..<120, using: &random)
                let new = lower..<(lower + Int64.random(in: 1...12, using: &random))
                let before = patches.patches
                // refused only when a kept patch sticks out of the new one
                let contacts = before.filter { $0.range.overlaps(new) }
                let nested = contacts.allSatisfy {
                    new.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= new.upperBound
                }
                if nested {
                    try patches.add(.init(.element, new))
                    removed.formUnion(new)
                } else {
                    #expect(throws: SplicePatchError.overlap) { try patches.add(.init(.element, new)) }
                    #expect(patches.patches == before)
                }
                #expect(Set(patches.patches.flatMap { Array($0.range) }) == removed)
                #expect(
                    zip(patches.patches, patches.patches.dropFirst()).allSatisfy {
                        $0.range.upperBound < $1.range.lowerBound
                    })
            }
        }
    }
}

// MARK: - the patched source

@Suite struct PatchedSourceTests {
    private static let text =
        "<w é='漢'>\r\n<d ref=\"A1:XFD9\"/><r s='' h=\"😀\"><c s=\"1\"/><c>é</c></r><b/><b>漢</b>\t<z  k = 'v'/>"
        + "<f>'[100]Ж'!A1+[9]é!B2</f></w>"

    private static func patches() throws -> [SplicePatch] {
        [
            .init(.value, try range(of: "A1:XFD9", in: text), replacement: Array("A1".utf8)),
            // the empty value of s=''
            .init(
                .value, try range(of: "s='", in: text).upperBound..<(try range(of: "s='", in: text).upperBound),
                replacement: Array("42".utf8)),
            .init(.attribute, try range(of: " h=\"😀\"", in: text)),
            .init(.element, try range(of: "<c s=\"1\"/>", in: text)),
            .init(.element, try range(of: "<c>é</c>", in: text)),
            .init(.element, try range(of: "<b/>", in: text), replacement: Array("<n>ж</n>".utf8)),
            .init(
                .insertion,
                try range(of: "<b>漢</b>", in: text).upperBound..<(try range(of: "<b>漢</b>", in: text).upperBound),
                replacement: Array("<i/><i/>".utf8)),
            .init(.attribute, try range(of: "  k = 'v'", in: text)),
            .init(.digits, try range(of: "100", in: text), replacement: Array("7".utf8)),
            .init(
                .digits,
                try range(of: "9]é", in: text).lowerBound..<(try range(of: "9]é", in: text).lowerBound + 1),
                replacement: Array("10".utf8)),
        ]
    }

    @Test func everyKindOfPatch() throws {
        #expect(
            try patch(Self.text, Self.patches())
                == "<w é='漢'>\r\n<d ref=\"A1\"/><r s='42'></r><n>ж</n><b>漢</b><i/><i/>\t<z/>"
                + "<f>'[7]Ж'!A1+[10]é!B2</f></w>")
    }

    /// The brackets must touch the digits, and nothing but digits may go.
    @Test func digitsOutsideBracketsAreRefused() {
        let text = "<f>[12]A!B3+T[x4]+[5 ]+(6)</f>"
        let good: Range<Int64> = 4..<6
        for (range, fits) in [
            (good, true), (4..<5, false), (5..<6, false), (3..<6, false), (4..<7, false), (10..<11, false),
            (15..<16, false), (14..<16, false), (19..<20, false), (19..<21, false), (24..<25, false),
        ] as [(Range<Int64>, Bool)] {
            for sizes in [[], [1]] {
                let source = PatchedSource(
                    PieceSource(Array(text.utf8), sizes: sizes),
                    sorted: [SplicePatch(.digits, range, replacement: Array("7".utf8))])
                let result = drain(source, chunk: 64)
                if fits {
                    #expect(result == .success(Array(text.replacing("12", with: "7").utf8)))
                } else {
                    #expect(result == .failure(.sizeMismatch), "\(range)")
                    #expect(source.spliceFailure == .desync)
                }
            }
        }
        // the part ends where the "]" should be
        let cut = PatchedSource(
            PieceSource(Array("[1".utf8)), sorted: [SplicePatch(.digits, 1..<2, replacement: Array("2".utf8))])
        #expect(drain(cut, chunk: 64) == .failure(.sizeMismatch))
        #expect(cut.spliceFailure == .desync)
    }

    @Test func chunkBoundaryAtEveryByte() throws {
        let patches = try Self.patches()
        let expected = try patch(Self.text, patches)
        let count = Self.text.utf8.count
        for cut in 1..<count {
            #expect(try patch(Self.text, patches, sizes: [cut, count]) == expected, "cut \(cut)")
        }
        for chunk in 1...12 {
            #expect(try patch(Self.text, patches, sizes: [1], chunk: chunk) == expected)
            #expect(try patch(Self.text, patches, sizes: [3, 1, 7], chunk: chunk) == expected)
            #expect(try patch(Self.text, patches, chunk: chunk) == expected)
        }
    }

    @Test func noPatchesCopyEveryByte() throws {
        let bytes = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let source = PatchedSource(PieceSource(bytes), patches: SplicePatchList())
        #expect(try drain(source, chunk: 70_000).get() == bytes)
        #expect(try drain(PatchedSource(PieceSource([]), patches: SplicePatchList()), chunk: 10).get().isEmpty)
    }

    @Test func aReplacementLongerThanTheBuffers() throws {
        let long = Array(("<a>" + String(repeating: "я", count: 100_000) + "</a>").utf8)
        let source = PatchedSource(
            PieceSource(Array("<w><b/></w>".utf8)), patches: try list([.init(.element, 3..<7, replacement: long)]))
        #expect(try drain(source, chunk: 1000).get() == Array("<w>".utf8) + long + Array("</w>".utf8))
    }

    /// One byte off in any direction is a refusal, not a damaged part.
    @Test func shiftedPatchesAreRefused() throws {
        for good in try Self.patches() {
            for (low, high) in [(1, 1), (-1, -1), (0, 1), (0, -1), (1, 0), (-1, 0)] as [(Int64, Int64)] {
                let lower = good.range.lowerBound + low
                let upper = good.range.upperBound + high
                guard lower <= upper else { continue }
                let shifted = SplicePatch(good.kind, lower..<upper, replacement: good.replacement)
                guard shifted.isWellFormed else { continue }
                // two spaces before a name: a cut without the first one is a whole attribute too
                if good.kind == .attribute, (low, high) == (1, 0),
                    Array(Self.text.utf8)[Int(lower)] == UInt8(ascii: " ")
                {
                    continue
                }
                for sizes in [[], [1]] {
                    let source = PatchedSource(PieceSource(Array(Self.text.utf8), sizes: sizes), sorted: [shifted])
                    #expect(drain(source, chunk: 64) == .failure(.sizeMismatch), "\(shifted)")
                    #expect(source.spliceFailure == .desync)
                }
            }
        }
    }

    @Test func patchesPastTheEndAreRefused() {
        let bytes = Array("<a><b/></a>".utf8)
        for wrong: SplicePatch in [
            .init(.element, 20..<24), .init(.element, 7..<40), .init(.value, 11..<11),
            .init(.insertion, 12..<12, replacement: Array("<c/>".utf8)),
        ] {
            let source = PatchedSource(PieceSource(bytes), sorted: [wrong])
            #expect(drain(source, chunk: 5) == .failure(.sizeMismatch))
            #expect(source.spliceFailure == .desync)
        }
    }

    @Test func unsortedPatchesAreRefusedAtOnce() {
        let source = PatchedSource(
            PieceSource(Array("<a><b/><c/></a>".utf8)), sorted: [.init(.element, 7..<11), .init(.element, 3..<7)])
        #expect(drain(source, chunk: 5) == .failure(.sizeMismatch))
        #expect(source.spliceFailure == .overlap)
    }

    /// The part's own error reaches the reader as it is.
    @Test func anErrorOfTheSourceIsKept() throws {
        let source = PatchedSource(
            PieceSource(Array("<a><b/></a>".utf8), sizes: [2], failsAt: 9), patches: try list([.init(.element, 3..<7)]))
        #expect(drain(source, chunk: 64) == .failure(.crcMismatch))
        #expect(source.spliceFailure == nil)
    }
}

// MARK: - numbers

private final class NumberReader: XMLEventHandler {
    var counts: [Int] = []
    var integers: [XMLAttributeValueOf<Int>] = []
    var addresses: [XMLAttributeValueOf<XMLCellAddress>] = []

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, let style = vocabulary.id(of: styleName),
            let reference = vocabulary.id(of: referenceName)
        else { return .proceed }
        counts.append(element.attributeCount)
        integers.append(element.integer(style))
        addresses.append(element.cellAddress(reference))
        return .proceed
    }
}

@Suite struct XMLAttributeNumberTests {
    private func read(_ cells: String) throws -> NumberReader {
        let reader = NumberReader()
        _ = try XMLReader(vocabulary: vocabulary, limits: ReadLimits()).parse(
            PieceSource(Array("<w xmlns=\"\(main)\" xmlns:q=\"urn:q\">\(cells)</w>".utf8)), handler: reader)
        return reader
    }

    @Test func integers() throws {
        let cases: [(String, XMLAttributeValueOf<Int>)] = [
            ("0", .value(0)), ("42", .value(42)), ("007", .value(7)), (" 5\t", .value(5)), ("&#49;2", .value(12)),
            ("9223372036854775807", .value(.max)), ("9223372036854775808", .invalid),
            ("99999999999999999999", .invalid),
            ("", .invalid), (" ", .invalid), ("-1", .invalid), ("+1", .invalid), ("1.0", .invalid), ("1 2", .invalid),
            ("1&amp;", .invalid), ("٣", .invalid), ("0x1", .invalid),
        ]
        for (text, expected) in cases {
            #expect(try read("<c s=\"\(text)\"/>").integers == [expected], "\(text)")
        }
        #expect(try read("<c/><c q:s=\"1\"/>").integers == [.absent, .absent])
    }

    @Test func cellAddresses() throws {
        func at(_ row: Int, _ column: Int) -> XMLAttributeValueOf<XMLCellAddress> {
            .value(XMLCellAddress(row: row, column: column))
        }
        let cases: [(String, XMLAttributeValueOf<XMLCellAddress>)] = [
            ("A1", at(1, 1)), ("Z26", at(26, 26)), ("AA10", at(10, 27)), ("XFD1048576", at(1_048_576, 16_384)),
            ("b2", at(2, 2)), ("$C$3", at(3, 3)), ("&#65;4", at(4, 1)), ("XFE1", .invalid), ("A1048577", .invalid),
            ("ZZZZZZZZZZZZZZZZZZZZ1", .invalid), ("A99999999999999999999999", .invalid), ("A0", .invalid),
            ("A01", .invalid), ("A", .invalid), ("1", .invalid), ("", .invalid), ("$", .invalid), ("A1:B2", .invalid),
            (" A1", .invalid), ("A1 ", .invalid), ("А1", .invalid), ("A-1", .invalid), ("[1", .invalid),
            ("@1", .invalid),
        ]
        for (text, expected) in cases {
            #expect(try read("<c r=\"\(text)\"/>").addresses == [expected], "\(text)")
        }
        #expect(try read("<c s=\"1\"/>").addresses == [.absent])
    }

    @Test func attributeCountLeavesNamespacesOut() throws {
        #expect(try read("<c/><c r=\"A1\" s=\"1\"/><c xmlns:z=\"urn:z\" r=\"A1\" z:a=\"\"/>").counts == [0, 2, 2])
    }
}

// MARK: - the walk

@Suite struct XMLTagWalkTests {
    @Test func offsetsOfEveryLayout() throws {
        let recorder = WalkRecorder()
        _ = try walk(Array(layouts.utf8), recorder)
        let bytes = Array(layouts.utf8)
        func text(_ range: Range<Int64>?) -> String? {
            range.map { String(decoding: bytes[Int($0.lowerBound)..<Int($0.upperBound)], as: UTF8.self) }
        }
        let cells = recorder.entries.filter { $0.name == "c" }
        #expect(
            cells.compactMap { text($0.span?.range) } == [
                "<x:c r=\"A1\" s='0'/>", "<x:c  s=\"12\"\tr='B1' ></x:c >",
                "<x:c r=\"C1\" t=\"str\"><x:f>\"é\"&amp;\"漢字😀\"</x:f><x:v>é漢😀</x:v></x:c>",
                "<x:c><![CDATA[<x:c r=\"Z9\"/> ]] ]> ]]></x:c>",
            ])
        #expect(cells.filter { $0.span == nil }.map { text($0.style?.range) } == [" s='0'", "  s=\"12\"", nil, nil])
        #expect(cells.filter { $0.span == nil }.map { text($0.reference?.value) } == ["A1", "B1", "C1", nil])
        #expect(cells.compactMap(\.span).map { $0.content.isEmpty } == [true, true, false, false])
        let rows = recorder.entries.filter { $0.name == "row" && $0.span == nil }
        // the q: row is not a row; the prefixed q:s is not s
        #expect(rows.map { text($0.reference?.range) } == ["\r\n\tr = '1'", " r=\"2\"", " r='&#51;'"])
        #expect(rows.map { text($0.style?.range) } == ["  s=\"7\"", nil, " s=\"\""])
        #expect(rows.last?.style?.value.isEmpty == true)
    }

    /// Whole chunks go through the quick path, single bytes through the automaton: the same records.
    @Test func chunkBoundaryAtEveryByte() throws {
        let bytes = Array(layouts.utf8)
        let whole = WalkRecorder()
        whole.holds = rowName
        _ = try walk(bytes, whole)
        #expect(whole.entries.count > 20 && whole.held.count == 3)
        for sizes in (1..<bytes.count).map({ [$0, bytes.count] }) + [[1], [2], [3, 1, 7], [16]] {
            let split = WalkRecorder()
            split.holds = rowName
            _ = try walk(bytes, split, sizes: sizes)
            #expect(split.entries == whole.entries, "\(sizes)")
            #expect(split.held == whole.held, "\(sizes)")
        }
    }

    @Test func heldBytesAreTheElement() throws {
        let row = "<row r=\"1\"><c r=\"A1\"><v>é</v></c></row>"
        let text = sheet(String(repeating: row, count: 500))
        for sizes in [[], [7], [100, 1]] {
            let recorder = WalkRecorder()
            recorder.holds = rowName
            _ = try walk(Array(text.utf8), recorder, sizes: sizes)
            #expect(recorder.held == [String](repeating: row, count: 500))
        }
    }

    @Test func theWindowHasALimit() {
        let text = Array(sheet("<row r=\"1\">" + String(repeating: "<c/>", count: 5000) + "</row>").utf8)
        let recorder = WalkRecorder()
        recorder.holds = rowName
        #expect(throws: SpliceError.read(.limitExceeded(.text))) {
            try walk(text, recorder, sizes: [100], windowLimit: 4096)
        }
        // nothing held: the size of the part does not matter
        #expect(walkError(text, windowLimit: 4096, sizes: [100]) == nil)
    }

    @Test func bytesOutsideTheWindowFailTheWalk() {
        final class Asker: XMLTagHandler {
            func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
            {
                if tag.ordinal == 50 { _ = window.bytes(0..<10) }
                return .proceed
            }
        }
        let text = Array(sheet(String(repeating: "<row/>", count: 100)).utf8)
        #expect(throws: SpliceError.desync) {
            try XMLTagWalk.run(
                Asker(), over: PieceSource(text, sizes: [20]), vocabulary: vocabulary, limits: ReadLimits())
        }
    }

    /// The walk hands the text between tags on, but nothing of a subtree its handler skips; the offsets agree as before.
    @Test(arguments: [1, 7, 4096])
    func textRunsOfAWalk(chunk: Int) throws {
        final class Texts: XMLTagHandler {
            var wantsTextRuns = true
            var events: [String] = []
            func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
            {
                events.append("<")
                return element.name == vocabulary.id(of: rowName) ? .skipChildren : .proceed
            }
            func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
                events.append("\(element.content.count)>")
                return .proceed
            }
            func textRun(_ value: String, depth: Int) -> XMLDirective {
                events.append("\(depth) \(value)")
                return value == "stop" ? .stop : .proceed
            }
        }
        func run(_ rows: String, wants: Bool = true) throws -> [String] {
            let texts = Texts()
            texts.wantsTextRuns = wants
            _ = try XMLTagWalk.run(
                texts, over: PieceSource(Array(sheet(rows).utf8), sizes: [chunk]), vocabulary: vocabulary,
                tracked: [rowName], limits: ReadLimits())
            return Array(texts.events.drop { $0 == "<" })
        }
        let rows = "a&#98;<!-- -->c<row>no<c>no</c>no</row>d<c>e</c>"
        let all = try run(rows)
        #expect(Array(all.prefix(6)).map { $0.hasSuffix(">") ? ">" : $0 } == ["1 abc", "<", ">", "1 d", "<", "2 e"])
        #expect(!all.contains { $0.hasSuffix("no") })
        #expect(try run("x<c/>", wants: false).allSatisfy { !$0.contains("x") })
        #expect(try run("<c/>stop<c/>").last == "1 stop")
    }

    @Test func attributesOfATagThatIsNotDetailedFailTheWalk() {
        final class Asker: XMLTagHandler {
            func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
            {
                if let name = vocabulary.id(of: referenceName) { _ = window.attribute(name, of: element, tag) }
                return .proceed
            }
        }
        #expect(throws: SpliceError.desync) {
            try XMLTagWalk.run(
                Asker(), over: PieceSource(Array(sheet("<c r=\"A1\"/>").utf8)), vocabulary: vocabulary,
                tracked: [cellName], limits: ReadLimits())
        }
    }

    @Test func twoPrefixedAttributesWithOneValueAreAmbiguous() throws {
        final class Asker: XMLTagHandler {
            var found: [Range<Int64>] = []
            func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
            {
                if element.name == vocabulary.id(of: cellName), let name = vocabulary.id(of: relationName),
                    let span = window.attribute(name, of: element, tag)
                {
                    found.append(span.value)
                }
                return .proceed
            }
        }
        func run(_ value: String) throws -> [Range<Int64>] {
            let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            let text = sheet("<c xmlns:q=\"urn:q\" xmlns:r=\"\(office)\" id=\"1\" q:id=\"\(value)\" r:id=\"1\"/>")
            let asker = Asker()
            _ = try XMLTagWalk.run(
                asker, over: PieceSource(Array(text.utf8)), vocabulary: vocabulary, detailed: [cellName],
                limits: ReadLimits())
            return asker.found
        }
        #expect(try run("2").count == 1)
        #expect(throws: SpliceError.desync) { try run("1") }
    }

    @Test func manyAttributesAndLongValues() throws {
        let many = (0..<80).map { " a\($0)=\"\"" }.joined()
        // asked for an attribute of a tag that was not kept whole
        #expect(walkError(Array(sheet("<row\(many) r=\"1\"/>").utf8)) == .desync)
        // not asked: harmless, on both paths, and the next tags are read as usual
        for sizes in [[], [1]] {
            let recorder = WalkRecorder()
            _ = try walk(Array(sheet("<row\(many)/><row r=\"2\"/>").utf8), recorder, sizes: sizes)
            #expect(recorder.entries.compactMap(\.reference).count == 1)
        }
        var limits = ReadLimits()
        limits.maxTextAccumulationBytes = 100
        let long = Array(sheet("<row r=\"\(String(repeating: "1", count: 200))\"/>").utf8)
        for sizes in [[], [1]] {
            #expect(throws: SpliceError.desync) { try walk(long, WalkRecorder(), sizes: sizes, limits: limits) }
        }
    }

    @Test func skippedSubtreesAreStillCompared() throws {
        let text = sheet("<row r=\"1\"><c r=\"A1\"><f>1</f></c></row><row r=\"2\"/>")
        let recorder = WalkRecorder()
        recorder.skips = rowName
        let summary = try walk(Array(text.utf8), recorder)
        #expect(recorder.entries.compactMap(\.name) == ["row", "row", "row", "row"])
        #expect(!summary.stoppedEarly)
    }

    @Test func textAndEarlyStop() throws {
        let text = Array(sheet("<row r=\"1\"><c><f>A1&amp;\"é\"</f></c></row><row r=\"2\"/>").utf8)
        let recorder = WalkRecorder()
        recorder.collects = formulaName
        _ = try walk(text, recorder)
        #expect(recorder.entries.compactMap(\.text) == ["A1&\"é\""])
        let stopping = WalkRecorder()
        stopping.stops = formulaName
        #expect(try walk(text, stopping).stoppedEarly)
        #expect(stopping.entries.last?.name == "f")
    }

    @Test func otherEncodingsAreRefused() {
        let text = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + sheet("<row r=\"1\"/>")
        let little = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let big = text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        for bytes in [[0xFF, 0xFE] + little, [0xFE, 0xFF] + big, little, big] {
            #expect(walkError(bytes) == .unsupportedEncoding)
            #expect(walkError(bytes, sizes: [1]) == .unsupportedEncoding)
        }
        #expect(
            walkError(Array(text.replacing("UTF-16", with: "ISO-8859-1").utf8)) == .unsupportedEncoding)
    }

    @Test func brokenPartsAreRefused() {
        let text = Array(sheet("<row r=\"1\"><c/></row>").utf8)
        for length in 0..<text.count {
            for sizes in [[], [1]] {
                switch walkError(Array(text[..<length]), sizes: sizes) {
                case .read: break
                // libxml2 starts the element of a tag that is cut off, the lexer does not
                case .desync where text[..<length].last != UInt8(ascii: ">"): break
                case let other: Issue.record("length \(length): \(String(describing: other))")
                }
            }
        }
        #expect(walkError(Array("<!DOCTYPE w>".utf8) + text) == .read(.dtdForbidden))
    }

    @Test func aBrokenLexerIsCaughtBySAX2() {
        func changed(
            _ span: XMLTagSpan, kind: XMLTagSpan.Kind? = nil, depth: Int = 0, ordinal: Int = 0, name: Int?? = .none
        ) -> XMLTagSpan {
            XMLTagSpan(
                kind: kind ?? span.kind, isComplete: span.isComplete, depth: span.depth + depth,
                ordinal: span.ordinal + ordinal, nameIndex: name ?? span.nameIndex, start: span.start, end: span.end,
                firstAttribute: span.firstAttribute, attributeCount: span.attributeCount)
        }
        let tampers: [(inout [XMLTagSpan]) -> Void] = [
            { $0.remove(at: 3) }, { $0.insert($0[3], at: 3) }, { $0.removeLast() }, { $0.append($0[2]) },
            { $0[2] = changed($0[2], depth: 1) }, { $0[2] = changed($0[2], ordinal: 1) },
            { $0[2] = changed($0[2], name: .some(nil)) }, { $0[3] = changed($0[3], kind: .start) },
            { $0[5] = changed($0[5], depth: 1) }, { $0[5] = changed($0[5], name: 0 as Int?) },
            { $0[4] = changed($0[4], kind: .empty) },
        ]
        // worksheet, sheetData, row, c/, c, /c, /row…
        let text = Array(sheet("<row r=\"1\"><c r=\"A1\"/><c r=\"B1\"></c></row>").utf8)
        for (number, tamper) in tampers.enumerated() {
            do {
                _ = try walk(text, WalkRecorder(), tamper: { if $0.count > 6 { tamper(&$0) } })
                Issue.record("tamper \(number) passed")
            } catch {
                #expect(error == .desync, "tamper \(number)")
            }
        }
    }

    /// Damaged bytes: the outcome does not depend on the chunks, and offsets always point at tags.
    @Test func randomMutationsReadTheSameInAnyChunks() {
        var random = SplitMix64(state: 0x32_2026_1222)
        let source = Array(layouts.utf8)
        let alphabet = Array("<>/='\"!?-[]:& \r\n\tcrowxs1".utf8)
        var accepted = 0
        var refused = 0
        for _ in 0..<3000 {
            var bytes = source
            for _ in 0...Int.random(in: 0...1, using: &random) {
                let at = Int.random(in: 0..<bytes.count, using: &random)
                let byte = alphabet[Int.random(in: 0..<alphabet.count, using: &random)]
                switch Int.random(in: 0..<3, using: &random) {
                case 0: bytes[at] = byte
                case 1: bytes.insert(byte, at: at)
                default: bytes.remove(at: at)
                }
            }
            var results: [[WalkRecorder.Entry]?] = []
            for sizes in [[], [1], [5, 11]] {
                let recorder = WalkRecorder()
                results.append((try? walk(bytes, recorder, sizes: sizes)) == nil ? nil : recorder.entries)
            }
            #expect(results[0] == results[1] && results[0] == results[2])
            guard let entries = results[0] else {
                refused += 1
                continue
            }
            accepted += 1
            for range in entries.compactMap({ $0.span?.range ?? $0.tag }) {
                #expect(bytes[Int(range.lowerBound)] == UInt8(ascii: "<"))
                #expect(bytes[Int(range.upperBound) - 1] == UInt8(ascii: ">"))
            }
        }
        #expect(accepted > 300 && refused > 300)
    }

    /// The three pieces together: walk, list, second pass.
    @Test func cutsCellsRowsAndAttributes() throws {
        final class Cutter: XMLTagHandler {
            var patches = SplicePatchList()
            var error: SplicePatchError?
            private var row = 0

            private func add(_ patch: SplicePatch) {
                do throws(SplicePatchError) { try patches.add(patch) } catch { self.error = error }
            }

            func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
            {
                guard element.name == vocabulary.id(of: rowName), let reference = vocabulary.id(of: referenceName),
                    let style = vocabulary.id(of: styleName)
                else { return .proceed }
                row = element.integer(reference).value ?? 0
                if let span = window.attribute(style, of: element, tag) { add(.init(.attribute, span.range)) }
                return .proceed
            }

            func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
                if name == vocabulary.id(of: cellName), element.content.isEmpty { add(.init(.element, element.range)) }
                if name == vocabulary.id(of: rowName), row > 2 { add(.init(.element, element.range)) }
                return .proceed
            }
        }
        let text = sheet(
            "<row r=\"1\" s=\"4\"><c r=\"A1\"><v>é</v></c><c r=\"B1\"/><c r=\"C1\"></c></row>\r\n<row r='2'><c r='A2'/>\n</row>"
                + "<row r=\"3\" s='1'><c/><c/></row><row r=\"4\"/>\n")
        for sizes in [[], [1], [13]] {
            let cutter = Cutter()
            let bytes = Array(text.utf8)
            _ = try XMLTagWalk.run(
                cutter, over: PieceSource(bytes, sizes: sizes), vocabulary: vocabulary, tracked: [cellName],
                detailed: [rowName], limits: ReadLimits())
            #expect(cutter.error == nil)
            #expect(cutter.patches.patches.count == 4)
            let result = try drain(PatchedSource(PieceSource(bytes, sizes: sizes), patches: cutter.patches), chunk: 9)
                .get()
            #expect(result == applied(cutter.patches.patches, to: bytes))
            #expect(Int64(result.count - bytes.count) == cutter.patches.sizeChange)
            #expect(
                String(decoding: result, as: UTF8.self)
                    == sheet("<row r=\"1\"><c r=\"A1\"><v>é</v></c></row>\r\n<row r='2'>\n</row>\n"))
        }
    }
}

// MARK: - real books

@Suite struct XMLTagWalkAgreementTests {
    /// Every XML part of the books in the repository: the lexer and SAX2 never disagree, and the offsets do not
    /// depend on the chunks.
    @Test func everyXMLPartOfTheRepositoryBooks() throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let limits = ReadLimits()
        var chunks = limits
        chunks.xmlChunkBytes = 509
        var agreed = 0
        for root in ["Corpus/public", "Fixtures"] {
            let files = FileManager.default.enumerator(
                at: tests.appending(path: root), includingPropertiesForKeys: nil)
            for case let url as URL in files ?? .init() where ["xlsx", "xlsm"].contains(url.pathExtension) {
                guard let file = try? ReadOnlyFile(url: url),
                    let index = try? ZipArchiveReader.read(file, limits: limits)
                else { continue }
                let package = ZipPackage(
                    file: file, index: index, limits: limits,
                    budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
                for part in index.parts where ["xml", "rels", "vml"].contains(part.opcExtension) {
                    guard let first = try? package.stream(part), let second = try? package.stream(part) else {
                        continue
                    }
                    let whole = WalkRecorder()
                    let small = WalkRecorder()
                    let wholeError = error(whole, first, limits)
                    let smallError = error(small, second, chunks)
                    #expect(wholeError != .desync && smallError != .desync, "\(url.lastPathComponent) \(part)")
                    #expect((wholeError == nil) == (smallError == nil), "\(url.lastPathComponent) \(part)")
                    if wholeError == nil {
                        #expect(whole.entries == small.entries, "\(url.lastPathComponent) \(part)")
                        agreed += 1
                    }
                }
            }
        }
        #expect(agreed > 1000)
    }

    private func error(_ recorder: WalkRecorder, _ source: some ByteSource, _ limits: ReadLimits) -> SpliceError? {
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                recorder, over: source, vocabulary: vocabulary, tracked: [formulaName], detailed: [rowName, cellName],
                limits: limits)
            return nil
        } catch {
            return error
        }
    }

    private final class Counter: XMLTagHandler {
        var elements = 0
        private let row = vocabulary.id(of: rowName)
        private let reference = vocabulary.id(of: referenceName)

        func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
            elements += 1
            if element.name == row, let reference { _ = window.attribute(reference, of: element, tag) }
            return .proceed
        }
    }

    /// Local corpora, absent in CI. Prints numbers only: the private corpus is confidential.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_SPLICE_CORPUS"] != nil))
    func localCorpus() throws {
        let limits = ReadLimits()
        for root in (ProcessInfo.processInfo.environment["XLOPT_SPLICE_CORPUS"] ?? "").split(separator: ":") {
            var parts = 0
            var elements = 0
            var refused: [String: Int] = [:]
            let files = FileManager.default.enumerator(at: URL(filePath: String(root)), includingPropertiesForKeys: nil)
            for case let url as URL in files ?? .init() where ["xlsx", "xlsm"].contains(url.pathExtension) {
                guard let file = try? ReadOnlyFile(url: url),
                    let index = try? ZipArchiveReader.read(file, limits: limits)
                else { continue }
                let package = ZipPackage(
                    file: file, index: index, limits: limits,
                    budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
                for part in index.parts where ["xml", "rels", "vml"].contains(part.opcExtension) {
                    guard let stream = try? package.stream(part) else { continue }
                    let counter = Counter()
                    do throws(SpliceError) {
                        _ = try XMLTagWalk.run(
                            counter, over: stream, vocabulary: vocabulary, tracked: [cellName, formulaName],
                            detailed: [rowName], limits: limits)
                        parts += 1
                        elements += counter.elements
                    } catch {
                        switch error {
                        case .unsupportedEncoding: refused["not UTF-8", default: 0] += 1
                        case .read: refused["unreadable", default: 0] += 1
                        default: refused["desync", default: 0] += 1
                        }
                    }
                }
            }
            print("walk agreement: parts \(parts), elements \(elements), refused \(refused.sorted { $0.key < $1.key })")
            #expect(refused["desync"] == nil)
        }
    }
}
