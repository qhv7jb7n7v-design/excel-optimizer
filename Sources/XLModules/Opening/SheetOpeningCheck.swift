// The rules of card A-09 for a worksheet, in the one reading `SheetScanner` makes. What stands in rows and cells is
// checked by the scanner itself, where it costs least; everything around `sheetData` is checked here.

import XLCore
import XLPackage

/// What the rules for a sheet need to know from other parts.
struct SheetOpeningSetup: Sendable {
    /// `dxf` in the styles; nil: not known, then no number is out of the list.
    var formatCount: Int?
    /// The cells of totals rows whose column says nothing of a total, by row.
    var totals: [Int: ColumnSet] = [:]
    var tables: [HeadingCheck.Table] = []
    /// The shared strings; nil: not known.
    var strings: StringOpening?
    /// The formats of cells; nil: not known.
    var cellFormatCount: Int?
    /// The cells of the calculation chain that are on the sheet (`CalcChainOpening.cells`).
    var chain: ArraySlice<ChainBlock> = []
}

final class SheetOpeningCheck {
    private enum Section { case properties, views, headers, formatting, validations, filter, other }

    let setup: SheetOpeningSetup
    private(set) var facts = OpeningFacts()
    /// The text that comes now is of a header or a footer.
    private(set) var isCounting = false

    private let ids: OpeningSheetNames.IDs
    private var section = Section.other
    /// Lists that may not be empty: their depth and whether something stands in them.
    private var lists: [(depth: Int, isEmpty: Bool)] = []
    /// Of the open rule block or validation.
    private var place: String?
    private var hasRules = false
    private var order = ElementOrder()
    private var sections = ElementOrder()
    private var filters = FilterListCheck()
    private var length = 0
    private var escapes = EscapeCount()
    private var hasLongHeader = false

    var headings: HeadingCheck
    var chain: ChainCheck
    /// The cells of the sheet are where the addresses say, all of them.
    private var isClear = true

    init(_ setup: SheetOpeningSetup, _ ids: OpeningSheetNames.IDs) {
        self.setup = setup
        headings = HeadingCheck(setup)
        chain = ChainCheck(setup.chain)
        self.ids = ids
    }

    // MARK: cells

    func add(_ rule: OpeningRule, _ place: @autoclosure () -> String) { facts.add(rule, place()) }

    /// Which cell a value or a formula belongs to is not certain: nothing is said of cells that seem to lack one.
    func doubtCells() { isClear = false }

    /// - Parameter isGroup: the formula of a group, written in its first cell.
    func formula(ofCell cell: XMLCellAddress, _ text: String, isGroup: Bool) {
        let namesSheet = isGroup && text.utf8.contains(UInt8(ascii: "!"))
        guard namesSheet || OpeningFormula.mayTell(text) else { return }
        let formula = OpeningFormula(text)
        add(formula, cell.text)
        if isGroup, formula.hasSheetReference { facts.add(.sharedFormula, cell.text) }
    }

    private func add(_ formula: OpeningFormula, _ place: @autoclosure () -> String?) {
        if formula.hasBadAddress { facts.add(.badAddress, place()) }
        if formula.hasWrongArguments { facts.add(.argumentCount, place()) }
        if formula.lacksArgument { facts.add(.missingArgument, place()) }
    }

    // MARK: around the cells

    func start(_ element: borrowing XMLStartElement) {
        let depth = element.depth
        let name = element.name
        if let list = lists.last, depth == list.depth + 1 { lists[lists.count - 1].isEmpty = false }
        if depth == 1 { open(name, element) }
        guard let name else {
            if depth == 2, section == .headers { startHeader() }
            return
        }
        if name == ids.tablePart, let id = element.text(ids.relationship) { headings.name(id) }
        if name == ids.controls || name == ids.sparklines { lists.append((depth, true)) }
        switch section {
        case .properties: if depth == 2 { order.add(ids.properties.firstIndex(of: name)) }
        case .views: if name == ids.pane { check(pane: element) }
        case .headers: if depth == 2 { startHeader() }
        case .formatting: if depth == 2, name == ids.rule { check(rule: element) }
        case .validations: if name == ids.validation { place = OpeningText.firstRange(element.text(ids.sqref)) }
        case .filter:
            switch name {
            case ids.filters: filters.open(at: depth)
            case ids.filter: filters.value(element.text(ids.value), at: depth)
            case ids.dateGroup: filters.date(at: depth)
            default: break
            }
        case .other: break
        }
    }

    private func open(_ name: XMLNameID?, _ element: borrowing XMLStartElement) {
        guard let name else {
            section = .other
            return
        }
        sections.add(ids.sections[name])
        switch name {
        case ids.sheetProperties:
            section = .properties
            order = ElementOrder()
        case ids.views: section = .views
        case ids.headers:
            section = .headers
            hasLongHeader = false
        case ids.formatting:
            section = .formatting
            hasRules = false
            place = OpeningText.firstRange(element.text(ids.sqref))
        case ids.validations: section = .validations
        case ids.autoFilter: section = .filter
        default: section = .other
        }
    }

    func end(depth: Int) {
        if let list = lists.last, list.depth == depth {
            if list.isEmpty { facts.add(.emptyList) }
            lists.removeLast()
        }
        if depth == 2, isCounting {
            isCounting = false
            if length - escapes.saved > 255 { hasLongHeader = true }
        }
        filters.close(at: depth, into: &facts)
        guard depth == 1 else { return }
        switch section {
        case .properties: if order.isWrong { facts.add(.elementOrder) }
        case .headers: if hasLongHeader { facts.add(.longHeader) }
        case .formatting: if !hasRules { facts.add(.emptyRules, place) }
        case .views, .validations, .filter, .other: break
        }
        section = .other
        place = nil
    }

