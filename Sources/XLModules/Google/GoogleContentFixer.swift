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
    /// Only the formulas that keep Excel from opening the workbook; the others are not told of.
    private let isRepair: Bool

    public init() { self.init(policy: GooglePolicy()) }

    init(policy: GooglePolicy = GooglePolicy(), isRepair: Bool = false) {
        self.policy = policy
        self.isRepair = isRepair
    }

    public func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal {
        guard context.policy.writeScope == .full, context.format.conformance != .strict,
            let workbook = context.format.mainPart
        else { return ContentProposal(fixes: []) }
        let isExport = try await FormulaSearch.load(from: package, context: context).isGoogleExport

        var policy = policy
        var places = GooglePlaces()
        do {
            _ = try withoutActuallyEscaping(
                { (name: NameTable.Definition) in places.add(name, isExport: isExport) },
                do: { try NameTable.read(package.stream(workbook), limits: context.limits, each: $0) })
        } catch let error as PartReadError {
            if case .io = error { throw error }
            // whose workbook it is nobody can tell; the part itself is the matter of REPAIR-001
            return ContentProposal(fixes: [])
        }
        // a function of the workbook may answer to the name of the stand-in: then its result is not the constant
        let search = PackageSearch(package, context)
        if try places.namesStandIn || MacroPresence.isLikely(in: context) || search.mayHoldMacros() {
            policy.frozen = .keep
        }

        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let limits = context.limits
        let effective = policy
        let isRepair = isRepair
        let sheets = try await forEachPart(entries.compactMap(\.part), width: limits.maxConcurrentPartReads) { part in
            try UseScanner.read(part, package) {
                let pass = GoogleSheetPass(policy: effective, isExport: isExport, isRepair: isRepair)
                _ = try readXML(
                    package.stream(part), vocabulary: GoogleSheetPass.vocabulary, limits: limits, handler: pass)
                var sheet = pass.finish()
                let suspects = sheet.suspects
                if !suspects.isEmpty {
                    let counter = RepeatedCells(among: suspects)
                    _ = try readXML(
                        package.stream(part), vocabulary: RepeatedCells.vocabulary, limits: limits, handler: counter)
                    if counter.isFound { sheet.isUnclear = true }
                }
                return sheet
            }
        }

        var asked = places.asked
        for (entry, sheet) in zip(entries, sheets) { asked.add(sheet?.asked, on: entry) }
        if !asked.isAnywhere, sheets.contains(where: { $0?.hasFrozen == true }) {
            // a table, a chart, a sheet nothing leads to
            for part in try search.markup() where !seen.contains(part) {
                do {
                    if try GoogleAsked.mayAsk(package.stream(part)) { asked.isAnywhere = true }
                } catch let error as PartReadError {
                    if case .io = error { throw error }
                    asked.isAnywhere = true
                }
            }
        }
        var list = GoogleFixList(asked: asked)
        for (entry, sheet) in zip(entries, sheets) { list.add(sheet, of: entry) }
        guard isExport else {
            // the mark of Google is the formulas themselves
            return ContentProposal(
                fixes: list.fixes, leftovers: list.fixes.isEmpty ? [] : list.leftovers, notes: list.notes)
        }
        list.notes += places.notes
        list.leftovers += places.closed.map { list.leftover(.notSupported, .name($0)) }
        for other in try await PlaceScanner.load(from: package, context: context) {
            guard let facts = other.facts, facts.google.contains(where: { $0 != .chart && $1[.xlwsNoPrefix] != nil })
            else { continue }
            list.leftovers.append(list.leftover(.notSupported, .part(other.part)))
        }
        return ContentProposal(fixes: list.fixes, leftovers: list.leftovers, notes: list.notes)
    }
}

