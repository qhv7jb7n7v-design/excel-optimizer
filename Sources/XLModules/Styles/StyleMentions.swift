// The byte search for the places that can hold a named style outside `styles.xml` (design 5.2, 4.1): the attributes
// and the foreign markup of `StyleNamePlace`, and the GUID of `xr:uid`. No XML is read here. Every doubt goes one way: a part that
// matches is read properly, a GUID that matches keeps its style. The same pass looks for what may be a formula that
// tells the name of a style. The text of the macros is searched for the names themselves: `StyleMacroText`.

import Foundation
import XLCore
import XLPackage

/// What is looked for in the bytes of the parts.
struct StyleSearch: Sendable {
    /// GUIDs of `xr:uid`; the value is the number of the GUID.
    let guids: [StyleGUID: Int]

    init(guids: some Sequence<StyleGUID>) {
        var found: [StyleGUID: Int] = [:]
        for guid in guids where found[guid] == nil { found[guid] = found.count }
        self.guids = found
    }
}

/// What the search saw in one part, or in several.
struct StyleMentionHits: Sendable, Equatable {
    /// An attribute called after a style, or a namespace that is not of Office: a name may stand here.
    var mayNameStyle = false
    /// By the number of a GUID, how often it was seen.
    var guids: [Int: Int] = [:]
    /// `StyleNameCall.mayHide` in the bytes: whether a formula really asks, `StyleCallReader` tells.
    var mayAskStyleName = false

    mutating func add(_ other: StyleMentionHits) {
        mayNameStyle = mayNameStyle || other.mayNameStyle
        mayAskStyleName = mayAskStyleName || other.mayAskStyleName
        for (number, count) in other.guids { guids[number, default: 0] += count }
    }
}

/// `GET.CELL(`, a function of Excel 4 that may give the name of the style of a cell, and `EVALUATE(`, which works out
/// any text. A formula with either may give another name after a merge.
enum StyleNameCall {
    /// White space, and the control characters a damaged text may have in its place.
    static func isBlank(_ byte: UInt8) -> Bool { byte <= 0x20 }

