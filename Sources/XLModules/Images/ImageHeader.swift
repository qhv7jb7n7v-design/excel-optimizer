/// Pixel size and DPI from the header of a raster picture, without ImageIO (decision D-5): a port of
/// `measure()` of the A-03 reference. Nothing is decoded and nothing is allocated by what the file claims;
/// every read is bounds-checked, and a header that ends too early gives nil.
///
/// TIFF DPI (tags 282, 283, 296) is not read: a limitation of 0.1, the same as in the reference.
enum ImageHeader {
    struct Measurement: Equatable, Sendable {
        let pixelSize: PixelSize
        let dpi: DPI?
        /// BMP or TIFF without compression.
        let isUncompressed: Bool
    }

    static let maxPixels = 100_000_000
    static let maxSide = 65_535

    /// The bomb check (design 1.6 §1.3): before the size is used for anything else.
    static func isHuge(_ size: PixelSize) -> Bool {
        // the sides first: the product of two 32-bit sides does not fit in Int64
        size.width > maxSide || size.height > maxSide || size.width * size.height > maxPixels
    }

    /// A JPEG whose `SOF` gives no height: a `DNL` marker after the first scan does (ITU-T T.81 §B.2.5). The file
    /// is correct, and the height is not looked for.
    static func isHeightDeferred(_ format: ImageFormat, _ bytes: [UInt8]) -> Bool {
        guard format == .jpeg, let frame = jpeg(Reader(bytes: bytes)) else { return false }
        return frame.height == 0 && frame.width > 0
    }

    static func measure(_ format: ImageFormat, _ bytes: [UInt8]) -> Measurement? {
        let reader = Reader(bytes: bytes)
        let result: Raw? =
            switch format {
            case .png: png(reader)
            case .jpeg: jpeg(reader)
            case .gif: gif(reader)
            case .bmp: bmp(reader)
            case .tiff: tiff(reader)
            case .emf, .wmf, .emz, .wmz, .svg, .jpegXR, .unknown: nil
            }
        guard let result, result.width > 0, result.height > 0 else { return nil }
        return Measurement(
            pixelSize: PixelSize(width: result.width, height: result.height), dpi: result.dpi,
            isUncompressed: result.isUncompressed)
    }

    private struct Raw {
        var width = 0
        var height = 0
        var dpi: DPI?
        var isUncompressed = false
    }

    private struct Reader {
        let bytes: [UInt8]

        var count: Int { bytes.count }

        func byte(_ offset: Int) -> UInt8? {
            offset >= 0 && offset < count ? bytes[offset] : nil
        }

        func matches(_ text: String, at offset: Int) -> Bool {
            offset >= 0 && offset < count && bytes[offset...].starts(with: text.utf8)
        }

        func unsigned(_ offset: Int, _ width: Int, bigEndian: Bool) -> Int? {
            guard offset >= 0, offset <= count - width else { return nil }
            var value = 0
            for index in 0..<width {
                value = value << 8 | Int(bytes[offset + (bigEndian ? index : width - 1 - index)])
            }
            return value
        }

        func signed32(_ offset: Int) -> Int? {
            unsigned(offset, 4, bigEndian: false).map { Int(Int32(bitPattern: UInt32(truncatingIfNeeded: $0))) }
        }
    }

    private static func dpi(_ x: Int, _ y: Int, scale: Double) -> DPI {
        DPI(x: Fixed1(rounding: Double(x) * scale), y: Fixed1(rounding: Double(y) * scale))
    }

    /// ISO/IEC 15948: `IHDR` (§11.2.2), then `pHYs` (§11.3.5.3) among the chunks before `IDAT`.
    private static func png(_ reader: Reader) -> Raw? {
        guard reader.matches("IHDR", at: 12), let width = reader.unsigned(16, 4, bigEndian: true),
            let height = reader.unsigned(20, 4, bigEndian: true)
        else { return nil }
        var result = Raw(width: width, height: height)
        var offset = 8
        while offset <= reader.count - 8, let length = reader.unsigned(offset, 4, bigEndian: true) {
            if reader.matches("IDAT", at: offset + 4) { break }
            if reader.matches("pHYs", at: offset + 4) {
                guard let x = reader.unsigned(offset + 8, 4, bigEndian: true),
                    let y = reader.unsigned(offset + 12, 4, bigEndian: true), let unit = reader.byte(offset + 16)
                else { break }  // cut by the end of the prefix: the size is known, the density is not
                if unit == 1 { result.dpi = dpi(x, y, scale: 0.0254) }
            }
            offset += 12 + length
        }
        return result
    }

