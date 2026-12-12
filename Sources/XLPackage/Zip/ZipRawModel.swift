// Raw values of every record field, kept separately for the local header and the central directory.
// The ZIP writer of 0.2 rebuilds an untouched entry from them byte for byte (ADR-0001, property 1).

enum ZipSignature {
    static let localHeader: UInt32 = 0x0403_4b50
    static let centralRecord: UInt32 = 0x0201_4b50
    static let endRecord: UInt32 = 0x0605_4b50
    static let zip64End: UInt32 = 0x0606_4b50
    static let zip64Locator: UInt32 = 0x0706_4b50
    static let dataDescriptor: UInt32 = 0x0807_4b50
}

let zipSentinel16: UInt16 = 0xFFFF
let zipSentinel32: UInt32 = 0xFFFF_FFFF

package struct LocalHeader: Sendable, Equatable {
    package static let fixedLength: UInt64 = 30

    package var versionNeeded, flags, method, time, date: UInt16
    package var crc32, compressedSize, uncompressedSize: UInt32
    package var name: [UInt8]
    package var extra: [UInt8]

    package var length: UInt64 { Self.fixedLength + UInt64(name.count) + UInt64(extra.count) }
}

package struct CentralHeader: Sendable, Equatable {
    package static let fixedLength: UInt64 = 46

    package var versionMadeBy, versionNeeded, flags, method, time, date: UInt16
    package var crc32, compressedSize, uncompressedSize: UInt32
    package var name, extra, comment: [UInt8]
    package var diskStart, internalAttributes: UInt16
    package var externalAttributes, localOffset: UInt32

    package var length: UInt64 {
        Self.fixedLength + UInt64(name.count) + UInt64(extra.count) + UInt64(comment.count)
    }
}

package struct DataDescriptor: Sendable, Equatable {
    package var hasSignature: Bool
    package var is64: Bool
    package var crc32: UInt32
    package var compressedSize, uncompressedSize: UInt64

    package var length: UInt64 { (hasSignature ? 4 : 0) + 4 + (is64 ? 16 : 8) }
}

package struct Zip64End: Sendable, Equatable {
    package static let fixedLength: UInt64 = 56

    package var offset: UInt64
    package var recordSize: UInt64
    package var versionMadeBy, versionNeeded: UInt16
    package var disk, centralDisk: UInt32
    package var entriesOnDisk, entries, centralSize, centralOffset: UInt64
    package var extensible: [UInt8]

    package var length: UInt64 { Self.fixedLength + UInt64(extensible.count) }
}

package struct Zip64Locator: Sendable, Equatable {
    package static let fixedLength: UInt64 = 20

    package var offset: UInt64
    package var disk: UInt32
    package var recordOffset: UInt64
    package var totalDisks: UInt32
}

package struct EndRecord: Sendable, Equatable {
    package static let fixedLength: UInt64 = 22

    package var offset: UInt64
    package var disk, centralDisk, entriesOnDisk, entries: UInt16
    package var centralSize, centralOffset: UInt32
    package var comment: [UInt8]

    package var length: UInt64 { Self.fixedLength + UInt64(comment.count) }
}

/// One entry: both headers plus the values with ZIP64 extra fields applied.
package struct RawZipEntry: Sendable {
    package var central: CentralHeader
    package var local: LocalHeader
    package var descriptor: DataDescriptor?
    package var entryName: String
    package var compressedSize, uncompressedSize, localOffset: UInt64
    package var centralRecordOffset: UInt64
    package var hasCentralZip64Extra: Bool

    package var dataOffset: UInt64 { localOffset + local.length }
    package var endOffset: UInt64 { dataOffset + compressedSize + (descriptor?.length ?? 0) }
}

package struct RawZipArchive: Sendable {
    package var fileSize: UInt64
    package var entries: [RawZipEntry]  // central-directory order
    package var centralDirectoryOffset, centralDirectorySize: UInt64
    package var end: EndRecord
    package var zip64End: Zip64End?
    package var zip64Locator: Zip64Locator?
}
