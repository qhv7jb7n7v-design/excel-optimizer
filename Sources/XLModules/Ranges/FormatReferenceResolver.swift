// Which cells the formulas of the workbook read the format of (RANGE-001, 2.8; decision Р-4 = Б). Those cells stay.
// If the cells of one such formula cannot be named exactly, RANGE-001 and RANGE-002 leave the whole workbook alone.

import XLCore
import XLPackage

/// The answer for one workbook. RANGE-003 does not depend on it.
enum FormatReferences: Sendable, Equatable {
    case resolved(FormatReferenceAreas)
    /// The finding `formatDependentFormulas`; for `limitExceeded` the finding of that name.
    case blocked(Block)

    struct Block: Sendable, Equatable {
        let reason: Reason
        /// The sheet of the formula; nil: a defined name or the workbook.
        let sheet: PartName?
    }

    enum Reason: Sendable, Equatable {
        /// `GET.*` or `EVALUATE`, or a macro sheet.
        case xlm
        /// `CELL` whose reference is missing, an expression, a name that is no plain absolute reference, …
        case unresolvedReference
        /// A formula with `CELL` that cannot be read.
        case unreadableFormula
        /// `CELL` in conditional formatting, data validation or a table.
        case outsideCells
        /// A sheet, a table or the list of names cannot be read: what its formulas look at is not known.
        case unreadablePart
        case limitExceeded
    }
}

/// Rectangles whose cells keep their format, by sheet.
struct FormatReferenceAreas: Sendable, Equatable {
    fileprivate var bySheet: [PartName: Set<CellArea>] = [:]

    var isEmpty: Bool { bySheet.isEmpty }
    var count: Int { bySheet.values.reduce(0) { $0 + $1.count } }

    /// For `SheetBasis.keep`: sorted, without repeats.
    func areas(on sheet: PartName) -> [KeepArea] {
        (bySheet[sheet] ?? []).sorted().map { KeepArea(area: $0, reason: .formatReference) }
    }
}

enum FormatReferenceResolver {
    /// What passes 0 and 1 know of one sheet.
    struct Sheet: Sendable {
        let part: PartName
        let scan: SheetScan
        var tableFormulas: [String] = []
        var tableFormulasUnknown = false
    }

    static let memoKey = MemoKey<FormatReferences>("RANGE.formatReferences")