    /// ITU-T T.81 annex B: markers up to the first `SOFn`; density from the JFIF `APP0` segment.
    private static func jpeg(_ reader: Reader) -> Raw? {
        var offset = 2
        var density: DPI?
        while offset <= reader.count - 4, reader.byte(offset) == 0xFF, let marker = reader.byte(offset + 1) {
            if marker == 0xFF {
                offset += 1
                continue
            }
            if marker == 0x01 || (0xD0...0xD8).contains(marker) {
                offset += 2
                continue
            }
            guard let length = reader.unsigned(offset + 2, 2, bigEndian: true) else { return nil }
            if marker == 0xE0, reader.matches("JFIF\0", at: offset + 4) {
                guard let unit = reader.byte(offset + 11),
                    let x = reader.unsigned(offset + 12, 2, bigEndian: true),
                    let y = reader.unsigned(offset + 14, 2, bigEndian: true)
                else { return nil }
                if unit == 1 || unit == 2 { density = dpi(x, y, scale: unit == 1 ? 1 : 2.54) }
            }
            if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
                guard let height = reader.unsigned(offset + 5, 2, bigEndian: true),
                    let width = reader.unsigned(offset + 7, 2, bigEndian: true)
                else { return nil }
                return Raw(width: width, height: height, dpi: density)
            }
            if marker == 0xDA { break }
            offset += 2 + length
        }
        return nil
    }

    /// GIF89a §18, Logical Screen Descriptor.
    private static func gif(_ reader: Reader) -> Raw? {
        guard let width = reader.unsigned(6, 2, bigEndian: false),
            let height = reader.unsigned(8, 2, bigEndian: false)
        else { return nil }
        return Raw(width: width, height: height)
    }

    /// `BITMAPCOREHEADER` or `BITMAPINFOHEADER` and later; compression 0 and 3 store the pixels as they are
    /// (MS-WMF §2.2.2.3, not verified).
    private static func bmp(_ reader: Reader) -> Raw? {
        guard let headerSize = reader.unsigned(14, 4, bigEndian: false) else { return nil }
        if headerSize == 12 {
            guard let width = reader.unsigned(18, 2, bigEndian: false),
                let height = reader.unsigned(20, 2, bigEndian: false)
            else { return nil }
            return Raw(width: width, height: height, isUncompressed: true)
        }
        guard let width = reader.signed32(18), let height = reader.signed32(22),
            let compression = reader.unsigned(30, 4, bigEndian: false), let x = reader.signed32(38),
            let y = reader.signed32(42)
        else { return nil }
        return Raw(
            width: abs(width), height: abs(height), dpi: x > 0 && y > 0 ? dpi(x, y, scale: 0.0254) : nil,
            isUncompressed: compression == 0 || compression == 3)
    }

    /// TIFF 6.0 §2 and §8: tags 256 (width), 257 (height) and 259 (compression) of the first IFD.
    private static func tiff(_ reader: Reader) -> Raw? {
        let bigEndian = !reader.matches("II", at: 0)
        guard let directory = reader.unsigned(4, 4, bigEndian: bigEndian),
            let entries = reader.unsigned(directory, 2, bigEndian: bigEndian)
        else { return nil }
        var width: Int?
        var height: Int?
        var compression = 1
        for index in 0..<entries {
            let entry = directory + 2 + 12 * index
            guard entry <= reader.count - 12, let tag = reader.unsigned(entry, 2, bigEndian: bigEndian),
                let type = reader.unsigned(entry + 2, 2, bigEndian: bigEndian)
            else { return nil }
            // one SHORT or LONG, stored in the value field itself; with a greater count the field is an offset
            guard type == 3 || type == 4, reader.unsigned(entry + 4, 4, bigEndian: bigEndian) == 1,
                let value = reader.unsigned(entry + 8, type == 3 ? 2 : 4, bigEndian: bigEndian)
            else { continue }
            if tag == 256 { width = value }
            if tag == 257 { height = value }
            if tag == 259 { compression = value }
        }
        guard let width, let height else { return nil }
        return Raw(width: width, height: height, isUncompressed: compression == 1)
    }
}
