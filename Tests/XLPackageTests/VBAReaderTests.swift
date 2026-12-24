import Foundation
import Testing

@testable import XLPackage

// MARK: a project built in memory

/// A compound file of version 3 with a storage tree of two levels; every stream sits in the regular FAT or in the
/// mini stream by its size. Fields can be broken after `build`: the offsets are kept.
private struct Container {
    static let end: UInt32 = 0xFFFF_FFFE
    static let none: UInt32 = 0xFFFF_FFFF

    var bytes: [UInt8]
    let fatOffset: Int
    let miniFATOffset: Int
    let directoryOffset: Int
    let names: [String]  // of the directory entries

    init(_ storages: [(name: String, streams: [(String, [UInt8])])]) {
        var entries = [(name: "Root Entry", type: UInt8(5), child: Self.none, next: Self.none, data: [UInt8]())]
        var previousStorage = 0
        for storage in storages {
            let position = entries.count
            entries.append((storage.name, 1, Self.none, Self.none, []))
            if previousStorage == 0 {
                entries[0].child = UInt32(position)
            } else {
                entries[previousStorage].next = UInt32(position)
            }
            previousStorage = position
            for (index, stream) in storage.streams.enumerated() {
                if index == 0 {
                    entries[position].child = UInt32(entries.count)
                } else {
                    entries[entries.count - 1].next = UInt32(entries.count)
                }
                entries.append((stream.0, 2, Self.none, Self.none, stream.1))
            }
        }
        func sectors(_ count: Int) -> Int { (count + 511) / 512 }
        func chain(_ first: Int, _ count: Int, _ table: inout [UInt32]) {
            for index in 0..<count { table.append(index == count - 1 ? Self.end : UInt32(first + index + 1)) }
        }
        // the mini stream and its table
        var mini: [UInt8] = []
        var miniTable: [UInt32] = []
        var starts = [UInt32](repeating: Self.end, count: entries.count)
        for (index, entry) in entries.enumerated() where !entry.data.isEmpty && entry.data.count < 4096 {
            starts[index] = UInt32(mini.count / 64)
            chain(mini.count / 64, (entry.data.count + 63) / 64, &miniTable)
            mini += entry.data + [UInt8](repeating: 0, count: (64 - entry.data.count % 64) % 64)
        }
        // sectors: FAT, mini FAT, directory, mini stream, large streams
        let large = entries.indices.filter { entries[$0].data.count >= 4096 }
        let after =
            sectors(miniTable.count * 4) + sectors(entries.count * 128) + sectors(mini.count)
            + large.reduce(0) { $0 + sectors(entries[$1].data.count) }
        var fatCount = 1
        while fatCount * 128 < after + fatCount { fatCount += 1 }
        var fat = [UInt32](repeating: 0xFFFF_FFFD, count: fatCount)
        let miniFATStart = fat.count
        chain(fat.count, sectors(miniTable.count * 4), &fat)
        let directoryStart = fat.count
        chain(fat.count, sectors(entries.count * 128), &fat)
        let miniStart = fat.count
        chain(fat.count, sectors(mini.count), &fat)
        for index in large {
            starts[index] = UInt32(fat.count)
            chain(fat.count, sectors(entries[index].data.count), &fat)
        }

        func padded(_ bytes: [UInt8], _ filler: UInt8 = 0) -> [UInt8] {
            bytes + [UInt8](repeating: filler, count: (512 - bytes.count % 512) % 512)
        }
        func table(_ values: [UInt32]) -> [UInt8] {
            var out: [UInt8] = []
            for value in values { out.le32(value) }
            return padded(out, 0xFF)
        }
        var directory: [UInt8] = []
        for (index, entry) in entries.enumerated() {
            var name: [UInt8] = []
            for unit in entry.name.utf16 { name.le16(unit) }
            directory += name + [UInt8](repeating: 0, count: 64 - name.count)
            directory.le16(UInt16(name.count + 2))
            directory += [entry.type, 1]
            directory.le32(Self.none)
            directory.le32(entry.next)
            directory.le32(entry.child)
            directory += [UInt8](repeating: 0, count: 36)
            directory.le32(index == 0 ? (mini.isEmpty ? Self.end : UInt32(miniStart)) : starts[index])
            directory.le64(UInt64(index == 0 ? mini.count : entry.data.count))
        }
        var head: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 16)
        for value: UInt16 in [0x3E, 3, 0xFFFE, 9, 6] { head.le16(value) }
        head += [UInt8](repeating: 0, count: 6)
        let miniFATCount = directoryStart - miniFATStart
        for value in [
            0, UInt32(fatCount), UInt32(directoryStart), 0, 4096, miniFATCount == 0 ? Self.end : UInt32(miniFATStart),
            UInt32(miniFATCount), Self.end, 0,
        ] { head.le32(value) }
        for index in 0..<109 { head.le32(index < fatCount ? UInt32(index) : Self.none) }

