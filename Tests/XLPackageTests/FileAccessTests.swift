import Foundation
import Testing

@testable import XLPackage

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite struct ReadOnlyFileTests {
    @Test func opensForReadingOnly() throws {
        try withTemporaryFile(Array("hello".utf8)) { url in
            let file = try ReadOnlyFile(url: url)
            #expect(file.size == 5)
            #expect(fcntl(file.descriptor, F_GETFL) & O_ACCMODE == O_RDONLY)
            #expect(try file.bytes(at: 1, count: 3) == Array("ell".utf8))
            #expect(try file.bytes(at: 5, count: 0).isEmpty)
        }
    }

    @Test(arguments: [(0, 6), (5, 1), (6, 0), (UInt64.max, 1), (1, Int.max), (0, -1)] as [(UInt64, Int)])
    func readPastTheEndIsAnError(offset: UInt64, count: Int) throws {
        try withTemporaryFile(Array("hello".utf8)) { url in
            let file = try ReadOnlyFile(url: url)
            #expect(throws: ZipStructureError.corrupted(.readOutOfBounds)) {
                try file.bytes(at: offset, count: count)
            }
        }
    }

    @Test func openErrors() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "xlopt-missing-\(UUID().uuidString)")
        #expect(throws: FileOpenError.notFound) { try ReadOnlyFile(url: missing) }
        #expect(throws: FileOpenError.notRegularFile) {
            try ReadOnlyFile(url: FileManager.default.temporaryDirectory)
        }
    }

    @Test func fifoDoesNotHang() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "xlopt-fifo-\(UUID().uuidString)")
        #expect(mkfifo(path.path(percentEncoded: false), 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: path) }
        #expect(throws: FileOpenError.notRegularFile) { try ReadOnlyFile(url: path) }
    }
}

@Suite struct MemoryFileTests {
    @Test func readsAsAFileDoes() throws {
        let file = ReadOnlyFile(bytes: Array("hello".utf8))
        #expect(file.size == 5)
        #expect(file.descriptor == -1)
        #expect(FileIdentity(file) == nil)
        #expect(try file.bytes(at: 1, count: 3) == Array("ell".utf8))
        #expect(try file.bytes(at: 5, count: 0).isEmpty)
        var chunks: [[UInt8]] = []
        try file.forEachChunk(of: 2) { chunks.append(Array($0)) }
        #expect(chunks == [Array("he".utf8), Array("ll".utf8), Array("o".utf8)])
    }

    @Test(arguments: [(0, 6), (5, 1), (6, 0), (UInt64.max, 1), (1, Int.max), (0, -1)] as [(UInt64, Int)])
    func readPastTheEndIsAnError(offset: UInt64, count: Int) {
        #expect(throws: ZipStructureError.corrupted(.readOutOfBounds)) {
            try ReadOnlyFile(bytes: Array("hello".utf8)).bytes(at: offset, count: count)
        }
    }

    @Test func emptyBytes() throws {
        let file = ReadOnlyFile(bytes: [])
        #expect(file.size == 0)
        #expect(try file.bytes(at: 0, count: 0).isEmpty)
        #expect(throws: ZipStructureError.self) { try ZipArchiveReader.read(file, limits: ReadLimits()) }
    }

    /// The same archive from the disk and from memory: one index, one content.
    @Test func archiveIsTheSameFromMemory() throws {
        let url = Fixtures.url("NAME-001/neg_power_query.xlsx")
        let limits = ReadLimits()
        let files = [try ReadOnlyFile(url: url), ReadOnlyFile(bytes: Array(try Data(contentsOf: url)))]
        let contents = try files.map { file in
            let package = ZipPackage(
                file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
                budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
            return try package.index.parts.map { try package.stream($0).readAll(maxBytes: 1 << 20) }
        }
        #expect(!contents[0].isEmpty)
        #expect(contents[0] == contents[1])
    }
}

@Suite struct BinaryTests {
    @Test func littleEndian() throws {
        var reader = LittleEndianReader([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15])
        #expect(try reader.u16() == 0x0201)
        #expect(try reader.u32() == 0x0605_0403)
        #expect(try reader.u64() == 0x0E0D_0C0B_0A09_0807)
        #expect(reader.remaining == 1)
        #expect(throws: ZipStructureError.corrupted(.truncatedRecord)) { try reader.u16() }
        #expect(throws: ZipStructureError.corrupted(.truncatedRecord)) { try reader.take(2) }
        #expect(throws: ZipStructureError.corrupted(.truncatedRecord)) { try reader.take(-1) }
        #expect(try reader.take(1) == [15])
    }

    @Test func memorySource() throws {
        let source = MemoryByteSource([1, 2, 3, 4, 5])
        var buffer = [UInt8](repeating: 0, count: 3)
        #expect(try buffer.withUnsafeMutableBytes { try source.read(into: $0) } == 3)
        #expect(buffer == [1, 2, 3])
        #expect(try buffer.withUnsafeMutableBytes { try source.read(into: $0) } == 2)
        #expect(try buffer.withUnsafeMutableBytes { try source.read(into: $0) } == 0)
    }
}

@Suite struct ZipBuilderTests {
    @Test(arguments: [UInt16(0), 8])
    func buildsStoredAndDeflated(method: UInt16) {
        let data = [UInt8](repeating: 0x41, count: 1000)
        let zip = ZipBuilder([ZipBuilder.Entry("a.txt", data, method: method)]).build()
        #expect(Array(zip[0..<4]) == [0x50, 0x4B, 0x03, 0x04])
        #expect(Array(zip[(zip.count - 22)..<(zip.count - 18)]) == [0x50, 0x4B, 0x05, 0x06])
        #expect(method == 0 ? zip.count > 1000 : zip.count < 200)
    }
}