/// The cells some formula asks about with `ISFORMULA` or `FORMULATEXT`: a stand-in there must stay a formula.
struct GoogleAsked: Sendable {
    /// Some reference is not a plain one: any cell may be asked about.
    fileprivate(set) var isAnywhere = false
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
        let hasParameters = outline.calls.contains { $0.name == "LAMBDA" || $0.name == "LET" }
        for call in outline.calls where call.name == "ISFORMULA" || call.name == "FORMULATEXT" {
            // `x1` may be a parameter, and then it is not the cell X1
            guard isFixed, !hasParameters, call.arguments.count == 1, let argument = call.arguments.first,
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

    /// The name of either function anywhere in the part, also in a text: this only keeps a stand-in as it is.
    static func mayAsk(_ part: any ByteSource) throws -> Bool {
        let stream = XMLUTF8View(part)
        let names = ["isformula", "formulatext"].map { Array($0.utf8) }
        var matched = [0, 0]
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { return false }
            for byte in buffer[..<count] {
                let letter = byte | 0x20
                for index in names.indices {
                    let name = names[index]
                    // no name begins again inside of itself
                    matched[index] = letter == name[matched[index]] ? matched[index] + 1 : letter == name[0] ? 1 : 0
                    if matched[index] == name.count { return true }
                }
            }
        }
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
    private(set) var notes: [ContentNote] = []
    private(set) var namesStandIn = false

    mutating func add(_ name: NameTable.Definition, isExport: Bool) {
        if name.name.lowercased().hasSuffix("dummyfunction") { namesStandIn = true }
        // whose cell a reference of a name means depends on the cell that uses the name
        asked.add(name.body, isFixed: false)
        // `GET.CELL(6,…)` and the like answer with the formula of whatever cell the name is asked about
        if name.body.lowercased().contains("get.") { asked.isAnywhere = true }
        guard isExport else { return }
        let place = SensitiveText(value: name.name, sensitivity: .userName)
        switch Self.verdict(on: name.body) {
        case .closes: closed.append(place)
        case .opens(let found):
            notes += found.sorted().map {
                ContentNote(
                    kind: $0.kind, reason: $0.reason, place: .name(place),
                    formula: SensitiveText(value: name.body, sensitivity: .content))
            }
        }
    }

    /// A kind of note without its place.
    struct Remark: Hashable, Comparable {
        let kind: ContentNote.Kind
        let reason: ContentNote.Reason

        init(_ kind: ContentNote.Kind, _ reason: ContentNote.Reason) { (self.kind, self.reason) = (kind, reason) }

        init(_ notice: GoogleNotice) { (kind, reason) = notice.note }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.kind.rawValue, lhs.reason.rawValue) < (rhs.kind.rawValue, rhs.reason.rawValue)
        }
    }

    enum Verdict {
        case closes
        case opens(Set<Remark>)
    }

    /// Whether Excel would refuse the formula in a cell. `SORT` in a rule was seen to do the same (GSHEET-001); the
    /// other forms and places follow it.
    static func verdict(on formula: String) -> Verdict {
        // Excel calculates whole arrays in a rule and in a name, as it does in a group
        switch GoogleFormulaAdapter.answer(to: formula, saved: nil, isGroup: true) {
        case .impossible: return .closes
        case .change(let change):
            guard !change.closes else { return .closes }
            // `MINIFS` in a rule: the workbook opens, the rule does not work
            return .opens(Set(change.notices.map(Remark.init)).union([Remark(.formula, .outsideCells)]))
        case .unchanged(let notices):
            return keepsClosed(formula, notices) ? .closes : .opens(Set(notices.map(Remark.init)))
        }
    }

    /// Whether the diagnosis says that Excel does not open a workbook with this formula, though we leave it: its braces
    /// do not end, or it is too deep to be read.
    fileprivate static func keepsClosed(_ formula: String, _ notices: Set<GoogleNotice>) -> Bool {
        guard !notices.isEmpty else { return false }
        let verdict = GoogleForms.verdict(FormulaLexer.tokens(of: formula), Array(formula.utf8), isExport: true)
        return !verdict.marks.isDisjoint(with: .wontOpen)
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
        /// Of a group that gives up its formula: the saved values of its first cells.
        var values: [ContentValue] = []
    }

    /// The formulas one remark is about. A book may have it in every row, so not all are kept one by one.
    struct Noted: Sendable {
        static let limit = 1_000
        fileprivate(set) var listed: [(area: CellArea, count: Int, formula: String)] = []
        /// The others: around them, and how many.
        fileprivate(set) var more: (area: CellArea, count: Int)?

        fileprivate mutating func add(_ cells: [CellAddress], area: CellArea?, formula: String?) {
            guard let around = area ?? CellArea(around: cells) else { return }
            let count = area.map(\.cellCount) ?? cells.count
            if let formula, listed.count < Self.limit {
                listed.append((around, count, formula))
                return
            }
            let known = more ?? (around, 0)
            more = (known.area.union(around), known.count + count)
        }
    }

    /// In the order of the sheet.
    fileprivate(set) var found: [Found] = []
    fileprivate(set) var noted: [GooglePlaces.Remark: Noted] = [:]
    /// Of the rules and data validations, and of cells without an address.
    fileprivate(set) var elsewhere: Set<GooglePlaces.Remark> = []
    /// The other cells of frozen results, each with its saved value; no reason to list them one by one.
    fileprivate(set) var rest: [CellAddress] = []
    fileprivate(set) var impossible: [CellAddress] = []
    /// Excel does not accept the formula, and we cannot tell what it is or which cells it is for.
    fileprivate(set) var unfit: [CellAddress] = []
    fileprivate(set) var asked = GoogleAsked()
    /// A formula to change stands in a cell without a readable address or in one of two cells with the same address,
    /// some cell has two formulas, or there is something to change in a sheet with a cell in the wrong row.
    fileprivate(set) var isUnclear = false
    /// A rule or a data validation with a formula Excel does not accept.
    fileprivate(set) var hasClosedPlace = false
    /// Cells that come after one with a greater address: only among them may be the second one of an address.
    fileprivate(set) var late: Set<CellAddress> = []

    /// The late cells whose formula is to be changed.
    fileprivate var suspects: Set<CellAddress> {
        guard !late.isEmpty, !isUnclear else { return [] }
        return late.intersection(rest).union(found.flatMap { late.intersection($0.cells) })
    }

    fileprivate var hasFrozen: Bool {
        !rest.isEmpty
            || found.contains { $0.change.reasons.contains(.frozen) || $0.change.reasons.contains(.frozenError) }
    }
}

