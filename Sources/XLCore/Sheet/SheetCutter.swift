import XLPackage

/// The byte patches of one sheet and what they remove.
package struct SheetCut: Sendable {
    package let patches: SplicePatchList
    package let tally: SheetTally
    /// RANGE-003; all zero if the edit has no `formats`.
    package let formats: FormatTally
}

package enum SheetCutError: Error, Sendable, Equatable {
    /// The part cannot be read or edited, whatever the rule.
    case splice(SpliceError)
    /// The boundary of the data, or what the rule removed, is not what the plan says (ADR-0012, item 2).
    case countsDiffer
    /// Markup whose cells, rows or columns cannot be told for sure: nothing is cut.
    /// Also a link number that has to change and cannot: outside `FormulaPlaces`, in a closed place, or spelled with
    /// references (ADR-0013). Changing the others would lead one formula to two books.
    case unexpectedMarkup
    /// More than `SplicePatchList` holds.
    case tooManyPatches
    /// More rules of conditional formatting, or more text of them, than one sheet may have (ADR-0012, item 2).
    case tooManyRules
    /// The edit contradicts itself, lacks the basis its rules need, or names an element the sheet does not have.
    case invalidEdit
}

/// Applies the rule of a `SheetEdit` to a worksheet (design 3.2, sections 2.3 and 2.4; ADR-0012, items 1 and 2).
///
/// One pass: SAX2 decides, `XMLTagLexer` gives the byte offsets, and both must agree. The plan's counts, and the
/// boundary of the data, are checked against the sheet. `PatchedSource` then serves the bytes with the patches.
package enum SheetCutter {
    /// Counts for the plan, without patches: RANGE-001 alone, RANGE-002 alone and both, in one reading.
    /// `input` nil: RANGE-002 is not looked at.
    ///
    /// Throws `tooManyPatches` when one of the three would need more than `patchLimit`, the limit of `locate`: the
    /// user may still choose any of them.
    package static func count(
        basis: SheetBasis, input: [CellArea]?, in source: some ByteSource, limits: ReadLimits,
        patchLimit: Int = SplicePatchList.defaultLimit
    ) throws(SheetCutError) -> SheetTally {
        let pass = SheetCutPass(basis: basis, input: input)
        try run(pass, over: source, limits: limits)
        let tally = try pass.finish().tally
        guard tally.patches.largest <= patchLimit else { throw .tooManyPatches }
        return tally
    }

    /// The patches of `edit`; throws `countsDiffer` when they are not exactly what the plan expects.
    package static func locate(
        _ edit: SheetEdit, in source: some ByteSource, limits: ReadLimits,
        patchLimit: Int = SplicePatchList.defaultLimit
    ) throws(SheetCutError) -> SheetCut {
        guard edit.basis != nil || (edit.cells == nil && edit.lines == nil),
            edit.elements.allSatisfy({ $0.expectedMatches >= 0 })
        else { throw .invalidEdit }
        if let cells = edit.cells, let basis = edit.basis,
            cells.clearsSheetWithoutData != (basis.boundary.maxRow == 0)
        {
            throw .invalidEdit  // a sheet without data is cleared only by the operation the user confirms for it
        }
        let isRuled = edit.cells != nil || edit.lines != nil
        let pass = SheetCutPass(
            basis: isRuled ? edit.basis : nil, input: edit.lines?.input, elements: edit.elements.map(\.spliceEdit),
            cutsCells: edit.cells != nil, cutsLines: edit.lines != nil, formats: edit.formats, numbers: edit.numbers,
            patchLimit: patchLimit)
        try run(pass, over: source, limits: limits)
        let cut = try pass.finish()
        if let cells = edit.cells, cells.expected != cut.tally.cellCounts { throw .countsDiffer }
        if let lines = edit.lines, lines.expected != cut.tally.lineCounts { throw .countsDiffer }
        return cut
    }

    private static func run(
        _ pass: SheetCutPass, over source: some ByteSource, limits: ReadLimits
    ) throws(SheetCutError) {
        if let failure = pass.failure { throw failure }  // the edit itself
        if let scanner = pass.scanner { return try walk(pass, over: ScannedSource(source, scanner), limits: limits) }
        try walk(pass, over: source, limits: limits)
    }

    private static func walk(
        _ pass: SheetCutPass, over source: some ByteSource, limits: ReadLimits
    ) throws(SheetCutError) {
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                pass, over: source, vocabulary: pass.vocabulary, tracked: pass.tracked, detailed: pass.detailed,
                limits: limits)
        } catch {
            throw pass.failure ?? .splice(error)
        }
    }
}

// MARK: - names

/// The names as SAX2 reports them, looked up once per pass.
private struct CutIDs {
    /// What a sheet has millions of comes first.
    static let elements = [
        "c", "v", "f", "row", "is", "worksheet", "sheetData", "sheetFormatPr", "cols", "col", "dimension", "pageSetup",
    ].map { XMLName(.spreadsheetML, $0) }
    static let attributes = [
        "r", "s", "t", "cm", "vm", "customFormat", "ref", "min", "max", "style", "zeroHeight", "thickTop",
        "thickBottom", "ht", "customHeight",
    ].map { XMLName(nil, $0) }

    let cell, value, formula, row, inlineString, worksheet, sheetData, formatDefaults, columns, column: XMLNameID?
    let dimension, pageSetup: XMLNameID?
    let r, s, t, cm, vm, customFormat, ref, min, max, style, height, customHeight: XMLNameID?
    let rowDefaults: [XMLNameID?]
    let relationship: XMLNameID?

    init(_ vocabulary: XMLVocabulary) {
        func element(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(.spreadsheetML, name)) }
        func attribute(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(nil, name)) }
        cell = element("c")
        value = element("v")
        formula = element("f")
        row = element("row")
        inlineString = element("is")
        worksheet = element("worksheet")
        sheetData = element("sheetData")
        formatDefaults = element("sheetFormatPr")
        columns = element("cols")
        column = element("col")
        dimension = element("dimension")
        pageSetup = element("pageSetup")
        r = attribute("r")
        s = attribute("s")
        t = attribute("t")
        cm = attribute("cm")
        vm = attribute("vm")
        customFormat = attribute("customFormat")
        ref = attribute("ref")
        min = attribute("min")
        max = attribute("max")
        style = attribute("style")
        height = attribute("ht")
        customHeight = attribute("customHeight")
        rowDefaults = ["zeroHeight", "thickTop", "thickBottom", "customHeight"].map(attribute)
        relationship = vocabulary.id(of: XMLName(.officeRelationships, "id"))
    }
}

extension XMLStartElement {
    fileprivate func text(_ name: XMLNameID?) -> String? { name.flatMap { attribute($0) } }
    fileprivate func has(_ name: XMLNameID?) -> Bool { name.map { hasAttribute($0) } ?? false }
    fileprivate func number(_ name: XMLNameID?) -> XMLAttributeValueOf<Int> { name.map { integer($0) } ?? .absent }

    /// 0 without the attribute, `unreadable` if it is no number.
    fileprivate func styleIndex(_ name: XMLNameID?) -> Int {
        switch number(name) {
        case .absent: 0
        case .invalid: StyleClasses.unreadable
        case .value(let index): index
        }
    }
}

// MARK: - the bytes of a tag

