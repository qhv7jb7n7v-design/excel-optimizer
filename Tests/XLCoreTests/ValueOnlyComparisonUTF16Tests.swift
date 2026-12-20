import Testing

@testable import XLCore
@testable import XLPackage

/// L1-R2 on UTF-16 parts (custom XML, decision of 20.12.2026): unit by unit, in both byte orders.
@Suite struct ValueOnlyComparisonUTF16Tests {
    private static let document =
        "<?xml version=\"1.0\" encoding=\"UTF-16\"?><r xmlns=\"urn:a\" xmlns:p='urn:b' p:k=\"знач\"><t>текст 𠀀</t>"
        + "<![CDATA[x]]y]]><!--c-->хвост</r>"

    private static func utf16(_ text: String, bigEndian: Bool, bom: Bool) -> [UInt8] {
        var bytes: [UInt8] = bom ? (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) : []
        for unit in text.utf16 {
            let high = UInt8(unit >> 8)
            let low = UInt8(unit & 0xFF)
            bytes += bigEndian ? [high, low] : [low, high]
        }
        return bytes
    }

    private static func compare(_ source: [UInt8], _ result: [UInt8]) -> ValueOnlyComparison.Outcome {
        ValueOnlyComparison.compare(MemoryByteSource(source), MemoryByteSource(result))
    }

    private static let orders = [(false, true), (true, true), (false, false), (true, false)]

    @Test(arguments: orders)
    func valuesMayChangeUnitForUnit(bigEndian: Bool, bom: Bool) {
        let source = Self.utf16(Self.document, bigEndian: bigEndian, bom: bom)
        // a BMP letter for a BMP letter, a pair for a pair, ASCII for Cyrillic: units, not UTF-8 bytes
        let changed = Self.document.replacingOccurrences(of: "знач", with: "abcd")
            .replacingOccurrences(of: "текст 𠀀", with: "ПРИВЕ 𠀁").replacingOccurrences(of: "x]]y", with: "中文字z")
            .replacingOccurrences(of: "хвост", with: "liatt")
        #expect(Self.compare(source, Self.utf16(changed, bigEndian: bigEndian, bom: bom)) == .same)
        #expect(Self.compare(source, source) == .same)
    }

    @Test(arguments: orders)
    func everyMarkupUnitIsGuarded(bigEndian: Bool, bom: Bool) {
        let source = Self.utf16(Self.document, bigEndian: bigEndian, bom: bom)
        var lexer = XMLValueLexer()
        let classes = Self.document.utf16.map { lexer.step(ValueOnlyComparison.classifierByte($0)) }
        let offset = bom ? 2 : 0
        for (unit, byteClass) in classes.enumerated() where byteClass != .value {
            for byte in 0..<2 {
                var mutated = source
                let index = offset + 2 * unit + byte
                mutated[index] = mutated[index] == 0x5A ? 0x59 : 0x5A
                let expected: ValueOnlyComparison.Outcome = byteClass == .namespace ? .namespaceChanged : .markupChanged
                #expect(Self.compare(source, mutated) == expected, "unit \(unit) byte \(byte)")
            }
        }
        if bom {
            var mutated = source
            mutated[0] = 0xEF
            #expect(Self.compare(source, mutated) != .same)
        }
    }

    @Test func aValueThatBecomesMarkupIsCaught() {
        let source = Self.utf16(Self.document, bigEndian: false, bom: true)
        for (old, new) in [("знач", "зн\"ч"), ("текст", "те<ст"), ("x]]y", "]]>y"), ("<!--c-->", "<!--->->")] {
            let changed = Self.utf16(
                Self.document.replacingOccurrences(of: old, with: new), bigEndian: false, bom: true)
            #expect(Self.compare(source, changed) == .markupChanged, "\(new)")
        }
    }

    @Test func lengthAndOddBytes() {
        let source = Self.utf16(Self.document, bigEndian: false, bom: true)
        // a BMP letter for a pair: one unit more
        let longer = Self.utf16(
            Self.document.replacingOccurrences(of: "хвост", with: "хвос𠀀"), bigEndian: false, bom: true)
        #expect(Self.compare(source, longer) == .lengthChanged)
        #expect(Self.compare(source + [0x20], source + [0x21]) == .markupChanged)
        #expect(Self.compare(source + [0x20], source + [0x20]) == .same)
        // a byte order mark the other way is markup
        let other = Self.utf16(Self.document, bigEndian: true, bom: true)
        #expect(Self.compare(source, other) == .markupChanged)
    }

    @Test func aLargePartAcrossChunks() {
        let body = String(repeating: "<t a=\"значение\">текст 𠀀</t>", count: 9000)
        let text = "<r xmlns=\"urn:a\">\(body)</r>"
        let source = Self.utf16(text, bigEndian: false, bom: true)
        #expect(source.count > 3 * ValueOnlyComparison.chunk)
        let changed = Self.utf16(text.replacingOccurrences(of: "текст", with: "ТЕКСТ"), bigEndian: false, bom: true)
        #expect(Self.compare(source, changed) == .same)
        var broken = changed
        broken[broken.count - 4] = 0x3C  // the `/` of `</r>` becomes `<`
        #expect(Self.compare(source, broken) == .markupChanged)
    }
}
