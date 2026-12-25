// Pass 0 of A-05 (design 3.2, 3): the defined names of the workbook as the resolver of `CELL` references needs
// them (RANGE-001, 2.8), and whether the workbook runs XLM, which blocks it whole. The part is read by `NameTable`.

import Foundation
import XLCore
import XLPackage

struct WorkbookNames: Sendable {
    enum Lookup: Equatable, Sendable {
        /// The text of the name.
        case found(String)
        case missing
        /// Defined twice in one scope, or its scope cannot be read: which text holds is not guessed.
        case ambiguous
    }

    private struct Key: Hashable, Sendable {
        let localSheetId: Int?
        let name: String  // folded
    }

    /// The sheet parts in tab order, the index is `localSheetId`; empty when the order is not known.
    private let sheetsInOrder: [PartName?]
    private let sheetsByName: [String: PartName?]  // folded; a nil value: two sheets of one name
    private var bodies: [Key: String?] = [:]  // a nil value: defined twice
    private var unscoped: Set<String> = []  // folded names with an unreadable `localSheetId`
    /// Texts of names that may read formatting: each of them is resolved as a formula of a cell is.
    private(set) var formulas: [String] = []
    /// All names, for the operations on names (design 4.2, 4.1).
    private(set) var table = NameTable.Builder().finished()
    /// Broken names and names that lead to another workbook, for A-08; nil: there are none.
    private(set) var marks: NameMarks?
    /// `r:id` of the `externalReference` elements in order, up to `LinkUse.limit` of them.
    private(set) var links: [String?] = []
    /// The namespaces the root of the main part declares.
    private(set) var rootNamespaces: [String] = []
    /// How many names lead to other workbooks, by the numbers of their links: whether a link is there is known later.
    private(set) var linkNumbers: [[UInt32]: Int] = [:]
    /// Names with `Table1[#REF!]`.
    private(set) var lostColumns = 0
    /// What in the names may keep Excel from opening the workbook (A-09).
    private(set) var opening = NameOpening()
    /// The names of `opening` and of `lostColumns`, by index.
    private(set) var blocking: [UInt32] = []
    private var seeds: [Int: FormulaMarks] = [:]
    /// `GET.*` or `EVALUATE` in a name, a name with `xlm`, or a macro sheet (RANGE-001, 2.8, item 7).
    private(set) var usesXLM: Bool

    init(sheets: SheetDirectory) {
        var order: [PartName?] = []
        var byName: [String: PartName?] = [:]
        for entry in sheets.entries {
            if sheets.orderKnown { order.append(entry.part) }
            guard case .value(let title) = entry.name else { continue }
            let folded = Self.folded(title.value)
            byName[folded] = byName.keys.contains(folded) ? .some(nil) : .some(entry.part)
        }
        sheetsInOrder = order
        sheetsByName = byName
        usesXLM = sheets.entries.contains { $0.kind == .macrosheet || $0.kind == .intlMacrosheet }
    }

    static func folded(_ name: String) -> String { name.lowercased() }

    /// The test before the lexer (design 3.2, 3.2): only such a text can read formatting.
    static func mayReadFormatting(_ formula: String) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            let raw = UnsafeRawBufferPointer(bytes)
            return AnchoredWord.cell.isIn(raw) || AnchoredWord.get.isIn(raw)
        }
    }

    /// The sheet of a title, without case; nil: no such sheet, or two of them.
    func part(ofSheet title: String) -> PartName? {
        sheetsByName[Self.folded(title)] ?? nil
    }

    /// The `localSheetId` of a sheet; nil also when the tab order is not known.
    func localSheetId(of part: PartName) -> Int? {
        sheetsInOrder.firstIndex(of: part)
    }

    /// The name as a formula on the sheet `localSheetId` sees it: the sheet's own first, then the workbook's.
    func lookup(_ name: String, localSheetId: Int?) -> Lookup {
        let folded = Self.folded(name)
        if unscoped.contains(folded) { return .ambiguous }
        for scope in localSheetId.map({ [$0, nil] }) ?? [nil] {
            guard let body = bodies[Key(localSheetId: scope, name: folded)] else { continue }
            return body.map { .found($0) } ?? .ambiguous
        }
        return .missing
    }

    /// - Parameter localSheetId: the attribute as written; nil: a name of the workbook.
    private mutating func define(_ name: String, localSheetId: String?, isXLM: Bool, body: String) {
        if isXLM || NameBody.callsXLM(body) { usesXLM = true }
        if Self.mayReadFormatting(body) { formulas.append(body) }
        let folded = Self.folded(name)
        var scope: Int?
        if let localSheetId {
            guard let number = XMLValues.uint32(localSheetId) else {
                unscoped.insert(folded)
                return
            }
            scope = Int(number)
        }
        let key = Key(localSheetId: scope, name: folded)
        bodies[key] = bodies.keys.contains(key) ? .some(nil) : .some(body)
    }

    /// Whether the body has a lost column.
    private mutating func judge(_ index: Int, _ body: String) -> Bool {
        let seed = FormulaJudge.seed(of: body)
        if !seed.marks.isEmpty { seeds[index] = seed.marks }
        if !seed.links.isEmpty { linkNumbers[seed.links, default: 0] += 1 }
        if seed.hasLostColumn { lostColumns += 1 }
        return seed.hasLostColumn
    }

    private mutating func add(link: String?) {
        if links.count < Int(LinkUse.limit) { links.append(link) }
    }

    private mutating func finish(
        _ table: NameTable, _ sheets: SheetDirectory, bodies: (_ each: @escaping (Int, String) -> Void) throws -> Void
    ) rethrows {
        self.table = table
        marks = try NameMarks(table, seeds: seeds, sheets: SheetTitles(sheets), bodies: bodies)
        seeds = [:]
    }

    static let memoKey = MemoKey<WorkbookNames>("RANGE.names")

    /// The names of the workbook, read once per `context`.
    ///
    /// - Throws: `PartReadError` when the main part cannot be read: the range operations are not offered then.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> WorkbookNames {
        try await context.memo.value(
            for: memoKey,
            cost: { MemoCost(formatFormulas: $0.formulas.count) },
            compute: {
                let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
                guard case .part(let workbook) = main?.target else { throw PartReadError.missing }
                let usesMacroSheets = context.graph.relationships(from: workbook).contains {
                    $0.kind == .xlMacrosheet || $0.kind == .xlIntlMacrosheet
                }
                var names = try read(package.stream(workbook), sheets: context.sheets, limits: context.limits)
                if usesMacroSheets { names.usesXLM = true }
                return names
            })
    }

    /// `source` is opened again when some name is broken or leads outside: which names use it is asked only then.
    static func read(
        _ source: @autoclosure () throws -> any ByteSource, sheets: SheetDirectory, limits: ReadLimits
    ) throws -> WorkbookNames {
        var names = WorkbookNames(sheets: sheets)
        let table = try withoutActuallyEscaping(
            { (name: NameTable.Definition) in
                names.define(name.name, localSheetId: name.localSheetId, isXLM: name.isXLM, body: name.body)
                let hasLostColumn = names.judge(name.index, name.body)
                let isAtFault = names.opening.judge(name.name, body: name.body)
                if hasLostColumn || isAtFault { names.blocking.append(UInt32(clamping: name.index)) }
            },
            do: { each in
                try NameTable.read(
                    source(), limits: limits, link: { names.add(link: $0) }, root: { names.rootNamespaces = $0 },
                    each: each)
            })
        try names.finish(table, sheets) { each in
            _ = try NameTable.read(source(), limits: limits, each: { each($0.index, $0.body) })
        }
        return names
    }
}
