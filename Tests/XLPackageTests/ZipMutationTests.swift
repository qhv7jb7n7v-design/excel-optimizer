import Foundation
import Testing

@testable import XLPackage

// Groups of design 5.4; M5 (XML entities) lives with the XML tests. Everything is deterministic.

/// SplitMix64.
private struct SeededGenerator: RandomNumberGenerator {
    var seed: UInt64

    mutating func next() -> UInt64 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// ZIP64 archive with full extra fields, data descriptors and two compression methods.
private func syntheticZip64() -> [UInt8] {
    let data = Array(String(repeating: "<row><c/></row>", count: 40).utf8)
    var first = ZipBuilder.Entry("a.xml", data, method: 8)
    first.zip64 = .full
    first.descriptor = .signed64
    var second = ZipBuilder.Entry("b.xml", data)
    second.zip64 = .full
    var third = ZipBuilder.Entry("c.xml", data, method: 8)
    third.descriptor = .unsigned32
    var builder = ZipBuilder([first, second, third])
    builder.zip64End = .recordAndLocator
    builder.comment = Array("comment".utf8)
    return builder.build()
}

/// The other two descriptor layouts, and ZIP64 sizes in a local header only.
private func syntheticDescriptors() -> [UInt8] {
    let data = Array(String(repeating: "<row><c/></row>", count: 40).utf8)
    var first = ZipBuilder.Entry("a.xml", data, method: 8)
    first.descriptor = .signed32
    var second = ZipBuilder.Entry("b.xml", data, method: 8)
    second.zip64 = .full
    second.descriptor = .unsigned64
    var third = ZipBuilder.Entry("c.xml", data)
    third.zip64 = .localOnly
    var builder = ZipBuilder([first, second, third])
    builder.zip64End = .recordAndLocator
    return builder.build()
}

private func bases() throws -> [(name: String, bytes: [UInt8])] {
    [
        ("zip64", [UInt8](try Data(contentsOf: Fixtures.url("F-01/pos_xlsx_zip64.xlsx")))),
        ("minimal", [UInt8](try Data(contentsOf: Fixtures.url("F-01/pos_xlsx_minimal.xlsx")))),
        ("synthetic", syntheticZip64()),
        ("descriptors", syntheticDescriptors()),
    ]
}

@Suite struct ZipMutationTests {
    /// M1: every length of the file.
    @Test func truncation() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        for (name, bytes) in try bases() {
            var accepted: [Int] = []
            for length in 0..<bytes.count {
                if case .opened = try runner.run(Array(bytes.prefix(length))) { accepted.append(length) }
            }
            // a truncated archive has lost the end of its end record
            #expect(accepted == [], "\(name)")
        }
    }

