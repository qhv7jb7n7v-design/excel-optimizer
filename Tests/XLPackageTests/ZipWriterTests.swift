import Foundation
import Testing

@testable import XLPackage

// ZIP writer (design 2.2, 3.1; ADR-0001): no-op byte for byte, replaced entries without a data descriptor,
// deletions, directory order, ZIP64 form kept and the transition to ZIP64. Oracles: Python `zipfile`,
// `unzip -t`, and the reference writer `Tools/fixtures/pkg_reference.py` (same compressed bytes → same file).

enum WriterSupport {
    static let repository = URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLPackageTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()

    struct Opened {
        let file: ReadOnlyFile
        let index: PackageIndex
        var writer: ZipWriter { ZipWriter(source: file, index: index) }
        var package: ZipPackage {
            let limits = ReadLimits()
            return ZipPackage(
                file: file, index: index, limits: limits,
                budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        }
    }

    static func open(_ url: URL) throws -> Opened {
        let file = try ReadOnlyFile(url: url)
        return Opened(file: file, index: try ZipArchiveReader.read(file, limits: ReadLimits()))
    }

    /// Writes into memory; replacements are libdeflate buffers of the source content unless `data` says otherwise.
    static func rewrite(
        _ opened: Opened, actions: [Int: ZipEntryAction] = [:],
        data: ((Int) throws -> ZipReplacementData)? = nil
    ) async throws -> (bytes: [UInt8], result: ZipWriteResult) {
        let sink = MemorySink()
        let result = try await opened.writer.write(to: sink, actions: actions) { entry in
            if let data { return try data(entry) }
            return try libdeflate(content(opened, entry))
        }
        return (sink.bytes, result)
    }

    static func rewrite(
        _ bytes: [UInt8], actions: [Int: ZipEntryAction] = [:],
        data: ((Int) throws -> ZipReplacementData)? = nil
    ) async throws -> (bytes: [UInt8], result: ZipWriteResult) {
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-writer-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await rewrite(try open(url), actions: actions, data: data)
    }

    static func withFile<Result>(_ bytes: [UInt8], _ body: (URL) async throws -> Result) async throws -> Result {
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-writer-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }

    static func content(_ opened: Opened, _ entry: Int) throws -> [UInt8] {
        guard let part = opened.index.entries[entry].part else { return [] }
        return try opened.package.stream(part).readAll(maxBytes: 1 << 30)
    }

    static func libdeflate(_ content: [UInt8]) -> ZipReplacementData {
        .compressed(
            content.withUnsafeBytes { Deflater.compress($0) }, crc32: checksum(content),
            uncompressedSize: UInt64(content.count))
    }

    /// Reads `bytes` back with the own reader and checks CRC and size of every part.
    static func readBack(_ bytes: [UInt8]) throws -> PackageIndex {
        try withTemporaryFile(bytes) { url in
            let opened = try open(url)
            let budget = DecompressionBudget(limit: 1 << 34)
            for position in opened.index.entries.indices {
                try opened.package.verify(entryAt: position, budget: budget)
            }
            return opened.index
        }
    }

    /// Bytes of the local header, data and descriptor of an entry.
    static func entryBytes(_ bytes: [UInt8], _ index: PackageIndex, _ position: Int) -> [UInt8] {
        let entry = index.raw.entries[position]
        return Array(bytes[Int(entry.localOffset)..<Int(entry.endOffset)])
    }

    /// The directory record without its offset (and with the ZIP64 field, if any, as it is).
    static func centralWithoutOffset(_ index: PackageIndex, _ position: Int) -> CentralHeader {
        var header = index.raw.entries[position].central
        header.localOffset = 0
        return header
    }

    // MARK: Oracles

    static let pythonAvailable: Bool = run(["python3", "-I", "-c", "import zipfile"]).status == 0

    static func run(_ arguments: [String], input: Data? = nil) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = arguments
        let stdout = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do {
            try process.run()
            if let input {
                // a writer thread: the child may fill its stdout before it has read all of stdin
                let handle = stdin.fileHandleForWriting
                Thread.detachNewThread {
                    try? handle.write(contentsOf: input)
                    try? handle.close()
                }
            }
            let data = try stdout.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        } catch {
            return (-1, Data())
        }
    }

