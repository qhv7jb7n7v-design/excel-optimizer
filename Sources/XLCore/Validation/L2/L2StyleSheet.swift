import Foundation
import XLPackage

// Cell styles for L2 (design 5.2, sections 4.4 and 5; ADR-0014 §7): every cell format of the copy is on the sample and
// under the names it was, or, where names were merged, on a sample that looks the same under a name that stayed; what
// went was a name nobody uses or one of two of a look. Both `styles.xml` are read here by code of its own, and what the
// plan or the module says of them is not asked. Rows, columns and cells point to `cellXfs` by an `s` that did not
// change, so their look is proven without a sheet.

/// One `xl/styles.xml`. Samples are `cellStyleXfs/xf`, formats are `cellXfs/xf`, names are `cellStyles/cellStyle`; all
/// are numbered from 0.
struct L2StyleSheet: Sendable {
    struct Name: Sendable {
        /// Of the whole element without the number of its sample.
        let digest: L2ItemDigest
        let sample: UInt32
        let text: L2StyleText
        let id: L2StyleID?
        let isBuiltIn: Bool
        /// Number 0 among the built-in ones: the style of a cell without a format.
        let isNormal: Bool
        let isHidden: Bool
        /// Nothing in it but what is known to mean nothing to a book without the style.
        var isPlain: Bool
    }

    /// Everything but the elements of the two lists, their `@count` and the numbers of the formats' samples.
    fileprivate(set) var rest: [UInt8] = []
    fileprivate(set) var samples: [L2ItemDigest] = []
    /// Of each sample: nothing in it but what ECMA-376 knows, so nothing unknown goes with it.
    fileprivate(set) var plainSamples: [Bool] = []
    /// Of each sample: what it shows, with its number format, font, fill and border read; nil: nobody can tell, and it
    /// is like no other.
    fileprivate(set) var looks: [L2ItemDigest?] = []
    /// The sample of each format.
    fileprivate(set) var formats: [UInt32] = []
    fileprivate(set) var names: [Name] = []
    /// The `@count` of both lists, where written, are the numbers of their elements.
    fileprivate(set) var countsAreRight = true

    /// Per list. Excel itself stops at some 64 thousand.
    static let itemLimit = 1_000_000

    fileprivate init() {}

    /// Refused is everything the lists could be misread by: a second list, a foreign element in one, an `xf` elsewhere,
    /// a number of a sample that is not plain digits or leads past the list.
    static func read(
        _ source: any ByteSource, limits: ReadLimits, itemLimit: Int = L2StyleSheet.itemLimit
    ) throws(SheetFormError) -> L2StyleSheet {
        let handler = L2StyleSheetHandler(tap: L2SourceTap(source), itemLimit: itemLimit)
        return try handler.run(limits: limits)
    }

    /// What went and what stayed, or nil: the copy is not the source without some names nobody is on. With `merging`
    /// a format may also be on another sample that looks the same, if its own lost all its names.
    func removal(in copy: L2StyleSheet, merging: Bool = false) -> L2StyleRemoval? {
        guard rest == copy.rest, copy.countsAreRight, formats.count == copy.formats.count else { return nil }
        let (used, usedInCopy) = (usedSamples, copy.usedSamples)
        // the names of the copy are those of the source in the same order. Two that are alike in everything compared
        // here both went or both stayed, so it does not matter which of them is taken for the one in the copy
        var newIndex = [Int?](repeating: nil, count: names.count)
        var next = 0
        for (index, name) in names.enumerated() where next < copy.names.count {
            let other = copy.names[next]
            guard name.digest == other.digest else { continue }
            // a merge moves formats, so who is used says nothing then; no two names of one text may part anyway
            if !merging {
                guard (name.sample == 0) == (other.sample == 0), used[Int(name.sample)] == usedInCopy[Int(other.sample)]
                else { continue }
            }
            newIndex[index] = next
            next += 1
        }
        guard next == copy.names.count else { return nil }

        // a sample goes with the last of its names, and only so
        var (wasNamed, isNamed) = (
            [Bool](repeating: false, count: samples.count), [Bool](repeating: false, count: samples.count)
        )
        for (index, name) in names.enumerated() {
            wasNamed[Int(name.sample)] = true
            if newIndex[index] != nil { isNamed[Int(name.sample)] = true }
        }
        var newSample = [Int?](repeating: nil, count: samples.count)
        var survivors: [Int] = []
        for sample in samples.indices where isNamed[sample] || !wasNamed[sample] || (!merging && used[sample]) {
            guard survivors.count < copy.samples.count, samples[sample] == copy.samples[survivors.count] else {
                return nil
            }
            newSample[sample] = survivors.count
            survivors.append(sample)
        }
        guard survivors.count == copy.samples.count,
            samples.indices.allSatisfy({ newSample[$0] != nil || plainSamples[$0] })
        else { return nil }

        // whoever stays is on the sample it was on; who loses it goes to one under a name, that looks the same
        for (format, other) in zip(formats, copy.formats) {
            if let kept = newSample[Int(format)] {
                guard kept == Int(other) else { return nil }
                continue
            }
            guard Int(other) < survivors.count, isNamed[survivors[Int(other)]], let look = looks[Int(format)],
                looks[survivors[Int(other)]] == look
            else { return nil }
        }

        var removal = L2StyleRemoval(names: 0, samples: samples.count - survivors.count)
        // which style is Normal, and which of two with one name is meant, is for Excel to say: none of them may go
        let isNormalKnown = names.contains(where: \.isNormal)
        var bearers: [UInt64: Int] = [:]
        for name in names { for hash in name.text.hashes { bearers[hash, default: 0] += 1 } }
        /// By look: whether a name of it stayed that is shown.
        var stayed: [L2ItemDigest: Bool] = [:]
        for (index, name) in names.enumerated() where newIndex[index] != nil {
            guard let look = looks[Int(name.sample)] else { continue }
            stayed[look] = stayed[look] == true || !name.isHidden
        }
        for (index, name) in names.enumerated() {
            if let kept = newIndex[index] {
                guard newSample[Int(name.sample)] == Int(copy.names[kept].sample) else { return nil }
                continue
            }
            // sample 0 is that of every format without a number
            guard !name.isBuiltIn, name.isPlain, name.sample != 0, isNormalKnown,
                name.text.hashes.allSatisfy({ bearers[$0] == 1 })
            else { return nil }
            // a twin: a name of the same look that stayed, a shown one for a shown one
            let twin = merging ? looks[Int(name.sample)].flatMap { stayed[$0] } : nil
            let hasTwin = twin.map { $0 || name.isHidden } ?? false
            if used[Int(name.sample)] {
                guard hasTwin else { return nil }
                removal.moved += 1
            } else if !hasTwin {
                removal.lonely += 1
            }
            removal.names += 1
            removal.texts.formUnion(name.text.hashes)
            removal.spellings += name.text.spellings
            if let id = name.id { removal.ids.insert(id) }
        }
        return removal
    }

    private var usedSamples: [Bool] {
        var used = [Bool](repeating: false, count: samples.count)
        for sample in formats { used[Int(sample)] = true }
        return used
    }
}

/// The name of a style as it is written and, if it has `_xHHHH_` in it, as Excel reads it (ECMA-376 Part 1,
/// 22.9.2.19). By `RemovedNames.hash`: two texts with one hash can only refuse a copy.
struct L2StyleText: Sendable {
    let hashes: Set<UInt64>
    /// The texts themselves: a macro has no words to compare by a hash, its text is searched for them.
    let spellings: [String]

    init(_ text: String) {
        spellings = [text] + (Self.read(text).map { [$0] } ?? [])
        hashes = Set(spellings.map(RemovedNames.hash(of:)))
    }

