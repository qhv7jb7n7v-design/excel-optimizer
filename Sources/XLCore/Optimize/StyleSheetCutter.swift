import XLPackage

/// The patches of `xl/styles.xml`, and what they remove.
package struct StyleSheetCut: Sendable {
    package let patches: SplicePatchList
    package let tally: StyleSheetTally
}

/// The weights of `Attribution` for the styles: bytes of the source. Numbers only.
package struct StyleSheetTally: Sendable, Hashable {
    /// By the position in `StyleSheetEdit.names.indices`.
    package var names: [Int64] = []
    /// By the position in `StyleSheetEdit.samples.indices`.
    package var samples: [Int64] = []
    /// How much longer the numbers became that only moved up, and those that lead to another sample now. A new number
    /// may be longer than the old one: 5 may become 12.
    package var shiftGrowth: Int64 = 0
    package var mergeGrowth: Int64 = 0
    /// Numbers of `NumberMoves.moves` in the source, those of cut names too.
    package var numbers = 0
}

package enum StyleSheetCutError: Error, Sendable, Equatable {
    /// The part cannot be read or edited, whatever the edit.
    case splice(SpliceError)
    /// Another number of names, samples or numbers than the plan says.
    case countsDiffer
    /// A list or an entry outside its place, something else in a list, or content nobody knows in what would go.
    case unexpectedMarkup
    /// An `xfId` that is more than plain digits, or leads past the samples.
    case invalidNumber
    /// What stays is on a sample that goes, and the plan has no other for it: it would be on its neighbour.
    case sampleInUse
    /// More than `SplicePatchList` holds.
    case tooManyPatches
    /// The edit is empty or contradicts itself.
    case invalidEdit
}

/// Applies a `StyleSheetEdit` to `xl/styles.xml` (ADR-0014): cuts `cellStyle` and `cellStyleXfs/xf` by number, writes
/// the new `xfId` of the names and formats that stay, and the `count` of a list it cut from. Everything else stays
/// byte for byte, the white space between the entries too.
///
/// One pass, as in `FormulaPartCutter`. Memory: the patches and one chunk.
package enum StyleSheetCutter {
    package static func locate(
        _ edit: StyleSheetEdit, in source: some ByteSource, limits: ReadLimits,
        patchLimit: Int = SplicePatchList.defaultLimit
    ) throws(StyleSheetCutError) -> StyleSheetCut {
        guard let pass = StyleSheetPass(edit, patchLimit: patchLimit) else { throw .invalidEdit }
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                pass, over: source, vocabulary: StyleSheetPass.vocabulary, tracked: StyleSheetPass.tracked,
                detailed: StyleSheetPass.detailed, limits: limits)
        } catch {
            throw pass.failure ?? .splice(error)
        }
        return try pass.finish()
    }
}

/// Watches the text between the tags of one element, byte by byte. SAX2 tells neither of a processing instruction nor of
/// a space written as a reference, and what nobody told of must not go with the element.
package struct StyleItemText {
    private var end: Int64?

    package init() {}

    /// After the start tag of the element.
    package mutating func open(at offset: Int64, _ window: XMLTagWindow) {
        end = offset
        window.hold(from: offset)
    }

    /// The next tag inside the element, or its end tag. False: more than white space and comments stands before it.
    package mutating func pass(_ tag: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        guard let start = end, start <= tag.lowerBound else { return false }
        let isBlank = window.withBytes(start..<tag.lowerBound) { Self.isBlank($0) } ?? false
        end = tag.upperBound
        window.hold(from: tag.upperBound)
        return isBlank
    }

    package mutating func close(_ window: XMLTagWindow) {
        end = nil
        window.release()
    }

    private static func isBlank(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var index = 0
        while index < bytes.count {
            if RawTag.isSpace(bytes[index]) {
                index += 1
                continue
            }
            guard bytes[index...].starts(with: "<!--".utf8) else { return false }
            // SAX2 took the comment, so it has an end
            index += 4
            while index < bytes.count, !bytes[index...].starts(with: "-->".utf8) { index += 1 }
            index += 3
        }
        return true
    }
}

private final class StyleSheetPass: XMLTagHandler {
    private static let root = XMLName(.spreadsheetML, "styleSheet")
    private static let samples = XMLName(.spreadsheetML, "cellStyleXfs")
    private static let formats = XMLName(.spreadsheetML, "cellXfs")
    private static let names = XMLName(.spreadsheetML, "cellStyles")
    private static let format = XMLName(.spreadsheetML, "xf")
    private static let name = XMLName(.spreadsheetML, "cellStyle")
    private static let number = XMLName(nil, "xfId")
    private static let count = XMLName(nil, "count")