    /// `zipfile.testzip()` and `unzip -tqq` both accept the file. `allowPrefix`: unzip warns (code 1) about
    /// bytes before the archive.
    static func oraclesAccept(_ url: URL, allowPrefix: Bool = false) -> Bool {
        let zipfile = run([
            "python3", "-I", "-c",
            "import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as z: sys.exit(1 if z.testzip() else 0)",
            url.path,
        ]).status
        let unzip = run(["unzip", "-tqq", url.path]).status
        return zipfile == 0 && (unzip == 0 || (allowPrefix && unzip == 1))
    }

    static func oraclesAccept(_ bytes: [UInt8]) throws -> Bool {
        try withTemporaryFile(bytes) { oraclesAccept($0) }
    }
}

@Suite struct ZipWriterTests {
    typealias W = WriterSupport

    static func entries(_ descriptor: ZipBuilder.Descriptor? = nil, zip64: ZipBuilder.Zip64Mode = .none)
        -> [ZipBuilder.Entry]
    {
        let text = Array(String(repeating: "<row r=\"1\"><c t=\"s\"><v>0</v></c></row>", count: 200).utf8)
        var first = ZipBuilder.Entry("[Content_Types].xml", text, method: 8)
        first.descriptor = descriptor
        first.zip64 = zip64
        var second = ZipBuilder.Entry("xl/media/image1.bin", Array(0..<200).map { UInt8($0) })
        second.zip64 = zip64
        var third = ZipBuilder.Entry("xl/worksheets/sheet1.xml", text + text, method: 8)
        third.descriptor = descriptor
        third.zip64 = zip64
        var fourth = ZipBuilder.Entry("docProps/app.xml", Array("<Properties/>".utf8), method: 8)
        fourth.zip64 = zip64
        return [first, second, third, fourth]
    }

    // MARK: No-op

    @Test func noOpIsByteIdenticalOnSyntheticLayouts() async throws {
        var layouts: [ZipBuilder] = []
        for descriptor in [nil, .signed32, .unsigned32, .signed64, .unsigned64] as [ZipBuilder.Descriptor?] {
            for zip64 in [ZipBuilder.Zip64Mode.none, .localOnly, .sizesOnly, .full] {
                var builder = ZipBuilder(Self.entries(descriptor, zip64: zip64))
                builder.zip64End = zip64 == .full ? .recordAndLocator : .none
                builder.comment = Array("archive comment".utf8)
                builder.centralOrder = [2, 0, 3, 1]
                layouts.append(builder)
            }
        }
        for builder in layouts {
            let source = builder.build()
            let (bytes, result) = try await W.rewrite(source)
            #expect(bytes == source)
            #expect(result.size == Int64(source.count))
            #expect(!result.becameZip64)
            #expect(result.entries.allSatisfy { $0.outcome == .copied })
        }
    }

    // MARK: Replacement