/// Attributes of a start tag as written, namespace declarations included. SAX2 has accepted the tag already.
enum RawTag {
    typealias Name = Slice<UnsafeBufferPointer<UInt8>>

    static let equals = UInt8(ascii: "=")

    /// False: the bytes are not what a start tag looks like.
    static func forEachAttribute(_ tag: UnsafeBufferPointer<UInt8>, _ body: (Name, Name) -> Void) -> Bool {
        var index = 1
        func skipSpace() { while index < tag.count, isSpace(tag[index]) { index += 1 } }
        func isEnd(_ byte: UInt8) -> Bool { byte == UInt8(ascii: ">") || byte == UInt8(ascii: "/") }
        while index < tag.count, !isSpace(tag[index]), !isEnd(tag[index]) { index += 1 }
        while true {
            skipSpace()
            guard index < tag.count else { return false }
            if isEnd(tag[index]) { return true }
            let nameStart = index
            while index < tag.count, !isSpace(tag[index]), tag[index] != equals { index += 1 }
            let name = tag[nameStart..<index]
            skipSpace()
            guard index < tag.count, tag[index] == equals else { return false }
            index += 1
            skipSpace()
            guard index < tag.count, tag[index] == UInt8(ascii: "\"") || tag[index] == UInt8(ascii: "'") else {
                return false
            }
            let quote = tag[index]
            let valueStart = index + 1
            index = valueStart
            while index < tag.count, tag[index] != quote { index += 1 }
            guard index < tag.count else { return false }
            body(name, tag[valueStart..<index])
            index += 1
        }
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    static func `is`(_ name: Name, _ text: StaticString) -> Bool {
        name.elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
    }

    /// The prefix a declaration `xmlns:prefix` binds; nil: another attribute.
    static func declaredPrefix(_ name: Name) -> Name? {
        let start: StaticString = "xmlns:"
        guard name.count > start.utf8CodeUnitCount, isPrefix(start, of: name) else { return nil }
        return name.dropFirst(start.utf8CodeUnitCount)
    }

    /// `xmlns` or `xmlns:prefix`.
    static func declaresNamespace(_ name: Name) -> Bool { `is`(name, "xmlns") || declaredPrefix(name) != nil }

    private static func isPrefix(_ text: StaticString, of name: Name) -> Bool {
        name.starts(with: UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
    }
}

// MARK: - numbers of links

/// `SheetEdit.numbers`: finds the new digits of a sheet, as `FormulaPartCutter` does it for the other parts. The pass
/// decides what becomes of them.
///
/// A number of the plan that no place takes is an error, but for two: the text of a cell is no formula, and what the
/// plan removes is only counted. `SheetScanner` counts by the same rules.
private final class LinkDigits {
    struct Change {
        let range: Range<Int64>
        let new: [UInt8]
    }

    let scanner: NumberScanner
    private let moves: [UInt32: UInt32]
    private let expected: Int
    private let places: FormulaPlaces.Lookup
    /// `v` and `is`: the texts of a cell.
    private let cellTexts: [XMLNameID?]

    private(set) var count = 0
    /// The depth of the formula, and of the text of a cell, that is open.
    private var formulaDepth: Int?
    private var cellTextDepth: Int?
    private var text = ""
    private var holds = false

    /// nil: the moves contradict themselves.
    init?(_ numbers: LinkNumbers, _ vocabulary: XMLVocabulary, _ ids: CutIDs) {
        guard let moves = LinkMoves(numbers) else { return nil }
        self.moves = moves.table
        expected = moves.expected
        scanner = moves.scanner()
        places = FormulaPlaces.Lookup(vocabulary)
        cellTexts = [ids.value, ids.inlineString]
    }

    var isComplete: Bool { count == expected }

    /// The text of the formula that is open.
    func take(_ value: String) { if formulaDepth != nil { text = value } }

    /// False: a number before `offset` stands where it cannot change.
    func settle(upTo offset: Int64, isRemoved: Bool) -> Bool {
        !scanner.discard(upTo: offset) || isRemoved || cellTextDepth != nil
    }

    /// After everything else has seen the element. True: its text is wanted.
    func start(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow, isHeld: Bool,
        isRemoved: Bool, _ body: (Change?) -> Void
    ) -> Bool {
        guard formulaDepth == nil, let name = element.name else { return false }
        var values: [(text: String, range: Range<Int64>)] = []
        // a closed place is left to `settle`
        for place in places.attributes(of: name) where place.access == .edited {
            guard let value = element.attribute(place.name), RawFormula.mayHoldNumber(value) else { continue }
            // nil fails the walk
            guard let span = window.attribute(place.name, of: element, tag) else { return false }
            values.append((value, span.value))
        }
        for value in values.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            read(value.text, at: value.range, in: .attribute, window, isRemoved, body)
        }
        if element.depth == 4, cellTextDepth == nil, cellTexts.contains(name) { cellTextDepth = element.depth }
        guard places.isText(name) else { return false }
        formulaDepth = element.depth
        text = ""
        holds = !isHeld
        if holds { window.hold(from: tag.start) }
        return true
    }

    /// Before anything else sees the end of the element.
    func end(_ element: XMLElementSpan, _ window: XMLTagWindow, isRemoved: Bool, _ body: (Change?) -> Void) {
        if formulaDepth == element.depth {
            formulaDepth = nil
            read(text, at: element.content, in: .content, window, isRemoved, body)
            if holds { window.release() }
        }
        if !settle(upTo: element.end, isRemoved: isRemoved) { body(nil) }
        if cellTextDepth == element.depth { cellTextDepth = nil }
    }

    /// The text of one place, whose bytes are at `range`. `body(nil)`: a number that cannot change.
    private func read(
        _ text: String, at range: Range<Int64>, in place: RawFormula.Place, _ window: XMLTagWindow,
        _ isRemoved: Bool, _ body: (Change?) -> Void
    ) {
        if !settle(upTo: range.lowerBound, isRemoved: isRemoved) { return body(nil) }
        scanner.discard(upTo: range.upperBound)
        let numbers = BracketNumber.all(in: text).filter { moves[$0.number] != nil && $0.meaning != .text }
        guard !numbers.isEmpty else { return }
        if isRemoved {
            count += numbers.count { $0.meaning == .link }
            return
        }
        guard let raw = window.bytes(range) else { return }
        let formula = RawFormula(raw, at: range.lowerBound, in: place, text: text)
        for number in numbers {
            guard number.meaning == .link, let digits = formula.digits(number.range), let new = moves[number.number]
            else { return body(nil) }
            count += 1
            body(Change(range: digits, new: Array(String(new).utf8)))
        }
    }
}

// MARK: - the pass

/// The handler of the one reading. An element is taken for a row, a cell or a column only on its exact path, as in
/// `SheetScanner`; whatever stands elsewhere is content or a refusal, never an empty cell.
final class SheetCutPass: XMLTagHandler {
    static let tracked = ["c", "row", "cols", "col"].map { XMLName(.spreadsheetML, $0) }
    static let detailed = ["row", "col", "dimension", "pageSetup"].map { XMLName(.spreadsheetML, $0) }

    let vocabulary: XMLVocabulary
    /// Those names, and the ones of `formats` if there are any: a sheet has millions of tags to compare.
    let tracked: [XMLName]
    let detailed: [XMLName]
    private(set) var failure: SheetCutError?

