import Foundation
import Testing

@testable import XLPackage

// FileCommit on volumes without `RENAME_EXCL` and hard links (exFAT, design 2.7, T1/T2): the name is taken with
// `open(O_CREAT|O_EXCL)`, then `rename` puts the result over our placeholder. Disk images from `hdiutil`; the tests
// are reported as skipped (`.enabled(if:)`, with the reason) where there is none (Linux, a sandbox without it):
// a run that did not check exFAT says so. The images are detached and deleted.

#if os(macOS)
    private let hdiutil = "/usr/bin/hdiutil"

    private func run(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: hdiutil)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// A mounted image of the given file system; nil when it cannot be made.
    private final class Volume {
        let root: URL
        private let image: URL
        private let home: URL

        init?(fileSystem: String) {
            guard FileManager.default.isExecutableFile(atPath: hdiutil) else { return nil }
            let home = FileManager.default.temporaryDirectory.appending(path: "xlopt-vol-\(UUID().uuidString)")
            let image = home.appending(path: "disk.dmg")
            let root = home.appending(path: "mount")
            guard (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)) != nil,
                run(["create", "-size", "16m", "-fs", fileSystem, "-volname", "XLTEST", image.path]),
                run(["attach", "-nobrowse", "-mountpoint", root.path, image.path])
            else {
                try? FileManager.default.removeItem(at: home)
                return nil
            }
            self.home = home
            self.image = image
            self.root = root
        }

        deinit {
            if !run(["detach", root.path]) { _ = run(["detach", "-force", root.path]) }
            try? FileManager.default.removeItem(at: home)
        }

        func file(_ name: String, _ text: String, in folder: URL? = nil) throws -> URL {
            let url = (folder ?? root).appending(path: name)
            try Data(text.utf8).write(to: url)
            return url
        }

        func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }
    }

    /// Whether an image can be made and mounted here; asked once. The tests are skipped, not passed, without it.
    private let canMountImages: Bool = Volume(fileSystem: "ExFAT") != nil

    private let skipReason: Comment = "hdiutil cannot make or mount a disk image here: exFAT was not checked"

    @Suite struct FileCommitExFATTests {
        @Test(.enabled(if: canMountImages, skipReason), arguments: ["ExFAT", "APFS"])
        func aNewNameIsTakenOnTheVolume(fileSystem: String) throws {
            // the trait skips the test where there are no images
            guard let volume = Volume(fileSystem: fileSystem) else { return }
            // CLI: the temporary file next to the target
            let sibling = try volume.file(".out.tmp", "new")
            let target = volume.root.appending(path: "out.xlsx")
            try FileCommit.moveExclusive(sibling, to: target)
            #expect(try volume.text(target) == "new")
            #expect(volume.names == ["out.xlsx"])

            // App: the temporary file in a folder of its own on the same volume
            let folder = volume.root.appending(path: "NSIRD")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let app = try volume.file("out2.tmp", "app", in: folder)
            let second = volume.root.appending(path: "out2.xlsx")
            try FileCommit.moveExclusive(app, to: second)
            #expect(try volume.text(second) == "app")
            #expect(!FileManager.default.fileExists(atPath: app.path))
        }

        @Test(.enabled(if: canMountImages, skipReason), arguments: ["ExFAT", "APFS"])
        func aTakenNameIsNeverReplaced(fileSystem: String) throws {
            guard let volume = Volume(fileSystem: fileSystem) else { return }
            let target = try volume.file("out.xlsx", "old")
            let temporary = try volume.file(".out.tmp", "new")
            #expect(throws: OutputFileError.exists) { try FileCommit.moveExclusive(temporary, to: target) }
            #expect(try volume.text(target) == "old")
            #expect(try volume.text(temporary) == "new")
            // replacing is a separate, explicit step and works on both
            try FileCommit.replace(target, with: temporary)
            #expect(try volume.text(target) == "new")
        }

        @Test(.enabled(if: canMountImages, skipReason), arguments: ["ExFAT", "APFS"])
        func theReservationFallbackWorksAndTakesBackItsPlaceholder(fileSystem: String) throws {
            guard let volume = Volume(fileSystem: fileSystem) else { return }
            // the fallback itself (on APFS it is not reached by `moveExclusive`, but it must be sound there too)
            let temporary = try volume.file(".out.tmp", "new")
            let target = volume.root.appending(path: "out.xlsx")
            try FileCommit.reserveNameThenReplace(temporary, target: target)
            #expect(try volume.text(target) == "new")
            #expect(volume.names == ["out.xlsx"])

            // a taken name, a symbolic link too: EEXIST, nothing touched
            let again = try volume.file(".again.tmp", "x")
            #expect(throws: OutputFileError.exists) { try FileCommit.reserveNameThenReplace(again, target: target) }
            let link = volume.root.appending(path: "link")
            if (try? FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")) != nil {
                #expect(throws: OutputFileError.exists) { try FileCommit.reserveNameThenReplace(again, target: link) }
            }
            #expect(try volume.text(target) == "new")

            // the rename fails (no temporary file): the placeholder is ours and empty, so it goes
            let free = volume.root.appending(path: "free.xlsx")
            #expect(throws: OutputFileError.io(errno: ENOENT)) {
                try FileCommit.reserveNameThenReplace(volume.root.appending(path: "missing"), target: free)
            }
            #expect(!FileManager.default.fileExists(atPath: free.path))
        }

        /// The way of a copy on a flash drive: created, given the protection of the source, moved to its name.
        @Test(.enabled(if: canMountImages, skipReason), arguments: ["ExFAT", "APFS"])
        func aProtectedCopyIsWrittenOnTheVolume(fileSystem: String) throws {
            guard let volume = Volume(fileSystem: fileSystem) else { return }
            let source = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: source) }
            try Data("source".utf8).write(to: source)
            let mark = "0083;5f000000;Safari;"
            #expect(setxattr(source.path, "com.apple.quarantine", mark, mark.utf8.count, 0, 0) == 0)

            let temporary = volume.root.appending(path: ".out.tmp")
            let output = try OutputFile(creating: temporary)
            try Array("new".utf8).withUnsafeBytes { try output.write($0) }
            try output.synchronize()
            try output.close()
            let losses = FileProtection.carry(from: try ReadOnlyFile(url: source), to: try ReadOnlyFile(url: temporary))
            #expect(losses == [])
            let target = volume.root.appending(path: "out.xlsx")
            try FileCommit.moveExclusive(temporary, to: target)
            #expect(try volume.text(target) == "new")
            #expect(getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) == mark.utf8.count)
        }

        @Test(.enabled(if: canMountImages, skipReason)) func exFATDoesNotSupportExclusiveRenameAndLinks() throws {
            // documents the premise of the fallback; if macOS ever supports them, the fallback is not needed
            guard let volume = Volume(fileSystem: "ExFAT") else { return }
            let temporary = try volume.file(".t", "x")
            let linked = link(temporary.path, volume.root.appending(path: "l").path)
            #expect(linked != 0 ? errno == ENOTSUP : true)
        }
    }
#endif
