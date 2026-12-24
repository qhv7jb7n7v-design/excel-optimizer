import Foundation
import XLPackage

// What the names of a workbook are to L2, whatever the plan says of them (design 4.2, 7.2; NAME-001, 2.3-2.4): which
// may not go, and which names in use make an address of a text. Its own list and its own reading of `xl/workbook.xml`.

/// The names in the order of the file.
private final class DefinedNameReader: XMLEventHandler {
    struct Entry {
        let position: Int
        let name: String
        /// Marked as a macro.
        let isMacro: Bool
        let body: String
    }

    private static let item = XMLName(.spreadsheetML, "definedName")
    private static let view = XMLName(.spreadsheetML, "customWorkbookView")
    private static let name = XMLName(nil, "name")
    private static let guid = XMLName(nil, "guid")
    private static let flags = ["function", "vbProcedure", "xlm"].map { XMLName(nil, $0) }
    /// Only a macro has them, whatever they say.
    private static let marks = ["shortcutKey", "functionGroupId"].map { XMLName(nil, $0) }
    private static let vocabulary = XMLVocabulary([item, view, name, guid] + flags + marks)
    private static let itemID = vocabulary.id(of: item)
    private static let viewID = vocabulary.id(of: view)
    private static let nameID = vocabulary.id(of: name)
    private static let guidID = vocabulary.id(of: guid)
    private static let flagIDs = flags.compactMap(vocabulary.id(of:))
    private static let markIDs = marks.compactMap(vocabulary.id(of:))

    private let visit: (Entry) -> Void
    private var next = 0
    private var open: (name: String, isMacro: Bool)?
    private var body = ""
    /// `XXXXXXXX_XXXX_…` in lower case, as names spell it. They stand behind the names in the file.
    private(set) var views: Set<String> = []

    private init(_ visit: @escaping (Entry) -> Void) {
        self.visit = visit
    }

    /// - Returns: the GUIDs of the custom views.
    static func read(
        _ source: any ByteSource, limits: ReadLimits, _ visit: @escaping (Entry) -> Void
    ) throws(SheetFormError) -> Set<String> {
        let handler = DefinedNameReader(visit)
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: vocabulary, limits: limits).parse(source, handler: handler)
            guard !summary.cancelled else { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return handler.views
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let id = element.name else { return .proceed }
        if id == Self.viewID, let guid = Self.guidID.flatMap({ element.attribute($0) }) {
            views.insert(guid.filter { $0 != "{" && $0 != "}" }.replacing("-", with: "_").lowercased())
        }
        guard id == Self.itemID else { return .proceed }
        var isMacro = false
        for flag in Self.flagIDs {
            if let value = element.attribute(flag), value == "1" || value == "true" { isMacro = true }
        }
        for mark in Self.markIDs where element.hasAttribute(mark) { isMacro = true }
        open = (Self.nameID.flatMap { element.attribute($0) } ?? "", isMacro)
        body = ""
        return .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        if name == Self.itemID { body = value }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard name == Self.itemID, let open else { return .proceed }
        visit(Entry(position: next, name: open.name, isMacro: open.isMacro, body: body))
        next += 1
        self.open = nil
        return .proceed
    }
}

/// Names Excel, a macro or a feature takes by themselves: they may not go, whoever mentions them, and they are in use.
struct ReservedNames {
    /// `title!` and `'title'!`, folded.
    private let macroSheets: [String]

