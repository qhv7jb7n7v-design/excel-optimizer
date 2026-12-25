import XLCore
import XLPackage

/// GSHEET-002: what to change in a workbook of Google Sheets so that Excel opens it and calculates it. Decides nothing
/// about a formula itself (`GoogleFormulaAdapter`): here are the cells, the groups and what the whole workbook forbids.
///
/// Of an export Excel has already saved only the frozen formulas are left to look at; any other workbook gives an empty
/// proposal.
public struct GoogleContentFixer: ContentFixer {
    public let id = ModuleID(rawValue: "GSHEET-002")
    public let mode = ContentMode.adapt
    private let policy: GooglePolicy

    public init() { self.init(policy: GooglePolicy()) }

    init(policy: GooglePolicy) { self.policy = policy }

    public func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal {
        guard context.policy.writeScope == .full, context.format.conformance != .strict,
            let workbook = context.format.mainPart
        else { return ContentProposal(fixes: []) }
        let isExport = try await FormulaSearch.load(from: package, context: context).isGoogleExport

        var policy = policy
        var places = GooglePlaces()
        _ = try withoutActuallyEscaping(
            { (name: NameTable.Definition) in places.add(name, isExport: isExport) },
            do: { try NameTable.read(package.stream(workbook), limits: context.limits, each: $0) })
        // a function of the workbook may answer to the name of the stand-in: then its result is not the constant
        if places.namesStandIn || MacroPresence.isLikely(in: context) { policy.frozen = .keep }

        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let limits = context.limits
        let effective = policy
        let sheets = try await forEachPart(entries.compactMap(\.part), width: limits.maxConcurrentPartReads) { part in
            try UseScanner.read(part, package) {
                let pass = GoogleSheetPass(policy: effective, isExport: isExport)
                _ = try readXML(
                    package.stream(part), vocabulary: GoogleSheetPass.vocabulary, limits: limits, handler: pass)
                return pass.finish()
            }
        }

        var asked = places.asked
        for (entry, sheet) in zip(entries, sheets) { asked.add(sheet?.asked, on: entry) }
        var list = GoogleFixList(asked: asked)
        for (entry, sheet) in zip(entries, sheets) { list.add(sheet, of: entry) }
        guard isExport else {
            // the mark of Google is the formulas themselves
            return ContentProposal(fixes: list.fixes, leftovers: list.fixes.isEmpty ? [] : list.leftovers)
        }
        list.leftovers += places.closed.map { list.leftover(.notSupported, .name($0)) }
        for other in try await PlaceScanner.load(from: package, context: context) {
            guard let facts = other.facts, facts.google.contains(where: { $0 != .chart && $1[.xlwsNoPrefix] != nil })
            else { continue }
            list.leftovers.append(list.leftover(.notSupported, .part(other.part)))
        }
        return ContentProposal(fixes: list.fixes, leftovers: list.leftovers)
    }
}

/// The cells some formula asks about with `ISFORMULA` or `FORMULATEXT`: a stand-in there must stay a formula.
struct GoogleAsked: Sendable {
    /// Some reference is not a plain one: any cell may be asked about.
    private(set) var isAnywhere = false
    /// By the title of the sheet in lower case; nil: the sheet of the formula.
    private(set) var areas: [String?: [CellArea]] = [:]

    /// - Parameter isFixed: the formula stands in one cell, so its references mean what they say.
    mutating func add(_ formula: String, isFixed: Bool) {
        guard Self.mayAsk(formula) else { return }
        guard let outline = GoogleFormulaOutline(formula, Array(formula.utf8)) else {
            isAnywhere = true
            return
        }
        let bytes = Array(formula.utf8)
        for call in outline.calls where call.name == "ISFORMULA" || call.name == "FORMULATEXT" {
            guard isFixed, call.arguments.count == 1, let argument = call.arguments.first,
                let (sheet, area) = Self.reference(outline.tokens[argument], bytes)
            else {
                isAnywhere = true
                continue
            }
            areas[sheet, default: []].append(area)
        }
    }

