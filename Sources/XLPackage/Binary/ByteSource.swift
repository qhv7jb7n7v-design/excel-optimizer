/// Pull source for the XML and XLSB readers. Not Sendable: one task owns it.
public protocol ByteSource: AnyObject {
    /// Fills `buffer` and returns the number of bytes, 0 at the end.
    /// Errors are the part's own (CRC, limits, inflate).
    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int
}

/// A source over bytes already in memory: tests and small parts.
public final class MemoryByteSource: ByteSource {
    private let bytes: [UInt8]
    public private(set) var produced = 0

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = min(buffer.count, bytes.count - produced)
        guard count > 0 else { return 0 }
        buffer.copyBytes(from: bytes[produced..<produced + count])
        produced += count
        return count
    }
}

@available(*, unavailable)
extension MemoryByteSource: Sendable {}
