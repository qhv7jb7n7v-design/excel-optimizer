// The named styles of a workbook and what may happen to each (STYLE-003, 2 and 14; STYLE-002, O-06 2.4; design 5.2,
// 4.1 and 5). It holds names of the workbook: never print it, never put it into a report as it is.

import Foundation
import XLCore
import XLPackage

struct StyleGraph: Sendable {
    /// Why a named style stays; the raw values are the codes of the card.
    enum Kept: String, Sendable {
        case builtin, normal, referencedByCellXf, referencedByTable, referencedByMacro, repeatedName
        case hasExtension = "extension"
    }

    /// STYLE-003 is not offered. The counts below are still what could be read.
    var refusal: StyleRefusal?
    var scan: StyleSheetScan
    /// By `cellStyles` entry: nil, the style is unused and may go. Empty when `refusal` is set.
    var kept: [Kept?] = []
    /// By sample: how many `cellXfs` entries name it.
    var formatsBySample: [UInt32] = []
    /// The style names other parts speak of, by `StyleNameForms`. A table may hold a name whatever happens to it.
    var mentioned: Set<String> = []
    /// By `cellStyles` entry: its place among the names that look like it; nil: it takes no part in the merge. Empty
    /// when `refusal` is set or the looks cannot be told.
    var twins: [StyleTwin?] = []
    /// Whether the macros were searched for the names; nil: there are none.
    var macroSearch: StyleMacroText.Search?
    /// Of the parts in UTF-8 that were read to their end: how often `dxfid` stands there.
    var dxfWords: [PartName: Int] = [:]
    /// A formula of Excel 4 asks for the name of a style: no name may change.
    var readsStyleNames = false
    /// The same of a part that cannot be read: L2 would not take a copy with other names.
    var isAskingPartUnreadable = false

    /// What a plan is made of (design 5.2, 3): numbers only. nil when the styles cannot be changed.
    var basis: StyleBasis? {
        guard refusal == nil, let part = scan.part else { return nil }
        var written = formatsBySample
        // not written is sample 0, which the list counted them on
        if let first = written.indices.first { written[first] -= UInt32(clamping: scan.formatsWithoutSample) }
        // a cell without a format is on the first of the formats
        var normal = Set(scan.styles.filter(\.isNormal).map(\.sample))
        normal.insert(0)
        if let first = scan.formatSamples.first { normal.insert(Int(first)) }
        return StyleBasis(
            part: part, samples: scan.sampleCount, formats: scan.formatSamples.count, formatsBySample: written,
            names: scan.styles.indices.map { index in
                StyleName(
                    sample: UInt32(clamping: scan.styles[index].sample), isUnused: kept[index] == nil,
                    twin: twins.indices.contains(index) ? twins[index] : nil,
                    isNormal: normal.contains(scan.styles[index].sample))
            })
    }

    static let memoKey = MemoKey<StyleGraph>("STYLE.graph")

    /// Names of unused styles, in the order of `cellStyles`.
    var removed: [StyleEntry] {
        zip(scan.styles, kept).compactMap { style, kept in kept == nil ? style : nil }
    }

    /// Tells the user whether the macros were searched for the names of the styles. Stands with what is offered.
    func macroFindings(_ factory: FindingFactory) -> [Finding] {
        macroSearch.map { [factory.finding($0.rawValue, $0 == .vba ? .info : .warning)] } ?? []
    }

    /// The samples that lose their last name and that no cell format points at.
    var removedSamples: Set<Int> {
        var gone = Set(removed.map(\.sample))
        for (style, kept) in zip(scan.styles, kept) where kept != nil { gone.remove(style.sample) }
        return gone
    }

    /// The names STYLE-002 takes once STYLE-003 is done (card O-06, 2.4): of the names of one look the best stays.
    var mergeable: [Int] {
        var groups: [UInt32: [Int]] = [:]
        for (index, twin) in twins.enumerated() {
            if let twin, kept[index] != nil { groups[twin.look, default: []].append(index) }
        }
        var gone: [Int] = []
        for members in groups.values {
            guard members.count > 1,
                let best = members.min(by: { twins[$0]?.rank ?? 0 < twins[$1]?.rank ?? 0 })
            else { continue }
            gone += members.filter { $0 != best && twins[$0]?.canGo == true }
        }
        return gone.sorted()
    }

