// A sheet with a name Excel finds too long (8): the new name, and every place that says the old one. A place we do not
// know is a leftover. Texts of formulas, macros, queries and connections stay as they are and are only counted: their
// author has to correct them.

import Foundation
import XLCore
import XLPackage

/// The sheets that get another name.
struct SheetRenames {
    struct Sheet {
        let key: SheetKey
        let old: String
        let new: String
        let suggested: String
        /// What the old name may look like where it stands, in one case.
        fileprivate let spellings: [[UInt8]]
    }

    let sheets: [Sheet]
    /// The names of the sheets that keep theirs.
    let others: [String]
    private let byName: [[UInt8]: Int]
    /// Of the shortest spelling, in bytes.
    let minimum: Int

    enum Problem: Error {
        /// Two sheets of one name, or a name that a formula cannot hold.
        case ambiguous
        case content(ContentError)
    }

    /// - Parameter all: every sheet in the order of the workbook.
    init(_ all: [(key: SheetKey, name: String)], _ answers: ContentAnswers) throws(Problem) {
        let isLong = all.map { OpeningText.length(of: $0.name) > SheetNameRule.maximumLength }
        let long = all.indices.filter { isLong[$0] }
        guard Set(all.map { Self.fold(Self.decoded($0.name)) }).count == all.count,
            !long.contains(where: { all[$0].name.contains { ":[]".contains($0) } })
        else { throw .ambiguous }
        others = all.indices.filter { !isLong[$0] }.map { all[$0].name }

        // names the person typed come first: a suggestion has to give way to them
        var names: [Int: (new: String, suggested: String)] = [:]
        var taken = Set(all.map { Self.fold($0.name) })
        let typed = long.reduce(into: [Int: [UInt8]]()) { known, index in
            known[index] = answers.sheetNames[all[index].key].map(Self.fold)
        }
        for index in long {
            let elsewhere = Set(typed.filter { $0.key != index }.values)
            let suggested = Self.short(all[index].name) { name in
                let name = Self.fold(name)
                return !taken.contains(name) && !elsewhere.contains(name)
            }
            names[index] = (answers.sheetNames[all[index].key] ?? suggested, suggested)
            if answers.sheetNames[all[index].key] == nil { taken.insert(Self.fold(suggested)) }
        }
        for index in long {
            let key = all[index].key
            guard let typed = answers.sheetNames[key] else { continue }
            let rest = others + long.filter { $0 != index }.compactMap { names[$0]?.new }
            if let problem = SheetNameRule.check(typed, taken: rest) {
                throw .content(.invalidSheetName(key, problem))
            }
        }

        var byName: [[UInt8]: Int] = [:]
        sheets = long.enumerated().map { number, index in
            let old = all[index].name
            var spellings: Set<[UInt8]> = []
            for name in [old, Self.decoded(old)] {
                byName[Self.fold(name)] = number
                let doubled = name.replacing("'", with: "''")
                for text in [name, doubled, name.replacing("\"", with: "\"\""), doubled.replacing("\"", with: "\"\"")] {
                    spellings.insert(Self.fold(text))
                }
            }
            return Sheet(
                key: all[index].key, old: old, new: names[index]?.new ?? old,
                suggested: names[index]?.suggested ?? old, spellings: spellings.sorted { $0.count < $1.count })
        }
        self.byName = byName
        minimum = sheets.flatMap(\.spellings).map(\.count).min().map { min($0, 32) } ?? 32
    }

    /// The two names of `ß` count as one, as in `SheetNameRule`.
    static func fold(_ name: String) -> [UInt8] { Array(name.lowercased().uppercased().utf8) }

    /// `_x0041_` is "A" for Excel.
    static func decoded(_ name: String) -> String {
        guard name.contains("_x") else { return name }
        return RepairTexts.decoded(name)
    }

