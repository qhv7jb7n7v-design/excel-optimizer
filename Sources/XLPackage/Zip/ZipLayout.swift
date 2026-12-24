/// Physical layout of the archive: descriptors, overlaps, unaccounted bytes and part names.
enum ZipLayout {
    static func index(_ raw: RawZipArchive, file: ReadOnlyFile) throws(ZipStructureError) -> PackageIndex {
        var raw = raw
        let (names, entryIndex, hasBackslashNames) = try partNames(raw.entries)
        let order = raw.entries.indices.sorted { raw.entries[$0].localOffset < raw.entries[$1].localOffset }

        // Data descriptors: each must fit between its data and the next structure.
        for (position, index) in order.enumerated() {
            let entry = raw.entries[index]
            let next =
                position + 1 < order.count
                ? raw.entries[order[position + 1]].localOffset : raw.centralDirectoryOffset
            guard entry.endOffset <= next else { throw ZipStructureError.corrupted(.overlappingStructures) }
            if entry.central.flags & 0x8 != 0 {
                raw.entries[index].descriptor = try readDescriptor(file, entry: entry, limit: next)
            }
        }

        let records = archiveRecords(raw)
        let unaccounted = try unaccountedRanges(raw, order: order, records: records)
        let entries = zip(raw.entries, names).map { entry, part in
            info(entry, part: part)
        }
        return PackageIndex(
            raw: raw, entries: entries, physicalOrder: order, archiveRecords: records, unaccounted: unaccounted,
            hasBackslashNames: hasBackslashNames,
            hasLocalHeaderMismatch: raw.entries.contains { !localHeaderAgrees($0) }, entryIndex: entryIndex)
    }

    /// False: a copy cannot be written with the certainty that every program reads it alike.
    /// With bit 3 the values are in the data descriptor and the local fields are not used (APPNOTE 4.4.4).
    private static func localHeaderAgrees(_ entry: RawZipEntry) -> Bool {
        let local = entry.local
        // A local ZIP64 field holds both sizes (APPNOTE 4.5.3). One of 8 to 15 bytes holds the first, cannot get the
        // second in a copy, and which of the two a reader takes from it is not known; neither is it with two fields
        // or one longer than the header. Below 8 bytes there is no size in it, and it is carried as it is.
        do throws(ZipStructureError) {
            if let field = try ZipArchiveReader.zip64Field(in: local.extra), (8..<16).contains(field.count) {
                return false
            }
        } catch {
            return false
        }
        guard local.flags & 0x8 == 0 else { return true }
        var size = UInt64(local.uncompressedSize)
        var compressed = UInt64(local.compressedSize)
        if local.uncompressedSize == zipSentinel32 || local.compressedSize == zipSentinel32 {
            guard let field = (try? ZipArchiveReader.zip64Field(in: local.extra)) ?? nil else { return false }
            var reader = LittleEndianReader(field)
            if local.uncompressedSize == zipSentinel32 {
                guard let value = try? reader.u64() else { return false }
                size = value
            }
            if local.compressedSize == zipSentinel32 {
                guard let value = try? reader.u64() else { return false }
                compressed = value
            }
        }
        return local.crc32 == entry.central.crc32 && size == entry.uncompressedSize
            && compressed == entry.compressedSize
    }

    private static func info(_ entry: RawZipEntry, part: PartName?) -> ZipEntryInfo {
        // Sizes and offsets are within the file, or were checked against Int64.max by the reader.
        ZipEntryInfo(
            part: part, entryName: entry.entryName,
            method: entry.central.method == 0 ? .stored : .deflated, flags: entry.central.flags,
            crc32: entry.central.crc32, compressedSize: Int64(entry.compressedSize),
            uncompressedSize: Int64(entry.uncompressedSize),
            localHeader: ByteRange(offset: Int64(entry.localOffset), length: Int64(entry.local.length)),
            dataDescriptorLength: Int64(entry.descriptor?.length ?? 0),
            centralRecord: ByteRange(
                offset: Int64(entry.centralRecordOffset), length: Int64(entry.central.length)))
    }

    private static func partNames(
        _ entries: [RawZipEntry]
    ) throws(ZipStructureError) -> (names: [PartName?], index: [String: Int], hasBackslashNames: Bool) {
        var names: [PartName?] = []
        var index: [String: Int] = [:]
        var hasBackslashNames = false
        names.reserveCapacity(entries.count)
        for (position, entry) in entries.enumerated() {
            var name = entry.entryName
            if name.unicodeScalars.contains("\\") {
                hasBackslashNames = true
                name = String(String.UnicodeScalarView(name.unicodeScalars.map { $0 == "\\" ? "/" : $0 }))
            }
            guard !name.isEmpty else { throw ZipStructureError.corrupted(.centralRecordInvalid) }
            if name.unicodeScalars.last == "/" {
                names.append(nil)
                continue
            }
            let part = PartName(rawValue: "/" + name)
            guard !isPiece(part) else { throw ZipStructureError.unsupported(.interleavedPieces) }
            guard index.updateValue(position, forKey: PackageIndex.key(part.rawValue)) == nil else {
                throw ZipStructureError.corrupted(.duplicatePartName)
            }
            names.append(part)
        }
        return (names, index, hasBackslashNames)
    }

