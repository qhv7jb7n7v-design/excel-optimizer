public enum CFBDefect: String, Sendable, Codable {
    case sectorShift, fatBeyondFile, sectorBeyondFile, chainLoop, directoryTruncated, directoryTree, outOfBounds
}

public enum CompoundFileError: Error, Sendable, Equatable {
    case corrupted(CFBDefect)
    case io(errno: Int32)
}

/// An OLE compound file ([MS-CFB]). F-01 reads the root storage and the start of a stream; the macros need every
/// storage and whole streams (`allStreams`, `contents`).
/// Every sector number and chain length is checked; nothing is allocated from a length the file declares.
public struct CompoundFile: Sendable {
    private static let endOfChain: UInt32 = 0xFFFF_FFFE
    private static let lastRegular: UInt32 = 0xFFFF_FFF9
    private static let headerFATEntries = 109
    private static let directoryEntrySize = 128
    private static let miniSectorSize = 64
    private static let noEntry: UInt32 = 0xFFFF_FFFF

    fileprivate struct Stream: Sendable {
        let start: UInt32
        let size: UInt64
    }

    private let file: ReadOnlyFile
    private let sectorSize: Int
    private let sectorCount: Int  // sectors that can exist in a file of this size
    private let fatSectors: [UInt32]
    private let maxStreamBytes: Int64
    private var streams: [String: Stream] = [:]  // the children of the root storage only
    private var root = Stream(start: 0, size: 0)  // holds the mini stream
    private var miniCutoff: UInt64 = 0
    private var miniFATSectors: [UInt32] = []
    private var miniStreamSectors: [UInt32] = []
    private var directoryStart: UInt32 = 0

    /// The streams and storages directly in the root storage, upper-cased per [MS-CFB] §2.6.4 (simple case
    /// mapping). What an embedded object holds in its own storage is not listed.
    public var streamNames: Set<String> { Set(streams.keys) }

    public static func open(
        _ file: ReadOnlyFile, maxStreamBytes: Int64
    ) throws(CompoundFileError) -> CompoundFile {
        guard file.size >= 512 else { throw CompoundFileError.corrupted(.outOfBounds) }
        let header = try read(file, at: 0, count: 512)
        let shift = le16(header, 30)
        guard shift == 9 || shift == 12 else { throw CompoundFileError.corrupted(.sectorShift) }
        let sectorSize = 1 << Int(shift)
        let sectorCount = Int((file.size - 1) / Int64(sectorSize))
        let fatCount = Int(le32(header, 44))
        let difatCount = Int(le32(header, 72))
        guard fatCount <= sectorCount, difatCount <= sectorCount else {
            throw CompoundFileError.corrupted(.fatBeyondFile)
        }

        var fatSectors: [UInt32] = []
        for index in 0..<headerFATEntries where fatSectors.count < fatCount {
            fatSectors.append(le32(header, 76 + index * 4))
        }
        var difatSector = le32(header, 68)
        let perSector = sectorSize / 4
        for _ in 0..<difatCount {
            let bytes = try fullSector(file, difatSector, size: sectorSize, count: sectorCount)
            for index in 0..<(perSector - 1) where fatSectors.count < fatCount {
                fatSectors.append(le32(bytes, index * 4))
            }
            difatSector = le32(bytes, sectorSize - 4)
        }
        for sector in fatSectors {
            try check(sector, size: sectorSize, count: sectorCount, fileSize: file.size)
        }

        var result = CompoundFile(
            file: file, sectorSize: sectorSize, sectorCount: sectorCount, fatSectors: fatSectors,
            maxStreamBytes: maxStreamBytes)
        result.directoryStart = le32(header, 48)
        try result.readRootStorage(try result.directory())
        result.miniCutoff = UInt64(le32(header, 56))
        let miniFATStart = le32(header, 60)
        if miniFATStart <= lastRegular { result.miniFATSectors = try result.existingChain(miniFATStart) }
        if result.root.size > 0 { result.miniStreamSectors = try result.existingChain(result.root.start) }
        return result
    }

