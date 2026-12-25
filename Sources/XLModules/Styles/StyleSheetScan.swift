// `styles.xml` as the cleanup of named styles sees it (STYLE-003, 2; design 5.2, 4.1): the samples, the names and
// the sample of every cell format. One reading. It holds names of the workbook: never print it.

import XLCore
import XLPackage

/// Why STYLE-003 is not offered. The raw values are the codes of the card.
enum StyleRefusal: String, Sendable {
    case noStyleSheet, unexpectedMarkup, invalidReference, limitExceeded, unsupportedEncoding, unreadableTable
    case binaryWorkbook
}

/// A GUID in either case, as a number.
struct StyleGUID: Sendable, Hashable {
    /// `XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX`.
    static let length = 36

    private let high: UInt64
    private let low: UInt64

    /// nil: the text is something else.
    init?(_ text: some RandomAccessCollection<UInt8>) {
        guard text.count == Self.length else { return nil }
        var (high, low): (UInt64, UInt64) = (0, 0)
        for (index, byte) in text.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return nil }
                continue
            }
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x41...0x46: digit = byte - 0x41 + 10
            case 0x61...0x66: digit = byte - 0x61 + 10
            default: return nil
            }
            high = high << 4 | low >> 60
            low = low << 4 | UInt64(digit)
        }
        (self.high, self.low) = (high, low)
    }

    /// As `xr:uid` has it: in braces.
    init?(braced text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count == Self.length + 2, bytes.first == UInt8(ascii: "{"), bytes.last == UInt8(ascii: "}")
        else { return nil }
        self.init(bytes[1...Self.length])
    }
}

/// One `cellStyle`.
struct StyleEntry: Sendable, Equatable {
    var name = ""
    var sample = 0
    var isBuiltin = false
    /// `builtinId="0"`: the style that a cell without a format has.
    var isNormal = false
    var isHidden = false
    /// A child, text, or an attribute nobody knows: the style stays.
    var hasExtension = false
    var guid: StyleGUID?
}

struct StyleSheetScan: Sendable {
    static let maxPartBytes: Int64 = 64 << 20
    static let maxElements = 1_000_000
    static let memoKey = MemoKey<StyleSheetScan>("STYLE.sheet")

    /// The first one found; the lists are then what was read before it.
    var refusal: StyleRefusal?
    var part: PartName?
    var sampleCount = 0
    /// By `cellXfs/xf`: its `xfId`, 0 when it has none.
    var formatSamples: [UInt32] = []
    /// How many of them have none: the basis of a change counts the numbers that are written.
    var formatsWithoutSample = 0
    var styles: [StyleEntry] = []
    /// Samples with a child or an attribute nobody knows: a cut would take it along (НФТ-3).
    var extendedSamples: Set<Int> = []
    /// The references to `dxfs` in this part; nil when it was not read to its end.
    var dxfUses: DxfUses?
    /// Values of `*CellStyle` attributes in this part, by `StyleNameForms`.
    var mentioned: Set<String> = []
    /// What may keep Excel from opening the workbook (A-09); nil when the part was not read to its end.
    var opening: StyleOpening?

    /// What has to be looked for in the other parts, nil when no style can go, neither unused nor into an equal
    /// one: nothing outside this part matters then.
    /// Built once, with the scan: every sheet asks for it.
    private(set) var search: StyleSearch?

