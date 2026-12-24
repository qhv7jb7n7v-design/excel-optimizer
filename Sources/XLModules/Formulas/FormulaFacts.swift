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

    static let all: [(kind: FormulaKind, mark: FormulaMarks)] = [
        (.brokenRef, .brokenRef), (.brokenName, .brokenName), (.lostLink, .lostLink), (.link, .link),
        (.linkName, .linkName), (.linkByPath, .linkByPath),
    ]
    /// The value comes from another workbook.
    static let external: FormulaMarks = [.link, .linkName, .linkByPath]
    /// An error of the cell has its cause in the cell itself.
    static let ownCause: FormulaMarks = [.brokenRef, .brokenName]
    /// What is wrong with a formula outside the cells.
    static let broken: FormulaMarks = [.brokenRef, .brokenName, .lostLink]
}

struct FormulaVerdict: Hashable, Sendable {
    var marks: FormulaMarks = []
    /// The links it goes to, each once.
    var links: [UInt32] = []

    var isEmpty: Bool { marks.isEmpty && links.isEmpty }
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

    mutating func add(_ marks: FormulaMarks, at place: FormulaPlace) {
        guard !marks.isEmpty else { return }
        for (kind, mark) in FormulaMarks.all where marks.contains(mark) {
            counts[place, default: [:]][kind, default: 0] += 1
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

    mutating func add(_ verdict: FormulaVerdict, at cell: XMLCellAddress) {
        for (kind, mark) in FormulaMarks.all where verdict.marks.contains(mark) {
            kinds[kind, default: CellHits()].add(cell)
        }
        if !verdict.marks.isDisjoint(with: .external) { external.add(cell) }
        for link in verdict.links { links[link, default: 0] += 1 }
    }

    mutating func addSaved(_ error: CellError, own: Bool, at cell: XMLCellAddress) {
        var hits = saved[error] ?? SavedErrorHits()
        hits.all.add(cell)
        if own { hits.own += 1 } else { hits.computed.add(cell) }
        saved[error] = hits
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
