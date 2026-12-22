import XLCore

/// Raw XML values for the rules of F-07 (design 2.6, 3.1–3.3): a value as the part writes it (`&amp;`, `&#1048;`)
/// is decoded, changed as text, and written back over the same bytes. Only letters and digits ever change, so the
/// markup around the value stays what it was; anything that cannot be written back with the same number of bytes
/// gives nil, and the caller refuses the part (fail closed).
enum RawXMLText {
    /// One character of a raw value and the bytes that write it.
    struct Unit {
        enum Form: Equatable {
            case literal
            /// `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`: never a letter, never changed.
            case named
            case reference(hex: Bool, digits: Int)
        }

        let scalar: Unicode.Scalar
        let range: Range<Int>
        let form: Form
    }

    /// The characters of a raw value; nil if it is not well-formed (a bare `&`, bytes that are not UTF-8).
    static func units(_ raw: some Collection<UInt8>) -> [Unit]? {
        let bytes = Array(raw)
        var result: [Unit] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "&") {
                guard let end = bytes[index...].firstIndex(of: UInt8(ascii: ";")), end - index <= 12 else { return nil }
                let name = Array(bytes[(index + 1)..<end])
                if let named = namedEntities[name] {
                    result.append(Unit(scalar: named, range: index..<(end + 1), form: .named))
                } else if name.first == UInt8(ascii: "#") {
                    let hex = name.count > 1 && (name[1] == UInt8(ascii: "x"))
                    let digits = Array(name.dropFirst(hex ? 2 : 1))
                    guard !digits.isEmpty, let text = String(bytes: digits, encoding: .ascii),
                        let value = UInt32(text, radix: hex ? 16 : 10), let scalar = Unicode.Scalar(value)
                    else { return nil }
                    let form = Unit.Form.reference(hex: hex, digits: digits.count)
                    result.append(Unit(scalar: scalar, range: index..<(end + 1), form: form))
                } else {
                    return nil
                }
                index = end + 1
                continue
            }
            let length = utf8Length(lead: byte)
            guard length > 0, index + length <= bytes.count else { return nil }
            var decoder = UTF8()
            var iterator = bytes[index..<(index + length)].makeIterator()
            guard case .scalarValue(let scalar) = decoder.decode(&iterator) else { return nil }
            result.append(Unit(scalar: scalar, range: index..<(index + length), form: .literal))
            index += length
        }
        return result
    }

    private static let namedEntities: [[UInt8]: Unicode.Scalar] = [
        Array("amp".utf8): "&", Array("lt".utf8): "<", Array("gt".utf8): ">", Array("quot".utf8): "\"",
        Array("apos".utf8): "'",
    ]

    private static func utf8Length(lead: UInt8) -> Int {
        switch lead {
        case 0..<0x80: 1
        case 0xC2..<0xE0: 2
        case 0xE0..<0xF0: 3
        case 0xF0..<0xF5: 4
        default: 0
        }
    }

    static func decoded(_ units: [Unit]) -> String {
        var view = String.UnicodeScalarView()
        for unit in units { view.append(unit.scalar) }
        return String(view)
    }

    /// The raw value with `transform` applied to its decoded text. The transform must keep the number of characters
    /// and change only letters and digits; nil when a changed character cannot take the bytes of the old one.
    static func rewrite(_ raw: some Collection<UInt8>, _ transform: (String) throws -> String) -> [UInt8]? {
        guard let units = units(raw) else { return nil }
        let old = decoded(units)
        guard let new = try? transform(old) else { return nil }
        let replaced = Array(new.unicodeScalars)
        guard replaced.count == units.count else { return nil }
        var bytes = Array(raw)
        for (position, unit) in units.enumerated() where replaced[position] != unit.scalar {
            let scalar = replaced[position]
            guard !forbidden.contains(scalar) else { return nil }
            switch unit.form {
            case .named:
                return nil
            case .literal:
                let encoded = Array(String(scalar).utf8)
                guard encoded.count == unit.range.count else { return nil }
                bytes.replaceSubrange(unit.range, with: encoded)
            case .reference(let hex, let digits):
                var text = String(scalar.value, radix: hex ? 16 : 10, uppercase: true)
                guard text.count <= digits else { return nil }
                text = String(repeating: "0", count: digits - text.count) + text
                let encoded = Array(((hex ? "&#x" : "&#") + text + ";").utf8)
                guard encoded.count == unit.range.count else { return nil }
                bytes.replaceSubrange(unit.range, with: encoded)
            }
        }
        return bytes
    }

    /// Never written by a replacement: markup, quotes and the start of a reference.
    private static let forbidden: Set<Unicode.Scalar> = ["<", ">", "&", "\"", "'"]
}