    /// The scan of the workbook, read once per `context`. Throws `PartReadError.io` and `CancellationError` only:
    /// anything else that goes wrong is a `refusal`.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> StyleSheetScan {
        try await context.memo.value(for: memoKey) {
            var absent = StyleSheetScan()
            if context.format.kind == .xlsb {
                absent.refusal = .binaryWorkbook
                return absent
            }
            let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
            var parts: [PartName] = []
            var isDangling = false
            if case .part(let workbook) = main?.target {
                for relationship in context.graph.relationships(from: workbook)
                where relationship.kind.rawValue == "styles" {
                    if case .part(let part) = relationship.target { parts.append(part) } else { isDangling = true }
                }
            }
            // two that lead to one part, too: L2 takes no book apart whose styles it finds twice
            guard parts.count <= 1 else {
                absent.refusal = .unexpectedMarkup
                return absent
            }
            guard let part = parts.first, !isDangling else {
                absent.refusal = isDangling ? .unreadableTable : .noStyleSheet
                return absent
            }
            if let entry = context.index.entry(for: part), entry.uncompressedSize > maxPartBytes {
                absent.refusal = .limitExceeded
                absent.part = part
                return absent
            }
            var scan = try read(part, limits: context.limits) { try package.stream(part) }
            scan.part = part
            return scan
        }
    }

    fileprivate mutating func prepareSearch() {
        guard styles.contains(where: { !$0.isBuiltin && $0.sample != 0 }) else { return }
        search = StyleSearch(guids: styles.lazy.compactMap(\.guid))
    }

    static func read<Source: ByteSource>(
        _ part: PartName?, limits: ReadLimits, open: () throws -> Source
    ) throws -> StyleSheetScan {
        let pass = StylePass()
        do throws(SpliceError) {
            let source: Source
            do {
                source = try open()
            } catch let error as PartReadError {
                throw SpliceError.read(error)
            } catch {
                throw SpliceError.cancelled
            }
            let summary = try XMLTagWalk.run(
                pass, over: source, vocabulary: StyleNames.vocabulary, tracked: StyleNames.tracked,
                detailed: StyleNames.tracked, limits: limits)
            if summary.stoppedEarly { pass.forgetUnread() }
        } catch {
            pass.forgetUnread()
            switch error {
            case .read(.io(let code)): throw PartReadError.io(errno: code)
            case .cancelled: throw CancellationError()
            case .read(.limitExceeded): pass.refuse(.limitExceeded)
            case .unsupportedEncoding: pass.refuse(.unsupportedEncoding)
            case .read, .desync, .overlap, .matchCount: pass.refuse(.unreadableTable)
            }
        }
        return pass.finish()
    }
}

private enum StyleNames {
    static let styleSheet = main("styleSheet")
    static let sampleList = main("cellStyleXfs")
    static let nameList = main("cellStyles")
    static let formatList = main("cellXfs")
    static let format = main("xf")
    static let style = main("cellStyle")
    static let sampleNumber = XMLName(nil, "xfId")
    static let alignment = main("alignment")
    static let protection = main("protection")
    static let tracked = [format, style]
    static let vocabulary = XMLVocabulary(
        [styleSheet, sampleList, nameList, formatList, format, style, alignment, protection, sampleNumber]
            + DxfPlaces.styleElements + StyleOpeningCheck.names)

    /// What ECMA-376 Part 1 has for an `xf` of `cellStyleXfs` (§18.8.45, §18.8.1, §18.8.33).
    static let sampleAttributes: Set<String> = [
        "numFmtId", "fontId", "fillId", "borderId", "quotePrefix", "pivotButton", "applyNumberFormat", "applyFont",
        "applyFill", "applyBorder", "applyAlignment", "applyProtection",
    ]
    static let alignmentAttributes: Set<String> = [
        "horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent", "justifyLastLine",
        "shrinkToFit", "readingOrder",
    ]
    static let protectionAttributes: Set<String> = ["locked", "hidden"]

    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
}

private final class StylePass: XMLTagHandler {
    private enum List { case samples, names, formats }

    private static let revision = "http://schemas.microsoft.com/office/spreadsheetml/2014/revision"

    private var scan = StyleSheetScan()
    private var list: List?
    private var seen: Set<List> = []
    private var inStyle = false
    private var inSample = false
    private var hasStyleSheet = false
    private var text = StyleItemText()
    private var dxfUses: DxfUses? = DxfUses()
    private var opening: StyleOpeningCheck? = StyleOpeningCheck(StyleNames.vocabulary)
    /// Tags of samples by their bytes: whether all their attributes are known. Thousands are written alike.
    private var checkedTags: [[UInt8]: Bool] = [:]

