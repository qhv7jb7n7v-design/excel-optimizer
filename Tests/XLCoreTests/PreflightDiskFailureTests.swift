import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// The disk fails under the data of one entry; everything before it reads well.
private func run(_ fixture: String, failingEntry: String?) throws -> PreflightResult {
    let url = Fixtures.url(fixture)
    var failing: Range<UInt64>?
    if let failingEntry {
        let index = try ZipArchiveReader.read(try ReadOnlyFile(url: url), limits: ReadLimits())
        let position = try #require(index.entries.firstIndex { $0.entryName == failingEntry })
        let start = index.raw.entries[position].dataOffset
        failing = start..<start + 1
    }
    let file = try ReadOnlyFile(url: url, failingRange: failing)
    return preflight(file, fileExtension: url.pathExtension, limits: ReadLimits(), log: SilentLog())
}

@Suite struct PreflightDiskFailureTests {
    /// The content types and the root relationships are read by the detector, the rest after it.
    @Test(arguments: [
        ("A-02/pos_xlsb_bundle_extra_bytes.xlsb", "xl/workbook.bin"),
        ("A-01/pos_shared_image.xlsx", "[Content_Types].xml"),
        ("A-01/pos_shared_image.xlsx", "_rels/.rels"),
        ("A-01/pos_shared_image.xlsx", "xl/_rels/workbook.xml.rels"),
        ("A-01/pos_shared_image.xlsx", "xl/worksheets/_rels/sheet1.xml.rels"),
        ("A-01/pos_shared_image.xlsx", "xl/workbook.xml"),
        ("A-01/pos_shared_image.xlsx", "xl/worksheets/sheet1.xml"),  // read for its encoding only
    ])
    func aDiskFailureRefusesTheFile(fixture: String, entry: String) throws {
        #expect(try run(fixture, failingEntry: nil).context != nil)
        let result = try run(fixture, failingEntry: entry)
        #expect(result.policy.displayVerdict == .unsupported)
        #expect(result.format.diagnostics.first { $0.key == "reason" }?.value == "io.io")
        #expect(result.findings.map(\.code.rawValue) == ["F-01.formatRejected"])
        #expect(result.context == nil && result.package == nil)
    }
}
