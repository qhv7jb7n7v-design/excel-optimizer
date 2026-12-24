// Byte layout of the records the writer emits (APPNOTE 4.3.7, 4.3.12, 4.3.14–4.3.16, 4.5.3).
// Untouched values are taken from the raw model of the reader, so an untouched record comes out byte for
// byte as it was read (ADR-0001, property 1); only the fields named in design 2.2, 3.1 change.

package enum ZipWriterError: Error, Sendable, Equatable {
    case cancelled
    /// Reading the source failed (disk error, a file that has shrunk).
    case sourceRead(ZipStructureError)
    /// The plan names an entry the writer cannot replace (directory) or an index out of range.
    case invalidAction(entry: Int)
    /// Replacing a part of 4 GiB or more is not supported in 0.2 (ADR-0001): the plan must not ask for it.
    case partTooLargeToReplace(entry: Int)
    /// A local ZIP64 extra field of 8–15 bytes: it cannot hold the two sizes a local header needs.
    /// Such a workbook is not written at all (`PackageIndex.hasLocalHeaderMismatch`).
    case localZip64FieldTruncated(entry: Int)
    /// An extra field would grow past 65 535 bytes when the ZIP64 field is added.
    case extraFieldTooLong(entry: Int)
    /// A streamed replacement gave different bytes the second time (non-positional sinks only).
    case streamNotRepeatable(entry: Int)
}

/// Little-endian encoding into a byte array.
struct ZipBytes {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 0) {
        bytes.reserveCapacity(capacity)
    }

    mutating func u16(_ value: UInt16) { append(UInt64(value), width: 2) }
    mutating func u32(_ value: UInt32) { append(UInt64(value), width: 4) }
    mutating func u64(_ value: UInt64) { append(value, width: 8) }
    mutating func raw(_ value: [UInt8]) { bytes += value }

    private mutating func append(_ value: UInt64, width: Int) {
        for index in 0..<width {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index)))
        }
    }

    static func put64(_ value: UInt64, into bytes: inout [UInt8], at offset: Int) {
        for index in 0..<8 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }

    static func get64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[offset + index]) << (8 * index)
        }
        return value
    }
}

enum ZipWriterLayout {
    // MARK: Encoding

    static func encode(_ header: LocalHeader) -> [UInt8] {
        var out = ZipBytes(capacity: Int(header.length))
        out.u32(ZipSignature.localHeader)
        out.u16(header.versionNeeded)
        out.u16(header.flags)
        out.u16(header.method)
        out.u16(header.time)
        out.u16(header.date)
        out.u32(header.crc32)
        out.u32(header.compressedSize)
        out.u32(header.uncompressedSize)
        out.u16(UInt16(header.name.count))
        out.u16(UInt16(header.extra.count))
        out.raw(header.name)
        out.raw(header.extra)
        return out.bytes
    }

    static func encode(_ header: CentralHeader, into out: inout ZipBytes) {
        out.u32(ZipSignature.centralRecord)
        out.u16(header.versionMadeBy)
        out.u16(header.versionNeeded)
        out.u16(header.flags)
        out.u16(header.method)
        out.u16(header.time)
        out.u16(header.date)
        out.u32(header.crc32)
        out.u32(header.compressedSize)
        out.u32(header.uncompressedSize)
        out.u16(UInt16(header.name.count))
        out.u16(UInt16(header.extra.count))
        out.u16(UInt16(header.comment.count))
        out.u16(header.diskStart)
        out.u16(header.internalAttributes)
        out.u32(header.externalAttributes)
        out.u32(header.localOffset)
        out.raw(header.name)
        out.raw(header.extra)
        out.raw(header.comment)
    }

    static func encode(_ record: Zip64End, into out: inout ZipBytes) {
        out.u32(ZipSignature.zip64End)
        out.u64(record.recordSize)
        out.u16(record.versionMadeBy)
        out.u16(record.versionNeeded)
        out.u32(record.disk)
        out.u32(record.centralDisk)
        out.u64(record.entriesOnDisk)
        out.u64(record.entries)
        out.u64(record.centralSize)
        out.u64(record.centralOffset)
        out.raw(record.extensible)
    }

    static func encode(_ locator: Zip64Locator, into out: inout ZipBytes) {
        out.u32(ZipSignature.zip64Locator)
        out.u32(locator.disk)
        out.u64(locator.recordOffset)
        out.u32(locator.totalDisks)
    }

