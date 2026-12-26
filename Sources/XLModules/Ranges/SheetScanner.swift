import XLCore
import XLPackage

/// Pass 1 over a worksheet: one reading for the three range operations (design 3.2, section 3.1) and for the search of
/// names and links (design 4.2, 4.2).
enum SheetScanner {
    /// The scan of `part`, read once per opened workbook.
    ///
    /// Throws `PartReadError`, `CancellationError`, and `AnalysisMemoError.limitExceeded` when the workbook holds more
    /// than `MemoCost.bookLimit`. Decide by `context.memo.isLimitExceeded` after all sheets; `exceededFigure` says of what.
    static func scan(
        _ part: PartName, of package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> SheetScan {
        let limits = context.limits
        return try await context.memo.value(
            for: MemoKey<SheetScan>("sheetScan", part: part), cost: { $0.cost },
            compute: {
                let search = try await WordSearch.load(from: package, context: context)
                let styles = try await StyleSheetScan.load(from: package, context: context).search
                let formulas = try await FormulaSearch.load(from: package, context: context)
                let sheet = formulas.sheets.number(of: part)
                let opening = try await SheetOpeningSetup.load(for: part, of: package, context: context)
                return try scan(
                    limits: limits, search: search, styles: styles, formulas: (formulas, sheet), opening: opening
                ) {
                    try package.stream(part)
                }
            })
    }

    /// `open` gives the part from its start. It is called twice when the byte offsets cannot be had: the second
    /// reading goes without them, so that formulas of a UTF-16 sheet are not missed.
    ///
    /// `limit` bounds what is held while reading; a sheet over it gives a scan with `isOverLimit` and a `cost`
    /// above `limit`. Nothing but `SheetScan.words` depends on `search`, nothing but `styleMentions` on `styles`, nothing
    /// but `formulas` on `formulas`: what to judge them by and the `localSheetId` of the sheet, and nothing but
    /// `opening` on `opening`.
    static func scan<Source: ByteSource>(
        limits: ReadLimits, limit: MemoCost = .bookLimit, search: WordSearch = WordSearch(names: nil, hasLinks: false),
        styles: StyleSearch? = nil, formulas: (search: FormulaSearch, sheet: Int?)? = nil,
        opening: SheetOpeningSetup? = nil, open: () throws -> Source
    ) throws -> SheetScan {
        func check() -> SheetOpeningCheck? { opening.map { SheetOpeningCheck($0, SheetNames.opening) } }
        func judge() -> FormulaJudge? { formulas.map { FormulaJudge($0.search, sheet: $0.sheet) } }
        // the reading that succeeds is the one whose bytes count
        var watched: StyleMentionSource?
        var words: DxfWordSource?
        func source() throws -> any ByteSource {
            let counted = DxfWordSource(try open())
            words = counted
            guard let styles else { return counted }
            let wrapped = StyleMentionSource(counted, styles)
            watched = wrapped
            return wrapped
        }
        func finished(_ scan: SheetScan) -> SheetScan {
            var scan = scan
            if !scan.isOverLimit, scan.refusal != .notWorksheet {
                scan.styleMentions = watched?.hits
                scan.dxfWords = words?.count
            }
            return scan
        }
        let pass = SheetPass(limit: limit, knowsBytes: true, search: search, judge: judge(), opening: check())
        let first = try source()
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                pass, over: first, vocabulary: SheetNames.vocabulary, tracked: SheetNames.tracked, limits: limits)
        } catch {
            switch error {
            case .read(let error): throw error
            case .cancelled: throw CancellationError()
            case .unsupportedEncoding:
                return finished(
                    try scanWithoutOffsets(
                        .encoding, limits: limits, limit: limit, search: search, judge: judge(), opening: check(),
                        open: source))
            case .desync, .overlap, .matchCount:
                return finished(
                    try scanWithoutOffsets(
                        .offsets, limits: limits, limit: limit, search: search, judge: judge(), opening: check(),
                        open: source))
            }
        }
        return finished(try pass.finish(refusal: nil))
    }

    private static func scanWithoutOffsets(
        _ refusal: SheetScan.Refusal, limits: ReadLimits, limit: MemoCost, search: WordSearch, judge: FormulaJudge?,
        opening: SheetOpeningCheck?, open: () throws -> any ByteSource
    ) throws -> SheetScan {
        let pass = SheetPass(limit: limit, knowsBytes: false, search: search, judge: judge, opening: opening)
        _ = try readXML(try open(), vocabulary: SheetNames.vocabulary, limits: limits, handler: pass)
        return try pass.finish(refusal: refusal)
    }
}

// MARK: - formulas that may read a format

/// A cheap test for the texts pass 1 keeps. It may keep too much, never too little: which calls read a format,
/// and of which cells, is decided after all sheets are read (RANGE-001, 2.8).
enum FormatFormulaTest {
    static func mayReadFormat(_ formula: String) -> Bool {
        guard mentionsFunction(formula) else { return false }
        let tokens = FormulaLexer.tokens(of: formula)
        if tokens.last?.kind == .string { return true }  // a string without its closing quote
        let bytes = Array(formula.utf8)
        return tokens.contains { token in
            switch token.kind {
            case .other: true  // what the lexer cannot read is not judged here
            case .function, .definedName, .tableName: isReader(bytes[token.range])
            default: false
            }
        }
    }

    /// `CELL` or `GET.` anywhere, in either case.
    private static func mentionsFunction(_ formula: String) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            // by the last of four bytes, as Horspool does it: most of a formula is stepped over
            var last = 3
            while last < bytes.count {
                switch bytes[last] | 0x20 {
                case UInt8(ascii: "l"):
                    if bytes[last - 1] | 0x20 == UInt8(ascii: "l"), bytes[last - 2] | 0x20 == UInt8(ascii: "e"),
                        bytes[last - 3] | 0x20 == UInt8(ascii: "c")
                    {
                        return true
                    }
                    last += 1
                case UInt8(ascii: "t"): last += 1
                case UInt8(ascii: "e"): last += 2
                case UInt8(ascii: "c"), UInt8(ascii: "g"): last += 3
                default:
                    if bytes[last] == UInt8(ascii: "."), bytes[last - 1] | 0x20 == UInt8(ascii: "t"),
                        bytes[last - 2] | 0x20 == UInt8(ascii: "e"), bytes[last - 3] | 0x20 == UInt8(ascii: "g")
                    {
                        return true
                    }
                    last += 4
                }
            }
            return false
        }
    }

    /// `CELL`, `GET.…`, behind any prefixes; `Cell` as a defined name passes too, for `CELL (`.
    private static func isReader(_ name: ArraySlice<UInt8>) -> Bool {
        let name = plainName(String(decoding: name, as: UTF8.self)).name
        return name == "CELL" || name.hasPrefix("GET.")
    }

    /// The name in upper case without the prefixes Excel puts in front of functions: `_xlfn.CELL`,
    /// `_xlfn._xlws.CELL` → `CELL`. `isValue`: `_xleta.`, a function passed as a value (not checked in Excel).
    static func plainName(_ text: String) -> (name: String, isValue: Bool) {
        var name = text.uppercased()[...]
        var isValue = false
        while name.hasPrefix("_XL"), let dot = name.firstIndex(of: ".") {
            if name[..<dot] == "_XLETA" { isValue = true }
            name = name[name.index(after: dot)...]
        }
        return (String(name), isValue)
    }
}

// MARK: - names