    /// In either case, anywhere, also in a string, with any number of blanks before the bracket. `first`: the first
    /// place where the bracket may stand. Runs of blanks before two brackets have nothing in common, so the search
    /// is linear.
    static func isIn(_ bytes: UnsafeBufferPointer<UInt8>, from first: Int = 0) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        var next = first
        while next < bytes.count,
            let found = memchr(base + next, Int32(UInt8(ascii: "(")), bytes.count - next)
        {
            let open = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
            next = open + 1
            if endsWithWord(bytes, at: open) { return true }
        }
        return false
    }

    /// One of the two words ends at `place`, but for blanks.
    private static func endsWithWord(_ bytes: UnsafeBufferPointer<UInt8>, at place: Int) -> Bool {
        var end = place
        while end > 0, isBlank(bytes[end - 1]) { end -= 1 }
        guard end >= 8 else { return false }
        let word = UnsafeBufferPointer(rebasing: bytes[(end - 8)..<end])
        // the last letters differ from those of nearly every function
        switch word[7] | 0x20 {
        case UInt8(ascii: "l"): return NameBody.holds(word, "get.cell")
        case UInt8(ascii: "e"): return NameBody.holds(word, "evaluate")
        default: return false
        }
    }

    /// The longest reference that is looked at, `&#1114111;`, and more.
    private static let reference = 12
    private static let signs = Set("GET.CELLEVALUATEget.cellevaluate(".utf8)

    /// In the markup of a part, that call or a way to write it that `isIn` does not see: a sign by its number, or a
    /// text that goes on behind a comment, a CDATA section or an instruction. `carried`: how many of the bytes were
    /// looked at before; what the end of the bytes cuts is left for the next time.
    static func mayHide(in bytes: UnsafeBufferPointer<UInt8>, carried: Int) -> Bool {
        if isIn(bytes, from: carried) { return true }
        let first = max(carried - reference, 0)
        if isTorn(bytes, from: first) { return true }
        return holds(bytes, "!", from: first) { $0 > 0 && bytes[$0 - 1] == UInt8(ascii: "<") }
            || holds(bytes, "?", from: first) { place in
                guard place > 0, bytes[place - 1] == UInt8(ascii: "<") else { return false }
                let name = bytes[(place + 1)...].prefix(4)
                // the declaration at the start of the part
                return
                    !(name.starts(with: "xml".utf8)
                    ? name.count < 4 || isBlank(bytes[place + 4])
                    : name.count < 3 && "xml".utf8.starts(with: name))
            }
            || holds(bytes, "&", from: first) { place in
                guard place + 1 < bytes.count, bytes[place + 1] == UInt8(ascii: "#") else { return false }
                // a blank by its number, or anything else
                if endsWithWord(bytes, at: place) { return true }
                return mayBeSign(bytes[(place + 2)...].prefix(reference - 2))
            }
    }

    /// The same signs with a byte between them. L2 takes that for UTF-16 without asking what the byte is, so in a
    /// damaged part it has a doubt where there is no UTF-16. No XML that can be read has them, but for CDATA.
    private static func isTorn(_ bytes: UnsafeBufferPointer<UInt8>, from first: Int) -> Bool {
        func isOpen(_ place: Int) -> Bool { place > 1 && bytes[place - 2] == UInt8(ascii: "<") }
        return holds(bytes, "!", from: first, where: isOpen) || holds(bytes, "?", from: first, where: isOpen)
            || holds(bytes, "&", from: first) { $0 + 2 < bytes.count && bytes[$0 + 2] == UInt8(ascii: "#") }
    }

    /// `digits` begins behind `&#`, `reference` bytes at most. What is no reference is damage, and the part cannot be
    /// read.
    private static func mayBeSign(_ digits: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        let isHexadecimal = digits.first == UInt8(ascii: "x")
        let digits = isHexadecimal ? digits.dropFirst() : digits
        // any number of zeros may follow
        if digits.first == UInt8(ascii: "0") { return true }
        if digits.first == UInt8(ascii: ";") { return true }
        var value = 0
        for byte in digits {
            if byte == UInt8(ascii: ";") { return signs.contains(UInt8(clamping: value)) }
            guard let digit = Character(Unicode.Scalar(byte)).hexDigitValue, digit < (isHexadecimal ? 16 : 10) else {
                return true
            }
            value = value * (isHexadecimal ? 16 : 10) + digit
        }
        // the end of the bytes cuts it, or it is too long for any sign
        return digits.count >= reference - 3
    }

    private static func holds(
        _ bytes: UnsafeBufferPointer<UInt8>, _ sign: Unicode.Scalar, from first: Int, where isWanted: (Int) -> Bool
    ) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        var next = first
        while next < bytes.count, let found = memchr(base + next, Int32(sign.value), bytes.count - next) {
            let place = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
            if isWanted(place) { return true }
            next = place + 1
        }
        return false
    }
}

/// Finds the name of the root in the bytes of a part, however much stands before it. Zero bytes are dropped, as in
/// `StyleMentionScanner`.
struct StyleRootFinder {
    private enum Place {
        case outside, open, instruction, declaration, comment, name, done
    }

    private static let macroSheet = Array("macrosheet".utf8)
    private var place = Place.outside
    /// The last two bytes, for the ends of what is skipped.
    private var last: (UInt8, UInt8) = (0, 0)
    /// How much of the word the name has matched since its colon; nil: it is another name.
    private var matched: Int? = 0

    /// The root is a `macrosheet`, in any namespace.
    private(set) var isMacroSheet = false
    var isDone: Bool { place == .done }

    mutating func feed(_ bytes: some Sequence<UInt8>) {
        for byte in bytes where byte != 0 {
            if place == .done { return }
            let before = last
            last = (last.1, byte)
            take(byte, after: before)
        }
    }

