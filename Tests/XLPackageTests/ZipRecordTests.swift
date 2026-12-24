import Foundation
import Testing

@testable import XLPackage

func records(_ bytes: [UInt8], limits: ReadLimits = ReadLimits()) throws -> RawZipArchive {
    try withTemporaryFile(bytes) { url in
        try ZipArchiveReader.readRecords(ReadOnlyFile(url: url), limits: limits)
    }
}

@Suite struct ZipFixtureRecordTests {
    /// Fixtures that are ZIP archives and must be refused already by the record reader.
    static let refused: [String: ZipStructureError] = [
        "neg_bzip2_method.xlsx": .unsupported(.compressionMethod),
        // a central record points at another entry's local header
        "neg_overlapping_entries.xlsx": .corrupted(.localNameMismatch),
        "neg_truncated_zip.xlsx": .corrupted(.endRecordNotFound),
        "neg_zip_entry_encrypted.xlsx": .unsupported(.encryptedEntry),
    ]

    @Test func everyZipFixtureReadsOrFailsAsExpected() throws {
        var read = 0
        for url in try Fixtures.all() {
            let name = url.lastPathComponent
            let file = try ReadOnlyFile(url: url)
            guard file.size >= 4, try file.bytes(at: 0, count: 2) == [0x50, 0x4B] else { continue }
            if let expected = Self.refused[name] {
                #expect(throws: expected, "\(name)") {
                    try ZipArchiveReader.readRecords(file, limits: ReadLimits())
                }
            } else {
                #expect(throws: Never.self, "\(name)") {
                    _ = try ZipArchiveReader.readRecords(file, limits: ReadLimits())
                }
                read += 1
            }
        }
        #expect(read > 70)
    }

    @Test func zip64Fixtures() throws {
        for path in ["F-01/pos_xlsx_zip64.xlsx", "A-01/pos_zip64.xlsx"] {
            let file = try ReadOnlyFile(url: Fixtures.url(path))
            let archive = try ZipArchiveReader.readRecords(file, limits: ReadLimits())
            #expect(archive.zip64End != nil || archive.entries.contains { $0.hasCentralZip64Extra }, "\(path)")
        }
        let localOnly = try ZipArchiveReader.readRecords(
            ReadOnlyFile(url: Fixtures.url("F-01/pos_xlsx_zip64_local_only.xlsx")), limits: ReadLimits())
        #expect(localOnly.zip64End == nil)
        #expect(!localOnly.entries.contains { $0.hasCentralZip64Extra })
        #expect(localOnly.entries.contains { $0.local.compressedSize == .max })
    }
}

@Suite struct ZipRecordTests {
    private let data = Array("<a/>".utf8)

    @Test func commentWithASignatureInside() throws {
        var builder = ZipBuilder([ZipBuilder.Entry("a.xml", data)])
        var fake: [UInt8] = []
        fake.le32(0x0605_4B50)
        fake += [UInt8](repeating: 0, count: 18)
        builder.comment = Array("x".utf8) + fake + Array("tail".utf8)
        let archive = try records(builder.build())
        #expect(archive.entries.count == 1)
        #expect(archive.end.comment == builder.comment)
    }

    @Test func fullZip64() throws {
        var entry = ZipBuilder.Entry("a.xml", data)
        entry.zip64 = .full
        var builder = ZipBuilder([entry])
        builder.zip64End = .recordAndLocator
        let archive = try records(builder.build())
        #expect(archive.zip64End?.entries == 1)
        #expect(archive.entries.first?.uncompressedSize == 4)
        #expect(archive.entries.first?.localOffset == 0)
    }

    @Test func zip64SentinelsWithoutLocator() {
        var bytes = ZipBuilder([ZipBuilder.Entry("a.xml", data)]).build()
        bytes[bytes.count - 12] = 0xFF  // entries on disk
        bytes[bytes.count - 11] = 0xFF
        bytes[bytes.count - 14] = 0xFF
        #expect(throws: ZipStructureError.self) { try records(bytes) }
    }

    @Test func zip64EndThatDisagreesWithTheClassicRecord() {
        var builder = ZipBuilder([ZipBuilder.Entry("a.xml", data)])
        builder.zip64End = .recordAndLocator
        var bytes = builder.build()
        // a real value instead of the marker, different from the ZIP64 record
        for (offset, value) in zip([14, 13, 12, 11], [2, 0, 2, 0] as [UInt8]) {
            bytes[bytes.count - offset] = value
        }
        #expect(throws: ZipStructureError.corrupted(.zip64EndInvalid)) { try records(bytes) }
    }