    static func encode(_ record: EndRecord, into out: inout ZipBytes) {
        out.u32(ZipSignature.endRecord)
        out.u16(record.disk)
        out.u16(record.centralDisk)
        out.u16(record.entriesOnDisk)
        out.u16(record.entries)
        out.u32(record.centralSize)
        out.u32(record.centralOffset)
        out.u16(UInt16(record.comment.count))
        out.raw(record.comment)
    }

    // MARK: ZIP64 extra field

    /// Range of the body of the ZIP64 extended information field (0x0001), and of the whole field.
    static func zip64Field(in extra: [UInt8]) -> (field: Range<Int>, body: Range<Int>)? {
        var index = 0
        while index + 4 <= extra.count {
            let id = UInt16(extra[index]) | UInt16(extra[index + 1]) << 8
            let size = Int(UInt16(extra[index + 2]) | UInt16(extra[index + 3]) << 8)
            guard index + 4 + size <= extra.count else { return nil }
            if id == 1 { return (index..<index + 4 + size, index + 4..<index + 4 + size) }
            index += 4 + size
        }
        return nil
    }

    /// APPNOTE 4.4.3.2: deflate needs version 2.0; a stored source says 1.0 (review 0.2, M-12).
    static let deflateVersionNeeded: UInt16 = 20
    /// General purpose bits 1–2 qualify deflate (4.4.4); a stored source has them clear, and ours is a new stream.
    static let deflateOptionBits: UInt16 = 0x6

    // MARK: Replaced entry: local header

    /// Same name, extra and length; new CRC and sizes, bit 3 cleared, method deflate (design 2.2, 3.1).
    /// A local ZIP64 field keeps its place and length and gets the new sizes. The 32-bit fields hold the
    /// real sizes too, unless the directory record itself uses the ZIP64 form (`directoryUsesZip64Sizes`)
    /// or a size does not fit: Excel repairs a book whose local header says 0xFFFFFFFF while its directory
    /// record is 32-bit (L3 0.2).
    static func replacedLocalHeader(
        _ source: LocalHeader, directoryUsesZip64Sizes: Bool, entry: Int, crc32: UInt32, compressedSize: UInt64,
        uncompressedSize: UInt64
    ) throws(ZipWriterError) -> LocalHeader {
        var header = source
        header.flags &= ~(0x8 | deflateOptionBits)
        header.versionNeeded = max(header.versionNeeded, deflateVersionNeeded)
        header.method = 8
        header.crc32 = crc32
        let fits = compressedSize < UInt64(zipSentinel32) && uncompressedSize < UInt64(zipSentinel32)
        var sentinel = false
        if let zip64 = zip64Field(in: header.extra), zip64.body.count >= 8 {
            guard zip64.body.count >= 16 else { throw .localZip64FieldTruncated(entry: entry) }
            ZipBytes.put64(uncompressedSize, into: &header.extra, at: zip64.body.lowerBound)
            ZipBytes.put64(compressedSize, into: &header.extra, at: zip64.body.lowerBound + 8)
            sentinel = directoryUsesZip64Sizes || !fits
        } else if !fits {
            throw .partTooLargeToReplace(entry: entry)
        }
        header.compressedSize = sentinel ? zipSentinel32 : UInt32(compressedSize)
        header.uncompressedSize = sentinel ? zipSentinel32 : UInt32(uncompressedSize)
        return header
    }

    // MARK: Central record

    struct CentralValues {
        var uncompressedSize, compressedSize, localOffset: UInt64
    }

