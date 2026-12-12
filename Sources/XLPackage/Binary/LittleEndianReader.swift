/// Explicit little-endian decoding of a record held in memory. Every access is bounds checked.
struct LittleEndianReader {
    let bytes: [UInt8]
    private(set) var index = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - index }

    mutating func take(_ count: Int) throws(ZipStructureError) -> [UInt8] {
        guard count >= 0, count <= remaining else { throw ZipStructureError.corrupted(.truncatedRecord) }
        defer { index += count }
        return Array(bytes[index..<index + count])
    }

    mutating func u16() throws(ZipStructureError) -> UInt16 {
        UInt16(truncatingIfNeeded: try integer(width: 2))
    }

    mutating func u32() throws(ZipStructureError) -> UInt32 {
        UInt32(truncatingIfNeeded: try integer(width: 4))
    }

    mutating func u64() throws(ZipStructureError) -> UInt64 {
        try integer(width: 8)
    }

    private mutating func integer(width: Int) throws(ZipStructureError) -> UInt64 {
        guard width <= remaining else { throw ZipStructureError.corrupted(.truncatedRecord) }
        var value: UInt64 = 0
        for offset in 0..<width {
            value |= UInt64(bytes[index + offset]) << (8 * offset)
        }
        index += width
        return value
    }
}
