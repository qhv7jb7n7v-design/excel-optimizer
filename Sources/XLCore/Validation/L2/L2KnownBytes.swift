/// What L2 takes a part for by its first bytes. A declaration never makes L2 pass a part over: the type, the name and the
/// relationship are the words of the file. The modules decide by a list of their own.
struct L2KnownBytes {
    enum Kind { case picture, packed, compound, unknown }

    private let head: [UInt8]

    init(_ head: some Sequence<UInt8>) { self.head = Array(head.prefix(80)) }

    /// `packed`: a package in the package, or the store of the data model. There is no text to be found in either.
    var kind: Kind {
        switch (byte(0), byte(1), byte(2), byte(3)) {
        case (0x89, 0x50, 0x4E, 0x47): says([0x0D, 0x0A, 0x1A, 0x0A], at: 4) ? .picture : .unknown  // PNG
        case (0xFF, 0xD8, 0xFF, _): .picture  // JPEG
        case (0x47, 0x49, 0x46, 0x38): .picture  // GIF
        case (0x49, 0x49, 0x2A, 0x00), (0x4D, 0x4D, 0x00, 0x2A), (0x49, 0x49, 0xBC, 0x01): .picture  // TIFF, HD Photo
        case (0xD7, 0xCD, 0xC6, 0x9A): .picture  // WMF with its placeable header
        case (0x01, 0x00, 0x09, 0x00), (0x02, 0x00, 0x09, 0x00): byte(4) == 0 ? .picture : .unknown  // and without it
        case (0x01, 0x00, 0x00, 0x00): says(" EMF".utf8, at: 40) ? .picture : .unknown
        case (0x1F, 0x8B, 0x08, _): .picture  // EMF and WMF in gzip
        case (0x67, 0x6C, 0x54, 0x46): .picture  // glTF
        case (0x25, 0x50, 0x44, 0x46): byte(4) == 0x2D ? .picture : .unknown  // PDF
        case (0x52, 0x49, 0x46, 0x46): says("WEBP".utf8, at: 8) ? .picture : .unknown
        case (0x42, 0x4D, _, _): isBitmap ? .picture : .unknown
        case (0x50, 0x4B, 0x03, 0x04), (0x50, 0x4B, 0x05, 0x06): .packed  // ZIP
        case (0xD0, 0xCF, 0x11, 0xE0): says([0xA1, 0xB1, 0x1A, 0xE1], at: 4) ? .compound : .unknown
        case (0xFF, 0xFE, _, _): isModel ? .packed : .unknown
        default: .unknown
        }
    }

    /// A `DEVMODE` of a printer: `dmSpecVersion` 4.x and a `dmSize` that can be.
    var isDevmode: Bool {
        guard let major = byte(65), major == 4, let low = byte(68), let high = byte(69) else { return false }
        let size = UInt16(high) << 8 | UInt16(low)
        return head.count >= 72 && size >= 72 && size <= 1024
    }

    /// The reserved fields are zero, and the header after them is as long as one of the known ones.
    private var isBitmap: Bool {
        let sizes: [UInt8] = [12, 40, 52, 56, 64, 108, 124]
        guard let size = byte(14), sizes.contains(size) else { return false }
        return says([0, 0, 0, 0], at: 6) && says([0, 0, 0], at: 15)
    }

    private var isModel: Bool {
        "STREAM_STORAGE_SIGNATURE_)".utf8.enumerated().allSatisfy { index, letter in
            byte(2 + 2 * index) == letter && byte(3 + 2 * index) == 0
        }
    }

    private func byte(_ index: Int) -> UInt8? { index < head.count ? head[index] : nil }

    private func says(_ bytes: some Sequence<UInt8>, at start: Int) -> Bool {
        head.dropFirst(start).starts(with: bytes)
    }
}
