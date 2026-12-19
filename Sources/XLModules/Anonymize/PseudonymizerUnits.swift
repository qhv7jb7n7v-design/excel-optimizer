/// One position of a text, as the pseudonymizer sees it: a character, a numeric character reference
/// (`&#1048;`), a `%HH` of a URL, or one byte that is not UTF-8. Design 2.6, 3.1.
struct PseudoUnit {
    enum Kind: Equatable {
        case letter, digit, other
        /// `%HH`: `scalar` is the byte the two hex digits stand for.
        case percent
    }

    /// The written form of `&#1048;` or `&#x418;`: a replacement is written the same way, with the same digits.
    struct Reference {
        /// Bytes before the digits: `&#` or `&#x`.
        var prefix: Int
        var digits: Int
        var isHex: Bool
        var upperCase: Bool
    }

    var kind: Kind
    /// The decoded character; the byte itself for `.percent`, or for a byte that is not UTF-8.
    var scalar: UInt32
    /// Bytes of the unit in the text it was read from.
    var range: Range<Int>
    var reference: Reference?
    /// Set by `location` for scheme, drive letter and extension: these stay.
    var isProtected = false
}

/// Reading a text into units and writing the units back, with replacements, byte for byte.
enum PseudoText {
    private static let ampersand = UInt8(ascii: "&")
    private static let underscore = UInt8(ascii: "_")
    private static let percent = UInt8(ascii: "%")
    private static let semicolon = UInt8(ascii: ";")

