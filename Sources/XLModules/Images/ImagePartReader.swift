import Crypto

/// One streaming pass over an image part: SHA-256 of the unpacked bytes, the first MiB of them for the
/// header, and the CRC check of `PartStream`. The part is never held whole in memory.
enum ImagePartReader {
    /// The header is looked for only here (design 1.6 §1.3): a JPEG whose `SOF` or a TIFF whose IFD lies
    /// further is reported as unreadable.
    static let prefixBytes = 1 << 20
    private static let chunkBytes = 64 << 10

    struct Content: Sendable {
        let sha256: String
        let prefix: [UInt8]
    }

    /// Throws only `CancellationError`.
    static func read(
        _ part: PartName, of package: any ReadOnlyPackage
    ) throws -> Result<Content, PartReadError> {
        var hasher = SHA256()
        var prefix: [UInt8] = []
        do {
            let stream = try package.stream(part)
            var chunk = [UInt8](repeating: 0, count: chunkBytes)
            while true {
                try Task.checkCancellation()
                let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                chunk.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
                if prefix.count < prefixBytes { prefix += chunk[..<min(count, prefixBytes - prefix.count)] }
            }
        } catch let error as PartReadError {
            return .failure(error)
        }
        let hex = hasher.finalize().map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        return .success(Content(sha256: hex, prefix: prefix))
    }

    /// The first bytes only, to tell whether an orphan without an image content type is a picture.
    /// Empty if the part cannot be read. Throws only `CancellationError`.
    static func head(_ part: PartName, of package: any ReadOnlyPackage) throws -> [UInt8] {
        var chunk = [UInt8](repeating: 0, count: chunkBytes)
        do {
            let stream = try package.prefix(part, upTo: Int64(chunkBytes))
            let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
            return Array(chunk[..<count])
        } catch is PartReadError {
            return []
        }
    }
}
