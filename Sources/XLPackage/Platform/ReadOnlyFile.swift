import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

public enum FileOpenError: Error, Sendable, Equatable {
    case notFound, permissionDenied, notRegularFile
    case io(errno: Int32)
}

/// Read-only positional access. The descriptor never changes and `pread` keeps no cursor,
/// so reads from many tasks are safe.
public final class ReadOnlyFile: Sendable {
    public let size: Int64
    let descriptor: Int32  // -1 for bytes in memory: they are no file and have no identity
    private let memory: [UInt8]?
    private let failingRange: Range<UInt64>?

    public convenience init(url: URL) throws(FileOpenError) {
        try self.init(url: url, failingRange: nil)
    }

    /// `failingRange` is for tests: a read that touches these bytes fails as a bad sector would.
    init(url: URL, failingRange: Range<UInt64>?) throws(FileOpenError) {
        // O_NONBLOCK: opening a FIFO without a writer must not hang; it has no effect on regular files.
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)  // НФТ-1: never for writing
        }
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw FileOpenError.notFound
            case EACCES, EPERM: throw FileOpenError.permissionDenied
            case let code: throw FileOpenError.io(errno: code)
            }
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let code = errno
            close(descriptor)
            throw FileOpenError.io(errno: code)
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw FileOpenError.notRegularFile
        }
        self.descriptor = descriptor
        memory = nil
        self.failingRange = failingRange
        size = Int64(status.st_size)
    }

    /// A container found inside a part (the ZIP of a Power Query, `vbaProject.bin`), read as a file is.
    /// Nothing is written to the disk and no descriptor is opened.
    package init(bytes: [UInt8]) {
        descriptor = -1
        memory = bytes
        failingRange = nil
        size = Int64(bytes.count)
    }

    /// The file was removed from the disk after it was opened; it can still be read. For a file of ours: of a
    /// workbook of the person it says nothing, since a program that saves puts another file in its place.
    public var isRemoved: Bool {
        var status = stat()
        return descriptor >= 0 && fstat(descriptor, &status) == 0 && status.st_nlink == 0
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// Hands the whole file out in chunks, from the descriptor already open: a hash of the report must
    /// describe the file that was analyzed, not whatever has its name by now.
    public func forEachChunk(
        of chunkSize: Int = 1 << 20, _ body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let total = UInt64(max(size, 0))
        var chunk = [UInt8](repeating: 0, count: max(chunkSize, 1))
        var offset: UInt64 = 0
        while offset < total {
            let count = Int(min(UInt64(chunk.count), total - offset))
            try chunk.withUnsafeMutableBytes { buffer in
                let part = UnsafeMutableRawBufferPointer(rebasing: buffer[..<count])
                try read(at: offset, into: part)
                try body(UnsafeRawBufferPointer(part))
            }
            offset += UInt64(count)
        }
    }

    /// Fills the whole buffer or throws.
    func read(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ZipStructureError) {
        let size = UInt64(max(size, 0))
        guard offset <= size, UInt64(buffer.count) <= size - offset else {
            throw ZipStructureError.corrupted(.readOutOfBounds)
        }
        guard let base = buffer.baseAddress else { return }
        if let failingRange, failingRange.overlaps(offset..<offset + UInt64(buffer.count)) {
            throw ZipStructureError.io(errno: EIO)
        }
        if let memory {
            memory.withUnsafeBytes { bytes in
                // the range was checked against the size, which is the count of these bytes
                let range = Int(offset)..<Int(offset) + buffer.count
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[range]))
            }
            return
        }
        var done = 0
        while done < buffer.count {
            // Cannot overflow: offset + done < size <= Int64.max.
            let count = pread(descriptor, base + done, buffer.count - done, off_t(offset) + off_t(done))
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw ZipStructureError.io(errno: code)
            }
            // the range was checked against the size at open, so the file has shrunk: not damaged data
            guard count > 0 else { throw ZipStructureError.io(errno: 0) }
            done += count
        }
    }

    func bytes(at offset: UInt64, count: Int) throws(ZipStructureError) -> [UInt8] {
        // Checked before the allocation: a length from a damaged header must not reserve memory.
        guard count >= 0, Int64(count) <= size else { throw ZipStructureError.corrupted(.readOutOfBounds) }
        var result = [UInt8](repeating: 0, count: count)
        var failure: ZipStructureError?
        result.withUnsafeMutableBytes { buffer in
            do throws(ZipStructureError) {
                try read(at: offset, into: buffer)
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return result
    }
}
