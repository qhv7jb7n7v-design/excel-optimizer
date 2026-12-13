import Foundation
import Testing

@testable import XLPackage

func package(
    _ url: URL, limits: ReadLimits = ReadLimits(), budget: DecompressionBudget? = nil
) throws -> ZipPackage {
    let file = try ReadOnlyFile(url: url)
    return ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
        budget: budget ?? DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
}

/// The file may be removed once the package is open: the descriptor stays.
func package(
    _ builder: ZipBuilder, limits: ReadLimits = ReadLimits(), budget: DecompressionBudget? = nil
) throws -> ZipPackage {
    try withTemporaryFile(builder.build()) { url in
        try package(url, limits: limits, budget: budget)
    }
}

/// Reads to the end in chunks of `chunk` bytes.
func drain(_ stream: PartStream, chunk: Int = 4096) throws -> [UInt8] {
    var result: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: chunk)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { return result }
        result += buffer[0..<count]
    }
}

private func part(_ name: String) -> PartName {
    PartName(rawValue: "/" + name)
}

@Suite struct PartStreamTests {
    /// Compressible but not trivially so, longer than one input chunk.
    static let data: [UInt8] = (0..<300_000).map { UInt8(truncatingIfNeeded: ($0 * 7 + $0 / 251) % 97) }

    @Test(arguments: [UInt16(0), 8], [1, 1000, 1 << 20])
    func roundTrip(method: UInt16, chunk: Int) throws {
        let data = chunk == 1 ? Array(Self.data.prefix(3000)) : Self.data
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", data, method: method)]))
        let stream = try package.stream(part("a.bin"))
        #expect(try drain(stream, chunk: chunk) == data)
        #expect(stream.isFinished && stream.produced == Int64(data.count))
        #expect(try drain(stream) == [])
    }

    @Test(arguments: [UInt16(0), 8])
    func emptyPart(method: UInt16) throws {
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", [], method: method)]))
        let stream = try package.stream(part("a.bin"))
        #expect(try drain(stream) == [])
        #expect(stream.isFinished)
    }

    @Test func missingPart() throws {
        let package = try package(ZipBuilder([ZipBuilder.Entry("dir/", [])]))
        #expect(throws: PartReadError.missing) { try package.stream(part("a.bin")) }
        #expect(throws: PartReadError.missing) { try package.stream(part("dir/")) }
    }

    @Test(arguments: [UInt16(0), 8], [UInt64(299_999), 300_001])
    func declaredSizeDisagrees(method: UInt16, declared: UInt64) throws {
        var entry = ZipBuilder.Entry("a.bin", Self.data, method: method)
        entry.declaredSize = declared
        let stream = try package(ZipBuilder([entry])).stream(part("a.bin"))
        #expect(throws: PartReadError.sizeMismatch) { try drain(stream) }
        #expect(throws: PartReadError.sizeMismatch) { try drain(stream) }  // the error stays
        #expect(!stream.isFinished)
    }

    @Test(arguments: [UInt16(0), 8])
    func crcMismatch(method: UInt16) throws {
        var entry = ZipBuilder.Entry("a.bin", Self.data, method: method)
        entry.crc = 1
        let package = try package(ZipBuilder([entry, ZipBuilder.Entry("b.bin", [1, 2, 3])]))
        #expect(throws: PartReadError.crcMismatch) { try drain(package.stream(part("a.bin"))) }
        // the error belongs to the part, not to the file
        #expect(try drain(package.stream(part("b.bin"))) == [1, 2, 3])
    }

    @Test func brokenDeflateData() throws {
        let compressed = deflate(Self.data)
        for stored in [Array(compressed.dropLast(10)), compressed + [0, 0, 0], [0xFF, 0xFF, 0xFF], []] {
            var entry = ZipBuilder.Entry("a.bin", Self.data, method: 8)
            entry.stored = stored
            let stream = try package(ZipBuilder([entry])).stream(part("a.bin"))
            #expect(throws: PartReadError.inflate, "\(stored.count)") { try drain(stream) }
        }
    }

    @Test func partSizeLimit() throws {
        var limits = ReadLimits()
        limits.maxPartUncompressedBytes = 100
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", Self.data)]), limits: limits)
        #expect(throws: PartReadError.limitExceeded(.partSize)) { try package.stream(part("a.bin")) }
    }

