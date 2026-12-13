import Foundation
import Testing

@testable import XLCore

private typealias Node = CFBBuilder.Node

private let beginOfFile: [UInt8] = [0x09, 0x08, 0x02, 0x00, 0x00, 0x06]
private let endOfFile: [UInt8] = [0x0A, 0x00, 0x00, 0x00]
private let plainBook = beginOfFile + endOfFile
private let protectedBook = beginOfFile + [0x2F, 0x00, 0x00, 0x00] + endOfFile

private func classify(_ container: CFBBuilder) throws -> FormatInfo {
    try withFile(container.bytes) {
        CompoundFileClassifier.classify(try ReadOnlyFile(url: $0), limits: ReadLimits())
    }
}

private func values(_ info: FormatInfo) -> [String: String] {
    Dictionary(uniqueKeysWithValues: info.diagnostics.map { ($0.key, $0.value) })
}

/// Only what lies directly in the root storage says what the file is.
@Suite struct CompoundFileTreeTests {
    @Test func anEmbeddedEncryptedObjectDoesNotEncryptTheWorkbook() throws {
        let embedded = Node.storage(
            "MBD0001",
            [.stream("Workbook", protectedBook), .stream("EncryptionInfo"), .stream("EncryptedPackage")])
        let info = try classify(CFBBuilder([.stream("Workbook", plainBook), embedded, .stream("\u{5}Summary")]))
        #expect(info.verdict == .legacyXls)
        #expect(values(info) == ["legacyFormat": "biff8", "filePass": "false"])
    }

    @Test func aWorkbookInsideAnotherDocumentIsNotAnXls() throws {
        let pool = Node.storage("ObjectPool", [.storage("_1", [.stream("Workbook", plainBook)])])
        let info = try classify(CFBBuilder([.stream("WordDocument"), pool]))
        #expect(info.verdict == .notSpreadsheet)
        #expect(values(info)["hint"] == "otherCompoundFile")
    }

    @Test func everySiblingOfTheRootIsFound() throws {
        let names = ["a", "b", "c", "d", "e", "f", "g"]
        let container = CFBBuilder(names.map { .stream($0) })
        let found = try withFile(container.bytes) {
            try CompoundFile.open(try ReadOnlyFile(url: $0), maxStreamBytes: 1 << 20).streamNames
        }
        #expect(found == Set(names.map { $0.uppercased() }))
    }

    /// Links of the middle sibling "b": back to itself, to its parent, beyond the directory.
    @Test(arguments: [(68, "b"), (72, "b"), (68, "Root Entry"), (72, "Root Entry")])
    func aCycleInTheTreeIsDamage(offset: Int, target: String) throws {
        let container = CFBBuilder([.stream("a"), .stream("b"), .stream("c")])
        let damaged = container.setting(container.field("b", offset), to: UInt32(container.entry(target)))
        #expect(values(try classify(damaged))["reason"] == "cfb.directoryTree")
    }

    /// Two mini sectors; the second one points back to the first.
    @Test func aCycleInTheMiniFATIsDamage() throws {
        let book = plainBook + [UInt8](repeating: 0, count: 100 - plainBook.count)
        let container = CFBBuilder([.stream("Workbook", book)])
        #expect(values(try classify(container))["filePass"] == "false")
        let damaged = container.setting(container.miniFATOffset + 4, to: 0)
        #expect(values(try classify(damaged))["reason"] == "cfb.chainLoop")
    }

    @Test func aLinkBeyondTheDirectoryIsDamage() throws {
        let container = CFBBuilder([.stream("Workbook", plainBook)])
        let damaged = container.setting(container.field("Workbook", 68), to: 1_000)
        #expect(values(try classify(damaged))["reason"] == "cfb.directoryTree")
    }
}
