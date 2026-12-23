import XLPackage

/// What RANGE-003 did to one sheet.
package struct FormatTally: Sendable, Hashable {
    /// All of the sheet, changed or not.
    package var blocks: Int64 = 0
    package var rules: Int64 = 0

    package var removedBlocks: Int64 = 0
    /// Elements that gave way to several.
    package var splitBlocks: Int64 = 0
    package var removedRules: Int64 = 0
    /// Bytes of the removed rules; of the whole element where none is left.
    package var cutBytes: Int64 = 0
    /// How much longer the sheet is after all of it, new ranges and split elements included; negative: shorter.
    /// Without the new numbers of links, whose digits are LINK-001's.
    package var sizeChange: Int64 = 0
}

/// Applies `SheetEdit.formats` (RANGE-003) to the `conditionalFormatting` elements of a worksheet: a part of the one
/// pass of `SheetCutter` (design 3.2, section 2.3, item 6; techcard RANGE-003, item 7).
///
/// - No group: the element goes. One: rules are cut in place and `sqref` gets its value, every other byte stays.
///   Several: a start tag with its `sqref`, the bytes of its rules and the end tag for each group.
/// - A group with the areas of the element, in their order, keeps the bytes of its `sqref` however they are written:
///   the plan is made from areas and says `A1:A1048576` for `A:A`. L2 accepts exactly that (`DeclaredChanges`).
/// - Rules the plan does not name for a changed element are not guessed: the count must agree.
/// - The rules of a split element are written anew, so the new numbers of links go into that text (`renumber`): a
///   patch of the source would meet the one of the element.
/// - `extLst`, other namespaces and comments are never cut or repeated: such an edit is refused.
final class FormatBlockCutter {
    /// ADR-0012, item 2: per sheet.
    static let maxRules: Int64 = 200_000
    static let maxBytes: Int64 = 64 << 20

    static let block = XMLName(.spreadsheetML, "conditionalFormatting")
    static let rule = XMLName(.spreadsheetML, "cfRule")
    static let names = [
        XMLName(.spreadsheetML, "worksheet"), block, rule, XMLName(.spreadsheetML, "extLst"), XMLName(nil, "sqref"),
    ]

    private(set) var tally = FormatTally()
    /// Found since the last `takePatches`, in any order.
    private var ready: [SplicePatch] = []
    var hasPatches: Bool { !ready.isEmpty }

    private struct Plan {
        let edit: FormatBlockEdit
        /// By rule: the group it goes to, nil if it is removed.
        let owner: [Int?]
    }
    private var plans: [Int: Plan] = [:]
    private let lastBlock: Int
    private let maxRules: Int64
    private let maxBytes: Int64

    private let worksheetID, blockID, ruleID, extensionID, areasID: XMLNameID?

    // the open element
    private var inBlock = false
    private var plan: Plan?
    private var areas: (text: String, value: Range<Int64>)?
    private var rules: [Range<Int64>] = []
    private var ruleCount = 0
    private var inRule = false
    /// New digits in the rules of an element that is split, in order.
    private var digits: [(range: Range<Int64>, new: [UInt8])] = []
    /// Text of the rules read, and of the elements built: both are held in memory.
    private var ruleBytes: Int64 = 0
    private var builtBytes: Int64 = 0

    /// nil: the edits contradict themselves.
    init?(
        _ edits: [FormatBlockEdit], vocabulary: XMLVocabulary, maxRules: Int64 = FormatBlockCutter.maxRules,
        maxBytes: Int64 = FormatBlockCutter.maxBytes
    ) {
        self.maxRules = maxRules
        self.maxBytes = maxBytes
        lastBlock = edits.map(\.block).max() ?? -1
        worksheetID = vocabulary.id(of: Self.names[0])
        blockID = vocabulary.id(of: Self.block)
        ruleID = vocabulary.id(of: Self.rule)
        extensionID = vocabulary.id(of: Self.names[3])
        areasID = vocabulary.id(of: Self.names[4])
        for edit in edits {
            guard let owner = Self.owners(edit), plans[edit.block] == nil else { return nil }
            plans[edit.block] = Plan(edit: edit, owner: owner)
        }
    }