    mutating func add(_ other: GoogleAsked?, on entry: SheetEntry) {
        guard let other else { return }
        if other.isAnywhere { isAnywhere = true }
        for (sheet, found) in other.areas {
            guard let title = sheet ?? Self.title(of: entry) else {
                isAnywhere = true
                continue
            }
            areas[title, default: []] += found
        }
    }

    func contains(_ cell: CellAddress, on entry: SheetEntry) -> Bool {
        if isAnywhere { return true }
        guard !areas.isEmpty else { return false }
        guard let title = Self.title(of: entry) else { return true }
        return (areas[title] ?? []).contains {
            $0.firstRow...$0.lastRow ~= cell.row && $0.firstColumn...$0.lastColumn ~= cell.column
        }
    }

    private static func title(of entry: SheetEntry) -> String? {
        guard case .value(let name) = entry.name else { return nil }
        return WorkbookNames.folded(name.value)
    }

    /// `FORMULA` in any case; the lexer is asked only then.
    private static func mayAsk(_ formula: String) -> Bool {
        let word = Array("formula".utf8)
        var matched = 0
        for byte in formula.utf8 {
            let letter = byte | 0x20
            matched = letter == word[matched] ? matched + 1 : letter == word[0] ? 1 : 0
            if matched == word.count { return true }
        }
        return false
    }

    /// `A1`, `A1:B2` or `A:A`, with one sheet of this workbook in front.
    private static func reference(
        _ tokens: ArraySlice<FormulaToken>, _ bytes: [UInt8]
    ) -> (sheet: String?, area: CellArea)? {
        var tokens = tokens.filter { $0.kind != .whitespace }[...]
        func text(_ token: FormulaToken) -> String { String(decoding: bytes[token.range], as: UTF8.self) }
        var sheet: String?
        if let end = tokens.firstIndex(where: { text($0) == "!" }) {
            let title = tokens[..<end].filter { text($0) != "'" }
            guard title.count == 1, let name = title.first, case .sheetName = name.kind else { return nil }
            sheet = WorkbookNames.folded(text(name).replacing("''", with: "'"))
            tokens = tokens[(end + 1)...]
        }
        guard tokens.count == 1 || tokens.count == 3,
            tokens.enumerated().allSatisfy({ $1.kind == .reference || $0 == 1 && text($1) == ":" }),
            let area = KeepAreas.area(tokens.map(text).joined())
        else { return nil }
        return (sheet, area)
    }
}

/// What the formulas outside the cells say. They are only read: there is no saved value to fall back on.
struct GooglePlaces {
    private(set) var asked = GoogleAsked()
    /// Names with a formula Excel does not accept.
    private(set) var closed: [SensitiveText] = []
    private(set) var namesStandIn = false

    mutating func add(_ name: NameTable.Definition, isExport: Bool) {
        if name.name.lowercased().hasSuffix("dummyfunction") { namesStandIn = true }
        // whose cell a reference of a name means depends on the cell that uses the name
        asked.add(name.body, isFixed: false)
        if isExport, Self.keepsClosed(name.body) {
            closed.append(SensitiveText(value: name.name, sensitivity: .userName))
        }
    }

    /// Whether Excel would refuse the formula in a cell. `SORT` in a rule was seen to do the same (GSHEET-001); the
    /// other forms and places follow it.
    static func keepsClosed(_ formula: String) -> Bool {
        switch GoogleFormulaAdapter.answer(to: formula, saved: nil) {
        case .impossible: true
        case .change(let change):
            !change.reasons.isDisjoint(with: [.sort, .sortOrder, .braces, .defaultArgument, .emptyText])
        case .unchanged: false
        }
    }
}

/// One sheet: what is to be changed, before the workbook has its say.
struct GoogleSheet: Sendable {
    struct Found: Sendable {
        let cell: CellAddress
        /// All cells of the formula, `cell` among them.
        var cells: [CellAddress]
        /// Of an array formula.
        var area: CellArea?
        let formula: String
        let saved: GoogleSaved?
        var change: GoogleAnswer.Change
    }

    /// In the order of the sheet.
    fileprivate(set) var found: [Found] = []
    /// The other cells of frozen results, each with its saved value; no reason to list them one by one.
    fileprivate(set) var rest: [CellAddress] = []
    fileprivate(set) var impossible: [CellAddress] = []
    fileprivate(set) var asked = GoogleAsked()
    /// A formula to change stands in a cell without a readable address.
    fileprivate(set) var isUnclear = false
    /// A rule or a data validation with a formula Excel does not accept.
    fileprivate(set) var hasClosedPlace = false
}

