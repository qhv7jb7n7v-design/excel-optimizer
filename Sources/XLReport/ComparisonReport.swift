import Foundation

// The report of `xlopt validate` (design 3.2, section 5.6): two workbooks, what differs, what is missing on purpose and
// what could not be read. One value for Markdown and JSON; names of parts and sheets, checks and rows, never a value.

public struct ComparisonBook: Codable, Sendable {
    /// The last component of the path.
    public let name: SensitiveText
    public let size: Int64?
    public let format: FormatInfo

    public init(name: SensitiveText, size: Int64?, format: FormatInfo) {
        self.name = name
        self.size = size
        self.format = format
    }
}

/// The name of a sheet of the source that is mentioned below by its part.
public struct ComparisonSheet: Codable, Sendable {
    public let part: PartName
    public let name: SensitiveText

    public init(part: PartName, name: SensitiveText) {
        self.part = part
        self.name = name
    }
}

/// The name of a tab of the source that a defined name below belongs to.
public struct ComparisonTab: Codable, Sendable {
    /// `localSheetId`
    public let index: Int
    public let name: SensitiveText

    public init(index: Int, name: SensitiveText) {
        self.index = index
        self.name = name
    }
}

public struct ComparisonReport: Codable, Sendable {
    public static let version = 1

    public let comparisonReportVersion: Int
    public let xloptVersion: String
    public let source: ComparisonBook
    public let copy: ComparisonBook
    /// Sorted by part.
    public let sheets: [ComparisonSheet]
    /// Sorted by index.
    public let tabs: [ComparisonTab]
    public let result: BookComparisonResult

    public init(
        xloptVersion: String, source: ComparisonBook, copy: ComparisonBook, sheets: [ComparisonSheet],
        tabs: [ComparisonTab], result: BookComparisonResult
    ) {
        comparisonReportVersion = Self.version
        self.xloptVersion = xloptVersion
        self.source = source
        self.copy = copy
        let named = Set(result.sheetDifferences.map(\.part) + result.unreadable.map(\.part))
        self.sheets = sheets.filter { named.contains($0.part) }.sorted { $0.part < $1.part }
        let scopes = Set((result.removedNames.map(\.sheet) + result.nameDifferences.map(\.sheet)).compactMap { $0 })
        self.tabs = tabs.filter { scopes.contains($0.index) }.sorted { $0.index < $1.index }
        self.result = result
    }
}

public struct ComparisonRenderer: Sendable {
    private let localizer: Localizer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    /// The JSON holds up to `BookComparisonResult.listLimit` of each kind.
    private static let shown = 20

