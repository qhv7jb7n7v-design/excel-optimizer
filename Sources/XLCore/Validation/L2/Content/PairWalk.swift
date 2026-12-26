import Crypto
import XLPackage

/// The first half of the check of a repair (design_content-changes, section 4, steps 1 to 3; ADR-0015, item 4): where
/// the bytes of the copy are not those of the source. It knows neither the plan nor what a change means, and it uses
/// no code of the modules, the planner or the cutter: a place they got wrong or did not mention is found here.
///
/// 1. `PairedBooks.differences()`: every entry of both archives whose name or bytes differ. An entry that is not in
///    the list is proven the same.
/// 2. `PairWalk.compare`: one XML part as stretches (`PartStretches`), and which of them have no equal.
/// 3. `PartPair.forEachChange`: the bytes of those, one change at a time.
///
/// What is not told apart ends in an error, never in a shorter list.
struct PairWalkError: Error, Sendable, Equatable {
    enum Reason: Error, Sendable, Equatable {
        case cancelled
        /// Not XML, an encoding we do not read, a damaged entry. nil: the two readers of the XML disagree.
        case unreadable(PartReadError?)
        /// A stretch or a change longer than `PairWalk.Limits`, or too many stretches.
        case tooLong
        /// No sure correspondence of the two versions: more than `PairWalk.Limits.changes` insertions and removals.
        case tooManyChanges
        /// The second reading of a part gave other bytes than the first.
        case changedWhileRead
    }

    let reason: Reason
    /// The version it was found in; nil: both or none.
    let side: PairSide?
}

enum PairSide: Sendable, Hashable { case source, copy }

/// Both archives. The copy is the open file that L1 read and that the commit renames.
struct PairedBooks: Sendable {
    let source: L2Package
    let copy: L2Package
    private let sourceFile: ReadOnlyFile
    private let copyFile: ReadOnlyFile
    let limits: ReadLimits

    init(source: ZipPackage, copy: ReadOnlyFile, limits: ReadLimits) throws(ZipStructureError) {
        let index = try ZipArchiveReader.read(copy, limits: limits)
        let written = L2Package.written(index, from: source.index)
        self.source = L2Package(source.file, source.index, limits: limits, written: written, isCopy: false)
        self.copy = L2Package(copy, index, limits: limits, written: written, isCopy: true)
        sourceFile = source.file
        copyFile = copy
        self.limits = limits
    }

    func package(_ side: PairSide) -> L2Package { side == .source ? source : copy }
}

/// One entry of the archives that is not the same in both.
struct EntryDifference: Sendable, Equatable {
    enum Content: Sendable, Equatable {
        case same
        case different
        case onlyInSource, onlyInCopy
    }

    /// The names as the archives write them; nil: there is no such entry. They differ if only the case of a letter or
    /// the kind of the slash does.
    let sourceName: String?
    let copyName: String?
    /// nil: a folder.
    let part: PartName?
    /// Whatever the names are.
    let content: Content
}

extension PairedBooks {
    /// Every entry of both archives, folders too, by no other sign than its name and its bytes. In the order of the
    /// source, then those only the copy has. Checksums prove nothing here: L1 has checked them.
    func differences() throws(PairWalkError) -> [EntryDifference] {
        let old = source.index
        let new = copy.index
        var byName: [[UInt8]: Int] = [:]  // no two entries of one archive have the same key: the reader refuses them
        for position in new.entries.indices { byName[Self.key(new, position)] = position }
        var pairs: [(old: Int, new: Int?)] = []
        for position in old.entries.indices {
            pairs.append((position, byName.removeValue(forKey: Self.key(old, position))))
        }
        let equal = try packedEqual(pairs.compactMap { pair in pair.new.map { (pair.old, $0) } })

        var found: [EntryDifference] = []
        for pair in pairs {
            let entry = old.entries[pair.old]
            guard let position = pair.new else {
                found.append(
                    EntryDifference(
                        sourceName: entry.entryName, copyName: nil, part: entry.part, content: .onlyInSource))
                continue
            }
            let other = new.entries[position]
            var content = EntryDifference.Content.same
            if !equal.contains(pair.old) {
                content = .different
                // a folder has no bytes of its own, and one that has is not unpacked
                if entry.uncompressedSize == other.uncompressedSize, let part = entry.part, let copyPart = other.part,
                    try unpackedDigest(part, .source) == unpackedDigest(copyPart, .copy)
                {
                    content = .same
                }
            }
            // bytes: Swift takes "é" and "e\u{301}" for one string
            let isRenamed =
                old.raw.entries[pair.old].central.name != new.raw.entries[position].central.name
                || !entry.entryName.utf8.elementsEqual(other.entryName.utf8)
            if content != .same || isRenamed {
                found.append(
                    EntryDifference(
                        sourceName: entry.entryName, copyName: other.entryName, part: entry.part, content: content))
            }
        }
        for position in byName.values.sorted() {
            let entry = new.entries[position]
            found.append(
                EntryDifference(sourceName: nil, copyName: entry.entryName, part: entry.part, content: .onlyInCopy))
        }
        return found
    }