    /// nil: nothing in it is an escape.
    private static func read(_ text: String) -> String? {
        var units: [UInt16] = []
        var hasEscape = false
        var rest = Substring(text)
        while let mark = rest.firstIndex(of: "_") {
            units.append(contentsOf: rest[..<mark].utf16)
            rest = rest[mark...]
            let escape = rest.prefix(7)
            let digits = escape.dropFirst(2).prefix(4)
            if escape.utf8.count == 7, escape.dropFirst().first?.lowercased() == "x", escape.last == "_",
                digits.allSatisfy(\.isHexDigit), let unit = UInt16(digits, radix: 16)
            {
                units.append(unit)
                hasEscape = true
                rest = rest.dropFirst(7)
            } else {
                units.append(UInt16(UInt8(ascii: "_")))
                rest = rest.dropFirst()
            }
        }
        units.append(contentsOf: rest.utf16)
        return hasEscape ? String(decoding: units, as: UTF16.self) : nil
    }
}

/// What L2 will say of a cut of `styles.xml`, asked before anything is written: an operation it would refuse must not be
/// offered, for the refusal would take the whole copy. After the write L2 reads the copy again and asks nobody.
package enum StyleSheetRehearsal {
    /// Of the uses of a name in other parts nothing is said here.
    package static func accepts(
        _ cut: StyleSheetCut, outcome: StyleOutcome, limits: ReadLimits,
        open: () throws(PartReadError) -> any ByteSource
    ) throws(PartReadError) -> Bool {
        let (source, edited) = (try open(), try open())
        do throws(SheetFormError) {
            let before = try L2StyleSheet.read(source, limits: limits)
            let after = try L2StyleSheet.read(PatchedSource(edited, patches: cut.patches), limits: limits)
            return before.removal(in: after, merging: outcome.mergedNames > 0)?.matches(outcome) ?? false
        } catch {
            return false
        }
    }
}

/// What the copy has no more. Whether something else of the book says these names is for `L2StyleMentions`.
struct L2StyleRemoval: Sendable {
    var names: Int
    let samples: Int
    /// Of them: those whose sample had cell formats, which a merge alone allows.
    var moved = 0
    /// Of them: those without a twin that stayed, which the cleanup of unused names alone allows.
    var lonely = 0
    /// By `RemovedNames.hash`.
    fileprivate(set) var texts: Set<UInt64> = []
    /// The same texts, for the macros. Never for a report.
    fileprivate(set) var spellings: [String] = []
    fileprivate(set) var ids: Set<L2StyleID> = []

    fileprivate init(names: Int, samples: Int) {
        self.names = names
        self.samples = samples
    }

    /// The one comparison with the numbers of the plan, at the rehearsal and after the write.
    func matches(_ outcome: StyleOutcome) -> Bool {
        names == outcome.unusedNames + outcome.mergedNames && samples == outcome.removedSamples
            && moved <= outcome.mergedNames && lonely <= outcome.unusedNames
    }
}

/// The GUID of `xr:uid`.
struct L2StyleID: Hashable, Sendable {
    fileprivate static let length = 36
    private let high, low: UInt64

    /// `{8-4-4-4-12}`, hexadecimal digits of either case.
    init?(_ text: some Collection<UInt8>) {
        let bytes = Array(text)
        guard bytes.count == Self.length + 2, bytes.first == UInt8(ascii: "{"), bytes.last == UInt8(ascii: "}") else {
            return nil
        }
        let id = bytes.withUnsafeBufferPointer { L2StyleID(in: $0, at: 1, stride: 1) }
        guard let id else { return nil }
        self = id
    }

    init?(_ text: String) { self.init(text.utf8) }

    /// Without the braces. `stride` 2: the low bytes of UTF-16; those between them must be 0.
    fileprivate init?(in bytes: UnsafeBufferPointer<UInt8>, at start: Int, stride: Int) {
        var (high, low): (UInt64, UInt64) = (0, 0)
        for position in 0..<Self.length {
            let index = start + position * stride
            if stride == 2, position > 0, bytes[index - 1] != 0 { return nil }
            let byte = bytes[index]
            if position == 8 || position == 13 || position == 18 || position == 23 {
                guard byte == UInt8(ascii: "-") else { return nil }
                continue
            }
            let digit: UInt8
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
            default: return nil
            }
            high = high << 4 | low >> 60
            low = low << 4 | UInt64(digit)
        }
        (self.high, self.low) = (high, low)
    }
}

// MARK: - reading

