import Foundation

// The steps of a write that do not depend on what is written (design 2.2, section 4; С-1 of the content design):
// target ≠ source, free space, SourceIntegrity, the temporary file, the writer, fsync, L1, the last checks and the
// commit. An entry of `Executor` calls them in this order and puts its own gates, checks and report between them;
// it also asks for cancellation between them. The source is only read (НФТ-1).

/// One write: the source as it was opened, and where the copy goes.
struct WritePipeline {
    let source: PreflightResult
    let package: ZipPackage
    let limits: ReadLimits
    /// The path the source was opened from: it must still lead to `sourceAtOpen` at the commit.
    let sourceURL: URL
    let sourceAtOpen: FileIdentity
    let destination: OutputDestination
    /// The free space this write wants on the target's volume.
    let needed: Int64
    /// The workbook the person opened, when `source` was made of it: neither is ever the target.
    let origin: SourceOrigin?
    let hooks: Executor.Hooks

    var target: URL { destination.target }
    private var folder: URL { target.deletingLastPathComponent() }

    private var overwrite: Bool {
        switch destination {
        case .sibling(_, let overwrite): overwrite
        case .replacementDirectory: true
        }
    }

    /// Step 2: the paths still lead to the files that were read, and the target is none of them.
    init(
        source: PreflightResult, package: ZipPackage, limits: ReadLimits, sourceURL: URL,
        destination: OutputDestination, needed: Int64, origin: SourceOrigin? = nil, hooks: Executor.Hooks
    ) throws(ExecutionError) {
        guard let sourceAtOpen = FileIdentity(package.file) else { throw .sourceChanged }
        self.source = source
        self.package = package
        self.limits = limits
        self.sourceURL = sourceURL
        self.sourceAtOpen = sourceAtOpen
        self.destination = destination
        self.needed = needed
        self.origin = origin
        self.hooks = hooks
        try checkSources()
        try checkTarget()
    }

    private func checkSources() throws(ExecutionError) {
        guard FileIdentity(url: sourceURL) == sourceAtOpen else { throw .sourceChanged }
        if let origin, FileIdentity(url: origin.url) != origin.identity { throw .sourceChanged }
    }

    private func checkTarget() throws(ExecutionError) {
        if let origin, Executor.isSame(target, as: origin.url, opened: origin.identity) { throw .targetIsSource }
        try Executor.checkTarget(target, source: sourceURL, sourceAtOpen: sourceAtOpen, overwrite: overwrite)
    }

    /// Step 3.
    func checkSpace() throws(ExecutionError) {
        let available: Int64
        do throws(OutputFileError) {
            available = try hooks.availableSpace(folder)
        } catch {
            throw map(error)
        }
        guard available >= needed else { throw .diskFull(needed: needed, available: available) }
    }

    /// CRC of every part and SHA-256 of the source. A report made after the analysis (`known`) is taken as it is,
    /// and the phase is not reported again.
    func verifySource(known: SourceIntegrityReport?, progress: some ExecutionProgress)
        throws(ExecutionError) -> SourceIntegrityReport
    {
        let size = package.file.size
        if known == nil { progress.report(.verifyingSource, done: 0, total: size) }
        let integrity: SourceIntegrityReport
        if let known {
            integrity = known
        } else {
            do throws(SourceIntegrityError) {
                integrity = try SourceIntegrity.verify(source)
            } catch {
                switch error {
                case .notAnArchive: throw .sourceNotWritable
                case .io(let code): throw .io(errno: code)
                case .cancelled: throw .cancelled
                }
            }
        }
        if !integrity.writeBlockers.isEmpty { throw .blocked(integrity.writeBlockers) }
        if known == nil { progress.report(.verifyingSource, done: size, total: size) }
        return integrity
    }

    /// Step 4: the file of `copy`, whose `close` the caller has already deferred.
    func createFile(_ copy: PendingCopy) throws(ExecutionError) -> OutputFile {
        do throws(OutputFileError) {
            return try OutputFile(creating: copy.url)
        } catch {
            throw map(error)
        }
    }

