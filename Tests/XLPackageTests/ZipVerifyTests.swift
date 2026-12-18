import Testing

@testable import XLPackage

private func part(_ name: String) -> PartName {
    PartName(rawValue: "/" + name)
}

/// `ZipPackage.verify` is the check of CRC without the limit of ratio (ADR-0010, §5, decision Р-4).
@Suite struct ZipVerifyTests {
    private func position(_ package: ZipPackage, _ name: String) throws -> Int {
        try #require(package.index.entries.firstIndex { $0.part == part(name) })
    }

    /// 4 MiB of one incompressible kilobyte, then zeros: about 300:1, over the limit of analysis.
    @Test func aPartOver200To1IsRefusedByTheReaderButVerified() throws {
        let data = PartStreamTests.mixed(total: 4 << 20, incompressible: 13_000)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", data, method: 8)]))
        let entry = try #require(package.index.entry(for: part("a.bin")))
        let ratio = Int64(data.count) / entry.compressedSize
        #expect(ratio > 200 && ratio < 400)
        #expect(throws: PartReadError.limitExceeded(.ratio)) { try drain(package.stream(part("a.bin"))) }
        let budget = DecompressionBudget(limit: 16 << 30)
        try package.verify(entryAt: try position(package, "a.bin"), budget: budget)
    }

    @Test func aWrongCRCIsFoundInAPartOver200To1() throws {
        let data = [UInt8](repeating: 0, count: 3 << 20)
        var entry = ZipBuilder.Entry("a.bin", data, method: 8)
        entry.crc = 1
        let package = try package(ZipBuilder([entry]))
        #expect(throws: PartReadError.crcMismatch) {
            try package.verify(entryAt: 0, budget: DecompressionBudget(limit: 16 << 30))
        }
    }

    @Test func theBudgetAndThePartLimitStillApply() throws {
        let data = [UInt8](repeating: 0, count: 3 << 20)
        let archive = try package(ZipBuilder([ZipBuilder.Entry("a.bin", data, method: 8)]))
        #expect(throws: PartReadError.limitExceeded(.total)) {
            try archive.verify(entryAt: 0, budget: DecompressionBudget(limit: 1 << 20))
        }
        var limits = ReadLimits()
        limits.maxPartUncompressedBytes = 1 << 20
        let small = try package(ZipBuilder([ZipBuilder.Entry("a.bin", data, method: 8)]), limits: limits)
        #expect(throws: PartReadError.limitExceeded(.partSize)) {
            try small.verify(entryAt: 0, budget: DecompressionBudget(limit: 16 << 30))
        }
    }

    @Test func aStoredAndAnEmptyPartAreVerified() throws {
        let package = try package(
            ZipBuilder([ZipBuilder.Entry("a.bin", [1, 2, 3]), ZipBuilder.Entry("b.bin", [], method: 8)]))
        let budget = DecompressionBudget(limit: 1 << 20)
        try package.verify(entryAt: 0, budget: budget)
        try package.verify(entryAt: 1, budget: budget)
    }
}
