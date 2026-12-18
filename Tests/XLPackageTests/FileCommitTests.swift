import Foundation
import Testing

@testable import XLPackage

// FileCommit (design 2.2, 4.1, step 8): one rename, the target is the old file or the new one, a new name
// is never taken over an existing file.

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-commit-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String, _ text: String) throws -> URL {
        let file = url.appending(path: name)
        try Data(text.utf8).write(to: file)
        return file
    }

    func text(_ name: String) throws -> String {
        String(decoding: try Data(contentsOf: url.appending(path: name)), as: UTF8.self)
    }

    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
}

@Suite struct FileCommitTests {
    @Test func replaceTakesTheNameOfAnExistingFile() throws {
        let folder = try Folder()
        let target = try folder.file("target", "old")
        let temporary = try folder.file(".tmp", "new")
        let before = FileIdentity(url: temporary)
        try FileCommit.replace(target, with: temporary)
        #expect(try folder.text("target") == "new")
        #expect(FileIdentity(url: target) == before)
        #expect(folder.names == ["target"])
    }

    @Test func moveExclusiveTakesAFreeName() throws {
        let folder = try Folder()
        let temporary = try folder.file(".tmp", "new")
        try FileCommit.moveExclusive(temporary, to: folder.url.appending(path: "target"))
        #expect(try folder.text("target") == "new")
        #expect(folder.names == ["target"])
    }

    @Test func moveExclusiveNeverReplaces() throws {
        let folder = try Folder()
        let target = try folder.file("target", "old")
        let temporary = try folder.file(".tmp", "new")
        #expect(throws: OutputFileError.exists) { try FileCommit.moveExclusive(temporary, to: target) }
        #expect(try folder.text("target") == "old")
        #expect(try folder.text(".tmp") == "new")
        // a dangling symbolic link is a name too
        let link = folder.url.appending(path: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        #expect(throws: OutputFileError.exists) { try FileCommit.moveExclusive(temporary, to: link) }
    }

    @Test func aMissingTemporaryFileIsAnError() throws {
        let folder = try Folder()
        let missing = folder.url.appending(path: "missing")
        #expect(throws: OutputFileError.io(errno: ENOENT)) {
            try FileCommit.moveExclusive(missing, to: folder.url.appending(path: "target"))
        }
        #expect(throws: OutputFileError.io(errno: ENOENT)) {
            try FileCommit.replace(folder.url.appending(path: "target"), with: missing)
        }
        FileCommit.synchronizeFolder(folder.url)
        #expect(folder.names == [])
    }
}
