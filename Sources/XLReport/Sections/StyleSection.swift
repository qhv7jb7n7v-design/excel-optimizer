import XLCore
import XLModules

/// What the Markdown report and the screen show of A-04: the same rows in the same words.
public struct StylesDigest: Sendable {
    public struct Item: Sendable, Equatable, Identifiable {
        public let id: String
        public let label: String
        public let value: String
    }

    /// One list of `styles.xml`; "—" for what is not told.
    public struct List: Sendable, Equatable, Identifiable {
        public let id: String
        public let name, total, unused, duplicates: String
    }

    /// Why there are no counts.
    public let unavailable: String?
    public let named: [Item]
    /// The names of the first unused styles, as the caller lets them out.
    public let examples: [String]
    /// Said from `StyleReport.slowSavingStyles` styles on: the workbook takes longer to save (card A-04).
    public let slowNote: String?
    public let lists: [List]
    public let weightLine: String?
    public let weights: [Item]
    public let references: [Item]
    public let notes: [String]

    public init(_ report: StyleReport, localizer: Localizer, name: (SensitiveText) -> String) {
        let wording = ReportWording(localizer)
        func string(_ key: String, _ arguments: [TextArgument] = []) -> String { localizer.string(key, arguments) }
        func number(_ value: Int?) -> String { value.map { localizer.integer(Int64($0)) } ?? "—" }
        func item(_ prefix: String, _ id: String, _ value: String) -> Item {
            Item(id: id, label: string("\(prefix).\(id)"), value: value)
        }

        unavailable = report.unavailable.map { string("md.a04.unavailable.\($0.rawValue)") }

        if let styles = report.namedStyles, styles.total > 0 {
            let counts: [(String, Int?)] = [
                ("total", styles.total), ("builtin", styles.builtin), ("custom", styles.custom),
                ("unused", styles.unused), ("heldByTables", styles.heldByTables),
                ("duplicateGroups", styles.duplicateGroups), ("duplicateExtra", styles.duplicateExtra),
                ("mergeable", styles.mergeable),
            ]
            named = counts.map { id, value in item("md.a04.named", id, number(value)) }
            examples = styles.sampleNames.map(name)
        } else {
            named = []
            examples = []
        }
        slowNote = report.slowsSaving ? string("md.a04.slow") : nil

        func list(_ id: String, _ total: Int, _ unused: Int?, _ duplicates: Int?) -> List {
            List(
                id: id, name: string("md.a04.list.\(id)"), total: number(total), unused: number(unused),
                duplicates: number(duplicates))
        }
        let stats: [(String, StyleListStats?)] = [
            ("cellFormats", report.cellFormats), ("samples", report.samples), ("fonts", report.fonts),
            ("fills", report.fills), ("borders", report.borders), ("numberFormats", report.numberFormats),
        ]
        var rows = stats.compactMap { id, stats in stats.map { list(id, $0.total, $0.unused, $0.duplicates) } }
        if let dxfs = report.dxfs { rows.append(list("dxfs", dxfs.total, dxfs.unused, dxfs.duplicates)) }
        if let count = report.tableStyles { rows.append(list("tableStyles", count, nil, nil)) }
        if let count = report.slicerStyles { rows.append(list("slicerStyles", count, nil, nil)) }
        lists = rows

        weightLine = report.part.map { part in
            string(
                "md.a04.weight",
                [
                    .byteCount(part.compressedSize), .byteCount(part.uncompressedSize),
                    .literal(wording.percent(part.share)),
                ])
        }
        weights = report.sections.map { weight in
            item("md.a04.section", weight.section.rawValue, localizer.byteCount(Int64(weight.bytes)))
        }

        references = (report.dxfs?.references ?? []).map { reference in
            item("md.a04.reference", reference.kind, number(reference.count))
        }
        var notes: [String] = []
        if let dxfs = report.dxfs, dxfs.outOfRange > 0 {
            notes.append(string("md.a04.outOfRange", [.integer(Int64(dxfs.outOfRange))]))
        }
        if let dxfs = report.dxfs, dxfs.unknownReferences > 0 {
            notes.append(string("md.a04.unknownReferences", [.integer(Int64(dxfs.unknownReferences))]))
        }
        self.notes = notes
    }
}

/// The Markdown section of A-04: how many styles, how many nothing uses and what they weigh. No promise of savings:
/// what can go is told by the plan.
public struct StylesSection: ModuleSection {
    public let module = StyleAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let styles = report as? StyleReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        let digest = StylesDigest(styles, localizer: localizer) { writer.exported($0) }
        if let unavailable = digest.unavailable { writer.paragraph(unavailable) }
        if !digest.named.isEmpty {
            writer.heading("md.a04.namedHeading")
            writer.table(["item", "count"], textColumns: 1, rows: digest.named.map { [$0.label, $0.value] })
            if !digest.examples.isEmpty {
                writer.paragraph(writer.string("md.a04.examples"))
                writer.list(digest.examples)
            }
            if let slow = digest.slowNote { writer.paragraph(slow) }
        }
        if !digest.lists.isEmpty {
            writer.heading("md.a04.listsHeading")
            let rows = digest.lists.map { [$0.name, $0.total, $0.unused, $0.duplicates] }
            writer.table(["list", "total", "unused", "duplicates"], textColumns: 1, rows: rows)
        }
        if let line = digest.weightLine {
            writer.heading("md.a04.weightHeading")
            writer.paragraph(line)
            if !digest.weights.isEmpty {
                writer.paragraph(writer.string("md.a04.bySection"))
                writer.table(
                    ["item", "uncompressed"], textColumns: 1, rows: digest.weights.map { [$0.label, $0.value] })
            }
        }
        if !digest.references.isEmpty {
            writer.heading("md.a04.referencesHeading")
            writer.table(["item", "count"], textColumns: 1, rows: digest.references.map { [$0.label, $0.value] })
        }
        for note in digest.notes { writer.paragraph(note) }
        return writer.result
    }
}