    @Test(arguments: [nil, .signed32, .unsigned32, .signed64, .unsigned64] as [ZipBuilder.Descriptor?])
    func replacedEntryLosesItsDescriptor(_ descriptor: ZipBuilder.Descriptor?) async throws {
        let source = ZipBuilder(Self.entries(descriptor)).build()
        let sourceIndex = try W.readBack(source)
        let (bytes, result) = try await W.rewrite(source, actions: [2: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)

        #expect(index.entries.map(\.entryName) == sourceIndex.entries.map(\.entryName))
        let replaced = index.entries[2]
        #expect(replaced.flags & 0x8 == 0)
        #expect(replaced.dataDescriptorLength == 0)
        #expect(replaced.method == .deflated)
        #expect(replaced.crc32 == sourceIndex.entries[2].crc32)
        #expect(replaced.uncompressedSize == sourceIndex.entries[2].uncompressedSize)
        #expect(!index.hasLocalHeaderMismatch)
        #expect(result.entries[2].outcome == .replaced)
        // name, extra, times, versions: as in the source
        #expect(index.raw.entries[2].local.name == sourceIndex.raw.entries[2].local.name)
        #expect(index.raw.entries[2].local.time == sourceIndex.raw.entries[2].local.time)
        #expect(index.raw.entries[2].central.versionMadeBy == sourceIndex.raw.entries[2].central.versionMadeBy)
        for untouched in [0, 1, 3] {
            #expect(W.entryBytes(bytes, index, untouched) == W.entryBytes(source, sourceIndex, untouched))
            #expect(W.centralWithoutOffset(index, untouched) == W.centralWithoutOffset(sourceIndex, untouched))
        }
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    /// APPNOTE 4.4.3.2: a stored source says "version 1.0" and may carry stray bits 1–2; the deflate entry that
    /// replaces it says 2.0 and has them clear, in both headers (review 0.2, M-12).
    @Test func aReplacedStoredEntryNeedsVersionTwoAndDropsTheDeflateOptionBits() async throws {
        var source = ZipBuilder(Self.entries()).build()
        let name = Array("xl/media/image1.bin".utf8)
        var found: [Int] = []
        for start in 0...(source.count - name.count) where Array(source[start..<start + name.count]) == name {
            found.append(start)
        }
        #expect(found.count == 2)  // the local header and the directory record
        for position in found {
            let isCentral = position >= source.count / 2
            let versionNeeded = position - (isCentral ? 46 - 6 : 30 - 4)
            let flags = versionNeeded + 2
            source[versionNeeded] = 10
            source[versionNeeded + 1] = 0
            source[flags] = 0x6
        }
        let sourceIndex = try W.readBack(source)
        #expect(sourceIndex.raw.entries[1].central.versionNeeded == 10)
        #expect(sourceIndex.raw.entries[1].local.versionNeeded == 10)

        let (bytes, _) = try await W.rewrite(source, actions: [1: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)

        #expect(index.entries[1].method == .deflated)
        for header in [index.raw.entries[1].central.versionNeeded, index.raw.entries[1].local.versionNeeded] {
            #expect(header >= 20)
        }
        #expect(index.raw.entries[1].central.flags & 0x6 == 0)
        #expect(index.raw.entries[1].local.flags & 0x6 == 0)
        // an entry that is deflated already keeps what it had
        #expect(index.raw.entries[0].central.versionNeeded == sourceIndex.raw.entries[0].central.versionNeeded)
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    @Test(arguments: [nil, .signed64, .unsigned32] as [ZipBuilder.Descriptor?])
    func zip64ExtraOnlyInTheLocalHeaderGetsTheNewSizes(_ descriptor: ZipBuilder.Descriptor?) async throws {
        let source = ZipBuilder(Self.entries(descriptor, zip64: .localOnly)).build()
        let sourceIndex = try W.readBack(source)
        let (bytes, result) = try await W.rewrite(source, actions: [0: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)

        let local = index.raw.entries[0].local
        #expect(local.extra.count == sourceIndex.raw.entries[0].local.extra.count)
        // The directory is 32-bit, so the local header has to be too: Excel repairs the book otherwise.
        #expect(UInt64(local.compressedSize) == result.entries[0].compressedSize)
        #expect(UInt64(local.uncompressedSize) == index.raw.entries[0].uncompressedSize)
        #expect(index.raw.entries[0].central.compressedSize == local.compressedSize)
        let field = try #require(try ZipArchiveReader.zip64Field(in: local.extra))
        #expect(ZipBytes.get64(field, at: 0) == UInt64(index.entries[0].uncompressedSize))
        #expect(ZipBytes.get64(field, at: 8) == result.entries[0].compressedSize)
        #expect(!index.hasLocalHeaderMismatch)
        #expect(!index.raw.entries[0].hasCentralZip64Extra)
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    /// Every local ZIP64 field the reader lets through can be written, and what stands after the sizes in it, or after
    /// it, stays (review of 25.12.2026, O-3).
    @Test(arguments: [0, 7, 16, 24, 28], [ZipBuilder.Zip64Mode.none, .centralOnly])
    func localZip64FieldsOfEveryLength(_ count: Int, _ zip64: ZipBuilder.Zip64Mode) async throws {
        var entries = Self.entries(zip64: zip64)
        let tail = [UInt8](repeating: 0xEE, count: max(count - 16, 0))
        let sizes = [UInt8](repeating: 0, count: count - tail.count)
        let foreign: [UInt8] = [0x55, 0x54, 2, 0, 7, 7]
        entries[0].localExtra = [1, 0, UInt8(count), 0] + sizes + tail + foreign
        let source = ZipBuilder(entries).build()
        #expect(try !W.readBack(source).hasLocalHeaderMismatch)
        let (bytes, _) = try await W.rewrite(source, actions: [0: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)
        #expect(!index.hasLocalHeaderMismatch)
        let extra = index.raw.entries[0].local.extra
        #expect(extra.count == entries[0].localExtra.count && extra.suffix(6 + tail.count) == tail + foreign)
        if count >= 16 {
            let field = try #require(try ZipArchiveReader.zip64Field(in: extra))
            #expect(ZipBytes.get64(field, at: 0) == index.raw.entries[0].uncompressedSize)
            #expect(ZipBytes.get64(field, at: 8) == index.raw.entries[0].compressedSize)
        }
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    @Test func zip64FormIsKept() async throws {
        var builder = ZipBuilder(Self.entries(.signed64, zip64: .full))
        builder.zip64End = .recordAndLocator
        builder.comment = Array("kept".utf8)
        let source = builder.build()
        let sourceIndex = try W.readBack(source)
        let (bytes, result) = try await W.rewrite(
            source, actions: [0: .delete, 2: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)

        #expect(!result.becameZip64)
        let end = try #require(index.raw.zip64End)
        let sourceEnd = try #require(sourceIndex.raw.zip64End)
        #expect(end.versionMadeBy == sourceEnd.versionMadeBy && end.recordSize == sourceEnd.recordSize)
        #expect(end.entries == 3)
        #expect(index.raw.end.entries == zipSentinel16 && index.raw.end.centralOffset == zipSentinel32)
        #expect(index.raw.end.comment == Array("kept".utf8))
        for (position, entry) in index.raw.entries.enumerated() {
            #expect(entry.central.localOffset == zipSentinel32)
            #expect(entry.central.extra.count == sourceIndex.raw.entries[position + 1].central.extra.count)
        }
        #expect(index.raw.entries[1].compressedSize == result.entries[1].compressedSize)
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    @Test func notSmallerIsCopiedRaw() async throws {
        let source = ZipBuilder(Self.entries(.signed32)).build()
        let size = try W.readBack(source).entries[2].compressedSize
        let bigger = [UInt8](repeating: 0, count: Int(size))
        // equal size is not smaller (strictly smaller only, PKG-001)
        let (bytes, result) = try await W.rewrite(source, actions: [2: .replace(onlyIfSmaller: true)]) { _ in
            .compressed(bigger, crc32: 0, uncompressedSize: 0)
        }
        #expect(bytes == source)
        #expect(result.entries[2].outcome == .notSmaller)

        let stream: ZipReplacementData = .stream { sink in
            try sink.write(bigger)
            return ZipStreamSummary(crc32: 0, uncompressedSize: 0)
        }
        let (streamed, streamResult) = try await W.rewrite(source, actions: [2: .replace(onlyIfSmaller: true)]) {
            _ in stream
        }
        #expect(streamed == source)
        #expect(streamResult.entries[2].outcome == .notSmaller)

        let positional = try await W.withFile(source) { url in
            let opened = try W.open(url)
            let sink = PositionalMemorySink()
            let result = try await opened.writer.write(to: sink, actions: [2: .replace(onlyIfSmaller: true)]) {
                _ in stream
            }
            #expect(result.entries[2].outcome == .notSmaller)
            return sink.bytes
        }
        #expect(positional == source)
    }

    @Test func streamedReplacementIsTheSameOnPositionalAndAppendOnlySinks() async throws {
        let source = ZipBuilder(Self.entries(.unsigned64)).build()
        try await W.withFile(source) { url in
            let opened = try W.open(url)
            let content = try W.content(opened, 2)
            let data: ZipReplacementData = .stream { sink in
                _ = try Deflater.stream(from: MemoryByteSource(content), to: sink) { false }
                return ZipStreamSummary(crc32: checksum(content), uncompressedSize: UInt64(content.count))
            }
            let positional = PositionalMemorySink()
            let first = try await opened.writer.write(to: positional, actions: [2: .replace(onlyIfSmaller: false)]) {
                _ in data
            }
            let memory = MemorySink()
            let second = try await opened.writer.write(to: memory, actions: [2: .replace(onlyIfSmaller: false)]) {
                _ in data
            }
            #expect(positional.bytes == memory.bytes)
            #expect(first == second)
            #expect(first.entries[2].outcome == .replaced)
            let index = try W.readBack(memory.bytes)
            #expect(index.entries[2].flags & 0x8 == 0)
            if W.pythonAvailable { #expect(try W.oraclesAccept(memory.bytes)) }
        }
    }

    @Test func aStreamThatChangesIsRefused() async throws {
        let source = ZipBuilder(Self.entries()).build()
        var calls = 0
        await #expect(throws: ZipWriterError.streamNotRepeatable(entry: 0)) {
            _ = try await W.rewrite(source, actions: [0: .replace(onlyIfSmaller: false)]) { _ in
                .stream { sink in
                    calls += 1
                    try sink.write([UInt8](repeating: 3, count: calls))
                    return ZipStreamSummary(crc32: 1, uncompressedSize: 1)
                }
            }
        }
    }

    // MARK: Deletion and order

    @Test(arguments: [0, 2, 3])
    func deletion(_ deleted: Int) async throws {
        let source = ZipBuilder(Self.entries(.signed32)).build()
        let sourceIndex = try W.readBack(source)
        let (bytes, result) = try await W.rewrite(source, actions: [deleted: .delete])
        let index = try W.readBack(bytes)
        var names = sourceIndex.entries.map(\.entryName)
        names.remove(at: deleted)
        #expect(index.entries.map(\.entryName) == names)
        #expect(result.entries.map(\.sourceIndex) == [0, 1, 2, 3].filter { $0 != deleted })
        for (position, entry) in result.entries.enumerated() {
            #expect(W.entryBytes(bytes, index, position) == W.entryBytes(source, sourceIndex, entry.sourceIndex))
            #expect(W.centralWithoutOffset(index, position) == W.centralWithoutOffset(sourceIndex, entry.sourceIndex))
        }
        #expect(bytes.count == source.count - Int(sourceIndex.entries[deleted].footprint))
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    @Test func physicalAndDirectoryOrdersAreKeptApart() async throws {
        var builder = ZipBuilder(Self.entries(.unsigned32))
        builder.centralOrder = [3, 1, 0, 2]
        let source = builder.build()
        let sourceIndex = try W.readBack(source)
        // directory index 1 is the second-written entry; delete it and replace directory index 0
        let (bytes, _) = try await W.rewrite(
            source, actions: [1: .delete, 0: .replace(onlyIfSmaller: false)])
        let index = try W.readBack(bytes)
        #expect(index.entries.map(\.entryName) == [0, 2, 3].map { sourceIndex.entries[$0].entryName })
        let physical = index.physicalOrder.map { index.entries[$0].entryName }
        let sourcePhysical = sourceIndex.physicalOrder.map { sourceIndex.entries[$0].entryName }
        #expect(physical == sourcePhysical.filter { $0 != sourceIndex.entries[1].entryName })
        #expect(physical != index.entries.map(\.entryName))
        if W.pythonAvailable { #expect(try W.oraclesAccept(bytes)) }
    }

    @Test func deterministic() async throws {
        let source = try Data(contentsOf: Fixtures.url("PKG-001/pos_weak_deflate.xlsx"))
        let opened = try W.open(Fixtures.url("PKG-001/pos_weak_deflate.xlsx"))
        var actions: [Int: ZipEntryAction] = [:]
        for (position, entry) in opened.index.entries.enumerated() where entry.part != nil {
            actions[position] = .replace(onlyIfSmaller: true)
        }
        let first = try await W.rewrite(opened, actions: actions)
        let second = try await W.rewrite(opened, actions: actions)
        #expect(first.bytes == second.bytes)
        #expect(first.bytes.count < source.count)
        #expect(first.result.entries.contains { $0.outcome == .replaced })
        _ = try W.readBack(first.bytes)
    }

    @Test func invalidActionsAreRefused() async throws {
        var entries = Self.entries()
        entries.append(ZipBuilder.Entry("xl/", []))
        let source = ZipBuilder(entries).build()
        await #expect(throws: ZipWriterError.invalidAction(entry: 4)) {
            _ = try await W.rewrite(source, actions: [4: .replace(onlyIfSmaller: false)])
        }
        await #expect(throws: ZipWriterError.invalidAction(entry: 9)) {
            _ = try await W.rewrite(source, actions: [9: .delete])
        }
    }

    @Test func cancellationStopsTheWriter() async throws {
        let source = ZipBuilder(Self.entries()).build()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await W.rewrite(source)
        }
        await #expect(throws: ZipWriterError.cancelled) { _ = try await task.value }
    }

    // MARK: ZIP64 transition (ADR-0001, the test moved here from 1.4)

    /// Field arithmetic on a sink that pretends to start past 4 GiB: offsets no longer fit.
    @Test(arguments: [ZipBuilder.Zip64Mode.none, .sizesOnly])
    func offsetsPast4GiBAddZip64Fields(_ zip64: ZipBuilder.Zip64Mode) async throws {
        let source = ZipBuilder(Self.entries(.signed32, zip64: zip64)).build()
        try await W.withFile(source) { url in
            let opened = try W.open(url)
            let sink = PositionalMemorySink(base: 5 << 30)
            let result = try await opened.writer.write(to: sink, actions: [2: .replace(onlyIfSmaller: false)]) {
                try W.libdeflate(W.content(opened, $0))
            }
            #expect(result.becameZip64)
            #expect(result.entries.allSatisfy { $0.localOffset >= 5 << 30 })
        }
    }

    /// The real thing on a sparse file: the archive starts 5 GiB into the file, so every offset and the
    /// directory need ZIP64 although the source has none. Readers: own, `zipfile`, `unzip -t`.
    @Test(arguments: [ZipBuilder.Zip64Mode.none, .sizesOnly])
    func transitionToZip64OnASparseFile(_ zip64: ZipBuilder.Zip64Mode) async throws {
        let source = ZipBuilder(Self.entries(.signed32, zip64: zip64)).build()
        try await W.withFile(source) { url in
            let opened = try W.open(url)
            #expect(opened.index.raw.zip64End == nil)
            let outputURL = FileManager.default.temporaryDirectory.appending(path: "xlopt-zip64-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: outputURL) }
            let output = try OutputFile(creating: outputURL)
            try output.truncate(to: 5 << 30)
            let result = try await opened.writer.write(
                to: output, actions: [1: .delete, 2: .replace(onlyIfSmaller: false)]
            ) { try W.libdeflate(W.content(opened, $0)) }
            try output.synchronize()
            try output.close()
            #expect(result.becameZip64)

            let written = try W.open(outputURL)
            #expect(written.index.unaccounted == [ByteRange(offset: 0, length: 5 << 30)])
            let end = try #require(written.index.raw.zip64End)
            #expect(end.entries == 3 && end.centralOffset > 5 << 30)
            #expect(written.index.raw.end.centralOffset == zipSentinel32)
            #expect(written.index.raw.end.entries == 3)  // the count still fits: stays 32-bit
            for (position, entry) in written.index.raw.entries.enumerated() {
                #expect(entry.central.localOffset == zipSentinel32)
                #expect(entry.localOffset == result.entries[position].localOffset)
                let sourcePosition = result.entries[position].sourceIndex
                if result.entries[position].outcome == .copied {
                    let original = opened.index.raw.entries[sourcePosition]
                    #expect(
                        try written.file.bytes(at: entry.localOffset, count: Int(entry.endOffset - entry.localOffset))
                            == Array(source[Int(original.localOffset)..<Int(original.endOffset)]))
                    // besides the offset only the ZIP64 field differs
                    var expected = original.central
                    expected.extra = []
                    var got = entry.central
                    got.extra = []
                    got.localOffset = original.central.localOffset
                    #expect(got == expected)
                }
            }
            let budget = DecompressionBudget(limit: 1 << 30)
            for position in written.index.entries.indices {
                try written.package.verify(entryAt: position, budget: budget)
            }
            if W.pythonAvailable { #expect(W.oraclesAccept(outputURL, allowPrefix: true)) }
        }
    }

    // MARK: Fixtures and the public corpus in the repository

    /// Every fixture and every book of `Tests/Corpus/public/` that the reader accepts comes out byte for
    /// byte; with unaccounted bytes the result is the source without them.
    @Test func noOpOnAllFixturesAndThePublicCorpus() async throws {
        let folders = ["F-01", "A-01", "A-02", "A-03", "PKG-001", "PKG-003", "META-001"]
        var files = try folders.flatMap { try Fixtures.files($0) }
        let corpus = W.repository.appending(path: "Tests/Corpus/public")
        let enumerator = FileManager.default.enumerator(at: corpus, includingPropertiesForKeys: nil)
        files += (enumerator?.allObjects as? [URL] ?? [])
            .filter { ["xlsx", "xlsm", "xlsb", "xltx", "xltm", "xlam"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }

        var identical = 0
        var withoutGaps = 0
        var rejected = 0
        var failures: [String] = []
        for url in files {
            guard let opened = try? W.open(url) else {
                rejected += 1
                continue
            }
            let source = try Array(Data(contentsOf: url))
            let (bytes, result) = try await W.rewrite(opened)
            if opened.index.unaccounted.isEmpty {
                if bytes == source { identical += 1 } else { failures.append(url.lastPathComponent) }
            } else {
                let gaps = opened.index.unaccounted.reduce(0) { $0 + $1.length }
                if Int64(bytes.count) == Int64(source.count) - gaps, (try? W.readBack(bytes)) != nil {
                    withoutGaps += 1
                } else {
                    failures.append(url.lastPathComponent)
                }
            }
            #expect(result.size == Int64(bytes.count))
        }
        print(
            "WRITER no-op: \(files.count) files, \(identical) identical, \(withoutGaps) without gaps, "
                + "\(rejected) rejected by the reader")
        #expect(failures == [])
        #expect(identical > 100)
    }
}

/// The reference writer of the techcards (`pkg_reference.write_zip`) given the same compressed bytes must
/// produce the same file: raw copies, cleared bit 3, method 8, ZIP64 form, directory and EOCD.
@Suite struct ZipWriterReferenceTests {
    typealias W = WriterSupport

    struct Planned: Decodable {
        let deleted: [String]
        let edited: [String: String]  // entry name → base64 of the new content
        let recompress: [String]
    }

    struct Replaced: Encodable {
        let data: String
        let crc: UInt32
        let usize: UInt64
    }

    struct Item: Encodable {
        let deleted: [String]
        let replaced: [String: Replaced]
    }

    static let script = """
        import base64, json, sys
        sys.path.insert(0, sys.argv[1])
        import pkg_reference as R
        request = json.load(sys.stdin)
        out = {}
        if request["phase"] == 1:
            write_zip, deflate = R.write_zip, R.deflate
            for path in request["paths"]:
                try:
                    p = R.plan(path)
                except Exception:
                    continue
                if p["writeBlockers"]:
                    continue
                captured = {}
                def capture(b, z, deleted, new_data):
                    captured["deleted"] = sorted(deleted)
                    captured["edited"] = {n: base64.b64encode(v[0]).decode() for n, v in new_data.items()}
                    return b""
                R.write_zip, R.deflate = capture, (lambda data: data)
                R.apply(path, p)
                R.write_zip, R.deflate = write_zip, deflate
                pkg001 = p["operations"].get("PKG-001", {}).get("replace", [])
                out[path] = {"deleted": captured["deleted"], "edited": captured["edited"],
                             "recompress": [n for n in pkg001 if n not in captured["edited"]]}
        else:
            for path, item in request["items"].items():
                b = open(path, "rb").read()
                new = {n: (base64.b64decode(v["data"]), v["crc"], v["usize"]) for n, v in item["replaced"].items()}
                out[path] = base64.b64encode(R.write_zip(b, R.read_zip(b), set(item["deleted"]), new)).decode()
        json.dump(out, sys.stdout)
        """

    static func python<T: Decodable>(_ request: [String: Any], as: T.Type) throws -> T {
        let input = try JSONSerialization.data(withJSONObject: request)
        let tools = W.repository.appending(path: "Tools/fixtures").path
        let (status, output) = W.run(["python3", "-I", "-c", script, tools], input: input)
        try #require(status == 0)
        return try JSONDecoder().decode(T.self, from: output)
    }

    @Test(.enabled(if: WriterSupport.pythonAvailable, "python3 is not available"))
    func sameBytesAsTheReferenceWriter() async throws {
        let files = try ["PKG-001", "PKG-003", "META-001"].flatMap { try Fixtures.files($0) }
            .filter { ["xlsx", "xlsm", "xlsb"].contains($0.pathExtension) }
        let plans = try Self.python(["phase": 1, "paths": files.map(\.path)], as: [String: Planned].self)

        var ours: [String: [UInt8]] = [:]
        var items: [String: Item] = [:]
        for (path, planned) in plans {
            let opened = try W.open(URL(filePath: path))
            let names = opened.index.entries.map(\.entryName)
            var actions: [Int: ZipEntryAction] = [:]
            var contents: [Int: [UInt8]] = [:]
            for name in planned.deleted {
                actions[try #require(names.firstIndex(of: name))] = .delete
            }
            for (name, base64) in planned.edited {
                let position = try #require(names.firstIndex(of: name))
                actions[position] = .replace(onlyIfSmaller: false)
                contents[position] = Array(try #require(Data(base64Encoded: base64)))
            }
            for name in planned.recompress {
                let position = try #require(names.firstIndex(of: name))
                actions[position] = .replace(onlyIfSmaller: true)
                contents[position] = try W.content(opened, position)
            }
            var buffers: [Int: [UInt8]] = [:]
            let (bytes, result) = try await W.rewrite(opened, actions: actions) { position in
                let content = contents[position] ?? []
                let compressed = content.withUnsafeBytes { Deflater.compress($0) }
                buffers[position] = compressed
                return .compressed(compressed, crc32: checksum(content), uncompressedSize: UInt64(content.count))
            }
            var replaced: [String: Replaced] = [:]
            for entry in result.entries where entry.outcome == .replaced {
                let content = contents[entry.sourceIndex] ?? []
                replaced[names[entry.sourceIndex]] = Replaced(
                    data: Data(buffers[entry.sourceIndex] ?? []).base64EncodedString(), crc: checksum(content),
                    usize: UInt64(content.count))
            }
            ours[path] = bytes
            items[path] = Item(deleted: planned.deleted, replaced: replaced)
        }
        let itemsJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(items))
        let reference = try Self.python(["phase": 2, "items": itemsJSON], as: [String: String].self)

        var same = 0
        for (path, bytes) in ours {
            let encoded = try #require(reference[path])
            let expected = Array(try #require(Data(base64Encoded: encoded)))
            #expect(bytes == expected, "\(URL(filePath: path).lastPathComponent)")
            if bytes == expected { same += 1 }
        }
        print("WRITER reference: \(same) of \(ours.count) writable PKG/META fixtures byte-identical to write_zip")
        #expect(ours.count >= 20)
    }

    @Test(.enabled(if: WriterSupport.pythonAvailable, "python3 is not available"))
    func oraclesRejectADamagedArchive() throws {
        var bytes = ZipBuilder(ZipWriterTests.entries()).build()
        let index = try W.readBack(bytes)
        bytes[Int(index.raw.entries[2].dataOffset) + 3] ^= 0x5A
        #expect(try !W.oraclesAccept(bytes))
    }
}