/// The rows of the list, sheet by sheet.
private struct GoogleFixList {
    let asked: GoogleAsked
    private(set) var fixes: [ContentFix] = []
    var leftovers: [ContentLeftover] = []
    var notes: [ContentNote] = []
    private var ordinals: [FixKind: Int] = [:]

    init(asked: GoogleAsked) { self.asked = asked }

    func leftover(_ reason: ContentLeftover.Reason, _ place: ContentPlace) -> ContentLeftover {
        // Excel may well open a sheet that we fail to read, or a group with a mark we do not understand
        let cause = reason == .unreadable ? "GSHEET-002.unreadableSheet" : "GSHEET-001.mayNotOpen"
        return ContentLeftover(cause: FindingCode(rawValue: cause), reason: reason, place: place)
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
        if let area = CellArea(around: sheet.impossible) {
            leftovers.append(
                leftover(.noSavedValue, .cells(sheet: key, name: name, range: area, count: sheet.impossible.count)))
        }
        if let area = CellArea(around: sheet.unfit) {
            leftovers.append(
                leftover(.unreadable, .cells(sheet: key, name: name, range: area, count: sheet.unfit.count)))
        }

        var rows: [(first: CellAddress, fix: ContentFix)] = []
        var noted = sheet.noted
        let kept = GooglePlaces.Remark(.frozenKept)
        let rest = sheet.rest.filter { !asked.contains($0, on: entry) }
        if rest.count < sheet.rest.count {
            noted[kept, default: .init()]
                .add(sheet.rest.filter { asked.contains($0, on: entry) }, area: nil, formula: nil)
        }
        if let first = rest.min(), let area = CellArea(around: rest) {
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
            if isFrozen, asked.contains(found.cell, on: entry) {
                noted[kept, default: .init()].add(found.cells, area: found.area, formula: found.before)
                continue
            }
            guard let area = found.area ?? CellArea(around: found.cells) else { continue }
            let count = found.area.map(\.cellCount) ?? found.cells.count
            rows.append(
                (
                    found.cell,
                    ContentFix(
                        id: next(Self.kind(of: found.change)),
                        place: .cells(sheet: key, name: name, range: area, count: count),
                        before: SensitiveText(value: found.before, sensitivity: .content),
                        after: found.after.map { SensitiveText(value: $0, sensitivity: .content) },
                        loss: Self.loss(found.change.loss), consequences: found.consequences, values: found.shown,
                        edits: found.edits(in: part))
                ))
        }
        // the only row out of order is that of the rest
        fixes += rows.sorted { $0.first < $1.first }.map(\.fix)

        for (remark, noted) in noted.sorted(by: { $0.key < $1.key }) {
            func note(_ area: CellArea, _ count: Int, _ formula: String?) -> ContentNote {
                ContentNote(
                    kind: remark.kind, reason: remark.reason,
                    place: .cells(sheet: key, name: name, range: area, count: count),
                    formula: formula.map { SensitiveText(value: $0, sensitivity: .content) })
            }
            notes += noted.listed.map { note($0.area, $0.count, $0.formula) }
            if let more = noted.more { notes.append(note(more.area, more.count, nil)) }
        }
        notes += sheet.elsewhere.sorted().map {
            ContentNote(kind: $0.kind, reason: $0.reason, place: .sheet(key, name: name))
        }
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
}

extension CellArea {
    fileprivate init?(around cells: [CellAddress]) {
        guard let first = cells.first else { return nil }
        self.init(firstRow: first.row, firstColumn: first.column, lastRow: first.row, lastColumn: first.column)
        for cell in cells.dropFirst() {
            self = union(
                CellArea(firstRow: cell.row, firstColumn: cell.column, lastRow: cell.row, lastColumn: cell.column))
        }
    }