    /// The start of the name, and a number when it is taken: always a name that `SheetNameRule` takes.
    static func short(_ name: String, isFree: (String) -> Bool) -> String {
        func trimmed(_ text: String, _ characters: Set<Character>) -> String {
            var text = text[...]
            while let last = text.last, characters.contains(last) { text.removeLast() }
            return String(text)
        }
        var base = trimmed(RepairTexts.cut(allowed(name), to: SheetNameRule.maximumLength), [" ", "'"])
        while base.first == "'" { base.removeFirst() }
        if base.allSatisfy(\.isWhitespace) { base = "Sheet" }
        var short = base
        var number = 2
        while !isFree(short) {
            let tail = " (\(number))"
            short = trimmed(RepairTexts.cut(base, to: SheetNameRule.maximumLength - tail.utf16.count), [" "]) + tail
            number += 1
        }
        return short
    }

    /// The name without what Excel lets into none: `_x000a_` and the like, and characters that nobody sees, are a space.
    private static func allowed(_ name: String) -> String {
        var text = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar {
            case ":", "\\", "/", "?", "*", "[", "]": text.append("_")
            default:
                let isHidden =
                    scalar.value < 0x20 || 0x7F...0x9F ~= scalar.value || scalar.value & 0xFFFE == 0xFFFE
                text.append(isHidden ? " " : scalar)
            }
        }
        // after the characters: a new "_" may make such a record
        return String(text).replacing(#/_[xX][0-9A-Fa-f]{4}_/#, with: " ")
    }

    // MARK: searches

    func index(of name: String) -> Int? { byName[Self.fold(name)] }

    /// The sheets whose old names stand somewhere in the text.
    func mentioned(in text: String) -> [Int] {
        guard text.utf8.count >= minimum else { return [] }
        let folded = Self.fold(text)
        return sheets.indices.filter { number in
            sheets[number].spellings.contains { Self.contains(folded, $0) }
        }
    }

    static func contains(_ bytes: [UInt8], _ word: [UInt8]) -> Bool {
        guard let first = word.first, bytes.count >= word.count else { return false }
        return bytes.withUnsafeBufferPointer { bytes in
            word.withUnsafeBufferPointer { word in
                var index = 0
                let last = bytes.count - word.count
                while index <= last {
                    if bytes[index] == first, word.indices.allSatisfy({ bytes[index + $0] == word[$0] }) { return true }
                    index += 1
                }
                return false
            }
        }
    }

    /// What a binary part is searched for: single bytes and UTF-16, letters of ASCII in one case.
    var binaryWords: [(sheet: Int, bytes: [UInt8])] {
        sheets.enumerated().flatMap { number, sheet in
            Set(
                [sheet.old, Self.decoded(sheet.old)].flatMap { name in
                    [name, name.lowercased(), name.uppercased()].flatMap { text in
                        [
                            Self.lowercased(Array(text.utf8)),
                            Self.lowercased(text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }),
                        ]
                    }
                }
            ).map { (number, $0) }
        }
    }

    static func lowercased(_ bytes: [UInt8]) -> [UInt8] { bytes.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 } }

    /// The keys `VBAProject.mentionedInForms` looks for.
    var keys: [String] {
        sheets.flatMap { [$0.old, Self.decoded($0.old)] }.map { String(decoding: Self.fold($0), as: UTF8.self) }
    }

    // MARK: new texts

    /// nil: nothing to rename there.
    func formula(_ text: String) -> String? {
        RepairFormula(text).renaming { name in index(of: name).map { sheets[$0].new } }
    }

    func location(_ text: String) -> String? {
        if text.hasPrefix("#") { return location(String(text.dropFirst())).map { "#" + $0 } }
        if let better = formula(text) { return better }
        // the name of a sheet with spaces and without quotes
        guard let mark = text.lastIndex(of: "!"), let number = index(of: String(text[..<mark])) else { return nil }
        return RepairFormula.prefix(sheets[number].new) + text[text.index(after: mark)...]
    }

    func pivotSource(_ text: String) -> String? {
        guard let mark = text.lastIndex(of: "!") else { return nil }
        var start = text.startIndex
        if text.hasPrefix("["), let close = text.firstIndex(of: "]"), close < mark { start = text.index(after: close) }
        guard let number = index(of: String(text[start..<mark])) else { return nil }
        return text[..<start] + sheets[number].new + text[mark...]
    }

    /// `#'My%20data'!A1`; nil also for what does not lead into this workbook.
    func target(_ text: String) -> String? {
        guard text.hasPrefix("#") else { return nil }
        let inner = String(text.dropFirst())
        guard inner.contains("%") else { return location(inner).map { "#" + $0 } }
        guard let plain = inner.removingPercentEncoding, let better = location(plain) else { return nil }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-~!$:'()")
        return better.addingPercentEncoding(withAllowedCharacters: allowed).map { "#" + $0 }
    }
}