        bytes = head + table(fat)
        fatOffset = 512
        miniFATOffset = 512 * (miniFATStart + 1)
        directoryOffset = 512 * (directoryStart + 1)
        if !miniTable.isEmpty { bytes += table(miniTable) }
        bytes += padded(directory) + padded(mini)
        for index in large { bytes += padded(entries[index].data) }
        names = entries.map(\.name)
    }

    mutating func put32(_ value: UInt32, at offset: Int) {
        var field: [UInt8] = []
        field.le32(value)
        bytes.replaceSubrange(offset..<offset + 4, with: field)
    }

    func entry(_ name: String) -> Int { directoryOffset + 128 * (names.firstIndex(of: name) ?? 0) }
}

/// Literals only, 8 to a flag byte.
private func compressed(_ bytes: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [1]
    for start in stride(from: 0, to: bytes.count, by: 3000) {
        var chunk: [UInt8] = []
        let part = bytes[start..<min(start + 3000, bytes.count)]
        for first in stride(from: part.startIndex, to: part.endIndex, by: 8) {
            chunk += [0] + part[first..<min(first + 8, part.endIndex)]
        }
        out.le16(UInt16(chunk.count - 1) | 0xB000)
        out += chunk
    }
    return out
}

private func record(_ kind: UInt16, _ data: [UInt8], size: UInt32? = nil) -> [UInt8] {
    var out: [UInt8] = []
    out.le16(kind)
    out.le32(size ?? UInt32(data.count))
    return out + data
}

private func u16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

private let cache: [UInt8] = Array("cache".utf8)

private func moduleRecords(_ name: String, offset: UInt32 = UInt32(cache.count)) -> [UInt8] {
    var start: [UInt8] = []
    start.le32(offset)
    let unicode = name.utf16.flatMap { u16(Int($0)) }
    return record(0x19, Array(name.utf8)) + record(0x1A, Array(name.utf8)) + record(0x32, unicode)
        + record(0x31, start) + record(0x21, []) + record(0x2B, [])
}

private func directory(_ names: [String], page: Int = 1251) -> [UInt8] {
    record(3, u16(page)) + record(9, [1, 0, 0, 0, 1, 0], size: 4) + record(15, u16(names.count))
        + names.flatMap { moduleRecords($0) } + record(16, [])
}

private func container(
    _ modules: [(String, [UInt8])], page: Int = 1251, dir: [UInt8]? = nil, forms: [[UInt8]] = [],
    others: [(String, [UInt8])] = []
) -> Container {
    let streams = modules.map { ($0.0, cache + compressed($0.1)) } + others
    let dir = compressed(dir ?? directory(modules.map(\.0), page: page))
    return Container(
        [("VBA", [("dir", dir)] + streams)] + forms.enumerated().map { ("Form\($0.offset)", [("f", $0.element)]) })
}

private func read(_ project: [UInt8], limits: ReadLimits = ReadLimits(), method: UInt16 = 0) throws -> VBAReading {
    let file = ReadOnlyFile(bytes: ZipBuilder([ZipBuilder.Entry("xl/vbaProject.bin", project, method: method)]).build())
    let package = ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    return VBAReader.read(PartName(rawValue: "/xl/vbaProject.bin"), in: package, limits: limits)
}

extension VBAReading {
    fileprivate var project: VBAProject? { if case .project(let project) = self { project } else { nil } }
    fileprivate var defect: VBADefect? { if case .unreadable(let defect) = self { defect } else { nil } }
}

private let source = "Attribute VB_Name = \"Module1\"\r\nRange(\"Rate\")\r\n"

