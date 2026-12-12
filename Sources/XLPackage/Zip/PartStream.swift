import CZlib

/// Streaming reader of one part (ADR-0001, property 4). Not Sendable: one task creates and drains it.
/// An error is permanent: every later read throws it again.
public final class PartStream: ByteSource {
    private static let inputChunk = 64 << 10

    public let part: PartName
    public private(set) var produced: Int64 = 0  // uncompressed bytes handed out
    /// The whole part was read and CRC and size matched.
    public private(set) var isFinished = false

    private let file: ReadOnlyFile
    private let method: CompressionMethod
    private let expectedCRC: UInt32
    private let compressedSize, declaredSize: Int64
    private let limits: ReadLimits
    private let budget: DecompressionBudget
    private let prefixLimit: Int64?

    private var inputOffset: UInt64
    private var inputLeft: UInt64
    private var input: [UInt8] = []
    private var consumed = 0  // bytes of `input` zlib has taken
    private var crc: uLong = crc32(0, nil, 0)
    private var failure: PartReadError?
    private var deflateEnded = false
    /// zlib keeps a back pointer to the stream, so it needs a stable address.
    private var inflater: UnsafeMutablePointer<z_stream>?

    init(
        part: PartName, file: ReadOnlyFile, entry: ZipEntryInfo, dataOffset: UInt64, limits: ReadLimits,
        budget: DecompressionBudget, prefixLimit: Int64?
    ) throws(PartReadError) {
        guard entry.uncompressedSize <= limits.maxPartUncompressedBytes else {
            throw PartReadError.limitExceeded(.partSize)
        }
        self.part = part
        self.file = file
        method = entry.method
        expectedCRC = entry.crc32
        compressedSize = entry.compressedSize
        declaredSize = entry.uncompressedSize
        self.limits = limits
        self.budget = budget
        self.prefixLimit = prefixLimit
        inputOffset = dataOffset
        inputLeft = UInt64(max(entry.compressedSize, 0))
        if entry.method == .deflated {
            let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
            stream.initialize(to: z_stream())
            // -15: raw deflate, as ZIP stores it
            guard inflateInit2_(stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                stream.deallocate()
                throw PartReadError.inflate
            }
            inflater = stream
        }
    }

    deinit {
        if let inflater {
            inflateEnd(inflater)
            inflater.deallocate()
        }
    }