    private mutating func take(_ byte: UInt8, after before: (UInt8, UInt8)) {
        switch place {
        case .done: break
        case .outside: if byte == UInt8(ascii: "<") { place = .open }
        case .open:
            switch byte {
            case UInt8(ascii: "?"): place = .instruction
            case UInt8(ascii: "!"): place = .declaration
            default:
                place = .name
                name(byte)
            }
        case .instruction:
            if byte == UInt8(ascii: ">"), before.1 == UInt8(ascii: "?") { place = .outside }
        case .declaration:
            // only a comment may stand here: a DTD is not read at all
            if byte != UInt8(ascii: "-") {
                place = .done
            } else if before.1 == byte {
                place = .comment
                last = (0, 0)
            }
        case .comment:
            if byte == UInt8(ascii: ">"), before == (UInt8(ascii: "-"), UInt8(ascii: "-")) { place = .outside }
        case .name: name(byte)
        }
    }

    private mutating func name(_ byte: UInt8) {
        switch byte {
        case UInt8(ascii: ":"): matched = 0
        case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "/"), UInt8(ascii: ">"):
            isMacroSheet = matched == Self.macroSheet.count
            place = .done
        default:
            guard let count = matched, count < Self.macroSheet.count, byte == Self.macroSheet[count] else {
                matched = nil
                return
            }
            matched = count + 1
        }
    }
}

/// Takes the bytes of one part in pieces. Zero bytes are dropped before the search, so ASCII text in UTF-16 of either
/// byte order reads as in UTF-8, at any alignment.
struct StyleMentionScanner {
    private static let guidLength = StyleGUID.length
    /// Enough of the end of a piece for both searches to find what crosses into the next one.
    private static let overlap = guidLength - 1
    private let search: StyleSearch
    private var window: [UInt8] = []
    /// Bytes before the window are gone.
    private var isCut = false
    /// Where in the window a word begins whose surroundings have not come yet.
    private var open: Int?
    /// Any namespace at all; markup without one is not of Office. `mayNameStyle` may end the search before that.
    private(set) var declaresNamespace = false
    private var seen = StyleMentionHits()
    /// Bytes of the part so far, and what its first two say of zeros.
    private var taken = 0
    private var first: UInt8 = 0
    private var zeroPlace: Int?

    /// What the bytes so far say; a word they end in counts.
    var hits: StyleMentionHits {
        var hits = seen
        if open != nil { hits.mayNameStyle = true }
        return hits
    }

