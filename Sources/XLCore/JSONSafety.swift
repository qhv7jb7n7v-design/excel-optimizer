import Foundation

/// A JSON report may be printed in a terminal, and names come from the workbook. JSON itself only requires the escape of
/// U+0000…U+001F, which `JSONEncoder` makes; the other characters that control a terminal or turn the direction of the
/// text are written as `\uXXXX` here. The value a parser reads is the same.
enum JSONSafety {
    /// In JSON such characters can only stand inside strings, so no parsing is needed.
    static func escaped(_ json: Data) -> Data {
        guard json.contains(where: { $0 == 0x7F || $0 == 0xC2 || $0 == 0xD8 || $0 == 0xE2 }) else { return json }
        let bytes = [UInt8](json)
        var result = Data(capacity: bytes.count + 64)
        var copied = 0
        var position = 0
        while position < bytes.count {
            let (unit, length) = character(in: bytes, at: position)
            if let unit {
                result.append(contentsOf: bytes[copied..<position])
                let digits = String(unit, radix: 16)
                result.append(contentsOf: ("\\u" + String(repeating: "0", count: 4 - digits.count) + digits).utf8)
                copied = position + length
            }
            position += length
        }
        result.append(contentsOf: bytes[copied...])
        return result
    }

    /// The UTF-16 unit to escape and the bytes it takes; nil and 1 for everything else.
    private static func character(in bytes: [UInt8], at position: Int) -> (UInt32?, Int) {
        func next(_ offset: Int) -> UInt32 {
            position + offset < bytes.count ? UInt32(bytes[position + offset] & 0x3F) : 0
        }
        let first = bytes[position]
        let (unit, length): (UInt32, Int) =
            switch first {
            case 0x7F: (0x7F, 1)
            case 0xC2, 0xD8: (UInt32(first & 0x1F) << 6 | next(1), 2)
            case 0xE2: (0x2000 | next(1) << 6 | next(2), 3)
            default: (0, 1)
            }
        guard position + length <= bytes.count else { return (nil, 1) }
        return switch unit {
        case 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069: (unit, length)
        default: (nil, 1)
        }
    }
}