    /// The answer for the opened workbook, worked out once. Reads every worksheet: a formula of one may look at another.
    ///
    /// Only for XML workbooks. Throws nothing but `CancellationError`: what cannot be read blocks the workbook.
    /// The limits of the workbook are asked for at every call, so a call after all other reads has the last word.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> FormatReferences {
        let found: FormatReferences
        do {
            found = try await context.memo.value(
                for: memoKey,
                cost: { if case .resolved(let areas) = $0 { MemoCost(areas: areas.count) } else { .zero } },
                compute: { try await read(from: package, context: context) })
        } catch is AnalysisMemoError {
            return .blocked(.init(reason: .limitExceeded, sheet: nil))
        }
        if await context.memo.isLimitExceeded { return .blocked(.init(reason: .limitExceeded, sheet: nil)) }
        return found
    }

    private static func read(
        from package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> FormatReferences {
        let names: WorkbookNames
        do {
            names = try await WorkbookNames.load(from: package, context: context)
        } catch is PartReadError {
            return .blocked(.init(reason: .unreadablePart, sheet: nil))
        }
        if names.usesXLM { return .blocked(.init(reason: .xlm, sheet: nil)) }

        // a sheet that lost its place in the workbook may have such formulas too
        let orphans = try await OrphanParts.load(from: package, context: context)
        if let sheet = orphans.first(root: ["worksheet", "macrosheet"]) {
            return .blocked(.init(reason: .unreadablePart, sheet: sheet))
        }
        var parts: [PartName] = []
        var unknown: [PartName] = []
        for entry in context.sheets.entries {
            guard let part = entry.part else {
                // a sheet without a part has no formulas; a part behind a relationship of another type may have
                unknown += targets(of: entry.relationshipId, context)
                continue
            }
            guard !parts.contains(part) else { continue }
            switch entry.kind {
            case .worksheet: parts.append(part)
            case .chartsheet, .dialogsheet:
                // these have no cells, if they are what the relationship says
                let expected: PartRoot = entry.kind == .chartsheet ? .chartsheet : .dialogsheet
                do {
                    guard try PartRoot.read(part, package, limits: context.limits) == expected else {
                        return .blocked(.init(reason: .unreadablePart, sheet: part))
                    }
                } catch is PartReadError {
                    return .blocked(.init(reason: .unreadablePart, sheet: part))
                }
            case .macrosheet, .intlMacrosheet: return .blocked(.init(reason: .xlm, sheet: part))
            case nil: return .blocked(.init(reason: .unreadablePart, sheet: part))
            }
        }
        if let part = unknown.first(where: { !parts.contains($0) }) {
            return .blocked(.init(reason: .unreadablePart, sheet: part))
        }
        let sheets = try await forEachPart(parts, width: context.limits.maxConcurrentPartReads) { part -> Sheet? in
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                let related = try await KeepAreas.load(sheet: part, from: package, context: context)
                return Sheet(
                    part: part, scan: scan, tableFormulas: related.tableFormulas,
                    tableFormulasUnknown: related.tableFormulasUnknown)
            } catch is PartReadError {
                return nil
            }
        }
        for (part, sheet) in zip(parts, sheets) where sheet == nil {
            return .blocked(.init(reason: .unreadablePart, sheet: part))
        }
        return try resolve(names: names, sheets: sheets.compactMap { $0 })
    }

    /// The parts the main part names by `id`, whatever the type of the relationship.
    private static func targets(of id: String?, _ context: AnalysisContext) -> [PartName] {
        guard let id, let mainPart = context.format.mainPart else { return [] }
        return context.graph.relationships(from: mainPart).compactMap {
            guard $0.id == id, case .part(let part) = $0.target else { return nil }
            return part
        }
    }

    /// The first block in the order names, sheets; within a sheet: the sheet itself, tables, formats and validation,
    /// cells.
    static func resolve(names: WorkbookNames, sheets: [Sheet]) throws -> FormatReferences {
        if names.usesXLM { return .blocked(.init(reason: .xlm, sheet: nil)) }
        var found = FormatReferenceAreas()
        func add(_ target: Target) {
            found.bySheet[target.sheet, default: []].insert(target.area)
        }
        var current: PartName?
        do throws(Refusal) {
            for body in names.formulas {
                for argument in try FormatCall.arguments(in: body) { add(try target(of: argument, in: .name, names)) }
            }
            for sheet in sheets {
                current = sheet.part
                if sheet.scan.isOverLimit { throw Refusal(.limitExceeded) }
                if sheet.scan.refusal == .notWorksheet || sheet.tableFormulasUnknown { throw Refusal(.unreadablePart) }
                // such formulas are not resolved: no workbook of the corpora has one
                for text in sheet.tableFormulas + sheet.scan.formatFormulasOutsideCells {
                    guard try FormatCall.arguments(in: text).isEmpty else { throw Refusal(.outsideCells) }
                }
                let number = names.localSheetId(of: sheet.part)
                for (index, formula) in sheet.scan.formatFormulas.enumerated() {
                    if index % 1024 == 0, Task.isCancelled { throw Refusal(nil) }
                    let arguments = try FormatCall.arguments(in: formula.text)
                    if arguments.isEmpty { continue }
                    let spread = try spread(of: formula, on: sheet.scan)
                    for argument in arguments {
                        add(try target(of: argument, in: .cell(sheet.part, localSheetId: number, spread), names))
                    }
                }
            }
        } catch {
            guard let reason = error.reason else { throw CancellationError() }
            return .blocked(.init(reason: reason, sheet: current))
        }
        return .resolved(found)
    }

    // MARK: one reference

    private struct Target {
        let sheet: PartName
        let area: CellArea
    }

    /// The cells a shared formula stands in, as shifts from the cell its text is written for.
    private struct Spread {
        let rows, columns: ClosedRange<Int>  // both hold 0
    }

    private enum Place {
        /// In the text of a defined name: only an absolute reference with its sheet means the same everywhere.
        case name
        case cell(PartName, localSheetId: Int?, Spread?)
    }

    private static func target(
        of argument: FormatCall.Argument, in place: Place, _ names: WorkbookNames
    ) throws(Refusal) -> Target {
        switch argument {
        case .missing, .expression: throw Refusal(.unresolvedReference)
        case .name(let name):
            // without the tab order a name of the sheet itself could be missed
            guard case .cell(_, let localSheetId?, _) = place,
                case .found(let body) = names.lookup(name, localSheetId: localSheetId),
                // `one` or a chain of names is not followed any further
                case .area(let sheet, let area, let isAbsolute) = FormatCall.reference(body)
            else { throw Refusal(.unresolvedReference) }
            return try target(of: .area(sheet: sheet, area, isAbsolute: isAbsolute), in: .name, names)
        case .area(let title, let area, let isAbsolute):
            let part = title.map { names.part(ofSheet: $0) }
            switch place {
            case .name:
                guard isAbsolute, let sheet = part ?? nil else { throw Refusal(.unresolvedReference) }
                return Target(sheet: sheet, area: area)
            case .cell(let own, _, let spread):
                guard let sheet = part ?? own else { throw Refusal(.unresolvedReference) }
                guard let spread, !isAbsolute else { return Target(sheet: sheet, area: area) }
                return Target(sheet: sheet, area: try shifted(area, by: spread))
            }
        }
    }

    /// The rectangle around every shift; `$` in front of one of the coordinates is not used, which only keeps more.
    private static func shifted(_ area: CellArea, by spread: Spread) throws(Refusal) -> CellArea {
        let whole = KeepAreas.wholeSheet
        let allRows = area.firstRow == whole.firstRow && area.lastRow == whole.lastRow
        let allColumns = area.firstColumn == whole.firstColumn && area.lastColumn == whole.lastColumn
        let rows = allRows ? 0...0 : spread.rows
        let columns = allColumns ? 0...0 : spread.columns
        let result = CellArea(
            firstRow: area.firstRow + rows.lowerBound, firstColumn: area.firstColumn + columns.lowerBound,
            lastRow: area.lastRow + rows.upperBound, lastColumn: area.lastColumn + columns.upperBound)
        // Excel would go on at the other edge of the sheet
        guard result.firstRow >= whole.firstRow, result.firstColumn >= whole.firstColumn,
            result.lastRow <= whole.lastRow, result.lastColumn <= whole.lastColumn
        else { throw Refusal(.unresolvedReference) }
        return result
    }

    /// nil: the text holds for the one cell it stands in (or for the array it fills).
    private static func spread(of formula: FormatFormula, on scan: SheetScan) throws(Refusal) -> Spread? {
        switch formula.kind {
        case .normal, .array: return nil
        case .dataTable, .unknown: throw Refusal(.unreadableFormula)
        case .shared: break
        }
        guard scan.cellProblem == nil, !formula.usersAreUnclear, let cell = formula.cell,
            let range = formula.reference.flatMap(KeepAreas.area), contains(range, cell.row, cell.column)
        else { throw Refusal(.unresolvedReference) }
        if let users = formula.users {
            guard contains(range, users.firstRow, users.firstColumn), contains(range, users.lastRow, users.lastColumn)
            else { throw Refusal(.unresolvedReference) }
        }
        return Spread(
            rows: (range.firstRow - cell.row)...(range.lastRow - cell.row),
            columns: (range.firstColumn - cell.column)...(range.lastColumn - cell.column))
    }

    private static func contains(_ area: CellArea, _ row: Int, _ column: Int) -> Bool {
        (area.firstRow...area.lastRow).contains(row) && (area.firstColumn...area.lastColumn).contains(column)
    }
}

