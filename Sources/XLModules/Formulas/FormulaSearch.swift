// How a formula is judged (card A-08, 2.1): by the tokens of `FormulaLexer`, never by the letters. A name is resolved by
// its scope, as Excel does it; NAME-001 matches by text, because a match too many only keeps a name there and is a
// false alarm here.

import XLCore
import XLPackage

/// The names with `#REF!` in them and the names that lead to another workbook, directly or through other names.
struct NameMarks: Sendable {
    /// One name used by the body of another.
    struct Use: Sendable {
        let user: Int
        let name: QualifiedName
    }

    private struct Key: Hashable, Sendable {
        let scope: Int32
        let text: Int
    }

    /// Definitions of the marked texts, the sound ones too: a sound local name hides a broken one of the workbook.
    private let definitions: [Key: Int]
    private let marks: [Int: FormulaMarks]
    /// Bits by the number of a text in `table`.
    private let words: [UInt64]
    let table: NameTable

    /// nil: no name is broken or leads outside, so formulas need not be searched for names.
    init?(_ table: NameTable, seeds: [Int: FormulaMarks], uses: [Use], sheets: SheetTitles) {
        guard !seeds.isEmpty else { return nil }
        var all: [Key: Int] = [:]
        for name in 0..<table.count {
            let key = Key(scope: table.scopes[name], text: Int(table.textOf[name]))
            if all[key] == nil { all[key] = name }
        }
        var users: [Int: [Int]] = [:]
        for use in uses {
            guard let text = table.text(of: use.name.word) else { continue }
            let own = table.scopes[use.user]
            guard let scopes = use.name.scopes(on: own >= 0 ? Int(own) : nil, sheets),
                let name = scopes.lazy.compactMap({ all[Key(scope: $0, text: text)] }).first
            else { continue }
            users[name, default: []].append(use.user)
        }
        var marks = seeds
        var pending = Array(seeds.keys)
        while let name = pending.popLast() {
            let mark = marks[name] ?? []
            for user in users[name] ?? [] where !(marks[user] ?? []).isSuperset(of: mark) {
                marks[user, default: []].formUnion(mark)
                pending.append(user)
            }
        }
        var words = [UInt64](repeating: 0, count: (table.textCount + 63) >> 6)
        for name in marks.keys {
            let text = Int(table.textOf[name])
            words[text >> 6] |= 1 << UInt64(text & 63)
        }
        self.table = table
        self.marks = marks
        self.words = words
        definitions = all.filter { words[$0.key.text >> 6] & 1 << UInt64($0.key.text & 63) != 0 }
    }

    /// Whether some word of the formula may be a marked name: a test before the lexer.
    func mayStand(in formula: String, scratch: inout [UInt8]) -> Bool {
        var isFound = false
        NameBody.words(of: formula) { word in
            guard !isFound, let text = table.text(ofWord: word, scratch: &scratch) else { return }
            isFound = words[text >> 6] & 1 << UInt64(text & 63) != 0
        }
        return isFound
    }

    /// - Parameter sheet: the `localSheetId` of the sheet the formula stands on; nil: none, or not known.
    func marks(of name: QualifiedName, on sheet: Int?, _ sheets: SheetTitles) -> FormulaMarks {
        guard let text = table.text(of: name.word), let scopes = name.scopes(on: sheet, sheets) else { return [] }
        for scope in scopes {
            if let found = definitions[Key(scope: scope, text: text)] { return marks[found] ?? [] }
        }
        return []
    }
}

/// `localSheetId` by the title of a sheet, without case.
struct SheetTitles: Sendable {
    private var numbers: [String: Int] = [:]

    init(_ sheets: SheetDirectory) {
        guard sheets.orderKnown else { return }
        for (index, entry) in sheets.entries.enumerated() {
            guard case .value(let title) = entry.name else { continue }
            let folded = WorkbookNames.folded(title.value)
            if numbers[folded] == nil { numbers[folded] = index }
        }
    }

    subscript(title: String) -> Int? { numbers[WorkbookNames.folded(title)] }
}

/// `Name`, `Sheet!Name` or `[0]!Name` in a formula.
struct QualifiedName: Sendable, Hashable {
    enum Prefix: Sendable, Hashable {
        case none
        /// The title without its quotes.
        case sheet(String)
        /// `[0]!`: this workbook.
        case workbook
    }