    /// The graph of the workbook, built once per `context`.
    ///
    /// Throws `PartReadError.io` and `CancellationError` only: anything else is a `refusal`.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> StyleGraph {
        try await context.memo.value(for: memoKey) {
            let scan = try await StyleSheetScan.load(from: package, context: context)
            var graph = StyleGraph(refusal: scan.refusal, scan: scan)
            var samples = [UInt32](repeating: 0, count: scan.sampleCount)
            for sample in scan.formatSamples where Int(sample) < samples.count { samples[Int(sample)] += 1 }
            graph.formatsBySample = samples
            guard scan.refusal == nil else { return graph }

            let forms = scan.styles.map { StyleNameForms($0.name) }
            var mentions = StyleUses(names: scan.mentioned)
            if let search = scan.search {
                mentions = try await StyleUses.gather(
                    search, scan: scan, forms: forms, package: package, context: context)
            }
            graph.mentioned = mentions.names
            graph.macroSearch = mentions.macroSearch
            graph.dxfWords = mentions.dxfWords
            if let refusal = mentions.refusal {
                graph.refusal = refusal
                return graph
            }
            let holds = StyleHold.all(scan, forms, mentions)
            graph.kept = zip(scan.styles, holds).map { style, hold in
                if !style.isBuiltin, style.sample != 0, samples[style.sample] > 0 { return .referencedByCellXf }
                return hold.kept
            }
            graph.twins = try await twins(scan, holds: holds, package, context)
            if graph.twins.contains(where: { $0 != nil }) {
                let answer = try StyleCallReader.read(
                    package, parts: mentions.askingParts, mayRunTexts: mentions.hasMacros, limits: context.limits)
                graph.readsStyleNames = answer != .no
                graph.isAskingPartUnreadable = answer == .unreadable
            }
            // nobody says which style is Normal: it might be one of those that would go, and the heights of the rows
            // and the widths of the columns with it
            if graph.kept.contains(where: { $0 == nil }) || !graph.mergeable.isEmpty,
                !scan.styles.contains(where: \.isNormal)
            {
                graph.refusal = .unexpectedMarkup
                graph.kept = []
                graph.twins = []
            }
            return graph
        }
    }
}

/// What the name of a style and the words of the package say of it, whatever the cells are on.
private struct StyleHold {
    /// nil: nothing but the cells keeps it.
    let kept: StyleGraph.Kept?
    /// A table or a macro speaks of the name.
    let isMentioned: Bool
    /// Another style bears it too.
    let isRepeated: Bool

    /// By `cellStyles` entry.
    static func all(_ scan: StyleSheetScan, _ forms: [StyleNameForms], _ mentions: StyleUses) -> [StyleHold] {
        // by name: the last style that has it
        var owners: [String: Int] = [:]
        owners.reserveCapacity(forms.count)
        var isRepeated = [Bool](repeating: false, count: forms.count)
        for (index, names) in forms.enumerated() {
            for name in [names.plain, names.resolved] {
                guard let name else { continue }
                if let owner = owners.updateValue(index, forKey: name) {
                    isRepeated[owner] = true
                    isRepeated[index] = true
                }
            }
        }
        return scan.styles.indices.map { index in
            let style = scan.styles[index]
            let isInTable = forms[index].isIn(mentions.names)
            let isInMacro = forms[index].isIn(mentions.macroNames)
            let kept: StyleGraph.Kept? =
                if style.isBuiltin {
                    .builtin
                } else if style.sample == 0 {
                    .normal
                } else if isInTable {
                    .referencedByTable
                } else if isInMacro {
                    .referencedByMacro
                } else if isRepeated[index] {
                    // which of them Excel takes for the name is not known
                    .repeatedName
                } else if style.hasExtension || scan.extendedSamples.contains(style.sample)
                    || style.guid.map(mentions.guids.contains) == true
                {
                    .hasExtension
                } else {
                    nil
                }
            return StyleHold(kept: kept, isMentioned: isInTable || isInMacro, isRepeated: isRepeated[index])
        }
    }
}

