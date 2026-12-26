import XLPackage

/// Both versions of one part, and where they differ. Digests only: the bytes come from `forEachChange`.
struct PartPair: Sendable {
    let part: PartName
    let source: PartStretches
    let copy: PartStretches
    /// In the order of both versions. Every stretch without an equal is in exactly one of them.
    let changes: [StretchChange]
    let limits: PairWalk.Limits

    init(
        part: PartName, source: PartStretches, copy: PartStretches, limits: PairWalk.Limits, hint: MatchHint? = nil
    ) throws(PairWalkError) {
        self.part = part
        self.source = source
        self.copy = copy
        self.limits = limits
        do throws(PairWalkError.Reason) {
            changes = try StretchMatch.changes(source, copy, limit: limits.changes, hint: hint)
        } catch {
            throw PairWalkError(reason: error, side: nil)
        }
    }

    /// The same two versions with a longer account of the difference: `changes` cover those of `other`.
    init(_ other: PartPair, changes: [StretchChange]) {
        (part, source, copy, limits) = (other.part, other.source, other.copy, other.limits)
        self.changes = changes
    }

    /// The characters are written in another way: then every byte may differ, and the stretches still be equal.
    var isEncodingChanged: Bool { source.encoding != copy.encoding }
    var isSame: Bool { changes.isEmpty && !isEncodingChanged }
}

/// An element among its siblings.
struct ElementStep: Sendable, Hashable {
    /// As the part writes it, with the prefix.
    let name: String
    /// Among the siblings of the same written name, from 0.
    let ordinal: Int
    /// Among all sibling elements, from 0.
    let position: Int
}

/// One stretch with its bytes. In UTF-8 whatever the part is in.
struct StretchContent: Sendable {
    let kind: PartStretches.Kind
    /// Of `.row`.
    let row: Int?
    /// The element of the first level it is or stands in; nil: outside of all of them.
    let section: ElementStep?
    /// The element of the second level it is.
    let item: ElementStep?
    /// Of the first byte; for a part in UTF-16 an offset in its text as UTF-8.
    let offset: Int64
    let bytes: [UInt8]
    /// The stretches of the start tags it stands in: they declare the prefixes of `bytes`. Its own is not repeated.
    let rootTag: [UInt8]
    let sectionTag: [UInt8]
}

/// One place where the versions differ. One stretch on each side: it was changed. None on one side: put in or gone.
/// More than one on some side: which became which is not certain.
struct ChangedStretches: Sendable {
    let index: Int  // in `changes`
    let source: [StretchContent]
    let copy: [StretchContent]
}

extension PartPair {
    /// Reads both versions once more, side by side, and hands out the bytes of every change in turn. Memory: one change
    /// and the start tags around it, however many there are. The bytes are those the digests were made of.
    func forEachChange(
        in books: PairedBooks, _ body: (ChangedStretches) throws(PairWalkError) -> Void
    ) throws(PairWalkError) {
        guard !changes.isEmpty else { return }
        let old = try StretchReader(part, .source, source, books)
        let new = try StretchReader(part, .copy, copy, books)
        for (index, change) in changes.enumerated() {
            if Task.isCancelled { throw PairWalkError(reason: .cancelled, side: nil) }
            let sizes = Self.size(change.source, source) + Self.size(change.copy, copy)
            guard sizes <= Int64(2 * limits.bytes) else { throw PairWalkError(reason: .tooLong, side: nil) }
            try body(
                ChangedStretches(index: index, source: try old.take(change.source), copy: try new.take(change.copy)))
        }
    }

    private static func size(_ range: Range<Int>, _ part: PartStretches) -> Int64 {
        guard let last = range.last else { return 0 }
        return part.stretches[last].end - part.start(of: range.lowerBound)
    }
}

/// The text of one version, stretch by stretch.
final class StretchReader {
    /// Numbers the children of one element.
    private struct Counter {
        private var all = 0
        private var named: [Int: Int] = [:]

        mutating func next(_ name: Int) -> (ordinal: Int, position: Int) {
            defer {
                named[name, default: 0] += 1
                all += 1
            }
            return (named[name, default: 0], all)
        }
    }