    let word: String
    let prefix: Prefix

    /// Where Excel looks for the name, in order.
    func scopes(on sheet: Int?, _ sheets: SheetTitles) -> [Int32]? {
        let local: Int? =
            switch prefix {
            case .none: sheet
            case .sheet(let title): sheets[title]
            case .workbook: nil
            }
        return (local.map { [Int32(clamping: $0)] } ?? []) + [NameTable.workbookScope]
    }

    /// The names of this workbook in a formula. A cell (`$E$9`), a column (`$E:$E`) and a function are none.
    static func all(in tokens: [FormulaToken], _ bytes: [UInt8]) -> [QualifiedName] {
        var found: [QualifiedName] = []
        var book: String?
        var title: String?
        var isAfterPrefix = false
        func text(_ token: FormulaToken) -> String { String(decoding: bytes[token.range], as: UTF8.self) }
        for token in tokens {
            if token.kind == .definedName {
                if !isAfterPrefix {
                    found.append(QualifiedName(word: text(token), prefix: .none))
                } else if book == nil || book == "0" {
                    let prefix = title.map { Prefix.sheet($0.replacing("''", with: "'")) }
                    found.append(QualifiedName(word: text(token), prefix: prefix ?? (book == nil ? .none : .workbook)))
                }
            }
            let isBang = token.kind == .syntax && bytes[token.range.upperBound - 1] == UInt8(ascii: "!")
            switch token.kind {
            case .externalIndex, .externalPath:
                book = text(token)
                title = nil
            case .sheetName: title = text(token)
            case .syntax,
                .op where !isAfterPrefix:
                break
            default:
                book = nil
                title = nil
            }
            isAfterPrefix = isBang
        }
        return found
    }
}

/// What formulas are judged against, one per workbook.
struct FormulaSearch: Sendable {
    let names: NameMarks?
    let sheets: SheetTitles
    /// By number less one: whether the link has its part. nil: the list of links could not be read.
    let links: [Bool]?
    /// The workbook comes from Google Sheets as it is (GSHEET-001).
    var isGoogleExport = false
    /// Why names and links are not known.
    let failure: PartReadError?

    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> FormulaSearch {
        try await context.memo.value(for: MemoKey<FormulaSearch>("FORMULA.search")) {
            let sheets = SheetTitles(context.sheets)
            do {
                let names = try await WorkbookNames.load(from: package, context: context)
                let targets = context.format.mainPart.map(context.graph.relationships(from:)) ?? []
                let parts = Set(targets.compactMap { if case .part = $0.target { $0.id } else { nil } })
                return FormulaSearch(
                    names: names.marks, sheets: sheets, links: names.links.map { $0.map(parts.contains) ?? false },
                    isGoogleExport: Self.isGoogleExport(names, context), failure: nil)
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return FormulaSearch(names: nil, sheets: sheets, links: nil, failure: error)
            } catch is AnalysisMemoError {
                return FormulaSearch(names: nil, sheets: sheets, links: nil, failure: .limitExceeded(.items))
            }
        }
    }
}

extension FormulaSearch {
    /// Google writes no name of its own into a file. Its root declares the namespaces of Excel for Mac, and there are no
    /// properties of an application, which Excel for Mac always writes (card GSHEET-001, 2.1).
    private static func isGoogleExport(_ names: WorkbookNames, _ context: AnalysisContext) -> Bool {
        let mac = [
            "urn:schemas-microsoft-com:mac:vml", "http://schemas.microsoft.com/office/mac/excel/2008/main",
        ]
        return mac.allSatisfy(names.rootNamespaces.contains)
            && !context.graph.relationships(from: nil).contains {
                // Transitional and Strict
                $0.kind.rawValue == "extended-properties" || $0.kind.rawValue == "extendedProperties"
            }
    }
}

/// Judges the formulas of one sheet or part.
final class FormulaJudge {
    private let search: FormulaSearch
    /// The `localSheetId` of the sheet the formulas belong to.
    private let sheet: Int?
    private var scratch: [UInt8] = []

    init(_ search: FormulaSearch, sheet: Int?) {
        self.search = search
        self.sheet = sheet
    }

