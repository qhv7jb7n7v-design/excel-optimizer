import Foundation
import Testing

@testable import XLPackage

private func sniff(_ bytes: [UInt8]) throws -> ContainerSignature {
    try withTemporaryFile(bytes) { try ContainerSignature.sniff(ReadOnlyFile(url: $0)) }
}

/// Every outcome of a damaged container is a value: opening and reading either works or throws.
private func exercise(_ bytes: [UInt8]) throws {
    try withTemporaryFile(bytes) { url in
        let file = try ReadOnlyFile(url: url)
        do throws(CompoundFileError) {
            let container = try CompoundFile.open(file, maxStreamBytes: 1 << 20)
            for name in container.streamNames {
                _ = try container.streamPrefix(name, upTo: 1 << 20)
            }
            var left = file.size
            for entry in try container.allStreams() {
                _ = try container.contents(of: entry, left: &left)
            }
        } catch {}
    }
}

@Suite struct CompoundFileTests {
    @Test(arguments: [
        ("", ContainerSignature.empty), ("a,b\n1,2", .unknown), ("\u{FEFF}\n <HTML><body>", .html),
        ("<table>", .html), ("<?xml version=\"1.0\"?><?mso-application progid=\"Excel.Sheet\"?>", .spreadsheetML2003),
        ("<?xml version=\"1.0\"?><a/>", .unknown), ("PK\u{3}\u{4}rest", .zip),
    ])
    func signatures(text: String, expected: ContainerSignature) throws {
        #expect(try sniff(Array(text.utf8)) == expected)
    }

    @Test(arguments: [
        ("neg_lo_xls_biff8.xls", "WORKBOOK", false), ("neg_lo_xls_encrypted.xls", "WORKBOOK", true),
    ])
    func filePassInTheMiniStream(name: String, stream: String, encrypted: Bool) throws {
        let file = try ReadOnlyFile(url: Fixtures.url("F-01/\(name)"))
        let container = try CompoundFile.open(file, maxStreamBytes: 8 << 20)
        #expect(container.streamNames.contains(stream))
        #expect(BIFFRecords.hasFilePass(try container.streamPrefix("workbook", upTo: 1 << 20)) == encrypted)
    }

    /// Whole streams agree with the starts F-01 reads; nested storages are listed with the storage that holds them.
    @Test(arguments: ["neg_lo_xls_biff8.xls", "neg_lo_xls_encrypted.xls", "neg_lo_encrypted.xlsx"])
    func wholeStreams(name: String) throws {
        let file = try ReadOnlyFile(url: Fixtures.url("F-01/\(name)"))
        let container = try CompoundFile.open(file, maxStreamBytes: 8 << 20)
        let entries = try container.allStreams()
        let root = entries.filter { $0.depth == 0 }
        #expect(!root.isEmpty)
        #expect(root.allSatisfy { $0.storage.isEmpty && container.streamNames.contains($0.name) })
        #expect(entries.allSatisfy { $0.depth == 0 || !$0.storage.isEmpty })
        for entry in root {
            var left = file.size
            let whole = try container.contents(of: entry, left: &left)
            #expect(whole == (try container.streamPrefix(entry.name, upTo: 8 << 20)))
            #expect(left == file.size - Int64(whole.count))
            var tooLittle = Int64(whole.count) - 1
            #expect(throws: CompoundFileError.corrupted(.outOfBounds)) {
                try container.contents(of: entry, left: &tooLittle)
            }
        }
    }

    @Test func filePassStopsAtTheEndOfTheGlobals() {
        let eof: [UInt8] = [0x0A, 0, 0, 0]
        let filePass: [UInt8] = [0x2F, 0, 0, 0]
        #expect(BIFFRecords.hasFilePass([0x09, 8, 2, 0, 1, 2] + filePass))
        #expect(!BIFFRecords.hasFilePass(eof + filePass))
        #expect(!BIFFRecords.hasFilePass([0x09, 8, 0xFF, 0xFF]))
    }

    @Test(arguments: ["neg_cfb_fat_beyond_eof.xls", "neg_cfb_truncated_directory.xls"])
    func damagedFixtures(name: String) throws {
        let file = try ReadOnlyFile(url: Fixtures.url("F-01/\(name)"))
        #expect(throws: CompoundFileError.self) { try CompoundFile.open(file, maxStreamBytes: 8 << 20) }
    }

    /// Truncations and single-byte damage of a real container: no trap, no endless chain.
    @Test(arguments: ["neg_lo_xls_encrypted.xls", "neg_lo_encrypted.xlsx"])
    func mutations(name: String) throws {
        let original = [UInt8](try Data(contentsOf: Fixtures.url("F-01/\(name)")))
        for length in stride(from: 0, to: original.count, by: 97) {
            try exercise(Array(original.prefix(length)))
        }
        // the header, then a sample of the rest, which holds the FAT and the directory
        let positions = Array(0..<min(120, original.count)) + Array(stride(from: 512, to: original.count, by: 61))
        for position in positions {
            for value: UInt8 in [0x00, 0xFF, original[position] &+ 1] {
                var damaged = original
                damaged[position] = value
                try exercise(damaged)
            }
        }
    }
}
