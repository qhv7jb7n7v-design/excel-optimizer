import Crypto
import XLPackage

/// Conditional formatting of two versions of a sheet (RANGE-003 §11; design 3.2, section 5.4): in every cell the
/// rules that apply, in the order of their priorities and without repeats, are the same.
///
/// A formula is compared as the cell sees it: every relative address is replaced by the cell it points to from
/// there. The module compares offsets from a base cell instead, with code of its own. `FormulaLexer` is common to
/// both, so the addresses are counted here a second time without it; a formula where the counts differ equals only
/// itself on the same cells.
enum FormatRules {
    /// - Parameters:
    ///   - source, copy: `SheetForm.formatting`.
    ///   - pivotPriorities: `L2Related.pivotPriorities` of the source: a pivot table finds its rules by them.
    ///   - edits: `SheetEdit.formats`; nil without a plan. With a plan every rule of a changed block must also be a
    ///     rule of the source byte for byte, the one the plan names.
    static func differences(
        source: [UInt8], copy: [UInt8], sourceStyles: L2Styles, copyStyles: L2Styles, pivotPriorities: Set<Int>,
        edits: [FormatBlockEdit]?, part: PartName, pairLimit: Int = FormatZones.pairLimit, limits: ReadLimits
    ) throws(L2Error) -> [L2Difference] {
        guard let old = try read(source, styles: sourceStyles, limits: limits),
            let new = try read(copy, styles: copyStyles, limits: limits)
        else { return [L2Difference(part: part, check: .unreadable)] }
        var found: [L2Difference] = []
        if let edits, !bytesAgree(old, new, edits: edits) {
            found.append(L2Difference(part: part, check: .formatRules))
        }

        // before a rule is resolved: its ranges times the rules of the block may be more than any memory holds
        let unreadable = [L2Difference(part: part, check: .unreadable)]
        guard FormatZones.product((old + new).lazy.map { ($0.areas.count, $0.rules.count) }) <= pairLimit else {
            return unreadable
        }
        var numbers = Numbers(pivotPriorities: pivotPriorities, limit: pairLimit)
        guard var rules = numbers.resolve(old), case let split = rules.count, let others = numbers.resolve(new) else {
            if Task.isCancelled { throw .cancelled }
            return unreadable
        }
        // no cell can tell: the order of these rules is not the one of the file, and it depends on all of them
        if found.isEmpty, hasTiedBlock(rules) || hasTiedBlock(others),
            inOrder(rules) != inOrder(others) || extended(old) != extended(new)
                || old.filter(\.isExtended).map(\.areas) != new.filter(\.isExtended).map(\.areas)
        {
            found.append(L2Difference(part: part, check: .formatRules))
        }
        rules += others
        var groups: [Int: FormatZones.Group] = [:]
        for (owner, rule) in rules.enumerated() {
            groups[rule.block, default: FormatZones.Group(areas: rule.areas, owners: [])].owners.append(owner)
        }
        var work = 0
        var substituted = 0
        let ending = FormatZones.sweep(FormatZones.joined(Array(groups.values)), limit: pairLimit, work: &work) {
            zone in
            let middle = zone.owners.firstIndex { $0 >= split } ?? zone.owners.count
            if found.last?.row != zone.row, !agree(zone, middle, rules, substituted: &substituted) {
                found.append(L2Difference(part: part, check: .formatRules, row: zone.row))
            }
            // one formula may hold thousands of addresses, which the sweep does not count
            return substituted <= substitutionLimit && !Task.isCancelled
        }
        if Task.isCancelled { throw .cancelled }
        switch ending {
        case .finished: return found
        case .cancelled: throw .cancelled
        case .stopped, .overLimit: return found + unreadable
        }
    }

    /// Addresses put into formulas over all zones: a formula may hold thousands, and each zone sees them anew. The
    /// analysis does not foresee this one; no sheet of the corpus comes near.
    private static let substitutionLimit = 200_000_000

    // MARK: sheets nobody may change