    public func render(_ report: ComparisonReport, redaction: Redaction) -> String {
        let redaction = redaction.profile == .interface ? Redaction.random(profile: .userJSON) : redaction
        let result = report.result
        var lines = ["# " + text("md.validate.title"), ""]
        lines += ["**" + text("md.validate.outcome.\(result.outcome.rawValue)") + "**", ""]
        for (key, book) in [("source", report.source), ("copy", report.copy)] {
            let name = sensitive("md.validate.\(key)", [.sensitive(book.name)], redaction)
            lines.append("- " + name)
        }
        lines.append("- " + text("md.validate.compared.parts", [.literal(number(result.partsCompared))]))
        lines.append("- " + text("md.validate.compared.sheets", [.literal(number(result.sheetsCompared))]))
        if result.partsSearched > 0 {
            lines.append("- " + text("md.validate.compared.searched", [.literal(number(result.partsSearched))]))
        }
        lines += removedCounts(result)
        lines.append("")

        let names = Dictionary(report.sheets.map { ($0.part, $0.name) }, uniquingKeysWith: { first, _ in first })
        func place(_ part: PartName) -> String {
            let path = "`" + TextSafety.line(part.rawValue).replacing("`", with: "'") + "`"
            guard let name = names[part] else { return path }
            return sensitive("md.validate.sheet", [.sensitive(name)], redaction) + " (" + path + ")"
        }
        let list = RemovedListRenderer(
            language: localizer.language, redaction: redaction,
            sheets: Dictionary(report.tabs.map { ($0.index, $0.name) }, uniquingKeysWith: { first, _ in first }))
        lines += section("names", result.nameDifferences.count, result.nameDifferences) { difference in
            list.markdown(difference) + " — " + text("md.validate.name.\(difference.kind.rawValue)") + ": "
                + place(difference.part)
        }
        if result.nameDifferencesGoOn {
            lines.insert("- …", at: lines.count - 1)
        }
        lines += section("sheets", result.sheetDifferenceCount, result.sheetDifferences) { difference in
            let check = text("ui.optimize.l2.\(difference.check.rawValue)")
            guard let row = difference.row else { return place(difference.part) + " — " + check }
            return place(difference.part) + ", " + text("md.validate.row", [.integer(Int64(row))]) + " — " + check
        }
        lines += section("parts", result.partDifferenceCount, result.partDifferences) { difference in
            place(difference.part) + " — " + text("md.validate.part.\(difference.kind.rawValue)")
        }
        lines += section("unreadable", result.unreadableCount, result.unreadable) { entry in
            let side = entry.side.map { text("md.validate.side.\($0.rawValue)") + ", " } ?? ""
            return side + place(entry.part) + " — " + text("md.validate.unreadable.\(entry.reason.rawValue)")
        }
        lines += section("expected", result.expectedAbsenceCount, result.expectedAbsences) { entry in
            place(entry.part) + " — " + text("md.validate.expected.\(entry.kind.rawValue)")
        }
        lines += section(
            "removedNames", Self.count(result.removedNameCounts), result.removedNames, more: "md.validate.removed.more"
        ) { list.markdown($0) }
        lines += section(
            "removedLinks", result.removedLinkCount, result.removedLinks, more: "md.validate.removed.more"
        ) { list.markdown($0) }
        lines += [text("md.validate.scope"), ""]
        return lines.joined(separator: "\n")
    }

    private static func count(_ groups: [NameGroupCount]) -> Int { groups.reduce(0) { $0 + $1.count } }

    private func removedCounts(_ result: BookComparisonResult) -> [String] {
        var lines: [String] = []
        let names = Self.count(result.removedNameCounts)
        if names > 0 {
            let groups = result.removedNameCounts.map {
                localizer.string("removed.count.\($0.group.rawName)", [.literal(number($0.count))])
            }.joined(separator: ", ")
            lines.append("- " + text("md.validate.removed.names", [.literal(number(names)), .literal(groups)]))
        }
        if result.removedLinkCount > 0 {
            lines.append("- " + text("md.validate.removed.links", [.literal(number(result.removedLinkCount))]))
        }
        if result.removedStyleCount > 0 {
            lines.append("- " + text("md.validate.removed.styles", [.literal(number(result.removedStyleCount))]))
        }
        if result.mergedStyleCount > 0 {
            lines.append("- " + text("md.validate.removed.mergedStyles", [.literal(number(result.mergedStyleCount))]))
        }
        if names > 0 { lines += ["", text("md.validate.removed.outside")] }
        return lines
    }

    private func section<Item>(
        _ key: String, _ count: Int, _ items: [Item], more: String = "md.validate.more", _ line: (Item) -> String
    ) -> [String] {
        guard count > 0 else { return [] }
        var lines = ["## " + text("md.validate.section.\(key)", [.literal(number(count))]), ""]
        lines += items.prefix(Self.shown).map { "- " + line($0) }
        let rest = count - min(items.count, Self.shown)
        if rest > 0 { lines.append("- " + text(more, [.literal(number(rest))])) }
        return lines + [""]
    }

    private func number(_ value: Int) -> String { localizer.integer(Int64(value)) }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }

    private func sensitive(_ key: String, _ arguments: [TextArgument], _ redaction: Redaction) -> String {
        TextSafety.markdown(localizer.text(LocalizedText(key: key, arguments: arguments), redaction: redaction))
    }
}