    /// What the transformer of the parts needs.
    struct Tools {
        let writer: ZipWriter
        /// Reads again what SourceIntegrity verified, so without the limit of compression ratio (Р-4).
        let reader: ZipPackage
        /// The limits of `reader`.
        let unbounded: ReadLimits
    }

    func makeTools() -> Tools {
        var unbounded = limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        return Tools(
            writer: ZipWriter(source: package.file, index: package.index, limits: limits),
            reader: ZipPackage(
                file: package.file, index: package.index, limits: unbounded,
                budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes)),
            unbounded: unbounded)
    }

    /// Steps 5 and 6: every entry, then on stable storage before anyone reads it back.
    func write(
        _ transformer: PartTransformer, with writer: ZipWriter, to file: OutputFile, _ copy: PendingCopy,
        progress: some ExecutionProgress
    ) async throws(ExecutionError) -> ZipWriteResult {
        let total = package.index.raw.entries.enumerated()
            .filter { transformer.actions[$0.offset] != .delete }
            .reduce(Int64(0)) { $0 + Int64($1.element.endOffset - $1.element.localOffset) }
        var throttle = Throttle(clock: ContinuousClock())
        progress.report(.writing, done: 0, total: total)
        let written: ZipWriteResult
        do {
            written = try await writer.write(
                to: hooks.sink(file), actions: transformer.actions,
                replacement: { entry in
                    if let part = package.index.entries[entry].part { hooks.compressed(part) }
                    return try await transformer.replacement(entry)
                },
                progress: { done in
                    if throttle.due() { progress.report(.writing, done: done, total: total) }
                })
        } catch {
            transformer.cancelAll()
            throw map(error)
        }
        progress.report(.writing, done: total, total: total)
        try Executor.checkCancellation()

        do throws(OutputFileError) {
            try file.synchronize()
            try file.close()
        } catch {
            throw map(error)
        }
        hooks.written(copy.url)
        return written
    }

    /// The finished temporary file, open for the checks: L1 and those that follow read this one.
    func openResult(_ copy: PendingCopy) throws(ExecutionError) -> ReadOnlyFile {
        do throws(FileOpenError) {
            return try ReadOnlyFile(url: copy.url)
        } catch {
            if case .io(let code) = error { throw .io(errno: code) }
            throw .io(errno: POSIXErrorCode.EIO.rawValue)
        }
    }

    /// Step 7: L1 by the rules of the caller; a failed one ends the write.
    func proveL1(_ validate: () throws(L1ValidationError) -> L1Report) throws(ExecutionError) -> L1Report {
        var l1: L1Report
        do throws(L1ValidationError) {
            l1 = try validate()
        } catch {
            throw .cancelled
        }
        l1 = hooks.l1(l1)
        // a corrected file that changed after its checks: not a bug of the copy, and to be made anew
        if origin != nil, l1.failures.contains(where: { $0.check == .sourceUnchanged && $0.reason == .digestDiffers }) {
            throw .sourceChanged
        }
        guard l1.passed else { throw .validationFailed(l1) }
        return l1
    }

    /// The last check of the result, by a module, on the file L1 has read. The module gets it as it would get any
    /// workbook that is opened; a result that does not open as one is refused without asking.
    func prove(by audit: any ResultAudit, result: ReadOnlyFile, log: any CoreLog) async throws(ExecutionError) {
        let opened = open(result, log: log)
        try Executor.checkCancellation()
        try judge(opened, opened.package == nil ? [] : await audit.audit(opened))
    }

    /// The result as any workbook is opened, for the audit.
    func open(_ result: ReadOnlyFile, log: any CoreLog) -> PreflightResult {
        preflight(result, fileExtension: target.pathExtension, limits: limits, log: log)
    }

    /// `failures`: what the audit said of `opened`.
    func judge(_ opened: PreflightResult, _ failures: [AuditFailure]) throws(ExecutionError) {
        // a cancelled audit may have looked at nothing
        try Executor.checkCancellation()
        guard opened.package != nil else { throw .auditFailed([RewriteAuditFailure(.unreadable(nil))]) }
        if !failures.isEmpty { throw .auditFailed(failures.map(RewriteAuditFailure.init)) }
    }

    /// The content of the origin, byte for byte: a file can be changed in its place and keep its identity. Returns
    /// the file, whose permissions the copy gets; nil without an origin.
    func verifyOrigin() throws(ExecutionError) -> ReadOnlyFile? {
        guard let origin else { return nil }
        let file: ReadOnlyFile
        do throws(FileOpenError) {
            file = try ReadOnlyFile(url: origin.url)
        } catch {
            if case .io(let code) = error { throw .io(errno: code) }
            throw .sourceChanged
        }
        guard FileIdentity(file) == origin.identity else { throw .sourceChanged }
        try Self.compare(file, at: origin.url, with: origin.sha256)
        return file
    }

    /// The source, when it was made of an origin: still the bytes that were checked, before anything is written of them.
    /// L1-8 hashes it once more on the way to the commit, together with the bytes it compares with the copy.
    func verifyCorrected(_ integrity: SourceIntegrityReport) throws(ExecutionError) {
        guard origin != nil else { return }
        try Self.compare(package.file, at: sourceURL, with: integrity.sha256)
    }

    private static func compare(
        _ file: ReadOnlyFile, at url: URL, with known: String
    ) throws(ExecutionError) {
        let sha256: String?
        do throws(CancellationError) {
            sha256 = try FileFacts.read(file, url: url).sha256
        } catch {
            throw .cancelled
        }
        guard let sha256 else { throw .io(errno: POSIXErrorCode.EIO.rawValue) }
        guard sha256 == known else { throw .sourceChanged }
    }

    /// Whose permissions and quarantine mark the copy gets.
    enum Protection {
        case source
        /// Of this file: the workbook the person opened.
        case of(ReadOnlyFile)
        /// Of none: it stays as it was created, for its owner alone.
        case closed
    }

    /// Step 8: sources and target once more, then one rename, all or nothing. Does not look at cancellation.
    func commit(
        _ copy: PendingCopy, result: ReadOnlyFile, protection: Protection = .source,
        progress: some ExecutionProgress
    ) throws(ExecutionError) -> [ProtectionLoss] {
        progress.report(.committing, done: 0, total: 1)
        hooks.beforeCommit()
        try checkSources()
        try checkTarget()
        let protectionLosses =
            switch protection {
            case .source: FileProtection.carry(from: package.file, to: result)
            case .of(let file): FileProtection.carry(from: file, to: result)
            case .closed: [ProtectionLoss]()
            }
        try copy.commit(to: target, overwrite: overwrite)
        FileCommit.synchronizeFolder(folder)
        progress.report(.committing, done: 1, total: 1)
        return protectionLosses
    }

    private func map(_ error: any Error) -> ExecutionError {
        Executor.map(error, needed: needed, folder: folder, hooks: hooks)
    }

    /// The time of a phase, for `PhaseDurations`.
    static func seconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Fixed1 {
        let parts = (to - from).components
        return Fixed1(rounding: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }
}