@Suite struct VBAReaderTests {
    private func readings(_ url: URL) throws -> [VBAReading] {
        let limits = ReadLimits()
        let file = try ReadOnlyFile(url: url)
        let package = ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        return package.index.parts.filter { $0.asciiLowercased.hasSuffix("/vbaproject.bin") }
            .map { VBAReader.read($0, in: package, limits: limits) }
    }

    // MARK: the fixtures of NAME-001

    @Test func namesOfTheFixture() throws {
        let project = try #require(try readings(Fixtures.url("NAME-001/neg_vba_names.xlsm")).first?.project)
        #expect(project.modules.count == 3)
        #expect(project.forms.count == 2)
        let words = Set(
            project.modules.joined(separator: " ").split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map {
                $0.lowercased()
            })
        // the names the reference keeps and removes, and where it finds them
        for name in ["rate", "total", "ставка", "incomment", "rates"] { #expect(words.contains(name), "\(name)") }
        for name in ["halfname", "plain", "inform", "форма"] { #expect(!words.contains(name), "\(name)") }
        let keys = ["rate", "halfname", "plain", "inform", "форма"]
        #expect(project.mentionedInForms(keys) { $0.lowercased() } == [false, false, false, true, true])
    }

    @Test(arguments: [("neg_vba_no_source.xlsm", VBADefect.noSource), ("neg_macro_name.xlsm", .container)])
    func unreadableFixtures(name: String, defect: VBADefect) throws {
        let found = try readings(Fixtures.url("NAME-001/\(name)"))
        #expect(found.count == 1)
        #expect(found.first?.defect == defect)
    }

    // MARK: text

    @Test func modulesOfBothSizes() throws {
        let long = String(repeating: "x = x + 1\r\n", count: 2000)
        let reading = try read(container([("Module1", Array(source.utf8)), ("Long", Array(long.utf8))]).bytes)
        #expect(reading.project?.modules == [source, long])
        #expect(reading.project?.compiled == [cache, cache])
        #expect(reading.project?.mentionedInForms(["rate"]) { $0 } == [false])
    }

    /// The bytes of "Ставка" and the like in the page of the project.
    @Test(
        arguments: [
            (1251, [0xD1, 0xF2, 0xE0, 0xE2, 0xEA, 0xE0], "Ставка"), (1252, [0x53, 0xE4, 0x74, 0x7A, 0x65], "Sätze"),
            (1250, [0x8C, 0x77, 0x69, 0x74], "Świt"), (65001, [0xD0, 0xA1, 0x41], "СA"),
            // an undefined byte does not spoil the rest
            (1251, [0x41, 0x98, 0x42], "A\u{FFFD}B"),
        ] as [(Int, [UInt8], String)])
    func codePages(page: Int, bytes: [UInt8], text: String) throws {
        #expect(try read(container([("M", bytes)], page: page).bytes).project?.modules == [text])
    }

    #if canImport(Darwin)
        /// The pages Foundation on Linux may lack; there the project is then not read.
        @Test(
            arguments: [
                (10007, [0x91, 0xF2, 0xE0, 0xE2, 0xEA, 0xE0], "Ставка"), (10000, [0x80, 0x41], "ÄA"),
                (1255, [0xF9, 0xEC], "של"), (932, [0x83, 0x65, 0x41], "テA"), (950, [0xA4, 0xA4], "中"),
            ] as [(Int, [UInt8], String)])
        func otherCodePages(page: Int, bytes: [UInt8], text: String) throws {
            #expect(try read(container([("M", bytes)], page: page).bytes).project?.modules == [text])
        }

        @Test func brokenMultiByteText() throws {
            #expect(try read(container([("M", [0x41, 0x83])], page: 932).bytes).defect == .codePage)
        }
    #endif

    @Test func brokenUTF8() throws {
        #expect(try read(container([("M", [0x41, 0xD0, 0x42])], page: 65001).bytes).defect == .codePage)
    }

    @Test(arguments: [0, 1, 437, 1200, 65535])
    func unknownCodePage(page: Int) throws {
        #expect(try read(container([("M", Array(source.utf8))], page: page).bytes).defect == .codePage)
    }

    /// The example of [MS-OVBA] 3.2.3, the most compressed one: 73 letters "a".
    @Test func copyTokens() throws {
        var left = 100
        let data: [UInt8] = [0x01, 0x03, 0xB0, 0x02, 0x61, 0x45, 0x00]
        let text = try VBAReader.decompress(data[...], left: &left)
        #expect(text == [UInt8](repeating: 0x61, count: 73))
        #expect(left == 27)
        left = 72
        #expect(throws: VBAReader.Failure.self) { try VBAReader.decompress(data[...], left: &left) }
    }

    @Test(
        arguments: [
            [], [0x02], [0x01, 0x03], [0x01, 0x03, 0xB0, 0x02, 0x61, 0x45],  // cut
            [0x01, 0x03, 0x80, 0x02, 0x61, 0x45, 0x00],  // the signature
            [0x01, 0x02, 0xB0, 0x01, 0x00, 0x00],  // a copy with nothing before it
            [0x01, 0x03, 0xB0, 0x02, 0x61, 0x00, 0x10],  // from before the chunk
            [0x01, 0x03, 0xB0, 0x02, 0x61, 0xFF, 0x0F],  // 4098 bytes: longer than a chunk
            [0x01, 0x03, 0x30, 0x61, 0x61, 0x61, 0x61],  // a raw chunk of another size
            [0x01, 0x02, 0xB0, 0x02, 0x61, 0x45, 0x00],  // half a token
        ] as [[UInt8]])
    func brokenCompression(data: [UInt8]) {
        var left = 1 << 20
        #expect(throws: VBAReader.Failure.self) { try VBAReader.decompress(data[...], left: &left) }
    }

    @Test func rawChunk() throws {
        var left = 1 << 20
        let body = (0..<4096).map { UInt8(truncatingIfNeeded: $0) }
        let text = try VBAReader.decompress(([0x01, 0xFF, 0x3F] + body)[...], left: &left)
        #expect(text == body)
    }

    // MARK: hostile data

    @Test func brokenDirectory() throws {
        let module = ("Module1", Array(source.utf8))
        func defect(_ dir: [UInt8]) throws -> VBADefect? { try read(container([module], dir: dir).bytes).defect }
        let head = record(3, u16(1251)) + record(15, u16(1))
        let last = record(16, [])
        #expect(try defect(head + moduleRecords("Module1") + last) == nil)
        for size in [1, 1000, UInt32(Int32.max), .max] {
            #expect(try defect(head + record(0x19, [], size: size) + moduleRecords("Module1") + last) == .directory)
        }
        #expect(try defect(head + moduleRecords("Module1")) == .directory)  // no end
        #expect(try defect(head + moduleRecords("Module1") + last + [0]) == .directory)
        #expect(try defect(head + last) == .directory)  // fewer modules than declared
        #expect(try defect(record(3, u16(1251)) + record(15, u16(0)) + last) == .directory)
        #expect(try defect(record(15, u16(1)) + moduleRecords("Module1") + last) == .directory)  // no page
        #expect(try defect(head + record(3, u16(1252)) + moduleRecords("Module1") + last) == .directory)
        #expect(try defect(head + moduleRecords("Other") + last) == .directory)  // no such stream
        for offset in [UInt32(cache.count + 1000), .max] {
            #expect(try defect(head + moduleRecords("Module1", offset: offset) + last) == .noSource)
        }
        #expect(try defect(head + moduleRecords("Module1", offset: 0) + last) == .noSource)
        #expect(try read(Container([("VBA", [("Module1", cache)])]).bytes).defect == .directory)
        let twice = Container([("VBA", [("dir", compressed(directory(["M"]))), ("M", [1]), ("m", [1])])])
        #expect(try read(twice.bytes).defect == .directory)
        let streams = [("dir", compressed(directory(["Module1"]))), ("Module1", cache + compressed(module.1))]
        #expect(try read(Container([("VBA", streams), ("vba", [("Other", [1])])]).bytes).defect == .directory)
        #expect(try read(Container([("VBA", streams), ("Form", [("Other", [1])])]).bytes).project != nil)
    }

    @Test func brokenContainer() throws {
        let sound = container([("Module1", Array(source.utf8)), ("Long", [UInt8](repeating: 0x41, count: 9000))])
        #expect(try read(sound.bytes).project != nil)
        #expect(try read([]).defect == .container)
        #expect(try read([UInt8](repeating: 0, count: 5000)).defect == .container)
        func damaged(_ value: UInt32, _ offset: Int) throws -> VBADefect? {
            var copy = sound
            copy.put32(value, at: offset)
            return try read(copy.bytes).defect
        }
        // a circle in the FAT: under the directory, under a stream whose size asks for more
        let sector = sound.directoryOffset / 512 - 1
        #expect(try damaged(UInt32(sector), sound.fatOffset + sector * 4) == .container)
        #expect(try damaged(1 << 30, sound.entry("Long") + 120) == .container)
        // circles in the tree: a storage inside itself, two siblings after each other, a child that is not there
        #expect(try damaged(1, sound.entry("VBA") + 76) == .container)
        #expect(try damaged(2, sound.entry("Module1") + 68) == .container)
        #expect(try damaged(9999, sound.entry("VBA") + 76) == .container)
        // a stream longer than its chain, a chain past the end, another border of the mini stream
        #expect(try damaged(4000, sound.entry("Module1") + 120) == .container)
        #expect(try damaged(5_000_000, sound.entry("Long") + 116) == .container)
        #expect(try damaged(64, 56) == .container)
    }

    /// A stream made of one sector over and over.
    @Test func chainsThatComeBack() throws {
        let long = [UInt8](repeating: 0x41, count: 9000)
        let sound = container([("Module1", Array((source + source + source).utf8)), ("Long", long)])
        func first(_ name: String) -> UInt32 {
            let field = sound.bytes[(sound.entry(name) + 116)..<(sound.entry(name) + 120)]
            return field.reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        var damaged = sound
        damaged.put32(first("Long"), at: sound.fatOffset + Int(first("Long")) * 4)
        #expect(try read(damaged.bytes).defect == .container)
        damaged = sound
        damaged.put32(first("Module1"), at: sound.miniFATOffset + Int(first("Module1")) * 4)
        #expect(try read(damaged.bytes).defect == .container)
    }

    /// The directory is given up at the limit, not after its whole chain.
    @Test func longDirectory() throws {
        let sound = container([("Module1", Array(source.utf8))])
        let size = Int64((sound.names.count * 128 + 511) / 512 * 512)
        let file = ReadOnlyFile(bytes: sound.bytes)
        #expect(try CompoundFile.open(file, maxStreamBytes: size).allStreams().count == 2)
        #expect(throws: CompoundFileError.corrupted(.outOfBounds)) {
            try CompoundFile.open(file, maxStreamBytes: size - 1)
        }
    }

    /// One chain under many names: the sum of the streams may not pass the size of the file.
    @Test func sharedChains() throws {
        let long = [UInt8](repeating: 0x41, count: 9000)
        var damaged = container([("First", long), ("Second", long), ("Third", long)])
        let start = damaged.entry("First") + 116
        let first = Array(damaged.bytes[start..<start + 8])
        for name in ["Second", "Third"] {
            damaged.bytes.replaceSubrange((damaged.entry(name) + 116)..<(damaged.entry(name) + 124), with: first)
        }
        #expect(try read(damaged.bytes).project?.modules.count == 3)
        // the same file without the sectors nobody uses any more
        damaged.bytes.removeLast(2 * 21 * 512)
        #expect(try read(damaged.bytes).defect == .container)
    }

    @Test func limits() throws {
        let project = container([("One", Array(source.utf8)), ("Two", Array(source.utf8))], forms: [[1, 2, 3]]).bytes
        #expect(try read(project).project != nil)
        var limits = ReadLimits()
        limits.maxVBAProjectBytes = Int64(project.count) - 1
        #expect(try read(project, limits: limits).defect == .limit)
        limits = ReadLimits()
        limits.maxVBAModules = 1
        #expect(try read(project, limits: limits).defect == .limit)
        limits.maxVBAModules = 2  // the form is the third
        #expect(try read(project, limits: limits).defect == .limit)
        limits = ReadLimits()
        limits.maxVBAFormBytes = 2
        #expect(try read(project, limits: limits).defect == .limit)
        limits = ReadLimits()
        limits.maxVBATextBytes = 2 * source.utf8.count
        #expect(try read(project, limits: limits).defect == .limit)
    }

    /// 7 bytes give 4096: the text stops at the limit, not at the end of the stream.
    @Test func bomb() throws {
        // one letter, then a copy of 4095
        let chunk: [UInt8] = [0x03, 0xB0, 0x02, 0x61, 0xFC, 0x0F]
        let bomb: [UInt8] = [1] + (0..<20_000).flatMap { _ in chunk }
        let streams: [(String, [UInt8])] = [("dir", compressed(directory(["M"]))), ("M", cache + bomb)]
        let bytes = Container([("VBA", streams)]).bytes
        var limits = ReadLimits()  // smaller than the real ones, for the time of the test only
        limits.maxVBATextBytes = 1 << 20
        limits.maxVBAProjectBytes = 1 << 20
        #expect(try read(bytes, limits: limits).defect == .limit)  // 82 MB
        let zeros = [UInt8](repeating: 0, count: 2 << 20)
        #expect(try read(zeros, limits: limits, method: 8).defect == .limit)
    }

    @Test func cancelledTaskSaysSo() async throws {
        let project = container([("Module1", Array(source.utf8))]).bytes
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try read(project).defect
        }
        #expect(try await task.value == .cancelled)
    }

    /// Macros are private: neither printing nor dumping shows them.
    @Test func textIsNotPrinted() throws {
        let reading = try read(container([("Module1", Array(source.utf8))], forms: [Array("Rate".utf8)]).bytes)
        var dumped = ""
        dump(reading, to: &dumped)
        for output in [dumped, "\(reading)", String(reflecting: reading), String(describing: Optional(reading))] {
            #expect(output.contains("VBAProject"))
            #expect(!output.contains("Rate"))
            #expect(!output.contains("Attribute"))
        }
    }

    // MARK: forms

    @Test func formsInEveryReading() throws {
        let utf16 = "Итог_1".utf16.flatMap { u16(Int($0)) }
        let forms: [[UInt8]] = [
            [0, 4, 6, 0, 0, 0x80] + Array("PreRate!".utf8), [7] + utf16 + [0], utf16,
            [0xD1, 0xF2, 0xE0, 0xE2, 0xEA, 0xE0],  // "Ставка" in 1251
            [0x53, 0xE4, 0x74, 0x7A, 0x65],  // "Sätze" in Latin-1
        ]
        let project = try #require(try read(container([("M", Array(source.utf8))], forms: forms).bytes).project)
        let keys = ["rate", "итог_1", "ставка", "sätze", "итог_2", "", "rate", "e!", "prerate!x"]
        let expected = [true, true, true, true, false, false, true, true, false]
        #expect(project.mentionedInForms(keys) { $0.lowercased() } == expected)
    }

    // MARK: compiled code

    @Test func compiledCodeIsSearched() throws {
        let utf16 = "Итог_1".utf16.flatMap { u16(Int($0)) }
        let others: [(String, [UInt8])] = [
            ("_VBA_PROJECT", [0xCC, 0x61] + Array("PreRate!".utf8)), ("__SRP_0", [9] + utf16),
            ("Unlisted", [0, 0xD1, 0xF2, 0xE0, 0xE2, 0xEA, 0xE0, 0]),  // "Ставка" in 1251
        ]
        let project = try #require(try read(container([("M", Array(source.utf8))], others: others).bytes).project)
        #expect(project.hasForms && project.forms.isEmpty && project.compiled.count == 4)
        let found = project.mentionedInForms(["rate", "итог_1", "ставка", "cache", "plain"]) { $0.lowercased() }
        #expect(found == [true, true, true, true, false])
    }

    #if canImport(Darwin)
        /// Bytes that are no text do not hide a name in a multi-byte page.
        @Test func compiledCodeInAMultiBytePage() throws {
            let bytes: [UInt8] = [0xFF, 0x00, 0x85, 0x00, 0x83, 0x65, 0xB1, 0x41, 0xFD, 0x83]  // "テｱA"
            let project = try #require(
                try read(container([("M", [0x41])], page: 932, others: [("__SRP_0", bytes)]).bytes).project)
            #expect(project.mentionedInForms(["テｱa", "テb"]) { $0.lowercased() } == [true, false])
        }
    #endif