/// Why the workbook is blocked; nil: the task was cancelled.
private struct Refusal: Error {
    let reason: FormatReferences.Reason?

    init(_ reason: FormatReferences.Reason?) {
        self.reason = reason
    }
}

// MARK: - the calls

/// `CELL(info_type, reference)` in the text of a formula (ECMA-376 Part 1, §18.17.7.34).
private enum FormatCall {
    enum Argument {
        /// Left out: `CELL` reads the cell changed last.
        case missing
        /// A reference to one rectangle. `sheet` as in the text, without quotes; nil: the sheet of the formula.
        case area(sheet: String?, CellArea, isAbsolute: Bool)
        case name(String)
        /// Anything else.
        case expression
    }

    /// Info types that do not read the format. `protect` reads `locked`, which is a part of the visible key. Russian
    /// Excel stores its own names; a name of another language counts as a reader (RANGE-001, 2.8).
    private static let safeTypes: Set<String> = [
        "address", "col", "row", "contents", "filename", "type", "width", "protect",
        "адрес", "столбец", "строка", "содержимое", "имяфайла", "тип", "ширина", "защита",
    ]

    private struct Piece {
        let kind: FormulaToken.Kind
        let text: String

        func isOp(_ sign: String) -> Bool { kind == .op && text == sign }
    }