extension StyleGraph {
    /// Which names look the same, and in what order they are preferred (card O-06, 2.4): visible, built-in, held by a
    /// table or a macro, short, early. Empty when the lists cannot be told apart.
    fileprivate static func twins(
        _ scan: StyleSheetScan, holds: [StyleHold], _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws -> [StyleTwin?] {
        // a name can go by the merge only if it is a custom one on a sample of its own
        guard scan.styles.contains(where: { !$0.isBuiltin && $0.sample != 0 }), let part = scan.part,
            let entry = context.index.entry(for: part)
        else { return [] }
        let lists: StyleLists
        do {
            lists = try await context.memo.value(for: StyleLists.memoKey) {
                try StyleLists.read(part, of: package, size: entry.uncompressedSize, limits: context.limits)
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return []
        } catch is AnalysisMemoError {
            return []
        }
        guard lists.isStyleSheet, lists.samples.count == scan.sampleCount,
            lists.builtinNumbers.count == scan.styles.count,
            // two codes of one number: which one Excel takes is not known
            Set(lists.numberFormats.map(\.id)).count == lists.numberFormats.count
        else { return [] }

        let looks = StyleLists.Looks(lists)
        var numbers: [String: UInt32] = [:]
        let lookOfSample: [UInt32?] = lists.samples.map { xf in
            // a number past its list shows nobody knows what
            let inside = [
                ("fontId", lists.fonts.count), ("fillId", lists.fills.count), ("borderId", lists.borders.count),
            ]
            .allSatisfy { name, count in
                let index = StyleLists.number(xf, name)
                return index >= 0 && (index < count || (index == 0 && count == 0))
            }
            guard inside, StyleLists.number(xf, "numFmtId") >= 0, let key = looks.key(xf) else { return nil }
            if let number = numbers[key] { return number }
            let number = UInt32(numbers.count)
            numbers[key] = number
            return number
        }

        struct Member {
            let index: Int
            let look: UInt32
            let canGo: Bool
            let order: (Int, Int, Int, Int, Int)
        }
        var members: [Member] = []
        for (index, style) in scan.styles.enumerated() {
            let hold = holds[index]
            // RowLevel_n and ColLevel_n are not in the gallery; a name that another bears may be either of them
            guard !style.hasExtension,
                ![1, 2].contains(lists.builtinNumbers[index]),
                !hold.isRepeated, let look = lookOfSample[style.sample]
            else { continue }
            members.append(
                Member(
                    index: index, look: look, canGo: hold.kept == nil,
                    order: (
                        style.isHidden ? 1 : 0, style.isBuiltin ? 0 : 1, hold.isMentioned ? 0 : 1,
                        style.name.unicodeScalars.count, index
                    )))
        }
        var twins = [StyleTwin?](repeating: nil, count: scan.styles.count)
        for (rank, member) in members.sorted(by: { $0.order < $1.order }).enumerated() {
            twins[member.index] = StyleTwin(look: member.look, rank: UInt32(rank), canGo: member.canGo)
        }
        return twins
    }
}

/// Reads the parts whose bytes may hold a `StyleNameCall`, to tell a formula from a text: references to characters are
/// replaced there, and what a comment or a CDATA section cuts is whole.
enum StyleCallReader {
    enum Answer {
        case no, asks
        /// What cannot be read may ask.
        case unreadable
    }

    /// `mayRunTexts`: the book has macros, and a macro may work out what stands in a cell.
    static func read(
        _ package: any ReadOnlyPackage, parts: [PartName], mayRunTexts: Bool, limits: ReadLimits
    ) throws -> Answer {
        var answer = Answer.no
        for part in parts {
            let finder = StyleCallFinder(looksInTexts: mayRunTexts)
            do {
                _ = try readXML(
                    package.stream(part), vocabulary: StyleCallFinder.texts, limits: limits, handler: finder)
            } catch let error as PartReadError {
                if case .io = error { throw error }
                answer = .unreadable
            }
            if finder.found { return .asks }
        }
        return answer
    }
}

/// Looks for a `StyleNameCall` in every value and in every text between two tags. The texts are not joined: a
/// workbook with tens of thousands of names holds more of them than one text may be long.
private final class StyleCallFinder: XMLEventHandler {
    /// The texts and values of cells, drawings and charts: nothing is worked out there. Any other place may be that of
    /// a formula.
    static let texts = XMLVocabulary([
        XMLName(.spreadsheetML, "t"), XMLName(.spreadsheetML, "v"), XMLName(.drawingML, "t"), XMLName(.chart, "v"),
    ])

    private let looksInTexts: Bool
    /// The depth of the last element of `texts`, until another one takes its place.
    private var textDepth: Int?
    private(set) var found = false

    init(looksInTexts: Bool) {
        self.looksInTexts = looksInTexts
    }

    var wantsTextRuns: Bool { true }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.name != nil {
            textDepth = element.depth
        } else if let depth = textDepth, element.depth <= depth {
            textDepth = nil
        }
        element.forEachNamedAttribute { _, _, value in look(value) }
        return found ? .stop : .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if looksInTexts || depth != textDepth { look(value) }
        return found ? .stop : .proceed
    }

    private func look(_ text: String) {
        var text = text
        if text.withUTF8({ StyleNameCall.isIn($0) }) { found = true }
    }
}

/// What the parts of the package say about the styles.
struct StyleUses: Sendable {
    /// By `StyleNameForms`.
    var names: Set<String>
    /// The names that stand in the text of a macro, by `StyleNameForms`.
    var macroNames: Set<String> = []
    /// Macro sheets, projects, and what may be one: any compound file.
    var hasMacros = false
    /// nil: no macros.
    var macroSearch: StyleMacroText.Search?
    /// Markup that may hold a `StyleNameCall`, by its bytes.
    var askingParts: [PartName] = []
    /// GUIDs that stand somewhere besides their own style.
    var guids: Set<StyleGUID> = []
    var refusal: StyleRefusal?
    /// As in `StyleGraph`.
    var dxfWords: [PartName: Int] = [:]

