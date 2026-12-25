import Foundation
import Testing

@testable import xlopt

// A report and a list have the names of sheets in them: whoever may not open the workbook may not read them either.

private func fixture(_ path: String) -> URL {
    URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/\(path)")
}

private final class Folder {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-permissions-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appending(path: name).path }

    func file(_ name: String, _ mode: Int, from source: String? = nil) throws -> String {
        let data = try source.map { try Data(contentsOf: fixture($0)) } ?? Data("old".utf8)
        try data.write(to: url.appending(path: name))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path(name))
        return path(name)
    }

    func mode(_ name: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: path(name))[.posixPermissions] as? Int
    }
}

private func code(_ arguments: [String]) async -> Int32 {
    await CommandLineInterface.run(arguments: arguments, environment: ["LANG": "en_US.UTF-8"]).exitCode
}

@Suite struct ReportPermissionsTests {
    private static let book = "NAME-001/pos_groups_all.xlsx"
    private static let commands = ["analyze", "optimize", "anonymize"]

    private func arguments(_ command: String, _ book: String, _ folder: Folder) -> [String] {
        switch command {
        case "analyze": [command, book, "--out", folder.path("report")]
        case "optimize":
            [
                command, book, "--out", folder.path("copy.xlsx"), "--report", folder.path("report"), "--removed-list",
                folder.path("list"), "--confirm", "definedNameRemoval,plainNameRemoval,externalLinkRemoval",
            ]
        default:
            [
                command, book, "--out", folder.path("copy.xlsx"), "--report", folder.path("report"), "--scrub-opaque",
            ]
        }
    }

    @Test(arguments: commands, [0o600, 0o644])
    func asClosedAsTheWorkbook(command: String, mode: Int) async throws {
        let folder = try Folder()
        let source = try folder.file("book.xlsx", mode, from: Self.book)
        #expect(await code(arguments(command, source, folder)) == 0)
        #expect(try folder.mode("report") == mode)
        if command == "optimize" { #expect(try folder.mode("list") == mode) }
    }

    /// The narrower of the two, whichever it is.
    @Test(arguments: commands, [(0o600, 0o644), (0o644, 0o600), (0o644, 0o666)])
    func aReplacedReportIsNotOpened(command: String, modes: (book: Int, old: Int)) async throws {
        let folder = try Folder()
        let source = try folder.file("book.xlsx", modes.book, from: Self.book)
        _ = try folder.file("report", modes.old)
        #expect(await code(arguments(command, source, folder) + ["--overwrite"]) == 0)
        #expect(try folder.mode("report") == modes.book & modes.old)
    }

    @Test(arguments: [(0o600, 0o644), (0o644, 0o600), (0o644, 0o644)])
    func theMoreClosedOfTwoWorkbooksDecides(source: Int, copy: Int) async throws {
        let folder = try Folder()
        let books = [
            try folder.file("a.xlsx", source, from: Self.book), try folder.file("b.xlsx", copy, from: Self.book),
        ]
        let outputs = ["--report", folder.path("report"), "--removed-list", folder.path("list")]
        #expect(await code(["validate"] + books + outputs) == 0)
        #expect(try folder.mode("report") == source & copy)
        #expect(try folder.mode("list") == source & copy)
    }
}
