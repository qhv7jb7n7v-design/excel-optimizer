// Every text and every attribute of a part, with what it is for a name of a sheet or a cell: a formula, a plain text,
// or a place nobody knows. For the repairs that have to correct or to find a name wherever it stands (8, 13).

import XLCore
import XLPackage

enum NamePlace: Sendable {
    case formula
    /// `hyperlink/@location`: a formula, but programs write it with less care.
    case location
    /// The name of a sheet and nothing else, of this workbook.
    case sheet
    /// `sheets/sheet/@name`: the sheet itself.
    case title
    /// `pivotSource/name`: `[Book.xlsx]Sheet!PivotTable1`, the sheet never in quotes.
    case pivotSource
    /// `Target` of a relationship.
    case target
    /// The name of a cell or a range: `worksheetSource/@name`, `queryTable/@name`.
    case range
    /// What a person reads: no program looks for a name in it.
    case plain
    case unknown
}

/// Where such a text stands. The names of the elements on the way may be unknown yet.
struct PlaceSite {
    let steps: [(name: XMLNameID?, index: Int)]
    /// nil: the text of the element.
    let attribute: XMLName?
    /// The cell whose formula it is; its address is nil when the sheet does not say it.
    let isCellFormula: Bool
    let cell: CellAddress?

    var path: [Int] { steps.map(\.index) }
}