    static let detailed = [samples, names, format, name]
    static let tracked = [root, formats] + detailed
    /// All that ECMA-376 has in a sample (18.8.45, 18.8.1, 18.8.33) without `extLst`, by the element.
    private static let sampleParts: [(XMLName, [String])] = [
        (
            format,
            [
                "numFmtId", "fontId", "fillId", "borderId", "applyNumberFormat", "applyFont", "applyFill",
                "applyBorder", "applyAlignment", "applyProtection", "quotePrefix", "pivotButton",
            ]
        ),
        (
            XMLName(.spreadsheetML, "alignment"),
            [
                "horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent", "justifyLastLine",
                "shrinkToFit", "readingOrder",
            ]
        ),
        (XMLName(.spreadsheetML, "protection"), ["locked", "hidden"]),
    ]
    static let vocabulary = XMLVocabulary(
        tracked + [number, count] + sampleParts.map(\.0) + sampleParts.flatMap(\.1).map { XMLName(nil, $0) })
    private static let known = Dictionary(
        sampleParts.compactMap { element, attributes in
            vocabulary.id(of: element).map { ($0, Set(attributes.compactMap { vocabulary.id(of: XMLName(nil, $0)) })) }
        }, uniquingKeysWith: { first, _ in first })

    private enum Kind: Int { case samples, formats, names }

    private struct List {
        let container: XMLNameID?
        let item: XMLNameID?
        let cut: IndexedCut?
        var isSeen = false
        var found = 0
        /// Position in `cut.indices` of the next one to cut.
        var next = 0
        var bytes: [Int64] = []

        var isNextCut: Bool {
            guard let cut, next < cut.indices.count else { return false }
            return Int(cut.indices[next]) == found
        }
    }

    private(set) var failure: StyleSheetCutError?

    private let rootID = vocabulary.id(of: root)
    private let numberID = vocabulary.id(of: number)
    private let countID = vocabulary.id(of: count)
    /// By `Kind`.
    private var lists: [List]
    private let goneSamples: Set<UInt32>
    private let moves: [UInt32: NumberMove]
    private let expected: Int
    private var patches: SplicePatchList
    private var tally = StyleSheetTally()
    private var openList: Kind?
    /// The entry the walk is in goes.
    private var isCutting = false
    private var text = StyleItemText()
    /// The largest number read, 0 where none is written.
    private var highest: UInt32?

    /// nil: the edit is empty or contradicts itself.
    init?(_ edit: StyleSheetEdit, patchLimit: Int) {
        guard edit.names != nil || edit.samples != nil, Self.isSound(edit.names), Self.isSound(edit.samples),
            Self.agrees(edit.sampleMoves, with: edit.samples)
        else { return nil }
        lists = [
            List(
                container: Self.vocabulary.id(of: Self.samples), item: Self.vocabulary.id(of: Self.format),
                cut: edit.samples),
            List(
                container: Self.vocabulary.id(of: Self.formats), item: Self.vocabulary.id(of: Self.format), cut: nil),
            List(
                container: Self.vocabulary.id(of: Self.names), item: Self.vocabulary.id(of: Self.name),
                cut: edit.names),
        ]
        goneSamples = Set(edit.samples?.indices ?? [])
        moves = Dictionary(
            (edit.sampleMoves?.moves ?? []).map { ($0.old, $0) }, uniquingKeysWith: { first, _ in first })
        expected = edit.sampleMoves?.expected ?? 0
        patches = SplicePatchList(limit: patchLimit)
    }

    /// In order, inside the list, and something is left of it.
    private static func isSound(_ cut: IndexedCut?) -> Bool {
        guard let cut else { return true }
        guard let last = cut.indices.last else { return false }
        return Int(last) < cut.total && cut.indices.count < cut.total
            && zip(cut.indices, cut.indices.dropFirst()).allSatisfy { $0 < $1 }
    }

    /// Every sample that stays behind one that goes has its new place among the moves, and nothing else has.
    private static func agrees(_ moves: NumberMoves?, with samples: IndexedCut?) -> Bool {
        guard let samples else { return moves == nil }
        // a format without a number is on sample 0, and it could not be written a new one
        guard let first = samples.indices.first, first > 0 else { return false }
        let list = moves?.moves ?? []
        guard moves == nil || !list.isEmpty, (moves?.expected ?? 0) >= 0,
            zip(list, list.dropFirst()).allSatisfy({ $0.old < $1.old })
        else { return false }
        let left = samples.total - samples.indices.count
        var gone = samples.indices[...]
        var before = 0
        var shifted = 0
        for move in list {
            while let next = gone.first, next < move.old {
                gone.removeFirst()
                before += 1
            }
            if gone.first == move.old {
                guard move.isMerge, Int(move.new) < left else { return false }
            } else {
                guard !move.isMerge, before > 0, Int(move.old) < samples.total, Int(move.new) == Int(move.old) - before
                else { return false }
                shifted += 1
            }
        }
        return shifted == left - Int(first)
    }