    /// "…/[0].piece" and "…/[3].last.piece": an OPC part stored in pieces.
    private static func isPiece(_ part: PartName) -> Bool {
        guard let segment = part.rawValue.split(separator: "/").last else { return false }
        var name = PackageIndex.key(String(segment))
        guard name.hasSuffix(".piece") else { return false }
        name.removeLast(".piece".count)
        if name.hasSuffix(".last") { name.removeLast(".last".count) }
        guard name.hasPrefix("["), name.hasSuffix("]") else { return false }
        let digits = name.dropFirst().dropLast()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    /// Four layouts exist (APPNOTE 4.3.9). The one that ends exactly at the next structure wins.
    private static func readDescriptor(
        _ file: ReadOnlyFile, entry: RawZipEntry, limit: UInt64
    ) throws(ZipStructureError) -> DataDescriptor {
        let start = entry.dataOffset + entry.compressedSize
        let available = Int(min(limit - start, 24))
        let bytes = try file.bytes(at: start, count: available)
        let localIsZip64 = (try? ZipArchiveReader.zip64Field(in: entry.local.extra)) != nil
        var first: DataDescriptor?
        for signature in [true, false] {
            for is64 in [localIsZip64, !localIsZip64] {
                let candidate = DataDescriptor(
                    hasSignature: signature, is64: is64, crc32: entry.central.crc32,
                    compressedSize: entry.compressedSize, uncompressedSize: entry.uncompressedSize)
                guard candidate.length <= UInt64(available), try matches(candidate, bytes) else { continue }
                if start + candidate.length == limit { return candidate }
                if first == nil { first = candidate }
            }
        }
        guard let first else { throw ZipStructureError.corrupted(.dataDescriptorMismatch) }
        return first
    }

    private static func matches(_ expected: DataDescriptor, _ bytes: [UInt8]) throws(ZipStructureError) -> Bool {
        var reader = LittleEndianReader(bytes)
        if expected.hasSignature, try reader.u32() != ZipSignature.dataDescriptor { return false }
        let crc = try reader.u32()
        let compressedSize = expected.is64 ? try reader.u64() : UInt64(try reader.u32())
        let uncompressedSize = expected.is64 ? try reader.u64() : UInt64(try reader.u32())
        return crc == expected.crc32 && compressedSize == expected.compressedSize
            && uncompressedSize == expected.uncompressedSize
    }

    private static func archiveRecords(_ raw: RawZipArchive) -> [ArchiveRecord] {
        var records: [ArchiveRecord] = []
        func add(_ kind: ArchiveRecordKind, _ offset: UInt64, _ length: UInt64) {
            records.append(ArchiveRecord(kind: kind, range: ByteRange(offset: Int64(offset), length: Int64(length))))
        }
        if let record = raw.zip64End { add(.zip64End, record.offset, record.length) }
        if let locator = raw.zip64Locator { add(.zip64Locator, locator.offset, Zip64Locator.fixedLength) }
        add(.endOfCentralDirectory, raw.end.offset, raw.end.length)
        return records
    }

    /// Checks that no two structures share a byte and returns what none of them covers.
    private static func unaccountedRanges(
        _ raw: RawZipArchive, order: [Int], records: [ArchiveRecord]
    ) throws(ZipStructureError) -> [ByteRange] {
        var spans: [(start: UInt64, end: UInt64)] = order.map { index in
            (raw.entries[index].localOffset, raw.entries[index].endOffset)
        }
        spans.append((raw.centralDirectoryOffset, raw.centralDirectoryOffset + raw.centralDirectorySize))
        spans += records.map { (UInt64($0.range.offset), UInt64($0.range.offset + $0.range.length)) }
        spans.sort { ($0.start, $0.end) < ($1.start, $1.end) }

        var gaps: [ByteRange] = []
        var covered: UInt64 = 0
        for span in spans where span.end > span.start {
            guard span.start >= covered, span.end <= raw.fileSize else {
                throw ZipStructureError.corrupted(.overlappingStructures)
            }
            if span.start > covered {
                gaps.append(ByteRange(offset: Int64(covered), length: Int64(span.start - covered)))
            }
            covered = span.end
        }
        if covered < raw.fileSize {
            gaps.append(ByteRange(offset: Int64(covered), length: Int64(raw.fileSize - covered)))
        }
        return gaps
    }
}
