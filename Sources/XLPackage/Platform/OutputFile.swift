import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Which file on the disk a path or descriptor leads to (links followed): the target must never be the source
/// (НФТ-1, design 2.2, 4.1, step 2). One type for the CLI and the App.
public struct FileIdentity: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    /// nil when there is no such file.
    public init?(path: String) {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        self.init(status)
    }

    public init?(url: URL) {
        guard url.isFileURL else { return nil }
        self.init(path: url.path)
    }

    /// The file already open, whatever its name has become since.
    public init?(_ file: ReadOnlyFile) {
        var status = stat()
        guard fstat(file.descriptor, &status) == 0 else { return nil }
        self.init(status)
    }

    fileprivate init(_ status: stat) {
        device = UInt64(truncatingIfNeeded: status.st_dev)
        inode = UInt64(truncatingIfNeeded: status.st_ino)
    }
}

package enum OutputFileError: Error, Sendable, Equatable {
    case exists
    case io(errno: Int32)
}

/// A new file written by positional I/O: `pwrite`, `ftruncate`, `F_FULLFSYNC` (design 2.2, 3.1, 4.1).
/// Created with `O_EXCL` — it never opens an existing file, so it cannot write into the source.
/// Not Sendable: one task owns it.
package final class OutputFile: PositionalByteSink {
    package let url: URL
    package private(set) var bytesWritten: Int64 = 0
    private var descriptor: Int32

    /// Creates the file for its owner alone (0600): `FileProtection` opens it as far as the source is, at the end.
    package init(creating url: URL) throws(OutputFileError) {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else {
            let code = errno
            throw code == EEXIST ? .exists : .io(errno: code)
        }
        self.url = url
        self.descriptor = descriptor
    }

    deinit {
        if descriptor >= 0 { _ = Self.closeRetrying(descriptor) }
    }

    package var identity: FileIdentity? {
        var status = stat()
        guard descriptor >= 0, fstat(descriptor, &status) == 0 else { return nil }
        return FileIdentity(status)
    }

    package func write(_ bytes: UnsafeRawBufferPointer) throws {
        try pwriteAll(bytes, at: bytesWritten)
        bytesWritten += Int64(bytes.count)
    }

    package func overwrite(_ bytes: [UInt8], at offset: Int64) throws {
        guard offset >= 0, offset <= bytesWritten - Int64(bytes.count) else { throw OutputFileError.io(errno: EINVAL) }
        try bytes.withUnsafeBytes { try pwriteAll($0, at: offset) }
    }

    package func truncate(to length: Int64) throws {
        guard length >= 0 else { throw OutputFileError.io(errno: EINVAL) }
        while ftruncate(descriptor, off_t(length)) != 0 {
            let code = errno
            if code != EINTR { throw OutputFileError.io(errno: code) }
        }
        bytesWritten = length
    }

    /// Data and metadata on stable storage: `F_FULLFSYNC` on macOS (plain `fsync` does not flush the drive
    /// cache there), `fsync` elsewhere (ADR-0001).
    package func synchronize() throws(OutputFileError) {
        // file systems without F_FULLFSYNC (some network volumes) fall back to fsync
        #if canImport(Darwin)
            if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        #endif
        while fsync(descriptor) != 0 {
            let code = errno
            if code != EINTR { throw .io(errno: code) }
        }
    }

    /// See `FileProtection.limit`.
    package func limitReaders(to files: [FileReaders]) {
        FileProtection.limit(descriptor, to: files)
    }

    /// Closes the descriptor; later writes fail with EBADF.
    package func close() throws(OutputFileError) {
        guard descriptor >= 0 else { return }
        let result = Self.closeRetrying(descriptor)
        descriptor = -1
        if result != 0 { throw .io(errno: result) }
    }

    /// Free bytes for an unprivileged writer on the volume of `directory` (`statvfs`, design 2.2, 4.1, step 3).
    package static func availableSpace(at directory: URL) throws(OutputFileError) -> Int64 {
        var status = statvfs()
        let result = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return statvfs(path, &status)
        }
        guard result == 0 else { throw .io(errno: errno) }
        let (bytes, overflow) = UInt64(status.f_bavail).multipliedReportingOverflow(by: UInt64(status.f_frsize))
        return overflow || bytes > UInt64(Int64.max) ? Int64.max : Int64(bytes)
    }

    private func pwriteAll(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard let base = bytes.baseAddress else { return }
        var done = 0
        while done < bytes.count {
            let count = pwrite(descriptor, base + done, bytes.count - done, off_t(offset) + off_t(done))
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw OutputFileError.io(errno: code)
            }
            guard count > 0 else { throw OutputFileError.io(errno: EIO) }
            done += count
        }
    }

    /// 0 or the errno of `close`.
    private static func closeRetrying(_ descriptor: Int32) -> Int32 {
        #if canImport(Darwin)
            return Darwin.close(descriptor) == 0 ? 0 : errno
        #elseif canImport(Glibc)
            return Glibc.close(descriptor) == 0 ? 0 : errno
        #else
            return Musl.close(descriptor) == 0 ? 0 : errno
        #endif
    }
}

