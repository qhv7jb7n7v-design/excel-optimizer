import CZlib
import Crypto
import Testing
import zlib

@testable import XLPackage

@Suite struct DeflaterTests {
    /// Deterministic generator, the same on every platform.
    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
    }

    /// Three fixed buffers: sheet-like XML, incompressible bytes, long runs.
    private static func buffers() -> [(name: String, bytes: [UInt8])] {
        var generator = Generator(state: 20_261_218)
        var xml = [UInt8]()
        xml.reserveCapacity(1 << 20)
        while xml.count < 1 << 20 {
            let row = Int(generator.next() % 5000)
            let value = generator.next() % 100_000
            xml.append(
                contentsOf: Array(
                    "<row r=\"\(row)\"><c r=\"A\(row)\" s=\"\(value % 7)\"><v>\(value)</v></c></row>".utf8))
        }
        let noise = (0..<65_536).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
        var runs = [UInt8]()
        while runs.count < 3 << 20 {
            runs.append(
                contentsOf: [UInt8](
                    repeating: UInt8(truncatingIfNeeded: generator.next()), count: Int(generator.next() % 4000) + 1))
        }
        return [("xml", xml), ("noise", noise), ("runs", runs)]
    }

    private static func sha256(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// System zlib is the decompressor of the product too (ADR-0002); libdeflate here is compressor only.
    private static func inflated(_ bytes: [UInt8], expected: Int) -> [UInt8]? {
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = [UInt8](repeating: 0, count: expected + 1)  // one spare byte: longer output must be noticed
        var input = bytes
        var status: Int32 = Z_OK
        var produced = 0
        input.withUnsafeMutableBytes { inp in
            out.withUnsafeMutableBytes { outp in
                stream.next_in = inp.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_in = uInt(inp.count)
                stream.next_out = outp.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(outp.count)
                status = zlib.inflate(&stream, Z_FINISH)
                produced = outp.count - Int(stream.avail_out)
            }
        }
        return status == Z_STREAM_END && produced == expected ? Array(out[0..<expected]) : nil
    }

    /// SHA-256 of the libdeflate-9 output. Same constants on macOS and Linux (ADR-0002, determinism).
    private static let expectedDigests: [String: String] = [
        "xml": "be654164b6fdaf69961cf71ded9d439f7f184853f1bc6b743aef6df87b8c7eb4",
        "noise": "69a4b66c885bb3ee6e3f0f6ae63048882080b1bd1f35d4fabe5648138597971e",
        "runs": "8e2c7040c00cfaf43bc24fee8ff034ff327aa330cc976a4053ad0bdb32543cdf",
    ]

    @Test func libdeflateOutputIsFixedAcrossPlatforms() {
        for (name, bytes) in Self.buffers() {
            let packed = bytes.withUnsafeBytes { Deflater.compress($0) }
            #expect(
                Self.sha256(packed) == Self.expectedDigests[name], "\(name): \(Self.sha256(packed)) \(packed.count)")
        }
    }

    @Test func roundTrips() {
        for (name, bytes) in Self.buffers() + [("empty", [])] {
            let packed = bytes.withUnsafeBytes { Deflater.compress($0) }
            #expect(Self.inflated(packed, expected: bytes.count) == bytes, "\(name)")
        }
    }

    @Test func streamedZlibEqualsOneCall() throws {
        for (name, bytes) in Self.buffers() {
            let sink = MemorySink()
            let size = try Deflater.stream(from: MemoryByteSource(bytes), to: sink, cancel: { false })
            #expect(size == sink.bytesWritten)
            #expect(Self.inflated(sink.bytes, expected: bytes.count) == bytes, "\(name)")

            // One call with the same parameters: the stream must not differ because of chunking.
            let whole = try Self.zlibOneCall(bytes)
            #expect(sink.bytes == whole, "\(name)")
        }
    }

    @Test func countingSinkMatchesMemorySink() throws {
        let bytes = Self.buffers()[0].bytes
        let counting = CountingSink()
        let memory = MemorySink()
        let a = try Deflater.stream(from: MemoryByteSource(bytes), to: counting, cancel: { false })
        let b = try Deflater.stream(from: MemoryByteSource(bytes), to: memory, cancel: { false })
        #expect(a == b)
        #expect(counting.bytesWritten == memory.bytesWritten)
    }

    @Test func streamHonoursCancel() {
        var calls = 0
        #expect(throws: DeflaterError.cancelled) {
            _ = try Deflater.stream(
                from: MemoryByteSource([UInt8](repeating: 1, count: 1 << 20)), to: CountingSink(),
                cancel: {
                    calls += 1
                    return calls > 2
                })
        }
    }

    @Test func codecThreshold() {
        #expect(Deflater.codec(forUncompressed: 0) == .libdeflate9)
        #expect(Deflater.codec(forUncompressed: Deflater.bufferLimit) == .libdeflate9)
        #expect(Deflater.codec(forUncompressed: Deflater.bufferLimit + 1) == .zlib6)
        #expect(Deflater.versions.hasPrefix("libdeflate 1.27 level 9; zlib "))
    }

    private static func zlibOneCall(_ bytes: [UInt8]) throws -> [UInt8] {
        var stream = z_stream()
        guard
            deflateInit2_(
                &stream, 6, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                == Z_OK
        else { throw DeflaterError.zlib(-1) }
        defer { deflateEnd(&stream) }
        let capacity = Int(deflateBound(&stream, uLong(bytes.count)))
        var out = [UInt8](repeating: 0, count: capacity)
        var input = bytes
        let produced = input.withUnsafeMutableBytes { inp in
            out.withUnsafeMutableBytes { outp -> Int in
                stream.next_in = inp.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_in = uInt(inp.count)
                stream.next_out = outp.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(outp.count)
                _ = deflate(&stream, Z_FINISH)
                return outp.count - Int(stream.avail_out)
            }
        }
        return Array(out[0..<produced])
    }
}