/// The temporary file of one write, from its name to the commit. `close` is deferred by the entry right after
/// `init`: whatever ends the write, only a committed copy stays.
final class PendingCopy {
    private let temporary: TemporaryFile
    private let progress: any ExecutionProgress
    private var committed = false

    var url: URL { temporary.url }

    init(for destination: OutputDestination, progress: some ExecutionProgress) throws(ExecutionError) {
        temporary = try TemporaryFile.make(for: destination)
        self.progress = progress
        progress.temporaryFile(temporary.url)
    }

    func commit(to target: URL, overwrite: Bool) throws(ExecutionError) {
        try temporary.commit(to: target, overwrite: overwrite)
        committed = true
    }

    func close() {
        if committed { temporary.removeFolder() } else { temporary.remove() }
        progress.temporaryFile(nil)
    }
}

// `ExecutionError.auditFailed` carries the failures of a `PartRewriter` and of a `ResultAudit`; the second as a code
// and a count, and back without loss.
extension RewriteAuditFailure {
    private static let unreadable = "unreadable"

    init(_ failure: AuditFailure) {
        switch failure {
        case .causeRemains(let cause, let count): self.init(code: cause.rawValue, part: nil, count: count)
        case .unreadable(let part): self.init(code: Self.unreadable, part: part, count: 1)
        }
    }

