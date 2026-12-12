import Foundation
import Testing

@testable import XLPackage

func index(_ bytes: [UInt8], limits: ReadLimits = ReadLimits()) throws -> PackageIndex {
    try withTemporaryFile(bytes) { url in
        try ZipArchiveReader.read(ReadOnlyFile(url: url), limits: limits)
    }
}

/// Σ footprint + Σ archive records + Σ unaccounted == file size (A-01 §11).
func isBalanced(_ index: PackageIndex) -> Bool {
    index.entries.reduce(0) { $0 + $1.footprint } + index.archiveRecords.reduce(0) { $0 + $1.range.length }
        + index.unaccounted.reduce(0) { $0 + $1.length } == index.fileSize
}

/// Rebuilds every header from the raw model; stands in for the writer until 0.2 (decision R-1).
enum RawModelEncoder {
    static func local(_ header: LocalHeader) -> [UInt8] {
        var out: [UInt8] = []
        out.le32(ZipSignature.localHeader)
        for value in [header.versionNeeded, header.flags, header.method, header.time, header.date] {
            out.le16(value)
        }
        for value in [header.crc32, header.compressedSize, header.uncompressedSize] { out.le32(value) }
        out.le16(UInt16(header.name.count))
        out.le16(UInt16(header.extra.count))
        return out + header.name + header.extra
    }

    static func descriptor(_ descriptor: DataDescriptor) -> [UInt8] {
        var out: [UInt8] = []
        if descriptor.hasSignature { out.le32(ZipSignature.dataDescriptor) }
        out.le32(descriptor.crc32)
        for value in [descriptor.compressedSize, descriptor.uncompressedSize] {
            if descriptor.is64 { out.le64(value) } else { out.le32(UInt32(truncatingIfNeeded: value)) }
        }
        return out
    }

    static func central(_ header: CentralHeader) -> [UInt8] {
        var out: [UInt8] = []
        out.le32(ZipSignature.centralRecord)
        for value in [
            header.versionMadeBy, header.versionNeeded, header.flags, header.method, header.time, header.date,
        ] {
            out.le16(value)
        }
        for value in [header.crc32, header.compressedSize, header.uncompressedSize] { out.le32(value) }
        for count in [header.name.count, header.extra.count, header.comment.count] { out.le16(UInt16(count)) }
        out.le16(header.diskStart)
        out.le16(header.internalAttributes)
        out.le32(header.externalAttributes)
        out.le32(header.localOffset)
        return out + header.name + header.extra + header.comment
    }

    static func zip64End(_ record: Zip64End) -> [UInt8] {
        var out: [UInt8] = []
        out.le32(ZipSignature.zip64End)
        out.le64(record.recordSize)
        out.le16(record.versionMadeBy)
        out.le16(record.versionNeeded)
        out.le32(record.disk)
        out.le32(record.centralDisk)
        for value in [record.entriesOnDisk, record.entries, record.centralSize, record.centralOffset] {
            out.le64(value)
        }
        return out + record.extensible
    }

    static func locator(_ locator: Zip64Locator) -> [UInt8] {
        var out: [UInt8] = []
        out.le32(ZipSignature.zip64Locator)
        out.le32(locator.disk)
        out.le64(locator.recordOffset)
        out.le32(locator.totalDisks)
        return out
    }

    static func end(_ record: EndRecord) -> [UInt8] {
        var out: [UInt8] = []
        out.le32(ZipSignature.endRecord)
        for value in [record.disk, record.centralDisk, record.entriesOnDisk, record.entries] { out.le16(value) }
        out.le32(record.centralSize)
        out.le32(record.centralOffset)
        out.le16(UInt16(record.comment.count))
        return out + record.comment
    }

    /// (offset, expected bytes) of every header of the archive.
    static func pieces(_ archive: RawZipArchive) -> [(UInt64, [UInt8])] {
        var pieces: [(UInt64, [UInt8])] = []
        for entry in archive.entries {
            pieces.append((entry.localOffset, local(entry.local)))
            if let found = entry.descriptor {
                pieces.append((entry.dataOffset + entry.compressedSize, descriptor(found)))
            }
            pieces.append((entry.centralRecordOffset, central(entry.central)))
        }
        if let record = archive.zip64End { pieces.append((record.offset, zip64End(record))) }
        if let record = archive.zip64Locator { pieces.append((record.offset, locator(record))) }
        pieces.append((archive.end.offset, end(archive.end)))
        return pieces
    }
}

@Suite struct ZipFixtureLayoutTests {
    static let refused: [String: ZipStructureError] = [
        "neg_bzip2_method.xlsx": .unsupported(.compressionMethod),
        "neg_truncated_zip.xlsx": .corrupted(.endRecordNotFound),
        "neg_zip_entry_encrypted.xlsx": .unsupported(.encryptedEntry),
        "neg_overlapping_entries.xlsx": .corrupted(.localNameMismatch),
        "neg_duplicate_names_case.xlsx": .corrupted(.duplicatePartName),
        "neg_interleaved_pieces.xlsx": .unsupported(.interleavedPieces),
    ]

    @Test func layoutBalanceAndRawModelFidelity() throws {
        var checked = 0
        for url in try Fixtures.all() {
            let name = url.lastPathComponent
            let bytes = [UInt8](try Data(contentsOf: url))
            guard bytes.starts(with: [0x50, 0x4B]) else { continue }
            let file = try ReadOnlyFile(url: url)
            if let expected = Self.refused[name] {
                #expect(throws: expected, "\(name)") { try ZipArchiveReader.read(file, limits: ReadLimits()) }
                continue
            }
            let index = try ZipArchiveReader.read(file, limits: ReadLimits())
            #expect(isBalanced(index), "\(name)")
            for (offset, piece) in RawModelEncoder.pieces(index.raw) {
                let start = Int(offset)
                #expect(Array(bytes[start..<start + piece.count]) == piece, "\(name) at \(offset)")
            }
            checked += 1
        }
        #expect(checked > 70)
    }