    /// Whether two rules of one block that are not the same have one priority. Excel's order of them depends on how
    /// many rules the whole sheet has (RANGE-003 §2.4, checked in Excel), so only the very same rules show the same.
    private static func hasTiedBlock(_ rules: [Resolved]) -> Bool {
        var blocks: [Int: [Resolved]] = [:]
        for rule in rules where rule.priority != nil { blocks[rule.block, default: []].append(rule) }
        return blocks.values.contains { rules in
            // `resolve` sorts by priority: equal ones are neighbours
            zip(rules, rules.dropFirst()).contains {
                $0.priority == $1.priority && ($0.isAlone || $1.isAlone || $0.identity != $1.identity)
            }
        }
    }

    private struct Unchanged: Equatable {
        var areas: [CellArea]
        /// Of a rule: what it says and its priority.
        var rules: [[Int]] = []
    }

    /// All rules in the order of the file, by blocks.
    private static func inOrder(_ rules: [Resolved]) -> [Unchanged] {
        var blocks: [Unchanged] = []
        var last: Int?
        for rule in rules.sorted(by: { ($0.block, $0.place) < ($1.block, $1.place) }) {
            if rule.block != last { blocks.append(Unchanged(areas: rule.areas)) }
            last = rule.block
            blocks[blocks.count - 1].rules.append([rule.identity, rule.priority ?? -1])
        }
        return blocks
    }

    /// Of x14 rules every byte: `resolve` leaves out those paired with a main rule.
    private static func extended(_ blocks: [Block]) -> [[[UInt8]]] {
        blocks.filter(\.isExtended).map { [$0.text] + $0.rules.map(\.digest) }
    }

    // MARK: one zone

    private static func agree(_ zone: FormatZones.Zone, _ middle: Int, _ rules: [Resolved], substituted: inout Int)
        -> Bool
    {
        let old = zone.owners[..<middle]
        let new = zone.owners[middle...]
        // a rule whose place in the order nobody knows: then no other may change its own
        let hasUnordered = zone.owners.contains { rules[$0].priority == nil }
        // the same rules with the same offsets from their bases: substitution would give the same
        if effective(old, rules, keepsPriorities: hasUnordered, { [rules[$0].identity] })
            == effective(new, rules, keepsPriorities: hasUnordered, { [rules[$0].identity] })
        {
            return true
        }
        for owner in zone.owners { substituted += rules[owner].addresses.count }
        func seen(_ owner: Int) -> [Int] { rules[owner].seen(row: zone.row, column: zone.column) }
        return effective(old, rules, keepsPriorities: hasUnordered, seen)
            == effective(new, rules, keepsPriorities: hasUnordered, seen)
    }

    private struct Seen: Equatable {
        let rule: [Int]
        /// Shares its priority with the rule before it: which of the two Excel takes first is not known.
        let isTied: Bool
        let priority: Int?
    }

    /// The rules a cell of the zone sees, a later repeat left out (RANGE-003 §2.3). `look`: what a rule is there.
    private static func effective(
        _ owners: ArraySlice<Int>, _ rules: [Resolved], keepsPriorities: Bool, _ look: (Int) -> [Int]
    ) -> [Seen] {
        var known: Set<[Int]> = []
        var result: [Seen] = []
        var last: Int?
        for owner in owners {
            let rule = rules[owner]
            let view = look(owner)
            guard known.insert(view).inserted else { continue }
            let isTied = !result.isEmpty && last == rule.priority
            result.append(Seen(rule: view, isTied: isTied, priority: keepsPriorities ? rule.priority : nil))
            last = rule.priority
        }
        return result
    }

    // MARK: what the plan names

