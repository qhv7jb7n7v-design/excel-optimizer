import Synchronization

/// The keys of `SipHash`: derived from the key of the anonymizer once (`Pseudonymizer.init`), never stored.
struct SipKey: Sendable {
    let k0: UInt64
    let k1: UInt64
}

/// SipHash-2-4 (J.-P. Aumasson, D. J. Bernstein, "SipHash: a fast short-input PRF", 2012): the round function of
/// `MixedRadixPermutation`. A keyed pseudo-random function of short inputs: an HMAC per round would make a run of
/// digits four times as dear as it was (T10: the numbers of 100 MB were most of the time).
enum SipHash {
    static func hash(_ key: SipKey, _ bytes: [UInt8]) -> UInt64 {
        var v0: UInt64 = 0x736f_6d65_7073_6575 ^ key.k0
        var v1: UInt64 = 0x646f_7261_6e64_6f6d ^ key.k1
        var v2: UInt64 = 0x6c79_6765_6e65_7261 ^ key.k0
        var v3: UInt64 = 0x7465_6462_7974_6573 ^ key.k1
        let count = bytes.count
        var index = 0
        while index + 8 <= count {
            var word: UInt64 = 0
            for shift in 0..<8 { word |= UInt64(bytes[index + shift]) << (8 * shift) }
            v3 ^= word
            round(&v0, &v1, &v2, &v3)
            round(&v0, &v1, &v2, &v3)
            v0 ^= word
            index += 8
        }
        var last = UInt64(truncatingIfNeeded: count) << 56
        for shift in 0..<(count - index) { last |= UInt64(bytes[index + shift]) << (8 * shift) }
        v3 ^= last
        round(&v0, &v1, &v2, &v3)
        round(&v0, &v1, &v2, &v3)
        v0 ^= last
        v2 ^= 0xFF
        for _ in 0..<4 { round(&v0, &v1, &v2, &v3) }
        return v0 ^ v1 ^ v2 ^ v3
    }

    @inline(__always)
    private static func round(_ v0: inout UInt64, _ v1: inout UInt64, _ v2: inout UInt64, _ v3: inout UInt64) {
        v0 &+= v1
        v1 = rotate(v1, 13)
        v1 ^= v0
        v0 = rotate(v0, 32)
        v2 &+= v3
        v3 = rotate(v3, 16)
        v3 ^= v2
        v0 &+= v3
        v3 = rotate(v3, 21)
        v3 ^= v0
        v2 &+= v1
        v1 = rotate(v1, 17)
        v1 ^= v2
        v2 = rotate(v2, 32)
    }

    @inline(__always)
    private static func rotate(_ value: UInt64, _ count: UInt64) -> UInt64 {
        (value << count) | (value >> (64 - count))
    }
}

/// A keyed permutation of a vector of digits of mixed radix (a word as indexes in its alphabets, a run of digits
/// without its zeros): four Feistel rounds over the two halves, each adding to every digit of one half, modulo its
/// radix, a value of the round function of the other half. Every round can be undone, so the whole is a bijection
/// for any radices: two different words of the same form never get the same replacement (L3 0.2: names of table
/// columns and items of pivot caches that became equal, p059, p112, p115).
enum MixedRadixPermutation {
    static let rounds = 4

    /// The number of values of the domain (the product of `radices`), or `nil` once it passes `limit`.
    static func size(_ radices: [UInt32], limit: UInt32) -> UInt32? {
        var size: UInt32 = 1
        for radix in radices {
            let (product, overflow) = size.multipliedReportingOverflow(by: radix)
            guard !overflow, product <= limit else { return nil }
            size = product
        }
        return size
    }

    /// - Parameter form: what else the permutation depends on (the domain, the attempt, the alphabets or the zeros
    ///   of the value): values of different forms are permuted independently.
    static func apply(_ values: inout [UInt32], radices: [UInt32], key: SipKey, form: [UInt8]) {
        let count = values.count
        guard count > 0 else { return }
        let seed = SipHash.hash(key, form)
        let half = count / 2
        var input: [UInt8] = []
        for round in 0..<rounds {
            let (source, target) = round % 2 == 0 ? (0..<half, half..<count) : (half..<count, 0..<half)
            guard !target.isEmpty else { continue }
            // the other half, hashed once; then a counter (linear in the length of the value)
            input.removeAll(keepingCapacity: true)
            append(seed, to: &input)
            input.append(UInt8(round))
            for position in source { append24(values[position], to: &input) }
            let digest = SipHash.hash(key, input)
            var block: [UInt8] = []
            append(digest, to: &block)
            block += [0, 0, 0, 0]
            var counter: UInt32 = 0
            var word: UInt64 = 0
            var left = 0
            for position in target {
                if left == 0 {
                    block[8] = UInt8(truncatingIfNeeded: counter)
                    block[9] = UInt8(truncatingIfNeeded: counter >> 8)
                    block[10] = UInt8(truncatingIfNeeded: counter >> 16)
                    block[11] = UInt8(truncatingIfNeeded: counter >> 24)
                    word = SipHash.hash(key, block)
                    counter &+= 1
                    left = 4
                }
                let radix = radices[position]
                let shift = UInt32(truncatingIfNeeded: word & 0xFFFF) % radix
                word >>= 16
                left -= 1
                values[position] = (values[position] % radix + shift) % radix
            }
        }
    }