    init(_ search: StyleSearch) {
        self.search = search
    }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        let carried = window.count
        append(bytes)
        if !seen.mayNameStyle { findPlaces(from: open ?? max(carried - 4, 0)) }
        if !search.guids.isEmpty { findGUIDs(after: carried) }
        if !seen.mayAskStyleName {
            seen.mayAskStyleName = window.withUnsafeBufferPointer { StyleNameCall.mayHide(in: $0, carried: carried) }
        }
        shortenLastBlanks()
        let left = max(min(window.count - Self.overlap, open ?? window.count), 0)
        if left > 0 {
            window.removeFirst(left)
            isCut = true
            open = open.map { $0 - left }
        }
    }

    /// Of the blanks at the end one is as good as thousands: the word before them must stay in the window.
    private mutating func shortenLastBlanks() {
        var end = window.count
        while end > 0, StyleNameCall.isBlank(window[end - 1]) { end -= 1 }
        if window.count > end + 1 { window.removeLast(window.count - end - 1) }
    }

    private mutating func append(_ bytes: UnsafeRawBufferPointer) {
        guard var start = bytes.baseAddress else { return }
        for (offset, byte) in bytes.prefix(max(2 - taken, 0)).enumerated() {
            if taken + offset == 0 { first = byte } else { zeroPlace = Self.zeroPlace(first, byte) }
        }
        var left = bytes.count
        while left > 0 {
            guard let zero = memchr(start, 0, left) else {
                window.append(contentsOf: UnsafeRawBufferPointer(start: start, count: left))
                taken += left
                return
            }
            let count = start.distance(to: UnsafeRawPointer(zero))
            window.append(contentsOf: UnsafeRawBufferPointer(start: start, count: count))
            taken += count
            // what stands around a word cannot be told once the bytes of UTF-16 are dropped: such a part is read
            seen.mayNameStyle = true
            if !isHighByte(at: taken) { seen.mayAskStyleName = true }
            taken += 1
            start += count + 1
            left -= count + 1
        }
    }

    /// Whether a zero there is half of a sign in UTF-16. Any other zero is damage: L2 sees what stands around it in
    /// another way, and the part cannot be read.
    private func isHighByte(at place: Int) -> Bool {
        place < 2 || zeroPlace == place % 2
    }

    /// Which byte of two is the high one, by the first two of the part; nil: it is not UTF-16.
    private static func zeroPlace(_ first: UInt8, _ second: UInt8) -> Int? {
        switch (first, second) {
        case (0xFF, 0xFE), (1..., 0): 1
        case (0xFE, 0xFF), (0, _): 0
        default: nil
        }
    }

    /// Both words are five letters long; one that ends before the last four of the bytes that were there is known.
    private mutating func findPlaces(from first: Int) {
        var (isFound, isDeclared) = (false, declaresNamespace)
        var open: Int?
        func note(_ answer: StyleNamePlace.Answer) -> Bool {
            switch answer {
            case .no: break
            case .yes: isFound = true
            case .open(let place): open = min(open ?? place, place)
            }
            return !isFound
        }
        window.withUnsafeBytes { bytes in
            AnchoredWord.style.forEach(in: bytes, from: first) {
                note(StyleNamePlace.attribute(at: $0, in: bytes, isCut: isCut))
            }
            AnchoredWord.xmlns.forEach(in: bytes, from: first) {
                guard let answer = StyleNamePlace.declaration(at: $0, in: bytes) else { return true }
                if case .open = answer {} else { isDeclared = true }
                return note(answer)
            }
        }
        seen.mayNameStyle = isFound
        declaresNamespace = isDeclared
        self.open = open
    }

    /// Anchored at the first hyphen of a GUID, eight bytes in. Only matches that end past `carried` count: the
    /// others were counted with the piece before.
    private mutating func findGUIDs(after carried: Int) {
        let length = Self.guidLength
        let found: [Int] = window.withUnsafeBytes { raw in
            var found: [Int] = []
            guard let base = raw.baseAddress, raw.count >= length else { return found }
            let hyphen = UInt8(ascii: "-")
            var position = max(carried - length + 1, 0) + 8
            let last = raw.count - length + 8
            while position <= last {
                guard let next = memchr(base + position, Int32(hyphen), last - position + 1) else { break }
                position = base.distance(to: UnsafeRawPointer(next))
                if raw[position + 5] == hyphen, raw[position + 10] == hyphen, raw[position + 15] == hyphen {
                    let start = position - 8
                    if let guid = StyleGUID(raw[start..<(start + length)]), let number = search.guids[guid] {
                        found.append(number)
                    }
                }
                position += 1
            }
            return found
        }
        for number in found { seen.guids[number, default: 0] += 1 }
    }
}

/// Hands the bytes on and shows them to the search before the parser gets them.
final class StyleMentionSource: ByteSource {
    private let source: any ByteSource
    private var scanner: StyleMentionScanner

    var hits: StyleMentionHits { scanner.hits }
    var declaresNamespace: Bool { scanner.declaresNamespace }