/// What the walk over one part found.
private final class RenameHits {
    struct Hit {
        let sheet: Int
        let site: PlaceSite
        let text: String
    }

    let renames: SheetRenames
    let isQuery: Bool
    private(set) var hits: [Hit] = []
    /// By sheet; `isStrange`: in a place nobody knows.
    private(set) var mentions: [Int: Int] = [:]
    private(set) var strange: Set<Int> = []
    /// How many formulas take an address from a cell or put it together: they may mean any sheet. A sheet whose old name
    /// stands in such a formula is in `mentions` already, and is told about once.
    private(set) var computed = 0
    var room: Int

    init(_ renames: SheetRenames, isQuery: Bool, room: Int) {
        self.renames = renames
        self.isQuery = isQuery
        self.room = room
    }

    func visit(_ place: NamePlace, _ text: String, _ site: PlaceSite) {
        if case .plain = place { return }
        // an address of a relationship may be encoded
        let plain = if case .target = place { text.removingPercentEncoding ?? text } else { text }
        let found = renames.mentioned(in: plain)
        if !isQuery, Self.computesAddress(text, place) { computed += 1 }
        guard !found.isEmpty else { return }
        if isQuery {
            for sheet in found { mentions[sheet, default: 0] += 1 }
            return
        }
        let better: String?
        switch place {
        case .formula: better = renames.formula(text)
        case .location: better = renames.location(text)
        case .title, .sheet: better = renames.index(of: text).map { renames.sheets[$0].new }
        case .pivotSource: better = renames.pivotSource(text)
        case .target: better = renames.target(text)
        case .plain, .range, .unknown: better = nil
        }
        if let better, room > 0 {
            room -= 1
            hits.append(Hit(sheet: sheet(in: text, found, place), site: site, text: better))
        }
        switch place {
        case .formula, .location:
            let formula = RepairFormula(better ?? text)
            for string in formula.strings {
                for sheet in renames.mentioned(in: string) { mentions[sheet, default: 0] += 1 }
            }
            strange.formUnion(renames.mentioned(in: formula.remainder))
        case .title, .sheet, .pivotSource, .target:
            // what stands there now has nothing of the old name
            strange.formUnion(better.map { renames.mentioned(in: $0.removingPercentEncoding ?? $0) } ?? found)
        case .plain, .range, .unknown: strange.formUnion(found)
        }
    }

    /// The functions are those of NAME-001: `INDIRECT`, `HYPERLINK`, `EVALUATE` and their like, with more than one text
    /// constant for an address.
    private static func computesAddress(_ text: String, _ place: NamePlace) -> Bool {
        let calls =
            switch place {
            case .formula: WordCollector.calls(in: text, isFormula: true)
            case .unknown: WordCollector.calls(in: text, isFormula: false)  // `cfvo/@val`
            default: WordCollector.Calls()
            }
        return !calls.isDisjoint(with: [.computesIndirect, .computesAddress])
    }