    @Test func namesByFlag() throws {
        var legacy = ZipBuilder.Entry("", data)
        legacy.name = [0x80, 0x2E, 0x78]  // "Ç.x" in CP437
        var unicode = ZipBuilder.Entry("Лист.xml", data)
        unicode.flags = 0x800
        let archive = try records(ZipBuilder([legacy, unicode]).build())
        #expect(archive.entries.map(\.entryName) == ["Ç.x", "Лист.xml"])
    }

    @Test func invalidUTF8Name() {
        var entry = ZipBuilder.Entry("", data)
        entry.name = [0xC3, 0x28]
        entry.flags = 0x800
        #expect(throws: ZipStructureError.corrupted(.invalidUTF8Name)) { try records(ZipBuilder([entry]).build()) }
    }

    @Test(arguments: [UInt16(0x1), 0x40])
    func encryptionIsRefused(flags: UInt16) {
        var entry = ZipBuilder.Entry("xl/", [])  // directory entries too (R-8)
        entry.flags = flags
        #expect(throws: ZipStructureError.unsupported(.encryptedEntry)) { try records(ZipBuilder([entry]).build()) }
    }

    @Test func localHeaderMustAgree() {
        var renamed = ZipBuilder.Entry("a.xml", data)
        renamed.localName = Array("b.xml".utf8)
        #expect(throws: ZipStructureError.corrupted(.localNameMismatch)) {
            try records(ZipBuilder([renamed]).build())
        }
        var remethod = ZipBuilder.Entry("a.xml", data)
        remethod.localMethod = 8
        #expect(throws: ZipStructureError.corrupted(.localMethodMismatch)) {
            try records(ZipBuilder([remethod]).build())
        }
    }

    @Test func catalogLimits() {
        let zip = ZipBuilder([ZipBuilder.Entry("a.xml", data), ZipBuilder.Entry("b.xml", data)]).build()
        var limits = ReadLimits()
        limits.maxEntries = 1
        #expect(throws: ZipStructureError.unsupported(.tooManyEntries)) { try records(zip, limits: limits) }
        limits = ReadLimits()
        limits.maxCentralDirectoryBytes = 64
        #expect(throws: ZipStructureError.unsupported(.centralDirectoryTooLarge)) {
            try records(zip, limits: limits)
        }
    }

    @Test func offsetsOutOfBounds() {
        var entry = ZipBuilder.Entry("a.xml", data)
        entry.declaredOffset = 1_000_000
        #expect(throws: ZipStructureError.corrupted(.localHeaderOutOfBounds)) {
            try records(ZipBuilder([entry]).build())
        }
        #expect(throws: ZipStructureError.corrupted(.fileTooSmall)) { try records([1, 2, 3]) }
    }

    @Test func zip64ExtraMissingOrShort() {
        var bytes = ZipBuilder([ZipBuilder.Entry("a.xml", data)]).build()
        let central = bytes.count - 22 - (46 + 5)
        bytes.replaceSubrange((central + 20)..<(central + 24), with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: ZipStructureError.corrupted(.zip64ExtraMissing)) { try records(bytes) }

        var short = ZipBuilder.Entry("a.xml", data)
        short.centralExtra = extraField(1, [1, 2])
        var zip = ZipBuilder([short]).build()
        let start = zip.count - 22 - (46 + 5 + 6)
        zip.replaceSubrange((start + 20)..<(start + 24), with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: ZipStructureError.corrupted(.zip64ExtraTruncated)) { try records(zip) }
    }
}

@Suite struct ZipAmbiguityTests {
    @Test func twoExactEndRecords() throws {
        var fake: [UInt8] = []
        fake.le32(0x0605_4b50)
        fake += [UInt8](repeating: 0, count: 18)
        var builder = ZipBuilder([ZipBuilder.Entry("a.xml", Array("<a/>".utf8))])
        builder.comment = fake
        #expect(throws: ZipStructureError.corrupted(.ambiguousEndRecord)) { try records(builder.build()) }
    }

