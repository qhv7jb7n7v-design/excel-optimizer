import Crypto
import XLPackage

/// One version of an XML part cut into stretches, as digests (design_content-changes, section 4, step 2). The stretches
/// follow each other without a gap from the first byte of the part to the last: what stands between two tags, before
/// the root or after it belongs to one of them. So two versions differ exactly where their stretches do.
///
/// Every row of a sheet, or any other element of the second level, is one stretch; so are the start tag and the end tag
/// of what it stands in. The bytes before a tag go with the tag.
struct PartStretches: Sendable {
    enum Kind: UInt8, Sendable {
        /// Everything before the "<" of the root: declaration, comments, white space, a byte order mark of UTF-8.
        case prolog
        /// The start tag of the root; the whole root, if it is `<a/>`.
        case root
        /// The start tag of an element of the first level, whose children are stretches of their own.
        case sectionStart
        /// A whole element of the first level: `<a/>`, or one of a long list (`isListItem`).
        case section
        /// A whole element of the second level.
        case item
        /// The same, a `<row>` with a valid `r`. All of them have the same prefix.
        case row
        case sectionEnd, rootEnd
        /// Everything after the root.
        case epilogue
    }

    /// 24 bytes: a sheet has up to a million of them.
    struct Stretch: Sendable {
        /// Half of a SHA-256.
        fileprivate(set) var digest: (UInt64, UInt64)
        private let packed: UInt64

        private static let detailBits: UInt64 = 21
        static let maxDetail = 1 << 21 - 1

        /// `end` is below 2^39: a part has at most 4 GiB, and UTF-16 grows by half on its way to UTF-8.
        fileprivate init(_ kind: Kind, detail: Int, end: Int64, digest: (UInt64, UInt64)) {
            self.digest = digest
            packed = UInt64(end) << (Self.detailBits + 4) | UInt64(detail) << 4 | UInt64(kind.rawValue)
        }

        var kind: Kind { Kind(rawValue: UInt8(packed & 0xF)) ?? .epilogue }
        /// The number of a row; for any other element the index of its name in `names`.
        var detail: Int { Int(packed >> 4 & (1 << Self.detailBits - 1)) }
        /// After the last byte.
        var end: Int64 { Int64(packed >> (Self.detailBits + 4)) }

        func hasBytes(of other: Stretch) -> Bool { digest == other.digest }
    }

    /// How the part writes its characters. Everything else here is about its text in UTF-8, without the byte order mark
    /// of UTF-16: two versions with the same stretches and the same encoding have the same bytes.
    let encoding: XMLByteEncoding
    let stretches: [Stretch]
    /// The names of the elements as they are written, with the prefix. The first one is of whatever has no name.
    let names: [[UInt8]]
    /// Of the rows: `detail` of a `.row` is its number.
    let rowName: Int

    func start(of index: Int) -> Int64 { index == 0 ? 0 : stretches[index - 1].end }

    /// More stretches than this are refused: 96 MB.
    static let maxStretches = 4_000_000

    /// Elements of the first level that come by the million and are small: one stretch each and not one for every child.
    /// Only the size of the stretches depends on it. `si` of the shared strings, `r` of the records of a pivot table.
    fileprivate static func isListItem(_ name: ArraySlice<UInt8>) -> Bool {
        name.elementsEqual("si".utf8) || name.elementsEqual("r".utf8)
    }

    /// Reads the part once. Memory: the stretches, and the bytes of the longest one (at most `longest`).
    static func read(
        _ source: any ByteSource, limits: ReadLimits, longest: Int, most: Int = maxStretches
    ) throws(PairWalkError.Reason) -> PartStretches {
        let view = XMLUTF8View(source)
        let tap = StretchTap(view, limit: longest + 4 * limits.xmlChunkBytes)
        let handler = StretchHandler(tap, most: most)
        do throws(SpliceError) {
            // `stoppedEarly` is only the handler's own refusal
            _ = try XMLTagWalk.run(
                handler, over: DeclarationMask(tap, view), vocabulary: StretchHandler.vocabulary, limits: limits)
        } catch {
            if error == .cancelled || Task.isCancelled { throw .cancelled }
            if tap.isOverLimit || handler.isOverLimit { throw .tooLong }
            if case .read(let cause) = error { throw .unreadable(cause) }
            throw .unreadable(nil)
        }
        if handler.isOverLimit { throw .tooLong }
        guard handler.finish(), let encoding = view.encoding else { throw .unreadable(nil) }
        return PartStretches(
            encoding: encoding, stretches: handler.stretches, names: handler.names, rowName: handler.rowName ?? 0)
    }
}

