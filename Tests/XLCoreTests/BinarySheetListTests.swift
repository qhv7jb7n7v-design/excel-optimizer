import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func little(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

private func wide(_ text: String) -> [UInt8] {
    little(UInt32(text.utf16.count)) + text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
}

/// A `BrtBundleSh` of a visible sheet with the relationship "r1".
private func bundleSheet(name: [UInt8], extra: [UInt8] = []) -> [UInt8] {
    let payload = little(0) + little(1) + wide("r1") + name + extra
    return [0x9C, 0x01, UInt8(payload.count)] + payload
}

private let endOfBundle: [UInt8] = [0x90, 0x01, 0x00]

private func sheets(_ workbook: [UInt8], limits: ReadLimits = ReadLimits()) async throws -> SheetDirectory {
    var parts = smallWorkbook()
    parts[0].data = Array(
        String(decoding: parts[0].data, as: UTF8.self)
            .replacing("/xl/workbook.xml", with: "/xl/workbook.bin")
            .replacing(
                "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
                with: "application/vnd.ms-excel.sheet.binary.macroEnabled.main"
            ).utf8)
    parts[1].data = Array(
        String(decoding: parts[1].data, as: UTF8.self).replacing("workbook.xml", with: "workbook.bin").utf8)
    parts[2] = PackagePart("xl/workbook.bin", "")
    parts[2].data = workbook
    parts[3] = PackagePart("xl/_rels/workbook.bin.rels", String(decoding: parts[3].data, as: UTF8.self))
    let result = try await withFile(zip(parts), extension: "xlsb") {
        await preflight($0, limits: limits, log: SilentLog())
    }
    return try #require(result.context).sheets
}

@Suite struct BinarySheetListTests {
    @Test func oneSheet() async throws {
        let found = try await sheets(bundleSheet(name: wide("S")) + endOfBundle)
        #expect(found.source == .bundleSh)
        #expect(found.entries.map(\.part?.rawValue) == ["/xl/worksheets/sheet1.xml"])
    }

    @Test func aNullNameIsDamage() async throws {
        let found = try await sheets(bundleSheet(name: little(.max)) + endOfBundle)
        #expect(found.entries.map(\.name) == [.unavailable(.malformed)])
        #expect(found.entries.map(\.part?.rawValue) == ["/xl/worksheets/sheet1.xml"])
    }

    /// Current behaviour: bytes after the name are ignored.
    @Test func extraBytesAfterTheNameAreAccepted() async throws {
        let found = try await sheets(bundleSheet(name: wide("S"), extra: [0, 0]) + endOfBundle)
        #expect(found.source == .bundleSh)
        #expect(found.entries.count == 1)
    }

    @Test func aListLongerThanThePrefix() async throws {
        var limits = ReadLimits()
        limits.defaultPrefixBytes = 8
        let found = try await sheets(bundleSheet(name: wide("S")) + endOfBundle, limits: limits)
        #expect(found.source == .partNamesOnly)
        #expect(found.entries.map(\.name) == [.unavailable(.limitExceeded)])
    }
}