    /// Every block of the copy is a block of the source, or one of its groups: the same start tag but for `sqref`,
    /// and the bytes of the rules the plan names. `DeclaredChanges` has compared the ranges and the numbers.
    private static func bytesAgree(_ old: [Block], _ new: [Block], edits: [FormatBlockEdit]) -> Bool {
        var expected: [(tag: [UInt8], rules: [[UInt8]])] = []
        let old = old.filter { !$0.isExtended }
        let new = new.filter { !$0.isExtended }
        var rest = edits[...]
        for (index, block) in old.enumerated() {
            guard let edit = rest.first, edit.block == index else {
                expected.append((block.tag, block.rules.map(\.digest)))
                continue
            }
            rest = rest.dropFirst()
            for group in edit.groups {
                guard group.rules.allSatisfy(block.rules.indices.contains),
                    zip(group.rules, group.rules.dropFirst()).allSatisfy(<)
                else { return false }
                expected.append((block.tag, group.rules.map { block.rules[$0].digest }))
            }
        }
        guard rest.isEmpty, expected.count == new.count else { return false }
        return zip(expected, new).allSatisfy { $0.tag == $1.tag && $0.rules == $1.rules.map(\.digest) }
    }
}

// MARK: - rules as numbers

extension FormatRules {
    /// A rule ready for the zones.
    fileprivate struct Resolved {
        /// Of the block; the number of the block tells which rules share them.
        let areas: [CellArea]
        let block: Int
        /// In its block.
        let place: Int
        /// Never compared: unlike any other, whatever it says.
        let isAlone: Bool
        /// nil: an x14 rule that names no priority and belongs to no other rule.
        let priority: Int?
        /// Equal numbers: equal rules for the same base cell.
        let identity: Int
        /// Everything but the addresses, as a number.
        let text: Int
        let addresses: [Address]

        /// The rule as a cell sees it.
        func seen(row: Int, column: Int) -> [Int] {
            var result = [text]
            result.reserveCapacity(addresses.count + 1)
            for address in addresses {
                switch address {
                case .fixed(let position): result.append(position)
                // past the edge the number goes on: that Excel folds the sheet there makes no two rules equal
                case .rowOffset(let offset): result.append(row + offset)
                case .columnOffset(let offset): result.append(column + offset)
                }
            }
            return result
        }
    }

    /// Gives equal descriptions equal numbers, in both versions of the sheet.
    fileprivate struct Numbers {
        let pivotPriorities: Set<Int>
        private var texts: [[UInt8]: Int] = [:]
        private var identities: [[Int]: Int] = [:]
        private var blocks = 0
        private let limit: Int
        /// Of `FormatZones.canonical` over all blocks: never more than the sweep over the same ranges takes.
        private var work = 0

        init(pivotPriorities: Set<Int>, limit: Int) {
            self.pivotPriorities = pivotPriorities
            self.limit = limit
        }

        /// What all rules of a block have in common, found out once.
        private struct Common {
            let number: Int
            /// The base cell: the corner of the rectangle around all ranges (RANGE-003 §2.2, checked in Excel).
            let row, column: Int
            /// The extensions of the block and its set of cells, for rules that depend on them.
            var cells: [UInt8]?
        }

        /// In the order of priorities, then of the document, as `effective` needs them. nil: over the limit, or the
        /// task was cancelled.
        mutating func resolve(_ blocks: [Block]) -> [Resolved]? {
            // the priority of a pair is on the main rule; both stay as they are
            let paired = Set(blocks.flatMap { $0.rules.flatMap(\.extensionIDs) })
            var resolved: [Resolved] = []
            for block in blocks {
                if Task.isCancelled { return nil }
                self.blocks += 1
                var common = Common(
                    number: self.blocks, row: block.areas.lazy.map(\.firstRow).min() ?? 1,
                    column: block.areas.lazy.map(\.firstColumn).min() ?? 1)
                for (place, rule) in block.rules.enumerated() {
                    if block.isExtended, rule.priority == nil, let id = rule.pairID, paired.contains(id) { continue }
                    guard let rule = resolve(rule, at: place, of: block, &common) else { return nil }
                    resolved.append(rule)
                }
            }
            return resolved.enumerated().sorted {
                ($0.element.priority ?? .min, $0.offset) < ($1.element.priority ?? .min, $1.offset)
            }.map(\.element)
        }

        private mutating func resolve(
            _ rule: Rule, at place: Int, of block: Block, _ common: inout Common
        ) -> Resolved? {
            var text = rule.text
            var addresses: [Address] = []
            var kind = rule.kind
            if block.isFixed || rule.priority.map(pivotPriorities.contains) ?? true { kind = .fixed }
            if kind == .cell {
                for formula in rule.formulas {
                    guard let template = FormulaTemplate(formula) else {
                        kind = .fixed
                        break
                    }
                    FormatRules.append(template.text, to: &text)
                    addresses += template.addresses(baseRow: common.row, baseColumn: common.column)
                }
            }
            if kind != .cell {
                addresses = []
                text = rule.text
                for formula in rule.formulas { FormatRules.append(Array(formula.utf8), to: &text) }
                // it reads its whole range, or nobody knows what it reads
                guard let cells = common.cells ?? cells(of: block) else { return nil }
                common.cells = cells
                text += cells
                if kind == .fixed {
                    text.append(UInt8(ascii: "!"))
                    FormatRules.append(rule.priority ?? -1, to: &text)
                }
            }
            let number = texts[text] ?? texts.count
            texts[text] = number
            let key = [number] + addresses.flatMap(\.key)
            let identity = identities[key] ?? identities.count
            identities[key] = identity
            return Resolved(
                areas: block.areas, block: common.number, place: place, isAlone: kind == .fixed,
                priority: rule.priority,
                identity: identity, text: number, addresses: addresses)
        }

        /// A digest: the rules of a block may be many, and so may its ranges.
        private mutating func cells(of block: Block) -> [UInt8]? {
            var digest = L2Digest()
            digest.append(block.text.count)
            digest.append(block.text)
            guard FormatZones.canonical(block.areas, limit: limit, work: &work, emit: { digest.append($0) }) else {
                return nil
            }
            return digest.finish()
        }
    }

