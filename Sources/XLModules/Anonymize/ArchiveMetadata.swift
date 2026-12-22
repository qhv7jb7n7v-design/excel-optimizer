import XLPackage

/// Review 0.2, В-7 (the cheap way): the writer copies the comment of the archive, the comments of entries and their
/// extra fields into the copy, also of rewritten entries. Excel writes none of them but its padding; other tools may
/// write names of users or paths there. The anonymizer refuses a book with a comment or an extra field it does not
/// know (APPNOTE 6.3.10, 4.3.12, 4.3.16, 4.5, 4.6): ZIP64 (0x0001), the padding of Office (0xA220), times of
/// files (0x5455, 0x000A) and the owner of a file on Unix (0x7875; numbers only) stay.
enum ArchiveMetadata {
    static let allowedExtraFields: Set<UInt16> = [0x0001, 0xA220, 0x5455, 0x000A, 0x7875]

    /// The parts whose entries carry metadata the copy must not keep (the archive's comment: `[Content_Types].xml`
    /// stands for it); empty if none. Reads the headers only, in one pass over the file.
    static func check(_ package: ZipPackage) throws -> [PartName] {
        let index = package.index
        var wanted: [(range: ByteRange, entry: Int?, central: Bool)] = []
        for (number, entry) in index.entries.enumerated() {
            wanted.append((entry.localHeader, number, false))
            wanted.append((entry.centralRecord, number, true))
        }
        var found: Set<PartName> = []
        for record in index.archiveRecords where record.kind == .endOfCentralDirectory && record.range.length > 22 {
            found.insert(.contentTypes)
        }
        wanted.sort { $0.range.offset < $1.range.offset }
        var headers: [[UInt8]] = Array(repeating: [], count: wanted.count)
        var offset: Int64 = 0
        var next = 0
        try package.file.forEachChunk { chunk in
            let end = offset + Int64(chunk.count)
            var position = next
            while position < wanted.count, wanted[position].range.offset < end {
                let range = wanted[position].range
                let from = max(range.offset, offset)
                let to = min(range.offset + range.length, end)
                if to > from {
                    headers[position] += chunk[Int(from - offset)..<Int(to - offset)]
                }
                if range.offset + range.length <= end {
                    if position == next { next += 1 }
                } else {
                    break
                }
                position += 1
            }
            offset = end
        }
        for (position, item) in wanted.enumerated() {
            guard let number = item.entry else { continue }
            if carriesMetadata(headers[position], central: item.central) {
                found.insert(index.entries[number].part ?? .contentTypes)
            }
        }
        return found.sorted()
    }

    /// A local header (30 bytes, then name and extra) or a central record (46 bytes, then name, extra, comment).
    static func carriesMetadata(_ header: [UInt8], central: Bool) -> Bool {
        let fixed = central ? 46 : 30
        guard header.count >= fixed else { return true }
        func u16(_ at: Int) -> Int { Int(header[at]) | Int(header[at + 1]) << 8 }
        let nameLength = u16(central ? 28 : 26)
        let extraLength = u16(central ? 30 : 28)
        let commentLength = central ? u16(32) : 0
        guard header.count >= fixed + nameLength + extraLength + commentLength else { return true }
        if commentLength > 0 { return true }
        var extra = fixed + nameLength
        let end = extra + extraLength
        while extra + 4 <= end {
            let id = UInt16(u16(extra))
            let size = u16(extra + 2)
            if !allowedExtraFields.contains(id) { return true }
            extra += 4 + size
        }
        // fields that do not add up to the length are not the known ones
        return extra != end
    }
}
