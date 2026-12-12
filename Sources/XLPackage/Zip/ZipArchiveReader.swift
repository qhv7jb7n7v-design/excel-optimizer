/// Reads the records of a ZIP archive: end records, central directory, local headers.
/// Only headers are read, so the time depends on the entry count, not on the file size.
public enum ZipArchiveReader {
    /// The end record and a comment of the largest possible length.
    private static let endSearchLength: UInt64 = EndRecord.fixedLength + 0xFFFF

    /// Central directory, local headers and layout.
    public static func read(_ file: ReadOnlyFile, limits: ReadLimits) throws(ZipStructureError) -> PackageIndex {
        try ZipLayout.index(try readRecords(file, limits: limits), file: file)
    }

    static func readRecords(_ file: ReadOnlyFile, limits: ReadLimits) throws(ZipStructureError) -> RawZipArchive {
        let fileSize = UInt64(max(file.size, 0))
        let end = try readEndRecord(file, fileSize: fileSize)
        let (zip64End, locator) = try readZip64End(file, end: end)

        if let zip64End, let locator {
            guard locator.disk == 0, locator.totalDisks <= 1, zip64End.disk == 0, zip64End.centralDisk == 0,
                zip64End.entriesOnDisk == zip64End.entries,
                end.disk == 0 || end.disk == zipSentinel16,
                end.centralDisk == 0 || end.centralDisk == zipSentinel16
            else { throw ZipStructureError.unsupported(.multiDisk) }
            // A 32-bit field that is not a marker must agree: otherwise two readers see two archives.
            guard agrees(end.entriesOnDisk, zip64End.entriesOnDisk), agrees(end.entries, zip64End.entries),
                agrees(end.centralSize, zip64End.centralSize), agrees(end.centralOffset, zip64End.centralOffset)
            else { throw ZipStructureError.corrupted(.zip64EndInvalid) }
        } else {
            guard end.disk == 0, end.centralDisk == 0, end.entriesOnDisk == end.entries else {
                throw ZipStructureError.unsupported(.multiDisk)
            }
        }

        let entryCount = zip64End?.entries ?? UInt64(end.entries)
        let centralSize = zip64End?.centralSize ?? UInt64(end.centralSize)
        let centralOffset = zip64End?.centralOffset ?? UInt64(end.centralOffset)
        guard entryCount <= UInt64(max(limits.maxEntries, 0)) else {
            throw ZipStructureError.unsupported(.tooManyEntries)
        }
        guard centralSize <= UInt64(max(limits.maxCentralDirectoryBytes, 0)) else {
            throw ZipStructureError.unsupported(.centralDirectoryTooLarge)
        }
        let directoryEnd = zip64End?.offset ?? end.offset
        guard centralOffset <= directoryEnd, centralSize <= directoryEnd - centralOffset else {
            throw ZipStructureError.corrupted(.centralDirectoryOutOfBounds)
        }
        // centralSize is within the limits here, and entryCount * 46 is within it.
        let (minimumSize, overflow) = entryCount.multipliedReportingOverflow(by: CentralHeader.fixedLength)
        guard !overflow, minimumSize <= centralSize else {
            throw ZipStructureError.corrupted(.centralRecordInvalid)
        }

        var reader = LittleEndianReader(try file.bytes(at: centralOffset, count: Int(centralSize)))
        var entries: [RawZipEntry] = []
        entries.reserveCapacity(Int(entryCount))
        for _ in 0..<entryCount {
            let recordOffset = centralOffset + UInt64(reader.index)
            let central = try readCentralHeader(&reader)
            entries.append(
                try resolve(central, at: recordOffset, file: file, centralOffset: centralOffset))
        }
        guard reader.remaining == 0 else {
            throw ZipStructureError.corrupted(.centralDirectoryTrailingBytes)
        }
        return RawZipArchive(
            fileSize: fileSize, entries: entries, centralDirectoryOffset: centralOffset,
            centralDirectorySize: centralSize, end: end, zip64End: zip64End, zip64Locator: locator)
    }

    private static func agrees(_ field: UInt16, _ value: UInt64) -> Bool {
        field == zipSentinel16 || UInt64(field) == value
    }