    @Test(arguments: ["pos_gap_between_entries.xlsx", "pos_trailing_bytes.xlsx"])
    func unaccountedMatchesTheReference(name: String) throws {
        struct Expected: Decodable { let unaccounted: Int64? }
        let data = try Data(contentsOf: Fixtures.url("A-01/expected.json"))
        let expected = try JSONDecoder().decode([String: Expected].self, from: data)
        let file = try ReadOnlyFile(url: Fixtures.url("A-01/\(name)"))
        let index = try ZipArchiveReader.read(file, limits: ReadLimits())
        #expect(index.unaccounted.reduce(0) { $0 + $1.length } == expected[name]?.unaccounted)
    }

    @Test func backslashNames() throws {
        let file = try ReadOnlyFile(url: Fixtures.url("F-01/pos_xlsx_backslash_names.xlsx"))
        let index = try ZipArchiveReader.read(file, limits: ReadLimits())
        #expect(index.hasBackslashNames)
        #expect(index.parts.allSatisfy { !$0.rawValue.contains("\\") })
        #expect(index.entry(for: PartName(rawValue: "/XL/WORKBOOK.XML")) != nil)
    }
}

@Suite struct ZipLayoutTests {
    private let data = Array("<a>0123456789</a>".utf8)

    @Test(arguments: [
        (ZipBuilder.Descriptor.signed32, Int64(16)), (.unsigned32, 12), (.signed64, 24), (.unsigned64, 20),
    ])
    func dataDescriptorVariants(descriptor: ZipBuilder.Descriptor, length: Int64) throws {
        var first = ZipBuilder.Entry("a.xml", data, method: 8)
        first.descriptor = descriptor
        var last = ZipBuilder.Entry("b.xml", data)
        last.descriptor = descriptor
        let index = try index(ZipBuilder([first, last]).build())
        #expect(index.entries.map(\.dataDescriptorLength) == [length, length])
        #expect(index.unaccounted.isEmpty && isBalanced(index))
    }

    @Test func descriptorThatDisagrees() {
        var entry = ZipBuilder.Entry("a.xml", data)
        entry.descriptor = .signed32
        var bytes = ZipBuilder([entry]).build()
        bytes[30 + 5 + data.count + 4] ^= 0xFF  // CRC inside the descriptor
        #expect(throws: ZipStructureError.corrupted(.dataDescriptorMismatch)) { try index(bytes) }
    }

    @Test func prefixGapAndTail() throws {
        var first = ZipBuilder.Entry("a.xml", data)
        first.gapBefore = [1, 2, 3]
        var second = ZipBuilder.Entry("b.xml", data)
        second.gapBefore = [4, 5]
        var builder = ZipBuilder([first, second])
        builder.trailing = [6, 7, 8, 9]
        let index = try index(builder.build())
        #expect(index.unaccounted.map(\.length) == [3, 2, 4])
        #expect(index.unaccounted.first?.offset == 0)
        #expect(isBalanced(index))
    }

    @Test func classicOverlapBomb() {
        // the second entry's local header lies inside the stored data of the first one
        var inner = ZipBuilder([ZipBuilder.Entry("b.xml", data)]).build()
        inner.removeSubrange((30 + 5 + data.count)...)
        var outer = ZipBuilder.Entry("a.xml", inner)
        outer.method = 0
        var second = ZipBuilder.Entry("b.xml", data)
        second.declaredOffset = 30 + 5
        #expect(throws: ZipStructureError.corrupted(.overlappingStructures)) {
            try index(ZipBuilder([outer, second]).build())
        }
    }

    @Test func dataReachingIntoTheNextEntry() {
        var first = ZipBuilder.Entry("a.xml", data)
        first.descriptor = .signed32
        var bytes = ZipBuilder([first, ZipBuilder.Entry("b.xml", data)]).build()
        // declare 8 more compressed bytes of the first entry than there are before the second one
        let central = bytes.count - 22 - 2 * (46 + 5)
        bytes[central + 20] += 24
        #expect(throws: ZipStructureError.corrupted(.overlappingStructures)) { try index(bytes) }
    }

    @Test(arguments: [
        (["a.xml", "A.XML"], ZipStructureError.corrupted(.duplicatePartName)),
        (["a/b.xml", "a\\b.xml"], .corrupted(.duplicatePartName)),
        (["xl/s.xml/[0].piece"], .unsupported(.interleavedPieces)),
        (["xl/s.xml/[12].LAST.piece"], .unsupported(.interleavedPieces)),
        ([""], .corrupted(.centralRecordInvalid)),
    ])
    func badNames(names: [String], expected: ZipStructureError) {
        let zip = ZipBuilder(names.map { ZipBuilder.Entry($0, data) }).build()
        #expect(throws: expected) { try index(zip) }
    }

    @Test func directoryEntriesAreNotParts() throws {
        let index = try index(
            ZipBuilder([ZipBuilder.Entry("xl/", []), ZipBuilder.Entry("xl/[x].piece.xml", data)]).build())
        #expect(index.parts == [PartName(rawValue: "/xl/[x].piece.xml")])
        #expect(index.entries.count == 2 && isBalanced(index))
    }
}
