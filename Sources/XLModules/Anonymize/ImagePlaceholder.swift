import Crypto
import Foundation
import XLCore
import XLPackage

#if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

/// Reading and writing of one part for the binary rewriters (design 2.6, T6): errors are `RewriteError`s, which
/// carry no value of the workbook.
enum RewriteIO {
    /// A picture is held whole in memory; a larger part is refused (fail closed).
    static let maxImageBytes = 256 << 20
    static let chunkBytes = 64 << 10

    /// Fills `buffer` as far as the source goes; returns the number of bytes.
    static func fill(_ source: some ByteSource, _ buffer: inout [UInt8], count: Int) throws(RewriteError) -> Int {
        var filled = 0
        while filled < count {
            let outcome = buffer.withUnsafeMutableBytes { raw -> Result<Int, PartReadError> in
                Result { () throws(PartReadError) -> Int in
                    try source.read(into: UnsafeMutableRawBufferPointer(rebasing: raw[filled..<count]))
                }
            }
            let got: Int
            switch outcome {
            case .success(let value): got = value
            case .failure(let error): throw .read(error)
            }
            if got == 0 { break }
            filled += got
        }
        return filled
    }

    static func readAll(_ source: some ByteSource, limit: Int) throws(RewriteError) -> [UInt8] {
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: chunkBytes)
        while true {
            let got = try fill(source, &chunk, count: chunkBytes)
            result.append(contentsOf: chunk[..<got])
            if result.count > limit { throw .unparseable }
            if got < chunkBytes { return result }
        }
    }

    static func write(_ sink: some ByteSink, _ bytes: some Collection<UInt8>) throws(RewriteError) {
        do { try sink.write(Array(bytes)) } catch { throw .cancelled }
    }
}

/// The placeholder of a picture (design 2.6, 4.3; AН-5 = А): the same format, the same size in pixels and the
/// same number of bytes as the original, and none of its content. ImageIO draws a flat gray picture of the
/// original's size; the difference in length is filled with a block the format ignores: a PNG chunk `anOn`,
/// JPEG `COM`, GIF comment, a tail of BMP and TIFF. Bytes of the filling come from the key's stream.
///
/// A placeholder longer than the original (a tiny picture of a large size, a 1-bit BMP) is replaced by a header
/// without image data: the format, the size and the length are still the original's (L1-R3), the picture is
/// not drawable. The same happens where ImageIO is missing (Linux). A gap too small for a block of the format
/// (PNG 1…11 bytes, JPEG 1…3, GIF 1…2) is a tail after the end of the data, which readers ignore.
enum ImagePlaceholder {
    /// The placeholder of `original`; throws `unparseable` where the format is not a raster one or the header
    /// cannot be read (a JPEG without a height in `SOF`, a part shorter than the header).
    static func make(original: [UInt8], stream: () -> Pseudonymizer.Stream) throws(RewriteError) -> [UInt8] {
        let format = ImageSignature.format(of: original)
        guard ImageSignature.rasterFormats.contains(format),
            let measured = ImageHeader.measure(format, original), !ImageHeader.isHuge(measured.pixelSize)
        else { throw .unparseable }
        let size = measured.pixelSize

        var fillStream = stream()
        if let core = drawn(format, size, level: grayLevel(&fillStream)),
            let candidate = padded(format, core, to: original.count, stream: &fillStream),
            verify(original: original, result: candidate)
        {
            return candidate
        }
        var headerStream = stream()
        if let candidate = padded(format, minimal(format, size), to: original.count, stream: &headerStream),
            verify(original: original, result: candidate)
        {
            return candidate
        }
        throw .unparseable
    }

    /// Streams `part`: reads it whole, writes its placeholder.
    static func rewrite(
        _ part: PartName, from source: some ByteSource, to sink: some ByteSink, pseudonymizer: Pseudonymizer
    ) throws(RewriteError) {
        let original = try RewriteIO.readAll(source, limit: RewriteIO.maxImageBytes)
        // the seed is the content, not the part: equal pictures get equal placeholders, so A-03 finds the same
        // groups of duplicates in the copy (T10: the part name gave every copy of a picture its own placeholder)
        let value = Array("image\0".utf8) + Array(SHA256.hash(data: original))
        let placeholder = try make(original: original) { pseudonymizer.stream(.hex, value) }
        try RewriteIO.write(sink, placeholder)
    }

