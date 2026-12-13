/// The format of an image by its first bytes and by its content type (techcard A-03, 2.3).
enum ImageSignature {
    /// SVG has no magic number: its root element is looked for in this many bytes (design 1.6 §1.3).
    static let svgWindow = 4 << 10

    static let rasterFormats: Set<ImageFormat> = [.png, .jpeg, .gif, .bmp, .tiff]

    private static let contentTypes: [String: ImageFormat] = [
        "image/png": .png, "image/jpeg": .jpeg, "image/jpg": .jpeg, "image/pjpeg": .jpeg, "image/gif": .gif,
        "image/bmp": .bmp, "image/x-bmp": .bmp, "image/x-ms-bmp": .bmp, "image/tiff": .tiff,
        "image/x-emf": .emf, "image/emf": .emf, "image/x-wmf": .wmf, "image/wmf": .wmf,
        "image/x-emz": .emz, "image/x-wmz": .wmz, "image/svg+xml": .svg, "image/vnd.ms-photo": .jpegXR,
    ]

    static func format(contentType: String?) -> ImageFormat? {
        contentType.flatMap { contentTypes[$0.lowercased()] }
    }

    private static let magics: [(bytes: [UInt8], format: ImageFormat)] = [
        ([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], .png),  // ISO/IEC 15948 §5.2
        ([0xFF, 0xD8, 0xFF], .jpeg),  // ITU-T T.81, annex B
        (Array("GIF87a".utf8), .gif), (Array("GIF89a".utf8), .gif),
        (Array("BM".utf8), .bmp),
        ([0x49, 0x49, 0x2A, 0x00], .tiff), ([0x4D, 0x4D, 0x00, 0x2A], .tiff),  // TIFF 6.0 §2
        ([0xD7, 0xCD, 0xC6, 0x9A], .wmf),  // MS-WMF §2.3.2.3, placeable
        ([0x01, 0x00, 0x09, 0x00], .wmf), ([0x02, 0x00, 0x09, 0x00], .wmf),  // MS-WMF §2.3.2.2
        ([0x1F, 0x8B], .emz),  // gzip: EMZ or WMZ, the content type tells
        ([0x49, 0x49, 0xBC], .jpegXR),  // not verified
    ]

    static func format(of bytes: [UInt8]) -> ImageFormat {
        // MS-EMF §2.3.4.2: the first record is EMR_HEADER, " EMF" at offset 40. It starts like no other magic.
        if bytes.starts(with: [0x01, 0x00, 0x00, 0x00]), bytes.dropFirst(40).prefix(4).elementsEqual(" EMF".utf8) {
            return .emf
        }
        for magic in magics where bytes.starts(with: magic.bytes) { return magic.format }
        return isSVG(bytes) ? .svg : .unknown
    }

    /// The first element is `svg`, with or without a prefix; BOM, declarations and comments are skipped.
    /// A heuristic, not an XML parse: a wrong answer only mislabels the format.
    private static func isSVG(_ bytes: [UInt8]) -> Bool {
        let window = bytes.prefix(svgWindow)
        var index = window.startIndex
        let end = window.endIndex
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
        func matches(_ text: String, at position: Int) -> Bool {
            window[position...].starts(with: text.utf8)
        }
        while index < end, isSpace(window[index]) || [0xEF, 0xBB, 0xBF].contains(window[index]) { index += 1 }
        while index < end, matches("<?", at: index) || matches("<!", at: index) {
            let terminator = Array((matches("<!--", at: index) ? "-->" : ">").utf8)
            var close = index
            while close < end, !window[close...].starts(with: terminator) { close += 1 }
            guard close < end else { return false }
            index = close + terminator.count
            while index < end, isSpace(window[index]) { index += 1 }
        }
        guard index < end, window[index] == UInt8(ascii: "<") else { return false }
        index += 1
        func isNameByte(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
                || (byte < 0x80 && (Character(UnicodeScalar(byte)).isLetter || Character(UnicodeScalar(byte)).isNumber))
        }
        var nameEnd = index
        while nameEnd < end, isNameByte(window[nameEnd]) { nameEnd += 1 }
        if nameEnd > index, nameEnd < end, window[nameEnd] == UInt8(ascii: ":") { index = nameEnd + 1 }
        guard matches("svg", at: index), index + 3 < end else { return false }
        let after = window[index + 3]
        return isSpace(after) || after == UInt8(ascii: ">") || after == UInt8(ascii: "/")
    }
}
