/// The encoding of an XML part as its first bytes tell it (XML 1.0, 4.3.3 and appendix F). Nothing is parsed.
public enum XMLEncodingSniffer {
    /// Enough for any real XML declaration.
    public static let headBytes = 4 << 10

    private static let accepted: Set<String> = ["utf-8", "utf8", "utf-16", "utf16", "utf-16le", "utf-16be"]

    /// False: the part is in another encoding, or its declaration cannot be read within `head`.
    public static func isUTF8OrUTF16(_ head: [UInt8]) -> Bool {
        // UTF-32 in both byte orders, with and without a byte order mark, and EBCDIC
        let foreign: [[UInt8]] = [
            [0x00, 0x00, 0xFE, 0xFF], [0xFF, 0xFE, 0x00, 0x00], [0x00, 0x00, 0x00, 0x3C], [0x3C, 0x00, 0x00, 0x00],
            [0x4C, 0x6F, 0xA7, 0x94],
        ]
        if foreign.contains(where: { head.starts(with: $0) }) { return false }
        guard let declaration = declaration(ascii(head)) else { return true }
        guard let text = declaration else { return false }
        guard let key = text.range(of: "encoding") else { return true }
        let value = text[key.upperBound...].drop(while: isSpace)
        guard value.first == "=" else { return false }
        let quoted = value.dropFirst().drop(while: isSpace)
        guard let quote = quoted.first, quote == "\"" || quote == "'" else { return false }
        let name = quoted.dropFirst()
        guard let end = name.firstIndex(of: quote) else { return false }
        return accepted.contains(name[..<end].lowercased())
    }

    /// The head as one byte per character; a UTF-16 unit outside ASCII becomes "?".
    private static func ascii(_ head: [UInt8]) -> [UInt8] {
        // where the text starts and, for UTF-16, which byte of a unit is the low one
        let (start, low): (Int, Int?) =
            if head.starts(with: [0xFE, 0xFF]) {
                (2, 1)
            } else if head.starts(with: [0xFF, 0xFE]) {
                (2, 0)
            } else if head.starts(with: [0x00, 0x3C]) {
                (0, 1)
            } else if head.starts(with: [0x3C, 0x00]) {
                (0, 0)
            } else if head.starts(with: [0xEF, 0xBB, 0xBF]) {
                (3, nil)
            } else {
                (0, nil)
            }
        guard let low else { return Array(head.dropFirst(start)) }
        return stride(from: start, to: head.count - 1, by: 2).map {
            head[$0 + 1 - low] == 0 ? head[$0 + low] : UInt8(ascii: "?")
        }
    }

    /// nil: there is no XML declaration. `.some(nil)`: there is one and it does not end within the head.
    private static func declaration(_ text: [UInt8]) -> String?? {
        let opening = Array("<?xml".utf8)
        guard text.starts(with: opening), text.count > opening.count,
            isSpace(Character(UnicodeScalar(text[opening.count])))
        else { return nil }
        guard let end = text.indices.dropLast().first(where: { text[$0] == 0x3F && text[$0 + 1] == 0x3E }) else {
            return .some(nil)
        }
        return String(decoding: text[..<end], as: UTF8.self)
    }

    // "\r\n" is one Character
    private static func isSpace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\r\n"
    }
}