    /// The second arguments of all calls that read the format; the calls inside other calls too.
    static func arguments(in formula: String) throws(Refusal) -> [Argument] {
        guard WorkbookNames.mayReadFormatting(formula) else { return [] }
        let pieces = pieces(of: formula)
        try checkReadable(pieces)
        var found: [Argument] = []
        for (index, piece) in pieces.enumerated() {
            switch piece.kind {
            case .function, .definedName, .tableName: break
            default: continue
            }
            let (name, isValue) = FormatFormulaTest.plainName(piece.text)
            // the function itself as an argument of another one: its arguments are not in the text
            if isValue, name.hasPrefix("GET.") { throw Refusal(.xlm) }
            if isValue, name == "CELL" { throw Refusal(.unresolvedReference) }
            guard let open = pieces[(index + 1)...].firstIndex(where: { $0.kind != .whitespace }),
                pieces[open].isOp("(")
            else { continue }
            if name.hasPrefix("GET.") { throw Refusal(.xlm) }
            guard name == "CELL" else { continue }
            let arguments = try split(pieces[(open + 1)...])
            if arguments.first.map(isSafeType) == true { continue }
            guard arguments.count <= 2 else { throw Refusal(.unresolvedReference) }
            found.append(arguments.count == 2 ? reference(arguments[1]) : .missing)
        }
        return found
    }

    /// The text of a defined name, `=` in front allowed.
    static func reference(_ body: String) -> Argument {
        let pieces = trimmed(pieces(of: body)[...])
        return reference(pieces.first?.isOp("=") == true ? trimmed(pieces.dropFirst()) : pieces)
    }

    private static func pieces(of formula: String) -> [Piece] {
        let bytes = Array(formula.utf8)
        return FormulaLexer.tokens(of: formula).map {
            Piece(kind: $0.kind, text: String(decoding: bytes[$0.range], as: UTF8.self))
        }
    }

    /// Everything is a token the lexer knows, strings are closed, parentheses are in pairs.
    private static func checkReadable(_ pieces: [Piece]) throws(Refusal) {
        var depth = 0
        var isInString = false
        for piece in pieces {
            if piece.kind == .other { throw Refusal(.unreadableFormula) }
            if piece.kind == .syntax, piece.text == "\"" { isInString.toggle() }
            if piece.isOp("(") { depth += 1 }
            if piece.isOp(")") { depth -= 1 }
            if depth < 0 { throw Refusal(.unreadableFormula) }
        }
        if depth != 0 || isInString { throw Refusal(.unreadableFormula) }
    }