/// SAX2 says what an element is, the bytes of its tag say how its numbers are written.
private final class L2StyleSheetHandler: XMLTagHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let elements = ["styleSheet", "cellStyleXfs", "cellXfs", "cellStyles", "xf", "cellStyle"].map(main)
    /// The lists a look is read from, and what their entries are called.
    private static let parts = [("numFmts", "numFmt"), ("fonts", "font"), ("fills", "fill"), ("borders", "border")]
    private static let name = XMLName(nil, "name")
    private static let vocabulary = XMLVocabulary(
        elements + [name, main("alignment"), main("protection")] + parts.flatMap { [main($0.0), main($0.1)] })
    // ECMA-376 Part 1, 18.8.45, 18.8.1 and 18.8.33
    private static let ofSample: [StaticString] = [
        "numFmtId", "fontId", "fillId", "borderId", "applyNumberFormat", "applyFont", "applyFill", "applyBorder",
        "applyAlignment", "applyProtection", "quotePrefix", "pivotButton",
    ]
    private static let ofAlignment: [StaticString] = [
        "horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent", "justifyLastLine",
        "shrinkToFit", "readingOrder",
    ]
    private static let ofProtection: [StaticString] = ["locked", "hidden"]
    private static let revision: StaticString = "http://schemas.microsoft.com/office/spreadsheetml/2014/revision"

    private enum List: Int { case samples, formats, names }

    private let root = vocabulary.id(of: main("styleSheet"))
    private let lists = [main("cellStyleXfs"), main("cellXfs"), main("cellStyles")].map(vocabulary.id(of:))
    private let format = vocabulary.id(of: main("xf"))
    private let styleName = vocabulary.id(of: main("cellStyle"))
    private let nameID = vocabulary.id(of: name)
    private let alignment = vocabulary.id(of: main("alignment"))
    private let protection = vocabulary.id(of: main("protection"))
    private let partLists = parts.map { vocabulary.id(of: main($0.0)) }
    private let partEntries = parts.map { vocabulary.id(of: main($0.1)) }

    private let tap: L2SourceTap
    private let itemLimit: Int
    private var sheet = L2StyleSheet()
    private var rest = L2Digest()
    private var item = L2Digest()
    private var isInItem = false
    private var list: List?
    private var seen: Set<Int> = []
    private var written: [Int?] = [nil, nil, nil]
    /// Bytes before this offset are in a digest.
    private var taken: Int64 = 0
    private var isFinished = false
    private var attributes: [L2Attribute] = []
    /// The namespaces that the root, the list and the name declare, by prefix: true for that of `xr:uid`.
    private var scopes: [[[UInt8]: Bool]] = [[:], [:], [:]]
    /// The sample or the name that is being read; its digest is known at its end.
    private var open = OpenItem()
    /// The list of `parts` the walk is in.
    private var part: Int?
    private var seenParts: Set<Int> = []
    /// The bytes of the entry of a list or of a sample that is being read, to say what it shows.
    private var collected: [UInt8] = []
    private var isCollecting = false
    /// By `parts`, without `numFmts`: fonts, fills, borders; nil: an entry nobody can read.
    private var entries: [[[UInt8]?]] = [[], [], []]
    private var formatCodes: [UInt32: [UInt8]] = [:]
    /// Something in these lists could be read two ways: no sample looks like another.
    private var looksAreUnknown = false
    /// By sample: the four numbers and the rest of it; nil: it cannot be read.
    private var sampleShows: [(numbers: [UInt32], rest: [UInt8])?] = []

    private struct OpenItem {
        var sample: UInt32 = 0
        var text = L2StyleText("")
        var id: L2StyleID?
        var isBuiltIn = false
        var isNormal = false
        var isHidden = false
        var isPlain = true
    }

    init(tap: L2SourceTap, itemLimit: Int) {
        self.tap = tap
        self.itemLimit = itemLimit
    }

    func run(limits: ReadLimits) throws(SheetFormError) -> L2StyleSheet {
        do throws(SpliceError) {
            let summary = try XMLTagWalk.run(
                self, over: tap, vocabulary: Self.vocabulary, tracked: Self.elements, limits: limits)
            guard !summary.stoppedEarly else { throw .desync }
        } catch {
            if error == .cancelled || Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        let isWhole = seen.contains(List.samples.rawValue) && seen.contains(List.names.rawValue)
        guard isFinished, isWhole, let tail = tap.rest(from: taken),
            // an empty list of names was never seen in a book of Excel
            !sheet.names.isEmpty, sheet.formats.allSatisfy({ $0 < sheet.samples.count }),
            sheet.names.allSatisfy({ $0.sample < sheet.samples.count })
        else { throw .unreadable(row: nil) }
        rest.append(Array(tail))
        sheet.looks = sampleShows.map(look(of:))
        sheet.rest = rest.finish() ?? []
        let counts = [sheet.samples.count, sheet.formats.count, sheet.names.count]
        sheet.countsAreRight = zip(written, counts).allSatisfy { written, count in written.map { $0 == count } ?? true }
        return sheet
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        if element.depth == 0 {
            guard element.name != nil, element.name == root, tag.start <= Int64(tap.head.count) else { return .stop }
            rest.append(Array(tap.head[..<Int(tag.start)]))
            taken = tag.start
        }
        takeText(to: tag.start, window)
        if element.depth == 2, part != nil || list == .samples {
            collected.removeAll(keepingCapacity: true)
            isCollecting = true
        }
        let known: Bool
        switch element.depth {
        case 0: known = window.withBytes(tag.range) { scan($0, scope: 0) } ?? false
        case 1:
            startPart(element)
            known = startList(element, tag, window)
        case 2 where list != nil: known = startItem(element, tag, window)
        case 2 where part != nil:
            // a foreign element in such a list would shift the numbers of those behind it
            if element.name != part.flatMap({ partEntries[$0] }) { looksAreUnknown = true }
            known = !isOurs(element.name)
        default:
            if isInItem, !isKnownChild(element, tag, window) { open.isPlain = false }
            known = !isOurs(element.name)
        }
        guard known else { return .stop }
        take(to: tag.end, window)
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        takeText(to: element.contentEnd, window)
        take(to: element.end, window)
        if element.depth == 0 { isFinished = true }
        if element.depth == 1 { (list, part) = (nil, nil) }
        if element.depth == 2, isCollecting {
            isCollecting = false
            if let part {
                readEntry(of: part)
                if max(formatCodes.count, entries.map(\.count).max() ?? 0) > itemLimit { return .stop }
            }
        }
        guard element.depth == 2, isInItem else { return .proceed }
        isInItem = false
        let digest = L2ItemDigest(item.finish() ?? [])
        if list == .samples {
            sheet.samples.append(digest)
            sheet.plainSamples.append(open.isPlain)
            sampleShows.append(Self.shows(collected))
            return sheet.samples.count <= itemLimit ? .proceed : .stop
        }
        sheet.names.append(
            L2StyleSheet.Name(
                digest: digest, sample: open.sample, text: open.text, id: open.id, isBuiltIn: open.isBuiltIn,
                isNormal: open.isNormal, isHidden: open.isHidden, isPlain: open.isPlain))
        return sheet.names.count <= itemLimit ? .proceed : .stop
    }

    // MARK: what a sample shows

    private func startPart(_ element: borrowing XMLStartElement) {
        part = element.name.flatMap { name in partLists.firstIndex(of: name) }
        if let part, !seenParts.insert(part).inserted { looksAreUnknown = true }
    }

    /// An entry of `numFmts`, `fonts`, `fills` or `borders`, from its bytes.
    private func readEntry(of part: Int) {
        if part > 0 {
            var text: [UInt8] = []
            let isRead = collected.withUnsafeBufferPointer { L2Canonical.append($0, to: &text) }
            entries[part - 1].append(isRead ? text : nil)
            return
        }
        var found: [L2Attribute] = []
        collected.withUnsafeBufferPointer { bytes in
            guard let end = Self.tagEnd(bytes),
                L2Tag.scan(UnsafeBufferPointer(rebasing: bytes[..<end]), into: &found),
                let number = found.first(where: { L2Tag.equals($0.name, in: bytes, "numFmtId") })
                    .flatMap({ Self.digits($0.value, in: bytes) }),
                let code = found.first(where: { L2Tag.equals($0.name, in: bytes, "formatCode") }),
                // two codes of one number: which one Excel takes is not known
                formatCodes.updateValue(Array(bytes[code.value]), forKey: number) == nil
            else {
                looksAreUnknown = true
                return
            }
        }
    }

    /// Past the `>` of the first tag; quoted `>` do not end it.
    private static func tagEnd(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var quote: UInt8?
        for (index, byte) in bytes.enumerated() {
            if let open = quote {
                if byte == open { quote = nil }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: ">") {
                return index + 1
            }
        }
        return nil
    }

    private static let shownNumbers: [StaticString] = ["numFmtId", "fontId", "fillId", "borderId"]

    /// The four numbers of a sample, and everything else in it in one order.
    private static func shows(_ sample: [UInt8]) -> (numbers: [UInt32], rest: [UInt8])? {
        sample.withUnsafeBufferPointer { bytes in
            var attributes: [L2Attribute] = []
            guard let end = tagEnd(bytes), L2Tag.scan(UnsafeBufferPointer(rebasing: bytes[..<end]), into: &attributes)
            else { return nil }
            var numbers = [UInt32](repeating: 0, count: shownNumbers.count)
            var rest: [UInt8] = []
            attributes.sort { bytes[$0.name].lexicographicallyPrecedes(bytes[$1.name]) }
            for attribute in attributes {
                if let place = shownNumbers.firstIndex(where: { L2Tag.equals(attribute.name, in: bytes, $0) }) {
                    guard let number = digits(attribute.value, in: bytes) else { return nil }
                    numbers[place] = number
                } else {
                    L2Canonical.append(attribute, of: bytes, to: &rest)
                }
            }
            rest.append(UInt8(ascii: "/"))
            // `<xf/>` and `<xf></xf>` are one
            if bytes[end - 2] == UInt8(ascii: "/") { rest.append(UInt8(ascii: ">")) }
            // what stands in the sample, and its end tag
            guard L2Canonical.append(UnsafeBufferPointer(rebasing: bytes[end...]), to: &rest) else { return nil }
            return (numbers, rest)
        }
    }

    private func look(of shows: (numbers: [UInt32], rest: [UInt8])?) -> L2ItemDigest? {
        guard !looksAreUnknown, let shows else { return nil }
        var digest = L2Digest()
        func add(_ bytes: [UInt8]) {
            digest.append([UInt8(0)] + bytes)
        }
        if let code = formatCodes[shows.numbers[0]] {
            add(Array("code ".utf8) + code)
        } else {
            add(Array("built-in \(shows.numbers[0])".utf8))
        }
        for (list, number) in zip(entries, shows.numbers.dropFirst()) {
            if list.isEmpty, number == 0 {
                add([])
                continue
            }
            guard Int(number) < list.count, let text = list[Int(number)] else { return nil }
            add(text)
        }
        add(shows.rest)
        return digest.finish().map(L2ItemDigest.init)
    }

    /// One of the lists, or an element of one.
    private func isOurs(_ name: XMLNameID?) -> Bool {
        guard let name else { return false }
        return name == format || name == styleName || lists.contains(name)
    }

    private func startList(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        guard let name = element.name, let index = lists.firstIndex(of: name), let list = List(rawValue: index) else {
            return !isOurs(element.name)
        }
        guard seen.insert(index).inserted else { return false }
        self.list = list
        return window.withBytes(tag.range) { bytes in
            guard scan(bytes, scope: 1) else { return false }
            // the cut corrects the counts of two lists; the third loses nothing, and its count is as it was
            guard list != .formats, let count = attributes.first(where: { L2Tag.equals($0.name, in: bytes, "count") })
            else { return true }
            // not a number: no number of elements either
            written[index] = L2Tag.integer(count.value, in: bytes) ?? -1
            append(bytes, without: count, startingAt: tag.start)
            return true
        } ?? false
    }

    private func startItem(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        guard let list, let name = element.name, name == (list == .names ? styleName : format) else { return false }
        isInItem = list != .formats
        if isInItem { open = OpenItem() }
        if list == .names { open.text = L2StyleText(nameID.flatMap { element.attribute($0) } ?? "") }
        return window.withBytes(tag.range) { bytes in
            guard scan(bytes, scope: 2) else { return false }
            let number = attributes.first { L2Tag.equals($0.name, in: bytes, "xfId") }
            var sample: UInt32 = 0
            if let number {
                guard let value = Self.digits(number.value, in: bytes) else { return false }
                sample = value
            }
            switch list {
            case .samples:
                open.isPlain = hasOnly(Self.ofSample, bytes)
                // a sample is on no other sample
                return number == nil
            case .formats:
                sheet.formats.append(sample)
                guard sheet.formats.count <= itemLimit else { return false }
            case .names:
                open.sample = sample
                readName(bytes)
            }
            if let number { append(bytes, without: number, startingAt: tag.start) }
            return true
        } ?? false
    }

    /// `alignment` or `protection` of a sample. A name has no children.
    private func isKnownChild(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        guard list == .samples, element.depth == 3, let name = element.name else { return false }
        guard name == alignment || name == protection else { return false }
        return window.withBytes(tag.range) { bytes in
            L2Tag.scan(bytes, into: &attributes)
                && hasOnly(name == alignment ? Self.ofAlignment : Self.ofProtection, bytes)
        } ?? false
    }

    private func hasOnly(_ names: [StaticString], _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        attributes.allSatisfy { attribute in
            names.contains { L2Tag.equals(attribute.name, in: bytes, $0) }
                || Self.declaredPrefix(attribute, in: bytes) != nil
        }
    }

    private func readName(_ bytes: UnsafeBufferPointer<UInt8>) {
        for attribute in attributes where Self.declaredPrefix(attribute, in: bytes) == nil {
            func isCalled(_ name: StaticString) -> Bool { L2Tag.equals(attribute.name, in: bytes, name) }
            if isCalled("builtinId") {
                open.isBuiltIn = true
                open.isNormal = L2Tag.integer(attribute.value, in: bytes) == 0
            } else if isCalled("hidden") {
                open.isHidden =
                    !(L2Tag.equals(attribute.value, in: bytes, "0")
                    || L2Tag.equals(attribute.value, in: bytes, "false"))
            } else if isCalled("name") || isCalled("xfId") || isCalled("customBuiltin") || isCalled("iLevel") {
                continue
            } else if attribute.hasPrefix, L2Tag.equals(attribute.local, in: bytes, "uid"),
                isRevision(Array(bytes[attribute.name.lowerBound..<(attribute.local.lowerBound - 1)])),
                let id = L2StyleID(bytes[attribute.value])
            {
                open.id = id
            } else {
                open.isPlain = false
            }
        }
    }

    /// The attributes of a tag, and the namespaces it declares.
    private func scan(_ bytes: UnsafeBufferPointer<UInt8>, scope: Int) -> Bool {
        guard L2Tag.scan(bytes, into: &attributes) else { return false }
        if !scopes[scope].isEmpty { scopes[scope].removeAll(keepingCapacity: true) }
        for attribute in attributes {
            guard let prefix = Self.declaredPrefix(attribute, in: bytes) else { continue }
            scopes[scope][prefix] = L2Tag.equals(attribute.value, in: bytes, Self.revision)
        }
        return true
    }

    /// `xmlns:xr` → `xr`, `xmlns` → nothing; nil: no declaration.
    private static func declaredPrefix(
        _ attribute: L2Attribute, in bytes: UnsafeBufferPointer<UInt8>
    ) -> [UInt8]? {
        if L2Tag.equals(attribute.name, in: bytes, "xmlns") { return [] }
        guard attribute.hasPrefix,
            L2Tag.equals(attribute.name.lowerBound..<(attribute.local.lowerBound - 1), in: bytes, "xmlns")
        else { return nil }
        return Array(bytes[attribute.local])
    }

    private func isRevision(_ prefix: [UInt8]) -> Bool {
        for scope in scopes.reversed() {
            if let answer = scope[prefix] { return answer }
        }
        return false
    }

    /// One to ten digits and nothing around them.
    private static func digits(_ range: Range<Int>, in bytes: UnsafeBufferPointer<UInt8>) -> UInt32? {
        guard let first = range.first, bytes[first] != 0x20, bytes[range.upperBound - 1] != 0x20 else { return nil }
        return L2Tag.integer(range, in: bytes).flatMap(UInt32.init(exactly:))
    }

    private func append(_ bytes: UnsafeBufferPointer<UInt8>, without attribute: L2Attribute, startingAt start: Int64) {
        append(UnsafeBufferPointer(rebasing: bytes[..<attribute.value.lowerBound]))
        append(UnsafeBufferPointer(rebasing: bytes[attribute.value.upperBound...]))
        taken = start + Int64(bytes.count)
    }

    /// What stands between two tags. In a sample or a name anything but white space and comments is unknown.
    private func takeText(to offset: Int64, _ window: XMLTagWindow) {
        if isInItem, offset > taken, window.withBytes(taken..<offset, Self.isBlank) != true { open.isPlain = false }
        take(to: offset, window)
    }

    private static func isBlank(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var rest = bytes[...]
        while true {
            rest = rest.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
            if rest.isEmpty { return true }
            guard rest.starts(with: "<!--".utf8),
                let end = rest.indices.dropFirst(4).dropLast(2).first(where: {
                    rest[$0] == 0x2D && rest[$0 + 1] == 0x2D && rest[$0 + 2] == 0x3E
                })
            else { return false }
            rest = rest[(end + 3)...]
        }
    }

    private func take(to offset: Int64, _ window: XMLTagWindow) {
        if offset > taken {
            window.withBytes(taken..<offset) { append($0) }
            taken = offset
        }
        window.hold(from: taken)
    }

    private func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        if isCollecting { collected.append(contentsOf: bytes) }
        if isInItem { item.append(bytes) } else { rest.append(bytes) }
    }
}