private enum SheetNames {
    static let worksheet = main("worksheet")
    static let cell = main("c")
    static let value = main("v")
    static let row = main("row")
    static let formula = main("f")
    static let inlineString = main("is")
    static let text = main("t")
    static let run = main("r")
    static let sheetData = main("sheetData")
    static let formatDefaults = main("sheetFormatPr")
    static let columns = main("cols")
    static let column = main("col")
    static let dimension = main("dimension")
    static let mergeCell = main("mergeCell")
    static let hyperlink = main("hyperlink")
    static let validation = main("dataValidation")
    static let validationFormula1 = main("formula1")
    static let validationFormula2 = main("formula2")
    static let formatting = main("conditionalFormatting")
    static let rule = main("cfRule")
    static let ruleFormula = main("formula")
    static let colorScale = main("colorScale")
    static let dataBar = main("dataBar")
    static let iconSet = main("iconSet")
    static let threshold = main("cfvo")
    static let color = main("color")
    static let extensions = main("extLst")
    static let extendedFormatting = XMLName(.spreadsheetML2009, "conditionalFormatting")
    static let extendedRule = XMLName(.spreadsheetML2009, "cfRule")
    static let extendedValidation = XMLName(.spreadsheetML2009, "dataValidation")
    static let extendedID = XMLName(.spreadsheetML2009, "id")
    static let colorFilter = main("colorFilter")
    static let sortCondition = main("sortCondition")
    static let sparkline = XMLName(.spreadsheetML2009, "sparkline")
    static let sparklineGroup = XMLName(.spreadsheetML2009, "sparklineGroup")

    static let ruleAttributes = [
        "aboveAverage", "bottom", "dxfId", "equalAverage", "operator", "percent", "rank", "stdDev", "stopIfTrue",
        "text",
        "timePeriod",
    ]
    /// Attributes of the elements inside a rule (CT_ColorScale, CT_DataBar, CT_IconSet, CT_Cfvo, CT_Color).
    static let childAttributes: [(element: XMLName, attributes: [String])] = [
        (colorScale, []),
        (dataBar, ["maxLength", "minLength", "showValue"]),
        (iconSet, ["iconSet", "percent", "reverse", "showValue"]),
        (threshold, ["gte", "type", "val"]),
        (color, ["auto", "indexed", "rgb", "theme", "tint"]),
    ]

    /// SAX2 names are looked up in this order: what a sheet has millions of comes first.
    static let vocabulary: XMLVocabulary = {
        let elements = [
            cell, value, formula, row, inlineString, text, run, worksheet, sheetData, formatDefaults,
            columns, column,
            dimension, mergeCell, hyperlink, validation, validationFormula1, validationFormula2, formatting, rule,
            ruleFormula, colorScale, dataBar, iconSet, threshold, color, extensions, extendedFormatting, extendedRule,
            extendedValidation, extendedID, colorFilter, sortCondition, sparkline, sparklineGroup,
        ]
        var attributes = [
            "r", "s", "t", "cm", "vm", "customFormat", "ref", "si", "sqref", "pivot", "min", "max", "style", "width",
            "defaultColWidth", "zeroHeight", "thickTop", "thickBottom", "customHeight", "type", "priority", "id",
            "dxfId", "del1", "del2",
        ]
        attributes += ruleAttributes + childAttributes.flatMap(\.attributes)
        return XMLVocabulary(
            elements + attributes.map { XMLName(nil, $0) } + FormulaPlaces.names + OpeningSheetNames.all)
    }()

    static let formulaPlaces = FormulaPlaces.Lookup(vocabulary)
    static let opening = OpeningSheetNames.IDs(vocabulary)

    /// What the byte offsets are used for.
    static let tracked = [cell, row]

    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
}

/// The names as SAX2 reports them, looked up once per pass.
private struct SheetIDs {
    struct Element {
        let id: XMLNameID?
        let label: String
        let attributes: [(name: String, id: XMLNameID?)]
    }

    let worksheet = Self.id(SheetNames.worksheet)
    let cell = Self.id(SheetNames.cell)
    let value = Self.id(SheetNames.value)
    let row = Self.id(SheetNames.row)
    let formula = Self.id(SheetNames.formula)
    let inlineString = Self.id(SheetNames.inlineString)
    let text = Self.id(SheetNames.text)
    let run = Self.id(SheetNames.run)
    let sheetData = Self.id(SheetNames.sheetData)
    let formatDefaults = Self.id(SheetNames.formatDefaults)
    let columns = Self.id(SheetNames.columns)
    let column = Self.id(SheetNames.column)
    let dimension = Self.id(SheetNames.dimension)
    let mergeCell = Self.id(SheetNames.mergeCell)
    let hyperlink = Self.id(SheetNames.hyperlink)
    let validation = Self.id(SheetNames.validation)
    let validationFormula1 = Self.id(SheetNames.validationFormula1)
    let validationFormula2 = Self.id(SheetNames.validationFormula2)
    let formatting = Self.id(SheetNames.formatting)
    let rule = Self.id(SheetNames.rule)
    let ruleFormula = Self.id(SheetNames.ruleFormula)
    let threshold = Self.id(SheetNames.threshold)
    let thresholdValue = Self.id("val")
    let extensions = Self.id(SheetNames.extensions)
    let extendedFormatting = Self.id(SheetNames.extendedFormatting)
    let extendedRule = Self.id(SheetNames.extendedRule)
    let extendedValidation = Self.id(SheetNames.extendedValidation)
    let extendedID = Self.id(SheetNames.extendedID)
    let colorFilter = Self.id(SheetNames.colorFilter)
    let sortCondition = Self.id(SheetNames.sortCondition)
    let sparkline = Self.id(SheetNames.sparkline)
    let sparklineGroup = Self.id(SheetNames.sparklineGroup)
    let deletedInputs = ["del1", "del2"].map { Self.id($0) }
    let dxfID = Self.id("dxfId")

    let r = Self.id("r")
    let s = Self.id("s")
    let t = Self.id("t")
    let cm = Self.id("cm")
    let vm = Self.id("vm")
    let customFormat = Self.id("customFormat")
    let ref = Self.id("ref")
    let si = Self.id("si")
    let sqref = Self.id("sqref")
    let pivot = Self.id("pivot")
    let min = Self.id("min")
    let max = Self.id("max")
    let style = Self.id("style")
    let width = Self.id("width")
    let defaultColumnWidth = Self.id("defaultColWidth")
    let rowDefaults = ["zeroHeight", "thickTop", "thickBottom", "customHeight"].map { Self.id($0) }
    let type = Self.id("type")
    let priority = Self.id("priority")
    let identifier = Self.id("id")
    let ruleAttributes = SheetNames.ruleAttributes.map { (name: $0, id: Self.id($0)) }
    let ruleChildren = SheetNames.childAttributes.map { child in
        Element(
            id: Self.id(child.element), label: child.element.localName,
            attributes: child.attributes.map { (name: $0, id: Self.id($0)) })
    }

    private static func id(_ name: XMLName) -> XMLNameID? { SheetNames.vocabulary.id(of: name) }
    private static func id(_ attribute: String) -> XMLNameID? { id(XMLName(nil, attribute)) }
}

extension XMLStartElement {
    func text(_ name: XMLNameID?) -> String? { name.flatMap { attribute($0) } }
    fileprivate func has(_ name: XMLNameID?) -> Bool { name.map { hasAttribute($0) } ?? false }
    fileprivate func number(_ name: XMLNameID?) -> XMLAttributeValueOf<Int> { name.map { integer($0) } ?? .absent }
}

// MARK: - the pass