    /// What one part gave.
    private struct PartUse: Sendable {
        /// Its bytes say that a name may stand there.
        var mayNameStyle = false
        var hits = StyleMentionHits()
        var refusal: StyleRefusal?
        var macros: StyleMacroText.Kind?
        var dxfWords: Int?
    }

    static func gather(
        _ search: StyleSearch, scan: StyleSheetScan, forms: [StyleNameForms], package: any ReadOnlyPackage,
        context: AnalysisContext
    ) async throws -> StyleUses {
        let limits = context.limits
        let width = limits.maxConcurrentPartReads
        var uses = StyleUses(names: scan.mentioned)
        var hits = StyleMentionHits()

        let worksheets = UseScanner.worksheets(context)
        let sheets = try await forEachPart(worksheets, width: width) { part -> PartUse? in
            var use = PartUse()
            do {
                let sheet = try await SheetScanner.scan(part, of: package, context: context)
                // not read to its end: it is searched like any other part
                guard let found = sheet.styleMentions else { return nil }
                use.hits = found
                use.mayNameStyle = found.mayNameStyle || sheet.refusal == .encoding
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadableTable
            } catch is AnalysisMemoError {
                use.refusal = .limitExceeded
            }
            return use
        }
        var done: Set<PartName> = []
        var naming: [PartName] = []
        for (part, use) in zip(worksheets, sheets) {
            guard let use else { continue }
            if use.mayNameStyle { naming.append(part) }
            done.insert(part)
            uses.add(use, &hits)
            if use.hits.mayAskStyleName { uses.askingParts.append(part) }
        }

        let rest = context.index.parts.filter { !done.contains($0) }
        var tables: Set<PartName> = []
        for relationship in context.graph.relationships where relationship.kind.rawValue == "table" {
            if case .part(let part) = relationship.target { tables.insert(part) }
        }
        let found = tables
        let macroSheets = StyleMacroText.relatedSheets(context)
        let others = try await forEachPart(rest, width: width) { part -> PartUse in
            var use = PartUse()
            let isTable = found.contains(part) || isTable(part, context)
            do {
                // the bytes go by once for A-04 as well
                let words = DxfWordSource(try package.stream(part))
                let source = StyleMentionSource(words, search)
                var head: [UInt8] = []
                var root = StyleRootFinder()
                var isXML = isTable || isCalledXML(part, context)
                var buffer = [UInt8](repeating: 0, count: limits.xmlChunkBytes)
                while true {
                    try Task.checkCancellation()
                    let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
                    if !root.isDone { root.feed(buffer[..<count]) }
                    if count > 0, head.count < XMLEncodingSniffer.headBytes {
                        head += buffer[..<min(count, XMLEncodingSniffer.headBytes - head.count)]
                        if head.count < XMLEncodingSniffer.headBytes { continue }
                    }
                    // what a part is, its bytes say too: the type and the place may be wrong
                    if !isXML { isXML = looksLikeXML(head) }
                    if count == 0 || (!isXML && isPicture(part, head, context)) { break }
                }
                if XMLEncodingSniffer.isUTF8OrUTF16(head), !DxfGraph.isWide(head) { use.dxfWords = words.count }
                use.macros = StyleMacroText.kind(
                    of: part, head: head, isXML: isXML, root: root, related: macroSheets, context)
                // the word in what is no XML is no attribute
                guard isXML || !isPicture(part, head, context) else { return use }
                use.hits = source.hits
                // a program in Basic may have a function of that name
                if !isXML { use.hits.mayAskStyleName = false }
                guard isXML else { return use }
                // the search for the word knows no other encoding, and neither does L2
                guard XMLEncodingSniffer.isUTF8OrUTF16(head), XMLByteEncoding.sniff(head) != .unsupported else {
                    use.refusal = .unreadableTable
                    return use
                }
                // a table is read in any case: one that cannot be read may hold a name
                use.mayNameStyle = use.hits.mayNameStyle || isTable || !source.declaresNamespace
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadableTable
            }
            return use
        }
        var own = StyleMentionHits()
        for (part, use) in zip(rest, others) {
            if part == scan.part { own = use.hits }
            if use.mayNameStyle { naming.append(part) }
            var none = StyleMentionHits()
            uses.add(use, &none)
            if part != scan.part { hits.add(use.hits) }
            if use.hits.mayAskStyleName { uses.askingParts.append(part) }
            uses.dxfWords[part] = use.dxfWords
        }
        try await uses.readNames(in: naming, forms: forms, package: package, context: context)
        let macros = zip(rest, others).compactMap { part, use in use.macros.map { (part, $0) } }
        uses.hasMacros = !macros.isEmpty
        if !macros.isEmpty {
            let names = scan.styles.filter { !$0.isBuiltin && $0.sample != 0 }.map(\.name)
            let found = try StyleMacroText.names(names, in: macros, of: package, limits: limits)
            uses.macroNames = found.said
            let known = macros.filter { $0.1 == .sheet || StyleMacroText.isCalledProject($0.0, context) }.map(\.0)
            if !known.isEmpty {
                uses.macroSearch = found.unreadable.isDisjoint(with: known) ? .vba : .vbaUnreadable
            }
        }
        // a project the package speaks of, and there is none
        if context.graph.relationships.contains(where: {
            $0.kind.rawValue == "ms:vbaProject" && $0.target.partName == nil
        }) {
            uses.macroSearch = .vbaUnreadable
        }
        // in its own part a GUID stands once, in its style
        for (guid, number) in search.guids
        where hits.guids[number] != nil || own.guids[number, default: 0] > 1 {
            uses.guids.insert(guid)
        }
        return uses
    }