/// Keeps the bytes the parser has got until their stretch ends.
private final class StretchTap: ByteSource {
    private let source: any ByteSource
    private let limit: Int
    private var bytes: [UInt8] = []
    private var first = 0  // of `bytes`, not in a stretch yet
    /// The offset of that byte in the part.
    private(set) var taken: Int64 = 0
    private(set) var isOverLimit = false

    init(_ source: any ByteSource, limit: Int) {
        self.source = source
        self.limit = limit
    }

    var total: Int64 { taken + Int64(bytes.count - first) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        guard count > 0 else { return 0 }
        if first == bytes.count { bytes.removeAll(keepingCapacity: true) } else { bytes.removeFirst(first) }
        first = 0
        guard bytes.count + count <= limit else {
            isOverLimit = true
            throw .limitExceeded(.text)
        }
        bytes.append(contentsOf: buffer[..<count])
        return count
    }

    /// The digest of the bytes from the last call up to `end`; nil: there are none, or they have not been read.
    func digest(upTo end: Int64) -> (UInt64, UInt64)? {
        guard end > taken, end <= total else { return nil }
        let count = Int(end - taken)
        let digest = bytes.withUnsafeBytes {
            StretchDigest.of(UnsafeRawBufferPointer(rebasing: $0[first..<(first + count)]))
        }
        first += count
        taken = end
        return digest
    }
}

enum StretchDigest {
    static func of(_ bytes: UnsafeRawBufferPointer) -> (UInt64, UInt64) {
        SHA256.hash(data: bytes).withUnsafeBytes {
            ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        }
    }
}

/// The part as the parser gets it. libxml2 reads UTF-8 here, so a declaration of UTF-16 would be a lie: it becomes
/// spaces, and every offset stays. The digests are of the bytes before that.
private final class DeclarationMask: ByteSource {
    private static let limit = 4 << 10
    private let source: any ByteSource
    private let view: XMLUTF8View
    private var head: [UInt8] = []
    private var given = 0
    private var isReady = false

    init(_ source: any ByteSource, _ view: XMLUTF8View) {
        self.source = source
        self.view = view
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if !isReady { try prepare() }
        guard given < head.count else { return try source.read(into: buffer) }
        let count = min(buffer.count, head.count - given)
        buffer.copyBytes(from: head[given..<(given + count)])
        given += count
        return count
    }

    private func prepare() throws(PartReadError) {
        isReady = true
        var chunk = [UInt8](repeating: 0, count: Self.limit)
        repeat {
            let count = try source.fill(&chunk)
            if count == 0 { break }
            head += chunk[..<count]
            guard case .utf16 = view.encoding else { return }
        } while head.count < Self.limit && Self.end(in: head) == nil
        guard case .utf16 = view.encoding, let encoding = view.encoding else { return }
        let end = head.starts(with: "<?xml".utf8) ? Self.end(in: head) : nil
        guard encoding.accepts(declaration: end.map { Array(head[2..<$0]) }) else {
            throw .xml(line: 0, column: 0, offset: 0)
        }
        guard let end, let name = Self.position(of: Array("encoding".utf8), in: head[..<end]) else { return }
        guard let opening = head[name..<end].firstIndex(where: { $0 == 0x22 || $0 == 0x27 }),
            let closing = head[(opening + 1)..<end].firstIndex(of: head[opening])
        else { return }
        for index in name...closing { head[index] = 0x20 }
    }

    /// The "?" of the first "?>".
    private static func end(in bytes: [UInt8]) -> Int? { position(of: [0x3F, 0x3E], in: bytes[...]) }

