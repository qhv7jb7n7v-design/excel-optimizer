@_exported import XLCore

public enum ReportLanguage: String, Sendable, CaseIterable {
    case ru, en

    /// The language of the app: the first of `Bundle.preferredLocalizations`. Russian or else English
    /// (design 1.7 §4).
    public init(preferred localizations: [String]) {
        let primary = localizations.first?.lowercased().prefix { $0 != "-" && $0 != "_" }
        self = primary == "ru" ? .ru : .en
    }
}

/// Turns a `LocalizedText` into words (design 1.5 §3). Core never does it (ADR-0004).
public struct Localizer: Sendable {
    public let language: ReportLanguage

    public init(language: ReportLanguage) {
        self.language = language
    }

    private var table: [String: CatalogEntry] {
        switch language {
        case .en: GeneratedStrings.en
        case .ru: GeneratedStrings.ru
        }
    }

    public func hasText(for key: String) -> Bool {
        table[key] != nil
    }

    /// An unknown key, or a string that asks for an argument that is not there, gives the key and the
    /// arguments: the report comes out in any case.
    public func text(_ text: LocalizedText, redaction: Redaction) -> String {
        let arguments = worded(text).map { format($0, redaction) }
        let template: String? =
            switch table[text.key] {
            case .text(let value): value
            case .plural(let forms): forms[pluralForm(of: text.arguments)] ?? forms["other"]
            case nil: nil
            }
        if let template, let result = Self.fill(template, with: arguments) { return result }
        return arguments.isEmpty ? text.key : "\(text.key) (\(arguments.joined(separator: ", ")))"
    }

    /// Our own words. A sensitive argument comes out as "<hidden>" here: it needs a redaction.
    public func string(_ key: String, _ arguments: [TextArgument] = []) -> String {
        text(LocalizedText(key: key, arguments: arguments), redaction: Redaction(profile: .corpus, key: nil))
    }

    private func format(_ argument: TextArgument, _ redaction: Redaction) -> String {
        switch argument {
        case .integer(let value): integer(value)
        case .byteCount(let bytes): byteCount(bytes)
        case .part(let part): part.rawValue
        case .sensitive(let text): (try? redaction.exported(text)) ?? "<hidden>"
        case .literal(let value): value
        }
    }

    public func integer(_ value: Int64) -> String {
        let separator = language == .ru ? "\u{A0}" : ","
        var digits = String(value.magnitude)
        var groups: [String] = []
        while digits.count > 3 {
            groups.insert(String(digits.suffix(3)), at: 0)
            digits.removeLast(3)
        }
        groups.insert(digits, at: 0)
        return (value < 0 ? "-" : "") + groups.joined(separator: separator)
    }

    /// Decimal units, as Finder shows them. Not ByteCountFormatter: its output depends on the system.
    public func byteCount(_ bytes: Int64) -> String {
        let units = language == .ru ? ["Б", "КБ", "МБ", "ГБ", "ТБ"] : ["B", "KB", "MB", "GB", "TB"]
        let magnitude = bytes.magnitude
        let sign = bytes < 0 ? "-" : ""
        if magnitude < 1_000 { return "\(sign)\(magnitude)\u{A0}\(units[0])" }
        var unit = 1
        var divisor: UInt64 = 1_000
        // tenths of the unit, rounded half up; 999 950 bytes are "1.0 MB", not "1000.0 KB"
        func tenths() -> UInt64 { (magnitude + divisor / 20) / (divisor / 10) }
        while tenths() >= 10_000, unit < units.count - 1 {
            unit += 1
            divisor *= 1_000
        }
        let value = tenths()
        let point = language == .ru ? "," : "."
        return "\(sign)\(value / 10)\(point)\(value % 10)\u{A0}\(units[unit])"
    }

    /// CLDR plural category by the first integer argument.
    private func pluralForm(of arguments: [TextArgument]) -> String {
        let number = arguments.lazy.compactMap { argument -> UInt64? in
            if case .integer(let value) = argument { value.magnitude } else { nil }
        }.first
        guard let number else { return "other" }
        switch language {
        case .en: return number == 1 ? "one" : "other"
        case .ru:
            if number % 10 == 1, number % 100 != 11 { return "one" }
            if (2...4).contains(number % 10), !(12...14).contains(number % 100) { return "few" }
            return "many"
        }
    }

    /// `%1$@`, `%1$lld` and `%%`, in one pass: an argument is never read as a template.
    static func fill(_ template: String, with arguments: [String]) -> String? {
        var result = ""
        var rest = Substring(template)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            rest = rest[rest.index(after: percent)...]
            if rest.hasPrefix("%") {
                result += "%"
                rest.removeFirst()
                continue
            }
            let digits = rest.prefix(while: \.isNumber)
            guard let number = Int(digits), arguments.indices.contains(number - 1) else { return nil }
            rest = rest.dropFirst(digits.count)
            if rest.hasPrefix("$@") {
                rest.removeFirst(2)
            } else if rest.hasPrefix("$lld") {
                rest.removeFirst(4)
            } else {
                return nil
            }
            result += arguments[number - 1]
        }
        return result + rest
    }
}