    /// Whose edit it is, when a formula names several.
    private func sheet(in text: String, _ found: [Int], _ place: NamePlace) -> Int {
        if case .title = place, let number = renames.index(of: text) { return number }
        return found.first ?? 0
    }
}

extension RepairRun {
    private static let longName = FindingCode.opening("longSheetName")

    /// After all other repairs: their new texts have to say the new names as well.
    mutating func renameSheets(_ answers: ContentAnswers) throws {
        guard let main = context.format.mainPart, !take(["longSheetName"], of: main).isEmpty else { return }
        let entries = context.sheets.entries
        var all: [(key: SheetKey, name: String)] = []
        for (position, entry) in entries.enumerated() {
            guard case .value(let name) = entry.name else { continue }
            all.append((entry.part.map { .part($0) } ?? .tabIndex(entry.index ?? position), name.value))
        }
        guard all.count == entries.count, context.sheets.source == .workbookXML else {
            return found.leave(Self.longName, .notSupported, sheetsWithLongNames)
        }
        let renames: SheetRenames
        do throws(SheetRenames.Problem) {
            renames = try SheetRenames(all, answers)
        } catch {
            switch error {
            case .ambiguous: return found.leave(Self.longName, .ambiguous, sheetsWithLongNames)
            case .content(let error): throw error
            }
        }

        var edits = [[ContentEdit]](repeating: [], count: renames.sheets.count)
        var mentions = [[ContentMention]](repeating: [], count: renames.sheets.count)
        var titles: Set<Int> = []
        var room = ContentEdit.maximumCount + 1
        let known = KnownEdits(found.drafts)
        let kinds = MentionParts(package, context)
        let macros = macroParts
        let shortestCall = "RUN(A1)".utf8.count
        for part in context.index.parts {
            try Task.checkCancellation()
            if macros.contains(part) {
                for (sheet, count) in try sheets(of: renames, inMacros: part) {
                    mentions[sheet].append(ContentMention(kind: .macro, part: part, count: count))
                }
                continue
            }
            let isLinks = part.relationshipsSource != nil
            if !isLinks {
                guard let reading = try kinds.reading(of: part) else { continue }
                if case .binary = reading {
                    try search(part, for: renames, &mentions)
                    continue
                }
            }
            let about = Self.mentionKind(of: part, in: context)
            let hits = RenameHits(renames, isQuery: about != nil, room: room)
            guard
                try walk(part, PlaceWalk(minimum: isLinks ? 2 : min(renames.minimum, shortestCall), visit: hits.visit))
            else {
                try search(part, for: renames, &mentions)
                continue
            }
            var counts = hits.mentions
            if about == .query { try addQueries(of: part, renames, &counts) }
            if hits.computed > 0 {
                for sheet in renames.sheets.indices where counts[sheet] == nil { counts[sheet] = hits.computed }
            }
            for (sheet, count) in counts.sorted(by: { $0.key < $1.key }) {
                mentions[sheet].append(ContentMention(kind: about ?? .formulaText, part: part, count: count))
            }
            for sheet in hits.strange.sorted() { leaveMention(renames.sheets[sheet], in: part) }

            let steps = try steps(of: hits.hits.map(\.site), in: part)
            var cells: Set<CellAddress> = []
            for (hit, steps) in zip(hits.hits, steps) {
                let sheet = renames.sheets[hit.sheet]
                let edit: ContentEdit
                if hit.site.isCellFormula {
                    // a cell without an address, or one the sheet has twice, cannot be named by an edit
                    guard let cell = hit.site.cell, cells.insert(cell).inserted else {
                        leaveMention(sheet, in: part)
                        continue
                    }
                    edit = ContentEdit(part: part, site: .cell(cell, .formula), operation: .setText(hit.text))
                } else if let steps {
                    edit = ContentEdit(
                        part: part, site: .node(steps),
                        operation: hit.site.attribute.map { .setAttribute($0, hit.text) } ?? .setText(hit.text))
                } else {
                    leaveMention(sheet, in: part)
                    continue
                }
                switch known.meeting(edit) {
                case .none:
                    edits[hit.sheet].append(edit)
                    room -= 1
                    if part == main, steps?.count == 2, steps?.last?.name == "sheet" { titles.insert(hit.sheet) }
                case .covered: break
                case .conflict: leaveMention(sheet, in: part)
                }
            }
        }

        found.rewriteFormulas { renames.formula($0) }
        for (number, sheet) in renames.sheets.enumerated().reversed() {
            let place = ContentPlace.sheet(sheet.key, name: .userName(sheet.old))
            guard titles.contains(number) else {
                found.leave(Self.longName, .ambiguous, [place])
                continue
            }
            var draft = RepairDraft(
                kind: .longSheetName, place: place, before: .userName(sheet.old), after: .userName(sheet.new),
                loss: .noticeable, edits: edits[number])
            draft.input = .sheetName(sheet: sheet.key, suggested: sheet.suggested, taken: renames.others)
            draft.mentions = mentions[number].sorted { ($0.part, $0.kind.rawValue) < ($1.part, $1.kind.rawValue) }
            found.addToFront(draft)
        }
    }