    /// L1-R3 (design 2.6, 6): the length, the signature of the format and the size in pixels are the original's.
    static func verify(original: [UInt8], result: [UInt8]) -> Bool {
        let format = ImageSignature.format(of: original)
        guard result.count == original.count, ImageSignature.format(of: result) == format,
            let before = ImageHeader.measure(format, original), let after = ImageHeader.measure(format, result)
        else { return false }
        return before.pixelSize == after.pixelSize
    }

    private static func grayLevel(_ stream: inout Pseudonymizer.Stream) -> UInt8 {
        96 &+ stream.nextByte() % 96
    }

    // MARK: ImageIO

    private static func drawn(_ format: ImageFormat, _ size: PixelSize, level: UInt8) -> [UInt8]? {
        #if canImport(ImageIO)
            let uti: String
            switch format {
            case .png: uti = "public.png"
            case .jpeg: uti = "public.jpeg"
            case .gif: uti = "com.compuserve.gif"
            case .bmp: uti = "com.microsoft.bmp"
            case .tiff: uti = "public.tiff"
            default: return nil
            }
            guard
                let context = CGContext(
                    data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return nil }
            context.setFillColor(gray: CGFloat(level) / 255, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            guard let image = context.makeImage() else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.5]
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            let bytes = [UInt8](data as Data)
            return format == .png ? strippedPNG(bytes) : bytes
        #else
            return nil
        #endif
    }

    /// Only the chunks a picture needs: no profile, no density, no text.
    private static func strippedPNG(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.starts(with: pngSignature) else { return nil }
        var result = pngSignature
        var offset = 8
        var sawEnd = false
        while offset + 12 <= bytes.count {
            let length = bigEndian(bytes, offset, 4)
            let total = 12 + length
            guard offset + total <= bytes.count else { return nil }
            let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
            if ["IHDR", "PLTE", "IDAT", "IEND", "tRNS"].contains(type) {
                result += bytes[offset..<offset + total]
            }
            offset += total
            if type == "IEND" {
                sawEnd = true
                break
            }
        }
        return sawEnd ? result : nil
    }

    // MARK: Headers without image data

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static func minimal(_ format: ImageFormat, _ size: PixelSize) -> [UInt8] {
        let w = size.width
        let h = size.height
        switch format {
        case .png:
            var header = big(w, 4) + big(h, 4)
            header += [8, 0, 0, 0, 0]
            return pngSignature + pngChunk("IHDR", header) + pngChunk("IEND", [])
        case .jpeg:
            var sof: [UInt8] = [0xFF, 0xC0, 0x00, 0x0B, 8]
            sof += big(h, 2) + big(w, 2)
            sof += [1, 1, 0x11, 0]
            return [0xFF, 0xD8] + sof + [0xFF, 0xD9]
        case .gif:
            return Array("GIF89a".utf8) + little(w, 2) + little(h, 2) + [0, 0, 0, 0x3B]
        case .bmp:
            var file = Array("BM".utf8) + little(54, 4) + [0, 0, 0, 0] + little(54, 4)
            file += little(40, 4) + little(w, 4) + little(h, 4) + little(1, 2) + little(24, 2)
            file += little(0, 4) + little(0, 4) + little(0, 4) + little(0, 4) + little(0, 4) + little(0, 4)
            return file
        default:  // TIFF, little-endian: width, height, compression 1
            var file = Array("II".utf8) + [0x2A, 0x00] + little(8, 4) + little(3, 2)
            file += little(256, 2) + little(4, 2) + little(1, 4) + little(w, 4)
            file += little(257, 2) + little(4, 2) + little(1, 4) + little(h, 4)
            file += little(259, 2) + little(3, 2) + little(1, 4) + little(1, 4)
            return file + little(0, 4)
        }
    }

    // MARK: Filling to the original length

