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

    /// Tried in this order when an edited part comes out above the ratio limit of the reader (ADR-0002, item 8).
    package static let weakerLevels: [Int32] = [8, 7, 6, 5, 4, 3, 2, 1]
    package static let weakerStreamLevels: [Int32] = [5, 4, 3, 2, 1]

    /// libdeflate, raw deflate. The output buffer is not zeroed first.
    package static func compress(_ input: UnsafeRawBufferPointer, level: Int32 = 9) -> [UInt8] {
        // Out of memory at the allocator is not recoverable here (as everywhere in the process).
        guard let compressor = libdeflate_alloc_compressor(level) else {
            preconditionFailure("libdeflate_alloc_compressor failed")
        }
        defer { libdeflate_free_compressor(compressor) }
        let bound = libdeflate_deflate_compress_bound(compressor, input.count)
        return [UInt8](unsafeUninitializedCapacity: bound) { buffer, count in
            // The bound guarantees room, so 0 cannot happen; an empty result would fail inflate in L1.
            count = libdeflate_deflate_compress(compressor, input.baseAddress, input.count, buffer.baseAddress, bound)
        }
    }

    /// zlib, memLevel 8, windowBits -15, streamed. Returns the compressed size written to `sink`.
    /// `cancel` is asked between chunks.
    package static func stream(
        from source: some ByteSource, to sink: some ByteSink, level: Int32 = 6, cancel: () -> Bool
    ) throws -> Int64 {
        let state = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        state.initialize(to: z_stream())
        let status = deflateInit2_(
            state, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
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
