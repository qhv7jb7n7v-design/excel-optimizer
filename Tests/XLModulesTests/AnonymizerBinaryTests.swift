import Crypto
import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

#if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

/// Design 2.6 T6: placeholders of pictures (L1-R3), the DEVMODE name, opaque content.
@Suite struct AnonymizerBinaryTests {
    static let key = SymmetricKey(data: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }))
    let pseudonymizer = Pseudonymizer(key: key)
    let part = PartName(rawValue: "/xl/media/image1.png")

    // MARK: Helpers

    private func run(_ original: [UInt8], _ body: (MemoryByteSource, MemorySink) throws(RewriteError) -> Void)
        throws(RewriteError) -> [UInt8]
    {
        let sink = MemorySink()
        try body(MemoryByteSource(original), sink)
        return sink.bytes
    }

    private func placeholder(_ original: [UInt8], key: Pseudonymizer? = nil) throws(RewriteError) -> [UInt8] {
        let used = key ?? pseudonymizer
        return try run(original) { source, sink throws(RewriteError) in
            try ImagePlaceholder.rewrite(part, from: source, to: sink, pseudonymizer: used)
        }
    }

    #if canImport(ImageIO)
        /// A noisy picture, so that no placeholder is longer than the original. The noise is the same on every run:
        /// an uncompressed BMP is as long as its placeholder, so two keys differ there only in the level of gray, one
        /// of 96, and a picture that is new each time would make them collide now and then.
        private func noisy(_ uti: String, width: Int = 64, height: Int = 48) -> [UInt8] {
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            var pixels = (0..<width * height * 4).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return UInt8(truncatingIfNeeded: state >> 56)
            }
            let image = pixels.withUnsafeMutableBytes { raw -> CGImage? in
                CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            }
            let data = NSMutableData()
            guard let image, let destination = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil)
            else { return [] }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            return [UInt8](data as Data)
        }

        static let formats: [(uti: String, format: ImageFormat)] = [
            ("public.png", .png), ("public.jpeg", .jpeg), ("com.compuserve.gif", .gif),
            ("com.microsoft.bmp", .bmp), ("public.tiff", .tiff),
        ]

        @Test(arguments: formats) func placeholderKeepsFormatSizeAndLength(_ item: (uti: String, format: ImageFormat))
            throws
        {
            let original = noisy(item.uti)
            #expect(ImageSignature.format(of: original) == item.format)
            let result = try placeholder(original)
            #expect(result.count == original.count)
            #expect(ImagePlaceholder.verify(original: original, result: result))
            #expect(ImageSignature.format(of: result) == item.format)
            #expect(ImageHeader.measure(item.format, result)?.pixelSize == PixelSize(width: 64, height: 48))
            #expect(result != original)
            // the content is gone: the picture is not the original's, in the part that is not a header
            let overlap = zip(original.suffix(512), result.suffix(512)).filter { $0 == $1 }.count
            #expect(overlap < 400)
        }

        @Test(arguments: formats) func placeholderOfTheFormatIsDecodable(_ item: (uti: String, format: ImageFormat))
            throws
        {
            let result = try placeholder(noisy(item.uti))
            let source = CGImageSourceCreateWithData(Data(result) as CFData, nil)
            #expect(source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } != nil)
        }

        @Test(arguments: formats) func theSameKeyGivesTheSameBytes(_ item: (uti: String, format: ImageFormat)) throws {
            let original = noisy(item.uti)
            let first = try placeholder(original)
            #expect(try placeholder(original) == first)
            let other = Pseudonymizer(key: SymmetricKey(data: Data(repeating: 9, count: 32)))
            #expect(try placeholder(original, key: other) != first)
        }
    #endif

    // MARK: Fillers

    /// A header without data, as long as asked: the placeholder must fit exactly (and not through ImageIO).
    @Test(arguments: [
        ImageFormat.png, .jpeg, .gif, .bmp, .tiff,
    ]) func everyGapIsFilledToTheExactLength(_ format: ImageFormat) throws {
        let size = PixelSize(width: 3000, height: 2000)
        let base = try #require(minimalForTests(format, size))
        for extra in [0, 1, 2, 3, 4, 5, 11, 12, 13, 14, 255, 256, 257, 258, 259, 260, 261, 70_000, 140_000] {
            let original = base + [UInt8](repeating: 0x5A, count: extra)
            let result = try placeholder(original)
            #expect(result.count == original.count, "\(format) +\(extra)")
            #expect(ImagePlaceholder.verify(original: original, result: result), "\(format) +\(extra)")
        }
    }

    /// The placeholder drawn by ImageIO is longer than a tiny original: the header takes its place.
    @Test func aPlaceholderLongerThanTheOriginalBecomesAHeader() throws {
        let original =
            try #require(minimalForTests(.png, PixelSize(width: 3000, height: 3000))) + [UInt8](repeating: 1, count: 15)
        let result = try placeholder(original)
        #expect(result.count == original.count)
        #expect(ImagePlaceholder.verify(original: original, result: result))
    }

    @Test func aPartTooShortForAHeaderIsRefused() {
        let original = Array([UInt8](repeating: 0, count: 40))
        #expect(throws: RewriteError.unparseable) { try placeholder(original) }
        let png = Array(minimalForTests(.png, PixelSize(width: 10, height: 10))!.prefix(40))
        #expect(throws: RewriteError.unparseable) { try placeholder(png) }
    }

    // MARK: DEVMODE

    private func devmode(name: String, tail: [UInt8] = Array("PRIVATE-FORM".utf8)) -> [UInt8] {
        var units = Array(name.utf16)
        units += [UInt16](repeating: 0, count: 32 - units.count)
        var bytes = units.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
        bytes += (0..<200).map { UInt8(truncatingIfNeeded: $0) } + tail
        return bytes
    }

    @Test func devmodeChangesOnlyTheDeviceName() throws {
        let original = devmode(name: "\\\\SRV-BUH\\HP LaserJet 4050")
        let result = try run(original) { source, sink throws(RewriteError) in
            try Devmode.rewrite(
                PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), from: source,
                to: sink, pseudonymizer: pseudonymizer)
        }
        #expect(result.count == original.count)
        #expect(result.dropFirst(64) == original.dropFirst(64))
        #expect(result.prefix(64) != original.prefix(64))
        let units = (0..<32).map { UInt16(result[2 * $0]) | UInt16(result[2 * $0 + 1]) << 8 }
        let name = String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
        #expect(name.hasPrefix("\\\\") && name.contains("\\") && name.count == 26)
        #expect(!name.contains("SRV") && !name.contains("LaserJet"))
        // the same name, the same replacement
        let again = try run(original) { source, sink throws(RewriteError) in
            try Devmode.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        }
        #expect(again == result)
    }

    @Test func devmodeReplacesTheStaleTailOfTheNameBuffer() throws {
        var original = devmode(name: "Canon")
        for (index, unit) in "OldOffice".utf16.enumerated() {  // after the NUL, still inside the 32 characters
            original[2 * (8 + index)] = UInt8(unit)
        }
        let result = try run(original) { source, sink throws(RewriteError) in
            try Devmode.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        }
        let text = String(decoding: result.prefix(64).filter { $0 != 0 }, as: UTF8.self)
        #expect(!text.contains("Old") && !text.contains("Office") && !text.contains("Canon"))
        #expect(result.count == original.count)
    }

    @Test func devmodeOfShortPartsAndOddBytes() throws {
        for count in [0, 1, 2, 7, 30, 63, 64, 65] {
            let original = (0..<count).map { UInt8(0x41 + $0 % 26) }
            let result = try run(original) { source, sink throws(RewriteError) in
                try Devmode.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
            }
            #expect(result.count == count)
        }
    }

    @Test func devmodeKeepsTheLengthOfNamesWithOtherAlphabets() throws {
        let original = devmode(name: "Принтер бухгалтерии №5")
        let result = try run(original) { source, sink throws(RewriteError) in
            try Devmode.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        }
        #expect(result.count == original.count)
        #expect(result.dropFirst(64) == original.dropFirst(64))
    }

    // MARK: Opaque

    @Test func opaqueIsRefusedWithoutTheFlag() {
        let parts = [PartName(rawValue: "/xl/vbaProject.bin"), PartName(rawValue: "/xl/embeddings/oleObject1.bin")]
        #expect(throws: OpaqueRefusal(parts: parts.sorted())) { try Opaque.requireScrub(parts, scrub: false) }
        #expect(throws: Never.self) { try Opaque.requireScrub(parts, scrub: true) }
        #expect(throws: Never.self) { try Opaque.requireScrub([PartName](), scrub: false) }
    }

    @Test func opaqueFillerHasTheSameLengthAndNoContent() throws {
        for count in [0, 1, 31, 32, 33, 65_535, 65_536, 65_537, 200_000] {
            let original = [UInt8](repeating: 0x41, count: count)
            let result = try run(original) { source, sink throws(RewriteError) in
                try Opaque.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
            }
            #expect(result.count == count)
            if count > 64 { #expect(result.filter { $0 == 0x41 }.count < count / 20) }
        }
    }

    @Test func opaqueFillerDependsOnKeyAndPartAndRepeats() throws {
        let original = [UInt8](repeating: 7, count: 1000)
        func fill(_ name: String, _ used: Pseudonymizer) throws -> [UInt8] {
            try run(original) { source, sink throws(RewriteError) in
                try Opaque.rewrite(PartName(rawValue: name), from: source, to: sink, pseudonymizer: used)
            }
        }
        let first = try fill("/a.bin", pseudonymizer)
        #expect(try fill("/a.bin", pseudonymizer) == first)
        #expect(try fill("/b.bin", pseudonymizer) != first)
        #expect(try fill("/a.bin", Pseudonymizer(key: SymmetricKey(data: Data(repeating: 9, count: 32)))) != first)
    }

    // MARK: Test-only builders

    /// Header-only files, built apart from the production code.
    private func minimalForTests(_ format: ImageFormat, _ size: PixelSize) -> [UInt8]? {
        func be(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * (n - 1 - $0))) } }
        func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        let w = size.width
        let h = size.height
        switch format {
        case .png:  // the CRCs are not checked by the header reader
            return [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + be(13, 4) + Array("IHDR".utf8) + be(w, 4)
                + be(h, 4) + [8, 0, 0, 0, 0] + [0, 0, 0, 0] + be(0, 4) + Array("IEND".utf8) + [0, 0, 0, 0]
        case .jpeg:
            return [0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8] + be(h, 2) + be(w, 2) + [1, 1, 0x11, 0, 0xFF, 0xD9]
        case .gif:
            return Array("GIF89a".utf8) + le(w, 2) + le(h, 2) + [0, 0, 0, 0x3B]
        case .bmp:
            return Array("BM".utf8) + le(54, 4) + [0, 0, 0, 0] + le(54, 4) + le(40, 4) + le(w, 4) + le(h, 4)
                + le(1, 2) + le(24, 2) + [UInt8](repeating: 0, count: 24)
        case .tiff:
            return Array("II".utf8) + [0x2A, 0] + le(8, 4) + le(3, 2) + le(256, 2) + le(4, 2) + le(1, 4) + le(w, 4)
                + le(257, 2) + le(4, 2) + le(1, 4) + le(h, 4) + le(259, 2) + le(3, 2) + le(1, 4) + le(1, 4)
                + le(0, 4)
        default: return nil
        }
    }
}