// MARK: - who says a name

/// Looks through all of the source for the names that went and for the GUIDs of `xr:uid`. The name of a style stands in
/// the text of a macro (`L2StyleMacros`) and in attributes such as `dataCellStyle`, whatever part they are in and
/// whatever its type says: only a picture that does not begin as markup is left out. Every other part is unpacked, and
/// parsed only if it is markup: to its root, to its end if that is a macro sheet or it has the bytes `CellStyle`.
struct L2StyleMentions: Sendable {
    /// With a budget of its own: this is one more reading of the whole book.
    let package: ZipPackage
    let contentTypes: ContentTypes
    let limits: ReadLimits

    init(_ package: ZipPackage, contentTypes: ContentTypes, limits: ReadLimits) {
        self.package = ZipPackage(
            file: package.file, index: package.index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        self.contentTypes = contentTypes
        self.limits = limits
    }

    struct Answer: Sendable {
        /// Something else in the book says one of the names or GUIDs.
        var isUsed = false
        /// A formula may ask for the name of the style of a cell: a merge changes the answer. In a book with macros a
        /// text counts too: a macro may run it.
        var asksStyleName = false
        /// Such a part may say anything.
        var unreadable: [PartName] = []
    }

    private static let concurrentParts = 2

    private struct PartAnswer: Sendable {
        let part: PartName
        var saysName = false
        var asks = L2StyleQuestions.Answer()
        /// A sheet of macros, or a compound file: a project of macros is one.
        var hasMacros = false
        var ids: [L2StyleID: Int] = [:]
        var isUnreadable = false
    }

    func search(for removal: L2StyleRemoval) async throws(L2Error) -> Answer {
        guard !removal.texts.isEmpty else { return Answer() }
        let macros = L2StyleMacros(removal.spellings)
        let answer: Result<Answer, L2Error> = await withTaskGroup(of: Result<PartAnswer, L2Error>.self) { group in
            var waiting = package.index.parts[...]
            func startNext() {
                guard let part = waiting.popFirst() else { return }
                group.addTask { look(through: part, for: removal, macros) }
            }
            for _ in 0..<Self.concurrentParts { startNext() }
            var answer = Answer()
            var ids: [L2StyleID: Int] = [:]
            var (isAskedByText, hasMacros) = (false, false)
            while let done = await group.next() {
                switch done {
                case .success(let found):
                    if found.saysName { answer.isUsed = true }
                    if found.asks.byFormula { answer.asksStyleName = true }
                    if found.asks.byText { isAskedByText = true }
                    if found.hasMacros { hasMacros = true }
                    if found.isUnreadable { answer.unreadable.append(found.part) }
                    ids.merge(found.ids, uniquingKeysWith: +)
                case .failure(let error):
                    group.cancelAll()
                    return .failure(error)
                }
                startNext()
            }
            if isAskedByText, hasMacros { answer.asksStyleName = true }
            // one is that of the style itself
            if ids.values.contains(where: { $0 > 1 }) { answer.isUsed = true }
            return .success(answer)
        }
        return try answer.get()
    }

    /// What the package calls the part.
    private enum Declared { case markup, picture, other }

    private func declared(_ part: PartName) -> Declared {
        let name = part.asciiLowercased
        if name.hasSuffix(".xml") || name.hasSuffix(".vml") { return .markup }
        let type = contentTypes.contentType(of: part)?.lowercased() ?? ""
        if type.hasPrefix("image/") { return .picture }
        return type.hasSuffix("xml") || type.hasSuffix("vmldrawing") ? .markup : .other
    }

    private func look(
        through part: PartName, for removal: L2StyleRemoval, _ macros: L2StyleMacros
    ) -> Result<PartAnswer, L2Error> {
        var answer = PartAnswer(part: part)
        let declared = declared(part)
        do throws(SheetFormError) {
            var search = L2StyleSearch(ids: removal.ids)
            let isRead = try search.read(try open(part), unlessPicture: declared == .picture)
            answer.hasMacros = search.isCompoundFile
            if search.isCompoundFile { answer.saysName = try macros.areSaid(byProject: part, in: package, limits) }
            // a picture says nothing of styles, if it is one
            guard isRead else { return .success(answer) }
            answer.ids = search.counts
            if declared == .markup || search.beginsAsMarkup {
                if !search.isEncodingKnown { throw .unreadable(row: nil) }
                if search.mayAskStyleName { answer.asks = try L2StyleQuestions.read(try open(part), limits: limits) }
                if search.mayNameStyle || !search.declaresNamespace {
                    let reader = L2StyleNameReader(texts: removal.texts)
                    try reader.read(try open(part), limits: limits)
                    answer.saysName = reader.found
                }
                if !answer.saysName {
                    let sheet = try macros.areSaid(bySheet: try open(part), limits)
                    answer.saysName = sheet.isSaid
                    if sheet.isMacroSheet { answer.hasMacros = true }
                }
            }
        } catch {
            if case .cancelled = error { return .failure(.cancelled) }
            if Task.isCancelled { return .failure(.cancelled) }
            answer.isUnreadable = true
        }
        return .success(answer)
    }

    private func open(_ part: PartName) throws(SheetFormError) -> PartStream {
        do throws(PartReadError) {
            return try package.stream(part)
        } catch {
            throw .unreadable(row: nil)
        }
    }
}

/// Looks in the bytes of a part, in UTF-8 and in UTF-16 of either order, for what `L2StyleWord` knows and for GUIDs.
/// Memory: one chunk.
struct L2StyleSearch {
    /// One byte less than a GUID takes in UTF-16 from its first digit to the low byte of its last: one that is cut by
    /// the end of a chunk is whole in the next look. One that was whole already is not counted again, see `seen`.
    private static let carry = 2 * L2StyleID.length - 2
    /// Of a longer run of blanks at the end of a chunk.
    private static let blanksKept = 8
    private static let nameFunctions = [Array("get.cell".utf8), Array("evaluate".utf8)]
    private static let nameLetters = Set("get.cellevaluate(".utf8)

