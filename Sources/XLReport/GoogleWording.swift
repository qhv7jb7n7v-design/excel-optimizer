import XLCore

/// The words of a workbook of Google Sheets that the screens, the list of changes, the report and the command line
/// share. The texts are those of the catalog of the screens.
extension ContentWording {
    /// "ui.google.q.value", for its title and its text; nil: a checkbox of the repair.
    public static func googleKey(_ consent: ConsentKind) -> String? {
        let name: String? =
            switch consent {
            case .record: "record"
            case .googleDifference: "difference"
            case .formulaRewritten: "rewritten"
            case .formulaToValue: "value"
            case .errorValue: "error"
            default: nil
            }
        return name.map { "ui.google.q.\($0)" }
    }

    /// What was done; nil: a kind of the repair.
    public func change(_ kind: FixKind) -> String? {
        kind.mode == .adapt ? localizer.string("ui.google.kind.\(kind.rawValue)") : nil
    }

    /// What a person has to know besides the text of the checkbox, as far as the fixes of Google Sheets under it need it.
    public static func googleAdditions(_ all: [ContentFix]) -> [String] {
        let fixes = all.filter { $0.kind.mode == .adapt }
        guard !fixes.isEmpty else { return [] }
        func has(_ kinds: FixKind...) -> Bool { fixes.contains { kinds.contains($0.kind) } }
        let formulas = fixes.compactMap { fix in fix.edits.contains(where: Self.isFormula) ? fix.after?.value : nil }
        // a word inside of a text says the same once too often, which does no harm
        func calls(_ names: String...) -> Bool {
            formulas.contains { text in names.contains { text.range(of: $0 + "(", options: .caseInsensitive) != nil } }
        }
        let conditions: [(name: String, isNeeded: Bool)] = [
            // beside the fixes of a repair, the text of the checkbox says already what comes without them
            ("names", has(.functionPrefix) && fixes.count == all.count),
            ("rest", has(.frozenResult)),
            ("frozen", has(.frozenFormula)),
            ("sort", calls("_xlws.SORT")),
            ("unique", calls("_xlfn.UNIQUE")),
            ("numbersInText", calls("_xlfn.TEXTJOIN", "_xlfn.CONCAT")),
            ("formulaText", calls("_xlfn.FORMULATEXT")),
            (
                "blanks",
                has(.arrayLiteral)
                    || calls(
                        "_xlfn.VSTACK", "_xlfn.HSTACK", "_xlfn.TOCOL", "_xlfn.TOROW", "_xlfn.WRAPROWS", "_xlfn.WRAPCOLS"
                    )
            ),
            ("emptyText", fixes.contains { $0.kind == .missingArgument && $0.loss == .formula }),
            ("newExcel", formulas.contains { $0.contains("_xlfn.") }),
        ]
        return conditions.filter(\.isNeeded).map { "ui.google.q.also.\($0.name)" }
    }

    private static func isFormula(_ edit: ContentEdit) -> Bool {
        if case .cell(_, .formula) = edit.site, case .setText = edit.operation { true } else { false }
    }

    /// "ui.google.note.image", for its title and its text.
    public static func googleKey(_ kind: ContentNote.Kind, _ reason: ContentNote.Reason) -> String {
        let name =
            switch (kind, reason) {
            case (_, .outsideCells): "outside"
            case (.textFormat, _): "textFormat"
            case (.image, _): "image"
            case (.googleFunction, .notChecked): "unsureFunction"
            case (.googleFunction, _): "googleOnly"
            case (.frozenFormula, .inUse): "frozenInUse"
            case (.frozenFormula, _): "frozenUnusual"
            case (.formula, .notChecked): "unsureName"
            case (.formula, _): "unreadable"
            }
        return "ui.google.note.\(name)"
    }

    /// The notes of one remark together, in the order they were found.
    public static func grouped(_ notes: [ContentNote]) -> [(key: String, notes: [ContentNote])] {
        var order: [String] = []
        var groups: [String: [ContentNote]] = [:]
        for note in notes {
            let key = googleKey(note.kind, note.reason)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(note)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }
}

/// `ContentNote` in a file, without the formula.
public struct ContentNoteEntry: Codable, Sendable, Hashable {
    public let kind: ContentNote.Kind
    public let reason: ContentNote.Reason
    public let place: ContentPlaceEntry

    public init(_ note: ContentNote) {
        (kind, reason, place) = (note.kind, note.reason, ContentPlaceEntry(note.place))
    }
}

extension ContentListFile {
    /// The changes with what was done, then the places a person has to look at.
    public init(adapting proposal: ContentProposal, of book: String, language: ReportLanguage) {
        self.init(
            adapting: proposal.fixes.map(ContentListRow.init), notes: proposal.notes, of: book, language: language)
    }

    /// The same with the names of sheets as a person has typed them; what a repair did has no words of its own.
    public init(adapting rows: [ContentListRow], notes: [ContentNote], of book: String, language: ReportLanguage) {
        let words = ContentWording(language: language)
        let base = ContentListFile(rows, of: book, language: language)
        let changes = zip(base.records, rows).map { $0 + [words.change($1.kind) ?? ""] }
        let notes = notes.map { note in
            let title = words.localizer.string(Self.title(note))
            return [words.place(note.place), note.formula?.value ?? "", "", "", title]
        }
        self.init(
            name: base.name, header: base.header + [words.localizer.string("ui.google.list.column.kind")],
            records: changes + notes)
    }

    private static func title(_ note: ContentNote) -> String {
        ContentWording.googleKey(note.kind, note.reason) + ".title"
    }
}
