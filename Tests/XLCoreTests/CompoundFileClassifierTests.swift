import Foundation
import Testing

@testable import XLCore

private func classify(_ path: String) throws -> FormatInfo {
    CompoundFileClassifier.classify(try ReadOnlyFile(url: Fixtures.url(path)), limits: ReadLimits())
}

private func values(_ info: FormatInfo) -> [String: String] {
    Dictionary(uniqueKeysWithValues: info.diagnostics.map { ($0.key, $0.value) })
}

@Suite struct CompoundFileClassifierTests {
    @Test(arguments: [
        ("neg_lo_xls_biff8.xls", "biff8", "false"), ("neg_lo_xls_encrypted.xls", "biff8", "true"),
        ("neg_cfb_uppercase_workbook.xls", "biff8", "false"), ("neg_cfb_uppercase_book.xls", "biff5", "false"),
    ])
    func legacy(name: String, format: String, filePass: String) throws {
        let info = try classify("F-01/\(name)")
        #expect(info.verdict == .legacyXls)
        #expect(values(info) == ["legacyFormat": format, "filePass": filePass])
    }

    @Test func encryptedPackage() throws {
        let info = try classify("F-01/neg_lo_encrypted.xlsx")
        #expect(info.verdict == .encrypted)
        #expect(values(info) == ["irmDataSpaces": "false", "encryptionInfoVersion": "3.2"])
    }

    @Test(arguments: [
        "F-01/neg_cfb_fat_beyond_eof.xls", "F-01/neg_cfb_truncated_directory.xls", "A-01/neg_corrupted_cfb.xls",
        "A-02/neg_corrupted_cfb.xls", "A-03/neg_corrupted_cfb.xls",
    ])
    func damaged(path: String) throws {
        let info = try classify(path)
        #expect(info.verdict == .corrupted)
        #expect(values(info)["reason"]?.hasPrefix("cfb.") == true)
    }
}
