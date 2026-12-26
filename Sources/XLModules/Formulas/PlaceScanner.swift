// Formulas in the parts other than the sheets (card A-08, 2.4): charts, tables, shapes, controls, pivots. The places are
// those of `FormulaPlaces`; the element says which place it is, not the name or the type of the part.

import XLCore
import XLPackage

/// What one part besides the sheets holds.
struct PartFormulas: Sendable {
    let part: PartName
    /// nil: the part could not be read.
    let facts: PlaceFacts?
    /// What may keep Excel from opening the workbook (A-09), of drawings, pivot caches and pivot tables.
    var opening = OpeningFacts()
}

enum PlaceScanner {
    /// The parts with something to say and those that could not be read, in the order of the package.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> [PartFormulas] {
        try await context.memo.value(for: MemoKey<[PartFormulas]>("FORMULA.places")) {
            let search = try await FormulaSearch.load(from: package, context: context)
            let sheets = Set(UseScanner.worksheets(context))
            let kinds = MentionParts(package, context)
            let main = context.format.mainPart
            let parts = try context.index.parts.filter { part in
                try part != main && !sheets.contains(part) && kinds.reading(of: part) == .document
            }
            let limits = context.limits
            let opened = PartOpeningKind.all(in: context)
            let longSheets = PartOpeningKind.longSheets(in: context)
            return try await forEachPart(parts, width: limits.maxConcurrentPartReads) { part -> PartFormulas? in
                let sheet: Int? =
                    if case .sheet(let owner) = context.ownership.owner(of: part) {
                        search.sheets.number(of: owner)
                    } else {
                        nil
                    }
                let opening = opened[part].map {
                    PartOpeningCheck($0, PlacePass.openingIDs, longSheets: longSheets)
                }
                let facts = try UseScanner.read(part, package) {
                    let pass = PlacePass(FormulaJudge(search, sheet: sheet), opening)
                    _ = try readXML(package.stream(part), vocabulary: pass.vocabulary, limits: limits, handler: pass)
                    return pass.facts
                }
                guard facts != nil else { return PartFormulas(part: part, facts: nil) }
                let found = opening?.facts ?? OpeningFacts()
                if facts == PlaceFacts(), found == OpeningFacts() { return nil }
                return PartFormulas(part: part, facts: facts, opening: found)
            }.compactMap { $0 }
        }
    }
}

private final class PlacePass: XMLEventHandler {
    private static let names = FormulaPlaces.names + UseScanner.silentRoots
    private static let vocabulary = XMLVocabulary(names)
    /// For drawings, pivot caches and pivot tables only. The names in front have the same numbers in both.
    private static let openingVocabulary = XMLVocabulary(names + PartOpeningCheck.names)
    static let openingIDs = PartOpeningCheck.IDs(openingVocabulary)
    private static let lookup = FormulaPlaces.Lookup(vocabulary)
    private static let silent = Set(UseScanner.silentRoots.compactMap(vocabulary.id(of:)))
    /// A place for every element of `FormulaPlaces` that stands outside the sheets.
    private static let places: [XMLNameID: FormulaPlace] = {
        var places: [XMLNameID: FormulaPlace] = [:]
        func place(of name: XMLName) -> FormulaPlace? {
            switch (name.namespace, name.localName) {
            case (.chart, _), (.chart2012, _), (.chartEx, _): .chart
            case (.spreadsheetML, "calculatedColumnFormula"), (.spreadsheetML, "totalsRowFormula"): .table
            case (.vmlExcel, _), (.spreadsheetML2009, "formControlPr"), (.spreadsheetML, "controlPr"): .control
            case (.spreadsheetDrawing, _), (.chartDrawing, _): .shape
            case (.spreadsheetML, "cacheField"), (.spreadsheetML, "calculatedItem"): .pivot
            default: nil
            }
        }
        for name in FormulaPlaces.texts + FormulaPlaces.elementsWithAttributes {
            if let id = vocabulary.id(of: name) { places[id] = place(of: name) }
        }
        return places
    }()

    private(set) var facts = PlaceFacts()
    private let judge: FormulaJudge
    private var open: (depth: Int, place: FormulaPlace)?
    private let opening: PartOpeningCheck?

    init(_ judge: FormulaJudge, _ opening: PartOpeningCheck?) {
        self.judge = judge
        self.opening = opening
    }

    var vocabulary: XMLVocabulary { opening == nil ? Self.vocabulary : Self.openingVocabulary }

    var wantsTextRuns: Bool { open != nil }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        opening?.start(element)
        guard let name = element.name else { return .proceed }
        if element.depth == 0, Self.silent.contains(name) { return .stop }
        guard let place = Self.places[name] else { return .proceed }
        if Self.lookup.isText(name) { open = (element.depth, place) }
        let formulas = Self.lookup.attributes(of: name).filter { $0.access == .edited }
        if !formulas.isEmpty {
            element.forEachAttribute { attribute, _, value in
                if formulas.contains(where: { $0.name == attribute }) {
                    facts.add(judge.verdict(of: value), at: place)
                }
            }
        }
        return .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if let open, open.depth == depth { facts.add(judge.verdict(of: value), at: open.place) }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if open?.depth == depth { open = nil }
        opening?.end(depth: depth)
        return .proceed
    }
}
