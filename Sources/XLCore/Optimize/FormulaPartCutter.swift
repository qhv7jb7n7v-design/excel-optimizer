import XLPackage

/// The patches of one part with formulas that is not a sheet, and what they remove.
package struct FormulaPartCut: Sendable {
    package let patches: SplicePatchList
    package let tally: FormulaPartTally
}

/// The weights of `Attribution` for an edited part: bytes of the source each operation took. Numbers only.
package struct FormulaPartTally: Sendable, Hashable {
    /// By the position in `FormulaPartEdit.names.indices`: which group a name belongs to is the plan's to say.
    package var names: [Int64] = []
    /// By the position in `FormulaPartEdit.links.indices`.
    package var links: [Int64] = []
    /// `definedNames` and `externalReferences` themselves, if nothing was left in them.
    package var namesFrame: Int64 = 0
    package var linksFrame: Int64 = 0
    /// By the position in `FormulaPartEdit.elements`.
    package var elements: [Int64] = []
    /// Numbers of `LinkNumbers.moves` in the source, those of cut names too.
    package var numbers = 0
}

package enum FormulaPartCutError: Error, Sendable, Equatable {
    /// The part cannot be read or edited, whatever the edit.
    case splice(SpliceError)
    /// Another number of names, links or link numbers than the plan says.
    case countsDiffer
    /// A name or a link outside its list, or something else in a list that would be cut whole.
    case unexpectedMarkup
    /// A number that has to change stands where it cannot be changed: outside `FormulaPlaces`, in a closed place, or
    /// spelled with references. Changing the others would lead one formula to two books.
    case numberInUnknownPlace
    /// More than `SplicePatchList` holds.
    case tooManyPatches
    /// The edit is empty or contradicts itself.
    case invalidEdit
}

/// Applies a `FormulaPartEdit` to the workbook, a chart, a drawing, a table, VML or the like (design 4.2, 5.1 and
/// 5.3): cuts `definedName` and `externalReference` by number, a list left empty as a whole, and changes the digits
/// of link numbers in `FormulaPlaces`. Everything else stays byte for byte.
///
/// One pass, as in `SheetCutter`. A scanner over the same bytes finds every `[N]` of the plan, wherever it stands;
/// each must lie in a place that was read, or the edit is refused. Memory: the patches, one element, one chunk.
package enum FormulaPartCutter {
    package static func locate(
        _ edit: FormulaPartEdit, in source: some ByteSource, limits: ReadLimits,
        patchLimit: Int = SplicePatchList.defaultLimit
    ) throws(FormulaPartCutError) -> FormulaPartCut {
        guard let pass = FormulaPartPass(edit, patchLimit: patchLimit) else { throw .invalidEdit }
        let watched: any ByteSource = pass.scanner.map { NumberWatch(source, scanner: $0) } ?? source
        do throws(SpliceError) {
            _ = try walk(pass, watched, limits)
        } catch {
            throw pass.failure ?? .splice(error)
        }
        return try pass.finish()
    }

    private static func walk(
        _ pass: FormulaPartPass, _ source: some ByteSource, _ limits: ReadLimits
    ) throws(SpliceError) -> XMLParseSummary {
        try XMLTagWalk.run(
            pass, over: source, vocabulary: pass.vocabulary, tracked: FormulaPartPass.tracked,
            detailed: pass.detailed, limits: limits)
    }
}

// MARK: - the pass

private final class FormulaPartPass: XMLTagHandler {
    static let tracked = FormulaPlaces.texts + lists
    private static let lists = ["definedNames", "externalReferences", "externalReference"].map {
        XMLName(.spreadsheetML, $0)
    }
    private static let pageSetup = XMLName(.spreadsheetML, "pageSetup")
    private static let relationship = XMLName(.officeRelationships, "id")
    private static let vmlRoot = XMLName(nil, "xml")

    /// One of the two lists of the workbook.
    private struct List {
        let container: XMLNameID?
        let item: XMLNameID?
        let cut: IndexedCut?
        var found = 0
        /// Position in `cut.indices` of the next one to cut.
        var next = 0
        var bytes: [Int64] = []
        var frame: Int64 = 0
        /// Of the open container.
        var kept = 0
        var cutHere: Int64 = 0

