// What the search reads only when it has to (NAME-001, 2.3): the texts of cells, once some `HYPERLINK` has a computed
// address, and the saved state of ActiveX controls.

import Foundation
import XLCore
import XLPackage

/// Which names the text of a cell may lead a `HYPERLINK` to. `"#"&A1` has its `#` in the formula and the name in the
/// cell, so a cell counts when a name is all of its text, and every word after a `#` counts too.
enum CellTexts {
    /// Shared and inline strings and texts that formulas gave, of the sheets of the workbook, the shared strings and
    /// `others`. `unreadable`: parts that could not be read to the end.
    static func read(
        _ names: NameTable, in others: [PartName], from package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> (texts: BookMentions.Texts, unreadable: [PartName]) {
        var parts = UseScanner.worksheets(context)
        var seen = Set(parts)
        let strings = context.graph.relationships.filter { $0.kind.rawValue == "sharedStrings" }
        for part in strings.compactMap(\.target.partName) + others where seen.insert(part).inserted {
            parts.append(part)
        }
        let limits = context.limits
        let found = try await forEachPart(parts, width: limits.maxConcurrentPartReads) { part in
            try UseScanner.read(part, package) {
                let pass = CellTextPass(names)
                _ = try readXML(
                    package.stream(part), vocabulary: CellTextPass.vocabulary, limits: limits, handler: pass)
                return pass.finish()
            }
        }
        var texts = BookMentions.Texts(count: names.textCount)
        var unreadable: [PartName] = []
        for (part, use) in zip(parts, found) {
            if let use { texts.formUnion(use.texts) } else { unreadable.append(part) }
        }
        return (texts, unreadable)
    }
}

private final class CellTextPass: XMLEventHandler {
    private static let names = ["c", "v", "t", "si", "is", "rPh"].map { XMLName(.spreadsheetML, $0) }
    private static let type = XMLName(nil, "t")
    static let vocabulary = XMLVocabulary(names + [type])
    private static let ids = names.map { vocabulary.id(of: $0) }
    private static let (cell, value, run) = (ids[0], ids[1], ids[2])
    private static let (shared, inline, phonetic) = (ids[3], ids[4], ids[5])
    private static let typeID = vocabulary.id(of: type)

    private let names: NameTable
    private let collector: WordCollector
    /// nil: no string is open.
    private var text: String?
    private var isFormulaText = false
    private var phonetics = 0
    private(set) var wantsTextRuns = false

    init(_ names: NameTable) {
        self.names = names
        collector = WordCollector(WordSearch(names: names, hasLinks: false))
    }

    func finish() -> WordUse { collector.finish() }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name else { return .proceed }
        switch name {
        case Self.cell: isFormulaText = Self.typeID.flatMap { element.attribute($0) } == "str"
        case Self.value where isFormulaText:
            text = ""
            wantsTextRuns = true
        case Self.shared, Self.inline: text = ""
        case Self.phonetic: phonetics += 1
        case Self.run: wantsTextRuns = text != nil && phonetics == 0
        default: break
        }
        return .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        text?.append(value)
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let name else { return .proceed }
        if name == Self.run || name == Self.value { wantsTextRuns = false }
        if name == Self.phonetic { phonetics -= 1 }
        if name == Self.shared || name == Self.inline || name == Self.value, let whole = text {
            text = nil
            note(whole)
        }
        return .proceed
    }

    private func note(_ text: String) {
        if let hash = text.firstIndex(of: "#") { collector.other(String(text[text.index(after: hash)...])) }
        let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = whole.lastIndex(of: "!").map { whole[whole.index(after: $0)...] } ?? whole[...]
        // no name is longer (MS-OI29500 2.1.568)
        guard !tail.isEmpty, tail.utf8.count <= 4 * 255 else { return }
        // a name has "_" where the title of a column or a row has a blank
        for word in [String(tail), String(tail.map { $0.isWhitespace || $0 == "-" ? "_" : $0 })]
        where NameBody.isOneWord(word) {
            collector.other(word)
        }
    }
}

/// Finds names anywhere in the saved state of a control, inside a longer word too: it is binary and has no words. Read
/// as single bytes and as UTF-16 from both offsets, like the designer of a form (`VBAProject.mentionedInForms`).
struct ControlSearch {
    /// A control holds its settings and maybe a picture.
    static let maxBytes = 32 << 20
    private static let piece = 1 << 20
    /// Bytes of keys compared and a fixed sum per key, seconds at most: only a part made for it needs more.
    private static let maxWork = 1 << 30

    private let names: NameTable
    /// By the first two bytes of a key, or its only one: the lengths of the keys that begin so.
    private var lengths = [[UInt16]](repeating: [], count: 1 << 16)
    /// What two pieces share, so that no name is cut: the longest key in UTF-16. Even, so UTF-16 stays in step.
    private var overlap = 16
    private var work = 0
    private(set) var found: Set<Int> = []

    init(_ names: NameTable) {
        self.names = names
        for text in 0..<names.textCount {
            let key = names.key(ofText: text)
            guard let first = key.first, let length = UInt16(exactly: key.count) else { continue }
            overlap = max(overlap, 2 * key.count + 16)
            if key.count == 1 {
                for second in 0..<256 { add(length, at: Int(first) << 8 | second) }
            } else {
                add(length, at: Int(first) << 8 | Int(key[key.startIndex + 1]))
            }
        }
    }

    private mutating func add(_ length: UInt16, at index: Int) {
        if !lengths[index].contains(length) { lengths[index].append(length) }
    }

    /// false: the part is too large to be searched, so it may hold any name.
    mutating func look(in source: some ByteSource) throws -> Bool {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var total = 0
        while true {
            let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
            if count == 0 { break }
            total += count
            if total > Self.maxBytes { return false }
            bytes += buffer[..<count]
            try Task.checkCancellation()
            guard bytes.count >= Self.piece else { continue }
            guard try look(inPiece: bytes) else { return false }
            bytes.removeFirst(max(0, bytes.count - overlap) & ~1)
        }
        return try look(inPiece: bytes)
    }

    private mutating func look(inPiece bytes: [UInt8]) throws -> Bool {
        var readings = [String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))]
        for start in 0...1 {
            let units = stride(from: start, to: bytes.count - 1, by: 2).map {
                UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
            }
            readings.append(String(decoding: units, as: UTF16.self))
        }
        for reading in readings {
            try Task.checkCancellation()
            guard look(in: NameKey.ofBinary(reading)) else { return false }
        }
        return true
    }

    private mutating func look(in text: [UInt8]) -> Bool {
        text.withUnsafeBytes { text in
            for start in text.indices {
                let second = start + 1 < text.count ? text[start + 1] : 0
                for length in lengths[Int(text[start]) << 8 | Int(second)] where start + Int(length) <= text.count {
                    work += Int(length) + 32
                    let key = UnsafeRawBufferPointer(rebasing: text[start..<start + Int(length)])
                    if let name = names.text(ofKey: key) { found.insert(name) }
                }
                if work > Self.maxWork { return false }
            }
            return true
        }
    }
}