    private let ids: Set<L2StyleID>
    private let chunk: Int
    private(set) var counts: [L2StyleID: Int] = [:]
    /// By its bytes: `L2StyleNameReader` knows more.
    private(set) var mayNameStyle = false
    private(set) var declaresNamespace = false
    /// `GET.CELL(` or `EVALUATE(`, or something such a call may be hidden in. `L2StyleQuestions` knows more.
    private(set) var mayAskStyleName = false
    private var head: [UInt8] = []

    /// Of a part that is XML.
    var isEncodingKnown: Bool {
        XMLByteEncoding.sniff(head) != .unsupported && XMLEncodingSniffer.isUTF8OrUTF16(head)
    }

    /// `<` is its first sign, whatever the encoding. White space only: nobody knows yet, and that counts as markup.
    /// Before it stand whole marks of the byte order, not any of their bytes: what begins with those is binary data that
    /// cannot be read, and it says nothing of styles.
    var beginsAsMarkup: Bool {
        // `<?xm` in EBCDIC
        if head.starts(with: [0x4C, 0x6F, 0xA7, 0x94]) { return true }
        let sign = UInt8(ascii: "<")
        // UTF-32 with its mark; the other order begins with the mark of UTF-16
        if head.starts(with: [0x00, 0x00, 0xFE, 0xFF, 0x00, 0x00, 0x00, sign]) { return true }
        var rest = head[...]
        for mark in [[0xEF, 0xBB, 0xBF], [0xFE, 0xFF], [0xFF, 0xFE]] as [[UInt8]] where rest.starts(with: mark) {
            rest = rest.dropFirst(mark.count)
        }
        // white space, and the high bytes of UTF-16 and UTF-32
        let first = rest.first { ![0x00, 0x09, 0x0A, 0x0D, 0x20].contains($0) }
        return first == nil || first == sign
    }

    /// OLE objects and projects of macros, by the signature of [MS-CFB] 2.2.
    var isCompoundFile: Bool { head.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) }

    init(ids: Set<L2StyleID>, chunk: Int = 256 << 10) {
        self.ids = ids
        self.chunk = max(chunk, 1)
    }