    private static func append(_ value: UInt64, to bytes: inout [UInt8]) {
        for shift in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(shift)))) }
    }

    private static func append24(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
    }
}

/// Review 0.5, В-5: in a small domain the rounds of `MixedRadixPermutation` hide little: a value of one digit or
/// one letter has no other half, and its replacement was the value plus one number for the whole file (1…9 became
/// 7, 8, 9, 1…6; `A…L` became `B…M`). A domain of at most `limit` values (one to three digits that are not zeros,
/// one or two letters, a number of one significant digit, one letter of CJK) is permuted instead by a table,
/// shuffled under the key (Fisher–Yates; the source of each swap is `SipHash(key, seed ‖ i)`): one to one and with
/// no order to see. A larger domain keeps the rounds. Tables are built once per form and kept for the run.
final class KeyedPermutation: Sendable {
    static let limit: UInt32 = 4096
    /// A value of one position (one letter of CJK or extension B): its table holds every value of `UInt16`.
    static let singleLimit: UInt32 = 0x1_0000
    /// At most this many tables are kept (8 KiB each, 128 KiB for one letter of a large alphabet); past it a table
    /// is built for each value.
    static let keptTables = 2048

    let key: SipKey
    private let tables = Mutex<[[UInt8]: [UInt16]]>([:])

    init(key: SipKey) { self.key = key }

    /// - Parameter form: what else the permutation depends on, as for `MixedRadixPermutation.apply`.
    func apply(_ values: inout [UInt32], radices: [UInt32], form: [UInt8]) {
        // one letter of a large alphabet (CJK, extension B) has no other half either: a table of up to 2^16
        let limit = values.count == 1 ? Self.singleLimit : Self.limit
        guard !values.isEmpty, let size = MixedRadixPermutation.size(radices, limit: limit) else {
            MixedRadixPermutation.apply(&values, radices: radices, key: key, form: form)
            return
        }
        var name: [UInt8] = [0x54] + form
        for radix in radices {
            name.append(UInt8(truncatingIfNeeded: radix))
            name.append(UInt8(truncatingIfNeeded: radix >> 8))
            name.append(UInt8(truncatingIfNeeded: radix >> 16))
        }
        let table = table(name, size: size)
        // the value as one number, the first digit least significant
        var index: UInt32 = 0
        var weight: UInt32 = 1
        for (value, radix) in zip(values, radices) {
            index += (value % radix) * weight
            weight *= radix
        }
        var replaced = UInt32(table[Int(index)])
        for position in values.indices {
            values[position] = replaced % radices[position]
            replaced /= radices[position]
        }
    }

    private func table(_ name: [UInt8], size: UInt32) -> [UInt16] {
        if let table = tables.withLock({ $0[name] }) { return table }
        let table = Self.shuffled(size: size, key: key, name: name)
        tables.withLock { kept in
            if kept.count < Self.keptTables { kept[name] = table }
        }
        return table
    }

    static func shuffled(size: UInt32, key: SipKey, name: [UInt8]) -> [UInt16] {
        var table = (0..<size).map { UInt16(truncatingIfNeeded: $0) }
        var input: [UInt8] = []
        let seed = SipHash.hash(key, name)
        for shift in 0..<8 { input.append(UInt8(truncatingIfNeeded: seed >> (8 * UInt64(shift)))) }
        input += [0, 0]
        var position = Int(size) - 1
        while position > 0 {
            input[8] = UInt8(truncatingIfNeeded: position)
            input[9] = UInt8(truncatingIfNeeded: position >> 8)
            // a 64-bit value modulo at most 2^16: the bias is below 2^-48
            let other = Int(SipHash.hash(key, input) % UInt64(position + 1))
            table.swapAt(position, other)
            position -= 1
        }
        return table
    }
}
