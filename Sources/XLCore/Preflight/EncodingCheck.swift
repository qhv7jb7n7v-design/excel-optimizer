/// XML parts in an encoding other than UTF-8 and UTF-16: analyzed, never rewritten (ADR-0009).
enum EncodingCheck {
    private static let extensions: Set<String> = ["xml", "rels", "vml"]

    /// Only the head of every XML part is read, reachable or not: all of them go into a copy. Damage is left to
    /// whoever reads the whole part; only `io` is thrown.
    static func foreignParts(
        _ package: ZipPackage, contentTypes: ContentTypes
    ) throws(PartReadError) -> [PartName] {
        var buffer = [UInt8](repeating: 0, count: XMLEncodingSniffer.headBytes)
        var found: [PartName] = []
        for part in package.index.parts where isXML(part, contentTypes: contentTypes) {
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    let stream = try package.prefix(part, upTo: Int64(bytes.count))
                    outcome = .success(try stream.read(into: bytes))
                } catch {
                    outcome = .failure(error)
                }
            }
            switch outcome {
            case .success(let count):
                if !XMLEncodingSniffer.isUTF8OrUTF16(Array(buffer[..<count])) { found.append(part) }
            case .failure(let error):
                if case .io = error { throw error }
            }
        }
        return found.sorted()
    }

    private static func isXML(_ part: PartName, contentTypes: ContentTypes) -> Bool {
        extensions.contains(part.opcExtension)
            || contentTypes.contentType(of: part)?.lowercased().hasSuffix("xml") == true
    }
}
