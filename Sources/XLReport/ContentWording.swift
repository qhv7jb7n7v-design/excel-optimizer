import XLCore

extension ContentFix {
    /// The formulas and the other places that get the new name of a sheet together with the sheet itself.
    public var renamedReferences: Int {
        // the module offers no such fix without the edit of the name itself
        kind == .longSheetName ? max(0, edits.count - 1) : 0
    }
}

extension ContentL2Report {
    /// The check could not read the file and found nothing else: the damage is in the workbook, not a bug of ours.
    public var isOnlyUnreadable: Bool {
        !failures.isEmpty && failures.allSatisfy { $0.reason == .unreadable }
    }
}

/// The words of a corrected workbook that the screens, the list of changes and the report share. The texts of the
/// fixes are those of the catalog of the screens (design 7.2).
public struct ContentWording: Sendable {
    let localizer: Localizer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    /// "Sheet “Prices”, B14": one line, not escaped for Markdown.
    public func place(_ place: ContentPlace) -> String {
        self.place(ContentPlaceEntry(place), redaction: Redaction(profile: .interface, key: nil))
    }

    /// The names leave as `redaction` lets them.
    func place(_ place: ContentPlaceEntry, redaction: Redaction) -> String {
        let name = TextArgument.literal(place.name.map { self.name($0, redaction) } ?? "")
        return switch place.kind {
        case .cells where (place.cells ?? 1) > 1:
            localizer.string(
                "ui.repair.place.manyCells",
                [name, .literal(place.range ?? ""), .integer(Int64(place.cells ?? 1))])
        case .cells: localizer.string("ui.repair.place.cells", [name, .literal(place.range ?? "")])
        case .sheet: localizer.string("ui.repair.place.sheet", [name])
        case .name: localizer.string("ui.repair.place.name", [name])
        case .table: localizer.string("ui.repair.place.table", [name])
        case .pivotTable: localizer.string("ui.repair.place.pivot", [name])
        case .part, .workbook: localizer.string("ui.repair.place.workbook")
        }
    }

    func name(_ text: SensitiveText, _ redaction: Redaction) -> String {
        TextSafety.line((try? redaction.exported(text)) ?? "<hidden>")
    }

    /// "B14" or "B14:B20".
    public static func address(_ range: CellArea) -> String {
        let first = CellAddress(row: range.firstRow, column: range.firstColumn)?.description ?? ""
        let last = CellAddress(row: range.lastRow, column: range.lastColumn)?.description ?? ""
        return first == last ? first : first + ":" + last
    }

    /// What was wrong, for a fix without a text; nil: the kind always comes with one.
    public func before(_ kind: FixKind) -> String? {
        own("ui.repair.was.\(kind.rawValue)") ?? own("ui.google.was.\(kind.rawValue)")
    }
    public func after(_ kind: FixKind) -> String? {
        if kind.mode == .adapt { return own("ui.google.will.\(kind.rawValue)") ?? own("ui.google.will.savedValue") }
        return own("ui.repair.will.\(kind.rawValue)")
    }

    /// Only of the loss itself, so true of every kind that has it: `.formula` is another formula or a value in its place,
    /// and which one the title of its checkbox says.
    public func loss(_ loss: ContentLoss) -> String { self.loss(ContentLossName(loss)) }
    func loss(_ loss: ContentLossName) -> String { localizer.string("ui.repair.loss.\(loss.rawValue)") }

    /// What the author of the workbook has to correct by hand; nil: nothing, Excel writes that place anew.
    func mention(_ kind: ContentMention.Kind, oldName: String) -> String? {
        let key: String? =
            switch kind {
            case .formulaText: "formulas"
            case .macro: "macros"
            case .query: "queries"
            case .connection: "connections"
            case .documentProperties: nil
            }
        return key.map { localizer.string("ui.repair.q.mention.\($0)", [.literal(oldName)]) }
    }

    private func own(_ key: String) -> String? { localizer.hasText(for: key) ? localizer.string(key) : nil }
}

/// `ContentLoss` in a file: its number is only the order.
public enum ContentLossName: String, Codable, Sendable, Hashable {
    case none, alreadyLost, noticeable, formula, data

    init(_ loss: ContentLoss) {
        self =
            switch loss {
            case .none: .none
            case .alreadyLost: .alreadyLost
            case .noticeable: .noticeable
            case .formula: .formula
            case .data: .data
            }
    }
}
