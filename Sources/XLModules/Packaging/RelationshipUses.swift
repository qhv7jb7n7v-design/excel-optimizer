import XLCore
import XLPackage

/// Whether a part names one of its relationships in its own content. The deletion of the relationship would leave
/// that name without an end, and L1 refuses such a copy.
enum RelationshipUses {
    /// - Returns: nil if the part cannot be read.
    /// - Throws: `PartReadError.io` and `CancellationError` only.
    static func contains(
        _ ids: Set<String>, in part: PartName, binary: Bool, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Bool? {
        do {
            if binary { return try inRecords(ids, package.stream(part), limits) }
            var found = false
            let handler = ElementStream(vocabulary: XMLVocabulary([])) { _, element in
                found = element.attributes(in: .officeRelationships).contains { ids.contains($0.value) }
                return found ? .stop : .proceed
            }
            _ = try readXML(package.stream(part), vocabulary: XMLVocabulary([]), limits: limits, handler: handler)
            return found
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }

    /// Any record of the part that holds the id as a string (length in characters, UTF-16LE; MS-XLSB §2.5.169).
    private static func inRecords(_ ids: Set<String>, _ stream: PartStream, _ limits: ReadLimits) throws -> Bool {
        let patterns = ids.map { id in
            let units = Array(id.utf16)
            return withUnsafeBytes(of: UInt32(units.count).littleEndian, Array.init)
                + units.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
        }
        var reader = XLSBRecordReader(stream, maxRecordBytes: Int(clamping: limits.maxMetadataPartBytes))
        while let record = try reader.next() {
            for pattern in patterns where record.payload.count >= pattern.count {
                for start in 0...(record.payload.count - pattern.count)
                where record.payload[start...].starts(with: pattern) { return true }
            }
        }
        return false
    }
}
