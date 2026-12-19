import Darwin
import Foundation
import Synchronization
import XLPackage

/// `--out`: never one of the files that were read (НФТ-1), written whole or not at all.
/// Files are compared by device and inode (`FileIdentity` of XLPackage), so a hard link to the source is the source.
struct OutputFile {
    enum Refusal: Error, Equatable {
        case isInput, isKey, notFile
        /// `--report` leads to the workbook that `--out` writes.
        case isWorkbook
        /// The target exists and `--overwrite` was not given (design 2.2, Р-7).
        case exists
    }

    /// The temporary file being written, for the handler of a second SIGINT.
    static let pending = Mutex<String?>(nil)

    let path: String
    private let input: String
    private let keyFile: String?
    private let workbook: String?
    private let overwrite: Bool
    private let inputAtStart: FileIdentity?

    /// - Parameters:
    ///   - workbook: the optimized workbook `--out` names, when this file is `--report`.
    ///   - overwrite: an existing regular file may be replaced; `xlopt optimize --out` says no unless asked.
    init(path: String, input: String, keyFile: String?, workbook: String? = nil, overwrite: Bool = true) {
        self.path = path
        self.input = input
        self.keyFile = keyFile
        self.workbook = workbook
        self.overwrite = overwrite
        inputAtStart = FileIdentity(path: input)
    }

    func check() throws(Refusal) {
        // the same spelling counts even when there is no such file yet
        func standard(_ path: String) -> String { URL(filePath: path).standardizedFileURL.path }
        if standard(path) == standard(input) { throw .isInput }
        if let keyFile, standard(path) == standard(keyFile) { throw .isKey }
        if let workbook, standard(path) == standard(workbook) { throw .isWorkbook }
        guard let target = FileIdentity(path: path) else { return }
        if target == inputAtStart || target == FileIdentity(path: input) { throw .isInput }
        if let keyFile, target == FileIdentity(path: keyFile) { throw .isKey }
        if let workbook, target == FileIdentity(path: workbook) { throw .isWorkbook }
        var status = stat()
        guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw .notFile }
        if !overwrite { throw .exists }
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
