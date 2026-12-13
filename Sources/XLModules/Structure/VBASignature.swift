/// Whether `vbaProject.bin` starts as a compound file ([MS-OVBA] §2.2, [MS-CFB] §2.2). Nothing else of the
/// project is read.
enum VBASignature {
    static let length: Int64 = 8
    private static let magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

    /// `source` yields at most `length` bytes of the part.
    static func isCompoundFile(_ source: some ByteSource) throws(PartReadError) -> Bool {
        var head = [UInt8](repeating: 0, count: Int(length))
        var filled = 0
        while filled < head.count {
            var outcome: Result<Int, PartReadError> = .success(0)
            head.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(
                        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled...])))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count = try outcome.get()
            if count == 0 { break }
            filled += count
        }
        return Array(head[..<filled]) == magic
    }
}