    init(_ source: some ByteSource, _ search: StyleSearch) {
        self.source = source
        scanner = StyleMentionScanner(search)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        if count > 0 { scanner.feed(UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
        return count
    }
}

/// The texts under which one name may stand in a book: as it is written and with `_xHHHH_` resolved (ST_Xstring,
/// ECMA-376 Part 1, 22.9.2.19), both as `NameKey` folds them: lower case alone tells `ß` from `SS` and `ς` from `σ`.
/// Two names are taken for one when they share a text.
struct StyleNameForms: Sendable {
    let plain: String
    /// nil: the same as `plain`.
    let resolved: String?

    init(_ name: String) {
        plain = Self.folded(name)
        guard plain.utf8.contains(UInt8(ascii: "_")), plain.contains("_x") else {
            resolved = nil
            return
        }
        let other = Self.folded(Self.resolved(Array(name.lowercased().utf16)))
        resolved = other == plain ? nil : other
    }

    static func of(_ name: String) -> Set<String> {
        let forms = StyleNameForms(name)
        return forms.resolved.map { [forms.plain, $0] } ?? [forms.plain]
    }

    func isIn(_ names: Set<String>) -> Bool {
        !names.isEmpty && (names.contains(plain) || resolved.map(names.contains) == true)
    }

    private static func folded(_ text: String) -> String { String(decoding: NameKey.of(text), as: UTF8.self) }

    /// `units` are in lower case. One pass: `_x005f_x0042_` is the text `_x0042_`.
    private static func resolved(_ units: [UInt16]) -> String {
        var result: [UInt16] = []
        var index = 0
        while index < units.count {
            let end = index + 7
            if end <= units.count, units[index] == 0x5F, units[index + 1] == 0x78, units[end - 1] == 0x5F,
                let unit = hexadecimal(units[(index + 2)..<(end - 1)])
            {
                result.append(unit)
                index = end
            } else {
                result.append(units[index])
                index += 1
            }
        }
        return String(decoding: result, as: UTF16.self)
    }

    private static func hexadecimal(_ digits: ArraySlice<UInt16>) -> UInt16? {
        var value: UInt16 = 0
        for digit in digits {
            switch digit {
            case 0x30...0x39: value = value << 4 | (digit - 0x30)
            case 0x61...0x66: value = value << 4 | (digit - 0x61 + 10)
            default: return nil
            }
        }
        return value
    }
}

/// The names of styles in the text of the macros: `Range.Style = "Name"`, `APPLY.STYLE("Name")`. A name has spaces and
/// signs in it, so it is no word of the program: found anywhere, in a comment or inside another word too, it counts.
/// Macros that cannot be read say nothing here, and neither does a name put together from pieces: for both the user is
/// asked (`macrosMayUseStyleNames`), and told whether the macros were read.
enum StyleMacroText {
    /// What became of the search, for the user.
    enum Search: String, Sendable {
        case vba, vbaUnreadable
    }

    enum Kind: Sendable {
        /// A compound file: only `VBAReader` can tell whether it is a project.
        case project
        /// A macro sheet of Excel 4.
        case sheet
    }

    private static let compoundFile: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    /// Texts of a sheet are searched together, for a search costs the same for one cell as for thousands.
    private static let batch = 1 << 20

    /// By the first bytes of a part, whatever it is called. A sheet by its root; also by its name, its type or its
    /// relationship.
    static func kind(
        of part: PartName, head: [UInt8], isXML: Bool, root: StyleRootFinder, related: Set<PartName>,
        _ context: AnalysisContext
    ) -> Kind? {
        if head.starts(with: compoundFile) { return .project }
        guard isXML else { return nil }
        if root.isMacroSheet { return .sheet }
        let type = context.graph.contentTypes.contentType(of: part)?.lowercased() ?? ""
        if part.asciiLowercased.contains("/macrosheets/") || type.hasSuffix("macrosheet+xml") { return .sheet }
        return related.contains(part) ? .sheet : nil
    }

    /// The parts some relationship calls a macro sheet: `related` of `kind`.
    static func relatedSheets(_ context: AnalysisContext) -> Set<PartName> {
        var parts: Set<PartName> = []
        for relationship in context.graph.relationships
        where relationship.kind == .xlMacrosheet || relationship.kind == .xlIntlMacrosheet {
            if let part = relationship.target.partName { parts.insert(part) }
        }
        return parts
    }

    /// Whether the package calls the part a project of VBA. Other compound files are mostly objects of other programs,
    /// and of those nobody has to hear that they are no macros.
    static func isCalledProject(_ part: PartName, _ context: AnalysisContext) -> Bool {
        part.asciiLowercased.hasSuffix("/vbaproject.bin")
            || context.graph.contentTypes.contentType(of: part)?.lowercased() == "application/vnd.ms-office.vbaproject"
            || context.graph.relationships.contains {
                $0.kind.rawValue == "ms:vbaProject" && $0.target.partName == part
            }
    }

    /// Those of `names` that some macro says, by `StyleNameForms`, and the parts that could not be read. Throws
    /// `PartReadError.io` and `CancellationError` only.
    static func names(
        _ names: [String], in parts: [(PartName, Kind)], of package: any ReadOnlyPackage, limits: ReadLimits
    ) throws -> (said: Set<String>, unreadable: Set<PartName>) {
        guard !names.isEmpty else { return ([], []) }
        var unreadable: Set<PartName> = []
        var keys: [String] = []
        var owners: [Int] = []
        for (index, name) in names.enumerated() {
            for form in StyleNameForms.of(name) {
                // a quote inside a text constant is written twice, in Basic and in a formula
                for text in Set([form, form.replacing("\"", with: "\"\"")]) {
                    keys.append(String(decoding: NameKey.of(text), as: UTF8.self))
                    owners.append(index)
                }
            }
        }
        var search = SubstringSearch(keys)
        var inBinary = [Bool](repeating: false, count: keys.count)
        for (part, kind) in parts {
            switch kind {
            case .project:
                switch VBAReader.read(part, in: package, limits: limits) {
                case .project(let project):
                    for module in project.modules {
                        guard search.look(in: NameKey.ofBinary(module)) else { throw CancellationError() }
                    }
                    let fold = { (text: String) in String(decoding: NameKey.ofBinary(text), as: UTF8.self) }
                    guard let found = project.mentionedInForms(keys, fold: fold) else { throw CancellationError() }
                    for (key, isFound) in found.enumerated() where isFound { inBinary[key] = true }
                case .unreadable(.cancelled): throw CancellationError()
                case .unreadable(.io): throw PartReadError.io(errno: EIO)
                case .unreadable: unreadable.insert(part)
                }
            case .sheet:
                let texts = StyleMacroSheetTexts(batch: batch) { search.look(in: NameKey.ofBinary($0)) }
                do {
                    _ = try readXML(
                        package.stream(part), vocabulary: XMLVocabulary([]), limits: limits, handler: texts)
                    texts.flush()
                } catch let error as PartReadError {
                    if case .io = error { throw error }
                    texts.flush()
                    unreadable.insert(part)
                }
                try Task.checkCancellation()
            }
        }
        var said: Set<String> = []
        for (key, owner) in owners.enumerated() where search.found[key] || inBinary[key] {
            said.formUnion(StyleNameForms.of(names[owner]))
        }
        return (said, unreadable)
    }
}

/// Every text of a macro sheet, whatever element it stands in, handed on in batches.
private final class StyleMacroSheetTexts: XMLEventHandler {
    private let batch: Int
    /// false: the task was cancelled.
    private let look: (String) -> Bool
    private var waiting = ""

    init(batch: Int, look: @escaping (String) -> Bool) {
        self.batch = batch
        self.look = look
    }

    var wantsTextRuns: Bool { true }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        waiting += value + "\0"
        return waiting.utf8.count < batch || flush() ? .proceed : .stop
    }

    @discardableResult
    func flush() -> Bool {
        defer { waiting = "" }
        return look(waiting)
    }
}
