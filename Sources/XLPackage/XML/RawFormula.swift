/// Where the text of a formula stands in the bytes of its part (design 4.2, section 5.1).
///
/// `FormulaLexer` reads a formula after its references are replaced; a `.digits` patch needs source bytes. The table
/// holds one entry per stretch of text that the file spells byte for byte, so `&apos;` only starts a new stretch.
///
/// A number whose digits or brackets are not spelled plainly has no answer and is not renumbered: `&#91;1]`, or any
/// number of a formula with a CDATA section, a comment or a processing instruction. Bytes that do not read as `text`
/// give no answer either.
package struct RawFormula: Sendable {
    package enum Place: Sendable {
        /// The content of an element, from the ">" of its start tag to the "<" of its end tag.
        case content
        /// An attribute value between its quotes.
        case attribute
    }

    /// `length` bytes of the text from `text` on stand one for one at `source` (white space may read as another).
    private struct Stretch {
        let text: Int
        let source: Int
        var length: Int
    }

    private let offset: Int64
    private var decoded: [UInt8] = []
    private var stretches: [Stretch] = []

    /// Only a formula with "[" and a digit right after it can hold the number of a link; no other needs a table.
    /// `text` is the formula as SAX2 gives it, not the bytes of the file.
    package static func mayHoldNumber(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            var index = 1
            while index < bytes.count {
                if bytes[index - 1] == UInt8(ascii: "["), isDigit(bytes[index]) { return true }
                index += 1
            }
            return false
        }
    }

    /// `raw` are the bytes of the part from `offset` on; `text` is what SAX2 made of them.
    package init(_ raw: [UInt8], at offset: Int64, in place: Place, text: String) {
        self.offset = offset
        guard read(raw, place), decoded.elementsEqual(text.utf8) else {
            decoded = []
            stretches = []
            return
        }
    }

    /// The source bytes of the digits at `range` of the text (UTF-8 offsets, without the brackets: the range of an
    /// `.externalIndex` token), ready for a `.digits` patch. nil: this number cannot be edited.
    package func digits(_ range: Range<Int>) -> Range<Int64>? {
        guard !range.isEmpty, range.lowerBound > 0, range.upperBound < decoded.count,
            decoded[range.lowerBound - 1] == UInt8(ascii: "["), decoded[range.upperBound] == UInt8(ascii: "]"),
            decoded[range].allSatisfy(Self.isDigit)
        else { return nil }
        // the last stretch that starts at the "[" or before it must reach over the "]"
        var low = 0
        var high = stretches.count
        while low < high {
            let middle = (low + high) / 2
            if stretches[middle].text < range.lowerBound { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let stretch = stretches[low - 1]
        guard range.upperBound < stretch.text + stretch.length else { return nil }
        let start = offset + Int64(stretch.source + range.lowerBound - stretch.text)
        return start..<(start + Int64(range.count))
    }

    /// False: markup inside, or a reference that is none.
    private mutating func read(_ raw: [UInt8], _ place: Place) -> Bool {
        decoded.reserveCapacity(raw.count)
        var index = 0
        while index < raw.count {
            let byte = raw[index]
            switch byte {
            case UInt8(ascii: "<"): return false
            case UInt8(ascii: "&"):
                guard let semicolon = raw[index...].firstIndex(of: UInt8(ascii: ";")),
                    let character = XMLAttributeValue.reference(raw[(index + 1)..<semicolon])
                else { return false }
                decoded.append(contentsOf: character)
                index = semicolon + 1
            case 0x0D where index + 1 < raw.count && raw[index + 1] == 0x0A:
                index += 1  // CR LF is one line end (XML 1.0 §2.11)
            case 0x09, 0x0A, 0x0D:
                keep(place == .attribute ? 0x20 : byte == 0x09 ? 0x09 : 0x0A, at: index)
                index += 1
            default:
                keep(byte, at: index)
                index += 1
            }
        }
        return true
    }

    private mutating func keep(_ byte: UInt8, at source: Int) {
        if let last = stretches.last, last.source + last.length == source {
            stretches[stretches.count - 1].length += 1
        } else {
            stretches.append(Stretch(text: decoded.count, source: source, length: 1))
        }
        decoded.append(byte)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        SplicePatch.isDigit(byte)
    }
}