    private let ids: CutIDs
    private let basis: SheetBasis?
    private let classes: StyleClasses
    private let maxRow: Int
    private let maxColumn: Int
    private let countsLines: Bool
    private let cutsCells: Bool
    private let cutsLines: Bool
    private var patches: SplicePatchList
    private var tally = SheetTally()

    // protected areas that reach past the data, by first row
    private var areas: [KeepArea]
    private var nextArea = 0
    private var input: [CellArea]
    private var nextInput = 0
    private var cellCover = AreaCover(count: 0)
    private var lineCover = AreaCover(count: 1)
    private var inputCover = AreaCover(count: 1)
    /// The merges of more than one row, by first row.
    private var merged: [CellArea]
    private var nextMerged = 0
    private var mergedCover = AreaCover(count: 0)
    /// By column, for `col`: the code of the area that touches it.
    private var columnCodes: [UInt8?] = []
    private var inputColumns: [Bool] = []

    // cuts by selector
    private struct ElementCut {
        let ids: [String]
        let attribute: XMLNameID?  // nil: the whole element
        let expected: Int
        var found = 0
    }
    private var elementCuts: [ElementCut] = []
    private var openCuts: [(edit: Int, depth: Int)] = []

    /// RANGE-003; nil without it.
    private var formats: FormatBlockCutter?

    /// LINK-001; nil without it.
    private var links: LinkDigits?
    var scanner: NumberScanner? { links?.scanner }
    /// The window holds the open row, cell or `cols`.
    private var isHeld = false

    // the frame of the sheet
    private enum Place { case outside, columns, data }
    private var place = Place.outside
    private var sawData = false
    private var sawColumns = false
    private var sawDefaults = false
    private var dimension: (text: String, value: Range<Int64>)?
    private var sawDimension = false
    private var keepsBareRows = false
    /// `sheetFormatPr/@customHeight`: Excel gives a row without cells the height of the sheet and measures one with a
    /// cell, so a row must not lose its last cell (RANGE-001, 2.3a).
    private var sheetSetsHeight = false
    private var defaultWidth: [UInt8]?
    /// The names `x14ac:dyDescent` has with the prefixes the root binds to its namespace ([MS-XLSX] 2.3.2).
    private var descentNames: [[UInt8]] = []
    private var defaultDescent: [UInt8]?

    // columns
    private struct Column {
        enum Fate { case stays, losesStyle, goes }
        var fate: Fate
        let style: Range<Int64>?
        var range: Range<Int64> = 0..<0
    }
    private var columns: [Column] = []  // of the open `cols`
    private var columnsHaveText = false
    private var columnRanges: [ClosedRange<Int>] = []
    /// `cellXfs` index by column.
    private var columnStyles = [Int](repeating: 0, count: XMLCellAddress.maxColumn + 1)
    /// Every style a cell without a row style can show.
    private var fallbacks: [Int] = []
    /// By style of a row: the first fallback that looks different.
    private var differing: [Int: Int?] = [:]
    /// The one font behind every place of a row; nil: they differ or are unknown.
    private var fallbackFont: StyleFont?

    // the open row
    private var row = 0
    private var column = 0
    private var rowStyle: Int?
    private var fonts: RowFonts
    private var basePlaces: BaseFontPlaces
    private var heightIsFixed = false
    private var isStripped = false
    private var styleCuts: [Range<Int64>] = []
    private var rowStays = false
    private var rowHasCells = false
    private var rowKeepsCell = false
    /// Of a row that must not lose its last cell: the one that stays if none else does.
    private var spare: SpareCell?
    /// Of the cells that go the first with the largest size of the base font.
    private var baseCell: SpareCell?
    private var baseCellRank: BaseFontPlaces.Rank = 0
    private var rowHasContent = false
    /// Without `r` a row or a cell stands next to the one before it, and moves when that one goes.
    private var rowIsUnnumbered = false
    private var cellIsUnnumbered = false
    private var lastCellGoes = false
    private var lastRowGoes = Goes()
    /// Where the last child of the row (or of `cols`) ended.
    private var childEnd: Int64 = 0
    private var cellCuts: [Range<Int64>] = []
    private var cutCells: Int64 = 0
    /// The runs of those cells without anything between them, and where they start and end.
    private var cutRuns = 0
    private var runsStart: Int64 = 0
    private var runsEnd: Int64 = -1
    private var cutBytes: Int64 = 0
    private var firstCutColumn = 0
    private var lastCutColumn = 0

    /// What goes with each choice.
    private struct Goes {
        var withCells = false
        var alone = false
        var together = false
    }

    private struct SpareCell {
        let range: Range<Int64>
        let column: Int
        let style: Int
        let holds: Bool
        let rank: Int64
    }

    // the patches each choice would need
    private var cellPatches = PatchCounter()
    private var linePatches = PatchCounter()
    private var joinedPatches = PatchCounter()

    // the open cell
    private var inCell = false
    private var cellStyle = 0
    private var cellIsPlain = false
    private var cellHasContent = false
    /// Its depth: markup that is not on the path row/c.
    private var strangeDepth: Int?

    // what is found
    private var contentRow = 0
    private var contentColumn = 0
    private var used: CellArea?
    private var keptCodes = [Int64](repeating: 0, count: KeptReason.allCases.count)
    private var keptCellStyles = KeptStyleCounter()
    private var keptRowCodes = [Int64](repeating: 0, count: KeptReason.allCases.count)
    private var keptRowStyles = KeptStyleCounter()
    private var keptColumnCodes = [Int64](repeating: 0, count: KeptReason.allCases.count)
    private var keptColumnStyles = KeptStyleCounter()

    /// Without `basis` only `elements`, `formats` and `numbers` are applied: rows, cells and columns are not judged.
    init(
        basis: SheetBasis?, input: [CellArea]?, elements: [SpliceEdit] = [], cutsCells: Bool = false,
        cutsLines: Bool = false, formats: [FormatBlockEdit] = [], numbers: LinkNumbers? = nil,
        patchLimit: Int = SplicePatchList.defaultLimit
    ) {
        patches = SplicePatchList(limit: patchLimit)
        var names = CutIDs.elements + CutIDs.attributes + [XMLName(.officeRelationships, "id")]
        for case .attribute(let name) in elements.map(\.removal) where !names.contains(name) { names.append(name) }
        if !formats.isEmpty { names += FormatBlockCutter.names.filter { !names.contains($0) } }
        if numbers != nil { names += FormulaPlaces.names.filter { !names.contains($0) } }
        tracked =
            Self.tracked + (formats.isEmpty ? [] : [FormatBlockCutter.block, FormatBlockCutter.rule])
            + (numbers == nil ? [] : FormulaPlaces.texts)
        detailed =
            Self.detailed + (formats.isEmpty ? [] : [FormatBlockCutter.block])
            + (numbers == nil ? [] : FormulaPlaces.elementsWithAttributes)
        let vocabulary = XMLVocabulary(names)
        self.vocabulary = vocabulary
        ids = CutIDs(vocabulary)
        self.basis = basis
        self.cutsCells = cutsCells
        self.cutsLines = cutsLines
        countsLines = input != nil
        classes = StyleClasses(basis?.styleClasses ?? [])
        fonts = RowFonts(basis?.fonts ?? [])
        basePlaces = BaseFontPlaces(basis?.fonts ?? [])
        let maxRow = basis?.boundary.maxRow ?? 0
        let maxColumn = basis?.boundary.maxColumn ?? 0
        self.maxRow = maxRow
        self.maxColumn = maxColumn
        // an area inside the data protects nothing the rules could take
        func reachesOut(_ area: CellArea) -> Bool { area.lastRow > maxRow || area.lastColumn > maxColumn }
        // a decoded plan may come unsorted
        areas = (basis?.keep ?? []).map { KeepArea(area: Self.normal($0.area), reason: $0.reason) }
            .filter { reachesOut($0.area) }.sorted()
        merged = (basis?.merged ?? []).map(Self.normal).sorted()
        self.input = (input ?? []).map(Self.normal).filter(reachesOut).sorted()
        elementCuts = elements.map { edit in
            let wanted: [String] = if case .pageSetup(let ids) = edit.selector { ids } else { [] }
            let attribute: XMLNameID? =
                if case .attribute(let name) = edit.removal { vocabulary.id(of: name) } else { nil }
            return ElementCut(ids: wanted, attribute: attribute, expected: edit.expectedMatches)
        }
        tally.elementBytes = [Int64](repeating: 0, count: elements.count)
        if basis != nil { cellCover = AreaCover(count: XMLCellAddress.maxColumn + 1) }
        if !merged.isEmpty { mergedCover = AreaCover(count: XMLCellAddress.maxColumn + 1) }
        if countsLines { coverColumns() }
        if !formats.isEmpty {
            self.formats = FormatBlockCutter(formats, vocabulary: vocabulary)
            if self.formats == nil { failure = .invalidEdit }
        }
        if let numbers {
            links = LinkDigits(numbers, vocabulary, ids)
            if links == nil { failure = .invalidEdit }
        }
    }