/// Values that are structure, not data, in elements and parts the rules do not know (design 2.6, 4.3): a number,
/// `true`/`false`, a GUID, an ISO date, a list of references (`A1:B2 C3`), a list of numbers (`1, 15, 0, 2`), a
/// qualified name (`dcterms:W3CDTF`).
enum StructuralForm {
    /// `qualifiedNames`: values of attributes only (`xsi:type`); a text node `Total:Sum` is words.
    static func matches(_ raw: some Collection<UInt8>, qualifiedNames: Bool) -> Bool {
        let bytes = Array(raw)
        guard !bytes.isEmpty else { return true }
        if Pseudonymizer.isGUID(bytes) { return true }
        let text = String(decoding: bytes, as: UTF8.self)
        if ["true", "false", "TRUE", "FALSE", "True", "False"].contains(text) { return true }
        // a text node `INV2024` is a word, not a reference (review 0.2, М-4): there only `$A$1`, `A1:B2` are
        if isNumberList(bytes) || isISODate(bytes) { return true }
        if isReferenceList(text), qualifiedNames || text.contains("$") || text.contains(":") { return true }
        if qualifiedNames, isQualifiedName(bytes) { return true }
        return false
    }

    /// `17`, `-3.5E+2`, `1, 15, 0, 2`: decimal numbers separated by commas (white space only around a comma).
    static func isNumberList(_ bytes: [UInt8]) -> Bool {
        let pieces = bytes.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false)
        return pieces.allSatisfy { piece in
            let trimmed = piece.drop { $0 == 0x20 }.reversed().drop { $0 == 0x20 }.reversed()
            return isNumber(Array(trimmed))
        }
    }

    private static func isNumber(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty, bytes.count <= 40,
            bytes.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains($0) }),
            let first = bytes.first, (first >= 0x30 && first <= 0x39) || first == 0x2D || first == 0x2E
        else { return false }
        return Double(String(decoding: bytes, as: UTF8.self)) != nil
    }

    /// `A1`, `$A$1:$B$2 C3`: cell ranges of A1 notation, no sheet names.
    static func isReferenceList(_ text: String) -> Bool {
        let pieces = text.split(whereSeparator: { $0 == " " })
        guard !pieces.isEmpty else { return false }
        return pieces.allSatisfy { piece in
            let ends = piece.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(ends.count) else { return false }
            return ends.allSatisfy { end in
                let bytes = Array(end.utf8).filter { $0 != UInt8(ascii: "$") }
                return !bytes.isEmpty && FormulaLexer.isCell(bytes[...])
            }
        }
    }

    /// `prefix:Name` of ASCII name characters, as `xsi:type` writes them.
    static func isQualifiedName(_ bytes: [UInt8]) -> Bool {
        guard let colon = bytes.firstIndex(of: UInt8(ascii: ":")), colon > 0, colon < bytes.count - 1,
            bytes.filter({ $0 == UInt8(ascii: ":") }).count == 1
        else { return false }
        func isNameByte(_ byte: UInt8) -> Bool {
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
        }
        let first = bytes[0]
        guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) else { return false }
        // a scheme with "//" is a location, not a name
        return bytes.allSatisfy { isNameByte($0) || $0 == UInt8(ascii: ":") }
    }

    /// `2026-01-02`, `2026-01-02T03:04:05Z`: dates of W3CDTF, as `core.xml` writes them.
    static func isISODate(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return false }
        let separators = Array("-:TZ.+".utf8)
        return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || separators.contains($0) }
    }

    /// A path, a URL or an address rather than words: replaced with `location` so that its form stays.
    static func looksLikeLocation(_ bytes: some Collection<UInt8>) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.contains("\\") || text.contains("/") || text.contains("@") || text.contains("://")
    }
}

