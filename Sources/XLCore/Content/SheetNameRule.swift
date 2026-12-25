public enum SheetNameProblem: Sendable, Hashable {
    case empty
    case tooLong(Int)
    case forbiddenCharacters
    case edgeApostrophe
    case taken
}

/// Whether Excel takes a name for a sheet. A pure function: the field asks it at every letter.
public enum SheetNameRule {
    public static let maximumLength = 31

    /// nil: the name may be used. `taken`: the names of the other sheets.
    public static func check(_ name: String, taken: [String]) -> SheetNameProblem? {
        if name.allSatisfy(\.isWhitespace) { return .empty }
        if name.utf16.count > maximumLength { return .tooLong(name.utf16.count) }
        if name.unicodeScalars.contains(where: isForbidden) || hasEscape(name) { return .forbiddenCharacters }
        if name.hasPrefix("'") || name.hasSuffix("'") { return .edgeApostrophe }
        let folded = fold(name)
        return taken.contains { fold($0) == folded } ? .taken : nil
    }

    /// Both ways, so that letters like "ß" and "ẞ" count as one: better one name too many refused.
    private static func fold(_ name: String) -> String { name.lowercased().uppercased() }

    private static func isForbidden(_ scalar: UnicodeScalar) -> Bool {
        switch scalar {
        case ":", "\\", "/", "?", "*", "[", "]": true
        default: scalar.value < 0x20 || 0x7F...0x9F ~= scalar.value || scalar.value & 0xFFFE == 0xFFFE
        }
    }

    /// `_x0041_` inside a sheet name means "A" to Excel, not the seven characters typed.
    private static func hasEscape(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard bytes.count >= 7 else { return false }
        return (0...bytes.count - 7).contains { start in
            bytes[start] == UInt8(ascii: "_") && bytes[start + 1] | 0x20 == UInt8(ascii: "x")
                && bytes[start + 6] == UInt8(ascii: "_") && bytes[start + 2..<start + 6].allSatisfy(isHexDigit)
        }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte || UInt8(ascii: "a")...UInt8(ascii: "f") ~= byte | 0x20
    }
}