    private static func normal(_ area: CellArea) -> CellArea {
        CellArea(
            firstRow: min(area.firstRow, area.lastRow), firstColumn: min(area.firstColumn, area.lastColumn),
            lastRow: max(area.firstRow, area.lastRow), lastColumn: max(area.firstColumn, area.lastColumn))
    }

    /// Its columns within the sheet; nil: none.
    private static func columns(of area: CellArea) -> ClosedRange<Int>? {
        let first = max(area.firstColumn, 1)
        let last = min(area.lastColumn, XMLCellAddress.maxColumn)
        return first <= last ? first...last : nil
    }

    private func coverColumns() {
        columnCodes = [UInt8?](repeating: nil, count: XMLCellAddress.maxColumn + 1)
        inputColumns = [Bool](repeating: false, count: XMLCellAddress.maxColumn + 1)
        var free = FreeColumns(count: columnCodes.count)
        for area in areas where area.area.lastColumn > maxColumn {
            let code = Self.code(area.reason)
            free.take(Self.columns(of: area.area) ?? 0...0) { columnCodes[$0] = code }
        }
        free = FreeColumns(count: inputColumns.count)
        for area in input where area.lastColumn > maxColumn {
            free.take(Self.columns(of: area) ?? 0...0) { inputColumns[$0] = true }
        }
    }

    private static let reasonCodes = Dictionary(
        uniqueKeysWithValues: KeptReason.allCases.enumerated().map { ($1, UInt8($0)) })
    private static func code(_ reason: KeptReason) -> UInt8 { reasonCodes[reason] ?? 0 }
    private static let otherMarkup = Int(code(.otherMarkup))
    private static let rowHeight = Int(code(.rowHeight))

    // MARK: result

    /// Call once, after the walk.
    func finish() throws(SheetCutError) -> SheetCut {
        if let failure { throw failure }
        for (index, cut) in elementCuts.enumerated() where cut.found != cut.expected {
            throw .splice(.matchCount(edit: index, expected: cut.expected, found: cut.found))
        }
        if let basis {
            guard basis.boundary == DataBoundary(maxRow: contentRow, maxColumn: contentColumn) else {
                throw .countsDiffer
            }
            tally.usedArea = used
            tally.keptCells = kept(keptCodes, keptCellStyles, tally.keptCells)
            tally.keptRows = kept(keptRowCodes, keptRowStyles, tally.keptRows)
            tally.keptColumns = kept(keptColumnCodes, keptColumnStyles, tally.keptColumns)
            tally.patches.cells = cellPatches.count
            if countsLines {
                tally.patches.lines = linePatches.count
                tally.patches.together = joinedPatches.count
            }
            if tally.cells > 0, let dimension {
                let area = used.map(Self.reference) ?? "A1"
                if area != dimension.text {
                    tally.patches.cells += 1
                    if countsLines { tally.patches.together += 1 }
                    if cutsCells { add(.value, dimension.value, replacement: Array(area.utf8)) }
                }
            }
        }
        if let error = formats?.finish() { throw error }
        if let links {
            // after the last tag there is no content
            guard links.isComplete else { throw .countsDiffer }
            tally.linkNumbers = links.count
        }
        if let failure { throw failure }
        return SheetCut(patches: patches, tally: tally, formats: formats?.tally ?? FormatTally())
    }

    private func kept(_ codes: [Int64], _ styles: KeptStyleCounter, _ rest: SheetTally.Kept) -> SheetTally.Kept {
        var kept = rest
        for (reason, count) in zip(KeptReason.allCases, codes) where count > 0 { kept.reasons[reason] = count }
        kept.styles = styles.styles
        return kept
    }

    private static func reference(_ area: CellArea) -> String {
        let first = letters(area.firstColumn) + String(area.firstRow)
        let last = letters(area.lastColumn) + String(area.lastRow)
        return first == last ? first : first + ":" + last
    }

    private static func letters(_ column: Int) -> String {
        var text = ""
        var rest = column
        while rest > 0 {
            text = String(UnicodeScalar(UInt8(ascii: "A") + UInt8((rest - 1) % 26))) + text
            rest = (rest - 1) / 26
        }
        return text
    }

    // MARK: helpers

    private func fail(_ error: SheetCutError) {
        if failure == nil { failure = error }
    }

    private func add(_ kind: SplicePatch.Kind, _ range: Range<Int64>, replacement: [UInt8] = []) {
        do throws(SplicePatchError) {
            try patches.add(SplicePatch(kind, range, replacement: replacement))
        } catch {
            switch error {
            case .overlap: fail(.splice(.overlap))
            case .malformed: fail(.splice(.desync))
            case .tooMany: fail(.tooManyPatches)
            }
        }
    }

    /// Only white space there; false also when the bytes are gone, and then the walk fails.
    private func isBlank(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        range.isEmpty || window.withBytes(range) { $0.allSatisfy(RawTag.isSpace) } ?? false
    }

    /// L2 reads the numbers of rows and columns, and the defaults, as they are written: with a character reference in
    /// such a tag (`s="&#51;"`) it could not check a copy.
    private func refuseReferences(_ tag: XMLTagSpan, _ window: XMLTagWindow) {
        if window.withBytes(tag.range, { $0.contains(UInt8(ascii: "&")) }) != false { fail(.unexpectedMarkup) }
    }