    fileprivate func union(_ other: CellArea) -> CellArea {
        CellArea(
            firstRow: min(firstRow, other.firstRow), firstColumn: min(firstColumn, other.firstColumn),
            lastRow: max(lastRow, other.lastRow), lastColumn: max(lastColumn, other.lastColumn))
    }

    fileprivate var cellCount: Int { (lastRow - firstRow + 1) * (lastColumn - firstColumn + 1) }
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

    /// Of a value nothing of the formula stays.
    fileprivate var consequences: Set<ContentConsequence> {
        guard case .formula = change.result else { return [] }
        return change.consequences.union(area == nil && !change.isArray ? [] : [.fixedArea])
    }

    fileprivate var shown: [ContentValue] {
        switch change.result {
        case .formula: []
        case .savedError(let error): [.error(error)]
        case .savedValue: values.isEmpty ? [saved.flatMap(ContentValue.init)].compactMap(\.self) : values
        }
    }

    fileprivate func edits(in part: PartName) -> [ContentEdit] {
        switch change.result {
        case .formula(let text):
            [
                ContentEdit(
                    part: part, site: .cell(cell, .formula), change.isArray ? .setArrayFormula(text) : .setText(text))
            ]
        case .savedValue: cells.map { ContentEdit(part: part, site: .cell($0, .formula), .remove) }
        case .savedError:
            [
                ContentEdit(part: part, site: .cell(cell, .formula), .remove),
                ContentEdit(part: part, site: .cell(cell, .type), .setText("e")),
            ]
        }
    }
}

extension ContentValue {
    fileprivate init?(_ saved: GoogleSaved) {
        switch saved {
        case .number(let text): self = .number(text)
        case .text(let text): self = .text(SensitiveText(value: text, sensitivity: .content))
        case .boolean(let value): self = .boolean(value)
        case .error(let text): self = .error(text)
        }
    }
}

extension ContentEdit {
    fileprivate init(part: PartName, site: ContentSite, _ operation: ContentOperation) {
        self.init(part: part, site: site, operation: operation)
    }
}

// MARK: - the sheet

/// Whether one of a few addresses stands in the sheet twice: which of the two cells is meant nobody can tell.
private final class RepeatedCells: XMLEventHandler {
    private static let (cell, reference) = (XMLName(.spreadsheetML, "c"), XMLName(nil, "r"))
    static let vocabulary = XMLVocabulary([cell, reference])
    private static let (cellID, referenceID) = (vocabulary.id(of: cell), vocabulary.id(of: reference))

    private var left: Set<CellAddress>
    private let wanted: Set<CellAddress>
    private(set) var isFound = false

    init(among wanted: Set<CellAddress>) { (self.wanted, left) = (wanted, wanted) }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name == Self.cellID, let id = Self.referenceID, let found = element.cellAddress(id).value,
            let address = CellAddress(row: found.row, column: found.column), wanted.contains(address)
        else { return .proceed }
        if left.remove(address) == nil { isFound = true }
        return .proceed
    }
}

