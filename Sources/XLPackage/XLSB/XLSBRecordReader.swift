public struct XLSBRecord: Sendable {
    public let type: UInt16
    public let payload: [UInt8]
}

/// The records of a binary part. [MS-XLSB] §2.1.4: the type takes 1 or 2 bytes and the size 1 to 4,
/// seven data bits per byte, the high bit saying that another byte follows.
///
/// A part that ends inside a record, or a type or size that goes on past its last allowed byte, gives
/// `sizeMismatch`; a record longer than `maxRecordBytes` gives
/// `limitExceeded(.partSize)`.
public struct XLSBRecordReader: ~Copyable {
    private let source: any ByteSource
    private let maxRecordBytes: Int
    private var buffer: [UInt8]
    private var start = 0
    private var end = 0

    public init(_ source: some ByteSource, maxRecordBytes: Int) {
        self.source = source
        self.maxRecordBytes = maxRecordBytes
        buffer = [UInt8](repeating: 0, count: 16 << 10)
    }

    /// nil at the end of the part.
    public mutating func next() throws(PartReadError) -> XLSBRecord? {
        guard let first = try byte() else { return nil }
        var type = UInt16(first & 0x7F)
        if first & 0x80 != 0 {
            let second = try required()
            guard second & 0x80 == 0 else { throw PartReadError.sizeMismatch }
            type |= UInt16(second) << 7
        }
        var size = 0
        for position in 0..<4 {
            let next = try required()
            size |= Int(next & 0x7F) << (7 * position)
            if next & 0x80 == 0 { break }
            guard position < 3 else { throw PartReadError.sizeMismatch }
        }
        guard size <= maxRecordBytes else { throw PartReadError.limitExceeded(.partSize) }
        var payload: [UInt8] = []
        payload.reserveCapacity(min(size, 64 << 10))  // the size is not yet backed by data
        while payload.count < size {
            guard try fill() else { throw PartReadError.sizeMismatch }
            let count = min(size - payload.count, end - start)
            payload += buffer[start..<start + count]
            start += count
        }
        return XLSBRecord(type: type, payload: payload)
    }

    private mutating func byte() throws(PartReadError) -> UInt8? {
        guard try fill() else { return nil }
        defer { start += 1 }
        return buffer[start]
    }

    private mutating func required() throws(PartReadError) -> UInt8 {
        guard let value = try byte() else { throw PartReadError.sizeMismatch }
        return value
    }

    /// False at the end of the part.
    private mutating func fill() throws(PartReadError) -> Bool {
        if start < end { return true }
        var outcome: Result<Int, PartReadError> = .success(0)
        let source = source
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: bytes))
            } catch {
                outcome = .failure(error)
            }
        }
        start = 0
        end = try outcome.get()
        return end > 0
    }
}