    private mutating func leaveMention(_ sheet: SheetRenames.Sheet, in part: PartName) {
        found.leave(Self.longName, .unknownMention, [place(of: part)])
    }

    // MARK: parts that are only searched

    /// nil: the part is corrected. Properties say what the workbook had, Excel writes the list of sheets anew.
    private static func mentionKind(of part: PartName, in context: AnalysisContext) -> ContentMention.Kind? {
        let name = part.asciiLowercased
        if name.hasPrefix("/customxml/") { return .query }
        let kinds = context.graph.relationships.filter { $0.target == .part(part) }.map(\.kind.rawValue)
        if name == "/xl/connections.xml" || name.hasPrefix("/xl/querytables/") || kinds.contains("connections")
            || kinds.contains("queryTable")
        {
            return .connection
        }
        return kinds == ["extended-properties"] || kinds == ["pkg:metadata/core-properties"]
            ? .documentProperties : nil
    }

    /// The macros of the workbook by the name, the type or the relationship.
    var macroParts: Set<PartName> {
        let named = context.index.parts.filter {
            $0.asciiLowercased.hasSuffix("/vbaproject.bin")
                || context.graph.contentTypes.contentType(of: $0)?.lowercased()
                    == "application/vnd.ms-office.vbaproject"
        }
        return Set(named).union(
            context.graph.relationships.compactMap {
                $0.kind.rawValue == "ms:vbaProject" ? $0.target.partName : nil
            }.compactMap { context.index.entry(for: $0)?.part })
    }

    /// Macros that cannot be read may name any sheet.
    private func sheets(of renames: SheetRenames, inMacros part: PartName) throws -> [(sheet: Int, count: Int)] {
        guard let project = try macros(part) else { return renames.sheets.indices.map { ($0, 1) } }
        var counts = [Int](repeating: 0, count: renames.sheets.count)
        for module in project.modules {
            for line in module.split(whereSeparator: \.isNewline) {
                for sheet in renames.mentioned(in: String(line)) { counts[sheet] += 1 }
            }
        }
        if project.hasForms {
            let fold = { (text: String) in String(decoding: SheetRenames.fold(text), as: UTF8.self) }
            guard let inForms = project.mentionedInForms(renames.keys, fold: fold) else { throw CancellationError() }
            // two keys a sheet
            for sheet in counts.indices where counts[sheet] == 0 && (inForms[sheet * 2] || inForms[sheet * 2 + 1]) {
                counts[sheet] = 1
            }
        }
        return counts.enumerated().filter { $0.element > 0 }.map { ($0.offset, $0.element) }
    }

    /// nil: they cannot be read.
    func macros(_ part: PartName) throws -> VBAProject? {
        switch VBAReader.read(part, in: package, limits: context.limits) {
        case .project(let project): return project
        case .unreadable(let defect):
            if defect == .cancelled { throw CancellationError() }
            return nil
        }
    }

