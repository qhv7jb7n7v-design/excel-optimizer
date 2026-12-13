import Crypto
import Darwin
import Foundation

/// The permanent key of the corpus profile. It is never created here: a key made silently would change
/// every hash of the corpus from one run to the next.
struct KeyFile {
    static let size = 32

    let key: SymmetricKey
    let isOpenToOthers: Bool

    /// First 8 hex of SHA-256(key): tells which key made a report without telling the key.
    var id: String {
        SHA256.hash(data: key.withUnsafeBytes { Data($0) }).prefix(4).map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }

    static func read(_ path: String) throws(UsageError) -> KeyFile {
        // O_NONBLOCK: a FIFO without a writer must not hang
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw UsageError(errno == ENOENT ? "cli.error.keyMissing" : "cli.error.keyUnreadable", path)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw UsageError("cli.error.keyUnreadable", path)
        }
        guard status.st_size == size else { throw UsageError("cli.error.keySize", path) }
        var bytes = [UInt8](repeating: 0, count: size)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count == size else { throw UsageError("cli.error.keyUnreadable", path) }
        return KeyFile(key: SymmetricKey(data: bytes), isOpenToOthers: status.st_mode & 0o177 != 0)
    }
}