    /// As the audit said it.
    public var resultAudit: AuditFailure {
        code == Self.unreadable ? .unreadable(part) : .causeRemains(FindingCode(rawValue: code), count: count)
    }
}

extension Executor {
    /// Step 2: never the source, by spelling or by file (hard and symbolic links), and only a regular file
    /// may be replaced.
    static func checkTarget(_ target: URL, source: URL, sourceAtOpen: FileIdentity, overwrite: Bool)
        throws(ExecutionError)
    {
        if isSame(target, as: source, opened: sourceAtOpen) { throw .targetIsSource }
        // the name itself, links not followed: a dangling link is a name too
        guard (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil else { return }
        guard overwrite else { throw .targetExists }
        let resolved = target.resolvingSymlinksInPath()
        let type = (try? FileManager.default.attributesOfItem(atPath: resolved.path))?[.type] as? FileAttributeType
        guard type == .typeRegular else { throw .targetNotRegularFile }
    }

    /// By spelling, or by file: the one that was opened, or the one that has its path now.
    static func isSame(_ target: URL, as source: URL, opened: FileIdentity) -> Bool {
        if target.standardizedFileURL.path == source.standardizedFileURL.path { return true }
        guard let identity = FileIdentity(url: target) else { return false }
        return identity == opened || identity == FileIdentity(url: source)
    }

    static func checkCancellation() throws(ExecutionError) {
        if Task.isCancelled { throw .cancelled }
    }

    // MARK: Errors

    static func map(_ error: any Error, needed: Int64, folder: URL, hooks: Hooks) -> ExecutionError {
        switch error {
        case let error as ExecutionError: return error
        case let error as OutputFileError:
            switch error {
            case .exists: return .io(errno: POSIXErrorCode.EEXIST.rawValue)
            case .io(let code) where code == POSIXErrorCode.ENOSPC.rawValue || code == POSIXErrorCode.EDQUOT.rawValue:
                let available = (try? hooks.availableSpace(folder)) ?? 0
                return .diskFull(needed: needed, available: available)
            case .io(let code): return .io(errno: code)
            }
        case let error as ZipWriterError:
            switch error {
            case .cancelled: return .cancelled
            case .sourceRead(.io(let code)): return .io(errno: code)
            case .sourceRead: return .sourceChanged
            case .invalidAction: return .unwritable(reason: "invalidAction")
            case .partTooLargeToReplace: return .unwritable(reason: "partTooLargeToReplace")
            case .localZip64FieldTruncated: return .unwritable(reason: "localZip64FieldTruncated")
            case .extraFieldTooLong: return .unwritable(reason: "extraFieldTooLong")
            case .streamNotRepeatable: return .unwritable(reason: "streamNotRepeatable")
            }
        case let error as PartReadError: return PartTransformer.map(error, part: PartName(rawValue: ""))
        case is CancellationError: return .cancelled
        default: return .io(errno: posixCode(error))
        }
    }

    static func posixCode(_ error: any Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(truncatingIfNeeded: error.code) }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(truncatingIfNeeded: underlying.code)
        }
        if error.domain == NSCocoaErrorDomain {
            switch error.code {
            case NSFileWriteFileExistsError: return POSIXErrorCode.EEXIST.rawValue
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return POSIXErrorCode.ENOENT.rawValue
            case NSFileWriteOutOfSpaceError: return POSIXErrorCode.ENOSPC.rawValue
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: return POSIXErrorCode.EACCES.rawValue
            default: break
            }
        }
        return POSIXErrorCode.EIO.rawValue
    }
}

