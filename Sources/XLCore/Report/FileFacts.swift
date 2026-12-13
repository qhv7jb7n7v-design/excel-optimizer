import Crypto
import Foundation

/// What the report says about the file itself. The path is never part of it.
public struct FileFacts: Encodable, Sendable {
    public let name: SensitiveText  // last path component: in clear for the user, hashed in a corpus run
    public let size: Int64?  // nil when the file could not be opened
    public let sha256: String?  // lower-case hex; nil when the file could not be read to its end

    public init(name: SensitiveText, size: Int64?, sha256: String?) {
        self.name = name
        self.size = size
        self.sha256 = sha256
    }

    private enum CodingKeys: String, CodingKey { case name, size, sha256 }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(size, forKey: .size)  // null, not an absent key
        try container.encode(sha256, forKey: .sha256)
    }

    /// Facts about an open file, or about one that did not open (`handle` nil). The file is streamed;
    /// throws only `CancellationError`.
    static func read(_ handle: ReadOnlyFile?, url: URL) throws(CancellationError) -> FileFacts {
        let name = SensitiveText(value: url.lastPathComponent, sensitivity: .userName)
        guard let handle else { return FileFacts(name: name, size: nil, sha256: nil) }
        var hasher = SHA256()
        do {
            try handle.forEachChunk { chunk in
                try Task.checkCancellation()
                hasher.update(bufferPointer: chunk)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // the disk failed: the size is known, a hash of a part of the file would be a lie
            return FileFacts(name: name, size: handle.size, sha256: nil)
        }
        let digest = hasher.finalize().map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
        return FileFacts(name: name, size: handle.size, sha256: digest)
    }
}
