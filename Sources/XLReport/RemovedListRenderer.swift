import Foundation

/// The removed names and links in words: a row of the Markdown report and a line of the file `--removed-list`
/// (techcard NAME-001, 11.1). Names are in clear unless the redaction hides them, an address is always a hash.
public struct RemovedListRenderer: Sendable {
    private let localizer: Localizer
    private let redaction: Redaction
    /// By the position of the tab.
    private let sheets: [Int: SensitiveText]

    /// - Parameter redaction: one for the report and the list of one run, so that their hashes agree.
    public init(language: ReportLanguage, redaction: Redaction, sheets: [Int: SensitiveText]) {
        localizer = Localizer(language: language)
        // nothing here is for the screen of the app
        self.redaction = redaction.profile == .interface ? Redaction.random(profile: .userJSON) : redaction
        self.sheets = sheets
    }

    // MARK: Markdown

    func markdown(_ name: RemovedName) -> String {
        var words = [localizer.string("removed.group.\(name.group.rawName)")]
        if let sheet = name.sheet { words.insert(self.sheet(sheet, isMarkdown: true), at: 0) }
        if name.isHidden, name.group != .hidden { words.append(localizer.string("removed.group.hidden")) }
        return Self.code(exported(name.name)) + " — " + words.map(TextSafety.markdown).joined(separator: ", ")
    }

    func markdown(_ difference: BookNameDifference) -> String {
        let name = Self.code(exported(difference.name))
        guard let sheet = difference.sheet else { return name }
        return name + " — " + TextSafety.markdown(self.sheet(sheet, isMarkdown: true))
    }

    func markdown(_ link: RemovedLink) -> String {
        var words = [Self.code(link.part.rawValue), TextSafety.markdown(localizer.byteCount(link.size))]
        if let address = link.address {
            words.append(
                TextSafety.markdown(localizer.string("removed.address", [.literal(exported(address))])))
        }
        return TextSafety.markdown("[\(link.number)]") + " " + words.joined(separator: ", ")
    }

    static func code(_ text: String) -> String {
        "`" + TextSafety.line(text).replacing("`", with: "'") + "`"
    }

    func sheet(_ position: Int, isMarkdown: Bool = false) -> String {
        guard let name = sheets[position] else {
            return localizer.string("removed.tab", [.integer(Int64(position) + 1)])
        }
        return isMarkdown ? localizer.string("removed.sheet", [.literal(exported(name))]) : exported(name)
    }

    // MARK: the file

    private static let columns = [
        "kind", "number", "name", "sheet", "group", "hidden", "part", "size", "address", "body",
    ]

    /// The first line, with its line feed.
    public var header: String {
        line(Self.columns.map { localizer.string("removed.column.\($0)") })
    }

    /// One line, with its line feed.
    public func line(_ row: RemovedList.Row) -> String {
        switch row {
        case .name(let name, let body):
            line([
                localizer.string("removed.kind.name"), String(name.index + 1), exported(name.name),
                name.sheet.map { sheet($0) } ?? "", localizer.string("removed.group.\(name.group.rawName)"),
                localizer.string(name.isHidden ? "removed.yes" : "removed.no"), "", "", "", text(of: body),
            ])
        case .link(let link):
            line([
                localizer.string("removed.kind.link"), String(link.number), "", "", "", "", link.part.rawValue,
                String(link.size), link.address.map(exported) ?? "", "",
            ])
        }
    }

    /// The whole file. Rows are read one at a time; what is kept is the text of the file.
    public func file(_ list: RemovedList, from source: PreflightResult) throws(PartReadError) -> Data {
        var data = Data(header.utf8)
        try list.read(from: source) { data.append(contentsOf: line($0).utf8) }
        return data
    }

    private func line(_ fields: [String]) -> String {
        fields.map(Self.field).joined(separator: "\t") + "\n"
    }

    /// A tab or a line break in a value would make a column or a row of its own. A spreadsheet that opens the file must
    /// not take a value for a formula.
    private static func field(_ text: String) -> String {
        let line = TextSafety.line(text)
        guard let first = line.utf8.first, "=+-@".utf8.contains(first), Double(line) == nil else { return line }
        return "'" + line
    }

    private func text(of body: RemovedBody) -> String {
        body.pieces.map { piece in
            switch piece {
            case .text(let text): text
            case .address(let address): exported(address)
            }
        }.joined()
    }

    private func exported(_ text: SensitiveText) -> String {
        (try? redaction.exported(text)) ?? "<hidden>"
    }
}

extension NameGroup {
    var rawName: String {
        switch self {
        case .broken: "broken"
        case .external: "external"
        case .ordinary: "ordinary"
        case .hidden: "hidden"
        }
    }
}
