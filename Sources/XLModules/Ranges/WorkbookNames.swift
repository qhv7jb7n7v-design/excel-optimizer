// Pass 0 of A-05 (design 3.2, 3): the defined names of the workbook as the resolver of `CELL` references needs
// them (RANGE-001, 2.8), and whether the workbook runs XLM, which blocks it whole.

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
        let lower = formula.lowercased()
        return lower.contains("cell") || lower.contains("get.")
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
    fileprivate mutating func define(_ name: String, localSheetId: String?, isXLM: Bool, body: String) {
        if isXLM || Self.usesXLMFunction(body) { usesXLM = true }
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

    /// As the reference reads it: also inside a string, which blocks more than it must, never less.
    private static func usesXLMFunction(_ body: String) -> Bool {
        guard mayReadFormatting(body) || body.lowercased().contains("evaluate") else { return false }
        return body.range(
            of: #"(?<![\w.])(?:GET\.[A-Z.]+|EVALUATE)\s*\("#, options: [.regularExpression, .caseInsensitive]) != nil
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

    static func read(_ source: some ByteSource, sheets: SheetDirectory, limits: ReadLimits) throws -> WorkbookNames {
        let handler = DefinedNamesHandler(WorkbookNames(sheets: sheets))
        _ = try readXML(source, vocabulary: DefinedNamesHandler.vocabulary, limits: limits, handler: handler)
        if handler.isOverLimit { throw PartReadError.limitExceeded(.items) }
        return handler.names
    }
}

private final class DefinedNamesHandler: XMLEventHandler {
    private static let definedName = XMLName(.spreadsheetML, "definedName")
    private static let name = XMLName(nil, "name")
    private static let localSheetId = XMLName(nil, "localSheetId")
    private static let xlm = XMLName(nil, "xlm")
    static let vocabulary = XMLVocabulary([definedName, name, localSheetId, xlm])

    private(set) var names: WorkbookNames
    private(set) var isOverLimit = false
    private var open: (name: String, localSheetId: String?, isXLM: Bool)?
    private var held = Kept()

    init(_ names: WorkbookNames) {
        self.names = names
    }

    private func attribute(_ name: XMLName, of element: borrowing XMLStartElement) -> String? {
        Self.vocabulary.id(of: name).flatMap { element.attribute($0) }
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, element.name == Self.vocabulary.id(of: Self.definedName) else { return .proceed }
        open = (
            attribute(Self.name, of: element) ?? "", attribute(Self.localSheetId, of: element),
            // a value nobody can read counts as XLM
            attribute(Self.xlm, of: element).map { XMLValues.boolean($0) ?? true } ?? false
        )
        return .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let definition = open else { return .proceed }
        open = nil
        held.add(definition.name)
        held.add(value)
        guard !held.exceeds(KeptLimits.definedNames) else {
            isOverLimit = true
            return .stop
        }
        names.define(definition.name, localSheetId: definition.localSheetId, isXLM: definition.isXLM, body: value)
        return .proceed
    }
}