    /// The queries of Power Query are packed inside the part.
    private func addQueries(of part: PartName, _ renames: SheetRenames, _ counts: inout [Int: Int]) throws {
        switch MashupReader.read(part, in: package, limits: context.limits, budget: context.budget) {
        case .absent: break
        case .queries(let queries):
            for line in queries.text.split(whereSeparator: \.isNewline) {
                for sheet in renames.mentioned(in: String(line)) { counts[sheet, default: 0] += 1 }
            }
        case .unreadable(let defect):
            if defect == .cancelled { throw CancellationError() }
            for sheet in renames.sheets.indices { counts[sheet, default: 0] += 1 }
        }
    }

    /// A part that is no XML, or a broken one: a name in it is in a place nobody knows.
    private mutating func search(
        _ part: PartName, for renames: SheetRenames, _ mentions: inout [[ContentMention]]
    ) throws {
        let words = renames.binaryWords
        let longest = words.map(\.bytes.count).max() ?? 0
        var kept: [UInt8] = []
        var isFound = false
        do {
            let stream = try package.stream(part)
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while !isFound {
                try Task.checkCancellation()
                let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                kept += SheetRenames.lowercased(Array(chunk[..<count]))
                isFound = words.contains { SheetRenames.contains(kept, $0.bytes) }
                kept.removeFirst(max(0, kept.count - longest))
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            isFound = true
        }
        guard isFound else { return }
        // Excel does not run a query to open the workbook
        if let kind = Self.mentionKind(of: part, in: context) {
            for sheet in renames.sheets.indices {
                mentions[sheet].append(ContentMention(kind: kind, part: part, count: 1))
            }
        } else {
            found.leave(Self.longName, .unknownMention, [place(of: part)])
        }
    }
}

/// The edits of the other repairs, by place.
private struct KnownEdits {
    enum Meeting { case none, covered, conflict }

    private var cells: [PartName: [CellAddress: Set<CellField>]] = [:]
    /// Elements that are written anew, or go.
    private var closed: [PartName: Set<[Int]>] = [:]
    private var attributes: [PartName: [[Int]: Set<XMLName>]] = [:]
    /// With another namespace: nothing below may change.
    private var moved: [PartName: Set<[Int]>] = [:]

    init(_ drafts: [RepairDraft]) {
        for edit in drafts.lazy.flatMap(\.edits) {
            switch (edit.site, edit.operation) {
            case (.cell(let address, let field), _): cells[edit.part, default: [:]][address, default: []].insert(field)
            case (.node(let steps), .remove), (.node(let steps), .setText):
                closed[edit.part, default: []].insert(steps.map(\.index))
            case (.node(let steps), .setNamespace): moved[edit.part, default: []].insert(steps.map(\.index))
            case (.node(let steps), .setAttribute(let name, _)):
                attributes[edit.part, default: [:]][steps.map(\.index), default: []].insert(name)
            default: break
            }
        }
    }

    func meeting(_ edit: ContentEdit) -> Meeting {
        switch edit.site {
        case .cell(let address, _):
            guard let fields = cells[edit.part]?[address] else { return .none }
            return fields.contains(.formula) || fields.contains(.content) ? .covered : .none
        case .node(let steps):
            let path = steps.map(\.index)
            func isUnder(_ elements: Set<[Int]>?) -> Bool {
                guard let elements else { return false }
                return (0...path.count).contains { elements.contains(Array(path.prefix($0))) }
            }
            if isUnder(moved[edit.part]) { return .conflict }
            guard case .setAttribute(let name, _) = edit.operation else {
                return isUnder(closed[edit.part]) ? .covered : .none
            }
            if attributes[edit.part]?[path]?.contains(name) == true { return .conflict }
            return isUnder(closed[edit.part]) ? .covered : .none
        }
    }
}