/// The rows of the list, sheet by sheet.
private struct GoogleFixList {
    let asked: GoogleAsked
    private(set) var fixes: [ContentFix] = []
    var leftovers: [ContentLeftover] = []
    private var ordinals: [FixKind: Int] = [:]

    init(asked: GoogleAsked) { self.asked = asked }

    func leftover(_ reason: ContentLeftover.Reason, _ place: ContentPlace) -> ContentLeftover {
        ContentLeftover(cause: FindingCode(rawValue: "GSHEET-001.mayNotOpen"), reason: reason, place: place)
    }

    mutating func add(_ sheet: GoogleSheet?, of entry: SheetEntry) {
        guard let part = entry.part else { return }
        let key = SheetKey.part(part)
        let name =
            if case .value(let name) = entry.name {
                name
            } else {
                SensitiveText(value: part.rawValue, sensitivity: .userName)
            }
        guard let sheet, !sheet.isUnclear else {
            leftovers.append(leftover(.unreadable, .sheet(key, name: name)))
            return
        }
        if sheet.hasClosedPlace { leftovers.append(leftover(.notSupported, .sheet(key, name: name))) }
        if let area = Self.area(around: sheet.impossible) {
            leftovers.append(
                leftover(.noSavedValue, .cells(sheet: key, name: name, range: area, count: sheet.impossible.count)))
        }

        var rows: [(first: CellAddress, fix: ContentFix)] = []
        let rest = sheet.rest.filter { !asked.contains($0, on: entry) }
        if let first = rest.min(), let area = Self.area(around: rest) {
            rows.append(
                (
                    first,
                    ContentFix(
                        id: next(.frozenResult), place: .cells(sheet: key, name: name, range: area, count: rest.count),
                        loss: .none, edits: rest.map { ContentEdit(part: part, site: .cell($0, .formula), .remove) })
                ))
        }
        for found in sheet.found {
            let isFrozen = !found.change.reasons.isDisjoint(with: [.frozen, .frozenRest])
            if isFrozen, asked.contains(found.cell, on: entry) { continue }
            guard let area = found.area ?? Self.area(around: found.cells) else { continue }
            let count =
                found.area.map { ($0.lastRow - $0.firstRow + 1) * ($0.lastColumn - $0.firstColumn + 1) }
                ?? found.cells.count
            rows.append(
                (
                    found.cell,
                    ContentFix(
                        id: next(Self.kind(of: found.change)),
                        place: .cells(sheet: key, name: name, range: area, count: count),
                        before: SensitiveText(value: found.before, sensitivity: .content),
                        after: found.after.map { SensitiveText(value: $0, sensitivity: .content) },
                        loss: Self.loss(found.change.loss), edits: found.edits(in: part))
                ))
        }
        // the only row out of order is that of the rest
        fixes += rows.sorted { $0.first < $1.first }.map(\.fix)
    }

    private mutating func next(_ kind: FixKind) -> FixID {
        ordinals[kind, default: 0] += 1
        return FixID(kind, ordinals[kind, default: 1])
    }

    /// Of several reasons the one a person has to know about.
    private static func kind(of change: GoogleAnswer.Change) -> FixKind {
        let reasons = change.reasons
        if reasons.contains(.frozenError) { return .frozenError }
        if reasons.contains(.frozen) { return .frozenFormula }
        if reasons.contains(.frozenRest) { return .frozenResult }
        if !reasons.isDisjoint(with: [.noEquivalent, .byPolicy]) { return .unsupportedFormula }
        if reasons.contains(.braces) { return .arrayLiteral }
        if reasons.contains(.sortOrder) { return .sortOrder }
        if !reasons.isDisjoint(with: [.emptyText, .defaultArgument]) { return .missingArgument }
        return .functionPrefix
    }

    private static func loss(_ loss: GoogleLoss) -> ContentLoss {
        switch loss {
        case .none: .none
        case .noticeable: .noticeable
        case .formula: .formula
        case .data: .data
        }
    }