/// Codes of headers and footers (ECMA-376 Part 1, §18.3.1.46†): `&L`, `&P`, `&"Arial,Bold"`, `&12`, `&K00FF00`
/// stay; the text between them is replaced.
enum HeaderCodes {
    /// The decoded text with every code kept and every stretch of text between codes replaced by `replace`.
    static func rewrite(_ text: String, _ replace: (String) -> String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var free = String.UnicodeScalarView()
        func flush() {
            if !free.isEmpty { result.append(contentsOf: replace(String(free)).unicodeScalars) }
            free.removeAll()
        }
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "&", index + 1 < scalars.count else {
                free.append(scalars[index])
                index += 1
                continue
            }
            flush()
            let next = scalars[index + 1]
            var end = index + 2
            if next == "\"" {
                // a font name: up to the closing quote
                while end < scalars.count, scalars[end] != "\"" { end += 1 }
                end = min(end + 1, scalars.count)
            } else if next.properties.numericType != nil, next.isASCII {
                while end < scalars.count, scalars[end].isASCII, scalars[end].properties.numericType != nil { end += 1 }
            } else if next == "K" || next == "k" {
                // a colour: six hex digits, or a theme colour `&KxxSyyy`
                end = min(index + 8, scalars.count)
            }
            result.append(contentsOf: scalars[index..<end])
            index = end
        }
        flush()
        return String(result)
    }
}

/// Number formats (ECMA-376 Part 1, §18.8.31†): only their literal text is data — a string in `"…"` and the
/// characters escaped by `\` (a run of them is one word: `\р\у\б`). Codes, colours, conditions and `[…]` stay.
enum FormatCode {
    /// The decoded format with every literal replaced by `replace` (which keeps the number of characters).
    static func rewrite(_ text: String, _ replace: (String) -> String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            switch scalar {
            case "\"":
                var end = index + 1
                while end < scalars.count, scalars[end] != "\"" { end += 1 }
                result.append(scalar)
                result.append(contentsOf: replaced(scalars[(index + 1)..<end], replace))
                if end < scalars.count { result.append(scalars[end]) }
                index = end + 1
            case "\\":
                // a run of escaped characters, replaced as one word, written back behind its backslashes
                var escaped: [Unicode.Scalar] = []
                var end = index
                while end + 1 < scalars.count, scalars[end] == "\\" {
                    escaped.append(scalars[end + 1])
                    end += 2
                }
                guard !escaped.isEmpty else {
                    result.append(scalar)
                    index += 1
                    continue
                }
                for new in replaced(escaped[...], replace) {
                    result.append("\\")
                    result.append(new)
                }
                index = end
            case "[":
                // `[Red]`, `[>=100]`, `[$-419]`, `[h]`: codes, copied as they are
                var end = index
                while end < scalars.count, scalars[end] != "]" { end += 1 }
                result.append(contentsOf: scalars[index..<min(end + 1, scalars.count)])
                index = end + 1
            default:
                result.append(scalar)
                index += 1
            }
        }
        return String(result)
    }

    /// The scalars replaced, or as they are if the replacement does not keep their number.
    private static func replaced(_ scalars: ArraySlice<Unicode.Scalar>, _ replace: (String) -> String)
        -> [Unicode.Scalar]
    {
        guard !scalars.isEmpty else { return [] }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        let new = Array(replace(String(view)).unicodeScalars)
        return new.count == scalars.count ? new : Array(scalars)
    }
}

/// Names of the built-in table, pivot, slicer and timeline styles (`TableStyleMedium2`, `PivotStyleLight16`,
/// `SlicerStyleLight1`, `TimeSlicerStyleLight1`; ECMA-376 Part 1, §18.8.40 and the predefined styles of Excel —
/// the list is not checked against a text, the form is): they stay, so that a table keeps its look.
enum BuiltinStyle {
    static func isBuiltin(_ raw: some Collection<UInt8>) -> Bool {
        let text = String(decoding: raw, as: UTF8.self)
        guard let kind = ["TimeSlicerStyle", "TableStyle", "PivotStyle", "SlicerStyle"].first(where: text.hasPrefix)
        else { return false }
        let rest = text.dropFirst(kind.count)
        guard let tone = ["Light", "Medium", "Dark", "Other"].first(where: rest.hasPrefix) else { return false }
        let digits = rest.dropFirst(tone.count)
        return !digits.isEmpty && digits.count <= 3 && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
    }
}

/// `property/@name` of custom properties (review 0.2, В-2): any name is replaced as text, and a GUID inside it
/// (`MSIP_Label_<GUID>_Enabled`, the label of an organization) by a GUID, so that its form stays.
enum PropertyName {
    static func rewrite(_ bytes: [UInt8], _ pseudonymizer: Pseudonymizer) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var start = 0
        var index = 0
        while index + 36 <= bytes.count {
            if Pseudonymizer.isGUID(Array(bytes[index..<index + 36])) {
                result += pseudonymizer.text(Array(bytes[start..<index]))
                result += pseudonymizer.guid(Array(bytes[index..<index + 36]))
                index += 36
                start = index
            } else {
                index += 1
            }
        }
        result += pseudonymizer.text(Array(bytes[start...]))
        return result
    }
}
