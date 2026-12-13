/// Text from a file must not drive the terminal or the Markdown it is printed into (design 1.5 §4).
public enum TextSafety {
    /// C0 except line feed and tab, DEL, C1 and the bidirectional overrides become U+FFFD.
    public static func sanitized(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09: result.append(scalar)
            case 0..<0x20, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: result.append("\u{FFFD}")
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// One line: a line break inside a value would start a Markdown block of its own.
    public static func line(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in sanitized(text).unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09, 0x2028, 0x2029: result.append(" ")
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// One line in which nothing is read as Markdown or HTML.
    public static func markdown(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in line(text).unicodeScalars {
            if "\\`*_[]<>|~&#".unicodeScalars.contains(scalar) { result.append("\\") }
            result.append(scalar)
        }
        return String(result)
    }
}
