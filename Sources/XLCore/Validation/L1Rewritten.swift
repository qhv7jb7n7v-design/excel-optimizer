// L1-R2 (ADR-0011; design 2.6, section 6): a rewritten XML part differs from the source only inside text nodes
// (CDATA and comments included) and attribute values. L1 does not trust the plan or the rewriter's lexer: its own
// byte classifier runs over the source and the result side by side. Every byte the source has as markup must be
// the same in the result, with the same class at every position (a value that became `"` or `<` changes the
// classes after it), and the values of namespace declarations count as markup. With the markup the same and the
// declarations the same, elements, attribute names and their namespaces are the source's; the result must also
// parse (an entity reference a rewrite broke, text outside the root).
//
// UTF-16 parts (custom XML, decision of 20.12.2026) are compared unit by unit, not byte by byte: the classifier
// steps over the units (ASCII as itself, any other unit as one byte outside ASCII), the byte order mark is markup.
// A value may then change a unit's bytes, never their number. UTF-32 and EBCDIC stay `notUTF8`.

extension L1Run {
    func checkRewrittenXML(
        _ sourcePart: PartName, _ resultPart: PartName, sourceReader: ZipPackage, resultReader: ZipPackage,
        limits: ReadLimits, subject: ObjectRef
    ) throws(L1ValidationError) {
        guard let expected = try? sourceReader.stream(sourcePart) else {
            fail(.rewrittenXML, .sourceUnreadable, [subject])
            return
        }
        guard let actual = try? resultReader.stream(resultPart) else {
            fail(.rewrittenXML, .resultUnreadable, [subject])
            return
        }
        switch ValueOnlyComparison.compare(expected, actual) {
        case .same: break
        case .markupChanged: fail(.rewrittenXML, .markupChanged, [subject])
        case .namespaceChanged: fail(.rewrittenXML, .namespaceChanged, [subject])
        case .notUTF8: fail(.rewrittenXML, .notUTF8, [subject])
        case .lengthChanged: fail(.rewrittenLength, .lengthChanged, [subject])
        case .sourceFailed: fail(.rewrittenXML, .sourceUnreadable, [subject])
        case .resultFailed: fail(.rewrittenXML, .resultUnreadable, [subject])
        case .cancelled: throw .cancelled
        }

        // it parses, within the analysis limits
        guard let parsed = try? resultReader.stream(resultPart) else {
            fail(.rewrittenXML, .resultUnreadable, [subject])
            return
        }
        var cancelled = false
        do throws(PartReadError) {
            cancelled = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
                .parse(parsed, handler: IgnoringHandler()).cancelled
        } catch {
            switch error {
            case .xml, .dtdForbidden: fail(.rewrittenXML, .malformedXML, [subject])
            default: fail(.rewrittenXML, .resultUnreadable, [subject])
            }
        }
        if cancelled { throw .cancelled }
    }
}

private final class IgnoringHandler: XMLEventHandler {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }
}

enum ValueOnlyComparison {
    enum Outcome: Equatable {
        case same, markupChanged, namespaceChanged, notUTF8, lengthChanged, sourceFailed, resultFailed, cancelled
    }

    static let chunk = 64 << 10

    /// Streams both parts once, side by side.
    static func compare(_ expected: some ByteSource, _ actual: some ByteSource) -> Outcome {
        var left = [UInt8](repeating: 0, count: chunk)
        var right = [UInt8](repeating: 0, count: chunk)
        var source = XMLValueLexer()
        var result = XMLValueLexer()
        var first = true
        var utf16: (bigEndian: Bool, bom: Bool)?
        var unitsSeen = 0
        while true {
            if Task.isCancelled { return .cancelled }
            guard let count = fill(expected, &left) else { return .sourceFailed }
            guard let got = fill(actual, &right) else { return .resultFailed }
            if got != count { return .lengthChanged }
            if count == 0 { return .same }
            if first {
                first = false
                // UTF-16 (ECMA-376 Part 2 §8.1.5 allows it) unit by unit; UTF-32 and EBCDIC are never rewritten
                switch XMLByteEncoding.sniff(left[0..<min(count, 4)]) {
                case .utf8: break
                case .utf16(let bigEndian, let bom): utf16 = (bigEndian, bom)
                case .unsupported: return .notUTF8
                }
            }
            if let (bigEndian, bom) = utf16 {
                // the chunks are even but at the end of the part; an odd last byte is markup
                var position = 0
                while position < count {
                    guard position + 1 < count else {
                        if left[position] != right[position] { return .markupChanged }
                        break
                    }
                    let (high, low) = bigEndian ? (0, 1) : (1, 0)
                    let expectedUnit = UInt16(left[position + high]) << 8 | UInt16(left[position + low])
                    let actualUnit = UInt16(right[position + high]) << 8 | UInt16(right[position + low])
                    position += 2
                    if bom, unitsSeen == 0 {
                        unitsSeen = 1
                        if expectedUnit != actualUnit { return .markupChanged }
                        continue
                    }
                    unitsSeen = 1
                    let expectedClass = source.step(Self.classifierByte(expectedUnit))
                    let actualClass = result.step(Self.classifierByte(actualUnit))
                    if expectedClass != actualClass { return .markupChanged }
                    if expectedUnit != actualUnit {
                        switch expectedClass {
                        case .value: continue
                        case .markup: return .markupChanged
                        case .namespace: return .namespaceChanged
                        }
                    }
                }
                continue
            }
            for position in 0..<count {
                let byte = left[position]
                let other = right[position]
                let expectedClass = source.step(byte)
                let actualClass = result.step(other)
                if expectedClass != actualClass { return .markupChanged }
                if byte != other {
                    switch expectedClass {
                    case .value: continue
                    case .markup: return .markupChanged
                    case .namespace: return .namespaceChanged
                    }
                }
            }
        }
    }

