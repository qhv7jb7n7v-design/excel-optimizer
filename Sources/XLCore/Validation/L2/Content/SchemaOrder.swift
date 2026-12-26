/// The order of the children of an element as ECMA-376 has it (part 1, annex A).
enum SchemaOrder {
    /// Whether the children stand in it in this order. Those the schema does not know, `mc:AlternateContent` among
    /// them, stay behind the one they followed: nothing tells another place.
    static func isRight(_ element: ObservedElement, _ order: [Int]) -> Bool {
        guard let names = lists[element.name], element.isNamed(.spreadsheetML, element.name) else { return false }
        let ranks = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let children = element.children
        guard order.sorted() == Array(children.indices) else { return false }
        func rank(_ index: Int) -> Int? {
            children[index].isNamed(.spreadsheetML, children[index].name) ? ranks[children[index].name] : nil
        }
        var last = -1
        for (place, index) in order.enumerated() {
            guard let rank = rank(index) else {
                guard place == 0 ? index == 0 : order[place - 1] == index - 1 else { return false }
                continue
            }
            guard rank >= last else { return false }
            last = rank
        }
        return true
    }

    /// Whether a new child of this name may stand before this one.
    static func isRight(_ name: String, in element: ObservedElement, before index: Int) -> Bool {
        guard let names = lists[element.name], let own = names.firstIndex(of: name) else { return false }
        return element.children.enumerated().allSatisfy { place, child in
            names.firstIndex(of: child.name).map { place < index ? $0 <= own : $0 >= own } ?? true
        }
    }

    private static let lists: [String: [String]] = [
        // CT_Worksheet, 18.3.1.99
        "worksheet": [
            "sheetPr", "dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData", "sheetCalcPr",
            "sheetProtection", "protectedRanges", "scenarios", "autoFilter", "sortState", "dataConsolidate",
            "customSheetViews", "mergeCells", "phoneticPr", "conditionalFormatting", "dataValidations", "hyperlinks",
            "printOptions", "pageMargins", "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties",
            "cellWatches", "ignoredErrors", "smartTags", "drawing", "legacyDrawing", "legacyDrawingHF", "drawingHF",
            "picture", "oleObjects", "controls", "webPublishItems", "tableParts", "extLst",
        ],
        // CT_Chartsheet, 18.3.1.12
        "chartsheet": [
            "sheetPr", "sheetViews", "sheetProtection", "customSheetViews", "pageMargins", "pageSetup", "headerFooter",
            "drawing", "legacyDrawing", "legacyDrawingHF", "drawingHF", "picture", "webPublishItems", "extLst",
        ],
        // CT_SheetPr, 18.3.1.82
        "sheetPr": ["tabColor", "outlinePr", "pageSetUpPr"],
        // CT_Workbook, 18.2.27
        "workbook": [
            "fileVersion", "fileSharing", "workbookPr", "workbookProtection", "bookViews", "sheets", "functionGroups",
            "externalReferences", "definedNames", "calcPr", "oleSize", "customWorkbookViews", "pivotCaches",
            "smartTagPr", "smartTagTypes", "webPublishing", "fileRecoveryPr", "webPublishObjects", "extLst",
        ],
        // CT_Stylesheet, 18.8.39
        "styleSheet": [
            "numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "cellStyles", "dxfs", "tableStyles",
            "colors", "extLst",
        ],
        // CT_Dxf, 18.8.14
        "dxf": ["font", "numFmt", "fill", "alignment", "border", "protection", "extLst"],
        // CT_Font, 18.8.22: a choice in the schema; this is how Excel writes and wants it
        "font": [
            "b", "i", "strike", "condense", "extend", "outline", "shadow", "u", "vertAlign", "sz", "color", "name",
            "family", "charset", "scheme",
        ],
        // CT_Table, 18.5.1.2
        "table": ["autoFilter", "sortState", "tableColumns", "tableStyleInfo", "extLst"],
        // CT_Filters, 18.3.2.8
        "filters": ["filter", "dateGroupItem"],
    ]
}