    /// The arguments of a call, from behind its `(`; blanks around them dropped. `CELL()` has none.
    private static func split(_ pieces: ArraySlice<Piece>) throws(Refusal) -> [ArraySlice<Piece>] {
        var arguments: [ArraySlice<Piece>] = []
        var start = pieces.startIndex
        var depth = 0
        for index in pieces.indices {
            let piece = pieces[index]
            let isBrace = piece.kind == .syntax
            if piece.isOp("(") || (isBrace && piece.text == "{") {
                depth += 1
            } else if depth == 0, piece.isOp(")") {
                let last = trimmed(pieces[start..<index])
                if !arguments.isEmpty || !last.isEmpty { arguments.append(last) }
                return arguments
            } else if piece.isOp(")") || (isBrace && piece.text == "}") {
                depth -= 1
            } else if depth == 0, piece.isOp(",") {
                arguments.append(trimmed(pieces[start..<index]))
                start = index + 1
            }
        }
        throw Refusal(.unreadableFormula)
    }

    private static func trimmed(_ pieces: ArraySlice<Piece>) -> ArraySlice<Piece> {
        var pieces = pieces.drop { $0.kind == .whitespace }
        while pieces.last?.kind == .whitespace { pieces.removeLast() }
        return pieces
    }

    /// One string literal from the list.
    private static func isSafeType(_ argument: ArraySlice<Piece>) -> Bool {
        let pieces = Array(argument)
        guard pieces.count == 3, pieces[1].kind == .string else { return false }
        let type = pieces[1].text.drop { $0.isWhitespace }
        return safeTypes.contains(String(type.reversed().drop { $0.isWhitespace }.reversed()).lowercased())
    }

    /// `A6`, `$A$6:B9`, `D:D`, `5:5`, each with one sheet in front, or a name. Nothing is worked out.
    private static func reference(_ argument: ArraySlice<Piece>) -> Argument {
        var pieces = argument
        guard let first = pieces.first else { return .missing }
        if pieces.count == 1, first.kind == .definedName { return .name(first.text) }
        var sheet: String?
        if first.kind == .syntax || first.kind == .sheetName(quoted: false) {
            guard let title = takeSheet(&pieces) else { return .expression }
            sheet = title
        }
        let isRange = pieces.count == 3 && pieces.dropFirst().first?.isOp(":") == true
        guard pieces.count == 1 || isRange, pieces.first?.kind == .reference, pieces.last?.kind == .reference else {
            return .expression
        }
        let text = pieces.map(\.text).joined()
        guard let area = KeepAreas.area(text) else { return .expression }
        return .area(sheet: sheet, area, isAbsolute: isAbsolute(text))
    }

    /// `Sheet2!` or `'Sheet 2'!`. Another workbook, a path or two sheets give nil.
    private static func takeSheet(_ pieces: inout ArraySlice<Piece>) -> String? {
        let isQuoted = pieces.first?.text == "'"
        if isQuoted { pieces.removeFirst() }
        guard let name = pieces.popFirst(), name.kind == .sheetName(quoted: isQuoted) else { return nil }
        if isQuoted {
            guard pieces.popFirst()?.text == "'" else { return nil }
        }
        guard pieces.popFirst()?.text == "!" else { return nil }
        guard isQuoted else { return name.text }
        var title = ""
        var isPair = false
        for character in name.text.unicodeScalars {
            isPair = character == "'" && !isPair
            if !isPair { title.unicodeScalars.append(character) }
        }
        return title
    }

    /// `$` in front of every column and every row.
    private static func isAbsolute(_ reference: String) -> Bool {
        var previous: Character = ":"
        for character in reference {
            let startsPart =
                character.isLetter ? !previous.isLetter : character.isNumber ? !previous.isNumber : false
            if startsPart, previous != "$" { return false }
            previous = character
        }
        return true
    }
}