    private mutating func add(_ use: PartUse, _ hits: inout StyleMentionHits) {
        hits.add(use.hits)
        if refusal == nil { refusal = use.refusal }
    }

    /// Reads the parts whose bytes promise a name. One that cannot be read may say any.
    private mutating func readNames(
        in parts: [PartName], forms: [StyleNameForms], package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws {
        guard !parts.isEmpty else { return }
        var wanted: Set<String> = []
        for form in forms {
            wanted.insert(form.plain)
            if let resolved = form.resolved { wanted.insert(resolved) }
        }
        let (texts, limits) = (wanted, context.limits)
        let answers = try await forEachPart(parts, width: limits.maxConcurrentPartReads) { part -> Set<String>? in
            let reader = StyleNameReader(wanted: texts)
            do {
                _ = try readXML(
                    package.stream(part), vocabulary: XMLVocabulary([]), limits: limits, handler: reader)
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return nil
            }
            return reader.names
        }
        for answer in answers {
            if let answer { names.formUnion(answer) } else if refusal == nil { refusal = .unreadableTable }
        }
    }

    /// Where the report counts references to `dxfs`: not in the data of the user. An edit of `dxfs` may not rely on
    /// the place of a part and needs a rule of its own.
    static func mayCountDxfs(_ part: PartName, _ context: AnalysisContext) -> Bool {
        let name = part.asciiLowercased
        return part.relationshipsSource == nil && name != PartName.contentTypes.asciiLowercased
            && !name.hasPrefix("/docprops/") && !name.hasPrefix("/customxml/") && isCalledXML(part, context)
    }

    /// XML and VML by the extension or the content type. Where a part lies says nothing of what it holds: a table may
    /// be under `customXml` as well.
    private static func isCalledXML(_ part: PartName, _ context: AnalysisContext) -> Bool {
        if ["xml", "vml"].contains(part.opcExtension) { return true }
        let type = (context.graph.contentTypes.contentType(of: part) ?? "").lowercased()
        return (type.hasSuffix("xml") && !type.hasPrefix("image/")) || type.hasSuffix("vmldrawing")
    }

    /// The first character is `<`, in any encoding. Nothing but white space so far: it may be.
    private static func looksLikeXML(_ head: [UInt8]) -> Bool {
        if head.starts(with: [0x4C, 0x6F, 0xA7, 0x94]) { return true }  // `<?xm` in EBCDIC
        var rest = head[...]
        for mark in [[0xEF, 0xBB, 0xBF], [0xFE, 0xFF], [0xFF, 0xFE]] as [[UInt8]] where rest.starts(with: mark) {
            rest = rest.dropFirst(mark.count)
        }
        let first = rest.first { ![0x00, 0x20, 0x09, 0x0A, 0x0D].contains($0) }
        return first == nil || first == UInt8(ascii: "<")
    }

    /// By its bytes too: the type alone may be wrong.
    private static func isPicture(_ part: PartName, _ head: [UInt8], _ context: AnalysisContext) -> Bool {
        guard !["xml", "vml"].contains(part.opcExtension), KnownBytes.isPicture(head) else { return false }
        return (context.graph.contentTypes.contentType(of: part) ?? "").lowercased().hasPrefix("image/")
    }

    private static func isTable(_ part: PartName, _ context: AnalysisContext) -> Bool {
        part.asciiLowercased.hasPrefix("/xl/tables/")
            || (context.graph.contentTypes.contentType(of: part) ?? "").lowercased().hasSuffix(
                "spreadsheetml.table+xml")
    }
}

extension StyleElement {
    /// nil: something in it is not known, it equals itself only.
    fileprivate var content: String? { isOpaque ? nil : canonical }
}

/// One list of `styles.xml`: thousands of items, and most of them are written alike. Each writing is kept once.
struct StyleItems: Sendable {
    /// The items that differ in how they are written, in the order of the part. Two may still say the same.
    private(set) var distinct: [StyleElement] = []
    /// By the number of an item: its place in `distinct`.
    private(set) var places: [UInt32] = []