/// The commit of Execution: the temporary file takes the target's name in one step (design 2.2, 4.1, step 8;
/// ADR-0001). Both are on one volume; the target is the old file or the whole result, never a part of it.
package enum FileCommit {
    /// `rename(2)` over the target: replaces an existing file atomically (or creates the name).
    package static func replace(_ target: URL, with temporary: URL) throws(OutputFileError) {
        let result = withPaths(temporary, target) { from, to in rename(from, to) }
        guard result == 0 else { throw .io(errno: errno) }
    }

    /// Takes a name that must not exist: `.exists` if it does, checked by the kernel in the same step as the move.
    /// Darwin — `renamex_np(RENAME_EXCL)`; elsewhere, and on volumes that refuse it, `link(2)` + `unlink(2)`.
    package static func moveExclusive(_ temporary: URL, to target: URL) throws(OutputFileError) {
        #if canImport(Darwin)
            let renamed = withPaths(temporary, target) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
            if renamed == 0 { return }
            let code = errno
            if code == EEXIST { throw .exists }
            guard code == ENOTSUP || code == EINVAL else { throw .io(errno: code) }
        #endif
        let linked = withPaths(temporary, target) { from, to in link(from, to) }
        guard linked == 0 else {
            let code = errno
            if code == EEXIST { throw .exists }
            // exFAT: no RENAME_EXCL and no hard links; the name is taken with an empty file instead
            guard code == ENOTSUP else { throw .io(errno: code) }
            try reserveNameThenReplace(temporary, target: target)
            return
        }
        // the result is in place; a leftover temporary name is only clutter
        _ = temporary.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } }
    }

    /// For volumes with neither `RENAME_EXCL` nor `link(2)` (exFAT): `open(O_CREAT|O_EXCL|O_NOFOLLOW)` takes the
    /// name (`.exists` if it is taken, as everywhere else), then `rename(2)` puts the result over our own
    /// placeholder. The window is between the two steps: someone replacing the placeholder there loses their file.
    /// When the rename fails the placeholder is removed, but only if it is still the empty file we made.
    static func reserveNameThenReplace(_ temporary: URL, target: URL) throws(OutputFileError) {
        let descriptor = target.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = ENAMETOOLONG
                return -1
            }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else {
            let code = errno
            throw code == EEXIST ? .exists : .io(errno: code)
        }
        var made = stat()
        let known = fstat(descriptor, &made) == 0
        let statFailure = errno
        #if canImport(Darwin)
            _ = Darwin.close(descriptor)
        #elseif canImport(Glibc)
            _ = Glibc.close(descriptor)
        #else
            _ = Musl.close(descriptor)
        #endif
        guard known else {
            // nothing to recognise the placeholder by: it was made a moment ago, empty, and is taken back by name
            _ = target.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } }
            throw .io(errno: statFailure)
        }
        let renamed = withPaths(temporary, target) { from, to in rename(from, to) }
        guard renamed != 0 else { return }
        let code = errno
        var now = stat()
        let stillOurs = target.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path, lstat(path, &now) == 0 else { return false }
            return now.st_dev == made.st_dev && now.st_ino == made.st_ino && now.st_size == 0
        }
        if stillOurs { _ = target.withUnsafeFileSystemRepresentation { path in path.map { unlink($0) } } }
        throw .io(errno: code)
    }

    /// The rename is durable once the folder is. Best effort: the result is already in place.
    package static func synchronizeFolder(_ folder: URL) {
        let descriptor = folder.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return }
        #if canImport(Darwin)
            if fcntl(descriptor, F_FULLFSYNC) != 0 { _ = fsync(descriptor) }
            _ = Darwin.close(descriptor)
        #elseif canImport(Glibc)
            _ = fsync(descriptor)
            _ = Glibc.close(descriptor)
        #else
            _ = fsync(descriptor)
            _ = Musl.close(descriptor)
        #endif
    }

    private static func withPaths(
        _ first: URL, _ second: URL, _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
    ) -> Int32 {
        first.withUnsafeFileSystemRepresentation { from in
            second.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else {
                    errno = ENAMETOOLONG
                    return -1
                }
                return body(from, to)
            }
        }
    }
}
