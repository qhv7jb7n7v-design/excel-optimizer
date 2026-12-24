// What A-08 learns from the formulas of a workbook (card A-08, 2.1–2.5). It is gathered in the one reading of a sheet
// (`SheetScanner`) and in one reading of the other parts (`PlaceScanner`). Addresses and counts only: no text of a
// formula is kept.

import XLCore
import XLPackage

/// What one formula says of itself, by its text alone.
struct FormulaMarks: OptionSet, Hashable, Sendable {
    let rawValue: UInt32
    static let brokenRef = FormulaMarks(rawValue: 1)
    static let brokenName = FormulaMarks(rawValue: 1 << 1)
    static let lostLink = FormulaMarks(rawValue: 1 << 2)
    static let link = FormulaMarks(rawValue: 1 << 3)
    static let linkName = FormulaMarks(rawValue: 1 << 4)
    static let linkByPath = FormulaMarks(rawValue: 1 << 5)
    static let lostColumn = FormulaMarks(rawValue: 1 << 6)
    /// Beyond `FormulaLimits`: nothing else is known.
    static let unchecked = FormulaMarks(rawValue: 1 << 7)

    static let all: [(kind: FormulaKind, mark: FormulaMarks)] = [
        (.brokenRef, .brokenRef), (.brokenName, .brokenName), (.lostLink, .lostLink), (.lostColumn, .lostColumn),
        (.link, .link),
        (.linkName, .linkName), (.linkByPath, .linkByPath), (.unchecked, .unchecked),
    ]
    /// The value comes from another workbook.
    static let external: FormulaMarks = [.link, .linkName, .linkByPath]
    /// An error of the cell has its cause in the cell itself.
    static let ownCause: FormulaMarks = [.brokenRef, .brokenName, .lostColumn]
    /// What is wrong with a formula outside the cells.
    static let broken: FormulaMarks = [.brokenRef, .brokenName, .lostLink, .lostColumn]
}

struct FormulaVerdict: Hashable, Sendable {
    var marks: FormulaMarks = []
    /// The links it goes to, each once.
    var links: [UInt32] = []
    var google = GoogleVerdict()

    var isEmpty: Bool { marks.isEmpty && links.isEmpty && google.isEmpty }
}

/// Cells of one kind: how many, and the first of them in the order of the file.
struct CellHits: Sendable, Equatable {
    static let kept = 5

    private(set) var count = 0
    private(set) var first: [XMLCellAddress] = []

    mutating func add(_ cell: XMLCellAddress) {
        count += 1
        if first.count < Self.kept { first.append(cell) }
    }
}

struct SavedErrorHits: Sendable, Equatable {
    /// The formula of the cell is itself broken.
    var own = 0
    /// The error came from another cell or from the calculation.
    var computed = CellHits()
    /// Both.
    var all = CellHits()
}

/// Formulas outside the cells, by place and by what is wrong with them.
struct PlaceFacts: Sendable, Equatable {
    private(set) var counts: [FormulaPlace: [FormulaKind: Int]] = [:]
    /// `#REF!` in rules of `extLst`: RANGE-003 counts those of the main list only.
    var brokenExtendedRules = 0
    private(set) var google: [FormulaPlace: [GoogleKind: Int]] = [:]
    private(set) var googleFunctions: [FormulaPlace: [GoogleKind: Set<String>]] = [:]

    var hasUnchecked: Bool { counts.values.contains { $0[.unchecked] != nil } }

    mutating func add(_ verdict: FormulaVerdict, at place: FormulaPlace) {
        guard !verdict.isEmpty else { return }
        for (kind, mark) in FormulaMarks.all where verdict.marks.contains(mark) {
            counts[place, default: [:]][kind, default: 0] += 1
        }
        for (kind, mark) in GoogleMarks.all where verdict.google.marks.contains(mark) {
            google[place, default: [:]][kind, default: 0] += 1
            if kind.namesFunctions, !verdict.google.functions.isEmpty {
                googleFunctions[place, default: [:]][kind, default: []].formUnion(verdict.google.functions)
            }
        }
    }
}