    /// Returns 0 at the end of the part.
    public func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if let failure { throw failure }
        guard !isFinished, !buffer.isEmpty else { return 0 }
        do throws(PartReadError) {
            return try advance(into: buffer)
        } catch {
            failure = error
            throw error
        }
    }

    /// The whole part in memory: metadata parts only.
    public func readAll(maxBytes: Int64) throws(PartReadError) -> [UInt8] {
        guard declaredSize <= maxBytes else { throw PartReadError.limitExceeded(.partSize) }
        var result: [UInt8] = []
        result.reserveCapacity(Int(max(declaredSize, 0)))
        var chunk = [UInt8](repeating: 0, count: Self.inputChunk)
        while true {
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count = try outcome.get()
            if count == 0 { return result }
            result += chunk[0..<count]
        }
    }

    private func advance(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        var target = buffer
        if let prefixLimit {
            let remaining = max(prefixLimit - produced, 0)
            if remaining == 0 { return try finishAtPrefixLimit() }
            if remaining < Int64(buffer.count) {
                target = UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(remaining)])
            }
        }
        let count = try fill(target)
        if count > 0 { try account(count, target) }
        if count == 0 || sourceExhausted { try verify() }
        return count
    }

    /// The prefix is used up: fine only if the part ends exactly here.
    private func finishAtPrefixLimit() throws(PartReadError) -> Int {
        var probe: UInt8 = 0
        var outcome: Result<Int, PartReadError> = .success(0)
        withUnsafeMutableBytes(of: &probe) { buffer in
            do throws(PartReadError) {
                outcome = .success(try fill(buffer))
            } catch {
                outcome = .failure(error)
            }
        }
        guard try outcome.get() == 0 else { throw PartReadError.limitExceeded(.prefix) }
        try verify()
        return 0
    }

    private var sourceExhausted: Bool {
        method == .stored ? inputLeft == 0 : deflateEnded
    }

    private func fill(_ buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        switch method {
        case .stored: try readStored(buffer)
        case .deflated: try inflateChunk(buffer)
        }
    }

    /// Size, limits and budget of one chunk, in the order of design 4.2.
    private func account(_ count: Int, _ buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) {
        if let base = buffer.baseAddress {
            crc = crc32(crc, base.assumingMemoryBound(to: Bytef.self), uInt(count))
        }
        produced += Int64(count)
        guard produced <= declaredSize else { throw PartReadError.sizeMismatch }
        guard produced <= limits.maxPartUncompressedBytes else { throw PartReadError.limitExceeded(.partSize) }
        if produced > limits.ratioCheckAfterBytes {
            let (ceiling, overflow) = max(compressedSize, 1)
                .multipliedReportingOverflow(by: limits.maxCompressionRatio)
            guard overflow || produced <= ceiling else { throw PartReadError.limitExceeded(.ratio) }
        }
        guard budget.consume(Int64(count)) else { throw PartReadError.limitExceeded(.total) }
    }

    private func verify() throws(PartReadError) {
        guard produced == declaredSize else { throw PartReadError.sizeMismatch }
        guard UInt32(truncatingIfNeeded: crc) == expectedCRC else { throw PartReadError.crcMismatch }
        isFinished = true
    }

    private func load(_ buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) {
        do throws(ZipStructureError) {
            try file.read(at: inputOffset, into: buffer)
        } catch {
            // The range was checked when the archive was read, so anything else means the file changed.
            if case .io(let code) = error { throw PartReadError.io(errno: code) }
            throw PartReadError.io(errno: 0)
        }
        inputOffset += UInt64(buffer.count)
        inputLeft -= UInt64(buffer.count)
    }

    private func readStored(_ buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = Int(min(inputLeft, UInt64(buffer.count), 1 << 30))  // crc32 takes a UInt32 length
        guard count > 0 else { return 0 }
        try load(UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]))
        return count
    }

    private func inflateChunk(_ buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        guard !deflateEnded, let stream = inflater, let output = buffer.baseAddress else { return 0 }
        let capacity = min(buffer.count, 1 << 30)
        var written = 0
        while written < capacity, !deflateEnded {
            if consumed == input.count, inputLeft > 0 {
                let count = Int(min(inputLeft, UInt64(Self.inputChunk)))
                if input.count != count { input = [UInt8](repeating: 0, count: count) }
                var outcome: Result<Void, PartReadError> = .success(())
                input.withUnsafeMutableBytes { bytes in
                    do throws(PartReadError) {
                        try load(bytes)
                    } catch {
                        outcome = .failure(error)
                    }
                }
                try outcome.get()
                consumed = 0
            }
            var code = Z_OK
            var left = 0
            input.withUnsafeMutableBytes { bytes in
                let start = bytes.baseAddress.map { $0.assumingMemoryBound(to: Bytef.self) + consumed }
                stream.pointee.next_in = start
                stream.pointee.avail_in = uInt(bytes.count - consumed)
                stream.pointee.next_out = output.assumingMemoryBound(to: Bytef.self) + written
                stream.pointee.avail_out = uInt(capacity - written)
                code = inflate(stream, Z_NO_FLUSH)
                left = Int(stream.pointee.avail_in)
            }
            consumed = input.count - left
            written = capacity - Int(stream.pointee.avail_out)
            if code == Z_STREAM_END {
                // data after the end of the deflate stream
                guard left == 0, inputLeft == 0 else { throw PartReadError.inflate }
                deflateEnded = true
            } else if code != Z_OK {
                // includes Z_BUF_ERROR: the compressed data ends before the stream does
                throw PartReadError.inflate
            }
        }
        return written
    }
}

@available(*, unavailable)
extension PartStream: Sendable {}