    fileprivate static func append(_ bytes: [UInt8], to text: inout [UInt8]) {
        append(bytes.count, to: &text)
        text += bytes
    }

    fileprivate static func append(_ number: Int, to text: inout [UInt8]) {
        withUnsafeBytes(of: Int64(number).littleEndian) { text.append(contentsOf: $0) }
    }
}

// MARK: - formulas

private enum Address {
    case fixed(Int)
    case rowOffset(Int)
    case columnOffset(Int)

    var key: [Int] {
        switch self {
        case .fixed(let position): [0, position]
        case .rowOffset(let offset): [1, offset]
        case .columnOffset(let offset): [2, offset]
        }
    }
}

/// A formula with its addresses taken out. `text` keeps the "$" signs: `A1` and `$A$1` can meet in one cell of a
/// zone and part in the next.
struct FormulaTemplate {
    private(set) var text: [UInt8] = []
    private var ends: [(position: Int, isRow: Bool, isAbsolute: Bool)] = []

    /// nil: it has a random function, a bracket, something the lexer does not know, or the two counts of its
    /// addresses differ.
    init?(_ formula: String) {
        let bytes = Array(formula.utf8)
        var count = 0
        for token in FormulaLexer.tokens(of: formula) {
            let part = bytes[token.range]
            switch token.kind {
            case .reference:
                count += 1
                guard take(part) else { return nil }
            case .function:
                guard !Self.isRandom(part) else { return nil }
                text += part
            case .externalIndex, .externalPath, .tableName, .structuredColumn, .other: return nil
            case .syntax:
                guard !part.contains(UInt8(ascii: "[")), !part.contains(UInt8(ascii: "]")) else { return nil }
                text += part
            case .whitespace, .string, .number, .boolean, .error, .sheetName, .definedName, .op: text += part
            }
        }
        guard Self.countAddresses(bytes) == count else { return nil }
    }

    /// `$A$1`, `B` of `B:C`, `3` of `3:5`. A mark that no formula holds stands in the text for each number.
    private mutating func take(_ part: ArraySlice<UInt8>) -> Bool {
        var rest = part
        let start = ends.count
        for isRow in [false, true] {
            var isAbsolute = false
            var digits = rest
            if digits.first == UInt8(ascii: "$") {
                isAbsolute = true
                digits = digits.dropFirst()
            }
            var number = 0
            var length = 0
            while let byte = digits.first {
                let letter = byte & 0xDF
                if isRow, byte >= 0x30, byte <= 0x39 {
                    number = number * 10 + Int(byte) - 0x30
                } else if !isRow, letter >= 0x41, letter <= 0x5A {
                    number = number * 26 + Int(letter) - 0x40
                } else {
                    break
                }
                length += 1
                guard length <= 7 else { return false }
                digits = digits.dropFirst()
            }
            guard length > 0 else { continue }  // a whole row has no column, a whole column no row
            guard number >= 1, number <= (isRow ? L2Reference.lastRow : L2Reference.lastColumn) else { return false }
            ends.append((number, isRow, isAbsolute))
            text += [0, isRow ? 1 : 2, isAbsolute ? 1 : 2]
            rest = digits
        }
        return rest.isEmpty && ends.count > start
    }