    private let source: XMLUTF8View
    private let side: PairSide
    private let part: PartStretches
    private var next = 0  // the first stretch not passed yet
    private var buffer = [UInt8](repeating: 0, count: 64 << 10)
    private var filled = 0
    private var used = 0

    private var sections = Counter()
    private var items = Counter()
    private var section: ElementStep?
    private var rootTag: [UInt8] = []
    private var sectionTag: [UInt8] = []

    convenience init(
        _ name: PartName, _ side: PairSide, _ part: PartStretches, _ books: PairedBooks
    ) throws(PairWalkError) {
        do throws(PartReadError) {
            self.init(try books.package(side).stream(name), side, part)
        } catch {
            throw PairWalkError(reason: .unreadable(error), side: side)
        }
    }

    init(_ source: any ByteSource, _ side: PairSide, _ part: PartStretches) {
        self.source = XMLUTF8View(source)
        self.side = side
        self.part = part
    }

    func take(_ range: Range<Int>) throws(PairWalkError) -> [StretchContent] {
        while next < range.lowerBound { _ = try advance(isWanted: false) }
        var contents: [StretchContent] = []
        while next < range.upperBound {
            if let content = try advance(isWanted: true) { contents.append(content) }
        }
        return contents
    }

    /// Passes one stretch. The elements are counted and the start tags kept, wanted or not.
    private func advance(isWanted: Bool) throws(PairWalkError) -> StretchContent? {
        let index = next
        next += 1
        let stretch = part.stretches[index]
        let start = part.start(of: index)
        let length = Int(stretch.end - start)
        let opens = stretch.kind == .root || stretch.kind == .sectionStart
        let bytes = try read(length, keeps: isWanted || opens)
        if isWanted || opens, bytes.withUnsafeBytes(StretchDigest.of) != stretch.digest {
            throw PairWalkError(reason: .changedWhileRead, side: side)
        }

        let inside = (root: rootTag, section: sectionTag)
        var item: ElementStep?
        switch stretch.kind {
        case .root: rootTag = bytes
        case .sectionStart, .section:
            section = step(stretch.detail, &sections)
            items = Counter()
            if stretch.kind == .sectionStart { sectionTag = bytes }
        case .item, .row:
            let name = stretch.kind == .row ? part.rowName : stretch.detail
            if isWanted { item = step(name, &items) } else { _ = items.next(name) }
        case .prolog, .sectionEnd, .rootEnd, .epilogue: break
        }
        defer {
            if stretch.kind == .section || stretch.kind == .sectionEnd {
                section = nil
                sectionTag = []
            }
        }
        guard isWanted else { return nil }
        return StretchContent(
            kind: stretch.kind, row: stretch.kind == .row ? stretch.detail : nil, section: section, item: item,
            offset: start, bytes: bytes, rootTag: inside.root, sectionTag: inside.section)
    }

    private func step(_ name: Int, _ counter: inout Counter) -> ElementStep {
        let (ordinal, position) = counter.next(name)
        return ElementStep(
            name: String(decoding: part.names[name], as: UTF8.self), ordinal: ordinal, position: position)
    }

    private func read(_ length: Int, keeps: Bool) throws(PairWalkError) -> [UInt8] {
        var bytes: [UInt8] = []
        if keeps { bytes.reserveCapacity(length) }
        var left = length
        while left > 0 {
            if used == filled {
                if Task.isCancelled { throw PairWalkError(reason: .cancelled, side: nil) }
                do throws(PartReadError) {
                    filled = try source.fill(&buffer)
                } catch {
                    throw PairWalkError(reason: .unreadable(error), side: side)
                }
                used = 0
                guard filled > 0 else { throw PairWalkError(reason: .changedWhileRead, side: side) }
            }
            let count = min(left, filled - used)
            if keeps { bytes += buffer[used..<(used + count)] }
            used += count
            left -= count
        }
        return bytes
    }
}

@available(*, unavailable)
extension StretchReader: Sendable {}