/// Texts shorter than `minimum` bytes are passed over: the names that are looked for are longer.
final class PlaceWalk: XMLEventHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }

    /// Roots without a name of a sheet: texts of cells, data of other workbooks and of pivot tables.
    private static let silentRoots = ["sst", "externalLink", "pivotCacheRecords"].map(main)
    private static let plain =
        [
            "t", "v", "author", "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter",
        ].map(main) + [
            XMLName(.drawingML, "t"), XMLName(.chart, "v"), XMLName(.threadedComments, "text"),
            XMLName(nil, "font"), XMLName(nil, "div"), XMLName(nil, "p"), XMLName(nil, "span"),
        ]
    private static let cellNames = ["sheetData", "row", "c", "f", "v"].map(main)
    private static let references = ["dataRef", "worksheetSource", "rangeSet"].map(main)
    private static let others =
        ["worksheet", "sheets", "sheet", "hyperlink", "queryTable"].map(main) + [
            XMLName(.chart, "pivotSource"), XMLName(.chart, "name"),
            XMLName(.packageRelationships, "Relationship"),
        ]
    private static let attributes = ["r", "name", "sheet", "location", "Target", "Type"].map { XMLName(nil, $0) }
    private static let relationshipID = XMLName(.officeRelationships, "id")

    private static let names: [XMLName] = {
        var seen: Set<XMLName> = []
        return
            (FormulaPlaces.names + silentRoots + plain + cellNames + references + others + attributes
            + [relationshipID]).filter { seen.insert($0).inserted }
    }()
    static let vocabulary = XMLVocabulary(names)
    private static let formulas = FormulaPlaces.Lookup(vocabulary)
    private static func ids(_ names: [XMLName]) -> Set<XMLNameID> { Set(names.compactMap(vocabulary.id(of:))) }
    private static let silentIDs = ids(silentRoots)
    private static let plainIDs = ids(plain)
    private static let cellIDs = ids(cellNames)
    private static let referenceIDs = ids(references)
    private static func id(_ name: XMLName) -> XMLNameID? { vocabulary.id(of: name) }
    private static let known = (
        worksheet: id(main("worksheet")), data: id(main("sheetData")), row: id(main("row")), cell: id(main("c")),
        formula: id(main("f")), sheets: id(main("sheets")), sheet: id(main("sheet")),
        hyperlink: id(main("hyperlink")), queryTable: id(main("queryTable")),
        source: id(main("worksheetSource")), pivotSource: id(XMLName(.chart, "pivotSource")),
        pivotName: id(XMLName(.chart, "name")), relationship: id(XMLName(.packageRelationships, "Relationship"))
    )
    private static let attribute = (
        address: id(XMLName(nil, "r")), name: id(XMLName(nil, "name")), sheet: id(XMLName(nil, "sheet")),
        location: id(XMLName(nil, "location")), target: id(XMLName(nil, "Target")), type: id(XMLName(nil, "Type")),
        relationship: id(relationshipID)
    )

    private struct Open {
        let name: XMLNameID?
        let index: Int
        var children = 0
    }

    private let minimum: Int
    private let visit: (NamePlace, String, PlaceSite) -> Void
    private var open: [Open] = []
    private var cell: CellAddress?
    private var isCell = false
    /// Of the open row; nil: it says none, or no number.
    private var row: Int?
    private var isRowUnknown = false
    private var isWorksheet = false

    init(minimum: Int, visit: @escaping (NamePlace, String, PlaceSite) -> Void) {
        self.minimum = minimum
        self.visit = visit
    }

    /// Whether a name at this place is not to be read as one: the text of a formula in a cell.
    private var isCellFormula: Bool {
        isCell && open.count == 5 && open[4].name == Self.known.formula
    }

    private func site(_ attribute: XMLName? = nil) -> PlaceSite {
        PlaceSite(
            steps: open.dropFirst().map { ($0.name, $0.index) }, attribute: attribute,
            isCellFormula: attribute == nil && isCellFormula, cell: cell)
    }

    // MARK: events

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let parent = open.count - 1
        open.append(Open(name: element.name, index: parent < 0 ? 0 : open[parent].children))
        if parent >= 0 { open[parent].children += 1 }
        guard let name = element.name else {
            attributes(element, nil)
            return .proceed
        }
        if parent < 0 {
            isWorksheet = name == Self.known.worksheet
            if Self.silentIDs.contains(name) { return .stop }
        }
        if isWorksheet, Self.cellIDs.contains(name) {
            // millions of them, and no attribute of theirs has a name
            if name == Self.known.row, open.count == 3 {
                let written = Self.attribute.address.map { element.integer($0) } ?? .absent
                (row, isRowUnknown) = (written.value, written == .invalid)
            }
            if name == Self.known.cell, open.count == 4, open[1].name == Self.known.data {
                isCell = true
                cell = Self.attribute.address.flatMap { element.cellAddress($0).value }
                    .flatMap { CellAddress(row: $0.row, column: $0.column) }
                // an edit could not find it there
                if isRowUnknown || row != nil && row != cell?.row { cell = nil }
            }
            return .proceed
        }
        attributes(element, name)
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if depth == 3 { (isCell, cell) = (false, nil) }
        open.removeLast()
        return .proceed
    }

    private func attributes(_ element: borrowing XMLStartElement, _ name: XMLNameID?) {
        var found: [(id: XMLNameID?, value: String)] = []
        element.forEachAttribute { id, _, value in
            if value.utf8.count >= minimum { found.append((id, value)) }
        }
        guard !found.isEmpty else { return }
        for (id, value) in found {
            // none of the places that are corrected is without a name here
            let attribute = id.map { Self.names[Int($0.rawValue)] } ?? XMLName(nil, "")
            visit(place(of: id, element, name), value, site(attribute))
        }
    }

    private func place(
        of attribute: XMLNameID?, _ element: borrowing XMLStartElement, _ name: XMLNameID?
    ) -> NamePlace {
        guard let attribute, let name else { return .unknown }
        let (ids, known) = (Self.attribute, Self.known)
        if Self.formulas.attributes(of: name).contains(where: { $0.name == attribute && $0.access == .edited }) {
            return .formula
        }
        switch attribute {
        case ids.sheet where Self.referenceIDs.contains(name):
            // with a relationship it is a sheet of another workbook
            return ids.relationship.map { element.hasAttribute($0) } == true ? .plain : .sheet
        case ids.name:
            if name == known.sheet, open.count == 3, open[1].name == known.sheets { return .title }
            return name == known.source || name == known.queryTable ? .range : .unknown
        case ids.location where name == known.hyperlink: return .location
        case ids.target where name == known.relationship:
            // the file of another workbook
            let type = ids.type.flatMap { element.attribute($0) } ?? ""
            return type.hasSuffix("xternalLinkPath") ? .plain : .target
        default: return .unknown
        }
    }

    // MARK: texts

    var wantsTextRuns: Bool {
        guard let name = open.last?.name else { return true }
        return !Self.plainIDs.contains(name)
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        guard value.utf8.count >= minimum, let last = open.last else { return .proceed }
        var place = NamePlace.unknown
        if let name = last.name {
            if Self.formulas.isText(name) {
                place = last.children == 0 ? .formula : .unknown
            } else if name == Self.known.pivotName, open.count > 1,
                open[open.count - 2].name == Self.known.pivotSource
            {
                place = .pivotSource
            }
        }
        visit(place, value, site())
        return .proceed
    }
}