/// At most ten reports a second.
struct Throttle {
    let clock: ContinuousClock
    private var last: ContinuousClock.Instant?

    init(clock: ContinuousClock) {
        self.clock = clock
    }

    mutating func due() -> Bool {
        let now = clock.now
        if let last, now - last < .milliseconds(100) { return false }
        last = now
        return true
    }
}

/// Where the result is written before the commit, and how it gets to the target.
struct TemporaryFile {
    let url: URL
    /// The App's item replacement folder, removed after the commit.
    let folder: URL?

    static func make(for destination: OutputDestination) throws(ExecutionError) -> TemporaryFile {
        let target = destination.target
        let unique = "xlopt-\(UUID().uuidString).tmp"
        let base = shortened(target.lastPathComponent)
        switch destination {
        case .sibling:
            // a recognizable name: a crash leaves it, the CLI removes it on a second SIGINT
            let name = ".\(base).\(unique)"
            return TemporaryFile(url: target.deletingLastPathComponent().appending(path: name), folder: nil)
        case .replacementDirectory:
            #if !canImport(Darwin)
                // the App is macOS only; elsewhere the folder of the target is on its volume for certain
                let name = ".\(base).\(unique)"
                return TemporaryFile(url: target.deletingLastPathComponent().appending(path: name), folder: nil)
            #endif
            let folder: URL
            do {
                folder = try FileManager.default.url(
                    for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            } catch {
                throw .replacementDirectoryUnavailable
            }
            return TemporaryFile(url: folder.appending(path: "\(base).\(unique)"), folder: folder)
        }
    }

    /// The name of the target as the base of the temporary name: at most 100 bytes of UTF-8, cut between
    /// characters. A file name may be up to 255 characters (macOS counts characters, not bytes); the 48 characters of the
    /// suffix would not fit (`ENAMETOOLONG`).
    static func shortened(_ name: String) -> String {
        guard name.utf8.count > 100 else { return name }
        var result = ""
        var size = 0
        for character in name {
            size += String(character).utf8.count
            if size > 100 { break }
            result.append(character)
        }
        return result
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        removeFolder()
    }

    func removeFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Atomic (`FileCommit`, POSIX): the target is the old file or the whole result, never a part of it.
    /// An existing target is replaced by `rename(2)` (only with `overwrite`); a new name is taken exclusively,
    /// so a file that appeared after the check is never replaced without `overwrite`.
    func commit(to target: URL, overwrite: Bool) throws(ExecutionError) {
        let exists = (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil
        if exists, !overwrite { throw .targetExists }
        var outcome: OutputFileError?
        if !exists {
            do throws(OutputFileError) {
                try FileCommit.moveExclusive(url, to: target)
                return
            } catch {
                outcome = error
            }
            // the name appeared after the check: replaced only with `overwrite`
            guard outcome == .exists, overwrite else { throw map(outcome) }
        }
        do throws(OutputFileError) {
            try FileCommit.replace(target, with: url)
        } catch {
            throw map(error)
        }
    }

    private func map(_ error: OutputFileError?) -> ExecutionError {
        Self.map(error, replacementDirectory: folder != nil)
    }

    /// `EXDEV` from the App's temporary folder: it is on another volume than the target, so the user is asked to
    /// choose a folder on this Mac (design 2.7, C-3). Not `ENOTSUP`: exFAT is handled by `FileCommit`. The CLI
    /// (`.sibling`) keeps the plain errno.
    static func map(_ error: OutputFileError?, replacementDirectory: Bool) -> ExecutionError {
        switch error {
        case .exists?: .targetExists
        case .io(let code)? where replacementDirectory && code == POSIXErrorCode.EXDEV.rawValue:
            .replacementDirectoryUnavailable
        case .io(let code)?: .io(errno: code)
        case nil: .io(errno: POSIXErrorCode.EIO.rawValue)
        }
    }
}