    /// A UTF-16 unit for the byte classifier: markup is ASCII, anything else is one byte outside it.
    static func classifierByte(_ unit: UInt16) -> UInt8 {
        unit < 0x80 ? UInt8(unit) : 0x80
    }

    /// Up to `buffer.count` bytes, fewer only at the end; nil if the source failed.
    private static func fill(_ source: some ByteSource, _ buffer: inout [UInt8]) -> Int? {
        var filled = 0
        let capacity = buffer.count
        while filled < capacity {
            var outcome: Int?
            buffer.withUnsafeMutableBytes { bytes in
                outcome = try? source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled..<capacity]))
            }
            guard let got = outcome else { return nil }
            if got == 0 { break }
            filled += got
        }
        return filled
    }
}

/// Classifies every byte of a UTF-8 XML document as markup, value (text node, CDATA content, comment content,
/// attribute value) or namespace (the value of `xmlns` / `xmlns:*`). Streaming, one byte at a time; it does not
/// check well-formedness (the parser does), it only has to put the same bytes in the same classes.
struct XMLValueLexer {
    enum ByteClass: Equatable { case markup, value, namespace }

    private enum State: Equatable {
        case text, open, bang, commentOpen, comment, cdata, instruction, declaration, tag
        case cdataOpen(Int)
        case value(quote: UInt8, namespace: Bool)
    }

    private static let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
    private static let cdata: [UInt8] = Array("CDATA[".utf8)
    private static let xmlns5 = pack(Array("xmlns".utf8))
    private static let xmlns6 = pack(Array("xmlns:".utf8))

    private var state = State.text
    private var position = 0
    private var inBOM = true
    /// `-` in a comment, `]` in CDATA, in a row.
    private var run = 0
    private var question = false
    // the name being read in a tag: its first six bytes packed, and its length
    private var inName = false
    private var name: UInt64 = 0
    private var nameLength = 0

    private static func pack(_ bytes: [UInt8]) -> UInt64 {
        bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    mutating func step(_ byte: UInt8) -> ByteClass {
        if inBOM {
            if position < 3, byte == Self.bom[position] {
                position += 1
                return .markup
            }
            inBOM = false
        }
        switch state {
        case .text:
            if byte == UInt8(ascii: "<") {
                state = .open
                return .markup
            }
            return .value
        case .open:
            switch byte {
            case UInt8(ascii: "!"): state = .bang
            case UInt8(ascii: "?"):
                state = .instruction
                question = false
            default:
                state = .tag
                inName = false
                return tag(byte)
            }
            return .markup
        case .bang:
            switch byte {
            case UInt8(ascii: "-"): state = .commentOpen
            case UInt8(ascii: "["): state = .cdataOpen(0)
            default: state = byte == UInt8(ascii: ">") ? .text : .declaration
            }
            return .markup
        case .commentOpen:
            if byte == UInt8(ascii: "-") {
                state = .comment
                run = 0
            } else {
                state = byte == UInt8(ascii: ">") ? .text : .declaration
            }
            return .markup
        case .comment:
            if byte == UInt8(ascii: ">"), run >= 2 {
                state = .text
                return .markup
            }
            run = byte == UInt8(ascii: "-") ? run + 1 : 0
            return .value
        case .cdataOpen(let matched):
            if byte == Self.cdata[matched] {
                if matched + 1 == Self.cdata.count {
                    state = .cdata
                    run = 0
                } else {
                    state = .cdataOpen(matched + 1)
                }
            } else {
                state = byte == UInt8(ascii: ">") ? .text : .declaration
            }
            return .markup
        case .cdata:
            if byte == UInt8(ascii: ">"), run >= 2 {
                state = .text
                return .markup
            }
            run = byte == UInt8(ascii: "]") ? run + 1 : 0
            return .value
        case .instruction:
            if byte == UInt8(ascii: ">"), question { state = .text }
            question = byte == UInt8(ascii: "?")
            return .markup
        case .declaration:
            if byte == UInt8(ascii: ">") { state = .text }
            return .markup
        case .tag:
            return tag(byte)
        case .value(let quote, let namespace):
            if byte == quote {
                state = .tag
                inName = false
                return .markup
            }
            return namespace ? .namespace : .value
        }
    }

    private mutating func tag(_ byte: UInt8) -> ByteClass {
        switch byte {
        case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "="):
            inName = false
        case UInt8(ascii: "\""), UInt8(ascii: "'"):
            let namespace =
                (nameLength == 5 && name == Self.xmlns5) || (nameLength >= 6 && name == Self.xmlns6)
            state = .value(quote: byte, namespace: namespace)
            inName = false
        case UInt8(ascii: ">"):
            state = .text
        default:
            if !inName {
                inName = true
                name = 0
                nameLength = 0
            }
            if nameLength < 6 { name = name << 8 | UInt64(byte) }
            nameLength += 1
        }
        return .markup
    }
}