    /// - Parameters:
    ///   - entities: the text is XML as it is written (`&amp;`, `&#1048;`): references are one unit each.
    ///   - percent: the text is a path or a URL: `%HH` is one unit.
    static func parse(_ bytes: [UInt8], entities: Bool, percent withPercent: Bool) -> [PseudoUnit] {
        var units: [PseudoUnit] = []
        units.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if entities, byte == ampersand, let unit = entity(bytes, index) {
                units.append(unit)
                index = unit.range.upperBound
            } else if byte == underscore, isEscape(bytes, index) {
                // `_x000D_`: OOXML's escape of a control character is not text
                for position in index..<index + 7 {
                    units.append(
                        PseudoUnit(kind: .other, scalar: UInt32(bytes[position]), range: position..<position + 1))
                }
                index += 7
            } else if withPercent, byte == percent, index + 2 < bytes.count,
                let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2])
            {
                units.append(PseudoUnit(kind: .percent, scalar: UInt32(high * 16 + low), range: index..<index + 3))
                index += 3
            } else if let (value, length) = decode(bytes, index) {
                units.append(PseudoUnit(kind: kind(of: value), scalar: value, range: index..<index + length))
                index += length
            } else {
                units.append(PseudoUnit(kind: .other, scalar: UInt32(byte), range: index..<index + 1))
                index += 1
            }
        }
        return units
    }

    /// The text with the replacements written in place of the units; a nil replacement keeps the unit's bytes.
    static func emit(_ bytes: [UInt8], _ units: [PseudoUnit], _ replacements: [UInt32?]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        for (position, unit) in units.enumerated() {
            guard let value = replacements[position] else {
                out.append(contentsOf: bytes[unit.range])
                continue
            }
            if unit.kind == .percent {
                let lower = bytes[unit.range.lowerBound + 1..<unit.range.upperBound].contains {
                    $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f")
                }
                out.append(percent)
                out.append(contentsOf: digits(value, radix: 16, width: 2, upperCase: !lower))
            } else if let reference = unit.reference {
                out.append(contentsOf: bytes[unit.range.lowerBound..<unit.range.lowerBound + reference.prefix])
                out.append(
                    contentsOf: digits(
                        value, radix: reference.isHex ? 16 : 10, width: reference.digits, upperCase: reference.upperCase
                    ))
                out.append(semicolon)
            } else if let scalar = Unicode.Scalar(value) {
                out.append(contentsOf: Array(String(Character(scalar)).utf8))
            } else {
                out.append(contentsOf: bytes[unit.range])
            }
        }
        return out
    }

    static func utf8Length(_ value: UInt32) -> Int {
        value < 0x80 ? 1 : value < 0x800 ? 2 : value < 0x1_0000 ? 3 : 4
    }

    /// How many digits the number takes in the radix.
    static func digitCount(_ value: UInt32, radix: UInt32) -> Int {
        var count = 1
        var rest = value / radix
        while rest > 0 {
            count += 1
            rest /= radix
        }
        return count
    }

    static func hexValue(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - UInt8(ascii: "A")) + 10
        default: nil
        }
    }

    static func kind(of value: UInt32) -> PseudoUnit.Kind {
        if value >= 0x30 && value <= 0x39 { return .digit }
        guard let scalar = Unicode.Scalar(value) else { return .other }
        if value < 0x80 {
            return (value | 0x20) >= 0x61 && (value | 0x20) <= 0x7A ? .letter : .other
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            return .letter
        default:
            return .other
        }
    }

    // MARK: Pieces

    /// `_xHHHH_`.
    private static func isEscape(_ bytes: [UInt8], _ index: Int) -> Bool {
        guard index + 7 <= bytes.count, bytes[index + 1] == UInt8(ascii: "x"), bytes[index + 6] == underscore else {
            return false
        }
        return (index + 2..<index + 6).allSatisfy { hexValue(bytes[$0]) != nil }
    }

    /// `&amp;`, `&#1048;` or `&#x418;` at `index`; nil for anything else (the `&` is then an ordinary byte).
    private static func entity(_ bytes: [UInt8], _ index: Int) -> PseudoUnit? {
        guard let end = bytes[index + 1..<min(bytes.count, index + 13)].firstIndex(of: semicolon) else { return nil }
        let name = Array(bytes[index + 1..<end])
        let range = index..<end + 1
        let predefined: [(String, UInt8)] = [
            ("amp", ampersand), ("lt", UInt8(ascii: "<")), ("gt", UInt8(ascii: ">")),
            ("quot", UInt8(ascii: "\"")), ("apos", UInt8(ascii: "'")),
        ]
        if let match = predefined.first(where: { Array($0.0.utf8) == name }) {
            return PseudoUnit(kind: .other, scalar: UInt32(match.1), range: range)
        }
        guard name.first == UInt8(ascii: "#") else { return nil }
        let isHex = name.count > 1 && (name[1] == UInt8(ascii: "x") || name[1] == UInt8(ascii: "X"))
        let digitBytes = name.dropFirst(isHex ? 2 : 1)
        guard (1...8).contains(digitBytes.count) else { return nil }
        var value: UInt64 = 0
        for byte in digitBytes {
            guard let digit = hexValue(byte), isHex || digit < 10 else { return nil }
            value = value * (isHex ? 16 : 10) + UInt64(digit)
        }
        guard value > 0, value <= 0x10_FFFF, let scalar = Unicode.Scalar(UInt32(value)) else { return nil }
        let upper = digitBytes.contains { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F") }
        var unit = PseudoUnit(kind: kind(of: scalar.value), scalar: scalar.value, range: range)
        unit.reference = PseudoUnit.Reference(
            prefix: isHex ? 3 : 2, digits: digitBytes.count, isHex: isHex, upperCase: upper)
        return unit
    }

    /// The UTF-8 character at `index`; nil for a byte that does not start a well-formed one.
    private static func decode(_ bytes: [UInt8], _ index: Int) -> (UInt32, Int)? {
        let lead = bytes[index]
        if lead < 0x80 { return (UInt32(lead), 1) }
        let length: Int
        var value: UInt32
        switch lead {
        case 0xC2...0xDF: (length, value) = (2, UInt32(lead & 0x1F))
        case 0xE0...0xEF: (length, value) = (3, UInt32(lead & 0x0F))
        case 0xF0...0xF4: (length, value) = (4, UInt32(lead & 0x07))
        default: return nil
        }
        guard index + length <= bytes.count else { return nil }
        for position in index + 1..<index + length {
            guard bytes[position] & 0xC0 == 0x80 else { return nil }
            value = value << 6 | UInt32(bytes[position] & 0x3F)
        }
        guard utf8Length(value) == length, Unicode.Scalar(value) != nil else { return nil }
        return (value, length)
    }

    /// Digits of `value`, padded with zeros to `width`.
    private static func digits(_ value: UInt32, radix: Int, width: Int, upperCase: Bool) -> [UInt8] {
        var text = String(value, radix: radix, uppercase: upperCase)
        if text.count < width { text = String(repeating: "0", count: width - text.count) + text }
        return Array(text.utf8)
    }
}
