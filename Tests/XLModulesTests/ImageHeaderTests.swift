import Testing

@testable import XLModules

// Design 1.6 T5: the own header parser (D-5), its bomb check and mutations of its input.

private func big(_ value: Int, _ width: Int) -> [UInt8] {
    (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

private func little(_ value: Int, _ width: Int) -> [UInt8] {
    (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

private func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

private func pngChunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
    big(data.count, 4) + ascii(type) + data + [0, 0, 0, 0]
}

private func png(_ width: Int, _ height: Int, chunks: [UInt8] = []) -> [UInt8] {
    [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        + pngChunk("IHDR", big(width, 4) + big(height, 4) + [8, 2, 0, 0, 0]) + chunks + pngChunk("IDAT", [0])
}

private func jpeg(_ width: Int, _ height: Int, unit: Int = 1, density: Int = 96) -> [UInt8] {
    let jfif = ascii("JFIF\0") + [1, 2, UInt8(unit)] + big(density, 2) + big(density, 2) + [0, 0]
    return [0xFF, 0xD8, 0xFF, 0xE0] + big(jfif.count + 2, 2) + jfif
        + [0xFF, 0xC0] + big(11, 2) + [8] + big(height, 2) + big(width, 2) + [1, 1, 0x11, 0]
}

private func gif(_ width: Int, _ height: Int) -> [UInt8] {
    ascii("GIF89a") + little(width, 2) + little(height, 2) + [0, 0, 0]
}

private func bmp(_ width: Int, _ height: Int, compression: Int = 0) -> [UInt8] {
    ascii("BM") + little(0, 12) + little(40, 4) + little(width, 4) + little(height, 4) + little(1, 2) + little(24, 2)
        + little(compression, 4) + little(0, 4) + little(3780, 4) + little(3780, 4) + little(0, 8)
}

private func coreBMP(_ width: Int, _ height: Int) -> [UInt8] {
    ascii("BM") + little(0, 12) + little(12, 4) + little(width, 2) + little(height, 2) + little(1, 2) + little(24, 2)
}

private func tiff(_ width: Int, _ height: Int, bigEndian: Bool = false, compression: Int = 1) -> [UInt8] {
    let number = bigEndian ? big : little
    func entry(_ tag: Int, _ type: Int, _ value: Int) -> [UInt8] {
        number(tag, 2) + number(type, 2) + number(1, 4)
            + (type == 3 ? number(value, 2) + [0, 0] : number(value, 4))
    }
    return ascii(bigEndian ? "MM" : "II") + number(42, 2) + number(8, 4) + number(3, 2) + entry(256, 4, width)
        + entry(257, 4, height) + entry(259, 3, compression) + number(0, 4)
}

private let samples: [(format: ImageFormat, bytes: [UInt8])] = [
    (.png, png(200, 100, chunks: pngChunk("pHYs", big(3780, 4) + big(3780, 4) + [1]))),
    (.jpeg, jpeg(200, 100)), (.gif, gif(200, 100)), (.bmp, bmp(200, 100)), (.bmp, coreBMP(200, 100)),
    (.tiff, tiff(200, 100)), (.tiff, tiff(200, 100, bigEndian: true)),
]

/// A small deterministic generator, so that a failure repeats.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct ImageHeaderTests {
    @Test func readsTheSizeOfEveryRasterFormat() {
        for sample in samples {
            #expect(ImageSignature.format(of: sample.bytes) == sample.format)
            #expect(
                ImageHeader.measure(sample.format, sample.bytes)?.pixelSize == PixelSize(width: 200, height: 100),
                "\(sample.format)")
        }
    }

    @Test func readsDPIWhereTheFileStatesIt() {
        let dpi96 = DPI(x: Fixed1(rounding: 96), y: Fixed1(rounding: 96))
        #expect(ImageHeader.measure(.png, samples[0].bytes)?.dpi == dpi96)
        #expect(ImageHeader.measure(.jpeg, jpeg(1, 1))?.dpi == dpi96)
        #expect(ImageHeader.measure(.bmp, bmp(1, 1))?.dpi == dpi96)
        #expect(ImageHeader.measure(.jpeg, jpeg(1, 1, unit: 2, density: 100))?.dpi?.x == Fixed1(rounding: 254))
        #expect(ImageHeader.measure(.jpeg, jpeg(1, 1, unit: 0))?.dpi == nil)  // an aspect ratio, not a density
        #expect(ImageHeader.measure(.png, png(1, 1))?.dpi == nil)
        #expect(ImageHeader.measure(.gif, gif(1, 1))?.dpi == nil)
        #expect(ImageHeader.measure(.tiff, tiff(1, 1))?.dpi == nil)  // limitation of 0.1
    }

    @Test func tellsUncompressedBitmaps() {
        #expect(ImageHeader.measure(.bmp, bmp(1, 1))?.isUncompressed == true)
        #expect(ImageHeader.measure(.bmp, bmp(1, 1, compression: 1))?.isUncompressed == false)
        #expect(ImageHeader.measure(.bmp, coreBMP(1, 1))?.isUncompressed == true)
        #expect(ImageHeader.measure(.tiff, tiff(1, 1))?.isUncompressed == true)
        #expect(ImageHeader.measure(.tiff, tiff(1, 1, compression: 5))?.isUncompressed == false)
        #expect(ImageHeader.measure(.png, png(1, 1))?.isUncompressed == false)
    }

    @Test func bottomUpAndTopDownBitmapsHaveTheSameSize() {
        #expect(ImageHeader.measure(.bmp, bmp(20, -10))?.pixelSize == PixelSize(width: 20, height: 10))
        #expect(ImageHeader.measure(.bmp, bmp(20, Int(Int32.min)))?.pixelSize.height == 1 << 31)
    }

    @Test func zeroSizeIsUnreadable() {
        for bytes in [png(0, 1), png(1, 0)] { #expect(ImageHeader.measure(.png, bytes) == nil) }
        #expect(ImageHeader.measure(.gif, gif(0, 0)) == nil)
    }

    @Test func bombs() {
        #expect(!ImageHeader.isHuge(PixelSize(width: 10_000, height: 10_000)))
        #expect(ImageHeader.isHuge(PixelSize(width: 10_001, height: 10_000)))
        #expect(!ImageHeader.isHuge(PixelSize(width: 65_535, height: 1)))
        #expect(ImageHeader.isHuge(PixelSize(width: 65_536, height: 1)))
        #expect(ImageHeader.isHuge(PixelSize(width: Int(UInt32.max), height: Int(UInt32.max))))
        for bytes in [png(Int(UInt32.max), Int(UInt32.max)), png(100_000, 100_000)] {
            let size = ImageHeader.measure(.png, bytes)?.pixelSize
            #expect(size.map(ImageHeader.isHuge) == true)
        }
        #expect(ImageHeader.measure(.tiff, tiff(100_000, 100_000))?.pixelSize.width == 100_000)
    }

    @Test func truncatedAnywhereGivesNilOrTheSameSize() {
        for sample in samples {
            for length in 0..<sample.bytes.count {
                let prefix = Array(sample.bytes[..<length])
                let size = ImageHeader.measure(sample.format, prefix)?.pixelSize
                #expect(
                    size == nil || size == PixelSize(width: 200, height: 100), "\(sample.format) cut at \(length)")
                _ = ImageSignature.format(of: prefix)
            }
        }
        #expect(ImageHeader.measure(.png, Array(png(5, 5).prefix(20))) == nil)
    }

    @Test func everyByteReplaced() {
        for sample in samples {
            for position in sample.bytes.indices {
                for value: UInt8 in [0x00, 0x01, 0x7F, 0x80, 0xFF] {
                    var bytes = sample.bytes
                    bytes[position] = value
                    let size = ImageHeader.measure(sample.format, bytes)?.pixelSize
                    #expect(size == nil || (size?.width ?? 0) > 0)
                    _ = ImageSignature.format(of: bytes)
                }
            }
        }
    }

    @Test func hostileLengthsAndOffsets() {
        let hugeChunk = Array(png(1, 1).prefix(33)) + big(Int(UInt32.max), 4) + ascii("tEXt")
        #expect(ImageHeader.measure(.png, hugeChunk)?.pixelSize == PixelSize(width: 1, height: 1))
        #expect(ImageHeader.measure(.jpeg, [0xFF, 0xD8, 0xFF, 0xE1, 0, 0, 0xFF, 0xD9]) == nil)
        #expect(ImageHeader.measure(.jpeg, [0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, 0, 0]) == nil)
        #expect(ImageHeader.measure(.jpeg, [0xFF, 0xD8] + [UInt8](repeating: 0xFF, count: 4096)) == nil)
        #expect(ImageHeader.measure(.tiff, ascii("II") + little(42, 2) + little(Int(UInt32.max), 4)) == nil)
        #expect(ImageHeader.measure(.tiff, ascii("II") + little(42, 2) + little(8, 4) + little(0xFFFF, 2)) == nil)
    }

    private func frame(_ marker: UInt8, width: Int, height: Int) -> [UInt8] {
        [0xFF, marker] + big(11, 2) + [8] + big(height, 2) + big(width, 2) + [1, 1, 0x11, 0]
    }

    @Test func jpegMarkersBeforeTheFrame() {
        let start: [UInt8] = [0xFF, 0xD8]
        let size = PixelSize(width: 20, height: 10)
        let fill: [UInt8] = [0xFF, 0xFF, 0xFF]
        let standalone: [UInt8] = [0xFF, 0x01, 0xFF, 0xD0, 0xFF, 0xD7]  // TEM, RST0, RST7
        for before in [fill, standalone] {
            let bytes = start + before + frame(0xC0, width: 20, height: 10)
            #expect(ImageHeader.measure(.jpeg, bytes)?.pixelSize == size)
        }
        #expect(ImageHeader.measure(.jpeg, start + frame(0xC2, width: 20, height: 10))?.pixelSize == size)
        for length in [0, 1] {
            let bytes = start + [0xFF, 0xE1] + big(length, 2) + frame(0xC0, width: 20, height: 10)
            #expect(ImageHeader.measure(.jpeg, bytes) == nil, "segment of length \(length)")
        }
    }

    @Test func aJpegHeightGivenByDNLIsNotAnError() {
        let bytes: [UInt8] = [0xFF, 0xD8] + frame(0xC0, width: 20, height: 0)
        #expect(ImageHeader.measure(.jpeg, bytes) == nil)
        #expect(ImageHeader.isHeightDeferred(.jpeg, bytes))
        #expect(!ImageHeader.isHeightDeferred(.jpeg, [0xFF, 0xD8] + frame(0xC0, width: 0, height: 0)))
        #expect(!ImageHeader.isHeightDeferred(.png, bytes))
    }

    @Test func aFrameBeyondThePrefixIsNotFound() {
        let segment = [0xFF, 0xE1] + big(0xFFFF, 2) + [UInt8](repeating: 0, count: 0xFFFD)
        let bytes =
            [0xFF, 0xD8] + [[UInt8]](repeating: segment, count: 17).flatMap { $0 }
            + frame(0xC0, width: 20, height: 10)
        #expect(bytes.count > ImagePartReader.prefixBytes)
        #expect(ImageHeader.measure(.jpeg, Array(bytes.prefix(ImagePartReader.prefixBytes))) == nil)
    }

    @Test func pngDensity() {
        let phys = pngChunk("pHYs", big(3780, 4) + big(3780, 4) + [1])
        let whole = png(20, 10, chunks: phys)
        // the end of the prefix inside `pHYs`: the size stays
        let cut = Array(whole.prefix(33 + 12))
        #expect(ImageHeader.measure(.png, cut)?.pixelSize == PixelSize(width: 20, height: 10))
        #expect(ImageHeader.measure(.png, cut)?.dpi == nil)
        #expect(ImageHeader.measure(.png, png(20, 10, chunks: pngChunk("IDAT", [0]) + phys))?.dpi == nil)
        let noUnit = pngChunk("pHYs", big(3780, 4) + big(3780, 4) + [0])
        #expect(ImageHeader.measure(.png, png(20, 10, chunks: noUnit))?.dpi == nil)
    }

    private func tiffDirectory(_ entries: [(tag: Int, type: Int, count: Int, value: Int)]) -> [UInt8] {
        var body: [UInt8] = []
        for entry in entries {
            body += little(entry.tag, 2)
            body += little(entry.type, 2)
            body += little(entry.count, 4)
            if entry.type == 3 {
                body += little(entry.value, 2) + [0, 0]
            } else {
                body += little(entry.value, 4)
            }
        }
        var bytes = ascii("II") + little(42, 2)
        bytes += little(8, 4) + little(entries.count, 2)
        return bytes + body + little(0, 4)
    }

    @Test func tiffDirectories() {
        let height = (tag: 257, type: 4, count: 1, value: 10)
        // three SHORTs do not fit in the value field: it is an offset, not a width
        #expect(ImageHeader.measure(.tiff, tiffDirectory([(256, 3, 3, 20), height])) == nil)
        #expect(ImageHeader.measure(.tiff, tiffDirectory([(256, 4, 2, 20), height])) == nil)
        let repeated = tiffDirectory([(256, 4, 1, 20), (256, 4, 1, 30), height])
        #expect(ImageHeader.measure(.tiff, repeated)?.pixelSize == PixelSize(width: 30, height: 10))
        let short = ascii("II") + little(42, 2) + little(8, 4) + little(0xFFFF, 2) + [0, 0, 0]
        #expect(ImageHeader.measure(.tiff, short) == nil)
        #expect(ImageHeader.measure(.tiff, ascii("II") + little(42, 2) + little(1_000, 4)) == nil)
        let bigTIFF = ascii("II") + little(43, 2) + little(8, 2) + little(0, 10)
        #expect(ImageSignature.format(of: bigTIFF) == .unknown)
    }

    @Test(arguments: [12, 40, 64, 124])
    func bmpHeaders(headerSize: Int) {
        let size = PixelSize(width: 20, height: 10)
        var bytes = ascii("BM") + little(0, 12) + little(headerSize, 4)
        if headerSize == 12 {
            bytes += little(20, 2) + little(10, 2) + little(1, 2) + little(24, 2)
        } else {
            bytes += little(20, 4) + little(10, 4) + little(1, 2) + little(24, 2) + little(0, 4) + little(0, 4)
            bytes += little(-3780, 4) + little(-3780, 4) + [UInt8](repeating: 0, count: headerSize - 32)
        }
        let measured = ImageHeader.measure(.bmp, bytes)
        #expect(measured?.pixelSize == size)
        #expect(measured?.dpi == nil)  // a negative density is no density
    }

    @Test func aWidthOfTheLeastInt32IsHuge() {
        let size = ImageHeader.measure(.bmp, bmp(Int(Int32.min), 10))?.pixelSize
        #expect(size?.width == 1 << 31)
        #expect(size.map(ImageHeader.isHuge) == true)
    }

    @Test func svgAtTheEdges() {
        let start = "\u{FEFF}<?xml version=\"1.0\"?><!-- c -->"
        #expect(ImageSignature.format(of: ascii(start + "<svg:svg>")) == .svg)
        #expect(ImageSignature.format(of: ascii("<svgfoo/>")) == .unknown)
        #expect(ImageSignature.format(of: ascii("<!-- never closed <svg/>")) == .unknown)
        // the name ends at the last byte of the window: what follows it is not seen
        let padding = String(repeating: " ", count: ImageSignature.svgWindow - 4)
        #expect(ImageSignature.format(of: ascii(padding + "<svg>")) == .unknown)
        #expect(ImageSignature.format(of: ascii(String(padding.dropLast()) + "<svg>")) == .svg)
    }

    @Test func garbageBehindEveryMagicNumber() {
        let magics: [[UInt8]] = [
            [], [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], [0xFF, 0xD8, 0xFF], ascii("GIF89a"), ascii("BM"),
            ascii("II*\0"), ascii("MM\0*"), ascii("<?xml"), ascii("<!--"),
        ]
        var random = SplitMix(state: 16)
        for _ in 0..<2_000 {
            for magic in magics {
                let count = Int.random(in: 0...128, using: &random)
                let bytes = magic + (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) }
                _ = ImageSignature.format(of: bytes)
                for format: ImageFormat in [.png, .jpeg, .gif, .bmp, .tiff] {
                    let size = ImageHeader.measure(format, bytes)?.pixelSize
                    #expect(size == nil || (size?.width ?? 0) > 0)
                }
            }
        }
    }

    @Test func signatures() {
        var emf = little(1, 4) + [UInt8](repeating: 0, count: 36) + ascii(" EMF")
        #expect(ImageSignature.format(of: emf) == .emf)
        emf[40] = 0
        #expect(ImageSignature.format(of: emf) == .unknown)
        #expect(ImageSignature.format(of: [0xD7, 0xCD, 0xC6, 0x9A]) == .wmf)
        #expect(ImageSignature.format(of: [0x1F, 0x8B, 8]) == .emz)
        #expect(ImageSignature.format(of: []) == .unknown)
        for svg in [
            "<svg/>", "<svg xmlns=\"x\">", "\u{FEFF}<?xml version=\"1.0\"?>\n<!-- c > -->\n<s:svg >",
            "<!DOCTYPE svg PUBLIC \"a\" \"b\"><svg\t>",
        ] {
            #expect(ImageSignature.format(of: ascii(svg)) == .svg, "\(svg)")
        }
        for other in ["<svgx>", "<html><svg/>", "<?xml", "<!-- <svg/>", "svg", "<", "<svg"] {
            #expect(ImageSignature.format(of: ascii(other)) == .unknown, "\(other)")
        }
        let late = ascii("<!--" + String(repeating: " ", count: ImageSignature.svgWindow) + "--><svg/>")
        #expect(ImageSignature.format(of: late) == .unknown)
        #expect(ImageSignature.format(contentType: "IMAGE/PNG") == .png)
        #expect(ImageSignature.format(contentType: "application/xml") == nil)
    }
}