    /// M1 and M2 on every F-01 fixture: cut and damaged copies, the same ones on every run.
    @Test func randomDamageOfTheFixtures() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        var random = SeededGenerator(seed: 0x7A31)
        for url in try Fixtures.files("F-01") {
            let bytes = [UInt8](try Data(contentsOf: url))
            guard !bytes.isEmpty else { continue }
            for variant in 0..<200 {
                var mutated = bytes
                if variant.isMultiple(of: 2) {
                    mutated.removeLast(Int.random(in: 1...bytes.count, using: &random))
                } else {
                    for _ in 0..<Int.random(in: 1...4, using: &random) {
                        mutated[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: 0...255, using: &random)
                    }
                }
                // reaching an outcome means no trap; an accepted archive still adds up
                if case .opened(_, let balanced) = try runner.run(mutated) {
                    #expect(balanced, "\(url.lastPathComponent) variant \(variant)")
                }
            }
        }
    }

    /// M2: every byte of every header and end record.
    @Test func damagedHeaders() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        var variants = 0
        var rejected = 0
        for (name, bytes) in try bases() {
            guard case .opened(let errors, let balanced) = try runner.run(bytes) else {
                Issue.record("\(name): the intact archive is rejected")
                continue
            }
            #expect(errors == [] && balanced, "\(name)")
            let raw = try records(bytes)
            for position in headerRanges(raw).joined() {
                for value in Set([0x00, 0xFF, bytes[position] &+ 1]).subtracting([bytes[position]]).sorted() {
                    var mutated = bytes
                    mutated[position] = value
                    variants += 1
                    switch try runner.run(mutated) {
                    case .rejected: rejected += 1
                    case .opened(_, let balanced): #expect(balanced, "\(name) byte \(position) = \(value)")
                    }
                }
            }
        }
        #expect(variants >= 1_500)
        #expect(rejected > variants / 4)
    }

    /// M3: values that overflow or point outside the file.
    @Test func zip64Overflow() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        let bytes = syntheticZip64()
        let raw = try records(bytes)
        let record = try #require(raw.zip64End)
        let locator = try #require(raw.zip64Locator)
        let end = Int(record.offset)
        // recordSize, entries on disk, entries, directory size, directory offset, offset in the locator
        var fields = [end + 4, end + 24, end + 32, end + 40, end + 48, Int(locator.offset) + 8]
        // the three values of each central ZIP64 extra field
        for entry in raw.entries where entry.hasCentralZip64Extra {
            let extra = Int(entry.centralRecordOffset) + 46 + entry.central.name.count + 4
            fields += [extra, extra + 8, extra + 16]
        }
        #expect(fields.count == 12)
        for field in fields {
            for value in [UInt64.max, 1 << 63, UInt64(bytes.count) + 1] {
                var encoded: [UInt8] = []
                encoded.le64(value)
                var mutated = bytes
                mutated.replaceSubrange(field..<field + 8, with: encoded)
                let outcome = try runner.run(mutated)
                switch outcome {
                case .rejected: break
                // only a declared uncompressed size can be noticed late, by the part itself
                case .opened(let errors, _): #expect(!errors.isEmpty, "field at \(field) = \(value)")
                }
            }
        }
    }

    @Test(arguments: [UInt64.max, 1 << 63, 100_001])
    func tooManyEntries(count: UInt64) throws {
        var bytes = syntheticZip64()
        let record = try #require(try records(bytes).zip64End)
        var encoded: [UInt8] = []
        encoded.le64(count)
        for field in [24, 32] {
            bytes.replaceSubrange((Int(record.offset) + field)..<(Int(record.offset) + field + 8), with: encoded)
        }
        #expect(throws: ZipStructureError.unsupported(.tooManyEntries)) { try records(bytes) }
    }

    @Test(arguments: 0..<24)
    func shortZip64Extra(length: Int) {
        var entry = ZipBuilder.Entry("a.xml", [1, 2, 3])
        entry.centralExtra = extraField(1, [UInt8](repeating: 0, count: length))
        var bytes = ZipBuilder([entry]).build()
        let central = bytes.count - 22 - (46 + 5 + 4 + length)
        // mark all three values as moved to the extra field
        for field in [20, 24, 42] {
            bytes.replaceSubrange((central + field)..<(central + field + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
        }
        #expect(throws: ZipStructureError.corrupted(.zip64ExtraTruncated)) { try records(bytes) }
    }

    /// M4: damaged data is the error of that part, not of the file.
    @Test func damagedStoredData() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        let bytes = ZipBuilder([
            ZipBuilder.Entry("a.xml", Array("<a/>".utf8)), ZipBuilder.Entry("b.xml", Array("<b/>".utf8)),
        ]).build()
        for position in 35..<39 {  // data of a.xml
            var mutated = bytes
            mutated[position] ^= 0x01
            #expect(try runner.run(mutated) == .opened(partErrors: [.crcMismatch], balanced: true))
        }
    }

    /// M6: bombs. Ratio, declared size and budget are also covered by PartStreamTests.
    @Test func bombs() throws {
        let runner = MutationRunner()
        defer { runner.remove() }
        let zeros = [UInt8](repeating: 0, count: 8 << 20)
        var understated = ZipBuilder.Entry("a.bin", zeros, method: 8)
        understated.declaredSize = 1000
        #expect(
            try runner.run(ZipBuilder([understated]).build())
                == .opened(partErrors: [.sizeMismatch], balanced: true))

        var limits = ReadLimits()
        limits.ratioCheckAfterBytes = 1 << 20
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.bin", zeros, method: 8)]), limits: limits)
        #expect(throws: PartReadError.limitExceeded(.ratio)) {
            try drain(package.stream(PartName(rawValue: "/a.bin")))
        }

        // many central records sharing one local header
        var shared = [ZipBuilder.Entry("a.bin", zeros, method: 8)]
        for name in ["b.bin", "c.bin"] {
            var copy = ZipBuilder.Entry(name, [])
            copy.declaredOffset = 0
            shared.append(copy)
        }
        #expect(try runner.run(ZipBuilder(shared).build()) == .rejected(.corrupted(.localNameMismatch)))
    }
}
