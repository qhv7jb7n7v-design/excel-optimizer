import XLPackage

// L1-7, the other end of a relationship: a part whose `.rels` lost a relationship must not name it any more. The
// two graphs say what was lost, not the plan, and the part is read even when its own bytes did not change.
// Only such parts are read, each once and without holding it in memory.

extension L1Run {
    func checkLostRelationships(
        source: PackageGraph, result: PackageGraph?, index: PackageIndex, reader: ZipPackage, limits: ReadLimits
    ) throws(L1ValidationError) {
        guard let result else { return }  // `checkOPC` has said it
        for (owner, lost) in Self.lost(source: source, result: result).sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { throw .cancelled }
            // the package itself names nothing; a deleted part neither
            guard let part = index.entry(for: owner)?.part else { continue }
            let subject = ObjectRef.part(part)
            // the check of an edited part has read the whole of it already
            if let named = namedRelationships[part.asciiLowercased] {
                if !named.isDisjoint(with: lost),
                    !failures.contains(L1Failure(.editedParts, .removedIdReferenced, subjects: [subject]))
                {
                    fail(.opcIntegrity, .removedIdReferenced, [subject])
                }
                continue
            }
            do throws(PartReadError) {
                if try LostReferences.contain(lost, in: part, reader: reader, limits: limits) {
                    fail(.opcIntegrity, .removedIdReferenced, [subject])
                }
            } catch {
                switch error {
                case .xml, .dtdForbidden: fail(.opcIntegrity, .malformedXML, [subject])
                default: fail(.opcIntegrity, .resultUnreadable, [subject])
                }
            }
        }
    }

    /// By the owning part: the ids its `.rels` has in the source and not in the result.
    private static func lost(source: PackageGraph, result: PackageGraph) -> [PartName: Set<[UInt8]>] {
        func ids(_ graph: PackageGraph) -> [PartName: Set<[UInt8]>] {
            var found: [PartName: Set<[UInt8]>] = [:]
            for relationship in graph.relationships {
                guard let owner = relationship.source else { continue }
                found[owner, default: []].insert(Array(relationship.id.utf8))
            }
            return found
        }
        let kept = ids(result)
        return ids(source).reduce(into: [:]) { found, item in
            let lost = item.value.subtracting(kept[item.key] ?? [])
            if !lost.isEmpty { found[item.key] = lost }
        }
    }
}

private enum LostReferences {
    static func contain(
        _ ids: Set<[UInt8]>, in part: PartName, reader: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> Bool {
        // the bytes tell XML from BIFF12, not the content type, which may say anything
        guard try isXML(reader.stream(part)) else { return try binaryContains(ids, reader.stream(part)) }
        let handler = LostReferenceHandler(ids)
        _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
            .parse(try reader.stream(part), handler: handler)
        return handler.found
    }

    /// No BIFF12 part starts with these bytes: its first record is `BrtBegin…` of two bytes, the first above 0x7F
    /// and neither 0xEF nor 0xFE nor 0xFF.
    private static func isXML(_ stream: PartStream) throws(PartReadError) -> Bool {
        var start = [UInt8](repeating: 0, count: 64)
        let count = try read(stream, into: &start, from: 0)
        guard let first = start[..<count].first(where: { ![0x20, 0x09, 0x0A, 0x0D, 0x00].contains($0) }) else {
            return false
        }
        return [0x3C, 0xEF, 0xFE, 0xFF].contains(first)
    }

    /// Relationship ids of BIFF12 are `XLNullableWideString`s (MS-XLSB §2.5.166, §2.5.169): the length in
    /// characters, 4 bytes, then UTF-16LE. Which record holds it does not matter: another string that reads the
    /// same refuses the save, which is the safe side.
    private static func binaryContains(_ ids: Set<[UInt8]>, _ stream: PartStream) throws(PartReadError) -> Bool {
        let patterns = ids.map { id -> [UInt8] in
            let units = Array(String(decoding: id, as: UTF8.self).utf16)
            let length = UInt32(units.count)
            return (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) }
                + units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        }
        let overlap = (patterns.map(\.count).max() ?? 1) - 1
        var buffer = [UInt8](repeating: 0, count: (64 << 10) + overlap)
        var filled = 0
        while true {
            let count = try read(stream, into: &buffer, from: filled)
            guard count > 0 else { return false }
            filled += count
            for pattern in patterns where contains(pattern, buffer[..<filled]) { return true }
            let kept = min(overlap, filled)
            buffer.replaceSubrange(0..<kept, with: Array(buffer[(filled - kept)..<filled]))
            filled = kept
        }
    }

    private static func contains(_ pattern: [UInt8], _ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = pattern.first, bytes.count >= pattern.count else { return false }
        var position = bytes.startIndex
        let last = bytes.endIndex - pattern.count
        while position <= last {
            if bytes[position] == first, bytes[position..<(position + pattern.count)].elementsEqual(pattern) {
                return true
            }
            position += 1
        }
        return false
    }

    private static func read(
        _ stream: PartStream, into buffer: inout [UInt8], from offset: Int
    ) throws(PartReadError) -> Int {
        var outcome: Result<Int, PartReadError> = .success(0)
        buffer.withUnsafeMutableBytes { raw in
            do throws(PartReadError) {
                outcome = .success(try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: raw[offset...])))
            } catch {
                outcome = .failure(error)
            }
        }
        return try outcome.get()
    }
}

/// Every attribute of the relationships namespace, under any name and anywhere, and `o:relid` of VML.
private final class LostReferenceHandler: XMLEventHandler {
    private let ids: Set<[UInt8]>
    private(set) var found = false

    init(_ ids: Set<[UInt8]>) {
        self.ids = ids
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        for (_, value) in element.attributes(in: .officeRelationships) where ids.contains(Array(value.utf8)) {
            found = true
        }
        for (name, value) in element.attributes(in: .vmlOffice)
        where name == "relid" && ids.contains(Array(value.utf8)) {
            found = true
        }
        return found ? .stop : .proceed
    }
}