    /// - Parameter macroSheets: the titles of the sheets with macros.
    init(macroSheets: [String]) {
        self.macroSheets = macroSheets.map(L2Fold.of).flatMap {
            ["\($0)!", "'\($0.replacing("'", with: "''"))'!"]
        }
    }

    /// A sheet is one of them if its relationship or the content type of the target says so; one word is enough.
    static func macroSheets(_ context: AnalysisContext) -> [String] {
        let ofWorkbook = context.format.mainPart.map { context.graph.relationships(from: $0) } ?? []
        func isMacroSheet(_ entry: SheetEntry) -> Bool {
            if entry.kind == .macrosheet || entry.kind == .intlMacrosheet { return true }
            guard let id = entry.relationshipId else { return false }
            return ofWorkbook.contains { relationship in
                guard relationship.id == id, case .part(let target) = relationship.target else { return false }
                // `…macrosheet+xml`, `…intlmacrosheet+xml` and their binary forms
                return context.graph.contentTypes.contentType(of: target)?.lowercased().contains("macrosheet") == true
            }
        }
        return context.sheets.entries.compactMap { entry in
            guard case .value(let title) = entry.name, isMacroSheet(entry) else { return nil }
            return title.value
        }
    }

    private static let prefixes = [
        "_xl", "auto_open", "auto_close", "auto_activate", "auto_deactivate",
        // slicers and timelines, the ranges of queries, the Solver
        "slicer_", "срез_", "nativetimeline_", "timeline_", "externaldata", "solver_",
    ]
    /// `_xlnm.Print_Area` and the like as other programs write them.
    private static let whole: Set<String> = ["print_area", "print_titles", "criteria", "extract", "database"]

    static func isReserved(_ name: String) -> Bool {
        let folded = L2Fold.of(name)
        return whole.contains(folded) || prefixes.contains(where: folded.hasPrefix) || !isOneWord(name)
    }

    /// No search would find another one.
    static func isOneWord(_ name: String) -> Bool {
        var name = name
        return name.withUTF8 { bytes in
            var isWhole = false
            L2Formula.words(bytes, in: bytes.indices) { isWhole = $0 == bytes.indices }
            return isWhole
        }
    }

    fileprivate func holds(_ entry: DefinedNameReader.Entry) -> Bool {
        if entry.isMacro || Self.isReserved(entry.name) || L2Formula.callsMacroFunction(entry.body) { return true }
        guard !macroSheets.isEmpty else { return false }
        let body = L2Fold.of(entry.body.trimmingCharacters(in: .whitespacesAndNewlines))
        return macroSheets.contains(where: body.hasPrefix)
    }

    /// The view of `Z_<GUID>_.wvu.…`: the name is taken while the workbook has it.
    fileprivate static func view(of name: String) -> String? {
        let folded = L2Fold.of(name)
        let rest = folded.dropFirst(2)
        guard folded.hasPrefix("z_"), rest.dropFirst(36).hasPrefix("_.wvu.") else { return nil }
        return String(rest.prefix(36))
    }
}

/// What the removed names are, read from the source: the plan may be wrong about it.
struct RemovedNameKinds: Sendable, Equatable {
    /// Positions of `ReservedNames`.
    private(set) var reserved: Set<Int> = []
    /// Some name refers to this book or to a value, so code that cannot be read may call it and work.
    private(set) var hasLive = false
    /// Some name is more than `#REF!`, so an `INDIRECT` of a computed address may call it.
    private(set) var hasMoreThanError = false

    static func read(
        _ positions: Set<Int>, _ source: any ByteSource, macroSheets: [String], limits: ReadLimits
    ) throws(SheetFormError) -> RemovedNameKinds {
        let names = ReservedNames(macroSheets: macroSheets)
        var kinds = RemovedNameKinds()
        var ofViews: [(position: Int, view: String)] = []
        let views = try DefinedNameReader.read(source, limits: limits) { entry in
            guard positions.contains(entry.position) else { return }
            if names.holds(entry) { kinds.reserved.insert(entry.position) }
            if let view = ReservedNames.view(of: entry.name) { ofViews.append((entry.position, view)) }
            if !kinds.hasLive, !BookNameTexts.isDead(entry.body) { kinds.hasLive = true }
            if !kinds.hasMoreThanError, !isOnlyError(entry.body) { kinds.hasMoreThanError = true }
        }
        for name in ofViews where views.contains(name.view) { kinds.reserved.insert(name.position) }
        return kinds
    }

    /// Whether these calls may reach one of the names: a computed address any but an error, the list of all names
    /// every one that works.
    func areReached(by calls: L2Calls) -> Bool {
        calls.contains(.indirect) && hasMoreThanError || calls.contains(.list) && hasLive
    }