    private let styleSheet = StyleNames.vocabulary.id(of: StyleNames.styleSheet)
    private let sampleList = StyleNames.vocabulary.id(of: StyleNames.sampleList)
    private let nameList = StyleNames.vocabulary.id(of: StyleNames.nameList)
    private let formatList = StyleNames.vocabulary.id(of: StyleNames.formatList)
    private let format = StyleNames.vocabulary.id(of: StyleNames.format)
    private let style = StyleNames.vocabulary.id(of: StyleNames.style)
    private let alignment = StyleNames.vocabulary.id(of: StyleNames.alignment)
    private let protection = StyleNames.vocabulary.id(of: StyleNames.protection)
    private let sampleNumber = StyleNames.vocabulary.id(of: StyleNames.sampleNumber)

    func refuse(_ reason: StyleRefusal) {
        if scan.refusal == nil { scan.refusal = reason }
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let depth = element.depth
        let name = element.name
        noteAttributes(element, tag, window)
        opening?.start(element)
        if inStyle || inSample, !text.pass(tag.range, window) { extendItem() }
        if depth == 0 {
            hasStyleSheet = name != nil && name == styleSheet
            if !hasStyleSheet { refuse(.unexpectedMarkup) }
            return .proceed
        }
        if depth == 1 {
            list = nil
            if name != nil {
                if name == sampleList { list = .samples }
                if name == nameList { list = .names }
                if name == formatList { list = .formats }
            }
            if let list, !seen.insert(list).inserted { refuse(.unexpectedMarkup) }
            if name != nil, name == format || name == style { refuse(.unexpectedMarkup) }
            return .proceed
        }
        if depth == 2, let list {
            guard name != nil, name == (list == .names ? style : format) else {
                refuse(.unexpectedMarkup)
                return .proceed
            }
            switch list {
            case .samples:
                if let sampleNumber, element.hasAttribute(sampleNumber) { refuse(.unexpectedMarkup) }
                inSample = true
                scan.sampleCount += 1
                checkSample(element, tag, window, StyleNames.sampleAttributes)
            case .formats:
                let written = number(element, tag, window)
                if written == nil { scan.formatsWithoutSample += 1 }
                scan.formatSamples.append(UInt32(clamping: written ?? 0))
            case .names:
                inStyle = true
                scan.styles.append(entry(of: element, sample: number(element, tag, window) ?? 0))
            }
            if max(scan.sampleCount, scan.formatSamples.count, scan.styles.count) > StyleSheetScan.maxElements {
                refuse(.limitExceeded)
                return .stop
            }
            if inStyle || inSample { text.open(at: tag.end, window) }
            return .proceed
        }
        if name != nil, name == format || name == style { refuse(.unexpectedMarkup) }
        if inStyle { extendStyle() }
        if inSample {
            if depth == 3, name != nil, name == alignment {
                checkSample(element, tag, window, StyleNames.alignmentAttributes)
            } else if depth == 3, name != nil, name == protection {
                checkSample(element, tag, window, StyleNames.protectionAttributes)
            } else {
                extendSample()
            }
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if inStyle || inSample {
            if !text.pass(element.contentEnd..<element.end, window) { extendItem() }
            if element.depth == 2 {
                text.close(window)
                (inStyle, inSample) = (false, false)
            }
        }
        if element.depth == 1 { list = nil }
        opening?.end(depth: element.depth)
        return .proceed
    }

    /// What is only good for a part read to its end.
    func forgetUnread() {
        dxfUses = nil
        opening = nil
    }

    func finish() -> StyleSheetScan {
        scan.dxfUses = dxfUses
        scan.opening = opening?.finish()
        if hasStyleSheet, scan.sampleCount == 0 || scan.styles.isEmpty { refuse(.noStyleSheet) }
        scan.prepareSearch()
        let samples = scan.sampleCount
        if scan.formatSamples.contains(where: { Int($0) >= samples })
            || scan.styles.contains(where: { $0.sample >= samples })
        {
            refuse(.invalidReference)
        }
        return scan
    }

    private func extendItem() {
        if inStyle { extendStyle() }
        if inSample { extendSample() }
    }

    private func extendStyle() {
        if !scan.styles.isEmpty { scan.styles[scan.styles.count - 1].hasExtension = true }
    }

    private func checkSample(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow, _ known: Set<String>
    ) {
        guard element.attributeCount > 0, let bytes = window.bytes(tag.range) else { return }
        // the name of the element is in the bytes, and `known` goes with it
        if let isKnown = checkedTags[bytes] {
            if !isKnown { extendSample() }
            return
        }
        var isKnown = true
        element.forEachNamedAttribute { local, uri, _ in
            if uri != nil || !known.contains(local) { isKnown = false }
        }
        if checkedTags.count < 1 << 12 { checkedTags[bytes] = isKnown }
        if !isKnown { extendSample() }
    }

    private func extendSample() {
        scan.extendedSamples.insert(scan.sampleCount - 1)
    }

    /// `xfId` as the file spells it: one to ten digits and nothing else. nil when it is not written; a number past
    /// every list when it cannot be taken.
    private func number(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> Int? {
        guard let sampleNumber, element.hasAttribute(sampleNumber) else { return nil }
        guard let span = window.attribute(sampleNumber, of: element, tag), let bytes = window.bytes(span.value),
            (1...10).contains(bytes.count), bytes.allSatisfy({ (0x30...0x39).contains($0) }),
            let value = Int(String(decoding: bytes, as: UTF8.self))
        else {
            refuse(.invalidReference)
            return Int(UInt32.max)
        }
        return value
    }

    private func entry(of element: borrowing XMLStartElement, sample: Int) -> StyleEntry {
        var entry = StyleEntry(sample: sample)
        var hasName = false
        element.forEachNamedAttribute { local, uri, value in
            switch (uri, local) {
            case (nil, "name"):
                entry.name = value
                hasName = true
            case (nil, "builtinId"):
                entry.isBuiltin = true
                entry.isNormal = value == "0"
            case (nil, "hidden"): entry.isHidden = XMLValues.boolean(value) != false
            case (nil, "xfId"), (nil, "customBuiltin"), (nil, "iLevel"): break
            case (Self.revision, "uid"):
                if let guid = StyleGUID(braced: value) { entry.guid = guid } else { entry.hasExtension = true }
            default: entry.hasExtension = true
            }
        }
        if !hasName { refuse(.unexpectedMarkup) }
        return entry
    }

    /// An attribute that names a style or a differential format. The bytes tell the few tags that may have one: a
    /// name is written there as it is.
    private func noteAttributes(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) {
        guard element.attributeCount > 0 else { return }
        let signs = window.withBytes(tag.range) { bytes in
            // behind the name of the element, `cellStyle` itself
            let name = bytes.firstIndex { $0 <= 0x20 } ?? bytes.count
            let attributes = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(bytes)[name...])
            var mayNameStyle = false
            AnchoredWord.style.forEach(in: attributes, from: 0) {
                mayNameStyle = StyleNamePlace.attribute(at: $0, in: attributes, isCut: false) != .no
                return !mayNameStyle
            }
            return (mayNameStyle, AnchoredWord.dxfID.isIn(attributes))
        }
        guard let signs else { return }
        if signs.0 {
            element.forEachNamedAttribute { local, _, value in
                if StyleNamePlace.isAttribute(local) { scan.mentioned.formUnion(StyleNameForms.of(value)) }
            }
        }
        if signs.1 { dxfUses?.add(element, root: .styles, in: StyleNames.vocabulary) }
    }
}
