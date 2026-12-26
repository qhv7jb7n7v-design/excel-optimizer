import Foundation
import Synchronization

// Where corrected workbooks lie until the copy is saved (design 7.1 §2): one folder a process, "sheetslim-repair-<process
// id>-<random>", in the temporary folder of the program, for its owner alone. In it, one folder for every corrected
// file. What a process that crashed left behind is removed by the next one.

/// The folder of one process. It appears with the first corrected file and goes with the last.
package final class RepairWorkspace: Sendable {
    package static let shared = RepairWorkspace(in: FileManager.default.temporaryDirectory)

    static let prefix = "sheetslim-repair-"

    let folder: URL
    /// The name the folder gets before `close` empties it. Nobody else knows it, but it is a name of ours to the letter:
    /// if the process dies halfway, `removeLeftovers` of the next one finds it.
    private let closing: URL
    private let parent: URL
    private let count = Mutex(0)
    private let isClosed = Atomic(false)

    init(in parent: URL, processID: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.parent = parent
        func name() -> String { "\(Self.prefix)\(processID)-\(UUID().uuidString)" }
        folder = parent.appending(path: name(), directoryHint: .isDirectory)
        closing = parent.appending(path: name(), directoryHint: .isDirectory)
    }

    func makeFolder() throws(ContentError) -> RepairFolder {
        let own = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let code = count.withLock { count -> Int32? in
            guard !isClosed.load(ordering: .sequentiallyConsistent) else { return ECANCELED }
            if count == 0 {
                Self.removeLeftovers(in: parent)
                // a folder that is there already must not be somebody else's: it is always made anew
                if let code = Self.make(folder) { return code }
            }
            if let code = Self.make(own) {
                if count == 0 { rmdir(folder.path) }
                return code
            }
            count += 1
            // `close` may have come and gone while the folders were made
            guard !isClosed.load(ordering: .sequentiallyConsistent) else {
                count -= 1
                try? FileManager.default.removeItem(at: folder)
                return ECANCELED
            }
            return nil
        }
        if let code { throw .execution(.io(errno: code)) }
        return RepairFolder(own, of: self)
    }

    /// The process ends: everything goes, whoever still uses it, and nothing comes after. Waits for nobody, not even
    /// for the lock: work that is given up may hold it.
    func close() {
        isClosed.store(true, ordering: .sequentiallyConsistent)
        // From here on no path of a writer leads anywhere, so it makes no more files; one that is open is unlinked with
        // the rest and is gone with its descriptor. A second call (a signal during the end of the command) finds the
        // folder renamed and helps to empty it: whoever returns first ends the process.
        let isRenamed = rename(folder.path, closing.path) == 0 || errno == ENOENT
        let last = isRenamed ? closing : folder
        while true {
            var code: Int32?
            do { try FileManager.default.removeItem(at: last) } catch { code = Self.errorNumber(of: error) }
            var status = stat()
            if lstat(last.path, &status) != 0 { return }
            // Only a call that had found the folder before it was renamed can still add a file, each call one: that
            // ends by itself. Any other error does not.
            guard code == nil || code == ENOTEMPTY || code == ENOENT else { return }
            usleep(1_000)
        }
    }

    private static func errorNumber(of error: any Error) -> Int32? {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(exactly: error.code) }
        guard let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError else {
            return error.code == CocoaError.Code.fileNoSuchFile.rawValue ? ENOENT : EIO
        }
        return errorNumber(of: cause)
    }

    fileprivate func remove(_ own: URL) {
        count.withLock { count in
            try? FileManager.default.removeItem(at: own)
            count -= 1
            if count == 0 { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// nil: made, for the owner alone. Never takes a folder or a link that has the name.
    private static func make(_ folder: URL) -> Int32? {
        mkdir(folder.path, 0o700) == 0 ? nil : errno
    }

    /// Removes the folders of processes that are gone. Not touched: a folder whose process runs, a folder of another
    /// user, a link, a name that is not ours to the letter. When in doubt it stays, until the system empties the
    /// temporary folder.
    static func removeLeftovers(in parent: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names {
            guard let process = processID(of: name), isGone(process) else { continue }
            let folder = parent.appending(path: name, directoryHint: .notDirectory)
            var status = stat()
            guard lstat(folder.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid()
            else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func processID(of name: String) -> Int32? {
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard rest.count == 2, let process = Int32(rest[0]), process > 0, String(process) == rest[0],
            UUID(uuidString: String(rest[1])) != nil
        else { return nil }
        return process
    }

    /// Any other answer than "no such process" may mean that it runs, under another user or behind the Sandbox.
    private static func isGone(_ process: Int32) -> Bool { kill(process, 0) != 0 && errno == ESRCH }
}

/// The folder of one corrected file, with everything inside. Dropping it removes it too.
final class RepairFolder: Sendable {
    let url: URL
    private let workspace: RepairWorkspace
    private let isRemoved = Mutex(false)

    fileprivate init(_ url: URL, of workspace: RepairWorkspace) {
        self.url = url
        self.workspace = workspace
    }

    deinit { remove() }

    func remove() {
        isRemoved.withLock { isRemoved in
            guard !isRemoved else { return }
            isRemoved = true
            workspace.remove(url)
        }
    }
}