    /// The start of the table of lines, as in modules Excel wrote.
    private static func table(_ lines: UInt8) -> [UInt8] {
        [UInt8](repeating: 0xFF, count: 70) + [0xFE, 0xCA, 1, 0, lines, 0] + [UInt8](repeating: 0xFF, count: 10)
    }

    @Test(
        arguments: [
            ("Attribute VB_Name = \"M\"\r\n", table(0), false),  // an empty module
            ("Attribute VB_Name = \"M\"\r\n", table(3), true), ("", table(3), true), (" \r\n\t", table(3), true),
            ("Attribute VB_Name = \"M\"\r\n", table(0) + table(9), true),
            ("Attribute VB_Name = \"M\"\r\n\r\n", table(1), false),  // a blank line is a line of the program
            ("Attribute VB_Name = \"M\"\r\nOption Explicit\r\n", table(3), false),
            ("Attribute VB_Name = \"M\"\r\n", [UInt8](repeating: 1, count: 64), true),  // no table known
            ("Attribute VB_Name = \"M\"\r\n", [UInt8](repeating: 1, count: 63), false),
            ("Attribute VB_Name = \"M\"\r\n", [], false),
        ] as [(String, [UInt8], Bool)])
    func aModuleWithCompiledCodeOnly(text: String, code: [UInt8], isRefused: Bool) throws {
        let dir =
            record(3, u16(1252)) + record(15, u16(1)) + moduleRecords("M", offset: UInt32(code.count)) + record(16, [])
        let streams = [("dir", compressed(dir)), ("M", code + compressed(Array(text.utf8)))]
        let reading = try read(Container([("VBA", streams)]).bytes)
        #expect(reading.defect == (isRefused ? .noSource : nil))
    }

