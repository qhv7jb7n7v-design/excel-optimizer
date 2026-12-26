// Empty runs (24) and texts too long for a cell (12) in the shared strings, and the texts of the headings that rule K2 needs.

import XLCore
import XLPackage

extension RepairRun {
    private var stringPart: PartName? {
        context.format.mainPart.flatMap { context.graph.parts(of: $0, "sharedStrings").first }
    }

    mutating func repairStrings() throws {
        guard let part = stringPart else { return }
        let taken = take(["emptyRun", "longText"], of: part)
        guard !taken.isEmpty else { return }
        let pass = RunPass(part: part, readsTexts: taken["longText"] != nil)
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        found.add(pass.drafts)
        if !pass.longTexts.isEmpty { try shorten(pass.longTexts, in: part) }
        settle(taken, seen: ["emptyRun": pass.drafts.count, "longText": pass.longTexts.count])
    }

    // MARK: 12

    /// The cells that show these strings are found by one more reading of the sheets.
    private mutating func shorten(_ texts: [Int: LongText], in part: PartName) throws {
        var cells: [Int: [ContentPlace]] = [:]
        var seen: Set<PartName> = []
        for sheet in context.sheets.entries where sheet.kind == .worksheet {
            guard let sheet = sheet.part, seen.insert(sheet).inserted else { continue }
            let pass = StringUsePass(Set(texts.keys))
            // a sheet nobody could look into may show them too
            guard try read(sheet, pass), !pass.isUnclear else {
                return found.leave(.opening("longText"), .unreadable, [.part(part)])
            }
            for (number, use) in pass.uses {
                cells[number, default: []].append(
                    .cells(sheet: .part(sheet), name: title(sheet), range: use.area, count: use.count))
            }
        }
        for (number, text) in texts.sorted(by: { $0.key < $1.key }) {
            let places = cells[number] ?? [.part(part)]
            guard let place = places.first, var draft = text.draft(at: place, in: part) else {
                found.leave(.opening("longText"), .ambiguous, places)
                continue
            }
            draft.alsoAt = Array(places.dropFirst())
            found.add(draft)
        }
    }

    /// The texts of these shared strings; nil: the part cannot be read.
    func strings(_ wanted: Set<Int>) throws -> [Int: String]? {
        guard !wanted.isEmpty else { return [:] }
        guard let part = stringPart else { return nil }
        let pass = StringTextPass(wanted)
        return try read(part, pass) ? pass.texts : nil
    }

    /// How many shared strings there are, or why nobody can tell: a text is lost only when no list of strings is
    /// anywhere else in the file, and this one is read to its last item.
    func stringCount() throws -> (count: Int?, reason: ContentLeftover.Reason) {
        let part = stringPart
        if let reason = try search.look(for: .strings, besides: Set([part].compactMap { $0 })).reason {
            return (nil, reason)
        }
        guard let part else { return (0, .ambiguous) }
        let pass = StringTextPass([])
        guard try read(part, pass) else { return (nil, .unreadable) }
        return (pass.isClear ? pass.count : nil, .ambiguous)
    }
}

/// A text that is longer than a cell may hold, in the pieces it is written in.
struct LongText {
    struct Piece {
        let text: String
        /// Of its `t`; nil: an element on the way has a name we do not know.
        let site: [NodeStep]?
    }

    let text: String
    let pieces: [Piece]
    var cell: CellAddress?

    /// Everything after the limit goes; a run that has nothing left goes as a whole, for an empty one is a cause itself.
    func draft(at place: ContentPlace, in part: PartName) -> RepairDraft? {
        var left = InlineTextCheck.limit
        var kept = ""
        var edits: [ContentEdit] = []
        for piece in pieces {
            let start = RepairTexts.cut(piece.text, to: left)
            kept += start
            guard start != piece.text else {
                left -= OpeningText.length(of: piece.text)
                continue
            }
            left = 0
            guard let site = piece.site else { return nil }
            let isRun = site.dropLast().last?.name == "r"
            edits.append(
                isRun && start.isEmpty
                    ? ContentEdit(part: part, site: .node(site.dropLast()), operation: .remove)
                    : ContentEdit(part: part, site: .node(site), operation: .setText(start)))
        }
        guard !edits.isEmpty, text.utf8.starts(with: kept.utf8) else { return nil }
        return RepairDraft(
            kind: .longText, place: place, before: .content(text), after: .content(kept), loss: .data, edits: edits)
    }
}

/// An empty run with another run after it. The last run may be empty.
private final class RunPass: RepairPass {
    private static let shared = RepairNames(["sst", "si", "r", "rPr", "t"])

    private let part: PartName
    private let readsTexts: Bool
    private var hasText = false
    private var isInText = false
    /// The run before this one, when it is empty.
    private var empty: [NodeStep]?
    private var number = -1
    private var pieces: [LongText.Piece] = []
    private var bytes: [UInt8] = []
    private(set) var drafts: [RepairDraft] = []
    /// By the number of the string.
    private(set) var longTexts: [Int: LongText] = [:]

