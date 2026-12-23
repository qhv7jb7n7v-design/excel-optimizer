// Which defined names are in use and which may be offered for removal (NAME-001, 2.1, 2.3, 2.4; design 4.2, 4.1–4.3).
// A name is in use when it is reached from a place outside the names, then through the bodies of names in use. Names
// are matched by text: a word keeps the names of all sheets that are spelled like it.

import Foundation
import XLCore
import XLPackage

/// What the bodies of the names mention, in flat arrays: a book has up to 122 thousand of them.
struct NameBodies: Sendable {
    /// How often `[number]` is a link in one body; 0: only in a text constant or the like.
    struct Number: Sendable, Equatable {
        let number: UInt32
        var count: UInt32
    }

    private var texts: [UInt32] = []
    private var textEnds: [UInt32] = []
    private var numbers: [Number] = []
    private var numberEnds: [UInt32] = []
    /// Names with an `INDIRECT`, and with a `HYPERLINK`, of a computed address.
    private var indirect: Set<Int> = []
    private var addresses: Set<Int> = []
    /// Names that lead to one of `macroSheets`.
    private var macros: Set<Int> = []
    /// The keys of the titles of the macro sheets.
    private let macroSheets: Set<[UInt8]>
    private var scratch: [UInt8] = []

    init(macroSheets: Set<[UInt8]> = []) { self.macroSheets = macroSheets }

    var count: Int { textEnds.count }

    /// Numbers of the texts of `NameTable` the body mentions, in its formulas and text constants. Sorted.
    func texts(of name: Int) -> ArraySlice<UInt32> {
        texts[(name == 0 ? 0 : Int(textEnds[name - 1]))..<Int(textEnds[name])]
    }

    /// Sorted by number.
    func numbers(of name: Int) -> ArraySlice<Number> {
        numbers[(name == 0 ? 0 : Int(numberEnds[name - 1]))..<Int(numberEnds[name])]
    }

    func computesIndirect(_ name: Int) -> Bool { indirect.contains(name) }
    func computesAddress(_ name: Int) -> Bool { addresses.contains(name) }
    func leadsToMacroSheet(_ name: Int) -> Bool { macros.contains(name) }

    /// The body of the next name; `visit` gets every `[N]` of it that may be a link.
    mutating func add(_ body: String, _ names: NameTable?, _ visit: (BracketNumber) -> Void) {
        if let names {
            let start = texts.count
            NameBody.words(of: body) { word in
                guard let text = names.text(ofWord: word, scratch: &scratch) else { return }
                texts.append(UInt32(text))
            }
            if texts.count > start + 1 {
                let distinct = Set(texts[start...]).sorted()
                texts.replaceSubrange(start..., with: distinct)
            }
            if NameBody.mayCallAddress(body) {
                let collector = WordCollector(WordSearch(names: names, hasLinks: false))
                collector.formula(body, .closed)
                let use = collector.finish()
                if use.computesIndirect { indirect.insert(count) }
                if use.computesAddress { addresses.insert(count) }
            }
            if !macroSheets.isEmpty, !macroSheets.isDisjoint(with: NameBody.sheets(of: body)) { macros.insert(count) }
        }
        var found: [UInt32: UInt32] = [:]
        for number in BracketNumber.all(in: body) where 1...LinkUse.limit ~= number.number {
            found[number.number, default: 0] += number.meaning == .link ? 1 : 0
            visit(number)
        }
        numbers += found.sorted { $0.key < $1.key }.map { Number(number: $0.key, count: $0.value) }
        textEnds.append(UInt32(texts.count))
        numberEnds.append(UInt32(numbers.count))
    }
}

struct NameUse: Sendable {
    /// Why a name stays. The first that applies, in this order but for the last three, which come from a search.
    enum Reason: UInt8, Sendable, CaseIterable {
        /// `_xl…`: Office keeps all of them to itself; `Print_Area` and the like as other programs write them.
        case builtin
        case slicer
        /// The range a query fills.
        case queryTable
        case solver
        /// Of a custom view the workbook still has.
        case customView
        /// A macro of Excel 4.0 or of VBA, `Auto_Open…` and the like, a name that leads to a macro sheet.
        case macro
        /// A search by words would never find it.
        case notOneWord
        /// Two names of one scope differ at most by case.
        case duplicate
        /// `localSheetId` is no number.
        case unreadableScope
        /// A query reads the list of all names, or cannot be read: ordinary names, hidden or not, stay.
        case powerQueryList
        /// The macros could not be read: ordinary names, hidden or not, stay.
        case vbaUnreadable
        /// A formula, a chart, a table, a hyperlink, any other text or attribute; the text of a cell when the address
        /// of a `HYPERLINK` is computed.
        case mentioned
        case inQuery
        case inMacro
        /// The body of a name in use.
        case liveName
        /// `INDIRECT` with a computed address may call any name; only `#REF!` gives the same with a name and without.
        case indirect
    }

    /// More are not worked on (NAME-001, 14).
    static let limit = 200_000

    /// Per name; nil: unused.
    let reasons: [Reason?]
    /// A formula or a name in use calls `INDIRECT` with a computed address.
    let isIndirect: Bool
    /// The same of `HYPERLINK`: a text of a cell may name its target.
    let readsAddresses: Bool

