import Foundation
import Testing

@testable import XLCore

@Suite struct JSONSafetyTests {
    private let hostile =
        "a\u{1B}\u{7F}\u{80}\u{9B}\u{9F}\u{61C}\u{200E}\u{200F}\u{2028}\u{2029}\u{202A}\u{202E}\u{2066}\u{2069}z"

    @Test func aReportHoldsNoCharacterThatDrivesATerminal() throws {
        let data = try ReportExport.document(
            [hostile: hostile], redaction: Redaction(profile: .interface, key: nil))
        let text = String(decoding: data, as: UTF8.self)
        for scalar in hostile.unicodeScalars where scalar != "a" && scalar != "z" {
            #expect(!text.unicodeScalars.contains(scalar))
        }
        #expect(text.contains(#"\u007f\u0080\u009b\u009f\u061c\u200e\u200f\u2028\u2029\u202a\u202e\u2066\u2069z"#))
        #expect(try JSONDecoder().decode([String: String].self, from: data) == [hostile: hostile])
    }

    @Test func everythingElseKeepsItsBytes() throws {
        // neighbours of the escaped ones, and characters with the same first byte
        let plain = Data(#""~ §©ÀØطفل؛ — «я» \u001b €‐‑‧\#u{202F}⁠⁥⁪ 😀""#.utf8)
        #expect(JSONSafety.escaped(plain) == plain)
        #expect(JSONSafety.escaped(Data()) == Data())
        // cut in the middle of a character
        #expect(JSONSafety.escaped(Data([0xE2, 0x80])) == Data([0xE2, 0x80]))
        #expect(JSONSafety.escaped(Data([0xC2])) == Data([0xC2]))
    }
}