    init(part: PartName, readsTexts: Bool) {
        self.part = part
        self.readsTexts = readsTexts
        super.init(Self.shared)
    }

    override var takesTextPieces: Bool { true }

    override func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard isInText else { return }
        hasText = true
        if readsTexts { self.bytes += bytes }
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        switch (element.depth, key) {
        case (1, _):
            empty = nil
            pieces.removeAll(keepingCapacity: true)
            if key == "si" { number += 1 }
        case (2, "t"): isInText = self.key(at: 1) == "si"
        case (2, "r"):
            if let site = empty {
                drafts.append(
                    RepairDraft(
                        kind: .emptyRun, place: .part(part), loss: .none,
                        edits: [ContentEdit(part: part, site: .node(site), operation: .remove)]))
            }
            (empty, hasText) = (nil, false)
        case (3, "t"): isInText = self.key(at: 2) == "r"
        // what a run of nothing we know holds is not for us to throw away
        case (3, let key) where key != "rPr" && self.key(at: 2) == "r": hasText = true
        default: break
        }
        if key == "t" { bytes.removeAll(keepingCapacity: true) }
        return .proceed
    }

    override func closed(_ key: String, depth: Int) {
        if isInText, key == "t", depth == 2 || depth == 3 {
            isInText = false
            if readsTexts {
                pieces.append(LongText.Piece(text: String(decoding: bytes, as: UTF8.self), site: site()))
            }
        }
        if depth == 2, key == "r", !hasText { empty = site() }
        guard depth == 1, readsTexts, pieces.reduce(0, { $0 + $1.text.utf8.count }) > StringOpening.limit else {
            return
        }
        let text = pieces.map(\.text).joined()
        if OpeningText.length(of: text) > StringOpening.limit {
            longTexts[number] = LongText(text: text, pieces: pieces)
        }
    }
}

/// Which cells show some of the shared strings.
private final class StringUsePass: RepairPass {
    private static let shared = RepairNames(["worksheet", "sheetData", "row", "c", "v", "@r", "@t"])

    private let wanted: Set<Int>
    private let ids: (address: XMLNameID?, type: XMLNameID?)
    private var cell: CellAddress?
    private var row = 0
    private var column = 0
    private(set) var uses: [Int: (area: CellArea, count: Int)] = [:]
    /// Some cell says a number of a string that is no number: it may be one of them, and nobody would be told.
    private(set) var isUnclear = false

    init(_ wanted: Set<Int>) {
        self.wanted = wanted
        ids = (Self.shared.id("@r"), Self.shared.id("@t"))
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 2 {
            row = ids.address.flatMap { element.integer($0).value } ?? row + 1
            column = 0
        }
        if element.depth == 3, key == "c" {
            // a cell without an address follows the one before it
            let written = ids.address.flatMap { element.cellAddress($0).value }
            column = written?.column ?? column + 1
            cell = CellAddress(row: written?.row ?? row, column: column)
            // "s"
            guard let type = ids.type, element.shortCode(type) == 0x73 else { return .skipChildren }
        }
        return element.depth == 4 && key == "v" ? .collectText : .proceed
    }

    override func read(_ text: String, _ key: String, depth: Int) {
        guard let cell, !text.allSatisfy(\.isWhitespace) else { return }
        guard let number = RepairTexts.index(text) else {
            isUnclear = true
            return
        }
        guard wanted.contains(number) else { return }
        let area = cell.area
        guard let known = uses[number] else {
            uses[number] = (area, 1)
            return
        }
        uses[number] = (
            CellArea(
                firstRow: min(known.area.firstRow, area.firstRow),
                firstColumn: min(known.area.firstColumn, area.firstColumn),
                lastRow: max(known.area.lastRow, area.lastRow),
                lastColumn: max(known.area.lastColumn, area.lastColumn)), known.count + 1
        )
    }
}

private final class StringTextPass: RepairPass {
    private static let shared = RepairNames(["sst", "si", "r", "t", "extLst"])

    private let wanted: Set<Int>
    private(set) var texts: [Int: String] = [:]
    private var number = -1
    var count: Int { number + 1 }
    /// Nothing in the list is of a name we do not know: it may be a string.
    private(set) var isClear = true
    private var isWanted = false

    init(_ wanted: Set<Int>) {
        self.wanted = wanted
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth < 2, key != (element.depth == 0 ? "sst" : "si"), key != "extLst" { isClear = false }
        if element.depth == 1, key == "si" {
            number += 1
            isWanted = wanted.contains(number)
            if isWanted { texts[number] = "" }
        }
        let isShown = element.depth == 2 || element.depth == 3 && self.key(at: 2) == "r"
        return isWanted && isShown && key == "t" ? .collectText : .proceed
    }

    override func read(_ text: String, _ key: String, depth: Int) { texts[number, default: ""] += text }
}