    /// The source record with new values. A field keeps its form: 32-bit while the value fits and it was
    /// 32-bit, in the ZIP64 field if it was there. A value that no longer fits moves into the ZIP64 field
    /// (the field is created or extended): the only change an untouched record may get besides the offset.
    static func centralRecord(
        _ source: CentralHeader, entry: Int, values: CentralValues
    ) throws(ZipWriterError) -> (header: CentralHeader, becameZip64: Bool) {
        var header = source
        let wasFlagged = [
            source.uncompressedSize == zipSentinel32, source.compressedSize == zipSentinel32,
            source.localOffset == zipSentinel32,
        ]
        let newValues = [values.uncompressedSize, values.compressedSize, values.localOffset]
        let flagged = zip(wasFlagged, newValues).map { $0 || $1 >= UInt64(zipSentinel32) }

        header.uncompressedSize = flagged[0] ? zipSentinel32 : UInt32(values.uncompressedSize)
        header.compressedSize = flagged[1] ? zipSentinel32 : UInt32(values.compressedSize)
        header.localOffset = flagged[2] ? zipSentinel32 : UInt32(values.localOffset)
        guard flagged.contains(true) else { return (header, false) }

        let flaggedValues = zip(flagged, newValues).filter(\.0).map(\.1)
        if flagged == wasFlagged, let zip64 = zip64Field(in: source.extra) {
            // Same form: the values are rewritten in place; the reader has checked their room.
            for (position, value) in flaggedValues.enumerated() {
                ZipBytes.put64(value, into: &header.extra, at: zip64.body.lowerBound + 8 * position)
            }
            return (header, false)
        }

        // Transition: the field gets the flagged values in APPNOTE order; the disk number and any bytes
        // after the old values stay as they were.
        var body = ZipBytes()
        for value in flaggedValues { body.u64(value) }
        var newExtra = source.extra
        if let zip64 = zip64Field(in: source.extra) {
            let oldValues = 8 * wasFlagged.filter { $0 }.count
            let restStart = min(zip64.body.lowerBound + oldValues, zip64.body.upperBound)
            let rest = Array(source.extra[restStart..<zip64.body.upperBound])
            body.raw(rest)
            newExtra.replaceSubrange(zip64.field, with: fieldBytes(body.bytes))
        } else {
            newExtra += fieldBytes(body.bytes)
        }
        guard body.bytes.count <= 0xFFFF, newExtra.count <= 0xFFFF else { throw .extraFieldTooLong(entry: entry) }
        header.extra = newExtra
        return (header, true)
    }

    private static func fieldBytes(_ body: [UInt8]) -> [UInt8] {
        var field = ZipBytes(capacity: body.count + 4)
        field.u16(1)
        field.u16(UInt16(truncatingIfNeeded: body.count))
        field.raw(body)
        return field.bytes
    }

    // MARK: End records

    /// EOCD, and the ZIP64 records when the source had them or a value no longer fits (design 2.2, 3.1).
    static func endRecords(
        source: RawZipArchive, entries: UInt64, centralSize: UInt64, centralOffset: UInt64, forceZip64: Bool
    ) -> (bytes: [UInt8], becameZip64: Bool) {
        var end = source.end
        var needsZip64 = forceZip64

        func field16(_ current: UInt16, _ value: UInt64) -> UInt16 {
            // a marker stays a marker when the source has ZIP64 records: same form as the input
            if current == zipSentinel16, source.zip64End != nil { return zipSentinel16 }
            guard value < UInt64(zipSentinel16) else {
                needsZip64 = true
                return zipSentinel16
            }
            return UInt16(value)
        }
        func field32(_ current: UInt32, _ value: UInt64) -> UInt32 {
            if current == zipSentinel32, source.zip64End != nil { return zipSentinel32 }
            guard value < UInt64(zipSentinel32) else {
                needsZip64 = true
                return zipSentinel32
            }
            return UInt32(value)
        }
        end.entriesOnDisk = field16(end.entriesOnDisk, entries)
        end.entries = field16(end.entries, entries)
        end.centralSize = field32(end.centralSize, centralSize)
        end.centralOffset = field32(end.centralOffset, centralOffset)

        var out = ZipBytes()
        let recordOffset = centralOffset + centralSize
        if let record = source.zip64End, let locator = source.zip64Locator {
            var record = record
            record.entriesOnDisk = entries
            record.entries = entries
            record.centralSize = centralSize
            record.centralOffset = centralOffset
            encode(record, into: &out)
            var locator = locator
            locator.recordOffset = recordOffset
            encode(locator, into: &out)
            encode(end, into: &out)
            return (out.bytes, false)
        }
        if needsZip64 {
            let record = Zip64End(
                offset: recordOffset, recordSize: Zip64End.fixedLength - 12, versionMadeBy: 45, versionNeeded: 45,
                disk: 0, centralDisk: 0, entriesOnDisk: entries, entries: entries, centralSize: centralSize,
                centralOffset: centralOffset, extensible: [])
            encode(record, into: &out)
            encode(Zip64Locator(offset: 0, disk: 0, recordOffset: recordOffset, totalDisks: 1), into: &out)
        }
        encode(end, into: &out)
        return (out.bytes, needsZip64)
    }
}
