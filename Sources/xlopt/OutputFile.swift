import Darwin
import Foundation
import Synchronization

/// Which file on the disk a path leads to, links followed.
struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init?(path: String) {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        device = status.st_dev
        inode = status.st_ino
    }
}

/// `--out`: never one of the files that were read (НФТ-1), written whole or not at all.
struct OutputFile {
    enum Refusal: Error, Equatable {
        case isInput, isKey, notFile
    }

    /// The temporary file being written, for the handler of a second SIGINT.
    static let pending = Mutex<String?>(nil)

    let path: String
    private let input: String
    private let keyFile: String?
    private let inputAtStart: FileIdentity?

    init(path: String, input: String, keyFile: String?) {
        self.path = path
        self.input = input
        self.keyFile = keyFile
        inputAtStart = FileIdentity(path: input)
    }

    func check() throws(Refusal) {
        // the same spelling counts even when there is no such file yet
        func standard(_ path: String) -> String { URL(filePath: path).standardizedFileURL.path }
        if standard(path) == standard(input) { throw .isInput }
        if let keyFile, standard(path) == standard(keyFile) { throw .isKey }
        guard let target = FileIdentity(path: path) else { return }
        if target == inputAtStart || target == FileIdentity(path: input) { throw .isInput }
        if let keyFile, target == FileIdentity(path: keyFile) { throw .isKey }
        var status = stat()
        guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw .notFile }
    }

    /// A temporary file in the same folder, then `rename`; throws `POSIXError` when that fails.
    /// Throws `Refusal` if the path has meanwhile become one of the files that were read, and
    /// `CancellationError` if the task was cancelled before the rename.
    func write(_ data: Data) throws {
        let folder = URL(filePath: path).deletingLastPathComponent()
        let temporary = folder.appending(path: ".xlopt-\(UUID().uuidString).tmp").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        Self.pending.withLock { $0 = temporary }
        var renamed = false
        defer {
            if !renamed { unlink(temporary) }
            Self.pending.withLock { $0 = nil }
        }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            defer { close(descriptor) }
            try handle.write(contentsOf: data)
        }
        try Task.checkCancellation()
        try check()
        guard rename(temporary, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        renamed = true
    }
}