/// The empty cells of one column in a set of rows.
private struct ColumnCount {
    var cells: Int64 = 0
    var bytes: Int64 = 0
}

/// The users of the shared formulas that may read a format. Usually the declaring cell comes first and there is
/// nothing to hold but one bit per `si`; a user in front of its declaration is held until that comes.
private struct SharedFormulas {
    /// Excel numbers them from 0; one bit each, at most 2 MiB.
    private static let maxNumber = 1 << 24

    private var declared: [UInt64] = []
    private var readers: Set<Int> = []
    private var declaredTwice: Set<Int> = []
    private var users: [Int: CellArea] = [:]
    /// Some user has no usable `si` or address.
    private(set) var hasUnknownUser = false

    mutating func declare(_ number: Int?, readsFormat: Bool) {
        guard let number, number < Self.maxNumber else {
            hasUnknownUser = true
            return
        }
        let isRepeated = isDeclared(number)
        if number >> 6 >= declared.count {
            declared.append(contentsOf: repeatElement(0, count: (number >> 6) + 1 - declared.count))
        }
        declared[number >> 6] |= 1 << UInt64(number & 63)
        if readsFormat {
            readers.insert(number)
            if isRepeated { declaredTwice.insert(number) }
        } else if readers.contains(number) {
            declaredTwice.insert(number)
        } else {
            users[number] = nil
        }
    }

    /// Returns whether one more rectangle is held now.
    mutating func use(_ number: Int?, at cell: XMLCellAddress?) -> Bool {
        guard let number, number < Self.maxNumber, let cell else {
            hasUnknownUser = true
            return false
        }
        if isDeclared(number), !readers.contains(number) { return false }
        guard let area = users[number] else {
            users[number] = CellArea(
                firstRow: cell.row, firstColumn: cell.column, lastRow: cell.row, lastColumn: cell.column)
            return true
        }
        users[number] = CellArea(
            firstRow: min(area.firstRow, cell.row), firstColumn: min(area.firstColumn, cell.column),
            lastRow: max(area.lastRow, cell.row), lastColumn: max(area.lastColumn, cell.column))
        return false
    }

    func users(of number: Int?) -> (area: CellArea?, areUnclear: Bool) {
        guard let number else { return (nil, true) }
        return (users[number], hasUnknownUser || declaredTwice.contains(number))
    }

    private func isDeclared(_ number: Int) -> Bool {
        number >> 6 < declared.count && declared[number >> 6] & (1 << UInt64(number & 63)) != 0
    }
}

/// The handler of pass 1, with byte offsets (`XMLTagHandler`) or without (`XMLEventHandler`).
///
/// An element is taken for a row or a cell only on its exact path. Whatever stands elsewhere is content or a
/// problem, never an empty cell.
private final class SheetPass: XMLTagHandler, XMLEventHandler {
    private enum TextTarget {
        case cellFormula, cellError, cellValue, ruleFormula, otherFormula, extendedArea, validationArea, identifier,
            inRule
    }

    private struct OpenFormula {
        let kind: FormatFormula.Kind
        let reference: String?
        let number: Int?
        let cell: XMLCellAddress?
        /// `del1`, `del2`: the input cell of the data table was deleted.
        var hasLostInput = false
    }

    private let ids = SheetIDs()
    private let limit: MemoCost
    private let knowsBytes: Bool
    private var scan = SheetScan()
    private var used = MemoCost.zero
    private var target: TextTarget?

    /// nil: there is nothing to look for.
    private let words: WordCollector?
    private let places = SheetNames.formulaPlaces
    /// The open element whose text is a formula; what stands deeper in it is no formula we know.
    private var formulaDepth: Int?

    /// What the events of rows and cells touch. It lives behind a pointer: memory reached that way has no dynamic
    /// exclusivity checks, which cost a third of the time of this class on its own properties (as in `SAXState`).
    private struct Hot {
        /// `scan.isOverLimit`.
        var isOverLimit = false
        var inSheetData = false
        var sawSheetData = false
        /// The depth of the open element that is not on the path row/c; its subtree holds content only.
        var strangeDepth: Int?
        /// The same inside a cell: a child that is not `f`, `v` or `is`.
        var oddDepth: Int?
        var inRow = false
        var row = 0
        /// 0 before the first cell of a row, then up to `XMLCellAddress.maxColumn`.
        var column = 0
        var rowHasContent = false
        var rowIsStyled = false
        var inCell = false
        var cellHasContent = false
        var cellIsPlain = false
        var maxRow = 0
        var maxColumn = 0
        var rowCount: Int64 = 0
        var cellCount: Int64 = 0
        var contentCount: Int64 = 0
        var styledRowsBelow: Int64 = 0
        /// How many of `belowColumns` are in use.
        var belowCount = 0

        // of the open cell, for `judge`
        var isError = false
        var errorHasMetadata = false
        var isText = false
        var hasValue = false
        var hasFormula = false
        /// The open element outside the cells whose text is a formula; -1: none.
        var placeDepth = -1

        // for `opening`
        /// No `t`, or `t="n"`.
        var isNumber = false
        var isReadingNumber = false
        var number = NumberCheck()
        var isInText = false  // of a cell that holds its own string
        /// The last row in the order of the file, wherever the rows after it stand.
        var topRow = 0
        /// How many shared strings and formats of cells there are; `.max`: not known.
        var stringCount = Int.max
        var formatCount = Int.max
        /// `t="s"`, and its value while that is read; -1: no digit yet, -2: something else.
        var isString = false
        var isReadingString = false
        var string = -1
        /// The sheet has a calculation chain.
        var hasChain = false
        /// The row, and the open cell, hold a heading of a table.
        var isHeadingRow = false
        var isHeading = false
        var isInHeading = false
    }

    /// These five are allocated in `init` and freed in `deinit`: they live exactly as long as the pass.
    private let hot: UnsafeMutablePointer<Hot>
    /// By column: rows up to the last one with content, and the rows after it; the second joins the first at the
    /// next content.
    private let above: UnsafeMutableBufferPointer<ColumnCount>
    private let below: UnsafeMutableBufferPointer<ColumnCount>
    /// The columns with something in `below`, each once.
    private let belowColumns: UnsafeMutableBufferPointer<Int>
    /// `StyleNumberSet.words`.
    private let styles: UnsafeMutableBufferPointer<UInt64>

    // formulas of cells
    private var formula: OpenFormula?
    private var shared = SharedFormulas()
    private var sharedNumbers: [Int?] = []  // of `scan.formatFormulas`
    private var outsideFormulas: Set<String> = []

    /// nil: formulas are not judged.
    private let judge: FormulaJudge?
    /// nil: what keeps Excel from opening the workbook is not looked for.
    private let opening: SheetOpeningCheck?
    private var inline = InlineTextCheck()
    private var facts = SheetFormulaFacts()
    /// Of the open cell, when it has a formula.
    private var verdict = FormulaVerdict()
    /// Of the open cell, when it holds an error.
    private var error = ""
    /// The shared formula the open cell has from another cell.
    private var sharedNumber: Int?
    private var sharedVerdicts = SharedVerdicts()
    /// Of the open formula of a cell.
    private var seen: WordCollector.Seen?
    private var place: FormulaPlace?
    private var placeIsExtended = false

    // the rest of the sheet
    private var inColumns = false
    private var inBlock = false
    private var inRule = false
    private var ruleChildDepth: Int?
    private var extendedDepth: Int?
    private var extendedFirst = 0
    private var extendedAreas: [CellArea]?
    private var extendedAreaCount = 0
    private var validationDepth: Int?
    private var validationAreaCount = 0

