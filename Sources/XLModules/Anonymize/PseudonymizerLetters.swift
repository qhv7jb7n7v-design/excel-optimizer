/// The alphabets of the replacement: a letter becomes a letter that takes the same number of bytes in UTF-8
/// (design 2.6, 3.1), so the length of every text stays.
enum Letters {
    private struct Alphabet {
        let ranges: [ClosedRange<UInt32>]
        var count: Int { ranges.reduce(0) { $0 + $1.count } }

        func element(_ index: Int) -> UInt32 {
            var rest = index
            for range in ranges {
                if rest < range.count { return range.lowerBound + UInt32(rest) }
                rest -= range.count
            }
            return ranges[0].lowerBound
        }
    }

    private static func alphabet(length: Int, upperCase: Bool, extended: Bool) -> Alphabet {
        switch length {
        case 1:
            return Alphabet(ranges: [upperCase ? 0x41...0x5A : 0x61...0x7A])
        case 2:
            // Cyrillic; Latin-1 letters only where the written form of a reference needs fewer digits
            var ranges: [ClosedRange<UInt32>] = [upperCase ? 0x410...0x42F : 0x430...0x44F]
            if extended { ranges += upperCase ? [0xC0...0xD6, 0xD8...0xDE] : [0xE0...0xF6, 0xF8...0xFE] }
            return Alphabet(ranges: ranges)
        case 3:
            return Alphabet(ranges: [0x4E00...0x9FA5])
        default:
            return Alphabet(ranges: [0x2_0000...0x2_A6DF])
        }
    }

    /// The letter in the same class of length and case; nil only if no letter of the class fits the written
    /// form of the reference (the unit then stays). A letter is picked from the main alphabet by the value,
    /// whether it is written out or as a reference — the same word gives the same word; the Latin-1 letters
    /// are tried only when a reference is too short for the main ones.
    static func pick(length: Int, upperCase: Bool, reference: PseudoUnit.Reference?, value: UInt32) -> UInt32? {
        let main = alphabet(length: length, upperCase: upperCase, extended: false)
        let first = Int(value) % main.count
        guard let reference else { return main.element(first) }
        let radix: UInt32 = reference.isHex ? 16 : 10
        func fits(_ candidate: UInt32) -> Bool { PseudoText.digitCount(candidate, radix: radix) <= reference.digits }
        for step in 0..<main.count {
            let candidate = main.element((first + step) % main.count)
            if fits(candidate) { return candidate }
        }
        let all = alphabet(length: length, upperCase: upperCase, extended: true)
        for index in main.count..<max(main.count, all.count) where fits(all.element(index)) {
            return all.element(index)
        }
        return nil
    }

    /// The letter in lower case, as UTF-8; the letter itself where lower case is not one character.
    static func folded(_ value: UInt32) -> [UInt8] {
        if value < 0x80 { return [UInt8(value | (value >= 0x41 && value <= 0x5A ? 0x20 : 0))] }
        guard let scalar = Unicode.Scalar(value) else { return [] }
        let lower = String(Character(scalar)).lowercased()
        return Array((lower.unicodeScalars.count == 1 ? lower : String(Character(scalar))).utf8)
    }

    static func isUpperCase(_ value: UInt32) -> Bool {
        if value < 0x80 { return value >= 0x41 && value <= 0x5A }
        guard let scalar = Unicode.Scalar(value) else { return false }
        return scalar.properties.generalCategory == .uppercaseLetter
            || scalar.properties.generalCategory == .titlecaseLetter
    }
}