    /// Every rule at most once, in the order of the element within its group; the ranges need no escaping.
    private static func owners(_ edit: FormatBlockEdit) -> [Int?]? {
        guard edit.block >= 0, edit.rules > 0, edit.rules <= Int(maxRules) else { return nil }
        var owner = [Int?](repeating: nil, count: edit.rules)
        for (index, group) in edit.groups.enumerated() {
            guard !group.rules.isEmpty, isAreaList(group.sqref) else { return nil }
            var last = -1
            for rule in group.rules {
                guard rule > last, rule < edit.rules, owner[rule] == nil else { return nil }
                owner[rule] = index
                last = rule
            }
        }
        return owner
    }

    private static func isAreaList(_ text: String) -> Bool {
        var previous = UInt8(ascii: " ")
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: ":"): break
            case UInt8(ascii: " "): if previous == byte { return false }
            default: return false
            }
            previous = byte
        }
        return previous != UInt8(ascii: " ")
    }

    /// The same areas in the same order. What cannot be read is the same only as text.
    private static func isSame(_ planned: String, _ written: String) -> Bool {
        if planned == written { return true }
        guard let planned = areas(planned), let written = areas(written) else { return false }
        return planned == written
    }

    /// `A1`, `A1:B2`, `A:C`, `3:5`, with or without "$", separated by white space; nil for anything else.
    private static func areas(_ text: String) -> [CellArea]? {
        var result: [CellArea] = []
        for piece in text.utf8.split(whereSeparator: RawTag.isSpace) {
            let ends = piece.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            guard ends.count <= 2, let first = ends.first.flatMap(corner), let last = ends.last.flatMap(corner),
                (first.row == nil) == (last.row == nil), (first.column == nil) == (last.column == nil),
                ends.count == 2 || (first.row != nil && first.column != nil)
            else { return nil }
            let rows = [first.row ?? 1, last.row ?? XMLCellAddress.maxRow].sorted()
            let columns = [first.column ?? 1, last.column ?? XMLCellAddress.maxColumn].sorted()
            result.append(
                CellArea(firstRow: rows[0], firstColumn: columns[0], lastRow: rows[1], lastColumn: columns[1]))
        }
        return result.isEmpty ? nil : result
    }

    /// nil: not a cell, a column or a row of a sheet.
    private static func corner(_ text: Substring.UTF8View) -> (row: Int?, column: Int?)? {
        let dollar = UInt8(ascii: "$")
        var rest = text
        if rest.first == dollar { rest = rest.dropFirst() }
        var column: Int?
        while let byte = rest.first, case let letter = byte & 0xDF, letter >= 0x41, letter <= 0x5A {
            let value = (column ?? 0) * 26 + Int(letter) - 0x40
            guard value <= XMLCellAddress.maxColumn else { return nil }
            column = value
            rest = rest.dropFirst()
        }
        if column != nil, rest.first == dollar { rest = rest.dropFirst() }
        if rest.isEmpty { return column == nil || text.last == dollar ? nil : (nil, column) }
        var row = 0
        for byte in rest {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            row = row * 10 + Int(byte) - 0x30
            guard row <= XMLCellAddress.maxRow else { return nil }
        }
        return row == 0 ? nil : (row, column)
    }

    // MARK: numbers of links (ADR-0013)

    /// The window holds the bytes from the start of the open element on.
    var holdsBytes: Bool { inBlock && plan.map { $0.edit.groups.count != 1 } ?? false }

    /// What is being read goes: the open rule, or the whole element.
    var isRemoving: Bool {
        guard inBlock, let plan else { return false }
        if plan.edit.groups.isEmpty { return true }
        return inRule && plan.owner.indices.contains(ruleCount - 1) && plan.owner[ruleCount - 1] == nil
    }

    /// The open element is written anew, and `renumber` has to know of new digits in it.
    var isRewriting: Bool { inBlock && (plan?.edit.groups.count ?? 0) > 1 }

    func renumber(_ range: Range<Int64>, _ new: [UInt8]) { digits.append((range, new)) }

    func takePatches() -> [SplicePatch] {
        defer { ready.removeAll(keepingCapacity: true) }
        return ready
    }

    // MARK: events

    /// nil: go on.
    func start(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> SheetCutError? {
        if inBlock { return startInBlock(element, tag, window) }
        guard let name = element.name else { return nil }
        if name == blockID {
            guard element.depth == 1 else { return .unexpectedMarkup }
            return startBlock(element, tag, window)
        }
        if name == ruleID { return .unexpectedMarkup }
        if element.depth == 0, name != worksheetID { return .unexpectedMarkup }
        return nil
    }

    func end(_ element: XMLElementSpan, _ window: XMLTagWindow) -> SheetCutError? {
        guard inBlock else { return nil }
        if element.depth == 2, inRule { return endRule(element) }
        return element.depth == 1 ? endBlock(element, window) : nil
    }

    /// Call once, after the walk.
    func finish() -> SheetCutError? {
        tally.blocks > Int64(lastBlock) ? nil : .invalidEdit
    }

    // MARK: the element

    private func startBlock(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> SheetCutError? {
        inBlock = true
        plan = plans[Int(tally.blocks)]
        tally.blocks += 1
        ruleCount = 0
        rules.removeAll(keepingCapacity: true)
        digits.removeAll(keepingCapacity: true)
        areas = nil
        guard let plan else { return nil }
        guard let areasID, let text = element.attribute(areasID) else { return .unexpectedMarkup }
        // nil fails the walk
        guard let span = window.attribute(areasID, of: element, tag) else { return nil }
        areas = (text, span.value)
        // to look between the rules, and to copy them
        if plan.edit.groups.count != 1 { window.hold(from: tag.start) }
        return nil
    }

    private func startInBlock(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> SheetCutError? {
        if element.name == ruleID {
            guard element.depth == 2 else { return .unexpectedMarkup }
            inRule = true
            ruleCount += 1
            tally.rules += 1
            if tally.rules > maxRules { return .tooManyRules }
        } else if element.name == blockID {
            return .unexpectedMarkup
        }
        guard let plan else { return nil }
        if inRule {
            guard plan.owner.indices.contains(ruleCount - 1) else { return .countsDiffer }
            if plan.owner[ruleCount - 1] == nil, isForeign(element, tag, window) { return .unexpectedMarkup }
        } else if plan.edit.groups.count != 1 {
            // neither a rule nor inside one: it would be lost, or repeated
            return .unexpectedMarkup
        }
        return nil
    }

    /// Of an application this one does not know, or an extension. The prefix `xml` belongs to XML itself, and Excel
    /// writes `xml:space` on formulas (MS-OI29500, 18.3.1.43, b).
    private func isForeign(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        if element.namespace != .spreadsheetML || element.name == extensionID { return true }
        var found = false
        let isRead = window.withBytes(tag.range) { bytes in
            RawTag.forEachAttribute(bytes) { name, _ in
                guard let colon = name.firstIndex(of: UInt8(ascii: ":")) else { return }
                let prefix = name[..<colon]
                if !prefix.elementsEqual("xmlns".utf8), !prefix.elementsEqual("xml".utf8) { found = true }
            }
        }
        return isRead != true || found
    }

    private func endRule(_ element: XMLElementSpan) -> SheetCutError? {
        inRule = false
        let length = element.end - element.start
        ruleBytes += length
        if ruleBytes > maxBytes { return .tooManyRules }
        guard let plan else { return nil }
        if plan.owner[ruleCount - 1] == nil {
            tally.removedRules += 1
            if plan.edit.groups.count == 1 {
                tally.cutBytes += length
                add(.element, element.range)
            } else if !plan.edit.groups.isEmpty {
                tally.cutBytes += length
            }
        }
        if plan.edit.groups.count != 1 { rules.append(element.range) }
        return nil
    }

    private func endBlock(_ element: XMLElementSpan, _ window: XMLTagWindow) -> SheetCutError? {
        inBlock = false
        guard let plan else { return nil }
        guard ruleCount == plan.edit.rules else { return .countsDiffer }
        guard let areas else { return nil }  // the walk has failed
        if plan.edit.groups.count == 1 {
            let sqref = plan.edit.groups[0].sqref
            if !Self.isSame(sqref, areas.text) { add(.value, areas.value, replacement: Array(sqref.utf8)) }
            return nil
        }
        defer { window.release() }
        guard onlyRules(element, window) else { return .unexpectedMarkup }
        guard !plan.edit.groups.isEmpty else {
            tally.removedBlocks += 1
            tally.cutBytes += element.end - element.start
            add(.element, element.range)
            return nil
        }
        return split(element, plan.edit.groups, areas, window)
    }

    /// Nothing but white space between the rules.
    private func onlyRules(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        var from = element.contentStart
        for range in rules + [element.contentEnd..<element.end] {
            guard window.withBytes(from..<range.lowerBound, { $0.allSatisfy(RawTag.isSpace) }) == true else {
                return false
            }
            from = range.upperBound
        }
        return true
    }

    private func split(
        _ element: XMLElementSpan, _ groups: [FormatGroup], _ areas: (text: String, value: Range<Int64>),
        _ window: XMLTagWindow
    ) -> SheetCutError? {
        // the size first: a long start tag repeated for many rules is not
        let tagBytes = element.contentStart - element.start + (element.end - element.contentEnd)
        for group in groups { builtBytes += tagBytes + Int64(group.sqref.utf8.count) }
        builtBytes += element.end - element.start
        guard builtBytes <= maxBytes else { return .tooManyRules }

        var built: [UInt8] = []
        var isRead = true
        func copy(_ range: Range<Int64>) {
            if window.withBytes(range, { built.append(contentsOf: $0) }) == nil { isRead = false }
        }
        var growth: Int64 = 0
        func copyRule(_ range: Range<Int64>) {
            var from = range.lowerBound
            for change in digits[firstDigits(from: from)...].prefix(while: { $0.range.upperBound <= range.upperBound })
            {
                copy(from..<change.range.lowerBound)
                built.append(contentsOf: change.new)
                growth += Int64(change.new.count) - (change.range.upperBound - change.range.lowerBound)
                from = change.range.upperBound
            }
            copy(from..<range.upperBound)
        }
        for group in groups {
            if Self.isSame(group.sqref, areas.text) {
                copy(element.startTag)
            } else {
                copy(element.start..<areas.value.lowerBound)
                built.append(contentsOf: group.sqref.utf8)
                copy(areas.value.upperBound..<element.contentStart)
            }
            for rule in group.rules { copyRule(rules[rule]) }
            copy(element.contentEnd..<element.end)
        }
        guard isRead else { return .splice(.desync) }
        tally.splitBlocks += 1
        add(.element, element.range, replacement: built)
        tally.sizeChange -= growth
        return nil
    }

    /// The index of the first new digits at `offset` or after it.
    private func firstDigits(from offset: Int64) -> Int {
        var low = 0
        var high = digits.count
        while low < high {
            let middle = (low + high) / 2
            if digits[middle].range.lowerBound < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func add(_ kind: SplicePatch.Kind, _ range: Range<Int64>, replacement: [UInt8] = []) {
        tally.sizeChange += Int64(replacement.count) - (range.upperBound - range.lowerBound)
        ready.append(SplicePatch(kind, range, replacement: replacement))
    }
}