    var count: Int { places.count }

    /// Adds an item written like the one at `place`, or a new one; its place.
    mutating func append(_ item: @autoclosure () -> StyleElement, like place: UInt32?) -> UInt32 {
        let place = place ?? UInt32(distinct.count)
        if place == distinct.count { distinct.append(item()) }
        places.append(place)
        return place
    }

    /// By the number of an item; `body` sees each writing once.
    func map<Value>(_ body: (StyleElement) -> Value) -> [Value] {
        let values = distinct.map(body)
        return places.map { values[Int($0)] }
    }

    /// How many items there are above one of each content; `content` nil: the item is its own.
    func duplicates(_ content: (StyleElement) -> String?) -> Int {
        var seen: Set<String> = []
        let isKnown = distinct.map { item in
            guard let content = content(item) else { return false }
            seen.insert(content)
            return true
        }
        return places.count { isKnown[Int($0)] } - seen.count
    }
}

/// What A-04 counts in `styles.xml` and STYLE-002 compares: the content of every item of its lists. One reading.
struct StyleLists: Sendable {
    static let memoKey = MemoKey<StyleLists>("STYLE.lists")

    var isStyleSheet = false
    var isForeignEncoding = false
    var sections: [StyleSection: Int] = [:]
    /// `numFmt` in the order of the part.
    var numberFormats: [(id: Int, code: String)] = []
    var fonts = StyleItems()
    var fills = StyleItems()
    var borders = StyleItems()
    var samples = StyleItems()
    var formats = StyleItems()
    /// By `cellStyle`: its `builtinId`.
    var builtinNumbers: [Int?] = []
    var tableStyles = 0
    var slicerStyles = 0

    /// What an `xf` looks like, with the indices followed: number format code, font, fill, border, children and the
    /// other attributes. nil when something in it is not known: it equals itself only.
    struct Looks {
        private let codes: [Int: String]
        private let fonts, fills, borders: [String?]