    fileprivate func addresses(baseRow: Int, baseColumn: Int) -> [Address] {
        ends.map { end in
            if end.isAbsolute { return .fixed(end.position) }
            return end.isRow ? .rowOffset(end.position - baseRow) : .columnOffset(end.position - baseColumn)
        }
    }

    private static func isRandom(_ name: ArraySlice<UInt8>) -> Bool {
        let upper = String(decoding: name, as: UTF8.self).uppercased()
        let plain = upper.split(separator: ".").last.map(String.init) ?? upper
        return ["RAND", "RANDBETWEEN", "RANDARRAY"].contains(plain)
    }

    /// Things that look like an address outside quotes, counted without the lexer: a word that is a cell and is
    /// not the name of a function or a sheet, and both ends of `A:C` and `3:5`.
    /// nil: a quote that never closes.
    static func countAddresses(_ bytes: [UInt8]) -> Int? {
        enum Word { case cell, column, row, none }
        func classify(_ word: ArraySlice<UInt8>) -> Word {
            var letters = 0
            var digits = 0
            var column = 0
            var row = 0
            var previousIsDollar = false
            for byte in word {
                let letter = byte & 0xDF
                if byte == UInt8(ascii: "$") {
                    // before the letters or before the digits, once each
                    if previousIsDollar || digits > 0 { return .none }
                    previousIsDollar = true
                    continue
                }
                if letter >= 0x41, letter <= 0x5A, digits == 0, letters == 0 || !previousIsDollar {
                    letters += 1
                    column = column * 26 + Int(letter) - 0x40
                } else if byte >= 0x30, byte <= 0x39 {
                    digits += 1
                    row = row * 10 + Int(byte) - 0x30
                } else {
                    return .none
                }
                if letters > 3 || digits > 7 { return .none }
                previousIsDollar = false
            }
            guard !previousIsDollar, column <= L2Reference.lastColumn, row <= L2Reference.lastRow else { return .none }
            if digits > 0, row == 0 { return .none }
            if letters > 0 { return digits > 0 ? .cell : .column }
            return digits > 0 ? .row : .none
        }
        func isWord(_ byte: UInt8) -> Bool {
            let letter = byte & 0xDF
            return letter >= 0x41 && letter <= 0x5A || byte >= 0x30 && byte <= 0x39 || byte >= 0x80
                || [UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "\\"), UInt8(ascii: "$"), UInt8(ascii: "?")]
                    .contains(byte)
        }
        var count = 0
        var index = 0
        var pending: Word?  // the word before a ":"
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                index += 1
                while index < bytes.count, bytes[index] != byte { index += 1 }
                guard index < bytes.count else { return nil }
                index += 1  // a doubled quote starts the next piece at once
                pending = nil
                continue
            }
            guard isWord(byte) else {
                if byte != UInt8(ascii: ":") { pending = nil }
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, isWord(bytes[index]) { index += 1 }
            let after = index < bytes.count ? bytes[index] : 0
            var word = classify(bytes[start..<index])
            if after == UInt8(ascii: "(") || after == UInt8(ascii: "!") { word = .none }
            switch word {
            case .cell: count += 1
            case .column: if case .column? = pending { count += 2 }
            case .row: if case .row? = pending { count += 2 }
            case .none: break
            }
            pending = after == UInt8(ascii: ":") ? word : nil
        }
        return count
    }
}

// MARK: - reading