    /// CRC or a size of the local header differs from the central directory.
    @Test(arguments: [14, 18, 22])
    func localHeaderDisagrees(field: Int) throws {
        var bytes = ZipBuilder([ZipBuilder.Entry("a.xml", Array("<a/>".utf8))]).build()
        func mismatch(_ bytes: [UInt8]) throws -> Bool {
            try withTemporaryFile(bytes) { url in
                try ZipArchiveReader.read(try ReadOnlyFile(url: url), limits: ReadLimits()).hasLocalHeaderMismatch
            }
        }
        #expect(try !mismatch(bytes))
        bytes[field] ^= 1
        #expect(try mismatch(bytes))
    }

    /// The body of the local ZIP64 field, with real sizes beside it: 8 to 15 bytes hold only the first size.
    @Test(arguments: [nil, .signed64, .unsigned32] as [ZipBuilder.Descriptor?])
    func localZip64FieldThatCannotBeWritten(_ descriptor: ZipBuilder.Descriptor?) throws {
        func mismatch(_ extra: [UInt8]) throws -> Bool {
            var entry = ZipBuilder.Entry("a.xml", Array("<a/>".utf8))
            entry.descriptor = descriptor
            entry.localExtra = extra
            return try withTemporaryFile(ZipBuilder([entry]).build()) { url in
                try ZipArchiveReader.read(try ReadOnlyFile(url: url), limits: ReadLimits()).hasLocalHeaderMismatch
            }
        }
        func field(_ count: Int) -> [UInt8] { [1, 0, UInt8(count), 0] + [UInt8](repeating: 0, count: count) }
        let foreign: [UInt8] = [0x55, 0x54, 2, 0, 7, 7]
        for count in [0, 4, 7, 16, 20, 24, 28] {
            #expect(try !mismatch(field(count)), "\(count)")
            #expect(try !mismatch(foreign + field(count) + foreign), "\(count)")
        }
        for count in [8, 9, 12, 15] {
            #expect(try mismatch(field(count)), "\(count)")
            #expect(try mismatch(foreign + field(count) + foreign), "\(count)")
        }
        #expect(try mismatch(field(16) + field(16)))
        #expect(try mismatch([1, 0, 16, 0, 0, 0, 0, 0]))  // longer than the header
        #expect(try !mismatch(foreign + [0, 0, 0]))  // padding
    }

    /// Limits may come from a configuration: huge ones are no reason to trap.
    @Test func limitsAreClamped() throws {
        var limits = ReadLimits()
        limits.maxEntries = .max
        limits.maxCentralDirectoryBytes = .max
        limits.xmlChunkBytes = .max
        var bytes = ZipBuilder([ZipBuilder.Entry("a.xml", Array("<a/>".utf8))]).build()
        try withTemporaryFile(bytes) { url in
            let file = try ReadOnlyFile(url: url)
            let index = try ZipArchiveReader.read(file, limits: limits)
            let package = ZipPackage(
                file: file, index: index, limits: limits, budget: DecompressionBudget(limit: .max))
            let summary = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
                .parse(try package.stream(PartName(rawValue: "/a.xml")), handler: Recorder())
            #expect(summary.rootName?.localName == "a")
        }

        // an entry count whose directory size does not fit 64 bits
        var builder = ZipBuilder([ZipBuilder.Entry("a.xml", [1])])
        builder.zip64End = .recordAndLocator
        bytes = builder.build()
        let record = bytes.count - 22 - 20 - 56
        var count: [UInt8] = []
        count.le64(1 << 62)
        for field in [24, 32] {
            bytes.replaceSubrange((record + field)..<(record + field + 8), with: count)
        }
        #expect(throws: ZipStructureError.corrupted(.centralRecordInvalid)) {
            try withTemporaryFile(bytes) { url in
                try ZipArchiveReader.read(try ReadOnlyFile(url: url), limits: limits)
            }
        }
    }

    @Test func fileShrinksAfterIndex() throws {
        let bytes = ZipBuilder([ZipBuilder.Entry("a.xml", Array("<a/>".utf8))]).build()
        try withTemporaryFile(bytes) { url in
            let file = try ReadOnlyFile(url: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 10)
            try handle.close()
            #expect(throws: ZipStructureError.io(errno: 0)) {
                try ZipArchiveReader.read(file, limits: ReadLimits())
            }
        }
    }
}
