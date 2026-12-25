import Foundation
import Testing

@testable import XLCore
@testable import XLModules

@Suite struct KnownBytesTests {
    private static let heads: [[UInt8]] = [
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], [0x89, 0x50, 0x4E, 0x47, 1], [0xFF, 0xD8, 0xFF, 0xE0],
        [0xFF, 0xD8], Array("GIF89a".utf8), [0x49, 0x49, 0x2A, 0], [0x4D, 0x4D, 0, 0x2A], [0x49, 0x49, 0xBC, 1],
        [0xD7, 0xCD, 0xC6, 0x9A], [1, 0, 9, 0, 0, 3], [1, 0, 9, 0, 1], [2, 0, 9, 0, 0], [0x1F, 0x8B, 8, 0],
        Array("%PDF-1.4".utf8),
        Array("%PDF".utf8), Array("glTF".utf8), Array("RIFF1234WEBP".utf8), Array("RIFF1234WAVE".utf8),
        [1, 0, 0, 0] + [UInt8](repeating: 7, count: 36) + Array(" EMF".utf8), [1, 0, 0, 0],
        Array("BM".utf8) + [1, 2, 3, 4, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0], Array("BMW is a name".utf8),
        Array("BM".utf8),
        [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6], [0x50, 0x4B, 7, 8], [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1],
        [0xD0, 0xCF, 0x11, 0xE0], [0xFF, 0xFE] + "STREAM_STORAGE_SIGNATURE_)!@#$".utf8.flatMap { [$0, 0] },
        [0xFF, 0xFE] + "STREAM".utf8.flatMap { [$0, 0] }, [], [0], Array("InControl".utf8),
    ]

    private static func agree(_ head: [UInt8]) -> Bool {
        let other = L2KnownBytes(head)
        return KnownBytes.isPicture(head) == (other.kind == .picture)
            && KnownBytes.isPacked(head) == (other.kind == .packed)
            && KnownBytes.isCompoundFile(head) == (other.kind == .compound)
            && KnownBytes.isDevmode(head) == other.isDevmode
    }

    /// If L2 knew fewer of them, it would refuse a copy because of a word in a picture; if more, it would miss a name.
    @Test func bothTakeThePartsForTheSame() {
        var random = SystemRandomNumberGenerator()
        for head in Self.heads {
            #expect(Self.agree(head), "\(head)")
            for _ in 0..<200 {
                var other = head + [UInt8](repeating: 0, count: Int.random(in: 0...60, using: &random))
                guard !other.isEmpty else { continue }
                let index = Int.random(in: other.indices, using: &random)
                other[index] = Bool.random(using: &random) ? 0 : UInt8.random(in: 0...255, using: &random)
                #expect(Self.agree(other), "\(other)")
            }
        }
        #expect(Self.heads.filter(KnownBytes.isPicture).count == 15)
    }

    @Test(arguments: [(4, 220, true), (4, 71, false), (4, 1024, true), (4, 1025, false), (3, 220, false)])
    func devmode(version: Int, size: Int, isOne: Bool) {
        var head = [UInt8](repeating: 0, count: 80)
        (head[65], head[68], head[69]) = (UInt8(version), UInt8(size & 0xFF), UInt8(size >> 8))
        #expect(KnownBytes.isDevmode(head) == isOne)
        #expect(Self.agree(head))
        #expect(!KnownBytes.isDevmode(Array(head.prefix(71))) && Self.agree(Array(head.prefix(71))))
    }
}