    /// Incompressible bytes followed by zeros: the share of the former sets the ratio.
    static func mixed(total: Int, incompressible: Int) -> [UInt8] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var data = [UInt8](repeating: 0, count: total)
        for index in 0..<incompressible {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            data[index] = UInt8(truncatingIfNeeded: state >> 32)
        }
        return data
    }

    @Test func ratioDefaults() {
        #expect(ReadLimits().maxCompressionRatio == 200)
        #expect(ReadLimits().ratioCheckAfterBytes == 1 << 20)
    }

    /// The ratio is not looked at up to 1 MiB, whatever it is; one byte more and it is (ADR-0009).
    @Test(arguments: [(1 << 20, false), ((1 << 20) + 1, true)])
    func ratioStartsAboveOneMebibyte(size: Int, refused: Bool) throws {
        let zeros = [UInt8](repeating: 0, count: size)
        let stream = try package(ZipBuilder([ZipBuilder.Entry("a.bin", zeros, method: 8)])).stream(part("a.bin"))
        if refused {
            #expect(throws: PartReadError.limitExceeded(.ratio)) { try drain(stream) }
        } else {
            #expect(try drain(stream).count == size)
        }
    }

    /// About 180:1 passes and about 230:1 does not, with the default limits.
    @Test(arguments: [(19_200, false), (14_200, true)])
    func ratioBound(incompressible: Int, refused: Bool) throws {
        let data = Self.mixed(total: 4 << 20, incompressible: incompressible)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", data, method: 8)]))
        let ratio = Int64(data.count) / (try #require(package.index.entry(for: part("a.bin")))).compressedSize
        let limit = ReadLimits().maxCompressionRatio
        #expect(refused ? ratio > limit && ratio < 260 : ratio < limit && ratio > 150)
        if refused {
            #expect(throws: PartReadError.limitExceeded(.ratio)) { try drain(package.stream(part("a.bin"))) }
        } else {
            #expect(try drain(package.stream(part("a.bin"))) == data)
        }
    }

    @Test func ratioLimit() throws {
        var limits = ReadLimits()
        limits.ratioCheckAfterBytes = 1 << 20
        let zeros = [UInt8](repeating: 0, count: 4 << 20)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", zeros, method: 8)]), limits: limits)
        #expect(throws: PartReadError.limitExceeded(.ratio)) { try drain(package.stream(part("a.bin"))) }
    }

    @Test func totalBudgetIsSharedByParts() throws {
        let data = [UInt8](repeating: 7, count: 1000)
        let builder = ZipBuilder(["a", "b", "c"].map { ZipBuilder.Entry($0, data) })
        let package = try package(builder, budget: DecompressionBudget(limit: 1500))
        #expect(try drain(package.stream(part("a"))).count == 1000)
        #expect(throws: PartReadError.limitExceeded(.total)) { try drain(package.stream(part("b"))) }
        #expect(throws: PartReadError.limitExceeded(.total)) { try drain(package.stream(part("c"))) }
    }

    @Test(arguments: [UInt16(0), 8])
    func prefix(method: UInt16) throws {
        var entry = ZipBuilder.Entry("a.bin", Self.data, method: method)
        entry.crc = 1  // noticed only when the part ends
        let package = try package(ZipBuilder([entry]))
        let size = Int64(Self.data.count)

        let short = try package.prefix(part("a.bin"), upTo: 1000)
        var buffer = [UInt8](repeating: 0, count: 4096)
        #expect(try buffer.withUnsafeMutableBytes { try short.read(into: $0) } == 1000)
        #expect(Array(buffer.prefix(1000)) == Array(Self.data.prefix(1000)))
        #expect(throws: PartReadError.limitExceeded(.prefix)) { try drain(short) }

        // the part ends exactly at, or before, the limit: CRC is checked
        for limit in [size, size + 1] {
            #expect(throws: PartReadError.crcMismatch) { try drain(package.prefix(part("a.bin"), upTo: limit)) }
        }
    }

    @Test(arguments: [UInt16(0), 8])
    func prefixThatFits(method: UInt16) throws {
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", Self.data, method: method)]))
        let stream = try package.prefix(part("a.bin"), upTo: Int64(Self.data.count))
        #expect(try drain(stream) == Self.data)
        #expect(stream.isFinished)
    }

    @Test func readAll() throws {
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", Self.data, method: 8)]))
        #expect(try package.stream(part("a.bin")).readAll(maxBytes: 300_000) == Self.data)
        #expect(throws: PartReadError.limitExceeded(.partSize)) {
            try package.stream(part("a.bin")).readAll(maxBytes: 299_999)
        }
    }

    @Test func parallelReaders() async throws {
        let names = ["a", "b", "c", "d"]
        let package = try package(ZipBuilder(names.map { ZipBuilder.Entry($0, Self.data, method: 8) }))
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for name in names {
                group.addTask { try drain(package.stream(part(name))) == Self.data }
            }
            for try await equal in group { #expect(equal) }
        }
    }

    @Test func everyPartOfEveryFixture() throws {
        var parts = 0
        var failures: [String] = []
        for url in try Fixtures.all() {
            let name = url.lastPathComponent
            guard ZipFixtureLayoutTests.refused[name] == nil,
                try Data(contentsOf: url).starts(with: [0x50, 0x4B])
            else { continue }
            let package = try package(url)
            for part in package.index.parts {
                do {
                    let stream = try package.stream(part)
                    _ = try drain(stream, chunk: 64 << 10)
                    if !stream.isFinished { failures.append("\(name) \(part.rawValue): not finished") }
                } catch {
                    failures.append("\(name) \(part.rawValue): \(error)")
                }
                parts += 1
            }
        }
        #expect(failures == [])
        #expect(parts > 500)
    }
}