    func verdict(of formula: String) -> FormulaVerdict {
        guard
            search.isGoogleExport || Self.mayTell(formula)
                || search.names?.mayStand(in: formula, scratch: &scratch) == true
        else {
            return FormulaVerdict()
        }
        let tokens = FormulaLexer.tokens(of: formula)
        let bytes = Array(formula.utf8)
        var verdict = FormulaVerdict()
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .error where Self.isLostReference(bytes[token.range]),
                .structuredColumn where Self.isLostReference(bytes[token.range]):
                verdict.marks.insert(.brokenRef)
            case .externalIndex:
                let number = UInt32(String(decoding: bytes[token.range], as: UTF8.self)) ?? .max
                guard number > 0 else { continue }
                verdict.marks.insert(.link)
                if !verdict.links.contains(number) { verdict.links.append(number) }
                if let links = search.links, number > links.count || !links[Int(number) - 1] {
                    verdict.marks.insert(.lostLink)
                }
            case .externalPath: verdict.marks.insert(.linkByPath)
            case .structuredColumn where Self.isBook(tokens, index, bytes): verdict.marks.insert(.linkByPath)
            default: break
            }
        }
        if let names = search.names {
            for name in QualifiedName.all(in: tokens, bytes) {
                verdict.marks.formUnion(names.marks(of: name, on: sheet, search.sheets))
            }
        }
        verdict.google = GoogleForms.verdict(tokens, bytes, isExport: search.isGoogleExport)
        return verdict
    }

    /// `#REF!` as a value of the formula: an apostrophe before `#` makes it the heading of a column.
    private static func isLostReference(_ text: ArraySlice<UInt8>) -> Bool {
        text.count == 5 && holds(text, "#ref!", at: text.startIndex)
    }

    /// `[Book.xlsx]Sheet!A1`, which the lexer takes for a column without a table.
    private static func isBook(_ tokens: [FormulaToken], _ index: Int, _ bytes: [UInt8]) -> Bool {
        guard index + 2 < tokens.count, case .sheetName = tokens[index + 2].kind,
            index < 2 || tokens[index - 2].kind != .tableName
        else { return false }
        let text = bytes[tokens[index].range]
        return text.indices.contains { holds(text, ".xl", at: $0) }
    }

    /// A test before the lexer: `_xludf.`, `#REF!`, `[` with a digit after it, or `[` and `.xl` somewhere.
    private static func mayTell(_ formula: String) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            var hasBracket = false
            for index in bytes.indices {
                switch bytes[index] {
                case UInt8(ascii: "#"): if holds(bytes, "#ref!", at: index) { return true }
                case UInt8(ascii: "_"): if holds(bytes, "_xludf.", at: index) { return true }
                case UInt8(ascii: "["):
                    if index + 1 < bytes.count, bytes[index + 1] &- 48 < 10 { return true }
                    hasBracket = true
                case UInt8(ascii: ".") where hasBracket: if holds(bytes, ".xl", at: index) { return true }
                default: break
                }
            }
            return false
        }
    }

    /// Without regard to case; `word` in lower case.
    private static func holds<Bytes: RandomAccessCollection>(_ bytes: Bytes, _ word: StaticString, at start: Int)
        -> Bool
    where Bytes.Element == UInt8, Bytes.Index == Int {
        guard start + word.utf8CodeUnitCount <= bytes.endIndex else { return false }
        return word.withUTF8Buffer { word in
            word.indices.allSatisfy { index in
                let byte = bytes[start + index]
                return (byte &- 65 < 26 ? byte | 0x20 : byte) == word[index]
            }
        }
    }

    /// What a body of a name says by itself, and the names it uses.
    static func seed(of body: String) -> (marks: FormulaMarks, uses: [QualifiedName]) {
        let tokens = FormulaLexer.tokens(of: body)
        let bytes = Array(body.utf8)
        var marks: FormulaMarks = []
        for token in tokens {
            switch token.kind {
            case .error where isLostReference(bytes[token.range]),
                .structuredColumn where isLostReference(bytes[token.range]):
                marks.insert(.brokenName)
            case .externalIndex where bytes[token.range].contains { $0 != UInt8(ascii: "0") }: marks.insert(.linkName)
            default: break
            }
        }
        return (marks, QualifiedName.all(in: tokens, bytes))
    }
}
