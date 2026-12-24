import Crypto
import Foundation
import Testing

@testable import XLModules

/// L3 0.2 (22.12.2026): words and runs of digits are replaced one to one, and the bounds of pivot caches bound the
/// replaced items (p059, p110, p112, p115).
@Suite struct PseudonymizerPermutationTests {
    let pseudonymizer = Pseudonymizer(key: PseudonymizerTests.testKey)

    // MARK: SipHash

    /// The vectors of the paper (appendix A) and of its reference code: key 00…0f, message 00…(n−1).
    @Test(arguments: [(0, 0x726f_db47_dd0e_0e31 as UInt64), (1, 0x74f8_39c5_93dc_67fd), (15, 0xa129_ca61_49be_45e5)])
    func sipHashGivesTheReferenceVectors(_ length: Int, _ expected: UInt64) {
        let key = SipKey(k0: 0x0706_0504_0302_0100, k1: 0x0f0e_0d0c_0b0a_0908)
        #expect(SipHash.hash(key, (0..<length).map { UInt8($0) }) == expected)
    }

    // MARK: One to one

    @Test func theMixedRadixPermutationIsABijection() {
        let radices: [UInt32] = [26, 9, 33]
        var seen: Set<[UInt32]> = []
        for a in 0..<26 {
            for b in 0..<9 {
                for c in 0..<33 {
                    var values: [UInt32] = [UInt32(a), UInt32(b), UInt32(c)]
                    MixedRadixPermutation.apply(&values, radices: radices, key: SipKey(k0: 1, k1: 2), form: [7])
                    #expect(zip(values, radices).allSatisfy { $0 < $1 })
                    seen.insert(values)
                }
            }
        }
        #expect(seen.count == 26 * 9 * 33)
    }

    /// Review 0.5, В-5: a small domain is permuted by a table, one to one, for every size of it.
    static let smallDomains: [[UInt32]] = [
        [9], [26], [33], [9, 9], [26, 26], [9, 9, 9], [33, 33], [0x9FA5 - 0x4E00 + 1],
    ]

    @Test(arguments: smallDomains)
    func theKeyedTableIsABijection(_ radices: [UInt32]) {
        let permutation = KeyedPermutation(key: SipKey(k0: 3, k1: 4))
        let size = radices.reduce(1, *)
        var seen: Set<[UInt32]> = []
        for index in 0..<size {
            var rest = index
            var values = radices.map { radix -> UInt32 in
                defer { rest /= radix }
                return rest % radix
            }
            permutation.apply(&values, radices: radices, form: [7])
            #expect(zip(values, radices).allSatisfy { $0 < $1 })
            seen.insert(values)
        }
        #expect(seen.count == Int(size))
    }

    /// Review 0.5, В-5: one digit, one letter, a number of one significant digit and a letter with a digit were
    /// shifted by one number for the whole file (1…9 became 7, 8, 9, 1…6). Now neither a shift nor the same order.
    static let shortSets: [[String]] = {
        let digits: [String] = (1...9).map { String($0) }
        let tens: [String] = (1...9).map { "\($0)0" }
        let tenths: [String] = (1...9).map { "0.\($0)" }
        let latin: [String] = (UInt8(ascii: "A")...UInt8(ascii: "Z")).map { String(UnicodeScalar($0)) }
        let cyrillic: [String] = (0x430...0x44F).compactMap { UnicodeScalar(UInt32($0)).map(String.init) }
        let quarters: [String] = (1...9).map { "Q\($0)" }
        let cells: [String] = ["A1", "B1", "C1", "D1", "E1", "F1", "G1", "H1", "I1"]
        return [digits, tens, tenths, latin, cyrillic, quarters, cells]
    }()

    @Test(arguments: shortSets)
    func shortValuesAreShuffledNotShifted(_ values: [String]) {
        let replaced = values.map { pseudonymizer.text($0) }
        #expect(Set(replaced).count == values.count)
        let old = values.map { Array($0.unicodeScalars).map(\.value) }
        let new = replaced.map { Array($0.unicodeScalars).map(\.value) }
        for position in old[0].indices {
            let shifts = Set(zip(old, new).map { Int($1[position]) - Int($0[position]) })
            // a position whose letters or digits differ changes by more than one shift (and its wrap-around)
            guard Set(old.map { $0[position] }).count > 1 else { continue }
            #expect(shifts.count > 2, "\(values) → \(replaced)")
        }
        let sorted = zip(values, replaced).sorted { $0.0 < $1.0 }.map(\.1)
        #expect(sorted != sorted.sorted(), "\(values) → \(replaced)")
    }

