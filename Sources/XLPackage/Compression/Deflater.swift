import CLibdeflate
import CZlib

package enum Codec: String, Codable, Sendable {
    case libdeflate9, zlib6
}

package enum DeflaterError: Error, Equatable, Sendable {
    case cancelled
    case zlib(Int32)
}

/// Raw deflate for replaced parts (ADR-0002): libdeflate level 9 for parts up to `bufferLimit`,
/// streaming zlib level 6 above it. Same input and versions give the same bytes (design 2.2, 3.4).
package enum Deflater {
    package static let bufferLimit: Int64 = 256 << 20
    private static let chunkSize = 256 << 10

    package static func codec(forUncompressed size: Int64) -> Codec {
        size <= bufferLimit ? .libdeflate9 : .zlib6
    }

    /// The most a stored block of deflate holds (RFC 1951, 3.2.4), and what it adds to its content.
    private static let storedBlock = 65_535
    private static let storedHeader = 5

    /// The start of a stored block that is not the last: at a byte boundary, as both ends of such blocks are.
    private static func header(ofStored count: Int) -> [UInt8] {
        let length = UInt16(count)
        return [0, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)]
    }

    /// The first `storedPrefix` bytes as stored blocks, the rest by libdeflate: an ordinary deflate stream that is
    /// larger by about the prefix (ADR-0002, item 8).
    package static func compress(_ input: UnsafeRawBufferPointer, storedPrefix: Int) -> [UInt8] {
        let prefix = min(max(storedPrefix, 0), input.count)
        let rest = compress(UnsafeRawBufferPointer(rebasing: input[prefix...]))
        var result: [UInt8] = []
        result.reserveCapacity(prefix + (prefix / storedBlock + 1) * storedHeader + rest.count)
        var start = 0
        while start < prefix {
            let count = min(storedBlock, prefix - start)
            result += header(ofStored: count)
            result += input[start..<start + count]
            start += count
        }
        return result + rest
    }

    /// libdeflate level 9, raw deflate. The output buffer is not zeroed first.
    package static func compress(_ input: UnsafeRawBufferPointer) -> [UInt8] {
        // Out of memory at the allocator is not recoverable here (as everywhere in the process).
        guard let compressor = libdeflate_alloc_compressor(9) else {
            preconditionFailure("libdeflate_alloc_compressor failed")
        }
        defer { libdeflate_free_compressor(compressor) }
        let bound = libdeflate_deflate_compress_bound(compressor, input.count)
        return [UInt8](unsafeUninitializedCapacity: bound) { buffer, count in
            // The bound guarantees room, so 0 cannot happen; an empty result would fail inflate in L1.
            count = libdeflate_deflate_compress(compressor, input.baseAddress, input.count, buffer.baseAddress, bound)
        }
    }

    /// zlib level 6, memLevel 8, windowBits -15, streamed. Returns the compressed size written to `sink`.
    /// The first `storedPrefix` bytes go out as stored blocks, as in `compress`. `cancel` is asked between chunks.
    package static func stream(
        from source: some ByteSource, to sink: some ByteSink, storedPrefix: Int64 = 0, cancel: () -> Bool
    ) throws -> Int64 {
        let state = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        state.initialize(to: z_stream())
        let status = deflateInit2_(
            state, 6, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            state.deallocate()
            throw DeflaterError.zlib(status)
        }
        defer {
            deflateEnd(state)
            state.deallocate()
        }
        let input = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 1)
        let output = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 1)
        defer {
            input.deallocate()
            output.deallocate()
        }

        func drain(_ flush: Int32) throws {
            repeat {
                state.pointee.next_out = output.baseAddress?.assumingMemoryBound(to: Bytef.self)
                state.pointee.avail_out = uInt(chunkSize)
                let result = deflate(state, flush)
                guard result == Z_OK || result == Z_STREAM_END || result == Z_BUF_ERROR else {
                    throw DeflaterError.zlib(result)
                }
                let produced = chunkSize - Int(state.pointee.avail_out)
                if produced > 0 {
                    try sink.write(UnsafeRawBufferPointer(rebasing: output[0..<produced]))
                }
                if result == Z_STREAM_END { return }
            } while state.pointee.avail_out == 0
        }

        let start = sink.bytesWritten
        var stored = max(storedPrefix, 0)
        while stored > 0 {
            if cancel() { throw DeflaterError.cancelled }
            let wanted = Int(min(Int64(storedBlock), stored))
            var filled = 0
            while filled < wanted {
                let count = try source.read(into: UnsafeMutableRawBufferPointer(rebasing: input[filled..<wanted]))
                if count == 0 { break }
                filled += count
            }
            if filled > 0 {
                try sink.write(header(ofStored: filled))
                try sink.write(UnsafeRawBufferPointer(rebasing: input[0..<filled]))
            }
            stored = filled < wanted ? 0 : stored - Int64(filled)
        }
        while true {
            if cancel() { throw DeflaterError.cancelled }
            let count = try source.read(into: input)
            if count == 0 { break }
            state.pointee.next_in = input.baseAddress?.assumingMemoryBound(to: Bytef.self)
            state.pointee.avail_in = uInt(count)
            while state.pointee.avail_in > 0 { try drain(Z_NO_FLUSH) }
        }
        state.pointee.avail_in = 0
        try drain(Z_FINISH)
        return sink.bytesWritten - start
    }

    package static var versions: String {
        let zlib = zlibVersion().map { String(cString: $0) } ?? "?"
        return "libdeflate 1.27 level 9; zlib \(zlib) level 6 above 256 MiB"
    }
}