    /// False: the part was said to be a picture and does not begin as markup, so nothing was looked for.
    @discardableResult
    mutating func read(_ source: any ByteSource, unlessPicture: Bool = false) throws(SheetFormError) -> Bool {
        var buffer = [UInt8](repeating: 0, count: Self.carry + chunk)
        head = []
        var kept = 0
        while true {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(
                        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[kept..<(kept + chunk)])))
                } catch {
                    outcome = .failure(error)
                }
            }
            guard case .success(let count) = outcome else { throw .unreadable(row: nil) }
            guard count > 0 else { break }
            let filled = kept + count
            let limit = XMLEncodingSniffer.headBytes
            if head.count < limit { head.append(contentsOf: buffer[kept..<filled].prefix(limit - head.count)) }
            if unlessPicture, !beginsAsMarkup, L2KnownBytes(head).kind == .picture { return false }
            buffer.withUnsafeBufferPointer { look(UnsafeBufferPointer(rebasing: $0[..<filled]), seen: kept) }
            kept = buffer.withUnsafeMutableBytes { Self.keepEnd(of: $0, filled: filled) }
        }
        return true
    }

    /// Moves to the start what the next look needs of the end: `carry` bytes. A call may have any number of blanks before
    /// its bracket, so of a long run of them at the very end only the last ones count, and what stands before the run
    /// goes along. An even number is left out: the bytes of UTF-16 stay in step.
    private static func keepEnd(of bytes: UnsafeMutableRawBufferPointer, filled: Int) -> Int {
        guard let start = bytes.baseAddress else { return 0 }
        var end = filled
        while end > 0, bytes[end - 1] <= 0x20 { end -= 1 }
        let run = filled - end
        let blanks = run > blanksKept + 1 ? blanksKept + run % 2 : run
        let before = min(end, max(carry - blanks, 0))
        let left = blanks == run ? min(filled, carry) : before + blanks
        if blanks == run {
            memmove(start, start + (filled - left), left)
        } else {
            memmove(start, start + (end - before), before)
            memmove(start + before, start + (filled - blanks), blanks)
        }
        return left
    }

    /// `seen`: the bytes at the start that an earlier call had too.
    private mutating func look(_ bytes: UnsafeBufferPointer<UInt8>, seen: Int) {
        if !mayNameStyle { mayNameStyle = L2StyleWord.isIn(bytes, declares: &declaresNamespace) }
        if !mayAskStyleName {
            mayAskStyleName = Self.hasNameFunction(bytes) || Self.hasBrokenText(bytes) || Self.hasLetterByNumber(bytes)
        }
        guard !ids.isEmpty else { return }
        Self.each(UInt8(ascii: "-"), in: bytes) { dash in
            for stride in [1, 2] {
                // the first of the four dashes
                let start = dash - 8 * stride
                let last = start + (L2StyleID.length - 1) * stride
                guard start >= 0, last < bytes.count, last >= seen, bytes[dash + 5 * stride] == UInt8(ascii: "-"),
                    let id = L2StyleID(in: bytes, at: start, stride: stride), ids.contains(id)
                else { continue }
                counts[id, default: 0] += 1
            }
            return true
        }
    }

    /// Of any case, with any blanks before the bracket: no two brackets have the same ones.
    fileprivate static func hasNameFunction(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var found = false
        each(UInt8(ascii: "("), in: bytes) { bracket in
            for stride in [1, 2] where !found {
                found = isNameFunction(bytes, before: bracket, stride: stride)
            }
            return !found
        }
        return found
    }

    private static func isNameFunction(_ bytes: UnsafeBufferPointer<UInt8>, before place: Int, stride: Int) -> Bool {
        var end = place - stride
        while end >= 0, bytes[end] <= 0x20, bytes[end] != 0 { end -= stride }
        return nameFunctions.contains { function in
            let start = end - (function.count - 1) * stride
            guard start >= 0 else { return false }
            return function.indices.reversed().allSatisfy { index in
                let byte = bytes[start + index * stride]
                return (byte &- 0x41 < 26 ? byte + 0x20 : byte) == function[index]
            }
        }
    }

    /// A comment, a CDATA section or an instruction, but for `<?xml `: a word may go on behind it.
    private static func hasBrokenText(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var found = false
        for sign in [UInt8(ascii: "!"), UInt8(ascii: "?")] where !found {
            each(sign, in: bytes) { place in
                for stride in [1, 2] where !found && place >= stride && bytes[place - stride] == UInt8(ascii: "<") {
                    found = sign == UInt8(ascii: "!") || !isDeclaration(bytes, after: place, stride: stride)
                }
                return !found
            }
        }
        return found
    }

    /// Also when the end of the bytes hides the answer: the next look has it.
    private static func isDeclaration(_ bytes: UnsafeBufferPointer<UInt8>, after place: Int, stride: Int) -> Bool {
        for (index, letter) in "xml ".utf8.enumerated() {
            let next = place + (index + 1) * stride
            guard next < bytes.count else { return true }
            guard bytes[next] == letter || letter == 0x20 && bytes[next] <= 0x20 else { return false }
        }
        return true
    }

    /// A reference by number to a sign of the two words or to their bracket, or one right behind such a word: it may
    /// be a blank. Leading zeros can go on for ever, and nobody writes them.
    private static func hasLetterByNumber(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var found = false
        each(UInt8(ascii: "&"), in: bytes) { place in
            for stride in [1, 2] where !found && place + stride < bytes.count {
                guard bytes[place + stride] == UInt8(ascii: "#") else { continue }
                found =
                    isNameFunction(bytes, before: place, stride: stride)
                    || isLetter(bytes, from: place + 2 * stride, stride: stride)
            }
            return !found
        }
        return found
    }

    private static func isLetter(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, stride: Int) -> Bool {
        var place = start
        var base = 10
        if place < bytes.count, bytes[place] == UInt8(ascii: "x") {
            base = 16
            place += stride
        }
        guard place < bytes.count, bytes[place] != UInt8(ascii: "0") else { return place < bytes.count }
        var value = 0
        while place < bytes.count, bytes[place] != UInt8(ascii: ";") {
            guard let digit = Character(Unicode.Scalar(bytes[place])).hexDigitValue, digit < base, value < 0x80 else {
                return false
            }
            value = value * base + digit
            place += stride
        }
        guard place < bytes.count, let letter = UInt8(exactly: value) else { return false }
        return nameLetters.contains(letter | (letter >= 0x41 ? 0x20 : 0))
    }

    /// `stride` 2: the low bytes of UTF-16, in either order.
    fileprivate static func isWord(
        _ word: [UInt8], _ bytes: UnsafeBufferPointer<UInt8>, at start: Int, stride: Int
    ) -> Bool {
        guard start >= 0, start + (word.count - 1) * stride < bytes.count else { return false }
        for (position, letter) in word.enumerated() {
            let index = start + position * stride
            guard bytes[index] | 0x20 == letter, stride == 1 || position == 0 || bytes[index - 1] == 0 else {
                return false
            }
        }
        return true
    }

    /// Every place of `byte`, until `body` says to stop.
    fileprivate static func each(_ byte: UInt8, in bytes: UnsafeBufferPointer<UInt8>, _ body: (Int) -> Bool) {
        guard let base = bytes.baseAddress else { return }
        var index = 0
        while index < bytes.count, let found = memchr(base + index, Int32(byte), bytes.count - index) {
            let place = UnsafeRawPointer(found) - UnsafeRawPointer(base)
            guard body(place) else { return }
            index = place + 1
        }
    }
}

/// Reads a part for `GET.CELL(` and `EVALUATE(`, which may tell the name of a style: in every attribute and every text,
/// with the references replaced and the pieces that a comment or a CDATA section cut joined.
private final class L2StyleQuestions: XMLEventHandler {
    struct Answer {
        /// Where a formula may stand: anywhere but in the places below.
        var byFormula = false
        /// In a text or a value of a cell, of a drawing or of a chart, where Excel works nothing out.
        var byText = false
    }

    private static let texts = XMLVocabulary([
        XMLName(.spreadsheetML, "t"), XMLName(.spreadsheetML, "v"), XMLName(.drawingML, "t"), XMLName(.chart, "v"),
    ])

    private var answer = Answer()
    /// By the depth: whether the open element is one of `texts`.
    private var isText: [Bool] = []