    /// It also takes no more than ten digits for a number of a row or a column.
    private func refuseLongNumbers(_ tag: XMLTagSpan, _ window: XMLTagWindow) {
        // shorter tags have no room for one
        guard tag.end - tag.start > Self.longNumberTag else { return }
        var isLong = false
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, value in
                guard value.count > 10, value.reduce(0, { $0 + ($1 == 0x20 ? 0 : 1) }) > 10 else { return }
                if RawTag.is(name, "r") || RawTag.is(name, "min") || RawTag.is(name, "max") { isLong = true }
                if RawTag.is(name, "s") || RawTag.is(name, "style") { isLong = true }
            }
        }
        if isRead != true || isLong { fail(.unexpectedMarkup) }
    }

    private static let longNumberTag = Int64("<row r=\"\"".utf8.count + 10)

    // MARK: events

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        if let links, !links.settle(upTo: tag.start, isRemoved: isRemoving) { fail(.unexpectedMarkup) }
        if !elementCuts.isEmpty, element.name == ids.pageSetup { select(element, tag, window) }
        if let formats, let error = formats.start(element, tag, window) { fail(error) }
        if basis != nil {
            switch place {
            case .data: startInData(element, tag, window)
            case .columns: startColumn(element, tag, window)
            case .outside: startOutside(element, tag, window)
            }
        }
        var wantsText = false
        if let links, failure == nil {
            wantsText = links.start(
                element, tag, window, isHeld: isHeld || formats?.holdsBytes == true, isRemoved: isRemoving, renumber)
        }
        return failure == nil ? (wantsText ? .collectText : .proceed) : .stop
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        links?.take(value)
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if let links { links.end(element, window, isRemoved: isRemoving, renumber) }
        while let open = openCuts.last, open.depth == element.depth {
            openCuts.removeLast()
            add(.element, element.range)
            tally.elementBytes[open.edit] += element.end - element.start
        }
        if let formats {
            if let error = formats.end(element, window) { fail(error) }
            if formats.hasPatches {
                for patch in formats.takePatches() { add(patch.kind, patch.range, replacement: patch.replacement) }
            }
        }
        switch place {
        case .data: endInData(element, window)
        case .columns:
            if element.depth == 2 { endColumn(element, window) }
            if element.depth == 1 { endColumns(element, window) }
        case .outside: break
        }
        return failure == nil ? .proceed : .stop
    }

    // MARK: numbers of links (ADR-0013)

    /// RANGE-003 or a cut by selector takes what is being read.
    private var isRemoving: Bool { formats?.isRemoving == true || !openCuts.isEmpty }

    private func renumber(_ change: LinkDigits.Change?) {
        guard let change else { return fail(.unexpectedMarkup) }
        tally.linkNumberGrowth += Int64(change.new.count) - (change.range.upperBound - change.range.lowerBound)
        if let formats, formats.isRewriting {
            formats.renumber(change.range, change.new)
        } else {
            add(.digits, change.range, replacement: change.new)
        }
    }

    private func hold(_ window: XMLTagWindow, from offset: Int64) {
        isHeld = true
        window.hold(from: offset)
    }

    private func release(_ window: XMLTagWindow) {
        isHeld = false
        window.release()
    }

    // MARK: cuts by selector (ADR-0010), as `XMLSplice` makes them

    private func select(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        guard let value = element.text(ids.relationship) else { return }
        for index in elementCuts.indices
        where elementCuts[index].ids.contains(where: { $0.utf8.elementsEqual(value.utf8) }) {
            if let attribute = elementCuts[index].attribute {
                guard element.hasAttribute(attribute) else { continue }
                // nil fails the walk
                guard let span = window.attribute(attribute, of: element, tag) else { return }
                add(.attribute, span.range)
                tally.elementBytes[index] += span.range.upperBound - span.range.lowerBound
            } else {
                guard tag.depth > 0 else { return fail(.splice(.overlap)) }
                openCuts.append((edit: index, depth: tag.depth))
            }
            elementCuts[index].found += 1
        }
    }

    // MARK: around the data

    private func startOutside(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        guard element.depth > 0 else {
            if element.name != ids.worksheet { fail(.unexpectedMarkup) }
            readPrefixes(tag, window)
            return
        }
        guard let name = element.name else { return }
        let isChild = element.depth == 1
        switch name {
        case ids.sheetData:
            guard isChild, !sawData else { return fail(.unexpectedMarkup) }
            sawData = true
            place = .data
            forgetDescentIfRedeclared(tag, window)
            endOfColumns()
        case ids.columns:
            guard isChild, !sawData else { return fail(.unexpectedMarkup) }
            sawColumns = true
            place = .columns
            columns.removeAll(keepingCapacity: true)
            columnsHaveText = false
            childEnd = tag.end
            if countsLines { hold(window, from: tag.start) }
        case ids.formatDefaults:
            // later than the schema puts it, it would come after the decisions that need it
            guard isChild, !sawDefaults, !sawColumns, !sawData else { return fail(.unexpectedMarkup) }
            sawDefaults = true
            readDefaults(element, tag, window)
        case ids.dimension:
            guard isChild else { return }
            guard !sawDimension else { return fail(.unexpectedMarkup) }
            sawDimension = true
            refuseReferences(tag, window)
            if let ref = ids.ref, let text = element.attribute(ref) {
                guard let span = window.attribute(ref, of: element, tag) else { return }
                dimension = (text, span.value)
            }
        case ids.column, ids.row, ids.cell: fail(.unexpectedMarkup)
        default: break
        }
    }

    private static let descentNamespace: StaticString =
        "http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac"

    private func readPrefixes(_ tag: XMLTagSpan, _ window: XMLTagWindow) {
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, value in
                guard let prefix = RawTag.declaredPrefix(name), RawTag.is(value, Self.descentNamespace) else { return }
                descentNames.append(Array(prefix) + Array(":dyDescent".utf8))
            }
        }
        if isRead != true { fail(.splice(.desync)) }
    }

    /// Below the root a declaration could give the prefix another meaning: then no row has the default for sure. One
    /// in the tag of the row itself keeps the row anyway.
    private func forgetDescentIfRedeclared(_ tag: XMLTagSpan, _ window: XMLTagWindow) {
        var redeclares = false
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, _ in
                if RawTag.declaresNamespace(name) { redeclares = true }
            }
        }
        if isRead != true { fail(.splice(.desync)) }
        guard redeclares else { return }
        descentNames = []
        defaultDescent = nil
    }

    private func isDescent(_ name: RawTag.Name) -> Bool { descentNames.contains { name.elementsEqual($0) } }

    private func readDefaults(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        for id in ids.rowDefaults {
            // a value that is no boolean keeps the rows too
            if let text = element.text(id), Self.boolean(text) != false { keepsBareRows = true }
        }
        if let text = element.text(ids.customHeight), Self.boolean(text) != false { sheetSetsHeight = true }
        refuseReferences(tag, window)
        forgetDescentIfRedeclared(tag, window)
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, value in
                if RawTag.is(name, "defaultColWidth") { defaultWidth = Array(value) }
                if isDescent(name) { defaultDescent = Array(value) }
            }
        }
        if isRead != true { fail(.splice(.desync)) }
    }

    private static func boolean(_ text: String) -> Bool? {
        switch text {
        case "1", "true": true
        case "0", "false": false
        default: nil
        }
    }

    // MARK: columns

    private func startColumn(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        guard element.depth == 2, element.name == ids.column else { return fail(.unexpectedMarkup) }
        refuseReferences(tag, window)
        refuseLongNumbers(tag, window)
        let styleValue = element.number(ids.style)
        guard let first = element.number(ids.min).value, let last = element.number(ids.max).value, first >= 1,
            first <= last, last <= XMLCellAddress.maxColumn, styleValue != .invalid,
            columnRanges.count < XMLCellAddress.maxColumn  // more of them overlap
        else { return fail(.unexpectedMarkup) }
        columnRanges.append(first...last)
        let style = styleValue.value ?? 0
        if style != 0 { for column in first...last { columnStyles[column] = style } }
        guard countsLines else { return }
        if !columnsHaveText, !isBlank(childEnd..<tag.start, window) { columnsHaveText = true }

        // Excel takes a `col` without `width` for a column of no width: without the element it would show again, so it
        // is not touched at all
        guard let id = ids.style, styleValue != .absent, maxColumn > 0, last > maxColumn,
            hasWidth(tag, window), canLoseStyle(first...last, style: style)
        else {
            columns.append(Column(fate: .stays, style: nil))
            return
        }
        guard let span = window.attribute(id, of: element, tag) else { return }
        var isBare = true
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, value in
                if RawTag.is(name, "min") || RawTag.is(name, "max") || RawTag.is(name, "style") { return }
                if RawTag.is(name, "width"), let defaultWidth, value.elementsEqual(defaultWidth) { return }
                isBare = false
            }
        }
        if isRead != true { fail(.splice(.desync)) }
        columns.append(Column(fate: isBare ? .goes : .losesStyle, style: span.range))
    }

    private func hasWidth(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        var isFound = false
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, _ in if RawTag.is(name, "width") { isFound = true } }
        }
        if isRead != true { fail(.splice(.desync)) }
        return isFound
    }

    /// Counts the reason if not.
    private func canLoseStyle(_ range: ClosedRange<Int>, style: Int) -> Bool {
        if range.lowerBound <= maxColumn {
            if style != 0 { tally.keptColumns.crossesData += 1 }
            return false
        }
        if let code = range.lazy.compactMap({ self.columnCodes[$0] }).first {
            if style != 0 { keptColumnCodes[Int(code)] += 1 }
            return false
        }
        if range.contains(where: { inputColumns[$0] }) {
            if style != 0 { tally.keptColumns.input += 1 }
            return false
        }
        guard classes.looksSame(style, 0) else {
            keptColumnStyles.add(style, insteadOf: 0, classes)
            return false
        }
        // the font of a column raises every row of the sheet
        guard fonts.isSame(style, 0), fonts.font(0) == .quiet || style == 0 else {
            keptColumnCodes[Self.rowHeight] += 1
            return false
        }
        return true
    }

    private func endColumn(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        childEnd = element.end
        guard countsLines, let last = columns.indices.last else { return }
        columns[last].range = element.range
        if columns[last].fate == .goes, !isBlank(element.content, window) { columns[last].fate = .losesStyle }
    }

    private func endColumns(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        place = .outside
        guard countsLines else { return }
        if !columnsHaveText, !isBlank(childEnd..<element.contentEnd, window) { columnsHaveText = true }
        release(window)
        tally.styledColumns += Int64(columns.count { $0.fate != .stays })
        // `cols` must not be left empty
        let allGo = !columns.isEmpty && columns.allSatisfy { $0.fate == .goes }
        if allGo, !columnsHaveText {
            tally.removedColumns += Int64(columns.count)
            cutColumns(.element, element.range)
            return
        }
        for column in columns {
            if column.fate == .goes, !allGo {
                tally.removedColumns += 1
                cutColumns(.element, column.range)
            } else if column.fate != .stays, let style = column.style {
                cutColumns(.attribute, style)
            }
        }
    }

    private func cutColumns(_ kind: SplicePatch.Kind, _ range: Range<Int64>) {
        let bytes = range.upperBound - range.lowerBound
        tally.lineBytesAlone += bytes
        tally.lineBytesTogether += bytes
        linePatches.add(kind, range)
        joinedPatches.add(kind, range)
        if cutsLines { add(kind, range) }
    }

    /// All columns are known: what a row without a style of its own falls back to.
    private func endOfColumns() {
        columnRanges.sort { $0.lowerBound < $1.lowerBound }
        guard !zip(columnRanges, columnRanges.dropFirst()).contains(where: { $0.upperBound >= $1.lowerBound }) else {
            return fail(.unexpectedMarkup)
        }
        // columns without `col` have style 0
        fallbacks = Set(columnStyles.dropFirst()).sorted()
        let behind = Set(fallbacks.map(fonts.font))
        fallbackFont = behind.count == 1 ? behind.first.flatMap { $0 == .unknown ? nil : $0 } : nil
        basePlaces.setColumns(columnStyles)
        // Without `sheetFormatPr` Excel shows a row that is not in the file 16 points high, whatever the base font, and
        // measures an empty `row` by it (RANGE-001, 2.6).
        if !sawDefaults { keepsBareRows = true }
    }

    // MARK: rows

    private func startInData(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        if strangeDepth != nil { return startStrange(element) }
        if inCell {
            let name = element.name
            if name == ids.value || name == ids.formula || name == ids.inlineString {
                // deeper, as in `mc:AlternateContent`, whether it is the content depends on the reader
                guard element.depth == 4 else { return fail(.unexpectedMarkup) }
                cellHasContent = true
            }
            cellIsPlain = false
        } else if element.depth == 3, element.name == ids.cell {
            startCell(element, tag, window)
        } else if element.depth == 2, element.name == ids.row {
            startRow(element, tag, window)
        } else {
            guard element.depth > 2 else { return fail(.unexpectedMarkup) }
            strangeDepth = element.depth
            stay(window)
            startStrange(element)
        }
    }

    /// Markup such as `mc:AlternateContent` inside a row stays. With a cell in it, what the row holds depends on the
    /// reader, and L2 does not count such a cell: nothing is cut in the sheet.
    private func startStrange(_ element: borrowing XMLStartElement) {
        if element.name == ids.cell || element.name == ids.row { fail(.unexpectedMarkup) }
    }

    private func startRow(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        refuseReferences(tag, window)
        refuseLongNumbers(tag, window)
        let last = row
        rowIsUnnumbered = false
        switch element.number(ids.r) {
        case .absent:
            rowIsUnnumbered = true
            row = last + 1
        case .value(let number): row = number
        case .invalid: return fail(.unexpectedMarkup)
        }
        guard row > last, row <= XMLCellAddress.maxRow else { return fail(.unexpectedMarkup) }
        column = 0
        rowStays = false
        rowHasCells = false
        rowKeepsCell = false
        spare = nil
        baseCell = nil
        baseCellRank = 0
        rowHasContent = false
        lastCellGoes = false
        childEnd = tag.end
        cellCuts.removeAll(keepingCapacity: true)
        cutCells = 0
        cutBytes = 0
        cutRuns = 0
        runsEnd = -1
        rowStyle = nil
        if let text = element.text(ids.customFormat) {
            switch Self.boolean(text) {
            case true?: rowStyle = element.styleIndex(ids.s)
            case false?: break
            case nil: rowStyle = StyleClasses.unreadable
            }
        }
        // `customHeight` of the sheet says nothing of a row that has a cell: Excel measures it (RANGE-001, 2.3a)
        heightIsFixed = element.has(ids.height) && element.text(ids.customHeight).flatMap(Self.boolean) == true
        fonts.startRow()
        if let rowStyle { fonts.hold(rowStyle, isEmpty: true) }
        basePlaces.startRow(style: rowStyle)
        openAreas()
        hold(window, from: tag.start)  // until the row is known to stay

        isStripped = false
        styleCuts.removeAll(keepingCapacity: true)
        guard countsLines, maxRow > 0, row > maxRow, let style = rowStyle, canLoseRowStyle(style) else { return }
        isStripped = true
        for id in [ids.s, ids.customFormat] {
            guard let id, element.hasAttribute(id) else { continue }
            guard let span = window.attribute(id, of: element, tag) else { return }
            styleCuts.append(span.range)
        }
        styleCuts.sort { $0.lowerBound < $1.lowerBound }
    }

    private func openAreas() {
        while nextArea < areas.count, areas[nextArea].area.firstRow <= row {
            let area = areas[nextArea].area
            let code = Self.code(areas[nextArea].reason)
            if let columns = Self.columns(of: area) {
                cellCover.cover(columns, from: row, to: area.lastRow, code: code)
            }
            lineCover.cover(0...0, from: row, to: area.lastRow, code: code)
            nextArea += 1
        }
        while nextMerged < merged.count, merged[nextMerged].firstRow <= row {
            if let columns = Self.columns(of: merged[nextMerged]) {
                mergedCover.cover(columns, from: row, to: merged[nextMerged].lastRow, code: 0)
            }
            nextMerged += 1
        }
        while nextInput < input.count, input[nextInput].firstRow <= row {
            inputCover.cover(0...0, from: row, to: input[nextInput].lastRow, code: 0)
            nextInput += 1
        }
    }

    private func canLoseRowStyle(_ style: Int) -> Bool {
        if let code = lineCover.code(at: 0, row: row) {
            keptRowCodes[Int(code)] += 1
            return false
        }
        if inputCover.code(at: 0, row: row) != nil {
            tally.keptRows.input += 1
            return false
        }
        let other: Int?
        if let known = differing[style] {
            other = known
        } else {
            other = fallbacks.first { !classes.looksSame(style, $0) }
            differing[style] = .some(other)
        }
        if let other {
            keptRowStyles.add(style, insteadOf: other, classes)
            return false
        }
        if heightIsFixed { return true }
        // where `cellXfs[0]` has another font than the Normal style, a row with a style may be measured by one of them
        // and a row without by the other
        let isBehind = fallbackFont != nil && fonts.font(style) == fallbackFont && fonts.font(0) == .quiet
        if !isBehind { keptRowCodes[Self.rowHeight] += 1 }
        return isBehind
    }

    /// Something in the row stays, so the row does.
    private func stay(_ window: XMLTagWindow) {
        guard !rowStays else { return }
        rowStays = true
        release(window)
    }

    /// The row has cells after the cut if it had any, and the style of a row without cells stays: what Excel for
    /// Windows makes of such a row is not known.
    private func keepWhatIsMeasured() {
        guard sheetSetsHeight, !heightIsFixed else { return }
        if isStripped, !rowHasCells {
            isStripped = false
            styleCuts.removeAll(keepingCapacity: true)
            keptRowCodes[Self.rowHeight] += 1
        }
        guard !rowKeepsCell, let spare else { return }
        bringBack(spare)
    }

    private func bringBack(_ cell: SpareCell) {
        cellCuts = cellCuts.flatMap { cut in
            guard cut.contains(cell.range.lowerBound) else { return [cut] }
            return [cut.lowerBound..<cell.range.lowerBound, cell.range.upperBound..<cut.upperBound]
                .filter { !$0.isEmpty }
        }
        cutCells -= 1
        cutBytes -= cell.range.upperBound - cell.range.lowerBound
        cutRuns = cellCuts.count
        runsStart = cellCuts.first?.lowerBound ?? 0
        runsEnd = cellCuts.last?.upperBound ?? -1
        keptCodes[Self.rowHeight] += 1
        basePlaces.giveBack(cell: cell.style, in: cell.column, holds: cell.holds)
        use(cell.column)
    }

    /// Every place of a row may have a font lower than the base font, or another one. Then one cell of the base font
    /// makes it higher, and that cell stays; where cells hide the base font of the columns, all of them stay.
    private func keepBaseFont(_ window: XMLTagWindow) {
        guard cutCells > 0, !heightIsFixed, !basePlaces.staysAsHigh() else { return }
        if let baseCell, rowKeepsCell || baseCell.range != spare?.range {
            bringBack(baseCell)
            rowKeepsCell = true
            stay(window)
            if basePlaces.staysAsHigh() { return }
        }
        keptCodes[Self.rowHeight] += cutCells
        use(firstCutColumn)
        use(lastCutColumn)
        cellCuts.removeAll(keepingCapacity: true)
        cutCells = 0
        cutBytes = 0
        cutRuns = 0
        runsEnd = -1
        rowKeepsCell = true
        stay(window)
    }

    /// Of the cells that go the one with the largest font that holds up the row, the first of equal ones. A cell
    /// without `r` would move, unless it is the first.
    private func offerSpare(_ range: Range<Int64>) {
        guard !rowKeepsCell, !cellIsUnnumbered || cutCells == 0 else { return }
        let font = fonts.font(cellStyle)
        let holds = holdsRow()
        let rank = font.manner == 0 && holds ? (font.isLower ? 0 : Int64(font.size)) : -1
        if let spare, spare.rank >= rank { return }
        spare = SpareCell(range: range, column: column, style: cellStyle, holds: holds, rank: rank)
    }

    private func endRow(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        if rowHasContent { contentRow = row }
        keepWhatIsMeasured()
        keepBaseFont(window)
        guard cutCells > 0 || isStripped else {
            place(Goes())
            return release(window)
        }
        if !rowStays, keepsBareRows || !isBlank(childEnd..<element.contentEnd, window) { rowStays = true }
        var hasStyle = false
        var hasOther = false
        if !rowStays {
            let isRead = window.withBytes(element.startTag) { bytes in
                RawTag.forEachAttribute(bytes) { name, value in
                    if RawTag.is(name, "r") || RawTag.is(name, "spans") { return }
                    if RawTag.is(name, "s") || RawTag.is(name, "customFormat") {
                        hasStyle = true
                    } else if let defaultDescent, value.elementsEqual(defaultDescent), isDescent(name) {
                        return
                    } else {
                        hasOther = true
                    }
                }
            }
            if isRead != true { fail(.splice(.desync)) }
        }
        release(window)

        let isBare = !rowStays && !hasOther
        let goesWithCells = isBare && cutCells > 0 && !hasStyle
        let goesAlone = isBare && isStripped && !rowHasCells
        let goesTogether = isBare && (isStripped || goesWithCells)
        let shell = element.end - element.start - cutBytes
        let styleBytes = styleCuts.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        tally.cells += cutCells
        tally.cellBytes += cutBytes
        if goesWithCells {
            tally.cellRows += 1
            tally.cellBytes += shell
        }
        if goesTogether, countsLines { tally.rowsTogether += 1 }
        if isStripped {
            tally.styledRows += 1
            if goesAlone { tally.rowsAlone += 1 }
            tally.lineBytesAlone += goesAlone ? shell : styleBytes
            tally.lineBytesTogether += goesTogether ? shell : styleBytes
        }

        place(Goes(withCells: goesWithCells, alone: goesAlone, together: goesTogether))
        countPatches(
            element.range, cellsTakeRow: goesWithCells, linesTakeRow: goesAlone, bothTakeRow: goesTogether)

        guard cutsCells || cutsLines else { return }
        let goes = cutsCells ? (cutsLines ? goesTogether : goesWithCells) : goesAlone
        if goes { return add(.element, element.range) }
        if cutsLines { for range in styleCuts { add(.attribute, range) } }
        if cutsCells { for range in cellCuts { add(.element, range) } }
    }

    /// The row that ends goes or stays, for each choice. One that stays must not move into the place of one that goes:
    /// such a sheet is not cut.
    private func place(_ goes: Goes) {
        if rowIsUnnumbered {
            let counts = !cutsCells && !cutsLines
            let moves =
                (counts || cutsCells && !cutsLines) && lastRowGoes.withCells && !goes.withCells
                || (counts || cutsLines && !cutsCells) && lastRowGoes.alone && !goes.alone
                || (counts || cutsCells && cutsLines) && lastRowGoes.together && !goes.together
            if moves { fail(.unexpectedMarkup) }
        }
        lastRowGoes = goes
    }

    /// The patches of the row that ends, for each choice: the row, if it goes, or what is cut inside it.
    private func countPatches(
        _ row: Range<Int64>, cellsTakeRow: Bool, linesTakeRow: Bool, bothTakeRow: Bool
    ) {
        if cellsTakeRow { cellPatches.add(.element, row) } else { countRuns(&cellPatches) }
        guard countsLines else { return }
        if linesTakeRow { linePatches.add(.element, row) } else { countStyles(&linePatches) }
        if bothTakeRow {
            joinedPatches.add(.element, row)
        } else {
            countStyles(&joinedPatches)
            countRuns(&joinedPatches)
        }
    }

    private func countRuns(_ counter: inout PatchCounter) {
        if cutRuns > 0 { counter.add(.element, runsStart..<runsEnd, pieces: cutRuns) }
    }

    private func countStyles(_ counter: inout PatchCounter) {
        for range in styleCuts { counter.add(.attribute, range) }
    }

    // MARK: cells

    private func startCell(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        let last = column
        var known = 0
        cellIsUnnumbered = false
        switch ids.r.map({ element.cellAddress($0) }) ?? .absent {
        case .value(let cell):
            known = 1
            column = cell.column
            guard cell.row == row, column > last else { return fail(.unexpectedMarkup) }
        case .absent:
            cellIsUnnumbered = true
            column = last + 1
            guard column <= XMLCellAddress.maxColumn else { return fail(.unexpectedMarkup) }
        case .invalid: return fail(.unexpectedMarkup)
        }
        inCell = true
        rowHasCells = true
        cellStyle = element.styleIndex(ids.s)
        if rowHasContent, row <= maxRow, column <= contentColumn, column <= maxColumn {
            // inside the data, and the boundary is this far already: whatever it holds, it stays
            cellHasContent = true
            return
        }
        cellHasContent = false
        if element.has(ids.s) { known += 1 }
        if element.attributeCount > known, element.has(ids.t) { known += 1 }
        cellIsPlain = element.attributeCount == known
        if !cellIsPlain { cellHasContent = element.has(ids.cm) || element.has(ids.vm) }
        // text or a comment between the cells
        if !rowStays, !isBlank(childEnd..<tag.start, window) { stay(window) }
        guard row > maxRow || column > maxColumn else { return }
        // its text, if any, is looked at when it ends
        if rowStays, tag.kind == .start { hold(window, from: tag.start) }
    }

    private func endCell(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        inCell = false
        childEnd = element.end
        let goes = removes(element, window)
        // it would move into the place of the one that goes
        if !goes, cellIsUnnumbered, lastCellGoes, cutsCells || !cutsLines { fail(.unexpectedMarkup) }
        lastCellGoes = goes
        let holds = holdsRow()
        if !heightIsFixed { basePlaces.add(cell: cellStyle, in: column, holds: holds, goes: goes) }
        if goes {
            if cutCells == 0 { firstCutColumn = column }
            lastCutColumn = column
            let mayKeep = sheetSetsHeight && !heightIsFixed
            if mayKeep { offerSpare(element.range) }
            if !heightIsFixed, holds, !cellIsUnnumbered || cutCells == 0 {
                let rank = basePlaces.rank(cellStyle)
                if rank > baseCellRank {
                    baseCellRank = rank
                    baseCell = SpareCell(range: element.range, column: column, style: cellStyle, holds: true, rank: 0)
                }
            }
            cutCells += 1
            cutBytes += element.end - element.start
            if element.start != runsEnd {
                if cutRuns == 0 { runsStart = element.start }
                cutRuns += 1
            }
            runsEnd = element.end
            if let last = cellCuts.last, last.upperBound == element.start {
                cellCuts[cellCuts.count - 1] = last.lowerBound..<element.end
            } else {
                cellCuts.append(element.range)
            }
        } else {
            rowKeepsCell = true
            use(column)
            if holds {
                // of the cells inside the data nobody looks whether they are empty
                let isPast = row > maxRow || column > maxColumn
                let isEmpty = isPast && !cellHasContent && cellIsPlain && isBlank(element.content, window)
                fonts.hold(cellStyle, isEmpty: isEmpty)
            }
            stay(window)
        }
        if rowStays { release(window) }
    }

    /// The cell that stays is in a place Excel measures the row by (RANGE-001, 2.3a); `StyleFont.manner` says the same
    /// of its style.
    private func holdsRow() -> Bool {
        guard !heightIsFixed else { return false }
        return merged.isEmpty || mergedCover.code(at: column, row: row) == nil
    }

    /// The rule of RANGE-001 (2.4) for the cell that ends; counts the reason if it stays past the data.
    private func removes(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        if cellHasContent {
            rowHasContent = true
            contentColumn = max(contentColumn, column)
            return false
        }
        guard row > maxRow || column > maxColumn else { return false }
        guard cellIsPlain, isBlank(element.content, window) else {
            keptCodes[Self.otherMarkup] += 1
            return false
        }
        if let code = cellCover.code(at: column, row: row) {
            keptCodes[Int(code)] += 1
            return false
        }
        let fallback = rowStyle ?? columnStyles[column]
        guard classes.looksSame(cellStyle, fallback) else {
            keptCellStyles.add(cellStyle, insteadOf: fallback, classes)
            return false
        }
        // Without the cell its font goes and the one behind it comes. The row is as high if they are the same, or if
        // others hold it up; the cells to the right are not known yet.
        if !heightIsFixed, !fonts.isSame(cellStyle, fallback), !fonts.holds(cellStyle) || !fonts.holds(fallback) {
            keptCodes[Self.rowHeight] += 1
            return false
        }
        return true
    }

    /// A cell of the current row stays: the used range holds it.
    private func use(_ column: Int) {
        guard let area = used else {
            used = CellArea(firstRow: row, firstColumn: column, lastRow: row, lastColumn: column)
            return
        }
        if row == area.lastRow, column >= area.firstColumn, column <= area.lastColumn { return }
        used = CellArea(
            firstRow: area.firstRow, firstColumn: min(area.firstColumn, column), lastRow: row,
            lastColumn: max(area.lastColumn, column))
    }

    private func endInData(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        if let strange = strangeDepth {
            if element.depth == strange {
                strangeDepth = nil
                childEnd = element.end
            }
            return
        }
        switch element.depth {
        case 3: endCell(element, window)
        case 2: endRow(element, window)
        case 1: place = .outside
        default: break
        }
    }
}