    init(limit: MemoCost, knowsBytes: Bool, search: WordSearch, judge: FormulaJudge?, opening: SheetOpeningCheck?) {
        self.judge = judge
        self.opening = opening
        words = search.isEmpty ? nil : WordCollector(search, watched: judge?.watched ?? [])
        self.limit = limit
        self.knowsBytes = knowsBytes
        hot = .allocate(capacity: 1)
        hot.initialize(to: Hot())
        if let setup = opening?.setup {
            hot.pointee.stringCount = setup.strings?.count ?? .max
            hot.pointee.formatCount = setup.cellFormatCount ?? .max
            hot.pointee.hasChain = !setup.chain.isEmpty
        }
        above = .allocate(capacity: XMLCellAddress.maxColumn + 1)
        above.initialize(repeating: ColumnCount())
        below = .allocate(capacity: XMLCellAddress.maxColumn + 1)
        below.initialize(repeating: ColumnCount())
        belowColumns = .allocate(capacity: XMLCellAddress.maxColumn + 1)
        belowColumns.initialize(repeating: 0)
        styles = .allocate(capacity: StyleNumberSet.wordCount)
        styles.initialize(repeating: 0)
    }

    deinit {
        // plain numbers: nothing to deinitialize
        hot.deallocate()
        above.deallocate()
        below.deallocate()
        belowColumns.deallocate()
        styles.deallocate()
    }