    private static func position(of word: [UInt8], in bytes: ArraySlice<UInt8>) -> Int? {
        guard bytes.count >= word.count else { return nil }
        return (bytes.startIndex...(bytes.endIndex - word.count)).first { bytes[$0...].starts(with: word) }
    }
}

private final class StretchHandler: XMLTagHandler {
    private static let number = XMLName(nil, "r")
    static let vocabulary = XMLVocabulary([number])
    /// More different names than any part has.
    private static let maxNames = 1 << 16

    private let tap: StretchTap
    private let most: Int
    private let numberID = vocabulary.id(of: number)
    private(set) var stretches: [PartStretches.Stretch] = []
    private(set) var names: [[UInt8]] = [[]]
    private var indices: [[UInt8]: Int] = [[]: 0]
    private(set) var isOverLimit = false
    private var isCut = true  // no cut has failed

    private var root = 0
    private var section = 0
    private var isSectionWhole = false
    private var item = 0
    private(set) var rowName: Int?
    private var row: Int?

    init(_ tap: StretchTap, most: Int) {
        self.tap = tap
        self.most = most
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch element.depth {
        case 0:
            if tag.start > 0 { cut(.prolog, 0, tag.start) }
            root = index(of: tag, window, like: root)
            cut(.root, root, tag.end)
        case 1:
            section = index(of: tag, window, like: section)
            isSectionWhole = tag.kind == .empty || PartStretches.isListItem(Self.local(names[section]))
            if isSectionWhole { return directive(.skipChildren) }
            cut(.sectionStart, section, tag.end)
        default:
            item = index(of: tag, window, like: item)
            row = nil
            if rowName == nil, Self.local(names[item]).elementsEqual("row".utf8) { rowName = item }
            if item == rowName, let numberID, case .value(let number) = element.integer(numberID),
                number <= XMLCellAddress.maxRow
            {
                row = number
            }
            return directive(.skipChildren)
        }
        return directive(.proceed)
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch element.depth {
        // an empty root ends with its start tag, and there is nothing left to cut
        case 0: if element.end > tap.taken { cut(.rootEnd, root, element.end) }
        case 1: cut(isSectionWhole ? .section : .sectionEnd, section, element.end)
        default: cut(row == nil ? .item : .row, row ?? item, element.end)
        }
        return directive(.proceed)
    }

    /// What is left after the root. False: some bytes are in no stretch.
    func finish() -> Bool {
        if tap.total > tap.taken { cut(.epilogue, 0, tap.total) }
        return isCut && tap.taken == tap.total && !stretches.isEmpty
    }

    private func cut(_ kind: PartStretches.Kind, _ detail: Int, _ end: Int64) {
        guard let digest = tap.digest(upTo: end) else {
            isCut = false
            return
        }
        guard stretches.count < most else {
            isOverLimit = true
            return
        }
        stretches.append(PartStretches.Stretch(kind, detail: detail, end: end, digest: digest))
    }

    private func directive(_ wanted: XMLDirective) -> XMLDirective { isCut && !isOverLimit ? wanted : .stop }

    /// The name of the tag is mostly that of the tag before.
    private func index(of tag: XMLTagSpan, _ window: XMLTagWindow, like last: Int) -> Int {
        let known = names[last]
        let (isLast, name) =
            window.withBytes(tag.range) { bytes -> (Bool, [UInt8]) in
                let name = bytes.dropFirst().prefix { !Self.endsName($0) }
                return name.elementsEqual(known) ? (true, []) : (false, Array(name))
            } ?? (true, [])
        if isLast { return last }
        if let index = indices[name] { return index }
        guard names.count < Self.maxNames else {
            isOverLimit = true
            return 0
        }
        names.append(name)
        indices[name] = names.count - 1
        return names.count - 1
    }

    private static func endsName(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x2F || byte == 0x3E
    }

    private static func local(_ name: [UInt8]) -> ArraySlice<UInt8> {
        name.firstIndex(of: 0x3A).map { name[($0 + 1)...] } ?? name[...]
    }
}

@available(*, unavailable)
extension StretchTap: Sendable {}
@available(*, unavailable)
extension DeclarationMask: Sendable {}
@available(*, unavailable)
extension StretchHandler: Sendable {}
