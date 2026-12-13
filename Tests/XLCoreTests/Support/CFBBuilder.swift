import Foundation

/// Builds small compound files ([MS-CFB]) with a real directory tree, to be damaged by the test.
///
/// Sector 0 is the FAT, then the directory, one mini-FAT sector and the mini stream; every stream is
/// below the cutoff of 4 096 bytes.
struct CFBBuilder {
    static let endOfChain: UInt32 = 0xFFFF_FFFE
    static let none: UInt32 = 0xFFFF_FFFF

    struct Node {
        let name: String
        let data: [UInt8]?  // nil = a storage
        let children: [Node]

        static func stream(_ name: String, _ data: [UInt8] = [1]) -> Node {
            Node(name: name, data: data, children: [])
        }

        static func storage(_ name: String, _ children: [Node]) -> Node {
            Node(name: name, data: nil, children: children)
        }
    }

    private struct Entry {
        var name: String
        var type: UInt8
        var left = CFBBuilder.none
        var right = CFBBuilder.none
        var child = CFBBuilder.none
        var start = CFBBuilder.endOfChain
        var size = 0
    }

    private(set) var bytes: [UInt8] = []
    private(set) var directoryOffset = 0
    private(set) var miniFATOffset = 0
    private let sectorSize: Int
    private var names: [String] = []

    init(_ children: [Node], sectorShift: Int = 9) {
        sectorSize = 1 << sectorShift
        var entries = [Entry(name: "Root Entry", type: 5)]
        var miniStream: [UInt8] = []
        var miniFAT: [UInt32] = []

        /// A balanced sibling tree; returns the index of its top entry.
        func siblings(_ nodes: ArraySlice<Node>) -> UInt32 {
            guard !nodes.isEmpty else { return Self.none }
            let middle = nodes.startIndex + nodes.count / 2
            let node = nodes[middle]
            let index = entries.count
            entries.append(Entry(name: node.name, type: node.data == nil ? 1 : 2))
            if let data = node.data, !data.isEmpty {
                entries[index].start = UInt32(miniFAT.count)
                entries[index].size = data.count
                let sectors = (data.count + 63) / 64
                for sector in 0..<sectors {
                    miniFAT.append(sector + 1 < sectors ? UInt32(miniFAT.count + 1) : Self.endOfChain)
                }
                miniStream += data + [UInt8](repeating: 0, count: sectors * 64 - data.count)
            }
            let left = siblings(nodes[nodes.startIndex..<middle])
            let right = siblings(nodes[(middle + 1)...])
            let child = siblings(node.children[...])
            entries[index].left = left
            entries[index].right = right
            entries[index].child = child
            return UInt32(index)
        }
        entries[0].child = siblings(children[...])
        names = entries.map(\.name)

        let perSector = sectorSize / 128
        let directorySectors = (entries.count + perSector - 1) / perSector
        let miniStreamSectors = (miniStream.count + sectorSize - 1) / sectorSize
        let miniFATSector = 1 + directorySectors
        let miniStreamStart = miniFATSector + 1
        if miniStreamSectors > 0 {
            entries[0].start = UInt32(miniStreamStart)
            entries[0].size = miniStream.count
        }

        var fat: [UInt32] = [0xFFFF_FFFD]  // the FAT itself
        func chain(_ first: Int, _ count: Int) {
            for sector in first..<first + count {
                fat.append(sector + 1 < first + count ? UInt32(sector + 1) : Self.endOfChain)
            }
        }
        chain(1, directorySectors)
        chain(miniFATSector, 1)
        chain(miniStreamStart, miniStreamSectors)

        var header: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        header += [UInt8](repeating: 0, count: sectorSize - header.count)
        Self.put(&header, 24, UInt32(0x003E) | UInt32(sectorShift == 9 ? 3 : 4) << 16)
        Self.put(&header, 28, 0xFFFE | UInt32(sectorShift) << 16)
        Self.put(&header, 32, 6)
        Self.put(&header, 44, 1)
        Self.put(&header, 48, 1)
        Self.put(&header, 56, 4_096)
        Self.put(&header, 60, UInt32(miniFATSector))
        Self.put(&header, 64, 1)
        Self.put(&header, 68, Self.endOfChain)
        Self.put(&header, 76, 0)
        for slot in 1..<109 { Self.put(&header, 76 + slot * 4, Self.none) }

        func table(_ values: [UInt32]) -> [UInt8] {
            var sector = [UInt8](repeating: 0xFF, count: sectorSize)
            for (index, value) in values.enumerated() { Self.put(&sector, index * 4, value) }
            return sector
        }

        var directory = [UInt8](repeating: 0, count: directorySectors * sectorSize)
        for (index, entry) in entries.enumerated() {
            let at = index * 128
            let units = Array(entry.name.utf16)
            for (position, unit) in units.enumerated() {
                directory[at + position * 2] = UInt8(truncatingIfNeeded: unit)
                directory[at + position * 2 + 1] = UInt8(truncatingIfNeeded: unit >> 8)
            }
            directory[at + 64] = UInt8((units.count + 1) * 2)
            directory[at + 66] = entry.type
            Self.put(&directory, at + 68, entry.left)
            Self.put(&directory, at + 72, entry.right)
            Self.put(&directory, at + 76, entry.child)
            Self.put(&directory, at + 116, entry.start)
            Self.put(&directory, at + 120, UInt32(entry.size))
        }

        directoryOffset = 2 * sectorSize
        miniFATOffset = (miniFATSector + 1) * sectorSize
        bytes = header + table(fat) + directory + table(miniFAT) + miniStream
        bytes += [UInt8](repeating: 0, count: miniStreamSectors * sectorSize - miniStream.count)
    }

    /// The index of the first directory entry with this name.
    func entry(_ name: String) -> Int {
        names.firstIndex(of: name) ?? -1
    }

    /// The offset of a field of the directory entry `name`.
    func field(_ name: String, _ offset: Int) -> Int {
        directoryOffset + entry(name) * 128 + offset
    }

    func fatOffset(_ sector: Int) -> Int {
        sectorSize + sector * 4
    }

    /// `bytes` with one 32-bit value replaced.
    func setting(_ offset: Int, to value: UInt32) -> CFBBuilder {
        var copy = self
        Self.put(&copy.bytes, offset, value)
        return copy
    }

    private static func put(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }
}

func withFile<Result>(_ bytes: [UInt8], _ body: (URL) throws -> Result) throws -> Result {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-cfb-\(UUID().uuidString).xls")
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}
