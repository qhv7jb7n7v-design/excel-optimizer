// How a formula is judged (card A-08, 2.1): by the tokens of `FormulaLexer`, never by the letters. A name is resolved by
// its scope, as Excel does it; NAME-001 matches by text, because a match too many only keeps a name there and is a
// false alarm here.

import XLCore
import XLPackage

/// The names with `#REF!` in them and the names that lead to another workbook, directly or through other names.
struct NameMarks: Sendable {
    /// One name used by the body of another, both by their index in the table.
    private struct Use {
        let name: Int32
        let user: Int32
    }

    private struct Key: Hashable, Sendable {
        let scope: Int32
        let text: Int
    }

    /// Definitions of the marked texts, the sound ones too: a sound local name hides a broken one of the workbook.
    private let definitions: [Key: Int]
    private let marks: [Int: FormulaMarks]
    /// Bits by the number of a text in `table`.
    let words: [UInt64]
    let table: NameTable

    /// nil: no name is broken or leads outside, so formulas need not be searched for names.
    ///
    /// `bodies` hands over the index and the body of every name once more. It is asked only when there is something to
    /// look for: what every name of a large workbook uses takes more memory than the names themselves.
    init?(
        _ table: NameTable, seeds: [Int: FormulaMarks], sheets: SheetTitles,
        bodies: (_ each: @escaping (Int, String) -> Void) throws -> Void
    ) rethrows {
        guard !seeds.isEmpty else { return nil }
        var all: [Key: Int] = [:]
        for name in 0..<table.count {
            let key = Key(scope: table.scopes[name], text: Int(table.textOf[name]))
            if all[key] == nil { all[key] = name }
        }
        var uses: [Use] = []
        try bodies { user, body in
            guard user < table.count else { return }
            let own = table.scopes[user]
            var used: Set<Int> = []
            for name in FormulaJudge.names(in: body) {
                guard let text = table.text(of: name.word),
                    let scopes = name.scopes(on: own >= 0 ? Int(own) : nil, sheets),
                    let found = scopes.lazy.compactMap({ all[Key(scope: $0, text: text)] }).first,
                    used.insert(found).inserted
                else { continue }
                uses.append(Use(name: Int32(found), user: Int32(user)))
            }
        }
        uses.sort { $0.name < $1.name }
        /// The users of a name stand together: where they start.
        var starts: [Int32: Int] = [:]
        for (index, use) in uses.enumerated() where index == 0 || uses[index - 1].name != use.name {
            starts[use.name] = index
        }
        var marks = seeds
        var pending = Array(seeds.keys)
        while let name = pending.popLast() {
            let mark = marks[name] ?? []
            guard let start = starts[Int32(name)] else { continue }
            for use in uses[start...].prefix(while: { $0.name == name }) {
                let user = Int(use.user)
                guard !(marks[user] ?? []).isSuperset(of: mark) else { continue }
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

    /// Whether some word of the formula may be a marked name: a test before the lexer, which may say yes too often
    /// and never no. Headings of columns in `[…]`, strings, `E` of `$E:$E` and functions are not names; in large books
    /// they stand in most formulas.
    func mayStand(in formula: String, scratch: inout [UInt8]) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            var index = 0
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if depth > 0 {
                    switch byte {
                    case UInt8(ascii: "'"): index += 1  // the next one stands for itself
                    case UInt8(ascii: "["): depth += 1
                    case UInt8(ascii: "]"): depth -= 1
                    default: break
                    }
                    index += 1
                    continue
                }
                if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    guard let close = bytes[(index + 1)...].firstIndex(of: byte) else { return true }
                    index = close + 1
                    // a title with nothing after it is none
                    if byte == UInt8(ascii: "'"), index == bytes.count || !"!'".utf8.contains(bytes[index]) {
                        return true
                    }
                    continue
                }
                guard FormulaLexer.isNameByte(byte) else {
                    if byte == UInt8(ascii: "[") { depth = 1 }
                    index += 1
                    continue
                }
                let start = index
                while index < bytes.count, FormulaLexer.isNameByte(bytes[index]) {
                    // C2, E1…E3: a blank of Unicode may end the word
                    if bytes[index] == 0xC2 || 0xE1...0xE3 ~= bytes[index] { return true }
                    index += 1
                }
                if index < bytes.count, bytes[index] == UInt8(ascii: "(") { continue }
                if Self.isColumn(start..<index, bytes) { continue }
                let word = UnsafeBufferPointer(rebasing: bytes[start..<index])
                if let text = table.text(ofWord: word, scratch: &scratch),
                    words[text >> 6] & 1 << UInt64(text & 63) != 0
                {
                    return true
                }
            }
            // a bracket left open: whatever the lexer says
            return depth > 0
        }
    }

    /// A side of `$E:$E` or `E:F`, with nothing around that could make it something else.
    private static func isColumn(_ word: Range<Int>, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let dollar = UInt8(ascii: "$")
        let colon = UInt8(ascii: ":")
        func isLetters(_ word: Range<Int>) -> Bool {
            1...3 ~= word.count && bytes[word].allSatisfy { ($0 | 0x20) &- 97 < 26 }
        }
        /// The word that starts, or ends, at `edge`.
        func after(_ edge: Int) -> Range<Int> {
            var end = edge
            while end < bytes.count, FormulaLexer.isNameByte(bytes[end]) { end += 1 }
            return edge..<end
        }
        func before(_ edge: Int) -> Range<Int> {
            var start = edge
            while start > 0, FormulaLexer.isNameByte(bytes[start - 1]) { start -= 1 }
            return start..<edge
        }
        func withDollar(_ word: Range<Int>) -> Int {
            word.lowerBound > 0 && bytes[word.lowerBound - 1] == dollar ? word.lowerBound - 1 : word.lowerBound
        }
        guard isLetters(word) else { return false }
        let first: Range<Int>
        let second: Range<Int>
        if word.upperBound < bytes.count, bytes[word.upperBound] == colon {
            let next = word.upperBound + 1
            first = word
            second = after(next < bytes.count && bytes[next] == dollar ? next + 1 : next)
            guard isLetters(second) else { return false }
        } else {
            let start = withDollar(word)
            guard start > 0, bytes[start - 1] == colon else { return false }
            first = before(start - 1)
            second = word
            guard isLetters(first) else { return false }
        }
        let start = withDollar(first)
        return
            (start == 0
            || !(FormulaLexer.isNameByte(bytes[start - 1]) || ":#$'\"]".utf8.contains(bytes[start - 1])))
            && (second.upperBound == bytes.count || !":!([$#'\"".utf8.contains(bytes[second.upperBound]))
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

/// `localSheetId` by the title of a sheet, without case, and by its part.
struct SheetTitles: Sendable {
    private var numbers: [String: Int] = [:]
    private var parts: [PartName: Int] = [:]

    init(_ sheets: SheetDirectory) {
        guard sheets.orderKnown else { return }
        for (index, entry) in sheets.entries.enumerated() {
            if let part = entry.part, parts[part] == nil { parts[part] = index }
        }
        for (index, entry) in sheets.entries.enumerated() {
            guard case .value(let title) = entry.name else { continue }
            let folded = WorkbookNames.folded(title.value)
            if numbers[folded] == nil { numbers[folded] = index }
        }
    }

    subscript(title: String) -> Int? { numbers[WorkbookNames.folded(title)] }

    func number(of part: PartName) -> Int? { parts[part] }
}

extension SheetDirectory {
    /// The first entry of every part. For a search per part: there may be thousands of both.
    var entriesByPart: [PartName: SheetEntry] {
        Dictionary(
            entries.compactMap { entry in entry.part.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
    }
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

/// What the body of one name says by itself.
struct NameSeed: Sendable, Equatable {
    var marks: FormulaMarks = []
    /// The links it goes to, each once, by number.
    var links: [UInt32] = []
    var hasLostColumn = false
}

/// Names that keep Excel from opening the workbook, used or not (checked in Excel, 24.12.2026).
struct LostNames: Sendable, Equatable {
    var links = 0
    var columns = 0
}

/// What formulas are judged against, one per workbook.
struct FormulaSearch: Sendable {
    let names: NameMarks?
    let sheets: SheetTitles
    /// By number less one: whether the link has its part. nil: the list of links could not be read.
    let links: [Bool]?
    var lostNames = LostNames()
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
                let links = names.links.map { $0.map(parts.contains) ?? false }
                var lost = LostNames(columns: names.lostColumns)
                for (numbers, count) in names.linkNumbers where numbers.contains(where: { isLost($0, links) }) {
                    lost.links += count
                }
                return FormulaSearch(
                    names: names.marks, sheets: sheets, links: links, lostNames: lost,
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
    /// Whether `[number]` leads nowhere; a number is never 0 here, that is the workbook itself.
    static func isLost(_ number: UInt32, _ links: [Bool]) -> Bool {
        number > links.count || !links[Int(number) - 1]
    }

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

    /// The texts of names that tell something, for `WordCollector` to watch: it takes every formula apart anyway.
    var watched: [UInt64] { search.names?.words ?? [] }

    /// - Parameter seen: what `WordCollector` found out about this formula.
    func verdict(of formula: String, seen: WordCollector.Seen? = nil) -> FormulaVerdict {
        guard
            search.isGoogleExport || Self.mayTell(formula)
                || (seen?.mayName != false && search.names?.mayStand(in: formula, scratch: &scratch) == true)
        else {
            return FormulaVerdict()
        }
        var verdict = FormulaVerdict()
        guard FormulaLimits.fits(formula) else {
            verdict.marks = .unchecked
            return verdict
        }
        let tokens = seen?.tokens ?? FormulaLexer.tokens(of: formula)
        let bytes = Array(formula.utf8)
        guard FormulaLimits.fits(tokens, bytes) else {
            verdict.marks = .unchecked
            return verdict
        }
        var links: Set<UInt32> = []
        /// `_xludf.` and the wrapper of Google both start with `_`.
        var mayBeGoogle = search.isGoogleExport
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .error where Self.isLostReference(bytes[token.range]): verdict.marks.insert(.brokenRef)
            case .structuredColumn where Self.isLostReference(bytes[token.range]):
                // `[#REF!]Sheet1!A1` is a lost workbook, not a column
                verdict.marks.insert(Self.hasSheet(tokens, after: index) ? .brokenRef : .lostColumn)
            case .externalIndex:
                let number = UInt32(String(decoding: bytes[token.range], as: UTF8.self)) ?? .max
                guard number > 0 else { continue }
                verdict.marks.insert(.link)
                if links.insert(number).inserted { verdict.links.append(number) }
                if let links = search.links, FormulaSearch.isLost(number, links) {
                    verdict.marks.insert(.lostLink)
                }
            case .externalPath: verdict.marks.insert(.linkByPath)
            case .function where bytes[token.range.lowerBound] == UInt8(ascii: "_"):
                let text = bytes[token.range]
                if text.indices.contains(where: { Self.holds(text, "_xludf.", at: $0) }) { mayBeGoogle = true }
            case .structuredColumn where Self.isBook(tokens, index, bytes): verdict.marks.insert(.linkByPath)
            default: break
            }
        }
        if let names = search.names {
            for name in QualifiedName.all(in: tokens, bytes) {
                verdict.marks.formUnion(names.marks(of: name, on: sheet, search.sheets))
            }
        }
        if mayBeGoogle { verdict.google = GoogleForms.verdict(tokens, bytes, isExport: search.isGoogleExport) }
        return verdict
    }

    /// `#REF!` as a value of the formula: an apostrophe before `#` makes it the heading of a column.
    private static func isLostReference(_ text: ArraySlice<UInt8>) -> Bool {
        text.count == 5 && holds(text, "#ref!", at: text.startIndex)
    }

    /// A sheet after the `]` that closes the bracket of this token.
    private static func hasSheet(_ tokens: [FormulaToken], after index: Int) -> Bool {
        if index + 2 < tokens.count, case .sheetName = tokens[index + 2].kind { return true }
        return false
    }

    /// `[Book.xlsx]Sheet!A1`, which the lexer takes for a column without a table.
    private static func isBook(_ tokens: [FormulaToken], _ index: Int, _ bytes: [UInt8]) -> Bool {
        guard hasSheet(tokens, after: index), index < 2 || tokens[index - 2].kind != .tableName else { return false }
        let text = bytes[tokens[index].range]
        return text.indices.contains { holds(text, ".xl", at: $0) }
    }

    /// A test before the lexer: `_xludf.`, `#REF!`, `[` with a digit after it, or `.xl` between `[` and `]`.
    private static func mayTell(_ formula: String) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            var hasBracket = false
            for index in firstSign(in: bytes)..<bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "#"): if holds(bytes, "#ref!", at: index) { return true }
                case UInt8(ascii: "_"): if holds(bytes, "_xludf.", at: index) { return true }
                case UInt8(ascii: "["):
                    if index + 1 < bytes.count, bytes[index + 1] &- 48 < 10 { return true }
                    hasBracket = true
                case UInt8(ascii: "]"): hasBracket = false
                case UInt8(ascii: ".") where hasBracket: if holds(bytes, ".xl", at: index) { return true }
                default: break
                }
            }
            return false
        }
    }

    /// Where the first `#`, `[` or `_` may stand, or the end: most formulas have none, and a book has millions of them.
    /// The least byte of a vector is compared, not a mask of it: that is ten times faster here.
    private static func firstSign(in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        typealias Part = SIMD16<UInt8>
        let raw = UnsafeRawBufferPointer(bytes)
        let width = Part.scalarCount
        func hasSign(at index: Int) -> Bool {
            let part = raw.loadUnaligned(fromByteOffset: index, as: Part.self)
            // "[" and "_" differ in one bit
            let brackets = (part | Part(repeating: 0x04)) ^ Part(repeating: UInt8(ascii: "_"))
            return pointwiseMin(brackets, part ^ Part(repeating: UInt8(ascii: "#"))).min() == 0
        }
        guard raw.count >= width else { return 0 }
        var index = 0
        while index + width <= raw.count {
            if hasSign(at: index) { return index }
            index += width
        }
        // the last vector overlaps the one before it
        return index < raw.count && hasSign(at: raw.count - width) ? raw.count - width : raw.count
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

    /// What a body of a name says by itself.
    static func seed(of body: String) -> NameSeed {
        guard mayTell(body) else { return NameSeed() }
        let tokens = FormulaLexer.tokens(of: body)
        let bytes = Array(body.utf8)
        var seed = NameSeed()
        var links: Set<UInt32> = []
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .error where isLostReference(bytes[token.range]): seed.marks.insert(.brokenName)
            case .structuredColumn where isLostReference(bytes[token.range]):
                seed.marks.insert(.brokenName)
                if !hasSheet(tokens, after: index) { seed.hasLostColumn = true }
            case .externalIndex where bytes[token.range].contains { $0 != UInt8(ascii: "0") }:
                seed.marks.insert(.linkName)
                links.insert(UInt32(String(decoding: bytes[token.range], as: UTF8.self)) ?? .max)
            default: break
            }
        }
        seed.links = links.sorted()
        return seed
    }

    /// The names a body uses.
    static func names(in body: String) -> [QualifiedName] {
        QualifiedName.all(in: FormulaLexer.tokens(of: body), Array(body.utf8))
    }
}