/// Of one worksheet.
struct SheetFormulaFacts: Sendable, Equatable {
    /// Cells with a formula.
    var formulas = 0
    var withoutValue = 0
    var kinds: [FormulaKind: CellHits] = [:]
    /// Cells of any of `FormulaMarks.external`, each once.
    var external = CellHits()
    var saved: [CellError: SavedErrorHits] = [:]
    /// Cells by the number of the link.
    var links: [UInt32: Int] = [:]
    var places = PlaceFacts()
    var google = SheetGoogleFacts()

    /// - Parameter isShared: the cell uses a shared formula. Its links and functions may be thousands, and so may be the
    ///   cells: `addShared` counts them, once for all.
    mutating func add(_ verdict: FormulaVerdict, at cell: XMLCellAddress, isShared: Bool = false) {
        for (kind, mark) in FormulaMarks.all where verdict.marks.contains(mark) {
            kinds[kind, default: CellHits()].add(cell)
        }
        if !verdict.marks.isDisjoint(with: .external) { external.add(cell) }
        if !verdict.google.isEmpty { google.add(verdict.google, at: cell) }
        if !isShared { addShared(verdict, cells: 1) }
    }

    /// The links and the functions of a formula that `cells` cells have.
    mutating func addShared(_ verdict: FormulaVerdict, cells: Int) {
        guard cells > 0 else { return }
        for link in verdict.links { links[link, default: 0] += cells }
        if !verdict.google.functions.isEmpty { google.addFunctions(verdict.google, cells: cells) }
    }

    mutating func addSaved(_ error: CellError, own: Bool, at cell: XMLCellAddress) {
        var hits = saved[error] ?? SavedErrorHits()
        hits.all.add(cell)
        if own { hits.own += 1 } else { hits.computed.add(cell) }
        saved[error] = hits
    }
}

/// What GSHEET-001 says of the cells of a sheet.
struct SheetGoogleFacts: Sendable, Equatable {
    private(set) var kinds: [GoogleKind: CellHits] = [:]
    /// Cells of any of `GoogleMarks.wontOpen`, of `textFormats`, each once.
    private(set) var wontOpen = CellHits()
    private(set) var textFormats = CellHits()
    /// An error that Google saved as a text: `IFERROR` does not see it.
    var frozenErrors = CellHits()
    /// Cells by the function that is the reason; names of our lists only.
    private(set) var functions: [GoogleKind: [String: Int]] = [:]

    mutating func add(_ verdict: GoogleVerdict, at cell: XMLCellAddress) {
        for (kind, mark) in GoogleMarks.all where verdict.marks.contains(mark) {
            kinds[kind, default: CellHits()].add(cell)
        }
        if !verdict.marks.isDisjoint(with: .wontOpen) { wontOpen.add(cell) }
        if !verdict.marks.isDisjoint(with: .textFormats) { textFormats.add(cell) }
    }

    mutating func addFunctions(_ verdict: GoogleVerdict, cells: Int) {
        for (kind, mark) in GoogleMarks.all where kind.namesFunctions && verdict.marks.contains(mark) {
            for function in verdict.functions { functions[kind, default: [:]][function, default: 0] += cells }
        }
    }
}

/// The shared formulas of a sheet that say something, by `si`. Excel writes the one with the text before its users.
struct SharedVerdicts {
    private var verdicts: [Int: (verdict: FormulaVerdict, cells: Int)] = [:]

    subscript(number: Int) -> FormulaVerdict? { verdicts[number]?.verdict }

    /// One more cell with the formula of another.
    mutating func use(_ number: Int) { verdicts[number]?.cells += 1 }

    /// A new text under `number`: the cells so far had the old one.
    mutating func declare(_ number: Int, _ verdict: FormulaVerdict, in facts: inout SheetFormulaFacts) {
        guard !verdict.isEmpty || !verdicts.isEmpty else { return }
        if let old = verdicts[number] { facts.addShared(old.verdict, cells: old.cells) }
        verdicts[number] = verdict.isEmpty ? nil : (verdict, 0)
    }

    func finish(in facts: inout SheetFormulaFacts) {
        for (verdict, cells) in verdicts.values { facts.addShared(verdict, cells: cells) }
    }
}

extension XMLCellAddress {
    /// `B12`.
    var text: String {
        var letters = ""
        var rest = column
        while rest > 0 {
            letters = String(UnicodeScalar(UInt8(ascii: "A") + UInt8((rest - 1) % 26))) + letters
            rest = (rest - 1) / 26
        }
        return letters + String(row)
    }
}
