import Foundation
import Testing

/// Tools/strings.py on a small tree of its own: it takes the root from the place of the script.
private struct Tree {
    let root: URL

    init(ui: [String] = ["ui.a.open"], other: [String] = ["md.title"], infoPlist: String? = nil) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "strings-\(UUID().uuidString)")
        let repository = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for directory in ["Tools", "Localization", "App/Sources"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: directory), withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(
            at: repository.appending(path: "Tools/strings.py"), to: root.appending(path: "Tools/strings.py"))
        try write(Self.catalog(ui), to: "Localization/App-Test.xcstrings")
        try write(Self.catalog(other), to: "Localization/Report.xcstrings")
        try write(infoPlist ?? Self.catalog(["CFBundleDisplayName"]), to: "App/Sources/InfoPlist.xcstrings")
    }

    static func record(_ key: String, languages: [String] = ["en", "ru"], state: String = "translated") -> String {
        let units = languages.map { #""\#($0)": {"stringUnit": {"state": "\#(state)", "value": "x"}}"# }
        return #""\#(key)": {"localizations": {\#(units.joined(separator: ", "))}}"#
    }

    static func document(_ records: [String]) -> String {
        #"{"sourceLanguage": "en", "strings": {\#(records.joined(separator: ", "))}}"#
    }

    static func catalog(_ keys: [String]) -> String {
        document(keys.map { record($0) })
    }

    func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: root.appending(path: path))
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    func run(_ command: String) throws -> (status: Int32, errors: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", root.appending(path: "Tools/strings.py").path, command]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let data = try errors.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// `check` must fail with a word about the cause.
private func expectFailure(_ tree: Tree, _ cause: String) throws {
    defer { tree.remove() }
    let result = try tree.run("check")
    #expect(result.status == 1)
    #expect(result.errors.contains(cause), "\(result.errors)")
}

@Suite struct StringsToolTests {
    @Test func generatedFilesPassTheCheckUntilACatalogChanges() throws {
        let tree = try Tree(ui: ["ui.a.open", "ui.default", "ui.weightMap.part"])
        defer { tree.remove() }
        #expect(try tree.run("generate").status == 0)
        #expect(try tree.run("check").status == 0)

        let keys = try tree.read("Sources/XLApp/Generated/UIKey.swift")
        #expect(keys.contains(#"case aOpen = "ui.a.open""#))
        #expect(keys.contains(#"case `default` = "ui.default""#))
        #expect(keys.contains(#"case weightMapPart = "ui.weightMap.part""#))
        #expect(!keys.contains("md.title"))

        try tree.write(Tree.catalog(["ui.a.close"]), to: "Localization/App-Test.xcstrings")
        let stale = try tree.run("check")
        #expect(stale.status == 1)
        #expect(stale.errors.contains("Strings.swift, UIKey.swift is stale"), "\(stale.errors)")
    }

    @Test func aKeyInTwoCatalogsFails() throws {
        try expectFailure(try Tree(ui: ["ui.a.open", "md.title"]), "md.title: the key is in two catalogs")
    }

    @Test func aKeyWrittenTwiceInOneCatalogFails() throws {
        let tree = try Tree()
        try tree.write(
            Tree.document([Tree.record("ui.a.open"), Tree.record("ui.a.open")]),
            to: "Localization/App-Test.xcstrings")
        try expectFailure(tree, "'ui.a.open' is written twice")
    }

    @Test(
        arguments: [
            (Tree.record("CFBundleDisplayName", languages: ["en"]), "needs exactly"),
            (Tree.record("CFBundleDisplayName", state: "new"), "state is not 'translated'"),
        ])
    func anUntranslatedInfoPlistFails(record: String, cause: String) throws {
        try expectFailure(try Tree(infoPlist: Tree.document([record])), cause)
    }

    @Test(
        arguments: [
            (["ui.a.bC", "ui.a.b.c"], "both give the case aBC"),
            (["ui.a-b"], "a UI key is"),
            (["md.other"], "UIKey would have no cases"),
        ])
    func keysThatMakeNoEnumFail(ui: [String], cause: String) throws {
        try expectFailure(try Tree(ui: ui), cause)
    }
}