    /// A part nobody can read may ask.
    static func read(_ source: any ByteSource, limits: ReadLimits) throws(SheetFormError) -> Answer {
        let reader = L2StyleQuestions()
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: texts, limits: limits).parse(source, handler: reader)
        } catch {
            reader.answer.byFormula = true
        }
        if Task.isCancelled { throw .cancelled }
        return reader.answer
    }

    var wantsTextRuns: Bool { true }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        isText.removeSubrange(min(element.depth, isText.count)...)
        isText.append(element.name != nil)
        element.forEachAttribute { _, _, value in
            if Self.isQuestion(value) { answer.byFormula = true }
        }
        return answer.byFormula ? .stop : .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        guard Self.isQuestion(value) else { return .proceed }
        if isText.indices.contains(depth), isText[depth] { answer.byText = true } else { answer.byFormula = true }
        return answer.byFormula ? .stop : .proceed
    }

    private static func isQuestion(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { L2StyleSearch.hasNameFunction($0) }
    }
}

/// Whether a macro says one of the names that went: a project of VBA, wherever it lies and whatever it is called, or a
/// sheet of Excel 4. A name has spaces and signs in it, so it is looked for at every place of the text, comments
/// included. Macros nobody can read say nothing: the user was asked about them.
struct L2StyleMacros: Sendable {
    private let keys: [String]
    /// nil: more names than anybody can look for; a macro may say any of them.
    private let search: L2ManyNames?

    init(_ spellings: [String]) {
        // Basic and formulas write a quote inside a text twice
        let texts = Set(spellings + spellings.map { $0.replacing("\"", with: "\"\"") }).subtracting([""])
        keys = texts.map(L2Fold.of)
        search = L2ManyNames(keys)
    }

    func areSaid(
        byProject part: PartName, in package: ZipPackage, _ limits: ReadLimits
    ) throws(SheetFormError) -> Bool {
        guard case .project(let project) = VBAReader.read(part, in: package, limits: limits) else {
            if Task.isCancelled { throw .cancelled }
            return false
        }
        for module in project.modules {
            if Task.isCancelled { throw .cancelled }
            if try areSaid(in: module) { return true }
        }
        guard let found = project.mentionedInForms(keys, fold: L2Fold.ofBinary) else { throw .cancelled }
        return found.contains(true)
    }

    func areSaid(
        bySheet source: any ByteSource, _ limits: ReadLimits
    ) throws(SheetFormError) -> (isMacroSheet: Bool, isSaid: Bool) {
        let reader = L2MacroSheetReader(self)
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(reader, over: L2MarkupAsUTF8(source), vocabulary: XMLVocabulary([]), limits: limits)
        } catch {
            if error == .cancelled || Task.isCancelled { throw .cancelled }
        }
        if reader.isCancelled { throw .cancelled }
        return (reader.isMacroSheet, reader.found)
    }

    func areSaid(in text: String) throws(SheetFormError) -> Bool {
        guard let search else { return true }
        var steps = 0
        return try search.areSaid(in: L2Fold.ofBinary(text), steps: &steps)
    }
}

/// Finds whether a text has any of many names in it (Aho and Corasick, 1975): the time grows with the text and does not
/// depend on how long the names are, how many, or how much of them the text repeats.
struct L2ManyNames: Sendable {
    /// Of all the names together: nine bytes of memory for each of theirs.
    static let maxBytes = 1 << 26
    /// How many bytes of a text are read between two looks at the cancellation.
    static let cancellationStep = 1 << 16
    private static let match: Int32 = -1

    // The tree of the names, in the order of their bytes: the first child of a node is the node after it. A name that
    // begins with another one is left out, so a node without children is the end of a name, and nothing else is.
    // Node 0 is the empty text.
    private var bytes: [UInt8] = [0]
    /// The next child of the same parent, with a greater byte; 0: none.
    private var siblings: [Int32] = [0]
    /// The longest other node its text ends with; `match`: the text ends with a name.
    private var fallbacks: [Int32] = [0]
    /// The children of node 0 by their byte; 0: none.
    private var first = [Int32](repeating: 0, count: 256)

    /// nil: they are longer than `maxBytes`.
    init?(_ names: [String]) {
        guard names.reduce(0, { $0 + $1.utf8.count }) <= Self.maxBytes else { return nil }
        let sorted = names.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        /// The nodes of the last name: `path[n]` is its first `n` bytes.
        var path: [Int32] = [0]
        var last: [UInt8] = []
        for name in sorted where !name.isEmpty {
            let shared = zip(name, last).prefix { $0 == $1 }.count
            if !last.isEmpty, shared == last.count { continue }
            for depth in shared..<name.count {
                let node = Int32(bytes.count)
                bytes.append(name[depth])
                siblings.append(0)
                fallbacks.append(0)
                if depth == 0 {
                    first[Int(name[0])] = node
                } else if depth == shared {
                    siblings[Int(path[depth + 1])] = node
                }
                if depth == shared { path.removeSubrange((depth + 1)...) }
                path.append(node)
            }
            fallbacks[bytes.count - 1] = Self.match
            last = name
        }
        setFallbacks()
    }

    /// Level by level: what a node falls back to is shorter than its own text.
    private mutating func setFallbacks() {
        var waiting = first.filter { $0 != 0 && fallbacks[Int($0)] != Self.match }
        var index = 0
        var steps = 0
        while index < waiting.count {
            let parent = Int(waiting[index])
            index += 1
            // its text ends with a name: nobody comes further
            guard fallbacks[parent] != Self.match else { continue }
            var child = parent + 1
            while child != 0 {
                if fallbacks[child] != Self.match {
                    let target = next(after: fallbacks[parent], bytes[child], &steps)
                    fallbacks[child] = fallbacks[Int(target)] == Self.match ? Self.match : target
                    waiting.append(Int32(child))
                }
                child = Int(siblings[child])
            }
        }
    }

    /// The longest node that the text of `node` and `byte` after it end with.
    private func next(after node: Int32, _ byte: UInt8, _ steps: inout Int) -> Int32 {
        var node = node
        while node != 0 {
            var child = Int(node) + 1
            while child != 0, bytes[child] < byte {
                child = Int(siblings[child])
                steps += 1
            }
            steps += 1
            if child != 0, bytes[child] == byte { return Int32(child) }
            node = fallbacks[Int(node)]
        }
        return first[Int(byte)]
    }

    /// `steps` grows by the nodes that were looked at.
    func areSaid(in text: String, steps: inout Int) throws(SheetFormError) -> Bool {
        var node: Int32 = 0
        var untilCheck = 0
        for byte in text.utf8 {
            if untilCheck == 0 {
                if Task.isCancelled { throw .cancelled }
                untilCheck = Self.cancellationStep
            }
            untilCheck -= 1
            steps += 1
            node = next(after: node, byte, &steps)
            if fallbacks[Int(node)] == Self.match { return true }
        }
        return false
    }
}

/// Every text of a part whose root is a `macrosheet`, in any namespace; of any other part nothing but the root.
private final class L2MacroSheetReader: XMLTagHandler {
    private let macros: L2StyleMacros
    private(set) var found = false
    private(set) var isCancelled = false
    private(set) var isMacroSheet = false

    init(_ macros: L2StyleMacros) {
        self.macros = macros
    }

    var wantsTextRuns: Bool { true }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard element.depth == 0 else { return .proceed }
        let isNamedSo = window.withBytes(tag.range) { bytes in
            let name = bytes.dropFirst().prefix { ![0x20, 0x09, 0x0A, 0x0D, 0x2F, 0x3E].contains($0) }
            return name.split(separator: UInt8(ascii: ":")).last?.elementsEqual("macrosheet".utf8) ?? false
        }
        isMacroSheet = isNamedSo == true
        return isMacroSheet ? .proceed : .stop
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        do throws(SheetFormError) {
            found = try macros.areSaid(in: value)
        } catch {
            isCancelled = true
        }
        return found || isCancelled ? .stop : .proceed
    }
}

