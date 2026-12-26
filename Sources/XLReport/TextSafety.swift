/// Text from a file must not drive the terminal or the Markdown it is printed into (design 1.5 §4).
public enum TextSafety {
    /// C0 except line feed and tab, DEL, C1 and everything that turns the direction of the text become U+FFFD.
    public static func sanitized(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09: result.append(scalar)
            case 0..<0x20, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
                result.append("\u{FFFD}")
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

    /// The first lines of a value that has one for every sheet, and how many there are in all. The whole of it is in the
    /// list that is saved.
    public static func firstLines(_ text: String, limit: Int = 10) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(limit).map { sanitized(String($0)) }
        return lines.count > limit ? shown + ["\u{2026} (\(lines.count))"] : shown
    }

    /// One line in which nothing is read as Markdown or HTML, and no web address becomes a link by itself (GitHub makes
    /// one of `www.` and of a scheme with `://`).
    public static func markdown(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        let scalars = Array(line(text).unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            let opensAddress = scalar == ":" && scalars[(index + 1)...].starts(with: "//".unicodeScalars)
            let endsPrefix =
                scalar == "." && index >= 3
                && scalars[(index - 3)..<index].allSatisfy { $0 == "w" || $0 == "W" }
            if opensAddress || endsPrefix || "\\`*_[]<>|~&#".unicodeScalars.contains(scalar) {
                result.append("\\")
            }
            result.append(scalar)
        }
        return String(result)
    }
}