    private static func area(around cells: [CellAddress]) -> CellArea? {
        guard let first = cells.first else { return nil }
        var (top, left, bottom, right) = (first.row, first.column, first.row, first.column)
        for cell in cells {
            (top, bottom) = (min(top, cell.row), max(bottom, cell.row))
            (left, right) = (min(left, cell.column), max(right, cell.column))
        }
        return CellArea(firstRow: top, firstColumn: left, lastRow: bottom, lastColumn: right)
    }
}

extension GoogleSheet.Found {
    /// Of a frozen formula the one its author wrote in Google.
    fileprivate var before: String {
        guard change.reasons.contains(.frozen), let frozen = GoogleFrozenFormula(formula) else { return formula }
        return frozen.source
    }

    /// nil: the cells of a group keep their values, and there is not one text for them.
    fileprivate var after: String? {
        if case .formula(let text) = change.result { return text }
        guard area == nil, cells.count == 1 else { return nil }
        return switch saved {
        case .number(let text), .text(let text), .error(let text): text
        case .boolean(let value): value ? "TRUE" : "FALSE"
        case nil: nil
        }
    }

    fileprivate func edits(in part: PartName) -> [ContentEdit] {
        switch change.result {
        case .formula(let text): [ContentEdit(part: part, site: .cell(cell, .formula), .setText(text))]
        case .savedValue: cells.map { ContentEdit(part: part, site: .cell($0, .formula), .remove) }
        case .savedError:
            [
                ContentEdit(part: part, site: .cell(cell, .formula), .remove),
                ContentEdit(part: part, site: .cell(cell, .type), .setText("e")),
            ]
        }
    }
}

extension ContentEdit {
    fileprivate init(part: PartName, site: ContentSite, _ operation: ContentOperation) {
        self.init(part: part, site: site, operation: operation)
    }
}

// MARK: - the sheet

private final class GoogleSheetPass: XMLEventHandler {
    private static let cell = XMLName(.spreadsheetML, "c")
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let value = XMLName(.spreadsheetML, "v")
    private static let others =
        ["formula", "formula1", "formula2"].map { XMLName(.spreadsheetML, $0) } + [XMLName(.excel2006, "f")]
    private static let (reference, type, index, area) = (
        XMLName(nil, "r"), XMLName(nil, "t"), XMLName(nil, "si"), XMLName(nil, "ref")
    )
    static let vocabulary = XMLVocabulary([cell, formula, value, reference, type, index, area] + others)
    private static let (cellID, formulaID, valueID) = (
        vocabulary.id(of: cell), vocabulary.id(of: formula), vocabulary.id(of: value)
    )
    private static let otherIDs = Set(others.compactMap(vocabulary.id(of:)))

    private enum Group {
        case none
        case array(CellArea?)
        case shared(String, hasArea: Bool)
    }

    /// A shared formula and the cells that point to it.
    private struct Shared {
        let cell: CellAddress?
        let formula: String
        let saved: GoogleSaved?
        var cells: [CellAddress] = []
        /// Every cell of the group has a value to keep.
        var isSaved = true
    }

    private let policy: GooglePolicy
    private let isExport: Bool
    private var sheet = GoogleSheet()
    private var shared: [Shared] = []
    /// By `si`: the last one, a later group may take the number of an earlier one.
    private var open: [String: Int] = [:]
    private var edits = 0

    private var address: CellAddress?
    private var cellType: String?
    private var group = Group.none
    /// nil: the cell has no formula.
    private var text: String?
    private var saved: String?

