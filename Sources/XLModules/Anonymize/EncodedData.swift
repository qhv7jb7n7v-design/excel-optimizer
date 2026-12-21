/// Binary data written into an attribute as base64: VML `o:gfxdata` (ECMA-376 Part 4, §19.1.2: the attribute
/// "Encoded Package" of a shape, a base64 DrawingML package of the same shape; section number not checked). It can
/// hold the shape's text and pictures, so it is data. It is replaced by a placeholder of the same length made from
/// the key (as a picture is, АН-5): base64 characters become base64 characters, line breaks (`&#xA;`), other
/// whitespace and the `=` padding stay where they are. The placeholder decodes to as many bytes as the value did, of
/// no format: whether Excel needs a valid package there is a question for L3 (not checked; Excel writes the
/// attribute for compatibility with Word 2007).
enum EncodedData {
    /// Local names of attributes that hold base64 data (any prefix).
    static let attributes: Set<String> = ["gfxdata"]

    /// A value of any other attribute is base64 data too when it has at least this many characters of the alphabet,
    /// a run of `minimumRun` of them without a break (base64 is written in lines of 64 or 76), and besides them only
    /// whitespace and `=`. 256: longer than any hash of a password (`hashValue` of SHA-512 is 88); the run: a list of
    /// references (`sqref`) is made of the same characters, in short words. Found 21.12.2026: VML shapes of a private
    /// book with a base64 ZIP package in an unprefixed attribute of a name no standard has. The audit uses the same
    /// test (`EncodedProbe`).
    static let minimumCharacters = 256
    static let minimumRun = 64

    /// The raw value (references not decoded) looks like base64 data, by the test above.
    static func looksEncoded(_ raw: [UInt8]) -> Bool {
        guard raw.count >= minimumCharacters else { return false }
        var characters = 0
        var run = 0
        var longest = 0
        var index = 0
        while index < raw.count {
            let byte = raw[index]
            if isAlphabet(byte) {
                characters += 1
                run += 1
                longest = max(longest, run)
                index += 1
            } else if byte == UInt8(ascii: "=") || isSpace(byte) {
                run = 0
                index += 1
            } else if let length = whitespaceReference(raw, at: index) {
                run = 0
                index += length
            } else {
                return false
            }
        }
        return characters >= minimumCharacters && longest >= minimumRun
    }

    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

    static func isAlphabet(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            true
        default: false
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// A character reference to whitespace (`&#xA;`, `&#10;`, `&#13;`, `&#x9;`…) as an attribute writes a line
    /// break; its length, or nil.
    private static func whitespaceReference(_ raw: [UInt8], at start: Int) -> Int? {
        guard raw[start] == UInt8(ascii: "&"), start + 1 < raw.count, raw[start + 1] == UInt8(ascii: "#") else {
            return nil
        }
        var index = start + 2
        let hex = index < raw.count && (raw[index] == UInt8(ascii: "x") || raw[index] == UInt8(ascii: "X"))
        if hex { index += 1 }
        var value: UInt32 = 0
        var digits = 0
        while index < raw.count, digits < 8 {
            let byte = raw[index]
            if byte == UInt8(ascii: ";") { break }
            let digit: UInt32
            if hex, let nibble = PseudoText.hexValue(byte) {
                digit = UInt32(nibble)
            } else if !hex, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digit = UInt32(byte - UInt8(ascii: "0"))
            } else {
                return nil
            }
            value = value * (hex ? 16 : 10) + digit
            digits += 1
            index += 1
        }
        guard digits > 0, index < raw.count, raw[index] == UInt8(ascii: ";") else { return nil }
        guard value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D else { return nil }
        return index + 1 - start
    }

    /// The placeholder of a raw attribute value (references not decoded); nil when the value is not base64
    /// (then the caller replaces it as text). The same value under the same key gives the same placeholder.
    static func placeholder(_ raw: [UInt8], pseudonymizer: Pseudonymizer) -> [UInt8]? {
        var positions: [Int] = []
        positions.reserveCapacity(raw.count)
        var index = 0
        var padding = false
        while index < raw.count {
            let byte = raw[index]
            if isAlphabet(byte) {
                // data after the padding is no base64
                if padding { return nil }
                positions.append(index)
                index += 1
            } else if byte == UInt8(ascii: "=") {
                padding = true
                index += 1
            } else if isSpace(byte) {
                index += 1
            } else if let length = whitespaceReference(raw, at: index) {
                index += length
            } else {
                return nil
            }
        }
        guard !positions.isEmpty else { return nil }
        var result = raw
        var stream = pseudonymizer.stream(.base64, raw)
        for position in positions { result[position] = alphabet[Int(stream.nextByte() & 0x3F)] }
        // the bits of the last character past the data are zero, as a strict decoder wants (RFC 4648, 3.5)
        if let last = positions.last {
            let value = Int(stream.nextByte())
            switch positions.count % 4 {
            case 2: result[last] = alphabet[(value & 0x03) << 4]
            case 3: result[last] = alphabet[(value & 0x0F) << 2]
            default: break
            }
        }
        return result
    }
}