    // MARK: events

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard let words else { return startElement(element) }
        let wasOpen = formulaDepth != nil
        let wasOutside = isOutsideCells
        let directive = startElement(element)
        search(element, wasOutside) {
            window.withBytes(tag.range) { !SheetPass.holdsCharacterReference($0) } ?? false
        }
        if words.readsLinks, !wasOpen, formulaDepth != nil { window.hold(from: tag.start) }
        return directive
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        // `<v/>` is no value
        if element.depth == 4, element.contentStart == element.contentEnd, name == ids.value {
            hot.pointee.hasValue = false
        }
        let directive = end(depth: element.depth, length: element.end - element.start)
        if let words, formulaDepth == element.depth {
            if words.hasWaiting { words.settle(window.bytes(element.content), at: element.contentStart) }
            if words.readsLinks { window.release() }
            formulaDepth = nil
        }
        return directive
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if formulaDepth == depth { formulaDepth = nil }
        return end(depth: depth, length: 0)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let wasOutside = isOutsideCells
        let directive = startElement(element)
        search(element, wasOutside) { false }
        return directive
    }

    private func startElement(_ element: borrowing XMLStartElement) -> XMLDirective {
        // cells should name none, but L1 looks there too
        for (_, id) in element.attributes(in: .officeRelationships)
        where !id.isEmpty && (element.name == nil || element.name != ids.hyperlink) {
            if scan.relationships.insert(id).inserted { hold(id) }
        }
        let directive = hot.pointee.inSheetData ? startInSheetData(element) : startOutside(element)
        return hot.pointee.isOverLimit ? .stop : directive
    }

    // MARK: words and links

    /// Everything but the known markup of rows and cells: there a name stands only in `f`, which goes to `endFormula`.
    private var isOutsideCells: Bool {
        !hot.pointee.inSheetData || hot.pointee.strangeDepth != nil || hot.pointee.oddDepth != nil
    }

    var wantsTextRuns: Bool {
        hot.pointee.placeDepth >= 0 || (words != nil && target != .cellFormula && isOutsideCells)
    }

    /// After the element was started, when a strange one is known as such.
    private func search(_ element: borrowing XMLStartElement, _ wasOutside: Bool, isPlain: () -> Bool) {
        guard let words, wasOutside || isOutsideCells else { return }
        words.attributes(of: element, places, isPlain: isPlain)
        if formulaDepth == nil, let name = element.name, places.isText(name) { formulaDepth = element.depth }
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        var seen: WordCollector.Seen?
        if formulaDepth == depth { seen = words?.formula(value, spelling) } else { words?.other(value) }
        if hot.pointee.placeDepth == depth { judgePlace(value, place, seen: seen) }
        return .proceed
    }

    var takesTextPieces: Bool { opening != nil }

    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        if hot.pointee.isInHeading || hot.pointee.isInText && hot.pointee.isHeading && inline.isOpen {
            opening?.headings.read(bytes)
        }
        if hot.pointee.isReadingNumber {
            hot.pointee.number.read(bytes)
        } else if hot.pointee.isReadingString {
            readString(bytes)
        } else if hot.pointee.isInText {
            inline.read(bytes)
        } else if !hot.pointee.inSheetData, let opening, opening.isCounting {
            opening.count(bytes)
        }
    }

    private func readString(_ bytes: UnsafeBufferPointer<UInt8>) {
        var number = hot.pointee.string
        for byte in bytes {
            guard byte &- 0x30 < 10, number != -2, number < 1 << 40 else {
                number = -2
                break
            }
            number = max(number, 0) * 10 + Int(byte & 0xF)
        }
        hot.pointee.string = number
    }

    /// A sheet read without its bytes is not edited.
    private var spelling: WordCollector.Spelling { knowsBytes ? .pending : .closed }

    /// `&#91;1]`: libxml2 gives the character, the digits cannot be edited there.
    private static func holdsCharacterReference(_ tag: UnsafeBufferPointer<UInt8>) -> Bool {
        zip(tag, tag.dropFirst()).contains { $0 == UInt8(ascii: "&") && $1 == UInt8(ascii: "#") }
    }

    private func end(depth: Int, length: Int64) -> XMLDirective {
        if hot.pointee.inSheetData { endInSheetData(depth: depth, length: length) } else { endOutside(depth: depth) }
        return hot.pointee.isOverLimit ? .stop : .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        let wanted = target
        target = nil
        switch wanted {
        case .cellFormula:
            seen = words?.formula(value, spelling)
            endFormula(value)
        case .cellError: error = value
        case .cellValue: hot.pointee.hasValue = !value.isEmpty
        case .ruleFormula:
            hold(value)
            editRule { $0.formulas.append(value) }
            noteOutside(value)
            opening?.formula(outside: value, of: name)
        case .otherFormula:
            noteOutside(value)
            opening?.formula(outside: value, of: name)
        case .extendedArea:
            extendedAreaCount += 1
            extendedAreas = SheetRangeText.areas(value)
        case .validationArea:
            validationAreaCount += 1
            addInput(value)
        case .identifier:
            let id = String(value.drop { $0.isWhitespace }.reversed().drop { $0.isWhitespace }.reversed())
            hold(id)
            editRule { $0.extensionIDs.append(id) }
        case .inRule:
            if value.contains(where: { !$0.isWhitespace }) { editRule { $0.hasExtension = true } }
        case nil: break
        }
        return hot.pointee.isOverLimit ? .stop : .proceed
    }

    /// Text is collected for one element at a time; inside it everything goes on as usual.
    private func collect(_ wanted: TextTarget) -> XMLDirective {
        guard target == nil else { return .proceed }
        target = wanted
        return .collectText
    }

    func finish(refusal: SheetScan.Refusal?) throws(CancellationError) -> SheetScan {
        if scan.refusal == nil { scan.refusal = refusal }
        guard !scan.isOverLimit else {
            var empty = SheetScan()
            empty.refusal = scan.refusal
            empty.cellProblem = scan.cellProblem
            empty.isOverLimit = true
            empty.usedStyles.words = Array(styles)
            empty.cost = used
            return empty
        }
        scan.boundary = DataBoundary(maxRow: hot.pointee.maxRow, maxColumn: hot.pointee.maxColumn)
        scan.tail = tail()
        scan.rowCount = hot.pointee.rowCount
        scan.cellCount = hot.pointee.cellCount
        scan.contentCount = hot.pointee.contentCount
        sortColumns()
        for (index, number) in sharedNumbers.enumerated() where scan.formatFormulas[index].kind == .shared {
            let (area, areUnclear) = shared.users(of: number)
            scan.formatFormulas[index].users = area
            scan.formatFormulas[index].usersAreUnclear = areUnclear
        }
        scan.formatFormulasOutsideCells = outsideFormulas.sorted()
        scan.usedStyles.words = Array(styles)
        if scan.refusal != .notWorksheet {
            scan.words = words?.finish()
            if judge != nil {
                sharedVerdicts.finish(in: &facts)
                scan.formulas = facts
            }
            scan.opening = try opening?.finish(
                merges: scan.protected.lazy.filter { $0.reason == .merge }.map(\.area))
        }
        scan.cost = used
        return scan
    }

    private func use(style number: Int) {
        guard number >= 0, number < StyleNumberSet.limit else { return }
        styles[number >> 6] |= 1 << UInt64(number & 63)
    }

    // MARK: what is held

    private func add(_ cost: MemoCost) {
        used = used + cost
        if !used.fits(in: limit) {
            scan.isOverLimit = true
            hot.pointee.isOverLimit = true
        }
    }

    /// Each string costs a fixed sum besides its bytes, so that many short ones are bounded too.
    private func hold(_ text: String) {
        add(MemoCost(ruleTextBytes: text.utf8.count + 32))
    }

    private func problem(_ found: SheetScan.CellProblem) {
        if scan.cellProblem == nil { scan.cellProblem = found }
    }

    private func formatProblem(_ found: SheetFormats.Problem) {
        if scan.formats.problem == nil { scan.formats.problem = found }
    }

    private func noteOutside(_ formula: String) {
        guard FormatFormulaTest.mayReadFormat(formula), outsideFormulas.insert(formula).inserted else { return }
        hold(formula)
        add(MemoCost(formatFormulas: 1))
    }

    // MARK: sheetData

    private func startInSheetData(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        if hot.pointee.strangeDepth != nil { return startStrange(element) }
        if hot.pointee.inCell {
            let name = element.name
            if name == ids.value || name == ids.formula || name == ids.inlineString {
                // deeper, as in `mc:AlternateContent`, whether it is the content depends on the reader
                if depth != 4 { problem(.unexpectedMarkup) }
                hot.pointee.cellHasContent = true
                if name == ids.value, depth == 4 {
                    hot.pointee.hasValue = true
                    if hot.pointee.isNumber {
                        hot.pointee.number.start()
                        hot.pointee.isReadingNumber = true
                    } else if hot.pointee.isString {
                        hot.pointee.string = -1
                        hot.pointee.isReadingString = true
                    }
                    hot.pointee.isInHeading = hot.pointee.isHeading
                    if hot.pointee.isError, judge != nil { return collect(.cellError) }
                    if hot.pointee.isText, verdict.google.marks.contains(.init(.frozen)) { return collect(.cellError) }
                    // with bytes the end of the element tells an empty one, without collecting every value
                    if !knowsBytes, hot.pointee.hasFormula, !hot.pointee.isText { return collect(.cellValue) }
                }
                if name == ids.inlineString, depth == 4, opening != nil {
                    inline = InlineTextCheck()
                    hot.pointee.isInText = true
                }
                if name == ids.formula {
                    return startFormula(element, at: XMLCellAddress(row: hot.pointee.row, column: hot.pointee.column))
                }
            }
            if hot.pointee.isInText {
                inline.start(depth: depth, isText: name == ids.text, isRun: name == ids.run)
            }
            if depth == 4, name != ids.value, name != ids.inlineString { hot.pointee.oddDepth = depth }
            hot.pointee.cellIsPlain = false
            return .proceed
        }
        if depth == 3, element.name == ids.cell {
            startCell(element)
        } else if depth == 2, element.name == ids.row {
            startRow(element)
        } else {
            hot.pointee.strangeDepth = depth
            if depth == 2 { problem(.unexpectedMarkup) }
            return startStrange(element)
        }
        return .proceed
    }

    /// Inside markup that is not on the path row/c, such as `mc:AlternateContent`. With a cell in it, what the row
    /// holds depends on the reader, and L2 does not count such a cell.
    private func startStrange(_ element: borrowing XMLStartElement) -> XMLDirective {
        opening?.doubtCells()
        if element.name == ids.cell || element.name == ids.row {
            problem(.unexpectedMarkup)
        } else if element.name == ids.formula {
            return startFormula(element, at: nil)
        }
        return .proceed
    }

    private func startRow(_ element: borrowing XMLStartElement) {
        let last = hot.pointee.row
        switch element.number(ids.r) {
        case .absent: hot.pointee.row = last + 1
        case .value(let number): hot.pointee.row = number
        case .invalid: problem(.rowOrder)
        }
        if let opening {
            checkOrder(of: element, opening)
            hot.pointee.isHeadingRow = opening.headings.isHeading(row: hot.pointee.row)
        }
        if hot.pointee.row <= last || hot.pointee.row > XMLCellAddress.maxRow {
            problem(.rowOrder)
            hot.pointee.row = min(hot.pointee.row, XMLCellAddress.maxRow)
        }
        hot.pointee.inRow = true
        hot.pointee.column = 0
        hot.pointee.rowHasContent = false
        hot.pointee.rowIsStyled = false
        if let text = element.text(ids.customFormat) {
            if let isStyled = XMLValues.boolean(text) {
                hot.pointee.rowIsStyled = isStyled
            } else {
                problem(.unexpectedMarkup)
            }
        }
        // the check of a copy (L2) reads both in every row, in force or not, and refuses the sheet
        if let text = element.text(ids.s) {
            if Self.isStyleNumber(text), let number = Int(text.filter { $0 != " " }) {
                use(style: number)
            } else {
                problem(.unexpectedMarkup)
            }
        }
        hot.pointee.rowCount += 1
    }

    /// Rule 35 of card A-09: only a row that does not come after all rows before it. What else is wrong with rows is no
    /// reason for Excel to refuse the workbook.
    private func checkOrder(of row: borrowing XMLStartElement, _ opening: SheetOpeningCheck) {
        let top = hot.pointee.topRow
        let written = row.number(ids.r)
        if written == .invalid { opening.doubtCells() }
        let number = written.value ?? top + 1
        if number <= top { opening.add(.cellOrder, "A\(number)") }
        // no farther than the last row: the next one may count on from here
        hot.pointee.topRow = min(max(top, number), XMLCellAddress.maxRow)
    }

    /// As `L2Tag.integer` reads it: at most ten digits, spaces around them.
    private static func isStyleNumber(_ text: String) -> Bool {
        var bytes = text.utf8[...]
        while bytes.first == 0x20 { bytes.removeFirst() }
        while bytes.last == 0x20 { bytes.removeLast() }
        return (1...10).contains(bytes.count) && bytes.allSatisfy { (0x30...0x39).contains($0) }
    }

    private func startCell(_ element: borrowing XMLStartElement) {
        let last = hot.pointee.column
        var known = 0
        switch ids.r.map({ element.cellAddress($0) }) ?? .absent {
        case .value(let cell):
            known = 1
            hot.pointee.column = cell.column
            if cell.column <= last, let opening, element.text(ids.r)?.utf8.contains(where: { $0 > 0x60 }) == false {
                opening.add(.cellOrder, cell.text)
            }
            if cell.row != hot.pointee.row {
                problem(.cellAddress)
                opening?.doubtCells()
            } else if hot.pointee.column <= last {
                problem(.cellOrder)
            }
        case .absent:
            hot.pointee.column = last + 1
            if hot.pointee.column > XMLCellAddress.maxColumn {
                problem(.cellAddress)
                hot.pointee.column = min(hot.pointee.column, XMLCellAddress.maxColumn)
            }
        case .invalid:
            known = 1
            problem(.cellAddress)
            opening?.doubtCells()
        }
        hot.pointee.inCell = true
        hot.pointee.cellHasContent = false
        switch element.number(ids.s) {
        case .absent: break
        case .value(let number):
            known += 1
            use(style: number)
            if number >= hot.pointee.formatCount { report(.lostCellFormat) }
        case .invalid:
            known += 1
            problem(.unexpectedMarkup)
        }
        hot.pointee.isError = false
        hot.pointee.isText = false
        hot.pointee.hasValue = false
        hot.pointee.hasFormula = false
        hot.pointee.isNumber = opening != nil
        hot.pointee.isString = false
        if element.attributeCount > known, let type = ids.t.flatMap({ element.shortCode($0) }) {
            known += 1
            hot.pointee.isError = type == 0x65  // e
            if hot.pointee.isError { hot.pointee.errorHasMetadata = element.has(ids.vm) }
            hot.pointee.isText = type == 0x737472  // str
            if type != 0x6E { hot.pointee.isNumber = false }  // n
            hot.pointee.isString = type == 0x73 && opening != nil  // s
        }
        if hot.pointee.isHeadingRow { startHeading(element) }
        hot.pointee.cellIsPlain = element.attributeCount == known
        if !hot.pointee.cellIsPlain { hot.pointee.cellHasContent = element.has(ids.cm) || element.has(ids.vm) }
        hot.pointee.cellCount += 1
    }

    private func startHeading(_ element: borrowing XMLStartElement) {
        guard let opening, opening.headings.isHeading(row: hot.pointee.row, column: hot.pointee.column) else { return }
        hot.pointee.isHeading = true
        let kind: HeadingCheck.Kind =
            switch element.text(ids.t) {
            case nil, "n": .number
            case "s": .string
            case "str", "inlineStr": .text
            default: .other
            }
        opening.headings.open(kind)
    }

    /// What Excel does not accept in the open cell.
    private func report(_ rule: OpeningRule) {
        opening?.add(rule, XMLCellAddress(row: hot.pointee.row, column: hot.pointee.column).text)
    }

    private func endInSheetData(depth: Int, length: Int64) {
        if let strange = hot.pointee.strangeDepth {
            if depth == strange { hot.pointee.strangeDepth = nil }
            return
        }
        switch depth {
        case 3: endCell(length: length)
        case 2: endRow()
        case 1: hot.pointee.inSheetData = false
        default:
            hot.pointee.isReadingNumber = false
            hot.pointee.isInHeading = false
            if hot.pointee.isReadingString {
                hot.pointee.isReadingString = false
                if hot.pointee.string >= hot.pointee.stringCount { report(.lostString) }
            }
            if hot.pointee.isInText { endInline(depth: depth) }
            if depth == hot.pointee.oddDepth { hot.pointee.oddDepth = nil }
        }
    }

    private func endInline(depth: Int) {
        inline.end(depth: depth)
        guard depth == 4 else { return }
        hot.pointee.isInText = false
        if inline.isTooLong { report(.longText) }
    }

    private func endCell(length: Int64) {
        hot.pointee.inCell = false
        let column = hot.pointee.column
        if hot.pointee.hasFormula || hot.pointee.isError { judgeCell() }
        if hot.pointee.isNumber, hot.pointee.number.isFault {
            report(.notNumber)
        }
        hot.pointee.number = NumberCheck()
        if hot.pointee.isHeading {
            hot.pointee.isHeading = false
            opening?.headings.close(row: hot.pointee.row, column: column)
        }
        if hot.pointee.cellHasContent {
            hot.pointee.contentCount += 1
            hot.pointee.rowHasContent = true
            hot.pointee.maxColumn = max(hot.pointee.maxColumn, column)
        } else if hot.pointee.cellIsPlain, column > 0 {
            if below[column].cells == 0 {
                belowColumns[hot.pointee.belowCount] = column
                hot.pointee.belowCount += 1
            }
            below[column].cells += 1
            below[column].bytes += length
        }
    }

    private func endRow() {
        hot.pointee.inRow = false
        guard hot.pointee.rowHasContent else {
            if hot.pointee.rowIsStyled { hot.pointee.styledRowsBelow += 1 }
            return
        }
        hot.pointee.maxRow = hot.pointee.row
        hot.pointee.styledRowsBelow = 0
        // no more work than there were empty cells
        for column in belowColumns[..<hot.pointee.belowCount] {
            above[column].cells += below[column].cells
            above[column].bytes += below[column].bytes
            below[column] = ColumnCount()
        }
        hot.pointee.belowCount = 0
    }

    private func tail() -> SheetTail {
        var found = SheetTail(cells: 0, bytes: nil, styledRows: hot.pointee.styledRowsBelow)
        var bytes: Int64 = 0
        for column in 1...XMLCellAddress.maxColumn {
            found.cells += below[column].cells
            bytes += below[column].bytes
            if column > hot.pointee.maxColumn {
                found.cells += above[column].cells
                bytes += above[column].bytes
            }
        }
        if knowsBytes { found.bytes = bytes }
        return found
    }

    // MARK: formulas of cells

    private func startFormula(_ element: borrowing XMLStartElement, at cell: XMLCellAddress?) -> XMLDirective {
        if let cell, element.depth == 4, opening?.setup.totals[cell.row]?.contains(cell.column) == true {
            opening?.add(.totalsRow, cell.text)
        }
        if hot.pointee.isHeading { opening?.headings.addFormula() }
        if hot.pointee.hasChain, let cell { opening?.chain.formula(row: cell.row, column: cell.column) }
        guard target == nil else { return .proceed }
        if words != nil { formulaDepth = element.depth }
        guard element.attributeCount > 0 else {
            formula = OpenFormula(kind: .normal, reference: nil, number: nil, cell: cell)
            return collect(.cellFormula)
        }
        let kind: FormatFormula.Kind =
            switch element.text(ids.t) {
            case nil, "normal": .normal
            case "shared": .shared
            case "array": .array
            case "dataTable": .dataTable
            default: .unknown
            }
        let hasLostInput =
            kind == .dataTable && ids.deletedInputs.contains { element.text($0).flatMap(XMLValues.boolean) == true }
        formula = OpenFormula(
            kind: kind, reference: element.text(ids.ref), number: element.number(ids.si).value, cell: cell,
            hasLostInput: hasLostInput)
        switch kind {
        case .normal, .shared: break  // a cell without `f` of its own gets nothing from a shared formula
        case .array, .dataTable, .unknown: protectRange(of: element, at: cell)
        }
        return collect(.cellFormula)
    }

    /// The formula stands in one cell and gives values to all of `f/@ref` (ECMA-376 Part 1, §18.3.1.40): a cell there
    /// that has none yet gets one with the next calculation, and needs its format then. It is no data now, so the
    /// boundary stays where it is.
    private func protectRange(of element: borrowing XMLStartElement, at cell: XMLCellAddress?) {
        guard let areas = SheetRangeText.areas(element.text(ids.ref) ?? ""), areas.count == 1, let area = areas.first
        else {
            opening?.doubtCells()
            return problem(.protectedArea)
        }
        // most array formulas fill their own cell, which is data: nothing to hold
        if let cell, area.firstRow == cell.row, area.lastRow == cell.row, area.firstColumn == cell.column,
            area.lastColumn == cell.column
        {
            return
        }
        opening?.chain.add(area)
        add(MemoCost(areas: 1))
        scan.protected.append(KeepArea(area: area, reason: .formulaRange))
    }

    private func endFormula(_ text: String) {
        guard let open = formula else { return }
        formula = nil
        if judge != nil, open.cell != nil { judgeFormula(text, open) }
        if let opening, let cell = open.cell {
            opening.formula(ofCell: cell, text, isGroup: open.kind == .shared && open.reference != nil)
        }
        let readsFormat = !text.isEmpty && FormatFormulaTest.mayReadFormat(text)
        if open.kind == .shared {
            if !text.isEmpty, open.reference != nil {
                shared.declare(open.number, readsFormat: readsFormat)
            } else if shared.use(open.number, at: open.cell) {
                add(MemoCost(areas: 1))
            }
        }
        guard readsFormat else { return }
        hold(text)
        hold(open.reference ?? "")
        add(MemoCost(formatFormulas: 1))
        sharedNumbers.append(open.number)
        scan.formatFormulas.append(
            FormatFormula(cell: open.cell, kind: open.kind, reference: open.reference, text: text))
    }

    // MARK: what the formulas say (A-08)

    private func judgeFormula(_ text: String, _ open: OpenFormula) {
        hot.pointee.hasFormula = true
        sharedNumber = nil
        if text.isEmpty {
            sharedNumber = open.number
            verdict = open.number.flatMap { sharedVerdicts[$0] } ?? FormulaVerdict()
            if open.hasLostInput { verdict.marks.insert(.brokenRef) }
        } else {
            verdict = judge?.verdict(of: text, seen: seen) ?? FormulaVerdict()
            if open.kind == .shared, let number = open.number {
                sharedVerdicts.declare(number, verdict, in: &facts)
            }
        }
    }

    /// At the end of a cell with a formula or an error: `v` may stand before `f` in a file of another program.
    private func judgeCell() {
        guard judge != nil else { return }
        let cell = XMLCellAddress(row: hot.pointee.row, column: hot.pointee.column)
        let isError = hot.pointee.isError && hot.pointee.hasValue
        if hot.pointee.hasFormula {
            facts.formulas += 1
            if !verdict.isEmpty {
                facts.add(verdict, at: cell, isShared: sharedNumber != nil)
                if let sharedNumber { sharedVerdicts.use(sharedNumber) }
            }
            if isError {
                facts.addSaved(
                    CellError(error, hasMetadata: hot.pointee.errorHasMetadata),
                    own: !verdict.marks.isDisjoint(with: .ownCause), at: cell)
            } else if !hot.pointee.hasValue, !hot.pointee.isText {
                facts.withoutValue += 1
            }
            if !error.isEmpty, !isError, CellError(error) != .other { facts.google.frozenErrors.add(cell) }
            verdict = FormulaVerdict()
        } else if isError {
            facts.kinds[.errorConstant, default: CellHits()].add(cell)
        }
        error = ""
    }

    private func judgePlace(_ formula: String, _ place: FormulaPlace?, seen: WordCollector.Seen? = nil) {
        guard let judge, let place else { return }
        let verdict = judge.verdict(of: formula, seen: seen)
        facts.places.add(verdict, at: place)
        if place == .rule, placeIsExtended, verdict.marks.contains(.brokenRef) { facts.places.brokenExtendedRules += 1 }
    }

    /// An element outside `sheetData`: which place it belongs to, and the formulas in its attributes.
    private func startPlace(_ element: borrowing XMLStartElement) {
        guard let name = element.name else { return }
        switch name {
        case ids.formatting, ids.rule, ids.extendedFormatting, ids.extendedRule:
            place = .rule
            placeIsExtended = name == ids.extendedFormatting || name == ids.extendedRule
        case ids.validation, ids.extendedValidation: place = .validation
        case ids.sparkline, ids.sparklineGroup: place = .sparkline
        default: break
        }
        if places.isText(name) { hot.pointee.placeDepth = element.depth }
        let formulas = places.attributes(of: name).filter { $0.access == .edited }
        guard !formulas.isEmpty else { return }
        element.forEachAttribute { attribute, _, value in
            if formulas.contains(where: { $0.name == attribute }) { judgePlace(value, .control) }
        }
    }

    // MARK: around sheetData

    private func startOutside(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        if judge != nil { startPlace(element) }
        if depth == 0 {
            guard element.name == ids.worksheet else {
                scan.refusal = .notWorksheet
                return .stop
            }
            return .proceed
        }
        opening?.start(element)
        // the threshold of a color scale, data bar or icon set: a formula in an attribute; x14 has it in `xm:f`
        if element.name == ids.threshold, let value = element.text(ids.thresholdValue) { noteOutside(value) }
        if element.name != nil { countFormat(element) }
        if inRule { return startInRule(element) }
        switch element.name {
        case nil: return startUnknown(element)
        case ids.sheetData:
            if depth == 1, !hot.pointee.sawSheetData {
                hot.pointee.inSheetData = true
            } else {
                problem(.unexpectedMarkup)
            }
            hot.pointee.sawSheetData = true
        case ids.formatDefaults: readDefaults(element)
        case ids.columns:
            if depth == 1 { inColumns = true } else { problem(.unexpectedMarkup) }
        case ids.column: readColumn(element)
        case ids.dimension:
            if depth == 1, let ref = element.text(ids.ref) {
                hold(ref)
                scan.dimension = ref
            }
        case ids.mergeCell: protect(element, .merge)
        case ids.hyperlink: protect(element, .hyperlink)
        case ids.validation: addInput(element.text(ids.sqref) ?? "")
        case ids.formula, ids.validationFormula1, ids.validationFormula2, ids.ruleFormula:
            return collect(.otherFormula)
        case ids.formatting: startBlock(element)
        case ids.rule: startRule(element)
        case ids.extendedFormatting:
            extendedDepth = depth
            extendedFirst = scan.formats.extended.count
            extendedAreas = nil
            extendedAreaCount = 0
        case ids.extendedRule: addExtendedRule(element)
        case ids.extendedValidation:
            validationDepth = depth
            validationAreaCount = 0
        default: return startUnknown(element)
        }
        return .proceed
    }

    /// `xm:sqref` and `xm:f` are in a namespace the reader does not name: they are told apart by their place, a child
    /// of the x14 element or something deeper ([MS-XLSX] CT_ConditionalFormatting, CT_DataValidation of x14).
    private func startUnknown(_ element: borrowing XMLStartElement) -> XMLDirective {
        if inBlock, element.depth == 2 { editBlock { $0.hasExtension = true } }
        guard let outer = extendedDepth ?? validationDepth else { return .proceed }
        switch element.namespace {
        case .spreadsheetML, .spreadsheetML2009, .markupCompatibility: return .proceed
        default: break
        }
        guard element.depth == outer + 1 else { return collect(.otherFormula) }
        return collect(extendedDepth != nil ? .extendedArea : .validationArea)
    }

    private func endOutside(depth: Int) {
        opening?.end(depth: depth)
        if hot.pointee.placeDepth == depth { hot.pointee.placeDepth = -1 }
        if inRule {
            if ruleChildDepth != nil { editRule { $0.children += ")" } }
            if ruleChildDepth == depth { ruleChildDepth = nil }
            if depth == 2 { inRule = false }
            return
        }
        if depth == 1 {
            inColumns = false
            inBlock = false
        }
        if depth == extendedDepth {
            extendedDepth = nil
            let areas = extendedAreaCount == 1 ? extendedAreas : nil
            add(MemoCost(areas: areas?.count ?? 0))  // once: the rules share the list
            for index in extendedFirst..<scan.formats.extended.count { scan.formats.extended[index].areas = areas }
            extendedAreas = nil
        }
        if depth == validationDepth {
            validationDepth = nil
            if validationAreaCount != 1 { scan.inputIsUnreadable = true }
        }
    }

    private func readDefaults(_ element: borrowing XMLStartElement) {
        guard element.depth == 1 else { return problem(.unexpectedMarkup) }
        scan.defaultColumnWidth = element.text(ids.defaultColumnWidth)
        hold(scan.defaultColumnWidth ?? "")
        for id in ids.rowDefaults {
            // a value that is no boolean keeps the rows too
            if let text = element.text(id), XMLValues.boolean(text) != false { scan.keepsBareRows = true }
        }
    }

    private func readColumn(_ element: borrowing XMLStartElement) {
        guard inColumns, element.depth == 2 else { return problem(.unexpectedMarkup) }
        let style = element.number(ids.style)
        guard let first = element.number(ids.min).value, let last = element.number(ids.max).value, first >= 1,
            first <= last, last <= XMLCellAddress.maxColumn, style != .invalid,
            scan.columns.count < XMLCellAddress.maxColumn  // more of them overlap
        else { return problem(.columns) }
        if let number = style.value { use(style: number) }
        let width = element.text(ids.width)
        let known = 2 + (style == .absent ? 0 : 1) + (width == nil ? 0 : 1)
        hold(width ?? "")
        scan.columns.append(
            SheetColumn(
                first: first, last: last, style: style.value, width: width,
                hasOtherAttributes: element.attributeCount > known))
    }

    private func sortColumns() {
        scan.columns.sort { ($0.first, $0.last) < ($1.first, $1.last) }
        if zip(scan.columns, scan.columns.dropFirst()).contains(where: { $0.last >= $1.first }) { problem(.columns) }
    }

    private func protect(_ element: borrowing XMLStartElement, _ reason: KeptReason) {
        guard let areas = SheetRangeText.areas(element.text(ids.ref) ?? "") else { return problem(.protectedArea) }
        add(MemoCost(areas: areas.count))
        scan.protected += areas.map { KeepArea(area: $0, reason: reason) }
    }

    private func addInput(_ text: String) {
        guard let areas = SheetRangeText.areas(text) else {
            scan.inputIsUnreadable = true
            return
        }
        add(MemoCost(areas: areas.count))
        scan.input += areas
    }

    /// The references outside `sheetData`; one that stands anywhere else is found by its word.
    private func countFormat(_ element: borrowing XMLStartElement) {
        let name = element.name
        let kind: DxfReferenceKind
        if name == ids.rule {
            kind = .cfRule
        } else if name == ids.colorFilter || name == ids.sortCondition {
            kind = .filter
        } else {
            return
        }
        if let text = element.text(ids.dxfID) { scan.dxfUses.add(kind, text) }
    }

    // MARK: conditional formatting

    private func startBlock(_ element: borrowing XMLStartElement) {
        guard element.depth == 1 else { return formatProblem(.unexpectedMarkup) }
        let areas = SheetRangeText.areas(element.text(ids.sqref) ?? "")
        if areas == nil { formatProblem(.unreadable) }
        let pivot = element.text(ids.pivot)
        let known = (element.has(ids.sqref) ? 1 : 0) + (pivot == nil ? 0 : 1)
        add(MemoCost(ruleTextBytes: 64, areas: areas?.count ?? 0))
        inBlock = true
        scan.formats.blocks.append(
            ConditionalBlock(
                areas: areas ?? [], isPivot: pivot.map { XMLValues.boolean($0) != false } ?? false,
                hasExtension: element.attributeCount > known))
    }

    private func startRule(_ element: borrowing XMLStartElement) {
        guard inBlock, element.depth == 2 else { return formatProblem(.unexpectedMarkup) }
        let type = element.text(ids.type)
        let priorityText = element.text(ids.priority)
        let priority = priorityText.flatMap(XMLValues.int)
        if priority == nil { formatProblem(.unreadable) }
        let attributes = attributes(ids.ruleAttributes, of: element)
        let known = attributes.count + (type == nil ? 0 : 1) + (priorityText == nil ? 0 : 1)
        add(MemoCost(rules: 1))
        hold(type ?? "")
        for attribute in attributes { hold(attribute.value) }
        inRule = true
        ruleChildDepth = nil
        editBlock {
            $0.rules.append(
                ConditionalRule(
                    type: type ?? "", priority: priority ?? 0, attributes: attributes,
                    hasExtension: element.attributeCount > known))
        }
    }

    private func startInRule(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 3 {
            if element.name == ids.ruleFormula { return collect(.ruleFormula) }
            if appendChild(element) {
                ruleChildDepth = 3
                return collect(.inRule)
            }
            editRule { $0.hasExtension = true }
        } else if ruleChildDepth != nil {
            if !appendChild(element) {
                editRule {
                    $0.hasExtension = true
                    $0.children += "("
                }
            }
        } else if element.name == ids.extendedID {
            return collect(.identifier)
        } else if element.name == ids.rule {
            formatProblem(.unexpectedMarkup)
        } else if element.name == ids.ruleFormula {
            return collect(.otherFormula)
        }
        return .proceed
    }

    /// False if the element is none of the known children of a rule.
    private func appendChild(_ element: borrowing XMLStartElement) -> Bool {
        guard let name = element.name, let child = ids.ruleChildren.first(where: { $0.id == name }) else {
            return false
        }
        let attributes = attributes(child.attributes, of: element)
        // the length in front of a value makes the text readable in one way only
        let text = attributes.reduce(into: "(" + child.label) {
            $0 += " \($1.name):\($1.value.utf8.count):\($1.value)"
        }
        hold(text)
        let hasOthers = element.attributeCount > attributes.count
        editRule {
            $0.children += text
            if hasOthers { $0.hasExtension = true }
        }
        return true
    }

    private func attributes(
        _ names: [(name: String, id: XMLNameID?)], of element: borrowing XMLStartElement
    ) -> [ConditionalRule.Attribute] {
        var found: [ConditionalRule.Attribute] = []
        for (name, id) in names {
            if let value = element.text(id) { found.append(ConditionalRule.Attribute(name: name, value: value)) }
        }
        return found
    }

    private func addExtendedRule(_ element: borrowing XMLStartElement) {
        let id = element.text(ids.identifier)
        add(MemoCost(rules: 1))
        hold(id ?? "")
        scan.formats.extended.append(
            ExtendedRule(id: id, priority: element.text(ids.priority).flatMap(XMLValues.int), areas: nil))
    }

    private func editBlock(_ body: (inout ConditionalBlock) -> Void) {
        guard !scan.formats.blocks.isEmpty else { return }
        body(&scan.formats.blocks[scan.formats.blocks.count - 1])
    }

    private func editRule(_ body: (inout ConditionalRule) -> Void) {
        editBlock { block in
            guard !block.rules.isEmpty else { return }
            body(&block.rules[block.rules.count - 1])
        }
    }
}