    private init(file: ReadOnlyFile, sectorSize: Int, sectorCount: Int, fatSectors: [UInt32], maxStreamBytes: Int64) {
        self.file = file
        self.sectorSize = sectorSize
        self.sectorCount = sectorCount
        self.fatSectors = fatSectors
        self.maxStreamBytes = maxStreamBytes
    }

    /// The first `upTo` bytes of a stream, from the FAT or the mini stream; empty if there is no such stream.
    public func streamPrefix(_ name: String, upTo: Int) throws(CompoundFileError) -> [UInt8] {
        guard let stream = streams[Self.upperCased(name)] else { return [] }
        let wanted = Int(min(stream.size, UInt64(max(min(Int64(upTo), maxStreamBytes), 0))))
        var result: [UInt8] = []
        if stream.size >= miniCutoff {
            for sector in try existingChain(stream.start) {
                if result.count >= wanted { break }
                result += try sectorBytes(sector)
            }
        } else {
            let entries = miniFATSectors.count * (sectorSize / 4)
            var current = stream.start
            var length = 0
            var fat = TableCache()
            while current <= Self.lastRegular {
                guard Int(current) < entries else { throw CompoundFileError.corrupted(.outOfBounds) }
                length += 1
                guard length <= entries else { throw CompoundFileError.corrupted(.chainLoop) }
                if result.count < wanted { result += try miniSector(Int(current)) }
                current = try tableEntry(Int(current), in: miniFATSectors, cache: &fat)
            }
        }
        return Array(result.prefix(wanted))
    }

    // MARK: every storage

    /// A stream and where it lies. The whole path is not kept: storages nested thousands deep would make it long.
    struct Entry: Sendable {
        let name: String  // upper-cased
        let storage: String  // the storage that holds it, upper-cased; "" for the root
        let depth: Int  // 0: in the root storage
        let storageIndex: UInt32  // the directory entry of the storage: two storages may share a name
        fileprivate let stream: Stream
    }

    /// The streams of all storages, in no particular order.
    func allStreams() throws(CompoundFileError) -> [Entry] {
        let directory = try directory()
        let count = directory.count / Self.directoryEntrySize
        guard count > 0 else { throw CompoundFileError.corrupted(.directoryTree) }
        var result: [Entry] = []
        var visited: Set<UInt32> = [0]  // an entry has one place in one tree
        var pending = [(index: Self.le32(directory, 76), storage: "", depth: 0, owner: UInt32(0))]
        while let (index, storage, depth, owner) = pending.popLast() {
            guard index != Self.noEntry else { continue }
            guard index < count, visited.insert(index).inserted else {
                throw CompoundFileError.corrupted(.directoryTree)
            }
            let offset = Int(index) * Self.directoryEntrySize
            pending.append((Self.le32(directory, offset + 68), storage, depth, owner))
            pending.append((Self.le32(directory, offset + 72), storage, depth, owner))
            let type = directory[offset + 66]
            guard Self.le16(directory, offset + 64) >= 2, type == 1 || type == 2 else { continue }
            let name = try Self.name(directory, at: offset)
            if type == 1 {
                pending.append((Self.le32(directory, offset + 76), name, depth + 1, index))
            } else {
                result.append(
                    Entry(
                        name: name, storage: storage, depth: depth, storageIndex: owner,
                        stream: stream(directory, at: offset)))
            }
        }
        return result
    }

