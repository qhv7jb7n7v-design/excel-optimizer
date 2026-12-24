import Testing

@testable import XLModules

/// Review 0.5, М-3: an extra field of an allowed number passes only in the form its writers give it.
@Suite struct ArchiveMetadataTests {
    private static func field(_ id: UInt16, _ body: [UInt8]) -> [UInt8] {
        [UInt8(id & 0xFF), UInt8(id >> 8), UInt8(body.count & 0xFF), UInt8(body.count >> 8)] + body
    }

    /// A local header (30 bytes, the name `a`, then the extra) or a central record (46 bytes).
    private static func header(_ extra: [UInt8], central: Bool = false) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: central ? 46 : 30)
        let at = central ? 28 : 26
        bytes[at] = 1
        bytes[at + 2] = UInt8(extra.count & 0xFF)
        bytes[at + 3] = UInt8(extra.count >> 8)
        return bytes + [0x61] + extra
    }

    private static let text: [UInt8] = Array("Ivanov's laptop".utf8)

    private static func repeated(_ byte: UInt8, _ count: Int) -> [UInt8] { [UInt8](repeating: byte, count: count) }

    static let fields: [([UInt8], Bool)] = [
        // what Excel, Info-ZIP and the ZIP64 writers give
        (Self.field(0x0001, Self.repeated(1, 16)), false),
        (Self.field(0xA220, [0x28, 0xA0, 0x00, 0x01] + Self.repeated(0, 256)), false),
        (Self.field(0x5455, [0x03, 1, 2, 3, 4, 5, 6, 7, 8]), false),
        (Self.field(0x7875, [1, 4, 0xE8, 3, 0, 0, 4, 0xE8, 3, 0, 0]), false),
        (Self.field(0x000A, [0, 0, 0, 0, 1, 0, 24, 0] + Self.repeated(7, 24)), false),
        (Self.field(0x5455, [0x01, 1, 2, 3, 4]) + Self.field(0x7875, [1, 0, 0]), false),
        // the same numbers with other bytes (`extra.py` of review 0.5: 0x5455 with text)
        (Self.field(0x5455, [0x01] + text), true),
        (Self.field(0x5455, [0xFF, 1, 2, 3, 4]), true),
        (Self.field(0x5455, [0x01, 1, 2, 3, 4, 5, 6, 7, 8]), true),
        (Self.field(0xA220, [0x28, 0xA0, 0x00, 0x01] + text), true),
        (Self.field(0xA220, [0x00, 0x00, 0x00, 0x00]), true),
        (Self.field(0x7875, [1, 4, 0xE8, 3, 0, 0, 4, 0xE8, 3, 0, 0] + text), true),
        (Self.field(0x7875, [1, 15] + text), true),
        (Self.field(0x000A, Array(text[0..<4]) + [1, 0, 24, 0] + Self.repeated(7, 24)), true),
        (Self.field(0x000A, [0, 0, 0, 0, 2, 0, 24, 0] + Self.repeated(7, 24)), true),
        (Self.field(0x0001, text), true),
        (Self.field(0x9901, [1, 2]), true),
        // a field longer than the extra
        ([0x55, 0x54, 0x20, 0x00, 0x01], true),
    ]

    @Test(arguments: fields)
    func extraFieldsPassOnlyInTheirOwnForm(_ extra: [UInt8], _ carries: Bool) {
        #expect(ArchiveMetadata.carriesMetadata(Self.header(extra), central: false) == carries)
    }

    @Test func theCentralTimestampHoldsOneTimeAtMost() {
        let one = Self.field(0x5455, [0x03, 1, 2, 3, 4])
        let two = Self.field(0x5455, [0x03, 1, 2, 3, 4, 5, 6, 7, 8])
        #expect(!ArchiveMetadata.carriesMetadata(Self.header(one, central: true), central: true))
        #expect(ArchiveMetadata.carriesMetadata(Self.header(two, central: true), central: true))
    }
}
