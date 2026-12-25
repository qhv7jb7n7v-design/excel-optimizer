/// What the first bytes of a part say it is. Its name, its content type and the relationship to it may be wrong, so
/// none of them is a reason to pass a part over. L2 has a list of its own (`L2KnownBytes`), and a test compares them.
enum KnownBytes {
    /// So many of the first bytes are enough for each of these.
    static let length = 80

    /// A picture: nobody writes a name of the workbook there.
    static func isPicture(_ head: [UInt8]) -> Bool {
        if pictures.contains(where: { head.starts(with: $0) }) { return true }
        if head.starts(with: [1, 0, 0, 0]) { return head.dropFirst(40).starts(with: " EMF".utf8) }
        if head.starts(with: "RIFF".utf8) { return head.dropFirst(8).starts(with: "WEBP".utf8) }
        // two letters are too little: the reserved fields are zero, and one of the known headers follows
        guard head.starts(with: "BM".utf8), head.count >= 18 else { return false }
        return head[6..<10].allSatisfy { $0 == 0 } && [12, 40, 52, 56, 64, 108, 124].contains(head[14])
            && head[15..<18].allSatisfy { $0 == 0 }
    }

    /// Compressed, so no name could be found in it: a package in the package (another document, with names of its
    /// own) and the store of the data model. The connections of the model stand in XML.
    static func isPacked(_ head: [UInt8]) -> Bool { packed.contains { head.starts(with: $0) } }

    /// An OLE object, macros or the state of a control.
    static func isCompoundFile(_ head: [UInt8]) -> Bool {
        head.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    }

    /// `DEVMODE`: the version of the structure, 4.x, after the name of the device, and the size of the public fields.
    static func isDevmode(_ head: [UInt8]) -> Bool {
        guard head.count >= 72, head[65] == 4 else { return false }
        return (72...1024).contains(Int(head[68]) | Int(head[69]) << 8)
    }

    /// PNG, JPEG, GIF, TIFF, HD Photo, WMF with the placeable header and without it, EMF or WMF in gzip, PDF (a
    /// picture on a Mac), glTF (a 3D model).
    private static let pictures: [[UInt8]] = [
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], [0xFF, 0xD8, 0xFF], Array("GIF8".utf8),
        [0x49, 0x49, 0x2A, 0], [0x4D, 0x4D, 0, 0x2A], [0x49, 0x49, 0xBC, 1], [0xD7, 0xCD, 0xC6, 0x9A],
        [1, 0, 9, 0, 0], [2, 0, 9, 0, 0], [0x1F, 0x8B, 8], Array("%PDF-".utf8), Array("glTF".utf8),
    ]

    private static let packed: [[UInt8]] = [
        [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6],
        [0xFF, 0xFE] + "STREAM_STORAGE_SIGNATURE_)".utf8.flatMap { [$0, 0] },
    ]
}