    var kept: [Reason: Int] {
        reasons.reduce(into: [:]) { counts, reason in if let reason { counts[reason, default: 0] += 1 } }
    }

    static func decide(_ table: NameTable, _ bodies: NameBodies, _ mentions: BookMentions) -> NameUse {
        var reasons = [Reason?](repeating: nil, count: table.count)
        var pending: [Int] = []
        func keep(_ name: Int, _ reason: Reason) {
            guard reasons[name] == nil else { return }
            reasons[name] = reason
            pending.append(name)
        }
        let ofText = NamesByText(table)
        let ownReasons = (0..<table.textCount).map { reason(ofText: $0, table, mentions) }
        for name in 0..<table.count {
            if let reason = ownReasons[Int(table.textOf[name])] ?? reason(of: name, table, bodies, mentions) {
                keep(name, reason)
            }
        }
        for (texts, reason) in [
            (mentions.parts, Reason.mentioned), (mentions.cells, .mentioned), (mentions.queries, .inQuery),
            (mentions.macros, .inMacro),
        ] {
            for text in 0..<table.textCount where texts.contains(text) {
                for name in ofText[text] { keep(Int(name), reason) }
            }
        }
        var isIndirect = false
        var readsAddresses = mentions.computesAddress
        func keepAllButErrors() {
            isIndirect = true
            for name in 0..<table.count where table.kinds[name] != .refError { keep(name, .indirect) }
        }
        if mentions.computesIndirect { keepAllButErrors() }
        // a text is followed once, however many names mention it
        var followed = BookMentions.Texts(count: table.textCount)
        while let name = pending.popLast() {
            if !isIndirect, bodies.computesIndirect(name) { keepAllButErrors() }
            if bodies.computesAddress(name) { readsAddresses = true }
            for text in bodies.texts(of: name) where !followed.contains(Int(text)) {
                followed.insert(Int(text))
                for name in ofText[Int(text)] { keep(Int(name), .liveName) }
            }
        }
        return NameUse(reasons: reasons, isIndirect: isIndirect, readsAddresses: readsAddresses)
    }

    /// By the text alone (NAME-001, 2.4). MS-OI29500 2.1.568 m keeps every name that begins with `_xl` for Office.
    private static func reason(ofText text: Int, _ table: NameTable, _ mentions: BookMentions) -> Reason? {
        let key = table.key(ofText: text)
        func begins(with prefix: String) -> Bool { key.starts(with: prefix.utf8) }
        if begins(with: "_xl") || builtins.contains(where: { key.elementsEqual($0.utf8) }) { return .builtin }
        // Excel runs every macro whose name begins so
        if ["auto_open", "auto_close", "auto_activate", "auto_deactivate"].contains(where: begins) { return .macro }
        if ["slicer_", "срез_", "nativetimeline_", "timeline_"].contains(where: begins) { return .slicer }
        if begins(with: "externaldata") || mentions.queryTables.contains(text) { return .queryTable }
        if begins(with: "solver_") { return .solver }
        if let view = customView(key), mentions.views.contains(view) { return .customView }
        return nil
    }

    /// Without their `_xlnm.`, as other programs write them.
    private static let builtins = ["print_area", "print_titles", "criteria", "extract", "database"]

    private static func reason(
        of name: Int, _ table: NameTable, _ bodies: NameBodies, _ mentions: BookMentions
    ) -> Reason? {
        if table.kinds[name] == .macro || bodies.leadsToMacroSheet(name) { return .macro }
        if table.flags[name].contains(.notOneWord) { return .notOneWord }
        if table.flags[name].contains(.duplicate) { return .duplicate }
        if table.scopes[name] == NameTable.unreadableScope { return .unreadableScope }
        if [.ordinary, .hidden].contains(table.listing(of: name)) {
            if mentions.readsNameList { return .powerQueryList }
            if mentions.macrosAreUnreadable { return .vbaUnreadable }
        }
        return nil
    }

    /// The view of `z_<GUID>_.wvu.…`, as `BookMentions.views` spells it.
    private static func customView(_ key: ArraySlice<UInt8>) -> String? {
        let length = 36
        let rest = key.dropFirst(2 + length)
        guard key.starts(with: "z_".utf8), rest.starts(with: "_.wvu.".utf8) else { return nil }
        return String(decoding: key.dropFirst(2).prefix(length), as: UTF8.self)
    }
}

/// The names of every text: all of them, or those that pass a test.
struct NamesByText: Sendable {
    private var ends: [UInt32]
    private var names: [UInt32]

    init(_ table: NameTable, where isIncluded: (Int) -> Bool = { _ in true }) {
        ends = [UInt32](repeating: 0, count: table.textCount + 1)
        for (name, text) in table.textOf.enumerated() where isIncluded(name) { ends[Int(text) + 1] += 1 }
        for text in 0..<table.textCount { ends[text + 1] += ends[text] }
        names = [UInt32](repeating: 0, count: Int(ends[table.textCount]))
        var next = ends
        for (name, text) in table.textOf.enumerated() where isIncluded(name) {
            names[Int(next[Int(text)])] = UInt32(name)
            next[Int(text)] += 1
        }
    }

    /// Sorted.
    subscript(text: Int) -> ArraySlice<UInt32> { names[Int(ends[text])..<Int(ends[text + 1])] }
}