    private func startHeader() {
        isCounting = true
        length = 0
        escapes = EscapeCount()
    }

    func count(_ bytes: UnsafeBufferPointer<UInt8>) {
        length += OpeningText.units(bytes)
        escapes.read(bytes)
    }

    /// The text of a formula outside the cells; `name` is its element.
    func formula(outside text: String, of name: XMLNameID?) {
        switch section {
        case .formatting: add(OpeningFormula(text), place)
        case .validations where name != nil && (name == ids.formula1 || name == ids.formula2):
            let formula = OpeningFormula(text)
            add(formula, place)
            if formula.hasTableReference { facts.add(.validationTable, place) }
            if formula.hasLostSheet { facts.add(.validationLostSheet, place) }
        default: break
        }
    }

    /// These draw without a `dxf`: Excel does not mind a number out of the list there.
    private static let withoutFormat: Set<String> = ["colorScale", "dataBar", "iconSet"]

    private func check(rule: borrowing XMLStartElement) {
        hasRules = true
        guard let count = setup.formatCount, let number = OpeningText.number(rule.text(ids.formatNumber)),
            number >= Double(count), !Self.withoutFormat.contains(rule.text(ids.ruleType) ?? "")
        else { return }
        facts.add(.missingRuleFormat, place)
    }

    /// A frozen heading cannot be a part of what is scrolled under it.
    private func check(pane: borrowing XMLStartElement) {
        guard pane.text(ids.state)?.hasPrefix("frozen") == true, let topLeft = ids.topLeft,
            let cell = pane.cellAddress(topLeft).value
        else { return }
        let columns = OpeningText.number(pane.text(ids.xSplit)) ?? 0
        let rows = OpeningText.number(pane.text(ids.ySplit)) ?? 0
        if Double(cell.column) <= columns || Double(cell.row) <= rows { facts.add(.frozenPane) }
    }

    // MARK: result

    func finish(merges: [CellArea]) throws(CancellationError) -> OpeningFacts {
        for area in try MergeOverlap.ranges(merges) { facts.add(.mergeOverlap, area.reference) }
        if sections.isWrong { facts.add(.sectionOrder) }
        headings.finish(into: &facts, isClear: isClear)
        if isClear { try chain.finish(into: &facts) }
        return facts
    }
}

/// The names `SheetScanner` adds to its vocabulary for these rules.
enum OpeningSheetNames {
    /// The children of `worksheet` in their order (ECMA-376 Part 1, 18.3.1.99).
    private static let sections = [
        "sheetPr", "dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData", "sheetCalcPr", "sheetProtection",
        "protectedRanges", "scenarios", "autoFilter", "sortState", "dataConsolidate", "customSheetViews", "mergeCells",
        "phoneticPr", "conditionalFormatting", "dataValidations", "hyperlinks", "printOptions", "pageMargins",
        "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties", "cellWatches", "ignoredErrors",
        "smartTags", "drawing", "legacyDrawing", "legacyDrawingHF", "drawingHF", "picture", "oleObjects", "controls",
        "webPublishItems", "tableParts", "extLst",
    ]

    static let all: [XMLName] =
        [
            "sheetPr", "tabColor", "outlinePr", "pageSetUpPr", "sheetViews", "pane", "headerFooter", "controls",
            "autoFilter", "filters", "filter", "dateGroupItem", "dataValidations", "tablePart",
        ].map { XMLName(.spreadsheetML, $0) } + [XMLName(.spreadsheetML2009, "sparklineGroups")]
        + ["xSplit", "ySplit", "topLeftCell", "state", "type"].map { XMLName(nil, $0) }
        + [XMLName(.officeRelationships, "id")] + sections.map { XMLName(.spreadsheetML, $0) }

    struct IDs: Sendable {
        let sheetProperties, views, pane, headers, controls, sparklines, autoFilter, filters, filter: XMLNameID?
        let dateGroup, validations, validation, formula1, formula2, formatting, rule: XMLNameID?
        let xSplit, ySplit, topLeft, state, sqref, value, formatNumber, ruleType: XMLNameID?
        let tablePart, relationship: XMLNameID?
        /// The places of the children of `worksheet`.
        let sections: [XMLNameID: Int]
        /// The children of `sheetPr` in their order.
        let properties: [XMLNameID?]

        init(_ vocabulary: XMLVocabulary) {
            func main(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(.spreadsheetML, name)) }
            func plain(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(nil, name)) }
            sheetProperties = main("sheetPr")
            properties = ["tabColor", "outlinePr", "pageSetUpPr"].map(main)
            views = main("sheetViews")
            pane = main("pane")
            headers = main("headerFooter")
            controls = main("controls")
            sparklines = vocabulary.id(of: XMLName(.spreadsheetML2009, "sparklineGroups"))
            autoFilter = main("autoFilter")
            filters = main("filters")
            filter = main("filter")
            dateGroup = main("dateGroupItem")
            validations = main("dataValidations")
            validation = main("dataValidation")
            formula1 = main("formula1")
            formula2 = main("formula2")
            formatting = main("conditionalFormatting")
            rule = main("cfRule")
            xSplit = plain("xSplit")
            ySplit = plain("ySplit")
            topLeft = plain("topLeftCell")
            state = plain("state")
            sqref = plain("sqref")
            value = plain("val")
            formatNumber = plain("dxfId")
            ruleType = plain("type")
            tablePart = main("tablePart")
            relationship = vocabulary.id(of: XMLName(.officeRelationships, "id"))
            var places: [XMLNameID: Int] = [:]
            for (place, name) in OpeningSheetNames.sections.enumerated() {
                if let id = main(name) { places[id] = place }
            }
            sections = places
        }
    }
}