    /// `#REF!`, `S!#REF!` or `'S'!#REF!` and nothing else.
    static func isOnlyError(_ body: String) -> Bool {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasSuffix("#REF!") else { return false }
        var sheet = body.dropLast(5)
        guard !sheet.isEmpty else { return true }
        guard sheet.popLast() == "!" else { return false }
        guard sheet.first == "'" else {
            // anything stranger than `[1]S` is no formula of Excel: it is left to the module
            let title = sheet.dropFirst().drop(while: \.isNumber)
            let isOfAnotherBook =
                sheet.first == "[" && title.first == "]"
                && title.dropFirst().allSatisfy { $0.isLetter || $0.isNumber || "_.:".contains($0) }
            return !isOfAnotherBook && !sheet.contains("'") && !sheet.contains("!")
        }
        return sheet.count > 1 && sheet.last == "'" && !sheet.dropFirst().hasPrefix("[")
            && !sheet.dropFirst().dropLast().replacing("''", with: "").contains("'")
    }
}

/// The names of the copy that lead to a computed address, themselves or through other names. Such a call counts only
/// if a name on the way is in use: mentioned outside the names (`RemovedNames.callers`), or reserved (`own`).
struct NameCallers: Sendable, Equatable {
    private(set) var callers: [UInt64: L2Calls] = [:]
    /// Of the names nobody has to mention.
    private(set) var own: L2Calls = []

    /// 16 bytes each. No book comes near; past it the calls through other names are not followed.
    private static let maxMentions = 2_000_000

    static func read(
        _ copy: () throws(SheetFormError) -> any ByteSource, macroSheets: [String], limits: ReadLimits
    ) throws(SheetFormError) -> NameCallers {
        let names = ReservedNames(macroSheets: macroSheets)
        var result = NameCallers()
        var texts: Set<UInt64> = []
        var reserved: Set<UInt64> = []
        var ofViews: [(text: UInt64, view: String)] = []
        let views = try DefinedNameReader.read(try copy(), limits: limits) { entry in
            let text = RemovedNames.hash(of: entry.name)
            texts.insert(text)
            if names.holds(entry) { reserved.insert(text) }
            if let view = ReservedNames.view(of: entry.name) { ofViews.append((text, view)) }
            let calls = L2Formula.computedCalls(entry.body)
            if !calls.isEmpty { result.callers[text, default: []].formUnion(calls) }
        }
        guard !result.callers.isEmpty else { return result }
        for name in ofViews where views.contains(name.view) { reserved.insert(name.text) }

        // who mentions whom, then back from the names that call
        var mentions: [(name: UInt64, by: UInt64)] = []
        _ = try DefinedNameReader.read(try copy(), limits: limits) { entry in
            guard mentions.count < maxMentions else { return }
            let text = RemovedNames.hash(of: entry.name)
            var body = entry.body
            body.withUTF8 { bytes in
                L2Formula.scan(
                    bytes,
                    word: { word in
                        let name = RemovedNames.hash(UnsafeBufferPointer(rebasing: bytes[word]))
                        if name != text, texts.contains(name) { mentions.append((name, text)) }
                    }, number: { _, _ in })
            }
        }
        mentions.sort { $0.name < $1.name }
        var pending = Array(result.callers.keys)
        while let name = pending.popLast() {
            let calls = result.callers[name] ?? []
            for mention in mentions[first(of: name, in: mentions)...].prefix(while: { $0.name == name }) {
                let known = result.callers[mention.by] ?? []
                guard !known.isSuperset(of: calls) else { continue }
                result.callers[mention.by] = known.union(calls)
                pending.append(mention.by)
            }
        }
        for text in reserved { result.own.formUnion(result.callers[text] ?? []) }
        return result
    }

    private static func first(of name: UInt64, in mentions: [(name: UInt64, by: UInt64)]) -> Int {
        var (low, high) = (0, mentions.count)
        while low < high {
            let middle = (low + high) / 2
            if mentions[middle].name < name { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