        init(_ lists: StyleLists) {
            codes = Dictionary(lists.numberFormats.map { ($0.id, $0.code) }, uniquingKeysWith: { _, last in last })
            fonts = lists.fonts.map(\.content)
            fills = lists.fills.map(\.content)
            borders = lists.borders.map(\.content)
        }

        private static let indices: Set<String> = ["numFmtId", "fontId", "fillId", "borderId", "xfId"]

        func key(_ xf: StyleElement) -> String? {
            guard !xf.isOpaque else { return nil }
            let format = StyleLists.number(xf, "numFmtId")
            var out = codes[format].map { "c" + $0 } ?? "b\(format)"
            for (list, name) in [(fonts, "fontId"), (fills, "fillId"), (borders, "borderId")] {
                let index = StyleLists.number(xf, name)
                out += "\u{3}"
                if list.indices.contains(index) {
                    guard let content = list[index] else { return nil }
                    out += content
                }
            }
            out += "\u{3}"
            for child in xf.children { out += child.canonical }
            for attribute in xf.attributes.sorted(by: { $0.name < $1.name })
            where !Self.indices.contains(attribute.name) {
                out += "\u{1}" + attribute.name + "\u{2}" + attribute.value
            }
            return out
        }
    }

    /// An index attribute; 0 when it is not written, −1 when it is no number.
    static func number(_ element: StyleElement, _ name: String) -> Int {
        guard let text = element.attribute(name) else { return 0 }
        return XMLValues.uint32(text).map(Int.init) ?? -1
    }

    /// Throws `PartReadError` when the part cannot be read; `limitExceeded(.items)` past the element limit.
    static func read(
        _ part: PartName, of package: any ReadOnlyPackage, size: Int64, limits: ReadLimits
    ) throws -> StyleLists {
        let pass = StyleListsPass()
        do throws(SpliceError) {
            let source: any ByteSource
            do {
                source = try package.stream(part)
            } catch let error as PartReadError {
                throw SpliceError.read(error)
            } catch {
                throw SpliceError.cancelled
            }
            _ = try XMLTagWalk.run(pass, over: source, vocabulary: StyleListsPass.vocabulary, limits: limits)
        } catch {
            switch error {
            case .read(let read): throw read
            case .cancelled: throw CancellationError()
            case .unsupportedEncoding:
                var lists = StyleLists()
                lists.isForeignEncoding = true
                return lists
            case .desync, .overlap, .matchCount: throw PartReadError.xml(line: 0, column: 0, offset: 0)
            }
        }
        if pass.isOverLimit { throw PartReadError.limitExceeded(.items) }
        var lists = pass.lists
        let known = lists.sections.values.reduce(0, +)
        if lists.isStyleSheet { lists.sections[.other] = max(0, Int(size) - known) }
        return lists
    }
}

private final class StyleListsPass: XMLTagHandler {
    private static let locals = [
        "styleSheet", "numFmts", "numFmt", "fonts", "font", "b", "i", "strike", "condense", "extend", "outline",
        "shadow", "u", "vertAlign", "sz", "color", "name", "family", "charset", "scheme", "fills", "fill",
        "patternFill", "gradientFill", "stop", "fgColor", "bgColor", "borders", "border", "left", "right", "start",
        "end", "top", "bottom", "diagonal", "vertical", "horizontal", "cellStyleXfs", "cellXfs", "xf", "alignment",
        "protection", "cellStyles", "cellStyle", "dxfs", "dxf", "tableStyles", "tableStyle", "colors", "extLst", "ext",
    ]
    private static let slicerLocals = ["slicerStyles", "slicerStyle"]
    private static let itemNames = [
        "numFmts": "numFmt", "fonts": "font", "fills": "fill", "borders": "border", "cellStyleXfs": "xf",
        "cellXfs": "xf", "cellStyles": "cellStyle", "tableStyles": "tableStyle",
    ]

    static let vocabulary = XMLVocabulary(
        locals.map { XMLName(.spreadsheetML, $0) } + slicerLocals.map { XMLName(.spreadsheetML2009, $0) })