/// Looks for the hashes of `texts` where the name of a cell style may stand: in the attributes of `L2StyleWord`, and in
/// every value and text of markup that is not of Office.
private final class L2StyleNameReader: XMLEventHandler {
    private let texts: Set<UInt64>
    private(set) var found = false
    /// The depths of the open elements that are not of Office.
    private var foreign: [Int] = []
    private var depth = -1

    init(texts: Set<UInt64>) {
        self.texts = texts
    }

    func read(_ source: any ByteSource, limits: ReadLimits) throws(SheetFormError) {
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits).parse(source, handler: self)
        } catch {
            throw Task.isCancelled ? .cancelled : .unreadable(row: nil)
        }
        if Task.isCancelled { throw .cancelled }
    }

    var wantsTextRuns: Bool { depth >= 0 && foreign.last == depth }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        depth = element.depth
        var isForeign = element.namespace == nil
        if case .other? = element.namespace { isForeign = true }
        if isForeign { foreign.append(depth) }
        element.forEachNamedAttribute { name, namespace, value in
            let mayName =
                isForeign || L2StyleWord.isName(Array(name.utf8)[...])
                || namespace.map { !L2StyleWord.isOffice(Array($0.utf8)[...]) } ?? false
            if mayName { look(value) }
        }
        return found ? .stop : .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if foreign.last == depth { look(value) }
        return found ? .stop : .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if foreign.last == depth { foreign.removeLast() }
        self.depth = depth - 1
        return .proceed
    }

    private func look(_ text: String) {
        if !texts.isDisjoint(with: L2StyleText(text).hashes) { found = true }
    }
}

/// The names of attributes that may hold the name of a cell style, and the bytes that promise one. What the module
/// keeps a name for is said in `StyleNamePlace`; this is said again on purpose, and a test holds both side by side.
enum L2StyleWord {
    private static let word = Array("style".utf8)
    /// Where `y` is in the word, the rarest of its letters in the markup of a sheet.
    private static let mark = 2
    private static let declaration = Array("xmlns".utf8)
    /// Of a name or a namespace; what is longer may be anything.
    private static let longest = 400

    /// ECMA-376 Part 1: `col/@style` and the lines of a border, 18.8.22 for the default looks, `errorStyle` of a data
    /// validation, `applyStyles` of an outline; [MS-XLSX]: `style` of a slicer and of a timeline and their defaults;
    /// VML: `style` is CSS. Not one of them is a cell style.
    package static let others = [
        "style", "errorStyle", "applyStyles", "defaultTableStyle", "defaultPivotStyle", "defaultSlicerStyle",
        "defaultTimelineStyle",
    ]
    package static let office = [
        "http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/", "http://schemas.microsoft.com/",
        "urn:schemas-microsoft-com:", "http://purl.org/dc/", "http://www.w3.org/",
    ]

    /// `name` without a prefix.
    static func isName(_ name: ArraySlice<UInt8>) -> Bool {
        guard name.count >= word.count, !others.contains(where: { $0.utf8.elementsEqual(name) }) else { return false }
        return (name.startIndex...(name.endIndex - word.count)).contains { start in
            word.indices.allSatisfy { name[start + $0] | 0x20 == word[$0] }
        }
    }

    static func isOffice(_ namespace: ArraySlice<UInt8>) -> Bool {
        office.contains { namespace.starts(with: $0.utf8) }
    }

    /// Whether a part has to be read. In UTF-16 the bare word is enough, and so it is wherever the bytes end before it
    /// is clear. `declares`: a namespace of any kind was seen.
    static func isIn(_ bytes: UnsafeBufferPointer<UInt8>, declares: inout Bool) -> Bool {
        for (letters, word, mark) in [("yY", word, mark), ("xX", declaration, 0)] {
            for letter in letters.utf8 {
                var found = false
                L2StyleSearch.each(letter, in: bytes) { index in
                    if L2StyleSearch.isWord(word, bytes, at: index - 2 * mark, stride: 2) {
                        found = true
                        declares = true
                    } else if L2StyleSearch.isWord(word, bytes, at: index - mark, stride: 1) {
                        let start = index - mark
                        found = mark == 0 ? isForeign(start, bytes, &declares) : isAttribute(start, bytes)
                    }
                    return !found
                }
                if found { return true }
            }
        }
        return false
    }

    /// The name around `place` goes on to `=` and is not one of `others`.
    private static func isAttribute(_ place: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let before = bytes[..<place].suffix(longest)
        let start = before.lastIndex(where: endsName).map { $0 + 1 } ?? before.startIndex
        guard start > before.startIndex else { return true }
        let after = bytes[place...].prefix(longest)
        guard let end = after.firstIndex(where: endsName),
            let sign = after[end...].firstIndex(where: { $0 > 0x20 })
        else { return true }
        return bytes[sign] == UInt8(ascii: "=") && isName(Array(bytes[start..<end])[...])
    }

    private static func isForeign(_ place: Int, _ bytes: UnsafeBufferPointer<UInt8>, _ declares: inout Bool) -> Bool {
        let after = bytes[place...].prefix(longest)
        var end = after.index(place, offsetBy: declaration.count)
        if end < after.endIndex, after[end] == UInt8(ascii: ":") {
            end = after[(end + 1)...].firstIndex(where: endsName) ?? after.endIndex
        }
        guard let sign = after[end...].firstIndex(where: { $0 > 0x20 }) else { return true }
        guard after[sign] == UInt8(ascii: "=") else { return false }
        guard let open = after[(sign + 1)...].firstIndex(where: { $0 > 0x20 }) else { return true }
        guard after[open] == UInt8(ascii: "\"") || after[open] == UInt8(ascii: "'") else { return false }
        declares = true
        guard let close = after[(open + 1)...].firstIndex(of: after[open]) else { return true }
        return !isOffice(Array(after[(open + 1)..<close])[...])
    }

    /// Of the signs of ASCII; any other byte may belong to a name.
    private static func endsName(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x80...: false
        default: byte != UInt8(ascii: "_") && byte != UInt8(ascii: "-") && byte != UInt8(ascii: ".")
        }
    }
}

/// A part in UTF-16 as UTF-8, without its XML declaration, which names the other encoding. Any other part is as it is.
private final class L2MarkupAsUTF8: ByteSource {
    private let view: XMLUTF8View
    private var start: [UInt8]?
    private var given = 0

    init(_ source: any ByteSource) {
        view = XMLUTF8View(source)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if start == nil { start = try readStart() }
        guard let start, given < start.count else { return try view.read(into: buffer) }
        let piece = start[given...].prefix(buffer.count)
        buffer.copyBytes(from: piece)
        given += piece.count
        return piece.count
    }

    /// Longer than any declaration.
    private func readStart() throws(PartReadError) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4 << 10)
        var count = 0
        while count < bytes.count {
            var outcome: Result<Int, PartReadError> = .success(0)
            bytes.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try view.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[count...])))
                } catch {
                    outcome = .failure(error)
                }
            }
            let read = try outcome.get()
            if read == 0 { break }
            count += read
        }
        bytes.removeSubrange(count...)
        guard case .utf16? = view.encoding, bytes.starts(with: Array("<?xml".utf8)) else { return bytes }
        let end = bytes.indices.dropLast().first { bytes[$0] == 0x3F && bytes[$0 + 1] == 0x3E }
        guard let end else { throw .xml(line: 0, column: 0, offset: 0) }
        return Array(bytes[(end + 2)...])
    }
}

@available(*, unavailable)
extension L2MarkupAsUTF8: Sendable {}
