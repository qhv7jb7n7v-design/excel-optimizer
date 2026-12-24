import XLPackage

/// Review 0.2, В-7 (the cheap way): the writer copies the comment of the archive, the comments of entries and their
/// extra fields into the copy, also of rewritten entries. Excel writes none of them but its padding; other tools may
/// write names of users or paths there. The anonymizer refuses a book with a comment or an extra field it does not
/// know (APPNOTE 6.3.10, 4.3.12, 4.3.16, 4.5, 4.6): ZIP64 (0x0001), the padding of Office (0xA220), times of
/// files (0x5455, 0x000A) and the owner of a file on Unix (0x7875) stay, each only in its own form
/// (`isPlainField`).
enum ArchiveMetadata {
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
            guard extra + 4 + size <= end,
                isPlainField(id, header[(extra + 4)..<(extra + 4 + size)], central: central)
            else { return true }
            extra += 4 + size
        }
        // fields that do not add up to the length are not the known ones
        return extra != end
    }

    /// Review 0.5, М-3: a field of an allowed number may still carry any bytes (0x5455 with text went into the
    /// copy in both headers). A field passes only in the form its writers give it, so it holds numbers and zeros
    /// alone; the forms are those of APPNOTE 4.5.3 (ZIP64) and of Info-ZIP's `extrafld.txt` (0x5455, 0x7875,
    /// 0x000A); of 0xA220 (signature 0xA028, a 16-bit value, then zeros), what Excel writes (both corpora, 24.12.2026),
    /// the specification of it not checked. Copying no field but ZIP64 would change the writer and L1, which
    /// compares the fields of every entry with the source: not done.
    static func isPlainField(_ id: UInt16, _ body: ArraySlice<UInt8>, central: Bool) -> Bool {
        let bytes = Array(body)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        switch id {
        case 0x0001:
            // sizes, offset (8 bytes each, as many as the header needs) and the disk number (4 bytes)
            return bytes.count <= 28 && (bytes.count % 8 == 0 || bytes.count % 8 == 4)
        case 0xA220:
            return bytes.count >= 4 && u16(0) == 0xA028 && bytes[4...].allSatisfy { $0 == 0 }
        case 0x5455:
            // flags (bits 0–2: modification, access, creation time), then 32-bit times; the central one has at
            // most the modification time
            guard let flags = bytes.first, flags & 0xF8 == 0 else { return false }
            let times = (bytes.count - 1) / 4
            let flagged = Int(flags & 1) + Int(flags >> 1 & 1) + Int(flags >> 2 & 1)
            return (bytes.count - 1) % 4 == 0 && times <= (central ? min(flagged, 1) : flagged)
        case 0x000A:
            // reserved (4 bytes of zero), tag 1 of 24 bytes: three 64-bit times
            return bytes.count == 32 && bytes[0..<4].allSatisfy { $0 == 0 } && u16(4) == 1 && u16(6) == 24
        case 0x7875:
            // version 1, then the user and the group, each a size of at most 8 and a number of that size
            guard bytes.count >= 3, bytes[0] == 1 else { return false }
            let user = Int(bytes[1])
            guard user <= 8, bytes.count >= 3 + user else { return false }
            let group = Int(bytes[2 + user])
            return group <= 8 && bytes.count == 3 + user + group
        default:
            return false
        }
    }
}