        var isNextCut: Bool {
            guard let cut, next < cut.indices.count else { return false }
            return Int(cut.indices[next]) == found
        }
    }

    private struct ElementCut {
        let ids: [String]
        let attribute: XMLNameID?  // nil: the whole element
        let expected: Int
        var found = 0
    }

    let vocabulary: XMLVocabulary
    let detailed: [XMLName]
    let scanner: NumberScanner?
    private(set) var failure: FormulaPartCutError?

    private let places: FormulaPlaces.Lookup
    private let moves: [UInt32: UInt32]
    private let expected: Int?
    private let pageSetupID: XMLNameID?
    private let relationshipID: XMLNameID?
    private let vmlRootID: XMLNameID?
    private var patches: SplicePatchList
    private var tally = FormulaPartTally()
    private var lists: [List]
    /// Numbers outside the places of a VML part are colours (`window [65]`), as the card has it.
    private var isVML = false

    /// The open container of `lists`, and where its last child ended.
    private var openList: Int?
    private var childEnd: Int64 = 0
    private var listIsPlain = true
    /// The depth of the element being cut whole; what is inside is counted and not patched.
    private var cutDepth: Int?
    private var cutElements: [(edit: Int, depth: Int)] = []
    private var elementCuts: [ElementCut] = []
    /// The depth of the element whose text is read.
    private var textDepth: Int?
    private var text = ""