    init(policy: GooglePolicy, isExport: Bool) {
        self.policy = policy
        self.isExport = isExport
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        func attribute(_ name: XMLName) -> String? {
            Self.vocabulary.id(of: name).flatMap { element.attribute($0) }
        }
        switch name {
        case Self.cellID:
            address = nil
            if let id = Self.vocabulary.id(of: Self.reference), let found = element.cellAddress(id).value {
                address = CellAddress(row: found.row, column: found.column)
            }
            cellType = attribute(Self.type)
            (text, saved, group) = (nil, nil, .none)
        case Self.formulaID:
            text = ""
            switch attribute(Self.type) {
            case nil, "normal": group = .none
            case "shared":
                group = .shared(attribute(Self.index) ?? "", hasArea: attribute(Self.area) != nil)
            // the reference of a data table has no text
            default: group = .array(attribute(Self.area).flatMap(KeepAreas.area))
            }
            return .collectText
        case Self.valueID where text != nil: return .collectText
        case let other where Self.otherIDs.contains(other): return .collectText
        default: break
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        switch name {
        case Self.formulaID: text = value
        case Self.valueID: saved = value
        default:
            sheet.asked.add(value, isFixed: false)
            if isExport, !sheet.hasClosedPlace { sheet.hasClosedPlace = GooglePlaces.keepsClosed(value) }
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if name == Self.cellID, let text { finishCell(text) }
        return .proceed
    }

    private func finishCell(_ formula: String) {
        let value = savedValue
        switch group {
        case .shared(let number, let hasArea) where formula.isEmpty || hasArea || open[number] == nil:
            if !formula.isEmpty {
                open[number] = shared.count
                shared.append(Shared(cell: address, formula: formula, saved: value))
                sheet.asked.add(formula, isFixed: false)
            }
            // a cell without its group has no formula anyone knows
            guard let index = open[number] else { return }
            if let address { shared[index].cells.append(address) } else { sheet.isUnclear = true }
            switch value {
            case .number, .text, .boolean: break
            case .error, nil: shared[index].isSaved = false
            }
        case .none, .array, .shared:
            guard !formula.isEmpty else { return }
            var area: CellArea?
            var isGroup = true
            switch group {
            case .none: isGroup = false
            case .array(let found): area = found
            case .shared: break
            }
            sheet.asked.add(formula, isFixed: true)
            judge(formula, value, at: address, isGroup: isGroup, area: area)
        }
    }

    private func judge(
        _ formula: String, _ value: GoogleSaved?, at address: CellAddress?, isGroup: Bool, area: CellArea? = nil,
        cells: [CellAddress]? = nil, isSaved: Bool = true
    ) {
        guard isExport || formula.contains("DUMMYFUNCTION"), edits <= ContentEdit.maximumCount else { return }
        if !isExport, GoogleFrozenFormula(formula) == nil { return }
        var answer = GoogleFormulaAdapter.answer(to: formula, saved: value, isGroup: isGroup, policy: policy)
        guard answer.changesSomething else { return }
        guard let address else {
            sheet.isUnclear = true
            return
        }
        if let cells, cells.count > 1 {
            // the ranges of the other cells may differ in size from those of the first one: `{$A$1:A1;B1}`
            if case .change(let change) = answer, change.reasons.contains(.braces) {
                answer = .change(.init(result: .savedValue, loss: .formula, reasons: [.noEquivalent]))
            }
            if case .change(let change) = answer, change.result == .savedValue, !isSaved {
                answer = change.reasons.contains(.byPolicy) ? .unchanged([]) : .impossible
            }
        }
        switch answer {
        case .unchanged: break
        case .impossible: sheet.impossible.append(address)
        case .change(let change):
            if change.reasons == [.frozenRest] {
                sheet.rest.append(address)
                edits += 1
                return
            }
            let found = GoogleSheet.Found(
                cell: address, cells: cells ?? [address], area: area, formula: formula, saved: value, change: change)
            sheet.found.append(found)
            edits += change.result == .savedValue ? found.cells.count : 2
        }
    }

    /// A shared string is not looked up: Google and Excel write the text of a formula into the cell itself.
    private var savedValue: GoogleSaved? {
        guard let saved else { return nil }
        return switch cellType {
        case nil, "n": .number(saved)
        case "str": .text(saved)
        case "b": .boolean(saved == "1" || saved == "true")
        case "e": .error(saved)
        default: nil
        }
    }

    func finish() -> GoogleSheet {
        for group in shared {
            judge(
                group.formula, group.saved, at: group.cell, isGroup: true, cells: group.cells, isSaved: group.isSaved)
        }
        sheet.found.sort { $0.cell < $1.cell }
        return sheet
    }
}

extension GoogleAnswer {
    fileprivate var changesSomething: Bool {
        if case .unchanged = self { false } else { true }
    }
}