/// The names of all elements on some ways, for an edit has to say them. Only the lexer knows a name that is not in the
/// vocabulary, and it reads UTF-8.
private final class WayNames: XMLTagHandler {
    /// Every way and all that lead to it.
    let wanted: Set<[Int]>
    private(set) var names: [[Int]: String] = [:]
    private var path: [Int] = []
    private var counts: [Int] = []

    init(_ paths: Set<[Int]>) {
        var wanted: Set<[Int]> = []
        for path in paths {
            for length in 1...max(path.count, 1) { wanted.insert(Array(path.prefix(length))) }
        }
        self.wanted = wanted
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let depth = tag.depth
        path.removeSubrange(max(depth - 1, 0)...)
        counts.removeSubrange(depth...)
        if depth > 0 {
            path.append(counts[depth - 1])
            counts[depth - 1] += 1
        }
        counts.append(0)
        guard depth > 0 else { return .proceed }
        guard wanted.contains(path) else { return .skipChildren }
        names[path] = window.withBytes(tag.range) { bytes in
            let name = bytes.dropFirst().prefix { ![0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "/"), 0x3E].contains($0) }
            let local = name.lastIndex(of: UInt8(ascii: ":")).map { name[name.index(after: $0)...] } ?? name
            return String(decoding: local, as: UTF8.self)
        }
        return .proceed
    }
}

extension RepairRun {
    /// False: the part cannot be read to its end.
    func walk(_ part: PartName, _ pass: PlaceWalk) throws -> Bool {
        do {
            _ = try readXML(
                package.stream(part), vocabulary: PlaceWalk.vocabulary, limits: context.limits, handler: pass)
            return true
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return false
        }
    }

    /// The steps of the sites with their names. nil for a site: they are not known.
    func steps(of sites: [PlaceSite], in part: PartName) throws -> [[NodeStep]?] {
        let unknown = sites.filter { !$0.isCellFormula && $0.steps.contains { $0.name == nil } }.map(\.path)
        var names: [[Int]: String] = [:]
        if !unknown.isEmpty {
            let pass = WayNames(Set(unknown))
            do throws(SpliceError) {
                let stream: PartStream
                do throws(PartReadError) { stream = try package.stream(part) } catch { throw .read(error) }
                _ = try XMLTagWalk.run(
                    pass, over: stream, vocabulary: PlaceWalk.vocabulary, limits: context.limits)
                names = pass.names
            } catch {
                switch error {
                case .read(.io(let code)): throw PartReadError.io(errno: code)
                case .cancelled: throw CancellationError()
                default: break
                }
            }
        }
        return sites.map { site in
            var steps: [NodeStep] = []
            var path: [Int] = []
            for step in site.steps {
                path.append(step.index)
                guard let name = step.name.map(PlaceWalk.local) ?? names[path] else { return nil }
                steps.append(NodeStep(name, step.index))
            }
            return steps
        }
    }
}

extension PlaceWalk {
    static func local(_ id: XMLNameID) -> String { names[Int(id.rawValue)].localName }
}