extension FormatRules {
    fileprivate enum Kind {
        /// The answer depends on the cell alone.
        case cell
        /// It depends on the whole range, and the format is a `dxf`.
        case range
        /// Never changed: equal only to itself, with the same priority on the same cells.
        case fixed
    }

    fileprivate struct Rule {
        var kind = Kind.fixed
        var priority: Int?
        /// Attributes but the priority, the content of the `dxf`, children but the formulas.
        var text: [UInt8] = []
        var formulas: [String] = []
        /// `x14:id` in the `extLst` of the rule.
        var extensionIDs: [String] = []
        /// `id` of an x14 rule.
        var pairID: String?
        /// Of all its bytes.
        var digest: [UInt8] = []
    }

    fileprivate struct Block {
        var areas: [CellArea] = []
        /// Of `extLst`: x14 rules.
        let isExtended: Bool
        /// A pivot table, an extension or an unknown attribute: the rules are not compared with others.
        var isFixed: Bool
        /// The start tag without the value of `sqref`.
        var tag: [UInt8] = []
        /// What makes the block fixed.
        var text: [UInt8] = []
        var rules: [Rule] = []
    }

    /// nil: something could not be read.
    private static func read(
        _ formatting: [UInt8], styles: L2Styles, limits: ReadLimits
    ) throws(L2Error) -> [Block]? {
        let handler = FormatRulesHandler(styles: styles)
        do throws(SpliceError) {
            let summary = try XMLTagWalk.run(
                handler, over: MemoryByteSource(formatting), vocabulary: FormatRulesHandler.vocabulary,
                tracked: FormatRulesHandler.elements, limits: limits)
            return summary.stoppedEarly ? nil : handler.blocks
        } catch {
            if error == .cancelled { throw .cancelled }
            return nil
        }
    }
}

/// XML without what means nothing: quotes, the order of attributes, white space between tags, `<a/>` or `<a></a>`.
enum L2Canonical {
    /// Appends the description of whole elements; false: the bytes are not what this reader knows.
    static func append(_ bytes: UnsafeBufferPointer<UInt8>, to text: inout [UInt8]) -> Bool {
        var attributes: [L2Attribute] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<") else {
                let start = index
                while index < bytes.count, bytes[index] != UInt8(ascii: "<") { index += 1 }
                if !bytes[start..<index].allSatisfy(L2Tag.isSpace) { text += bytes[start..<index] }
                continue
            }
            let start = index
            guard index + 1 < bytes.count else { return false }
            // a comment, CDATA or an instruction has no place here
            if bytes[index + 1] == UInt8(ascii: "!") || bytes[index + 1] == UInt8(ascii: "?") { return false }
            var quote: UInt8?
            while index < bytes.count, quote != nil || bytes[index] != UInt8(ascii: ">") {
                if quote == bytes[index] {
                    quote = nil
                } else if quote == nil, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") {
                    quote = bytes[index]
                }
                index += 1
            }
            guard index < bytes.count else { return false }
            index += 1
            if bytes[start + 1] == UInt8(ascii: "/") {
                text.append(UInt8(ascii: ">"))
                continue
            }
            let tag = UnsafeBufferPointer(rebasing: bytes[start..<index])
            guard L2Tag.scan(tag, into: &attributes) else { return false }
            text.append(UInt8(ascii: "<"))
            text += tag[L2Tag.name(tag)]
            attributes.sort { tag[$0.name].lexicographicallyPrecedes(tag[$1.name]) }
            for attribute in attributes { append(attribute, of: tag, to: &text) }
            text.append(UInt8(ascii: "/"))
            if bytes[index - 2] == UInt8(ascii: "/") { text.append(UInt8(ascii: ">")) }
        }
        return true
    }

    static func append(_ attribute: L2Attribute, of tag: UnsafeBufferPointer<UInt8>, to text: inout [UInt8]) {
        text.append(0x20)
        text += tag[attribute.name]
        text.append(UInt8(ascii: "\""))
        text += tag[attribute.value]
        text.append(UInt8(ascii: "\""))
    }
}