/// What Excel itself allows ("Excel specifications and limits" of Microsoft Support): 8,192 characters and 64 nested
/// levels of functions. A formula beyond that is not judged, and the report says so.
enum FormulaLimits {
    static let characters = 8_192
    static let nesting = 64

    /// The prefixes of newer functions stand in the file only, so they do not count.
    static func fits(_ formula: String) -> Bool {
        var formula = formula
        return formula.withUTF8 { bytes in
            guard bytes.count > characters else { return true }
            var count = 0
            var index = 0
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "_"), let end = endOfPrefix(bytes, from: index) {
                    index = end
                    continue
                }
                // the first byte of a character; one of four bytes is two characters for Excel
                if bytes[index] & 0xC0 != 0x80 { count += bytes[index] >= 0xF0 ? 2 : 1 }
                index += 1
            }
            return count <= characters
        }
    }

    /// `_xlfn.`, `_xlws.`, `_xlpm.`, `_xludf.` and the like.
    private static func endOfPrefix(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard start + 3 < bytes.count, bytes[start + 1] | 0x20 == UInt8(ascii: "x"),
            bytes[start + 2] | 0x20 == UInt8(ascii: "l")
        else { return nil }
        var index = start + 3
        while index < bytes.count, index < start + 7, (bytes[index] | 0x20) &- 97 < 26 { index += 1 }
        return index < bytes.count && bytes[index] == UInt8(ascii: ".") ? index + 1 : nil
    }

    /// A function inside 64 others still fits.
    static func fits(_ tokens: [FormulaToken], _ bytes: [UInt8]) -> Bool {
        // each level takes a function and `(`
        guard tokens.count > 2 * nesting else { return true }
        var open: [Bool] = []
        var depth = 0
        for (index, token) in tokens.enumerated() where token.range.count == 1 {
            switch token.kind {
            case .op, .syntax: break
            default: continue
            }
            switch bytes[token.range.lowerBound] {
            case UInt8(ascii: "("):
                let isCall = index > 0 && tokens[index - 1].kind == .function
                open.append(isCall)
                if isCall { depth += 1 }
                if depth > nesting + 1 { return false }
            case UInt8(ascii: ")"): if open.popLast() == true { depth -= 1 }
            default: break
            }
        }
        return true
    }
}
