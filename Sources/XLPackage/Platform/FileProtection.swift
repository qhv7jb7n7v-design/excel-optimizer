import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// What a copy could not take over from its source. The copy itself is whole.
public enum ProtectionLoss: String, Codable, Sendable, CaseIterable {
    /// The copy stays closed to everyone but its owner.
    case permissions
    /// The copy is not marked as a file that came from the Internet.
    case quarantine
}

/// Who may read and write a file, as far as its permissions say.
package struct FileReaders: Sendable, Equatable {
    fileprivate let mode: mode_t
    fileprivate let group: gid_t

    /// Its owner alone.
    package static let owner = FileReaders(mode: 0o600, group: 0)

    private init(mode: mode_t, group: gid_t) {
        self.mode = mode
        self.group = group
    }

    /// Links followed. nil when there is no such file or nothing can be said about it.
    package init?(path: String) {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        self.init(mode: status.st_mode, group: status.st_gid)
    }
}

/// The copy of a workbook is as closed as the workbook: its permissions, never wider, and the quarantine mark of macOS.
/// Access lists and other attributes stay behind.
package enum FileProtection {
    /// Called on the finished temporary file (created 0600), before it takes its name. Nothing here fails the write.
    package static func carry(from source: ReadOnlyFile, to copy: ReadOnlyFile) -> [ProtectionLoss] {
        carry(from: source.descriptor, to: copy.descriptor)
    }

    static func carry(from source: Int32, to copy: Int32) -> [ProtectionLoss] {
        var losses: [ProtectionLoss] = []
        var original = stat()
        var made = stat()
        if fstat(source, &original) != 0 || fstat(copy, &made) != 0
            || fchmod(copy, permissions(of: original, group: made.st_gid, mask: mask)) != 0
        {
            losses.append(.permissions)
        }
        if !carryQuarantine(from: source, to: copy) { losses.append(.quarantine) }
        return losses
    }

    /// For a file that tells about workbooks: a report has the names of their sheets. No more open than the most closed
    /// of `files` and than any other new file. Called before the file, created for its owner alone, takes its name;
    /// it stays closed if this fails.
    package static func limit(_ descriptor: Int32, to files: [FileReaders]) {
        var made = stat()
        guard fstat(descriptor, &made) == 0 else { return }
        let mode = files.reduce(0o666 & ~mask) { mode, file in
            var source = stat()
            source.st_mode = file.mode
            source.st_gid = file.group
            return mode & permissions(of: source, group: made.st_gid, mask: mask)
        }
        _ = fchmod(descriptor, mode | 0o600)
    }

    /// The same for a file that is already in its place.
    package static func limit(_ file: URL, to files: [FileReaders]) {
        guard let file = try? ReadOnlyFile(url: file) else { return }
        limit(file.descriptor, to: files)
    }

    /// Reading and writing only, and always both for the owner: a copy of a locked file can be changed.
    static func permissions(of source: stat, group: gid_t, mask: mode_t) -> mode_t {
        var shared = source.st_mode & 0o066
        if source.st_gid != group {
            // the group of the copy is another one: it gets what the source gave to its group and to everyone
            let both = (shared >> 3) & shared & 0o006
            shared = both << 3 | both
        }
        return 0o600 | (shared & ~mask)
    }

    /// The umask cannot be read without setting it. Once, under the lock of a static: two threads doing it together
    /// could leave the wrong one behind.
    private static let mask: mode_t = {
        let mask = umask(0o077)
        umask(mask)
        return mask
    }()

    /// The mark as it is, so that macOS and Excel know as much about the copy as about the source. A mark that the
    /// system has already put (it does so for the files of a sandboxed app, which may not write one itself) stays.
    private static func carryQuarantine(from source: Int32, to copy: Int32) -> Bool {
        #if canImport(Darwin)
            let name = "com.apple.quarantine"
            let size = fgetxattr(source, name, nil, 0, 0, 0)
            // no mark, or a volume without attributes: nothing to take over
            if size < 0 { return errno == ENOATTR || errno == ENOTSUP }
            if fgetxattr(copy, name, nil, 0, 0, 0) >= 0 { return true }
            var value = [UInt8](repeating: 0, count: size)
            let count = fgetxattr(source, name, &value, size, 0, 0)
            guard count >= 0 else { return errno == ENOATTR }
            return fsetxattr(copy, name, value, count, 0, 0) == 0
        #else
            return true
        #endif
    }
}