    /// The whole stream, or an error if its chain is shorter than its size or comes back to itself. `left` is what
    /// the caller may still read: streams of a sound file never hold more than the file, while a damaged directory
    /// may name one chain many times. Memory is taken as the sectors come, not by the declared size.
    func contents(of entry: Entry, left: inout Int64) throws(CompoundFileError) -> [UInt8] {
        guard let size = Int(exactly: entry.stream.size), Int64(size) <= left else {
            throw CompoundFileError.corrupted(.outOfBounds)
        }
        left -= Int64(size)
        // the only value the format allows (§2.2)
        guard miniCutoff == 4096 else { throw CompoundFileError.corrupted(.outOfBounds) }
        let isMini = entry.stream.size < miniCutoff
        let table = isMini ? miniFATSectors : fatSectors
        let entries = table.count * (sectorSize / 4)
        var result: [UInt8] = []
        var current = entry.stream.start
        var cache = TableCache()
        var visited: Set<UInt32> = []
        while result.count < size {
            guard current <= Self.lastRegular, Int(current) < entries else {
                throw CompoundFileError.corrupted(.outOfBounds)
            }
            guard visited.insert(current).inserted else { throw CompoundFileError.corrupted(.chainLoop) }
            let bytes = isMini ? try miniSector(Int(current)) : try sectorBytes(current)
            // a sector cut short may only be the last one
            guard bytes.count == (isMini ? Self.miniSectorSize : sectorSize) || result.count + bytes.count >= size
            else { throw CompoundFileError.corrupted(.outOfBounds) }
            result += bytes
            if result.count < size { current = try tableEntry(Int(current), in: table, cache: &cache) }
        }
        result.removeSubrange(size...)
        return result
    }

    // MARK: directory

    private func directory() throws(CompoundFileError) -> [UInt8] {
        let chain = try chain(directoryStart, maxBytes: maxStreamBytes)
        var directory: [UInt8] = []
        for sector in chain { directory += try sectorBytes(sector) }
        guard directory.count.isMultiple(of: Self.directoryEntrySize) else {
            throw CompoundFileError.corrupted(.directoryTruncated)
        }
        return directory
    }

    /// Walks the sibling tree under entry 0, the root storage ([MS-CFB] §2.6). Nested storages are not entered.
    private mutating func readRootStorage(_ directory: [UInt8]) throws(CompoundFileError) {
        let count = directory.count / Self.directoryEntrySize
        guard count > 0, directory[66] == 5 else { throw CompoundFileError.corrupted(.directoryTree) }
        root = stream(directory, at: 0)
        var visited: Set<UInt32> = [0]
        var pending = [Self.le32(directory, 76)]
        while let index = pending.popLast() {
            guard index != Self.noEntry else { continue }
            guard index < count, visited.insert(index).inserted else {
                throw CompoundFileError.corrupted(.directoryTree)
            }
            let offset = Int(index) * Self.directoryEntrySize
            pending.append(Self.le32(directory, offset + 68))
            pending.append(Self.le32(directory, offset + 72))
            let nameLength = Int(Self.le16(directory, offset + 64))
            let type = directory[offset + 66]
            guard nameLength >= 2, type == 1 || type == 2 else { continue }
            streams[try Self.name(directory, at: offset)] = stream(directory, at: offset)
        }
    }

    /// Upper-cased; the caller checked that the length is at least 2.
    private static func name(_ directory: [UInt8], at offset: Int) throws(CompoundFileError) -> String {
        let length = Int(le16(directory, offset + 64))
        guard length <= 64 else { throw CompoundFileError.corrupted(.outOfBounds) }
        var units: [UInt16] = []
        for position in stride(from: offset, to: offset + length - 2, by: 2) {
            units.append(le16(directory, position))
        }
        return upperCased(String(decoding: units, as: UTF16.self))
    }

    /// With 512-byte sectors (version 3) only the low half of the size counts: some writers leave the high half
    /// uninitialized ([MS-CFB] §2.6.3, not checked against the text).
    private func stream(_ directory: [UInt8], at offset: Int) -> Stream {
        let high = sectorSize == 512 ? 0 : UInt64(Self.le32(directory, offset + 124)) << 32
        return Stream(
            start: Self.le32(directory, offset + 116), size: UInt64(Self.le32(directory, offset + 120)) | high)
    }