    /// Two folders may have the same name; then the second one is told apart by its position.
    private static func key(_ index: PackageIndex, _ position: Int) -> [UInt8] {
        let entry = index.entries[position]
        if let part = entry.part { return Array(part.asciiLowercased.utf8) }
        let name = index.raw.entries[position].central.name
        let before = index.entries[..<position].indices.count {
            index.entries[$0].part == nil && index.raw.entries[$0].central.name == name
        }
        return Array("folder \(before) ".utf8) + name
    }

    /// The pairs whose bytes in the archive are the same and packed by the same method; the positions in the source.
    private func packedEqual(_ pairs: [(old: Int, new: Int)]) throws(PairWalkError) -> Set<Int> {
        var ranges: (old: [Range<UInt64>], new: [Range<UInt64>], positions: [Int]) = ([], [], [])
        for pair in pairs {
            let old = source.index.raw.entries[pair.old]
            let new = copy.index.raw.entries[pair.new]
            guard source.index.entries[pair.old].method == copy.index.entries[pair.new].method,
                old.compressedSize == new.compressedSize, old.uncompressedSize == new.uncompressedSize
            else { continue }
            ranges.old.append(old.dataOffset..<(old.dataOffset + old.compressedSize))
            ranges.new.append(new.dataOffset..<(new.dataOffset + new.compressedSize))
            ranges.positions.append(pair.old)
        }
        let before = try Self.digests(of: sourceFile, ranges.old, side: .source)
        let after = try Self.digests(of: copyFile, ranges.new, side: .copy)
        return Set(ranges.positions.indices.filter { before[$0] == after[$0] }.map { ranges.positions[$0] })
    }

    private struct Cancelled: Error {}

    /// SHA-256 of ranges that do not overlap, in one pass over the file.
    private static func digests(
        of file: ReadOnlyFile, _ ranges: [Range<UInt64>], side: PairSide
    ) throws(PairWalkError) -> [SHA256Digest] {
        let order = ranges.indices.sorted { ranges[$0].lowerBound < ranges[$1].lowerBound }
        var hashers = [SHA256](repeating: SHA256(), count: ranges.count)
        var first = 0  // in `order`: the first range not yet passed
        var offset: UInt64 = 0
        do {
            try file.forEachChunk { chunk in
                if Task.isCancelled { throw Cancelled() }
                let end = offset + UInt64(chunk.count)
                var next = first
                while next < order.count, ranges[order[next]].lowerBound < end {
                    let range = ranges[order[next]]
                    let (lower, upper) = (max(range.lowerBound, offset), min(range.upperBound, end))
                    if lower < upper {
                        hashers[order[next]].update(
                            bufferPointer: UnsafeRawBufferPointer(
                                rebasing: chunk[Int(lower - offset)..<Int(upper - offset)]))
                    }
                    next += 1
                }
                while first < order.count, ranges[order[first]].upperBound <= end { first += 1 }
                offset = end
            }
        } catch is Cancelled {
            throw PairWalkError(reason: .cancelled, side: nil)
        } catch {
            throw PairWalkError(reason: .unreadable(nil), side: side)
        }
        guard ranges.allSatisfy({ $0.upperBound <= offset }) else {
            throw PairWalkError(reason: .unreadable(nil), side: side)
        }
        return hashers.map { $0.finalize() }
    }

    private func unpackedDigest(_ part: PartName, _ side: PairSide) throws(PairWalkError) -> SHA256Digest {
        do throws(PartReadError) {
            let stream = try package(side).stream(part)
            var hasher = SHA256()
            var buffer = [UInt8](repeating: 0, count: 256 << 10)
            while !Task.isCancelled {
                let count = try stream.fill(&buffer)
                if count == 0 { return hasher.finalize() }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            }
        } catch {
            throw PairWalkError(reason: .unreadable(error), side: side)
        }
        throw PairWalkError(reason: .cancelled, side: nil)
    }
}

extension ByteSource {
    /// Reads into the start of `buffer`; 0 at the end.
    func fill(_ buffer: inout [UInt8]) throws(PartReadError) -> Int {
        var outcome: Result<Int, PartReadError> = .success(0)
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try read(into: bytes))
            } catch {
                outcome = .failure(error)
            }
        }
        return try outcome.get()
    }
}

enum PairWalk {
    struct Limits: Sendable {
        /// Insertions and removals of stretches in one list that are found without a hint; rows with numbers have no
        /// limit.
        var changes = 1_000
        /// Bytes of one stretch, and of both sides of one change.
        var bytes = 32 << 20
        var stretches = PartStretches.maxStretches
    }

    /// Both versions of one part. Reads each once, the two at the same time.
    static func compare(
        _ part: PartName, in books: PairedBooks, _ limits: Limits = Limits(), hint: MatchHint? = nil
    ) async throws(PairWalkError) -> PartPair {
        @Sendable func read(_ side: PairSide) -> Result<PartStretches, PairWalkError> {
            do throws(PairWalkError.Reason) {
                let source: PartStream
                do throws(PartReadError) {
                    source = try books.package(side).stream(part)
                } catch {
                    throw .unreadable(error)
                }
                return .success(
                    try PartStretches.read(
                        source, limits: books.limits, longest: limits.bytes, most: limits.stretches))
            } catch {
                return .failure(PairWalkError(reason: error, side: error == .cancelled ? nil : side))
            }
        }
        async let old = read(.source)
        async let new = read(.copy)
        let (source, copy) = await (old, new)
        return try PartPair(part: part, source: try source.get(), copy: try copy.get(), limits: limits, hint: hint)
    }
}