    /// Past the budget nothing is searched and every name stays.
    @Test func searchBudget() throws {
        let form = [UInt8](repeating: 0x41, count: 936)
        var project = VBAProject(
            modules: [], forms: [form], compiled: [], codePage: try #require(VBACodePage(1252)))
        let keys = ["b", "", "cc", "dd"]
        project.searchBudget = 1000 * 4 * 34  // two lengths
        #expect(project.mentionedInForms(keys) { $0 } == [false, false, false, false])
        project.searchBudget -= 1
        #expect(project.mentionedInForms(keys) { $0 } == [true, false, true, true])
    }

    /// The time does not grow with the length of the needles: a long one is found where its beginning stands.
    @Test func longNeedles() {
        let limit = SubstringSearch.maxLength
        let start = String(repeating: "x", count: limit - 1)
        var search = SubstringSearch(
            (1...3 * limit).map { String(repeating: "y", count: $0) } + [start + "ab", start + "b"])
        #expect(search.passes == limit)
        let finished = search.look(in: Array((start + "a").utf8))
        #expect(finished)
        #expect(search.found == [Bool](repeating: false, count: 3 * limit) + [true, false])
    }

    /// 32 KB on the disk: 2 000 lengths of names in 4 MiB took hours.
    @Test func manyLengthsInALongForm() throws {
        let project = VBAProject(
            modules: [], forms: [[UInt8](repeating: 0x71, count: 4 << 20)], compiled: [],
            codePage: try #require(VBACodePage(1252)))
        let keys = (0..<2000).map { "q" + String(repeating: "x", count: $0) }
        #expect(project.mentionedInForms(keys) { $0.lowercased() } == keys.map { _ in true })
    }

    /// The search against `contains` on a small alphabet, where partial and overlapping matches are common.
    @Test func searchAgreesWithPlainOne() {
        var random = SplitMix64(state: 0x26)
        func word(_ length: ClosedRange<Int>) -> String {
            String((0..<Int.random(in: length, using: &random)).map { _ in "abя".randomElement(using: &random) ?? "a" })
        }
        for _ in 0..<200 {
            let keys = (0..<40).map { _ in word(1...9) }
            let texts = [word(0...60), word(0...60)]
            var search = SubstringSearch(keys)
            for text in texts {
                let finished = search.look(in: Array(text.utf8))
                #expect(finished)
            }
            #expect(search.found == keys.map { key in texts.contains { $0.contains(key) } })
        }
    }

    // MARK: fuzzing

    /// Damage at each level: the container, `dir`, a module, the forms. Nothing guards the text here, so any answer
    /// is right; what is checked is that there is one. `XLOPT_FUZZ_SECONDS` runs it longer.
    @Test func damagedBytes() throws {
        let seconds = ProcessInfo.processInfo.environment["XLOPT_FUZZ_SECONDS"].flatMap(Double.init)
        var random = SplitMix64(state: 0x26_2026_1223)
        let long = Array(String(repeating: "Range(\"Rate\") ", count: 500).utf8)
        let modules = [("Module1", Array(source.utf8)), ("Long", long)]
        let sound = container(modules, forms: [Array("Rate".utf8)])
        let dir = directory(modules.map(\.0))
        let headers =
            Array(0..<80) + Array(sound.fatOffset..<sound.fatOffset + 160)
            + Array(sound.miniFATOffset..<sound.miniFATOffset + 80)
            + Array(sound.directoryOffset..<sound.directoryOffset + 128 * sound.names.count)
        let start = Date()
        var outcomes: [String: Int] = [:]
        var runs = 0
        while seconds.map({ Date().timeIntervalSince(start) < $0 }) ?? (runs < 1200) {
            let bytes: [UInt8]
            switch runs % 4 {
            case 0: bytes = damage(sound.bytes, &random)
            case 1:
                var damaged = sound.bytes
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    let edge: [UInt8] = [0, 1, 2, 3, 4, 0xFE, 0xFF, UInt8(truncatingIfNeeded: random.next())]
                    damaged[headers.randomElement(using: &random) ?? 0] = edge.randomElement(using: &random) ?? 0
                }
                bytes = damaged
            case 2: bytes = container(modules, dir: damage(dir, &random)).bytes
            default:
                let streams: [(String, [UInt8])] = [
                    ("dir", compressed(dir)), ("Module1", cache + damage(compressed(modules[0].1), &random)),
                    ("Long", cache + damage(compressed(long), &random)),
                ]
                bytes = Container([("VBA", streams)]).bytes
            }
            runs += 1
            switch try read(bytes) {
            case .project(let project):
                outcomes["read", default: 0] += 1
                #expect(project.mentionedInForms(["rate"]) { $0.lowercased() }?.count == 1)
            case .unreadable(let defect): outcomes[defect.rawValue, default: 0] += 1
            }
        }
        for defect in [VBADefect.container, .directory, .compression, .noSource] {
            #expect((outcomes[defect.rawValue] ?? 0) > 0, "\(defect)")
        }
        if seconds != nil { print("vba fuzzing: \(runs) runs, \(outcomes.sorted { $0.key < $1.key })") }
    }

    // MARK: corpus

    /// Numbers only: the corpus is confidential.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_CORPUS_PRIVATE"] != nil))
    func corpus() throws {
        let root = try #require(ProcessInfo.processInfo.environment["XLOPT_CORPUS_PRIVATE"])
        let files = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
        var projects = 0
        var modules = 0
        var forms = 0
        var characters = 0
        var compiled = 0
        var defects: [String: Int] = [:]
        for case let url as URL in files?.allObjects ?? [] {
            guard let found = try? readings(url) else { continue }
            for reading in found {
                if let project = reading.project {
                    projects += 1
                    modules += project.modules.count
                    forms += project.forms.count
                    compiled += project.compiled.reduce(0) { $0 + $1.count }
                    characters += project.modules.reduce(0) { $0 + $1.unicodeScalars.count }
                }
                if let defect = reading.defect { defects[defect.rawValue, default: 0] += 1 }
            }
        }
        print(
            "vba corpus: \(projects) read, \(modules) modules, \(forms) forms, \(characters) characters, "
                + "\(compiled) bytes compiled, \(defects)")
        #expect(defects.isEmpty)
    }
}

/// SplitMix64: the same damage on every run.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// One to four bytes changed, removed or doubled, or the end cut off.
private func damage(_ bytes: [UInt8], _ random: inout SplitMix64) -> [UInt8] {
    var bytes = bytes
    for _ in 0..<Int.random(in: 1...4, using: &random) {
        guard !bytes.isEmpty else { return bytes }
        let index = Int.random(in: 0..<bytes.count, using: &random)
        switch Int.random(in: 0..<16, using: &random) {
        case 0: bytes.removeSubrange(index...)
        case 1: bytes.remove(at: index)
        case 2: bytes.insert(bytes[index], at: index)
        case 3...8: bytes[index] = random.next() & 1 == 0 ? 0xFF : 0x00
        default: bytes[index] ^= UInt8(1) << Int.random(in: 0..<8, using: &random)
        }
    }
    return bytes
}
