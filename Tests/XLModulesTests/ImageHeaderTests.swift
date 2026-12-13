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
