// The rules of card A-09 for `sharedStrings.xml`: 12 and 24. The texts of the cells are counted, never kept.

import XLCore
import XLPackage

/// It holds texts of the workbook that are names of columns: never print it.
struct StringOpening: Sendable {
    /// The most Excel opens in the shared strings; in a cell it is `InlineTextCheck.limit`. The specification of its
    /// limits says one less (card A-09, 2.1, rule 12).
    static let limit = 32_768

    var facts = OpeningFacts()
    /// How many strings there are; 0 for a workbook without the part.
    var count = 0
    /// The strings that are the name of a table column or empty, by `HeadingText.key`; nil: too many.
    var headings: [Int: [UInt8]]? = [:]
    var part: PartName?
    /// The part was not read to its end: nothing of the rest is known.
    var failure: PartReadError?

    /// Throws `PartReadError.io` and `CancellationError` only.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> StringOpening {
        try await context.memo.value(for: MemoKey<StringOpening>("OPENING.strings")) {
            guard let main = context.format.mainPart, let part = context.graph.parts(of: main, "sharedStrings").first
            else { return StringOpening() }
            // a sheet needs the headings of its own tables, and the strings are read once for all sheets
            var wanted: Set<[UInt8]> = []
            var seen: Set<PartName> = []
            for sheet in context.sheets.entries where sheet.kind == .worksheet {
                guard let sheet = sheet.part, seen.insert(sheet).inserted else { continue }
                for table in try await TableOpening.load(for: sheet, of: package, context: context).tables {
                    if table.headings.row != nil { wanted.formUnion(table.headings.names.compactMap { $0 }) }
                }
            }
            do {
                var found = try read(limits: context.limits, wanted: wanted) { try package.stream(part) }
                found.part = part
                return found
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return StringOpening(headings: nil, part: part, failure: error)
            }
        }
    }

    static func read(
        limits: ReadLimits, wanted: Set<[UInt8]> = [], open: () throws -> some ByteSource
    ) throws -> StringOpening {
        let pass = StringPass(countsEscapes: false, wanted: wanted)
        _ = try readXML(try open(), vocabulary: StringPass.vocabulary, limits: limits, handler: pass)
        var found = StringOpening(facts: pass.facts, count: pass.count, headings: pass.headings)
        guard found.facts.hits[.longText] != nil else { return found }
        // `_x000D_` is one character: looked for only when there is a text that is long without that
        let exact = StringPass(countsEscapes: true, wanted: [])
        _ = try readXML(try open(), vocabulary: StringPass.vocabulary, limits: limits, handler: exact)
        found.facts = exact.facts
        return found
    }
}

/// Finds the shared strings that are names of table columns. Nearly every string is told by its first letter or word.
private struct HeadingSearch {
    /// More are not kept: a list with so many is not one Excel writes.
    private static let maxFound = 1_000_000

    private let wanted: Set<[UInt8]>
    private let firsts: [Bool]
    /// The first words of the names.
    private let words: Set<[UInt8]>
    private(set) var found: [Int: [UInt8]]? = [:]
    private var text: [UInt8] = []
    private var key: [UInt8] = []
    private var isLong = false

    init(_ wanted: Set<[UInt8]>) {
        self.wanted = wanted
        words = Set(wanted.map { Array($0.prefix { $0 != 0x20 }) })
        var firsts = [Bool](repeating: false, count: 256)
        for name in wanted {
            guard let first = name.first else { continue }
            firsts[Int(first)] = true
            firsts[Int(first & 0xDF)] = true
        }
        // another alphabet, spaces before the text and an escape are looked at closer
        for byte in 0x80...0xFF { firsts[byte] = true }
        for byte in 0...0x20 { firsts[byte] = true }
        firsts[Int(UInt8(ascii: "_"))] = true
        self.firsts = firsts
    }

    mutating func start() {
        text.removeAll(keepingCapacity: true)
        isLong = false
    }

    mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !isLong, let first = text.first ?? bytes.first else { return }
        if text.count + bytes.count > HeadingText.maxBytes || !firsts[Int(first)] {
            isLong = true
        } else {
            text.append(contentsOf: bytes)
        }
    }

    mutating func end(_ number: Int) {
        guard !isLong else { return }
        key.removeAll(keepingCapacity: true)
        text.withUnsafeBufferPointer { text in
            if let word = HeadingText.firstWord(text) {
                NameKey.append(word, to: &key)
                guard words.contains(key) else { return }
                key.removeAll(keepingCapacity: true)
            }
            HeadingText.append(text, to: &key)
        }
        guard key.isEmpty || wanted.contains(key) else { return }
        if found.map({ $0.count >= Self.maxFound }) ?? true { found = nil } else { found?[number] = key }
    }
}

private final class StringPass: XMLEventHandler {
    private static let names = ["t", "si", "r"].map { XMLName(.spreadsheetML, $0) }
    static let vocabulary = XMLVocabulary(names)

    private(set) var facts = OpeningFacts()
    private let text = vocabulary.id(of: names[0])
    private let item = vocabulary.id(of: names[1])
    private let run = vocabulary.id(of: names[2])
    private let countsEscapes: Bool

    private var inItem = false
    private var inRun = false
    /// The depth of the open `t` that is shown in the cell; the one of `rPh` is not.
    private var textDepth: Int?
    private var length = 0
    private var runHasText = false
    /// Empty runs with another run after them.
    private var emptyRuns = 0
    private var lastRunIsEmpty = false
    private var escapes = EscapeCount()
    /// How many strings there are so far.
    private(set) var count = 0
    /// nil: the workbook has no tables with headings.
    private var search: HeadingSearch?
    var headings: [Int: [UInt8]]? { search.map(\.found) ?? [:] }

    init(countsEscapes: Bool, wanted: Set<[UInt8]>) {
        self.countsEscapes = countsEscapes
        search = wanted.isEmpty ? nil : HeadingSearch(wanted)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        guard depth > 0, let name = element.name else { return .proceed }
        if depth == 1, name == item {
            inItem = true
            (length, emptyRuns, lastRunIsEmpty) = (0, 0, false)
            escapes = EscapeCount()
            search?.start()
        } else if inItem, depth == 2, name == run {
            if lastRunIsEmpty { emptyRuns += 1 }
            (inRun, runHasText, lastRunIsEmpty) = (true, false, false)
        } else if name == text, inItem && depth == 2 || inRun && depth == 3 {
            textDepth = depth
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if depth == textDepth { textDepth = nil }
        if depth == 2, inRun {
            inRun = false
            lastRunIsEmpty = !runHasText
        }
        if depth == 1, inItem {
            inItem = false
            if length - escapes.saved > StringOpening.limit { facts.add(.longText) }
            search?.end(count)
            count += 1
            for _ in 0..<emptyRuns { facts.add(.emptyRun) }
        }
        return .proceed
    }

    var takesTextPieces: Bool { true }

    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard textDepth != nil else { return }
        length += OpeningText.units(bytes)
        runHasText = true
        search?.read(bytes)
        if countsEscapes { escapes.read(bytes) }
    }
}
