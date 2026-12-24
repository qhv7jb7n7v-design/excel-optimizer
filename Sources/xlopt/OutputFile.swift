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
        /// The copy of a workbook must keep the extension of the source, or Excel may not open it.
        case wrongExtension(expected: String)
        /// The target exists and `--overwrite` was not given (design 2.2, Р-7): the copy, the report and the list alike.
        case exists
        /// Nothing can be created in the folder: told before the work, not after a copy is written.
        case noFolder(String)
    }

    /// The temporary file being written, for the handler of a second SIGINT.
    static let pending = Mutex<String?>(nil)

    let path: String
    private let input: String
    private let keyFile: String?
    private let workbook: String?
    private let overwrite: Bool
    private let expectedExtension: String?
    private let inputAtStart: FileIdentity?

    /// - Parameters:
    ///   - workbook: the optimized workbook `--out` names, when this file is `--report`.
    ///   - keepsExtension: this file is the copy of `input` and needs its extension, as in the App (`CopyTarget`).
    ///   - overwrite: an existing regular file may be replaced.
    init(
        path: String, input: String, keyFile: String?, workbook: String? = nil, keepsExtension: Bool = false,
        overwrite: Bool
    ) {
        self.path = path
        self.input = input
        self.keyFile = keyFile
        self.workbook = workbook
        self.overwrite = overwrite
        inputAtStart = FileIdentity(path: input)
        let real = Self.realExtension(input)
        let source = real.isEmpty ? URL(filePath: input).pathExtension.lowercased() : real
        // without an extension the source is only analyzed, and preflight says so
        expectedExtension = keepsExtension && !source.isEmpty ? source : nil
    }

    private static func realExtension(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().pathExtension.lowercased()
    }

    private func checkExtension() throws(Refusal) {
        if let expectedExtension, Self.realExtension(path) != expectedExtension {
            throw .wrongExtension(expected: expectedExtension)
        }
    }

    func check() throws(Refusal) {
        try checkName()
        let folder = URL(filePath: path).deletingLastPathComponent().path
        guard access(folder, W_OK | X_OK) == 0 else { throw .noFolder(folder) }
    }

    private func checkName() throws(Refusal) {
        // the same spelling counts even when there is no such file yet
        func standard(_ path: String) -> String { URL(filePath: path).standardizedFileURL.path }
        if standard(path) == standard(input) { throw .isInput }
        if let keyFile, standard(path) == standard(keyFile) { throw .isKey }
        if let workbook, standard(path) == standard(workbook) { throw .isWorkbook }
        guard let target = FileIdentity(path: path) else {
            try checkExtension()
            // a link that leads nowhere is a name too
            var status = stat()
            if !overwrite, lstat(path, &status) == 0 { throw .exists }
            return
        }
        if target == inputAtStart || target == FileIdentity(path: input) { throw .isInput }
        if let keyFile, target == FileIdentity(path: keyFile) { throw .isKey }
        if let workbook, target == FileIdentity(path: workbook) { throw .isWorkbook }
        var status = stat()
        guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw .notFile }
        try checkExtension()
        if !overwrite { throw .exists }
    }

    /// A temporary file in the same folder, then `rename`; throws `POSIXError` when that fails.
    /// Throws `Refusal` if the path has meanwhile become one of the files that were read or, without `overwrite`, has
    /// been taken, and `CancellationError` if the task was cancelled before the rename.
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
        let (from, to) = (URL(filePath: temporary), URL(filePath: path))
        do throws(OutputFileError) {
            if overwrite {
                try FileCommit.replace(to, with: from)
            } else {
                try FileCommit.moveExclusive(from, to: to)
            }
        } catch {
            switch error {
            case .exists: throw Refusal.exists
            case .io(let code): throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        renamed = true
    }
}