    /// Each code point to upper case where that gives one code point.
    static func upperCased(_ name: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let upper = scalar.properties.uppercaseMapping.unicodeScalars
            if upper.count == 1, let single = upper.first {
                result.append(single)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    // MARK: sectors

    /// The one FAT or mini-FAT sector read last: chains run mostly through neighbouring entries.
    private struct TableCache {
        var sector: UInt32?
        var bytes: [UInt8] = []
    }

    /// Entry `index` of a table stored in `sectors`.
    private func tableEntry(
        _ index: Int, in sectors: [UInt32], cache: inout TableCache
    ) throws(CompoundFileError) -> UInt32 {
        let perSector = sectorSize / 4
        let sector = sectors[index / perSector]
        if cache.sector != sector {
            cache.bytes = try sectorBytes(sector)
            cache.sector = sector
        }
        let offset = index % perSector * 4
        guard offset + 4 <= cache.bytes.count else { throw CompoundFileError.corrupted(.outOfBounds) }
        return Self.le32(cache.bytes, offset)
    }

    private func chain(_ start: UInt32, maxBytes: Int64 = .max) throws(CompoundFileError) -> [UInt32] {
        var result: [UInt32] = []
        var current = start
        var cache = TableCache()
        let entries = fatSectors.count * (sectorSize / 4)
        while current <= Self.lastRegular {
            guard result.count < sectorCount else { throw CompoundFileError.corrupted(.chainLoop) }
            guard Int64(result.count + 1) * Int64(sectorSize) <= maxBytes else {
                throw CompoundFileError.corrupted(.outOfBounds)
            }
            result.append(current)
            current =
                Int(current) < entries
                ? try tableEntry(Int(current), in: fatSectors, cache: &cache) : Self.endOfChain
        }
        return result
    }

    /// A chain whose sectors all lie in the file.
    private func existingChain(_ start: UInt32) throws(CompoundFileError) -> [UInt32] {
        let result = try chain(start)
        guard result.allSatisfy({ Int($0) < sectorCount }) else {
            throw CompoundFileError.corrupted(.sectorBeyondFile)
        }
        return result
    }

    /// The bytes of a sector that are in the file: the last sector may be cut short.
    private func sectorBytes(_ sector: UInt32) throws(CompoundFileError) -> [UInt8] {
        guard Int(sector) < sectorCount else { throw CompoundFileError.corrupted(.sectorBeyondFile) }
        let offset = (Int64(sector) + 1) * Int64(sectorSize)
        return try Self.read(file, at: offset, count: Int(min(Int64(sectorSize), max(file.size - offset, 0))))
    }

    private func miniSector(_ index: Int) throws(CompoundFileError) -> [UInt8] {
        let perSector = sectorSize / Self.miniSectorSize
        let position = index / perSector
        guard position < miniStreamSectors.count else { return [] }
        let bytes = try sectorBytes(miniStreamSectors[position])
        let start = index % perSector * Self.miniSectorSize
        guard start < bytes.count else { return [] }
        return Array(bytes[start..<min(start + Self.miniSectorSize, bytes.count)])
    }

    private static func check(
        _ sector: UInt32, size: Int, count: Int, fileSize: Int64
    ) throws(CompoundFileError) {
        guard Int(sector) < count else { throw CompoundFileError.corrupted(.sectorBeyondFile) }
        guard (Int64(sector) + 2) * Int64(size) <= fileSize else { throw CompoundFileError.corrupted(.outOfBounds) }
    }

    /// A table sector: all of it must be there.
    private static func fullSector(
        _ file: ReadOnlyFile, _ sector: UInt32, size: Int, count: Int
    ) throws(CompoundFileError) -> [UInt8] {
        try check(sector, size: size, count: count, fileSize: file.size)
        return try read(file, at: (Int64(sector) + 1) * Int64(size), count: size)
    }

    private static func read(_ file: ReadOnlyFile, at offset: Int64, count: Int) throws(CompoundFileError) -> [UInt8] {
        do throws(ZipStructureError) {
            return try file.bytes(at: UInt64(max(offset, 0)), count: count)
        } catch {
            if case .io(let code) = error { throw CompoundFileError.io(errno: code) }
            throw CompoundFileError.corrupted(.outOfBounds)
        }
    }

    // Callers check that the bytes are there.
    private static func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(le16(bytes, offset)) | UInt32(le16(bytes, offset + 2)) << 16
    }
}
