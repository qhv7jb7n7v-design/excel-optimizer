import Testing

@testable import XLPackage

private func records(_ bytes: [UInt8]) throws(PartReadError) -> [(UInt16, [UInt8])] {
    var reader = XLSBRecordReader(MemoryByteSource(bytes), maxRecordBytes: 1 << 20)
    var result: [(UInt16, [UInt8])] = []
    while let record = try reader.next() { result.append((record.type, record.payload)) }
    return result
}

@Suite struct XLSBRecordReaderTests {
    @Test func typesAndSizesOfOneAndTwoBytes() throws {
        let found = try records([0x05, 0x01, 0xAA, 0x9C, 0x01, 0x81, 0x00, 0xBB])
        #expect(found.map(\.0) == [5, 156])
        #expect(found.map(\.1) == [[0xAA], [0xBB]])
    }

    /// A third type byte or a fifth size byte does not exist; a record that the part cuts short.
    @Test(
        arguments: [
            [0x85, 0x81, 0x00], [0x05, 0x80, 0x80, 0x80, 0x80], [0x05, 0x02, 0xAA], [0x85],
        ] as [[UInt8]])
    func damagedRecords(bytes: [UInt8]) {
        #expect(throws: PartReadError.sizeMismatch) { try records(bytes) }
    }
}
