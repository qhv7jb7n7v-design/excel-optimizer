// The rules of card A-09 for drawings (5, 27), for the definitions of pivot caches (6, 21, P2) and for pivot tables
// (P1). `PlaceScanner` reads these parts anyway and hands its events over.

import XLCore
import XLPackage

/// Which rules a part is for, by the relationship that leads to it.
enum PartOpeningKind: Sendable {
    case drawing, pivotCache, pivotTable

    static func all(in context: AnalysisContext) -> [PartName: PartOpeningKind] {
        var kinds: [PartName: PartOpeningKind] = [:]
        for relationship in context.graph.relationships {
            guard case .part(let part) = relationship.target else { continue }
            switch relationship.kind.rawValue {
            case "drawing": kinds[part] = .drawing
            case "pivotCacheDefinition": kinds[part] = .pivotCache
            case "pivotTable": kinds[part] = .pivotTable
            default: break
            }
        }
        return kinds
    }

    /// The names of sheets that are too long, by `NameKey`.
    static func longSheets(in context: AnalysisContext) -> Set<[UInt8]> {
        Set(
            context.sheets.entries.compactMap { entry in
                guard case .value(let name) = entry.name, OpeningText.length(of: name.value) > OpeningText.maxSheetName
                else { return nil }
                return NameKey.of(name.value)
            })
    }
}

final class PartOpeningCheck {
    private static let fillers = ["from", "to", "ext", "pos", "clientData"]
    private static let anchors = ["twoCellAnchor", "oneCellAnchor", "absoluteAnchor"]
    private static let groupParts = ["grpSpPr", "nvGrpSpPr", "cNvGrpSpPr", "cNvPr"]
    private static let flags = [
        "containsSemiMixedTypes", "containsString", "containsBlank", "containsMixedTypes", "containsDate",
        "containsNumber", "containsInteger",
    ]
    private static let bounds = ["minValue", "maxValue"]
    private static let values = ["s", "n", "m", "d", "b", "e"]
    static let names: [XMLName] =
        (anchors + fillers + ["grpSp", "nvGrpSpPr"]).map { XMLName(.spreadsheetDrawing, $0) }
        + groupParts.map { XMLName(.drawingML, $0) }
        + (["sharedItems", "worksheetSource", "location", "colFields", "field"] + values)
        .map { XMLName(.spreadsheetML, $0) }
        + (flags + bounds + ["v", "sheet", "firstHeaderRow"]).map { XMLName(nil, $0) }
        + [XMLName(.officeRelationships, "id")]

    /// Looked up once for all parts.
    struct IDs: Sendable {
        fileprivate let anchors, fillers, groupParts, values: Set<XMLNameID>
        fileprivate let group, groupHead, foreignHead, items, number, error, value: XMLNameID?
        fileprivate let source, sheet, relationship, location, headerRow, columnFields, field: XMLNameID?
        fileprivate let flags: [String: XMLNameID]

        init(_ vocabulary: XMLVocabulary) {
            func ids(_ namespace: XMLNamespace, _ names: [String]) -> Set<XMLNameID> {
                Set(names.compactMap { vocabulary.id(of: XMLName(namespace, $0)) })
            }
            anchors = ids(.spreadsheetDrawing, PartOpeningCheck.anchors)
            fillers = ids(.spreadsheetDrawing, PartOpeningCheck.fillers)
            groupParts = ids(.drawingML, PartOpeningCheck.groupParts)
            values = ids(.spreadsheetML, PartOpeningCheck.values)
            group = vocabulary.id(of: XMLName(.spreadsheetDrawing, "grpSp"))
            groupHead = vocabulary.id(of: XMLName(.spreadsheetDrawing, "nvGrpSpPr"))
            foreignHead = vocabulary.id(of: XMLName(.drawingML, "nvGrpSpPr"))
            items = vocabulary.id(of: XMLName(.spreadsheetML, "sharedItems"))
            number = vocabulary.id(of: XMLName(.spreadsheetML, "n"))
            error = vocabulary.id(of: XMLName(.spreadsheetML, "e"))
            value = vocabulary.id(of: XMLName(nil, "v"))
            source = vocabulary.id(of: XMLName(.spreadsheetML, "worksheetSource"))
            sheet = vocabulary.id(of: XMLName(nil, "sheet"))
            relationship = vocabulary.id(of: XMLName(.officeRelationships, "id"))
            location = vocabulary.id(of: XMLName(.spreadsheetML, "location"))
            headerRow = vocabulary.id(of: XMLName(nil, "firstHeaderRow"))
            columnFields = vocabulary.id(of: XMLName(.spreadsheetML, "colFields"))
            field = vocabulary.id(of: XMLName(.spreadsheetML, "field"))
            var flags: [String: XMLNameID] = [:]
            for name in PartOpeningCheck.flags + PartOpeningCheck.bounds {
                flags[name] = vocabulary.id(of: XMLName(nil, name))
            }
            self.flags = flags
        }
    }

    private struct Group {
        let depth: Int
        var headDepth: Int?
        var isWrong = false
    }

    private struct Items {
        let depth: Int
        /// What is said of the types contradicts itself.
        let isWrong: Bool
        /// The bounds of numbers next to dates: Excel writes only the dates, and refuses this without a list, too,
        /// even when it is not said that there are numbers.
        let mixesDates: Bool
        /// There are numbers, and it is not said that all of them are whole.
        let deniesWhole: Bool
        /// Excel opens a field that lists no values, whatever is said of its types.
        var hasValues = false
        var hasNumbers = false
        var allWhole = true
    }