    var lists = StyleLists()
    private(set) var isOverLimit = false
    private var names: [XMLNameID: String] = [:]
    private let slicerStyle: XMLNameID?
    private var section: String?
    private var isPlainSection = false
    /// The open elements of an item, the item (at depth 2) first.
    private var open: [StyleElement] = []
    private var elements = 0
    /// The tags of this section by their bytes, with their numbers. A tag that declares a namespace, or stands below
    /// one that does, is not among them.
    private var tags: [[UInt8]: (number: UInt32, element: StyleElement)] = [:]
    /// Items of this section by the numbers of their tags, 0 for an end; the value is a place in `StyleItems`.
    private var places: [[UInt32]: UInt32] = [:]
    /// The key of the open item; nil: it has something that `tags` does not.
    private var writing: [UInt32]? = []

    /// No more different tags are kept: a book with that many has little that repeats.
    private static let tagLimit = 1 << 12

    init() {
        for local in Self.locals {
            if let id = Self.vocabulary.id(of: XMLName(.spreadsheetML, local)) { names[id] = local }
        }
        slicerStyle = Self.vocabulary.id(of: XMLName(.spreadsheetML2009, "slicerStyle"))
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let local = element.name.flatMap { names[$0] }
        let depth = element.depth
        if let slicerStyle, element.name == slicerStyle { lists.slicerStyles += 1 }
        switch depth {
        case 0:
            lists.isStyleSheet = local == "styleSheet"
        case 1:
            section = local
            tags = [:]
            places = [:]
            isPlainSection = window.withBytes(tag.range) { !Self.declaresNamespace($0) } ?? false
        default:
            guard lists.isStyleSheet, let section, let item = Self.itemNames[section] else { break }
            guard depth == 2 ? local == item : open.count == depth - 2 else { break }
            elements += 1
            if elements > RangeStyles.maxElements {
                isOverLimit = true
                return .stop
            }
            if depth == 2 { writing = isPlainSection ? [] : nil }
            open.append(read(element, local, tag, window))
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if element.depth == 1 {
            if let section, let weighed = StyleSection(rawValue: section) {
                lists.sections[weighed, default: 0] += Int(element.end - element.start)
            }
            section = nil
        } else if element.depth >= 2, open.count == element.depth - 1, let finished = open.popLast() {
            if !open.isEmpty {
                writing?.append(0)
                open[open.count - 1].children.append(finished)
            } else {
                add(finished)
            }
        }
        return .proceed
    }

    var wantsTextRuns: Bool { !open.isEmpty }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if !open.isEmpty, value.contains(where: { !$0.isWhitespace }) {
            open[open.count - 1].hasText = true
            writing = nil
        }
        return .proceed
    }

    private func read(
        _ element: borrowing XMLStartElement, _ local: String?, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> StyleElement {
        let bytes = writing == nil ? nil : window.bytes(tag.range)
        if let bytes, let known = tags[bytes] {
            writing?.append(known.number)
            return known.element
        }
        var found = StyleElement(name: local)
        element.forEachNamedAttribute { name, uri, value in
            found.attributes.append((uri.map { "\($0) \(name)" } ?? name, value))
        }
        if let bytes, tags.count < Self.tagLimit, !bytes.withUnsafeBufferPointer(Self.declaresNamespace) {
            let number = UInt32(tags.count + 1)
            tags[bytes] = (number, found)
            writing?.append(number)
        } else {
            writing = nil
        }
        return found
    }

    /// Or may do so: the word is somewhere in the tag.
    private static func declaresNamespace(_ tag: UnsafeBufferPointer<UInt8>) -> Bool {
        memmem(tag.baseAddress, tag.count, "xmlns", 5) != nil
    }

    private func add(_ item: StyleElement, to list: WritableKeyPath<StyleLists, StyleItems>) {
        let place = lists[keyPath: list].append(item, like: writing.flatMap { places[$0] })
        if let writing { places[writing] = place }
    }

    private func add(_ item: StyleElement) {
        switch section {
        case "numFmts":
            lists.numberFormats.append(
                (StyleLists.number(item, "numFmtId"), item.attribute("formatCode") ?? ""))
        case "fonts": add(item, to: \.fonts)
        case "fills": add(item, to: \.fills)
        case "borders": add(item, to: \.borders)
        case "cellStyleXfs": add(item, to: \.samples)
        case "cellXfs": add(item, to: \.formats)
        case "cellStyles": lists.builtinNumbers.append(item.attribute("builtinId").flatMap { Int($0) })
        case "tableStyles": lists.tableStyles += 1
        default: break
        }
    }
}