    /// nil: the edit is empty or contradicts itself.
    init?(_ edit: FormulaPartEdit, patchLimit: Int) {
        guard !edit.elements.isEmpty || edit.names != nil || edit.links != nil || edit.numbers != nil,
            Self.isSound(edit.names), Self.isSound(edit.links)
        else { return nil }
        var moves: [UInt32: UInt32] = [:]
        if let numbers = edit.numbers {
            for move in numbers.moves {
                guard move.old > 0, move.new > 0, move.old != move.new,
                    moves.updateValue(move.new, forKey: move.old) == nil
                else { return nil }
            }
            guard !moves.isEmpty, numbers.expected >= 0, Set(moves.values).count == moves.count else { return nil }
        }
        self.moves = moves
        expected = edit.numbers?.expected
        scanner = moves.isEmpty ? nil : NumberScanner(Set(moves.keys))
        patches = SplicePatchList(limit: patchLimit)

        var names = FormulaPlaces.names
        for name in Self.lists + [Self.pageSetup, Self.relationship, Self.vmlRoot] where !names.contains(name) {
            names.append(name)
        }
        for case .attribute(let name) in edit.elements.map(\.removal) where !names.contains(name) { names.append(name) }
        let vocabulary = XMLVocabulary(names)
        self.vocabulary = vocabulary
        detailed = FormulaPlaces.elementsWithAttributes + (edit.elements.isEmpty ? [] : [Self.pageSetup])
        places = FormulaPlaces.Lookup(vocabulary)
        pageSetupID = vocabulary.id(of: Self.pageSetup)
        relationshipID = vocabulary.id(of: Self.relationship)
        vmlRootID = vocabulary.id(of: Self.vmlRoot)
        func main(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(.spreadsheetML, name)) }
        lists = [
            List(container: main("definedNames"), item: main("definedName"), cut: edit.names),
            List(container: main("externalReferences"), item: main("externalReference"), cut: edit.links),
        ]
        for element in edit.elements {
            // the other selectors belong to parts without formulas
            guard case .pageSetup(let ids) = element.selector, element.expectedMatches > 0 else { return nil }
            let attribute: XMLNameID? =
                if case .attribute(let name) = element.removal { vocabulary.id(of: name) } else { nil }
            elementCuts.append(ElementCut(ids: ids, attribute: attribute, expected: element.expectedMatches))
        }
        tally.elements = [Int64](repeating: 0, count: elementCuts.count)
    }

    private static func isSound(_ cut: IndexedCut?) -> Bool {
        guard let cut else { return true }
        guard let last = cut.indices.last else { return false }
        return Int(last) < cut.total && zip(cut.indices, cut.indices.dropFirst()).allSatisfy { $0 < $1 }
    }

    /// Call once, after the walk.
    func finish() throws(FormulaPartCutError) -> FormulaPartCut {
        settle(upTo: .max)
        if let failure { throw failure }
        for (index, cut) in elementCuts.enumerated() where cut.found != cut.expected {
            throw .splice(.matchCount(edit: index, expected: cut.expected, found: cut.found))
        }
        for list in lists {
            if let cut = list.cut, cut.total != list.found { throw .countsDiffer }
        }
        if let expected, expected != tally.numbers { throw .countsDiffer }
        tally.names = lists[0].bytes
        tally.links = lists[1].bytes
        tally.namesFrame = lists[0].frame
        tally.linksFrame = lists[1].frame
        return FormulaPartCut(patches: patches, tally: tally)
    }

    // MARK: events

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        if tag.depth == 0 { isVML = element.name != nil && element.name == vmlRootID }
        // markup inside a formula: `RawFormula` refuses its numbers
        guard textDepth == nil else { return .proceed }
        if cutDepth == nil { settle(upTo: tag.start) }
        let name = element.name
        if let openList {
            if tag.depth == listDepth + 1 {
                if !isBlank(childEnd..<tag.start, window) || name != lists[openList].item { listIsPlain = false }
                window.release()
            }
        } else if let name, let list = lists.firstIndex(where: { $0.container == name }) {
            open(list, tag, window)
        }
        guard let name else { return directive }
        if let list = lists.firstIndex(where: { $0.item == name }) { startItem(list, tag) }
        if !elementCuts.isEmpty, name == pageSetupID { select(element, tag, window) }
        if !moves.isEmpty {
            readAttributes(of: element, name, tag, window)
            if places.isText(name), failure == nil {
                textDepth = tag.depth
                text = ""
                window.hold(from: tag.start)
                return .collectText
            }
        }
        return directive
    }

    private var directive: XMLDirective { failure == nil ? .proceed : .stop }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        text = value
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if let textDepth {
            guard element.depth == textDepth else { return .proceed }
            self.textDepth = nil
            read(text, at: element.content, in: .content, window)
            window.release()
        }
        if cutDepth == element.depth {
            cutDepth = nil
            scanner?.discard(upTo: element.end)
            add(.element, element.range)
            while let cut = cutElements.last, cut.depth == element.depth {
                cutElements.removeLast()
                tally.elements[cut.edit] += element.end - element.start
            }
            if let openList, element.depth == listDepth + 1 {
                lists[openList].bytes.append(element.end - element.start)
                lists[openList].cutHere += element.end - element.start
            }
        }
        if let openList {
            if element.depth == listDepth + 1 {
                childEnd = element.end
                window.hold(from: childEnd)
            } else if element.depth == listDepth {
                close(openList, element, window)
            }
        }
        return directive
    }

    // MARK: the lists of the workbook

    private let listDepth = 1

    private func open(_ list: Int, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        guard tag.depth == listDepth else { return fail(.unexpectedMarkup) }
        openList = list
        lists[list].kept = 0
        lists[list].cutHere = 0
        listIsPlain = true
        childEnd = tag.end
        window.hold(from: tag.start)
    }

    private func startItem(_ list: Int, _ tag: XMLTagSpan) {
        // elsewhere it is no name and no link, or a list we do not understand
        guard openList == list, tag.depth == listDepth + 1 else { return fail(.unexpectedMarkup) }
        if lists[list].isNextCut {
            lists[list].next += 1
            cutDepth = tag.depth
        } else {
            lists[list].kept += 1
        }
        lists[list].found += 1
    }

    /// A list without one entry is not allowed (`minOccurs` 1): it goes whole, but only if nothing else is in it.
    private func close(_ list: Int, _ element: XMLElementSpan, _ window: XMLTagWindow) {
        openList = nil
        if lists[list].kept == 0, lists[list].cutHere > 0 {
            guard listIsPlain, isBlank(childEnd..<element.contentEnd, window) else { return fail(.unexpectedMarkup) }
            add(.element, element.range)
            lists[list].frame += element.end - element.start - lists[list].cutHere
        }
        window.release()
    }

    /// As in `SheetCutter`.
    private func select(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) {
        guard let relationshipID, let value = element.attribute(relationshipID) else { return }
        for index in elementCuts.indices
        where elementCuts[index].ids.contains(where: { $0.utf8.elementsEqual(value.utf8) }) {
            if let attribute = elementCuts[index].attribute {
                guard element.hasAttribute(attribute) else { continue }
                // nil fails the walk
                guard let span = window.attribute(attribute, of: element, tag) else { return }
                add(.attribute, span.range)
                tally.elements[index] += span.range.upperBound - span.range.lowerBound
            } else {
                guard tag.depth > 0, cutDepth == nil else { return fail(.splice(.overlap)) }
                cutDepth = tag.depth
                cutElements.append((edit: index, depth: tag.depth))
            }
            elementCuts[index].found += 1
        }
    }

    // MARK: numbers

    private func readAttributes(
        of element: borrowing XMLStartElement, _ name: XMLNameID, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) {
        var values: [(text: String, range: Range<Int64>)] = []
        // a closed place is left to `settle`: a number that has to change is refused there
        for place in places.attributes(of: name) where place.access == .edited {
            guard let value = element.attribute(place.name), RawFormula.mayHoldNumber(value) else { continue }
            // nil fails the walk
            guard let span = window.attribute(place.name, of: element, tag) else { return }
            values.append((value, span.value))
        }
        for value in values.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            read(value.text, at: value.range, in: .attribute, window)
        }
    }

    /// The text of one place, whose bytes are at `range`.
    private func read(_ text: String, at range: Range<Int64>, in place: RawFormula.Place, _ window: XMLTagWindow) {
        if cutDepth == nil { settle(upTo: range.lowerBound) }
        scanner?.discard(upTo: range.upperBound)
        let numbers = BracketNumber.all(in: text).filter { moves[$0.number] != nil && $0.meaning != .text }
        guard !numbers.isEmpty, let raw = window.bytes(range) else { return }
        let formula = RawFormula(raw, at: range.lowerBound, in: place, text: text)
        for number in numbers {
            guard cutDepth == nil else {
                // it goes with its element, however it is spelled
                if number.meaning == .link { tally.numbers += 1 }
                continue
            }
            guard number.meaning == .link, let digits = formula.digits(number.range), let new = moves[number.number]
            else { return fail(.numberInUnknownPlace) }
            tally.numbers += 1
            add(.digits, digits, replacement: Array(String(new).utf8))
        }
    }

    /// Every number of the plan before `offset` that no place has taken stands where we do not edit.
    private func settle(upTo offset: Int64) {
        guard let scanner, scanner.discard(upTo: offset), !isVML else { return }
        fail(.numberInUnknownPlace)
    }

    // MARK: helpers

    private func fail(_ error: FormulaPartCutError) {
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

    /// Only white space there; false also when the bytes are gone, and then the walk fails.
    private func isBlank(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        range.isEmpty || window.withBytes(range) { $0.allSatisfy(RawTag.isSpace) } ?? false
    }
}