    @Test func wordsOfTwoLettersNeverMeet() {
        var latin: Set<String> = []
        var cyrillic: Set<String> = []
        let russian = (0x430...0x44F).map { String(UnicodeScalar(UInt32($0)).map(Character.init) ?? "а") } + ["ё"]
        for first in UInt8(ascii: "a")...UInt8(ascii: "z") {
            for second in UInt8(ascii: "a")...UInt8(ascii: "z") {
                latin.insert(pseudonymizer.text(String(decoding: [first, second], as: UTF8.self)))
            }
        }
        for first in russian {
            for second in russian { cyrillic.insert(pseudonymizer.text(first + second)) }
        }
        #expect(latin.count == 26 * 26)
        #expect(cyrillic.count == 33 * 33)
    }

    @Test func runsOfDigitsNeverMeet() {
        var seen: Set<String> = []
        for value in 0..<10_000 { seen.insert(pseudonymizer.number(String(value))) }
        #expect(seen.count == 10_000)
    }

    /// The names of table columns and pivot items that became equal in L3 0.2.
    @Test func theNamesOfL3StayDifferent() {
        let names = ["Sum for Q3", "Sum for Q4", "total3", "total4", "1", "2", "3", "4"]
        let replaced = names.map { pseudonymizer.text($0) }
        #expect(Set(replaced).count == names.count)
        for (name, new) in zip(names, replaced) { #expect(new.utf8.count == name.utf8.count) }
    }

    @Test func theCaseAndTheAlphabetStay() {
        for word in ["Zqsecret", "СЕКРЕТ", "Ёлка", "São", "Ärger", "秘密", "𠀀𠀁"] {
            let new = pseudonymizer.text(word)
            #expect(new.utf8.count == word.utf8.count)
            for (old, replaced) in zip(word.unicodeScalars, new.unicodeScalars) {
                #expect(old.properties.isUppercase == replaced.properties.isUppercase)
                #expect(String(old).utf8.count == String(replaced).utf8.count)
            }
            // a word and its case: the same letters
            #expect(pseudonymizer.text(word.lowercased()) == new.lowercased())
        }
    }

    // MARK: Bounds of pivot caches

    @Test(arguments: [
        ("1", false, "1"), ("4", true, "9"), ("123.45", false, "100.00"), ("123.45", true, "100000"),
        ("0.05", false, "0.01"), ("0.05", true, "0.10"), ("0.5", true, "1.0"), ("-23.53", false, "-10000"),
        ("-23.53", true, "-10.00"), ("0", true, "0"), ("1E+30", true, nil),
    ])
    func theBoundsOfFixedNumbers(_ value: String, _ upper: Bool, _ expected: String?) {
        let bound = Pseudonymizer.bound(Array(value.utf8), upper: upper).map { String(decoding: $0, as: UTF8.self) }
        #expect(bound == expected)
    }

    /// Replaced items of `[min, max]` lie in `[bound(min), bound(max)]`; integer bounds bound integer items.
    @Test func replacedItemsStayInsideTheirBounds() throws {
        var generator = PermutationRandom(seed: 7)
        for _ in 0..<2_000 {
            let decimals = Int(generator.next() % 3)
            let items = (0..<6).map { _ -> Double in
                let magnitude = Double(generator.next() % 2_000_000) / 100 - 10_000
                return (magnitude * pow(10, Double(decimals))).rounded() / pow(10, Double(decimals))
            }
            let written = items.map { String(format: "%.\(decimals)f", $0) }
            let values = zip(items, written).sorted { $0.0 < $1.0 }
            guard let low = values.first?.1, let high = values.last?.1 else { continue }
            let lower = try #require(Pseudonymizer.bound(Array(low.utf8), upper: false))
            let upper = try #require(Pseudonymizer.bound(Array(high.utf8), upper: true))
            #expect(lower.count == low.utf8.count && upper.count == high.utf8.count)
            let minimum = try #require(Double(String(decoding: lower, as: UTF8.self)))
            let maximum = try #require(Double(String(decoding: upper, as: UTF8.self)))
            for (_, text) in values {
                let new = try #require(Double(pseudonymizer.number(text)))
                #expect(minimum <= new && new <= maximum, "\(low)…\(high): \(text)")
            }
        }
    }

    @Test func theBoundsOfDates() {
        func bound(_ text: String, _ upper: Bool) -> String? {
            Pseudonymizer.dateBound(Array(text.utf8), upper: upper).map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(bound("2026-03-04T05:06:07", false) == "1900-01-01T00:00:00")
        #expect(bound("2026-03-04T05:06:07.25Z", true) == "2099-12-31T23:59:59.99Z")
        #expect(bound("2026-03-04", true) == "2099-12-31")
        #expect(bound("soon", true) == nil)
        // a replaced date is never outside them
        for day in 1...28 {
            let source = Array("2024-02-\(day < 10 ? "0" : "")\(day)".utf8)
            let date = String(decoding: pseudonymizer.isoDate(source) ?? [], as: UTF8.self)
            #expect(date >= "1900-01-01" && date <= "2099-12-31")
        }
    }
}

/// A small deterministic generator for the tests.
private struct PermutationRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
