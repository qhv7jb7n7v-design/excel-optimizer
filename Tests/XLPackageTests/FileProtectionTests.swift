import Foundation
import Testing

@testable import XLPackage

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

// The copy is as closed as its source, never more open.

@Suite struct FileProtectionTests {
    private func permissions(_ mode: mode_t, group: gid_t = 20, copyGroup: gid_t = 20, mask: mode_t = 0) -> mode_t {
        var source = stat()
        source.st_mode = mode
        source.st_gid = group
        return FileProtection.permissions(of: source, group: copyGroup, mask: mask)
    }

    @Test func thePermissionsOfTheSourceAndNeverMore() {
        #expect(permissions(0o600) == 0o600)
        #expect(permissions(0o644) == 0o644)
        #expect(permissions(0o664) == 0o664)
        #expect(permissions(0o440) == 0o640)  // the owner may write into a copy of a locked file
        #expect(permissions(0o000) == 0o600)
        #expect(permissions(0o4777) == 0o666)  // a workbook is not a program
        #expect(permissions(0o666, mask: 0o022) == 0o644)
        #expect(permissions(0o644, mask: 0o077) == 0o600)
    }

    @Test func anotherGroupGetsOnlyWhatEveryoneHad() {
        #expect(permissions(0o640, copyGroup: 21) == 0o600)
        #expect(permissions(0o664, copyGroup: 21) == 0o644)
        // the group had less than the rest: its members are among the rest now
        #expect(permissions(0o604, copyGroup: 21) == 0o600)
    }

    @Test func aNewFileIsForItsOwnerAlone() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try OutputFile(creating: url).close()
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    /// A report tells about its workbooks: the most closed of them decides, and no umask is widened.
    @Test func aReportIsAsClosedAsTheMostClosedWorkbook() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        func readers(_ mode: Int) throws -> FileReaders {
            let url = folder.appending(path: UUID().uuidString)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return try #require(FileReaders(path: url.path))
        }
        func report(_ files: [FileReaders]) throws -> Int? {
            let url = folder.appending(path: UUID().uuidString)
            let file = try OutputFile(creating: url)
            file.limitReaders(to: files)
            try file.close()
            return try mode(url)
        }
        let plain = folder.appending(path: "plain")
        try Data().write(to: plain)
        #expect(try report([]) == mode(plain))
        #expect(try report([readers(0o666)]) == mode(plain))
        #expect(try report([readers(0o644), readers(0o600)]) == 0o600)
        #expect(try report([readers(0o640), readers(0o604)]) == 0o600)
        #expect(try report([.owner]) == 0o600)
        #expect(FileReaders(path: folder.appending(path: "none").path) == nil)
    }

    @Test func aFailureIsToldAndNothingIsThrown() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("x".utf8).write(to: url)
        let file = try ReadOnlyFile(url: url)
        #expect(FileProtection.carry(from: file, to: ReadOnlyFile(bytes: [1])).contains(.permissions))
    }

    #if canImport(Darwin)
        private static let name = "com.apple.quarantine"
        private static let mark = "0083;5f000000;Safari;11111111-2222-3333-4444-555555555555"

        private func mark(of url: URL) -> String? {
            var value = [UInt8](repeating: 0, count: 200)
            let count = getxattr(url.path, Self.name, &value, value.count, 0, 0)
            return count < 0 ? nil : String(decoding: value.prefix(count), as: UTF8.self)
        }

        private func carry(sourceMark: String?, copyMark: String?) throws -> (losses: [ProtectionLoss], mark: String?) {
            let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var files: [ReadOnlyFile] = []
            let copy = folder.appending(path: "copy")
            for (url, mark) in [(folder.appending(path: "source"), sourceMark), (copy, copyMark)] {
                try Data("x".utf8).write(to: url)
                if let mark { #expect(setxattr(url.path, Self.name, mark, mark.utf8.count, 0, 0) == 0) }
                files.append(try ReadOnlyFile(url: url))
            }
            let losses = FileProtection.carry(from: files[0], to: files[1])
            return (losses, mark(of: copy))
        }

        @Test func theQuarantineMarkGoesAlong() throws {
            let marked = try carry(sourceMark: Self.mark, copyMark: nil)
            #expect(marked.losses == [] && marked.mark == Self.mark)
            let plain = try carry(sourceMark: nil, copyMark: nil)
            #expect(plain.losses == [] && plain.mark == nil)
        }

        /// macOS marks the files of a sandboxed app itself.
        @Test func aMarkOfTheSystemStays() throws {
            let system = "0082;5f000001;Excel Optimizer;"
            #expect(try carry(sourceMark: Self.mark, copyMark: system).mark == system)
            #expect(try carry(sourceMark: nil, copyMark: system).mark == system)
        }
    #endif
}