// MARK: - every [N] of the bytes

/// Hands the bytes on and shows them to the scanner first.
private final class NumberWatch: ByteSource {
    private let source: any ByteSource
    private let scanner: NumberScanner

    init(_ source: some ByteSource, scanner: NumberScanner) {
        self.source = source
        self.scanner = scanner
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        if count > 0 { scanner.feed(UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
        return count
    }
}

/// Finds `[N]` with N of a set in the bytes of an XML part, also when characters of it are written as references.
/// Comments and processing instructions are no content and are passed over. It knows no elements: whoever reads the
/// places takes theirs away with `discard`, and what is left stands elsewhere.
final class NumberScanner {
    private enum State { case content, reference, comment, instruction, characters }

    private let wanted: Set<UInt32>
    /// Offsets of "[", in order.
    private var found: [Int64] = []
    private var head = 0

    private var state = State.content
    private var position: Int64 = 0
    /// The last eight bytes.
    private var history: UInt64 = 0
    /// Where the open "[" stands; nil: none.
    private var bracket: Int64?
    private var number: UInt32?
    private var hasDigits = false
    /// Of the open reference: its value so far, nil once it is no character of interest.
    private var referenceStart: Int64 = 0
    private var referenceLength = 0
    private var isHexadecimal = false
    private var value: UInt32?

    var waiting: Int { found.count - head }

    init(_ wanted: Set<UInt32>) {
        self.wanted = wanted
    }

    /// Forgets the numbers before `offset`. True: there were some.
    @discardableResult
    func discard(upTo offset: Int64) -> Bool {
        let first = head
        while head < found.count, found[head] < offset { head += 1 }
        let hadSome = head > first
        if head == found.count {
            found.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 4096, head * 2 >= found.count {
            found.removeFirst(head)
            head = 0
        }
        return hadSome
    }

    func feed(_ bytes: UnsafeRawBufferPointer) {
        for byte in bytes {
            history = history << 8 | UInt64(byte)
            switch state {
            case .content: content(byte)
            case .reference: reference(byte)
            case .characters:
                // "]]>" ends the section; its text is content
                if byte == UInt8(ascii: ">"), history & 0xFF_FFFF == Self.sectionEnd {
                    state = .content
                    bracket = nil
                } else {
                    character(byte, at: position)
                }
            case .comment: if history & 0xFF_FFFF == Self.commentEnd { state = .content }
            case .instruction: if history & 0xFFFF == Self.instructionEnd { state = .content }
            }
            position += 1
        }
    }

    private static let sectionStart: UInt64 = 0x3C_21_5B_43_44_41_54_41  // "<![CDATA", then "["
    private static let sectionEnd: UInt64 = 0x5D_5D_3E
    private static let commentStart: UInt64 = 0x3C_21_2D_2D  // "<!--"
    private static let commentEnd: UInt64 = 0x2D_2D_3E
    private static let instructionStart: UInt64 = 0x3C_3F  // "<?"
    private static let instructionEnd: UInt64 = 0x3F_3E

    private var section: UInt64 = 0

    private func content(_ byte: UInt8) {
        switch byte {
        case UInt8(ascii: "&"):
            state = .reference
            referenceStart = position
            referenceLength = 0
            isHexadecimal = false
            value = 0
        case UInt8(ascii: "-") where history & 0xFFFF_FFFF == Self.commentStart:
            state = .comment
            history = 0  // "<!-->" does not end it
        case UInt8(ascii: "?") where history & 0xFFFF == Self.instructionStart:
            state = .instruction
            history = 0
        case UInt8(ascii: "[") where section == Self.sectionStart:
            state = .characters
            bracket = nil
        default: character(byte, at: position)
        }
        section = history
    }

    private func reference(_ byte: UInt8) {
        if byte == UInt8(ascii: ";") {
            state = .content
            section = 0
            // a character past ASCII, or a named one, is no bracket and no digit
            character(value.flatMap { UInt8(exactly: $0) } ?? 0, at: referenceStart)
            return
        }
        defer { referenceLength += 1 }
        if referenceLength == 0 {
            if byte != UInt8(ascii: "#") { value = nil }
            return
        }
        if referenceLength == 1, byte == UInt8(ascii: "x") {
            isHexadecimal = true
            return
        }
        guard let digit = Character(UnicodeScalar(byte)).hexDigitValue, isHexadecimal || digit < 10 else {
            value = nil
            return
        }
        value = value.flatMap { $0 > 0xFFFF ? nil : $0 * (isHexadecimal ? 16 : 10) + UInt32(digit) }
    }

    @inline(__always)
    private func character(_ byte: UInt8, at offset: Int64) {
        if byte == UInt8(ascii: "[") {
            bracket = offset
            number = 0
            hasDigits = false
            return
        }
        guard let start = bracket else { return }
        let digit = byte &- UInt8(ascii: "0")
        if digit <= 9 {
            hasDigits = true
            number = number.flatMap { $0 > (.max - 9) / 10 ? nil : $0 * 10 + UInt32(digit) }
            return
        }
        bracket = nil
        if byte == UInt8(ascii: "]"), hasDigits, let number, wanted.contains(number) { found.append(start) }
    }
}