private final class FormatRulesHandler: XMLTagHandler {
    private static let block = XMLName(.spreadsheetML, "conditionalFormatting")
    private static let rule = XMLName(.spreadsheetML, "cfRule")
    private static let formula = XMLName(.spreadsheetML, "formula")
    private static let extensions = XMLName(.spreadsheetML, "extLst")
    private static let extendedBlock = XMLName(.spreadsheetML2009, "conditionalFormatting")
    private static let extendedRule = XMLName(.spreadsheetML2009, "cfRule")
    private static let extendedID = XMLName(.spreadsheetML2009, "id")
    static let elements = [block, rule, formula, extensions, extendedBlock, extendedRule, extendedID]
    static let vocabulary = XMLVocabulary(elements)

    private static let cellTypes: Set<String> = [
        "expression", "cellIs", "containsText", "notContainsText", "beginsWith", "endsWith", "containsBlanks",
        "notContainsBlanks", "containsErrors", "notContainsErrors", "timePeriod",
    ]
    private static let rangeTypes: Set<String> = ["duplicateValues", "uniqueValues", "top10", "aboveAverage"]
    /// Attributes whose value may be left out (§18.3.1.10).
    private static let defaults = [
        "stopIfTrue": "0", "aboveAverage": "1", "percent": "0", "bottom": "0", "equalAverage": "0",
    ]

    private static func names(_ id: XMLNameID?, _ name: XMLName) -> Bool {
        guard let id, let known = vocabulary.id(of: name) else { return false }
        return id == known
    }

    private let styles: L2Styles
    private(set) var blocks: [FormatRules.Block] = []
    private var block: FormatRules.Block?
    private var blockDepth = 0
    private var rule: FormatRules.Rule?
    private var hasRanges = false
    private var attributes: [L2Attribute] = []