    private static func agrees(_ field: UInt32, _ value: UInt64) -> Bool {
        field == zipSentinel32 || UInt64(field) == value
    }

    /// The record whose comment ends exactly at the end of the file wins, and there must be only one such
    /// record; with none, the last one found.
    private static func readEndRecord(
        _ file: ReadOnlyFile, fileSize: UInt64
    ) throws(ZipStructureError) -> EndRecord {
        guard fileSize >= EndRecord.fixedLength else { throw ZipStructureError.corrupted(.fileTooSmall) }
        let tailLength = Int(min(fileSize, endSearchLength))
        let tailStart = fileSize - UInt64(tailLength)
        let tail = try file.bytes(at: tailStart, count: tailLength)

        var exact: Int?
        var loose: Int?
        var index = tail.count - Int(EndRecord.fixedLength)
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                let commentLength = Int(tail[index + 20]) | Int(tail[index + 21]) << 8
                let recordEnd = index + Int(EndRecord.fixedLength) + commentLength
                if recordEnd == tail.count {
                    // two records that both end the file: two readers could see two archives
                    guard exact == nil else { throw ZipStructureError.corrupted(.ambiguousEndRecord) }
                    exact = index
                }
                if recordEnd < tail.count, loose == nil { loose = index }
            }
            index -= 1
        }
        guard let found = exact ?? loose else { throw ZipStructureError.corrupted(.endRecordNotFound) }

        var reader = LittleEndianReader(Array(tail[found...]))
        _ = try reader.u32()  // signature
        let disk = try reader.u16()
        let centralDisk = try reader.u16()
        let entriesOnDisk = try reader.u16()
        let entries = try reader.u16()
        let centralSize = try reader.u32()
        let centralOffset = try reader.u32()
        let commentLength = Int(try reader.u16())
        return EndRecord(
            offset: tailStart + UInt64(found), disk: disk, centralDisk: centralDisk,
            entriesOnDisk: entriesOnDisk, entries: entries, centralSize: centralSize,
            centralOffset: centralOffset, comment: try reader.take(commentLength))
    }

    private static func readZip64End(
        _ file: ReadOnlyFile, end: EndRecord
    ) throws(ZipStructureError) -> (Zip64End?, Zip64Locator?) {
        let needsZip64 =
            end.entries == zipSentinel16 || end.entriesOnDisk == zipSentinel16
            || end.centralSize == zipSentinel32 || end.centralOffset == zipSentinel32
        var locatorBytes: [UInt8] = []
        if end.offset >= Zip64Locator.fixedLength {
            locatorBytes = try file.bytes(
                at: end.offset - Zip64Locator.fixedLength, count: Int(Zip64Locator.fixedLength))
        }
        var reader = LittleEndianReader(locatorBytes)
        guard !locatorBytes.isEmpty, try reader.u32() == ZipSignature.zip64Locator else {
            if needsZip64 { throw ZipStructureError.corrupted(.zip64LocatorMissing) }
            return (nil, nil)
        }
        let locatorOffset = end.offset - Zip64Locator.fixedLength
        let locator = Zip64Locator(
            offset: locatorOffset, disk: try reader.u32(), recordOffset: try reader.u64(),
            totalDisks: try reader.u32())
        guard locator.recordOffset <= locatorOffset,
            locatorOffset - locator.recordOffset >= Zip64End.fixedLength
        else { throw ZipStructureError.corrupted(.zip64EndInvalid) }

        var record = LittleEndianReader(
            try file.bytes(at: locator.recordOffset, count: Int(Zip64End.fixedLength)))
        guard try record.u32() == ZipSignature.zip64End else {
            throw ZipStructureError.corrupted(.zip64EndInvalid)
        }
        let recordSize = try record.u64()
        // recordSize counts from the byte after itself; the record must end where the locator begins.
        guard recordSize >= Zip64End.fixedLength - 12, recordSize <= 65_536,
            recordSize + 12 == locatorOffset - locator.recordOffset
        else { throw ZipStructureError.corrupted(.zip64EndInvalid) }
        let versionMadeBy = try record.u16()
        let versionNeeded = try record.u16()
        let disk = try record.u32()
        let centralDisk = try record.u32()
        let entriesOnDisk = try record.u64()
        let entries = try record.u64()
        let centralSize = try record.u64()
        let centralOffset = try record.u64()
        let zip64End = Zip64End(
            offset: locator.recordOffset, recordSize: recordSize, versionMadeBy: versionMadeBy,
            versionNeeded: versionNeeded, disk: disk, centralDisk: centralDisk, entriesOnDisk: entriesOnDisk,
            entries: entries, centralSize: centralSize, centralOffset: centralOffset,
            extensible: try file.bytes(
                at: locator.recordOffset + Zip64End.fixedLength,
                count: Int(recordSize + 12 - Zip64End.fixedLength)))
        return (zip64End, locator)
    }

    private static func readCentralHeader(
        _ reader: inout LittleEndianReader
    ) throws(ZipStructureError) -> CentralHeader {
        do throws(ZipStructureError) {
            guard try reader.u32() == ZipSignature.centralRecord else {
                throw ZipStructureError.corrupted(.centralRecordInvalid)
            }
            let versionMadeBy = try reader.u16()
            let versionNeeded = try reader.u16()
            let flags = try reader.u16()
            let method = try reader.u16()
            let time = try reader.u16()
            let date = try reader.u16()
            let crc = try reader.u32()
            let compressedSize = try reader.u32()
            let uncompressedSize = try reader.u32()
            let nameLength = try reader.u16()
            let extraLength = try reader.u16()
            let commentLength = try reader.u16()
            let diskStart = try reader.u16()
            let internalAttributes = try reader.u16()
            let externalAttributes = try reader.u32()
            let localOffset = try reader.u32()
            return CentralHeader(
                versionMadeBy: versionMadeBy, versionNeeded: versionNeeded, flags: flags, method: method,
                time: time, date: date, crc32: crc, compressedSize: compressedSize,
                uncompressedSize: uncompressedSize, name: try reader.take(Int(nameLength)),
                extra: try reader.take(Int(extraLength)), comment: try reader.take(Int(commentLength)),
                diskStart: diskStart, internalAttributes: internalAttributes,
                externalAttributes: externalAttributes, localOffset: localOffset)
        } catch {
            // a record cut off by the declared directory size is a damaged directory
            if error == .corrupted(.truncatedRecord) { throw ZipStructureError.corrupted(.centralRecordInvalid) }
            throw error
        }
    }

    private static func checkSupported(flags: UInt16, method: UInt16) throws(ZipStructureError) {
        // Bit 0: traditional encryption, bit 6: strong encryption (APPNOTE 4.4.4).
        guard flags & 0x41 == 0 else { throw ZipStructureError.unsupported(.encryptedEntry) }
        guard method == 0 || method == 8 else { throw ZipStructureError.unsupported(.compressionMethod) }
    }

    private static func resolve(
        _ central: CentralHeader, at recordOffset: UInt64, file: ReadOnlyFile, centralOffset: UInt64
    ) throws(ZipStructureError) -> RawZipEntry {
        try checkSupported(flags: central.flags, method: central.method)
        let entryName = try decodeName(central.name, flags: central.flags)

        var uncompressedSize = UInt64(central.uncompressedSize)
        var compressedSize = UInt64(central.compressedSize)
        var localOffset = UInt64(central.localOffset)
        var disk = UInt32(central.diskStart)
        let zip64 = try zip64Field(in: central.extra)
        if central.uncompressedSize == zipSentinel32 || central.compressedSize == zipSentinel32
            || central.localOffset == zipSentinel32 || central.diskStart == zipSentinel16
        {
            guard let zip64 else { throw ZipStructureError.corrupted(.zip64ExtraMissing) }
            var field = LittleEndianReader(zip64)
            do throws(ZipStructureError) {
                // Fixed order, only the fields marked in the header (APPNOTE 4.5.3).
                if central.uncompressedSize == zipSentinel32 { uncompressedSize = try field.u64() }
                if central.compressedSize == zipSentinel32 { compressedSize = try field.u64() }
                if central.localOffset == zipSentinel32 { localOffset = try field.u64() }
                if central.diskStart == zipSentinel16 { disk = try field.u32() }
            } catch {
                throw ZipStructureError.corrupted(.zip64ExtraTruncated)
            }
        }
        guard disk == 0 else { throw ZipStructureError.unsupported(.multiDisk) }
        guard uncompressedSize <= UInt64(Int64.max), compressedSize <= UInt64(Int64.max) else {
            throw ZipStructureError.corrupted(.arithmeticOverflow)
        }
        guard localOffset < centralOffset, centralOffset - localOffset >= LocalHeader.fixedLength else {
            throw ZipStructureError.corrupted(.localHeaderOutOfBounds)
        }

        let local = try readLocalHeader(file, at: localOffset, limit: centralOffset)
        guard local.name == central.name else { throw ZipStructureError.corrupted(.localNameMismatch) }
        try checkSupported(flags: local.flags, method: central.method)
        guard local.method == central.method else {
            throw ZipStructureError.corrupted(.localMethodMismatch)
        }
        guard local.length <= centralOffset - localOffset,
            compressedSize <= centralOffset - localOffset - local.length
        else { throw ZipStructureError.corrupted(.entryDataOutOfBounds) }

        return RawZipEntry(
            central: central, local: local, descriptor: nil, entryName: entryName,
            compressedSize: compressedSize, uncompressedSize: uncompressedSize, localOffset: localOffset,
            centralRecordOffset: recordOffset, hasCentralZip64Extra: zip64 != nil)
    }

    /// `limit - offset >= 30` is checked by the caller.
    private static func readLocalHeader(
        _ file: ReadOnlyFile, at offset: UInt64, limit: UInt64
    ) throws(ZipStructureError) -> LocalHeader {
        var fixed = LittleEndianReader(try file.bytes(at: offset, count: Int(LocalHeader.fixedLength)))
        guard try fixed.u32() == ZipSignature.localHeader else {
            throw ZipStructureError.corrupted(.localHeaderSignature)
        }
        let versionNeeded = try fixed.u16()
        let flags = try fixed.u16()
        let method = try fixed.u16()
        let time = try fixed.u16()
        let date = try fixed.u16()
        let crc = try fixed.u32()
        let compressedSize = try fixed.u32()
        let uncompressedSize = try fixed.u32()
        let nameLength = Int(try fixed.u16())
        let extraLength = Int(try fixed.u16())
        guard UInt64(nameLength + extraLength) <= limit - offset - LocalHeader.fixedLength else {
            throw ZipStructureError.corrupted(.localHeaderOutOfBounds)
        }
        var variable = LittleEndianReader(
            try file.bytes(at: offset + LocalHeader.fixedLength, count: nameLength + extraLength))
        return LocalHeader(
            versionNeeded: versionNeeded, flags: flags, method: method, time: time, date: date, crc32: crc,
            compressedSize: compressedSize, uncompressedSize: uncompressedSize,
            name: try variable.take(nameLength), extra: try variable.take(extraLength))
    }

    private static func decodeName(_ bytes: [UInt8], flags: UInt16) throws(ZipStructureError) -> String {
        guard flags & 0x800 != 0 else { return CP437.decode(bytes) }
        guard let name = String(validating: bytes, as: UTF8.self) else {
            throw ZipStructureError.corrupted(.invalidUTF8Name)
        }
        return name
    }

    /// Body of the ZIP64 extended information field (0x0001) of a raw extra field.
    static func zip64Field(in extra: [UInt8]) throws(ZipStructureError) -> [UInt8]? {
        var index = 0
        var found: [UInt8]?
        while index + 4 <= extra.count {
            let id = UInt16(extra[index]) | UInt16(extra[index + 1]) << 8
            let size = Int(UInt16(extra[index + 2]) | UInt16(extra[index + 3]) << 8)
            guard index + 4 + size <= extra.count else {
                if id == 1 { throw ZipStructureError.corrupted(.zip64ExtraTruncated) }
                break  // foreign padding is carried as it is
            }
            if id == 1 {
                // two ZIP64 fields are ambiguous
                guard found == nil else { throw ZipStructureError.corrupted(.centralRecordInvalid) }
                found = Array(extra[(index + 4)..<(index + 4 + size)])
            }
            index += 4 + size
        }
        return found
    }
}
