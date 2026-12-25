import XLCore
import XLModules

/// The sections of release 0.1, for `MarkdownRenderer`.
public enum ReportSections {
    public static let release01: [any ModuleSection] = [
        WeightMapSection(), StructureSection(), ImagesSection(), RangeSection(),
        NameSection(), LinkSection(), StylesSection(), FormulaSection(), GoogleSheetsSection(),
        OpeningSection(),
    ]
}

/// The names that the screen and the Markdown report share, as plain text: whoever puts them into Markdown
/// escapes them.
public struct ReportWording: Sendable {
    private let localizer: Localizer

    public init(_ localizer: Localizer) {
        self.localizer = localizer
    }

    public func category(_ category: WeightCategory) -> String {
        localizer.string("md.category.\(category.rawValue)")
    }

    public func sheetKind(_ kind: SheetKind) -> String {
        localizer.string("md.sheetKind.\(kind.rawValue)")
    }

    public func sheetState(_ state: SheetState) -> String {
        localizer.string("md.sheetState.\(state.rawValue)")
    }

    public func linkKind(_ kind: ExternalLinkKind) -> String {
        localizer.string("md.linkKind.\(kind.rawValue)")
    }

    public func imageFormat(_ format: ImageFormat) -> String {
        switch format {
        case .unknown: localizer.string("md.imageFormat.unknown")
        case .jpegXR: "JPEG XR"
        default: format.rawValue.uppercased()
        }
    }

    /// As Excel shows it in the language of the report.
    public func cellError(_ error: CellError) -> String {
        localizer.string("md.a08.error.\(String(describing: error))")
    }

    /// "Excel workbook (.xlsx), Transitional OOXML, digitally signed"; nil for what is not a workbook.
    public func fileType(_ format: FormatInfo) -> String? {
        guard let kind = format.kind else { return nil }
        var type = [localizer.string("md.kind.\(kind.rawValue)")]
        // the parts of .xlsb are binary: the XML conformance class says nothing to the reader
        if let conformance = format.conformance, kind != .xlsb {
            type.append(localizer.string("md.conformance.\(conformance.rawValue)"))
        }
        if format.isSigned { type.append(localizer.string("md.file.signed")) }
        return type.joined(separator: ", ")
    }

    /// The collections of the style table by their names for people.
    public func styleCollections(_ names: [String]) -> String {
        localizer.styleCollections(names)
    }

    public func yesNo(_ value: Bool) -> String {
        localizer.string(value ? "md.yes" : "md.no")
    }

    public func noData(_ reason: UnavailableReason) -> String {
        localizer.string("md.noData", [.literal(localizer.string("md.reason.\(reason.rawValue)"))])
    }

    /// "—" for what is not in the file, "no data (reason)" for what can't be read.
    public func observed<Value>(_ observed: Observed<Value>, _ describe: (Value) -> String) -> String {
        switch observed {
        case .value(let value): describe(value)
        case .absent: "—"
        case .unavailable(let reason): noData(reason)
        }
    }

    /// A share 0...1 as percent with one decimal.
    public func percent(_ share: Double) -> String {
        decimal(Fixed1(rounding: share * 100)) + (localizer.language == .ru ? "\u{A0}%" : "%")
    }

    /// The decimal is left out when it is zero.
    public func decimal(_ number: Fixed1) -> String {
        let magnitude = number.tenths.magnitude
        let whole = (number.tenths < 0 ? "-" : "") + localizer.integer(Int64(magnitude / 10))
        if magnitude % 10 == 0 { return whole }
        return whole + (localizer.language == .ru ? "," : ".") + String(magnitude % 10)
    }
}

/// Markdown pieces of the module sections. Every argument is plain text and is escaped here, once.
struct SectionWriter {
    let localizer: Localizer
    let wording: ReportWording
    let redaction: Redaction
    private(set) var lines: [String] = []

    init(localizer: Localizer, redaction: Redaction) {
        self.localizer = localizer
        self.wording = ReportWording(localizer)
        self.redaction = redaction
    }

    /// The lines without the trailing blank one: the renderer adds it.
    var result: [String] {
        lines.last == "" ? Array(lines.dropLast()) : lines
    }

    func string(_ key: String, _ arguments: [TextArgument] = []) -> String {
        localizer.string(key, arguments)
    }

    func exported(_ text: SensitiveText) -> String {
        (try? redaction.exported(text)) ?? "<hidden>"
    }

    mutating func heading(_ key: String) {
        lines += ["#### " + TextSafety.markdown(string(key)), ""]
    }

    mutating func paragraph(_ text: String) {
        lines += [TextSafety.markdown(text), ""]
    }

    mutating func list(_ items: [String]) {
        lines += items.map { "- " + TextSafety.markdown($0) }
        lines.append("")
    }

    /// `columns` are the keys `md.column.*` without the prefix; the columns after the first `textColumns`
    /// are numbers and stand to the right.
    mutating func table(_ columns: [String], textColumns: Int, rows: [[String]]) {
        lines.append(row(columns.map { string("md.column.\($0)") }))
        lines.append("|" + columns.indices.map { $0 < textColumns ? " --- |" : " ---: |" }.joined())
        lines += rows.map(row)
        lines.append("")
    }

    private func row(_ cells: [String]) -> String {
        "|" + cells.map { " " + TextSafety.markdown($0) + " |" }.joined()
    }
}