    /// Call once, after the walk.
    func finish() throws(StyleSheetCutError) -> StyleSheetCut {
        if let failure { throw failure }
        for list in lists {
            if let cut = list.cut, cut.total != list.found { throw .countsDiffer }
        }
        if let highest, Int(highest) >= lists[Kind.samples.rawValue].found { throw .invalidNumber }
        guard tally.numbers == expected else { throw .countsDiffer }
        tally.names = lists[Kind.names.rawValue].bytes
        tally.samples = lists[Kind.samples.rawValue].bytes
        return StyleSheetCut(patches: patches, tally: tally)
    }

    // MARK: events

    private let listDepth = 1

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let name = element.name
        if tag.depth == 0, name != rootID { fail(.unexpectedMarkup) }
        if isCutting, !text.pass(tag.range, window) { fail(.unexpectedMarkup) }
        if let openList, tag.depth == listDepth + 1 {
            if name == lists[openList.rawValue].item {
                startItem(openList, element, tag, window)
            } else {
                fail(.unexpectedMarkup)
            }
        } else if let name {
            if let kind = lists.firstIndex(where: { $0.container == name }).flatMap(Kind.init) {
                open(kind, element, tag, window)
            } else if lists.contains(where: { $0.item == name }) {
                fail(.unexpectedMarkup)
            }
        }
        // a name with something in it is more than a name, and no plan takes it out
        if isCutting, openList == .names, tag.depth > listDepth + 1 { fail(.unexpectedMarkup) }
        if isCutting, openList == .samples, !isKnown(element) { fail(.unexpectedMarkup) }
        return directive
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard let openList else { return directive }
        if isCutting, !text.pass(element.contentEnd..<element.end, window) { fail(.unexpectedMarkup) }
        if element.depth == listDepth {
            self.openList = nil
        } else if element.depth == listDepth + 1, isCutting {
            isCutting = false
            text.close(window)
            add(.element, element.range)
            lists[openList.rawValue].bytes.append(element.end - element.start)
        }
        return directive
    }

    /// What we do not know goes with nothing: a sample with an extension keeps its place.
    private func isKnown(_ element: borrowing XMLStartElement) -> Bool {
        guard let name = element.name, element.depth <= listDepth + 2, let known = Self.known[name] else {
            return false
        }
        var isKnown = true
        element.forEachAttribute { attribute, _, _ in
            if !(attribute.map(known.contains) ?? false) { isKnown = false }
        }
        return isKnown
    }

    private var directive: XMLDirective { failure == nil ? .proceed : .stop }

    private func open(
        _ kind: Kind, _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) {
        guard tag.depth == listDepth, !lists[kind.rawValue].isSeen else { return fail(.unexpectedMarkup) }
        lists[kind.rawValue].isSeen = true
        openList = kind
        guard let cut = lists[kind.rawValue].cut, let countID, element.hasAttribute(countID),
            // nil fails the walk
            let span = window.attribute(countID, of: element, tag)
        else { return }
        add(.value, span.value, replacement: Array(String(cut.total - cut.indices.count).utf8))
    }

    private func startItem(
        _ kind: Kind, _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) {
        if lists[kind.rawValue].isNextCut {
            lists[kind.rawValue].next += 1
            isCutting = true
            text.open(at: tag.end, window)
        }
        lists[kind.rawValue].found += 1
        guard let numberID else { return }
        guard element.hasAttribute(numberID) else {
            if kind != .samples { highest = max(highest ?? 0, 0) }
            return
        }
        guard kind != .samples else { return fail(.unexpectedMarkup) }
        guard let value = element.attribute(numberID), let old = Self.number(value) else {
            return fail(.invalidNumber)
        }
        highest = max(highest ?? 0, old)
        let move = moves[old]
        if move != nil { tally.numbers += 1 }
        guard !isCutting else { return }
        guard let move else {
            if goneSamples.contains(old) { fail(.sampleInUse) }
            return
        }
        // nil fails the walk
        guard let span = window.attribute(numberID, of: element, tag) else { return }
        // written with references: its bytes are not the digits
        guard span.value.upperBound - span.value.lowerBound == Int64(value.utf8.count) else {
            return fail(.invalidNumber)
        }
        let digits = Array(String(move.new).utf8)
        add(.value, span.value, replacement: digits)
        let growth = Int64(digits.count - value.utf8.count)
        if move.isMerge { tally.mergeGrowth += growth } else { tally.shiftGrowth += growth }
    }

    // MARK: helpers

    /// One to ten digits and nothing else.
    private static func number(_ value: String) -> UInt32? {
        guard (1...10).contains(value.utf8.count), value.utf8.allSatisfy({ (0x30...0x39).contains($0) })
        else { return nil }
        return UInt32(value)
    }

    private func fail(_ error: StyleSheetCutError) {
        if failure == nil { failure = error }
    }

    private func add(_ kind: SplicePatch.Kind, _ range: Range<Int64>, replacement: [UInt8] = []) {
        do throws(SplicePatchError) {
            try patches.add(SplicePatch(kind, range, replacement: replacement))
        } catch {
            switch error {
            case .overlap: fail(.splice(.overlap))
            case .malformed: fail(.splice(.desync))
            case .tooMany: fail(.tooManyPatches)
            }
        }
    }
}