    /// `core` plus a filler of the format to exactly `length` bytes; nil if `core` is longer.
    private static func padded(
        _ format: ImageFormat, _ core: [UInt8], to length: Int, stream: inout Pseudonymizer.Stream
    ) -> [UInt8]? {
        let gap = length - core.count
        if gap < 0 { return nil }
        if gap == 0 { return core }
        switch format {
        case .png:
            guard core.count >= 33 else { return nil }
            let (sizes, tail) = split(gap, overhead: 12, maxData: 1 << 20)
            var block: [UInt8] = []
            for size in sizes {
                block += pngChunk("anOn", bytes(size, &stream))
            }
            return Array(core[..<33]) + block + core[33...] + bytes(tail, &stream)
        case .jpeg:
            let (sizes, tail) = split(gap, overhead: 4, maxData: 65_533)
            var block: [UInt8] = []
            for size in sizes {
                block += [0xFF, 0xFE] + big(size + 2, 2) + bytes(size, &stream)
            }
            // after the frame header: a reader of the first bytes (A-03 reads 1 MiB) still finds the size; COM
            // there is a misc segment before the scan (ITU T.81 B.2.2). After SOI only where no SOF is found
            let at = jpegFrameEnd(core) ?? 2
            return Array(core[..<at]) + block + core[at...] + bytes(tail, &stream)
        case .gif:
            guard core.last == 0x3B else { return core + bytes(gap, &stream) }
            let (extensions, tail) = gifComments(gap)
            var block: [UInt8] = []
            for size in extensions {
                block += [0x21, 0xFE]
                var left = size
                while left > 0 {
                    let part = min(255, left)
                    block += [UInt8(part)] + text(part, &stream)
                    left -= part
                }
                block.append(0)
            }
            return Array(core.dropLast()) + block + [0x3B] + bytes(tail, &stream)
        case .bmp:
            var result = core + bytes(gap, &stream)
            let size = little(result.count, 4)
            result.replaceSubrange(2..<6, with: size)  // bfSize
            return result
        default:
            return core + bytes(gap, &stream)
        }
    }

    /// The offset just after the first SOFn segment of a JPEG (markers walked from SOI), or nil.
    static func jpegFrameEnd(_ jpeg: [UInt8]) -> Int? {
        var index = 2
        while index + 4 <= jpeg.count, jpeg[index] == 0xFF {
            let marker = jpeg[index + 1]
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) {
                index += 2
                continue
            }
            if marker == 0xD9 || marker == 0xDA { return nil }
            let length = Int(jpeg[index + 2]) << 8 | Int(jpeg[index + 3])
            guard length >= 2, index + 2 + length <= jpeg.count else { return nil }
            let isFrame = (0xC0...0xCF).contains(marker) && ![0xC4, 0xC8, 0xCC].contains(marker)
            index += 2 + length
            if isFrame { return index }
        }
        return nil
    }

    /// `total` bytes as blocks of `overhead + data` (data ≤ `maxData`), and a rest that cannot be a block.
    private static func split(_ total: Int, overhead: Int, maxData: Int) -> (data: [Int], tail: Int) {
        var left = total
        var sizes: [Int] = []
        while left >= overhead {
            var data = min(left - overhead, maxData)
            let rest = left - overhead - data
            if rest > 0, rest < overhead { data -= overhead - rest }  // never leave a rest that is not a block
            sizes.append(data)
            left -= overhead + data
        }
        return (sizes, left)
    }

    /// Comment extensions (`21 FE`, sub-blocks of ≤ 255, `00`) of the given total length: the data lengths.
    private static func gifComments(_ total: Int) -> (data: [Int], tail: Int) {
        func dataLength(for size: Int) -> Int? {
            let rest = size - 3
            guard rest >= 0 else { return nil }
            let blocks = (rest + 255) / 256
            let data = rest - blocks
            return data >= 0 && (data + 254) / 255 == blocks ? data : nil
        }
        if total < 3 { return ([], total) }
        if let data = dataLength(for: total) { return ([data], 0) }
        // a length no single extension has: an empty one first
        if let data = dataLength(for: total - 3) { return ([0, data], 0) }
        return ([], total)
    }

    private static func bytes(_ count: Int, _ stream: inout Pseudonymizer.Stream) -> [UInt8] {
        (0..<count).map { _ in stream.nextByte() }
    }

    /// Printable ASCII: the comment of a GIF is 7-bit text.
    private static func text(_ count: Int, _ stream: inout Pseudonymizer.Stream) -> [UInt8] {
        (0..<count).map { _ in 0x20 &+ stream.nextByte() % 95 }
    }

    // MARK: Binary helpers

    private static func pngChunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + data
        return big(data.count, 4) + body + big(Int(crc32(body)), 4)
    }

    private static func big(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - $0))) }
    }

    private static func little(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func bigEndian(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> Int {
        bytes[offset..<offset + width].reduce(0) { $0 << 8 | Int($1) }
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    /// ISO/IEC 15948 annex D (the CRC of PNG chunks).
    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        ~bytes.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}
