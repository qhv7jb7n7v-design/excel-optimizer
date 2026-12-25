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
        var cells: [Int: [(sheet: PartName, area: CellArea, count: Int)]] = [:]
        var seen: Set<PartName> = []
        for sheet in context.sheets.entries where sheet.kind == .worksheet {
            guard let sheet = sheet.part, seen.insert(sheet).inserted else { continue }
            let pass = StringUsePass(Set(texts.keys))
            guard try read(sheet, pass) else { continue }
            for (number, use) in pass.uses { cells[number, default: []].append((sheet, use.area, use.count)) }
        }
        for (number, text) in texts.sorted(by: { $0.key < $1.key }) {
            // one correction has one place: the first sheet that shows the text
            let place = cells[number]?.first.map { use in
                ContentPlace.cells(sheet: .part(use.sheet), name: title(use.sheet), range: use.area, count: use.count)
            }
            guard let draft = text.draft(at: place ?? .part(part), in: part) else {
                found.leave(.opening("longText"), .ambiguous, [place ?? .part(part)])
                continue
            }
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

    /// How many shared strings there are; nil: the part cannot be read.
    func stringCount() throws -> Int? {
        guard let part = stringPart else { return 0 }
        let pass = StringTextPass([])
        return try read(part, pass) ? pass.count : nil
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
    private static let shared = RepairNames(["sst", "si", "r", "t"])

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
    private(set) var uses: [Int: (area: CellArea, count: Int)] = [:]

    init(_ wanted: Set<Int>) {
        self.wanted = wanted
        ids = (Self.shared.id("@r"), Self.shared.id("@t"))
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 3, key == "c" {
            // "s"
            guard let type = ids.type, element.shortCode(type) == 0x73 else { return .skipChildren }
            cell = ids.address.flatMap { element.cellAddress($0).value }
                .flatMap { CellAddress(row: $0.row, column: $0.column) }
        }
        return element.depth == 4 && key == "v" ? .collectText : .proceed
    }

    override func read(_ text: String, _ key: String, depth: Int) {
        guard let cell, let number = Int(text), wanted.contains(number) else { return }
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
    private static let shared = RepairNames(["sst", "si", "r", "t"])

    private let wanted: Set<Int>
    private(set) var texts: [Int: String] = [:]
    private var number = -1
    var count: Int { number + 1 }
    private var isWanted = false

    init(_ wanted: Set<Int>) {
        self.wanted = wanted
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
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