private final class GoogleSheetPass: XMLEventHandler {
    private static let (row, cell) = (XMLName(.spreadsheetML, "row"), XMLName(.spreadsheetML, "c"))
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let value = XMLName(.spreadsheetML, "v")
    private static let others =
        ["formula", "formula1", "formula2"].map { XMLName(.spreadsheetML, $0) } + [XMLName(.excel2006, "f")]
    private static let (reference, type, index, area) = (
        XMLName(nil, "r"), XMLName(nil, "t"), XMLName(nil, "si"), XMLName(nil, "ref")
    )
    static let vocabulary = XMLVocabulary([row, cell, formula, value, reference, type, index, area] + others)
    private static let (rowID, cellID, formulaID, valueID) = (
        vocabulary.id(of: row), vocabulary.id(of: cell), vocabulary.id(of: formula), vocabulary.id(of: value)
    )
    private static let marks = [area, index]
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
        let hasArea: Bool
        var cells: [CellAddress] = []
        var values = FirstValues()
        /// Every cell of the group has a value to keep.
        var isSaved = true
    }

    /// The values of the first cells of a group, row by row.
    private struct FirstValues {
        private var found: [(cell: CellAddress, value: ContentValue?)] = []

        mutating func add(_ cell: CellAddress, _ value: ContentValue?) {
            let index = found.firstIndex { cell < $0.cell } ?? found.count
            guard index < ContentFix.shownValues else { return }
            found.insert((cell, value), at: index)
            if found.count > ContentFix.shownValues { found.removeLast() }
        }

        /// Empty when one of them is not at hand.
        var all: [ContentValue] {
            let values = found.compactMap(\.value)
            return values.count == found.count ? values : []
        }
    }

    /// An array formula that is to give up its formula: every cell of it has to have a value first.
    private struct ArrayResult {
        let area: CellArea
        let found: GoogleSheet.Found
        var values = FirstValues()
        var count = 0
        var last: CellAddress?
        var isWhole = true
    }

    private let policy: GooglePolicy
    private let isExport: Bool
    private let isRepair: Bool
    private var sheet = GoogleSheet()
    private var arrays: [ArrayResult] = []
    /// By column: the array whose cells may still come.
    private var arrayColumns: [Int: Int] = [:]
    private var arrayCells = 0
    private var shared: [Shared] = []
    /// By `si`: the last one, a later group may take the number of an earlier one.
    private var open: [String: Int] = [:]
    private var edits = 0

    private var address: CellAddress?
    private var row = 0
    /// `<row r="2"><c r="A1">`, `<c r="zz">`: the core looks for a cell in its row.
    private var hasStrayCell = false
    /// The greatest address so far.
    private var last: CellAddress?
    private var cellType: String?
    private var group = Group.none
    /// nil: the cell has no formula.
    private var text: String?
    private var saved: String?

    init(policy: GooglePolicy, isExport: Bool, isRepair: Bool) {
        self.policy = policy
        self.isExport = isExport
        self.isRepair = isRepair
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        func attribute(_ name: XMLName) -> String? {
            Self.vocabulary.id(of: name).flatMap { element.attribute($0) }
        }
        switch name {
        case Self.rowID:
            row = Self.vocabulary.id(of: Self.reference).flatMap { element.integer($0).value } ?? row + 1
        case Self.cellID:
            address = nil
            if let id = Self.vocabulary.id(of: Self.reference), let found = element.cellAddress(id).value {
                address = CellAddress(row: found.row, column: found.column)
            }
            if address.map({ $0.row != row }) ?? (attribute(Self.reference) != nil) { hasStrayCell = true }
            if let address, let last, address <= last { sheet.late.insert(address) } else { last = address ?? last }
            cellType = attribute(Self.type)
            (text, saved, group) = (nil, nil, .none)
        case Self.formulaID:
            if text != nil { sheet.isUnclear = true }
            text = ""
            switch attribute(Self.type) {
            // `<f ref="A1">`: a mark of a group without the group
            case nil, "normal": group = Self.marks.allSatisfy { attribute($0) == nil } ? .none : .array(nil)
            case "shared":
                group = .shared(attribute(Self.index) ?? "", hasArea: attribute(Self.area) != nil)
            // the reference of a data table has no text
            default:
                let isArray = attribute(Self.type) == "array"
                group = .array(isArray ? attribute(Self.area).flatMap(arrayArea) : nil)
            }
            return .collectText
        case Self.valueID where text != nil || array != nil: return .collectText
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
            guard isExport, !sheet.hasClosedPlace else { break }
            switch GooglePlaces.verdict(on: value) {
            case .closes: sheet.hasClosedPlace = true
            case .opens(let remarks): sheet.elsewhere.formUnion(remarks)
            }
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard name == Self.cellID else { return .proceed }
        if let text { finishCell(text) }
        // the first cell of an array is one of its cells
        if let address, let array { take(address, into: array) }
        address = nil
        return .proceed
    }

    /// The cells of an array, in whatever order its corners are written; nil: the cell with the formula is not the
    /// first of them, or `A:A`. Whose result such a formula is nobody can tell.
    private func arrayArea(_ text: String) -> CellArea? {
        guard let address, let area = KeepAreas.area(text), area.firstRow == address.row,
            area.firstColumn == address.column,
            text.split(separator: ":").allSatisfy({
                $0.utf8.contains { 0x30...0x39 ~= $0 } && $0.utf8.contains { $0 | 0x20 > 0x60 }
            })
        else { return nil }
        return area
    }

    /// The array that is waiting for the value of this cell.
    private var array: Int? {
        guard !arrays.isEmpty, let address, let index = arrayColumns[address.column],
            arrays[index].area.firstRow...arrays[index].area.lastRow ~= address.row
        else { return nil }
        return index
    }

    private func take(_ cell: CellAddress, into index: Int) {
        arrays[index].count += 1
        arrays[index].values.add(cell, savedValue.flatMap(ContentValue.init))
        // a text of the list of strings is a value too, only not at hand
        let isInOrder = arrays[index].last.map { $0 < cell } ?? true
        if saved == nil || cellType == "e" || cellType != "str" && saved?.isEmpty == true || !isInOrder {
            arrays[index].isWhole = false
        }
        arrays[index].last = cell
    }

    /// The formula goes, and what it has calculated stays in the cells: only when it is all there.
    private func wait(for found: GoogleSheet.Found, in area: CellArea) {
        arrayCells += area.cellCount
        // too much to be a result of Google: no answer rather than half of one
        guard arrayCells <= ContentEdit.maximumCount else { return refuse(found) }
        for column in area.firstColumn...area.lastColumn { arrayColumns[column] = arrays.count }
        arrays.append(ArrayResult(area: area, found: found))
    }

    private func refuse(_ found: GoogleSheet.Found) {
        if found.change.closes { sheet.impossible.append(found.cell) }
    }

    private func finishCell(_ formula: String) {
        let value = savedValue
        switch group {
        case .shared(let number, let hasArea) where formula.isEmpty || hasArea || open[number] == nil:
            if !formula.isEmpty {
                open[number] = shared.count
                shared.append(Shared(cell: address, formula: formula, saved: value, hasArea: hasArea))
                sheet.asked.add(formula, isFixed: false)
            }
            // a cell without its group has no formula anyone knows
            guard let index = open[number] else { return }
            if let address {
                shared[index].cells.append(address)
                shared[index].values.add(address, value.flatMap(ContentValue.init))
            } else {
                sheet.isUnclear = true
            }
            switch value {
            case .number, .text, .boolean: break
            case .error, nil: shared[index].isSaved = false
            }
        case .none, .array, .shared:
            guard !formula.isEmpty else { return }
            // it stays in the group, so the formula of the group cannot go
            if case .shared(let number, _) = group, let index = open[number] { shared[index].isSaved = false }
            var area: CellArea?
            var (isGroup, isFit) = (true, false)
            switch group {
            case .none: (isGroup, isFit) = (false, true)
            case .array(let found): (area, isFit) = (found, found != nil)
            // the text of a cell in a group that has another one: the core does not change it
            case .shared: break
            }
            sheet.asked.add(formula, isFixed: true)
            judge(formula, value, at: address, isGroup: isGroup, isFit: isFit, area: area)
        }
    }

    /// - Parameter isFit: the group is written as it should be: the cells of an array, the area of a shared formula.
    private func judge(
        _ formula: String, _ value: GoogleSaved?, at address: CellAddress?, isGroup: Bool, isFit: Bool,
        area: CellArea? = nil, cells: [CellAddress]? = nil, isSaved: Bool = true, values: [ContentValue] = []
    ) {
        guard isExport || formula.contains("DUMMYFUNCTION"), edits <= ContentEdit.maximumCount else { return }
        if !isExport, GoogleFrozenFormula(formula) == nil {
            // the mark of Google in a form we do not know
            if formula.contains("__xludf.DUMMYFUNCTION") {
                note([.unknownFrozen], formula, cells ?? [address].compactMap(\.self), area)
            }
            return
        }
        var answer = GoogleFormulaAdapter.answer(
            to: formula, saved: value, isGroup: isGroup, isShared: isGroup && cells != nil, policy: policy)
        // the workbook opens with it, so the repair has nothing to say of it
        if isRepair, case .change(let change) = answer, !change.closes { answer = .unchanged(change.notices) }
        var isUnfit = false
        switch answer {
        case .unchanged(let notices): isUnfit = isExport && GooglePlaces.keepsClosed(formula, notices)
        case .change(let change) where !isFit:
            isUnfit = change.closes
            answer = .unchanged(change.notices.union([.unreadable]))
        default: break
        }
        if isUnfit, let address {
            sheet.unfit.append(address)
            return
        }
        if case .unchanged(let notices) = answer, !isUnfit {
            note(notices, formula, cells ?? [address].compactMap(\.self), area)
            return
        }
        guard let address else {
            sheet.isUnclear = true
            return
        }
        if let cells {
            // the ranges of the other cells may differ in size from those of the first one: `{$A$1:A1;B1}`
            if cells.count > 1, case .change(let change) = answer, change.reasons.contains(.braces) {
                answer = .change(.init(result: .savedValue, loss: .formula, reasons: [.noEquivalent], closes: true))
            }
            if case .change(let change) = answer, change.result == .savedValue, !isSaved {
                answer = change.closes ? .impossible : .unchanged([])
            }
        }
        switch answer {
        case .unchanged(let notices): note(notices, formula, cells ?? [address], area)
        case .impossible: sheet.impossible.append(address)
        case .change(let change):
            if change.reasons == [.frozenRest] {
                sheet.rest.append(address)
                edits += 1
                return
            }
            let found = GoogleSheet.Found(
                cell: address, cells: cells ?? [address], area: area, formula: formula, saved: value, change: change,
                values: values)
            if let area, change.result == .savedValue, area.cellCount > 1 { return wait(for: found, in: area) }
            sheet.found.append(found)
            // of a value nothing of the formula stays
            if case .formula = change.result { note(change.notices, formula, found.cells, area) }
            edits += change.result == .savedValue ? found.cells.count : 2
        }
    }

    private func note(_ notices: Set<GoogleNotice>, _ formula: String, _ cells: [CellAddress], _ area: CellArea?) {
        for notice in notices {
            let remark = GooglePlaces.Remark(notice)
            if cells.isEmpty, area == nil {
                sheet.elsewhere.insert(remark)
                continue
            }
            let frozen = remark.kind == .frozenFormula ? GoogleFrozenFormula(formula) : nil
            // the other cells of a frozen result: one row for all of them, as in the list of changes
            let text = frozen?.isRest == true ? nil : frozen?.source ?? formula
            sheet.noted[remark, default: .init()].add(cells, area: area, formula: text)
        }
    }

    /// A shared string is not looked up: Google and Excel write the text of a formula into the cell itself.
    private var savedValue: GoogleSaved? {
        guard let saved else { return nil }
        // `<v/>` and `x` are no numbers
        let word = saved.filter { !" \t\r\n".contains($0) }
        return switch cellType {
        case nil, "n": Double(word).flatMap { $0.isFinite ? .number(saved) : nil }
        case "str": .text(saved)
        case "b": ["0", "1", "false", "true"].contains(word) ? .boolean(word == "1" || word == "true") : nil
        case "e": .error(saved)
        default: nil
        }
    }

    func finish() -> GoogleSheet {
        for group in shared {
            judge(
                group.formula, group.saved, at: group.cell, isGroup: true, isFit: group.hasArea, cells: group.cells,
                isSaved: group.isSaved,
                values: group.values.all)
        }
        for array in arrays {
            guard array.isWhole, array.count == array.area.cellCount else {
                refuse(array.found)
                continue
            }
            var found = array.found
            found.values = array.values.all
            sheet.found.append(found)
        }
        sheet.found.sort { $0.cell < $1.cell }
        if hasStrayCell, !sheet.found.isEmpty || !sheet.rest.isEmpty { sheet.isUnclear = true }
        return sheet
    }
}