    init(styles: L2Styles) {
        self.styles = styles
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard block != nil else {
            let isMain = Self.names(element.name, Self.block)
            guard isMain || Self.names(element.name, Self.extendedBlock) else { return .proceed }
            blockDepth = element.depth
            window.hold(from: tag.start)
            return startBlock(tag, window, isExtended: !isMain) ? .proceed : .stop
        }
        if element.depth == blockDepth + 1 {
            guard Self.names(element.name, Self.rule) || Self.names(element.name, Self.extendedRule) else {
                return .skipChildren
            }
            return startRule(tag, window) ? .proceed : .stop
        }
        if block?.isExtended == false, Self.names(element.name, Self.formula), element.depth == blockDepth + 2 {
            return .collectText
        }
        return Self.names(element.name, Self.extendedID) ? .collectText : .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        if Self.names(name, Self.formula) {
            rule?.formulas.append(value)
        } else {
            rule?.extensionIDs.append(String(value.filter { !$0.isWhitespace }))
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard block != nil else { return .proceed }
        switch element.depth {
        case blockDepth:
            window.release()
            guard let block, hasRanges, !block.areas.isEmpty else { return .stop }
            blocks.append(block)
            self.block = nil
        case blockDepth + 1:
            if Self.names(name, Self.rule) || Self.names(name, Self.extendedRule) {
                return endRule(element, window) ? .proceed : .stop
            }
            return endOther(element, window) ? .proceed : .stop
        case blockDepth + 2 where block?.isExtended == false:
            if Self.names(name, Self.formula) { return .proceed }
            if Self.names(name, Self.extensions) { rule?.kind = .fixed }
            var text = rule?.text ?? []
            guard window.withBytes(element.range, { L2Canonical.append($0, to: &text) }) == true else { return .stop }
            rule?.text = text
        default: break
        }
        return .proceed
    }

    private func startBlock(_ tag: XMLTagSpan, _ window: XMLTagWindow, isExtended: Bool) -> Bool {
        var block = FormatRules.Block(isExtended: isExtended, isFixed: isExtended)
        hasRanges = false
        let isReadable = window.withBytes(tag.range) { bytes in
            guard L2Tag.scan(bytes, into: &attributes) else { return false }
            block.tag = Array(bytes)
            guard !isExtended else { return true }
            for attribute in attributes {
                if L2Tag.equals(attribute.name, in: bytes, "sqref") {
                    guard takesRanges(bytes[attribute.value]),
                        let areas = L2Reference.areas(Array(bytes[attribute.value]))
                    else { return false }
                    block.areas = areas
                    block.tag.removeSubrange(attribute.value)
                    hasRanges = true
                } else if L2Tag.equals(attribute.name, in: bytes, "pivot"),
                    L2Tag.boolean(attribute.value, in: bytes) == false
                {
                    continue
                } else {
                    block.isFixed = true
                    L2Canonical.append(attribute, of: bytes, to: &block.text)
                }
            }
            return hasRanges
        }
        self.block = block
        return isReadable == true
    }

    /// As many ranges as the analysis takes from a whole workbook; more are not read at all.
    private static let rangeLimit = 1_000_000
    private var ranges = 0

    private func takesRanges(_ text: some Collection<UInt8>) -> Bool {
        ranges += 1
        for byte in text where L2Tag.isSpace(byte) { ranges += 1 }
        return ranges <= Self.rangeLimit
    }

    /// A child of the block that is no rule: `xm:sqref` of x14, or an extension.
    private func endOther(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        guard var block else { return false }
        if block.isExtended {
            let isRanges = window.withBytes(element.startTag) { bytes in
                L2Tag.equals(L2Tag.local(L2Tag.name(bytes), in: bytes), in: bytes, "sqref")
            }
            if isRanges == true {
                guard !hasRanges, let text = window.bytes(element.content), takesRanges(text),
                    let areas = L2Reference.areas(text)
                else {
                    return false
                }
                block.areas = areas
                hasRanges = true
                self.block = block
                return true
            }
        }
        block.isFixed = true
        guard window.withBytes(element.range, { L2Canonical.append($0, to: &block.text) }) == true else { return false }
        self.block = block
        return true
    }

    private func startRule(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        guard let block else { return false }
        var rule = FormatRules.Rule()
        let isReadable = window.withBytes(tag.range) { bytes in
            guard L2Tag.scan(bytes, into: &attributes) else { return false }
            attributes.sort { bytes[$0.name].lexicographicallyPrecedes(bytes[$1.name]) }
            for attribute in attributes {
                let value = String(decoding: bytes[attribute.value], as: UTF8.self)
                switch String(decoding: bytes[attribute.name], as: UTF8.self) {
                case "priority":
                    guard let priority = L2Tag.integer(attribute.value, in: bytes) else { return false }
                    rule.priority = priority
                case "id" where block.isExtended:
                    rule.pairID = value
                    L2Canonical.append(attribute, of: bytes, to: &rule.text)
                case "type" where !block.isExtended:
                    if Self.cellTypes.contains(value) { rule.kind = .cell }
                    if Self.rangeTypes.contains(value) { rule.kind = .range }
                    L2Canonical.append(attribute, of: bytes, to: &rule.text)
                case "dxfId" where !block.isExtended:
                    // a format that is not there equals only the same number
                    rule.text += " dxf".utf8
                    let index = L2Tag.integer(attribute.value, in: bytes)
                    if let digest = index.flatMap(styles.differentialFormat) {
                        rule.text.append(1)
                        rule.text += digest
                    } else {
                        rule.text.append(0)
                        FormatRules.append(Array(value.utf8), to: &rule.text)
                    }
                case let name:
                    let plain = ["true": "1", "false": "0"][value] ?? value
                    if let standard = Self.defaults[name] {
                        if plain == standard { continue }
                        rule.text += " \(name)=\(plain)".utf8
                    } else {
                        L2Canonical.append(attribute, of: bytes, to: &rule.text)
                    }
                }
            }
            // the order of a main rule is never a guess
            return block.isExtended || rule.priority != nil
        }
        self.rule = rule
        return isReadable == true
    }

    private func endRule(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        guard var rule else { return false }
        self.rule = nil
        guard let bytes = window.bytes(element.range) else { return false }
        rule.digest = Array(SHA256.hash(data: bytes))
        // nothing in an x14 rule changes: its bytes stand for it
        if block?.isExtended == true { rule.text = rule.digest }
        block?.rules.append(rule)
        return true
    }
}
