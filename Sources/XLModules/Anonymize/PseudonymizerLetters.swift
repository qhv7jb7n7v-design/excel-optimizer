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

    // MARK: Alphabets of the permutation

    /// An alphabet in which a letter is replaced one to one (`MixedRadixPermutation`): the letter's index in it, in
    /// lower case, is a digit of radix `count`; the replacement takes the case of the letter. Letters outside them
    /// (`ß`, Greek, Hangul, …) are replaced as before, by the hash of the word, which is not one to one.
    enum Group: UInt8 {
        case latin = 1
        case cyrillic
        case latin1
        case cjk
        case extensionB

        var count: UInt32 {
            switch self {
            case .latin: 26
            case .cyrillic: 33
            case .latin1: 30
            case .cjk: 0x9FA5 - 0x4E00 + 1
            case .extensionB: 0x2_A6DF - 0x2_0000 + 1
            }
        }

        /// The letter of the index; upper case where the alphabet has one.
        func letter(_ index: UInt32, upperCase: Bool) -> UInt32 {
            switch self {
            case .latin:
                return (upperCase ? 0x41 : 0x61) + index
            case .cyrillic:
                if index == 32 { return upperCase ? 0x401 : 0x451 }  // ё
                return (upperCase ? 0x410 : 0x430) + index
            case .latin1:
                let lower = index < 23 ? 0xE0 + index : 0xF8 + index - 23
                return upperCase ? lower - 0x20 : lower
            case .cjk:
                return 0x4E00 + index
            case .extensionB:
                return 0x2_0000 + index
            }
        }
    }

    /// The alphabet of a letter and its index in it; nil for a letter of no alphabet of the permutation.
    static func indexed(_ value: UInt32) -> (Group, UInt32)? {
        let lower: UInt32
        if value < 0x80 {
            lower = value | (value >= 0x41 && value <= 0x5A ? 0x20 : 0)
        } else {
            let folded = String(decoding: folded(value), as: UTF8.self).unicodeScalars
            guard folded.count == 1, let scalar = folded.first else { return nil }
            lower = scalar.value
        }
        let indexed: (Group, UInt32)?
        switch lower {
        case 0x61...0x7A: indexed = (.latin, lower - 0x61)
        case 0x430...0x44F: indexed = (.cyrillic, lower - 0x430)
        case 0x451: indexed = (.cyrillic, 32)
        case 0xE0...0xF6: indexed = (.latin1, lower - 0xE0)
        case 0xF8...0xFE: indexed = (.latin1, lower - 0xF8 + 23)
        case 0x4E00...0x9FA5: indexed = (.cjk, lower - 0x4E00)
        case 0x2_0000...0x2_A6DF: indexed = (.extensionB, lower - 0x2_0000)
        default: indexed = nil
        }
        // the Kelvin sign folds to `k`: a replacement must take as many bytes as the letter
        guard let indexed, PseudoText.utf8Length(indexed.0.letter(0, upperCase: false)) == PseudoText.utf8Length(value)
        else { return nil }
        return indexed
    }
}