    private(set) var facts = OpeningFacts()
    private let kind: PartOpeningKind
    private let ids: IDs
    private var anchorDepth: Int?
    private var anchorIsEmpty = true
    private var groups: [Group] = []
    private var items: Items?
    /// Names of sheets of the workbook that are too long, by `NameKey`: the one cause covers the pivot tables of them.
    private let longSheets: Set<[UInt8]>
    private var isHeaderLow = false
    private var isInColumnFields = false
    private var hasColumnField = false

    init(_ kind: PartOpeningKind, _ ids: IDs, longSheets: Set<[UInt8]>) {
        self.kind = kind
        self.ids = ids
        self.longSheets = longSheets
    }

    func start(_ element: borrowing XMLStartElement) {
        switch kind {
        case .drawing: startDrawing(element)
        case .pivotCache: startCache(element)
        case .pivotTable: startTable(element)
        }
    }

    func end(depth: Int) {
        if kind == .pivotTable {
            if depth == 1 { isInColumnFields = false }
            if depth == 0, isHeaderLow, hasColumnField { facts.add(.pivotHeader) }
            return
        }
        if depth == anchorDepth {
            anchorDepth = nil
            if anchorIsEmpty { facts.add(.emptyAnchor) }
        }
        if let group = groups.last {
            if group.headDepth == depth { groups[groups.count - 1].headDepth = nil }
            if group.depth == depth {
                if group.isWrong { facts.add(.shapeGroup) }
                groups.removeLast()
            }
        }
        if let found = items, found.depth == depth {
            let isRefused = found.isWrong || found.deniesWhole && found.hasNumbers && found.allWhole
            if found.mixesDates || found.hasValues && isRefused {
                facts.add(.pivotTypes)
            }
            items = nil
        }
    }

    // MARK: drawings

    private func startDrawing(_ element: borrowing XMLStartElement) {
        let (depth, name) = (element.depth, element.name)
        if depth == 1, let name, ids.anchors.contains(name) {
            anchorDepth = depth
            anchorIsEmpty = true
            return
        }
        guard anchorDepth != nil else { return }
        if depth == 2, !(name.map(ids.fillers.contains) ?? false) { anchorIsEmpty = false }
        guard let name else { return }
        if let group = groups.last {
            let isChild = depth == group.depth + 1
            if isChild || group.headDepth == depth - 1, ids.groupParts.contains(name) {
                groups[groups.count - 1].isWrong = true
            }
            if isChild, name == ids.groupHead || name == ids.foreignHead { groups[groups.count - 1].headDepth = depth }
        }
        if name == ids.group { groups.append(Group(depth: depth)) }
    }

    // MARK: pivot caches

    private func startCache(_ element: borrowing XMLStartElement) {
        guard let name = element.name else { return }
        if name == ids.source, element.depth == 2 {
            // the sheet of another workbook was not checked in Excel
            guard element.text(ids.relationship)?.isEmpty ?? true, let sheet = element.text(ids.sheet),
                OpeningText.length(of: sheet) > OpeningText.maxSheetName, !longSheets.contains(NameKey.of(sheet))
            else { return }
            facts.add(.longPivotSource)
        } else if name == ids.items {
            items = Items(
                depth: element.depth, isWrong: isContradictory(element), mixesDates: mixesDates(element),
                deniesWhole: deniesWhole(element))
        } else if let found = items, element.depth == found.depth + 1 {
            if ids.values.contains(name) { items?.hasValues = true }
            if name == ids.number, found.deniesWhole, found.allWhole {
                let number = OpeningText.number(element.text(ids.value)) ?? 0.5
                items?.hasNumbers = true
                items?.allWhole = number.isFinite && number.rounded(.towardZero) == number
            } else if name == ids.error, CellError.isUnknown(element.text(ids.value) ?? "") {
                facts.add(.pivotError)
            }
        }
    }

    private func flag(_ name: String, _ element: borrowing XMLStartElement, default absent: Bool = false) -> Bool {
        guard let text = element.text(ids.flags[name]), !text.isEmpty else { return absent }
        return XMLValues.boolean(text) ?? false
    }

    private func isContradictory(_ items: borrowing XMLStartElement) -> Bool {
        let hasText = flag("containsString", items, default: true)
        let hasBlank = flag("containsBlank", items)
        if !flag("containsSemiMixedTypes", items, default: true), hasText || hasBlank { return true }
        return flag("containsMixedTypes", items) && !hasText && !flag("containsDate", items)
    }

    private func mixesDates(_ items: borrowing XMLStartElement) -> Bool {
        flag("containsDate", items)
            && Self.bounds.contains { !(items.text(ids.flags[$0]) ?? "").isEmpty }
    }

    private func deniesWhole(_ items: borrowing XMLStartElement) -> Bool {
        flag("containsNumber", items) && !flag("containsInteger", items)
    }

    // MARK: pivot tables

    /// The headings of the columns start in the first two rows of the table. Excel refuses a later one as soon as the
    /// table has a column field, be it only the one of the values.
    private func startTable(_ element: borrowing XMLStartElement) {
        guard let name = element.name else { return }
        if element.depth == 1 {
            if name == ids.location {
                isHeaderLow = OpeningText.number(element.text(ids.headerRow)).map { $0 >= 2 } ?? false
            }
            isInColumnFields = name == ids.columnFields
        } else if element.depth == 2, isInColumnFields, name == ids.field {
            hasColumnField = true
        }
    }
}
