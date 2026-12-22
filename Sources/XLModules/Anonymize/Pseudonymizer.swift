import Crypto

/// The replacement of values for the anonymizer (design 2.6, 3.1): a deterministic function of the value
/// under a key, `HMAC-SHA-256(key, label ‖ domain ‖ attempt ‖ value)`. Every replacement has the same number
/// of bytes as the value, and the same value gives the same replacement.
///
/// The `[UInt8]` forms read XML as it is written (`&amp;`, `&#1048;`, `_x000D_`); the `String` forms read an
/// already decoded text. Neither the key nor a value is ever stored or printed.
struct Pseudonymizer: Sendable {
    /// Separates this use of a key from `analyze --corpus`, which hashes with the same kind of key file.
    static let label = Array("xlopt-anonymize-v1".utf8)

    /// The HMAC with the key and the label already in: copied for every value, so the key is prepared once, not
    /// once per value (T10: 100 MB of numbers took 95 s). The bytes are the same as hashing it all each time.
    private let labelled: KeyedHash
    /// The key of the permutation of words and digits: `HMAC(key, label ‖ 0 ‖ 0xFE)`, its first 16 bytes.
    private let permutationKey: SipKey

    init(key: SymmetricKey) {
        var mac = KeyedHash(key: key)
        Self.update(&mac, Self.label + [0])
        labelled = mac
        var derived = mac
        Self.update(&derived, [0xFE])
        let bytes = derived.finalize()
        var k0: UInt64 = 0
        var k1: UInt64 = 0
        for index in 0..<8 {
            k0 |= UInt64(bytes[index]) << (8 * UInt64(index))
            k1 |= UInt64(bytes[8 + index]) << (8 * UInt64(index))
        }
        permutationKey = SipKey(k0: k0, k1: k1)
    }

    enum Domain: UInt8 {
        case letters = 0x6C
        case digits = 0x64
        case percent = 0x70
        case date = 0x74
        case time = 0x54
        case hex = 0x67
        /// `o:gfxdata` of VML (`EncodedData`).
        case base64 = 0x62
    }

    /// Pseudo-random bytes without end for one value: HMAC blocks, a counter after the value. The bytes of block
    /// `n` are `HMAC(key, label ‖ 0 ‖ domain ‖ 0 ‖ attempt ‖ value ‖ n)`.
    ///
    /// A short value (most: a run of digits, a word) is kept with room for the counter, and each block is one
    /// `update` of it: a call of `HMAC.update` costs more than the bytes it hashes (generic, not specialized
    /// across the module of the hash — 21.12.2026, a third of the time of the numbers of 100 MB). A long value is
    /// hashed once and the state after it is copied for each block (a text node of 1 MiB took 25 s when it was
    /// hashed again per block — T10). Either way the bytes are the same.
    struct Stream {
        /// The HMAC after the key and the label (short values) or after the value too (long values).
        private let state: KeyedHash
        /// Short values: the bytes after the label, then four bytes for the counter; long values: the counter.
        private var tail: [UInt8]
        private var block = SIMD32<UInt8>()
        private var counter: UInt32 = 0
        private var offset = 32

        /// Values up to this many bytes are hashed again for each block.
        static let shortValue = 64

        fileprivate init(labelled: KeyedHash, head: [UInt8], value: [UInt8]) {
            if value.count <= Self.shortValue {
                state = labelled
                tail = head + value + [0, 0, 0, 0]
            } else {
                var mac = labelled
                Pseudonymizer.update(&mac, head + value)
                state = mac
                tail = [0, 0, 0, 0]
            }
        }

        mutating func nextByte() -> UInt8 {
            if offset == 32 {
                let end = tail.count
                tail[end - 4] = UInt8(truncatingIfNeeded: counter >> 24)
                tail[end - 3] = UInt8(truncatingIfNeeded: counter >> 16)
                tail[end - 2] = UInt8(truncatingIfNeeded: counter >> 8)
                tail[end - 1] = UInt8(truncatingIfNeeded: counter)
                var mac = state
                Pseudonymizer.update(&mac, tail)
                block = mac.finalize()
                counter += 1
                offset = 0
            }
            defer { offset += 1 }
            return block[offset]
        }

        /// 16 bits: enough to pick from any alphabet with a negligible bias.
        mutating func nextValue() -> UInt32 {
            UInt32(nextByte()) << 8 | UInt32(nextByte())
        }
    }

    func stream(_ domain: Domain, _ value: [UInt8], attempt: Int = 0) -> Stream {
        Stream(
            labelled: labelled, head: [domain.rawValue, 0] + Self.bigEndian(UInt32(truncatingIfNeeded: attempt)),
            value: value)
    }

    static func update(_ mac: inout KeyedHash, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { mac.update($0) }
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
        ]
    }

    // MARK: Text

    /// Free text: letters become letters of the same class and case, digits become digits (zeros stay),
    /// everything else stays. `attempt` makes another replacement of the same value (design 3.2).
    func text(_ bytes: [UInt8], attempt: Int = 0) -> [UInt8] {
        let units = PseudoText.parse(bytes, entities: true, percent: false)
        return PseudoText.emit(bytes, units, replacements(units, attempt: attempt))
    }

    func text(_ string: String, attempt: Int = 0) -> String {
        let bytes = Array(string.utf8)
        let units = PseudoText.parse(bytes, entities: false, percent: false)
        return String(decoding: PseudoText.emit(bytes, units, replacements(units, attempt: attempt)), as: UTF8.self)
    }

    /// A path, a URL or an e-mail address: besides the rules of `text`, the scheme, the letter of the drive
    /// and the extension of the last segment stay, and `%HH` is replaced by a `%HH` (separators stay).
    func location(_ bytes: [UInt8]) -> [UInt8] {
        var units = PseudoText.parse(bytes, entities: true, percent: true)
        Self.protectLocation(&units)
        return PseudoText.emit(bytes, units, replacements(units, attempt: 0))
    }

    func location(_ string: String) -> String {
        let bytes = Array(string.utf8)
        var units = PseudoText.parse(bytes, entities: false, percent: true)
        Self.protectLocation(&units)
        return String(decoding: PseudoText.emit(bytes, units, replacements(units, attempt: 0)), as: UTF8.self)
    }

    // MARK: Numbers

    /// The text of a number as `<v>` writes it (`12500.5`, `-3`, `1.5E-3`): digits are replaced (a zero stays a
    /// zero, so the order of magnitude and the number of digits stay), the exponent stays. Anything that is not
    /// a number is read as text. The result is always a finite number when the value was.
    func number(_ bytes: [UInt8]) -> [UInt8] {
        guard let split = Self.exponentStart(bytes) else { return text(bytes) }
        let mantissa = Array(bytes[..<split])
        var result = text(mantissa)
        if Self.isFinite(result + bytes[split...]) == false && Self.isFinite(bytes) {
            // 1.8E+308 would overflow: every digit that is not a zero becomes 1
            result = result.enumerated().map { position, byte in
                byte >= UInt8(ascii: "1") && byte <= UInt8(ascii: "9") && mantissa[position] != UInt8(ascii: "0")
                    ? UInt8(ascii: "1") : byte
            }
        }
        return result + bytes[split...]
    }

    func number(_ string: String) -> String {
        String(decoding: number(Array(string.utf8)), as: UTF8.self)
    }

    /// Where the exponent (`E`, `e`) starts, or the end; nil if the bytes are not a plain decimal number.
    private static func exponentStart(_ bytes: [UInt8]) -> Int? {
        var index = 0
        func digits() -> Int {
            let start = index
            while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
                index += 1
            }
            return index - start
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
        var count = digits()
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            count += digits()
        }
        guard count > 0 else { return nil }
        let end = index
        if index < bytes.count {
            guard bytes[index] == UInt8(ascii: "E") || bytes[index] == UInt8(ascii: "e") else { return nil }
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            guard digits() > 0, index == bytes.count else { return nil }
        }
        return end
    }

    private static func isFinite(_ bytes: [UInt8]) -> Bool {
        Double(String(decoding: bytes, as: UTF8.self))?.isFinite ?? false
    }

    // MARK: Letters and digits

    /// A replacement for every unit that is a letter, a digit or a `%HH` that is not a separator.
    func replacements(_ units: [PseudoUnit], attempt: Int) -> [UInt32?] {
        var result = [UInt32?](repeating: nil, count: units.count)
        var start = 0
        while start < units.count {
            let kind = units[start].kind
            guard kind != .other else {
                start += 1
                continue
            }
            var end = start
            while end < units.count, units[end].kind == kind { end += 1 }
            switch kind {
            case .letter: replaceLetters(units, start..<end, attempt, &result)
            case .digit: replaceDigits(units, start..<end, attempt, &result)
            case .percent: replacePercent(units, start..<end, attempt, &result)
            case .other: break
            }
            start = end
        }
        return result
    }

    /// The form of a value for the permutation: the domain, the attempt, then what the caller adds.
    private func form(_ domain: Domain, _ attempt: Int, capacity: Int) -> [UInt8] {
        var form: [UInt8] = [domain.rawValue, 0]
        form.reserveCapacity(capacity + 6)
        form += Self.bigEndian(UInt32(truncatingIfNeeded: attempt))
        return form
    }

    /// One to one (`MixedRadixPermutation`): every letter of the word is an index in its alphabet (`Letters.Group`),
    /// in lower case, and the word is permuted as one value; the letters keep their alphabet and their case. A word
    /// with a letter of no alphabet is replaced by its hash as before (not one to one). A letter written as a
    /// reference (`&#1048;`) is the letter it stands for; if its replacement needs more digits than the reference
    /// has, that letter alone is picked by the hash.
    private func replaceLetters(_ units: [PseudoUnit], _ token: Range<Int>, _ attempt: Int, _ result: inout [UInt32?]) {
        var positions: [Int] = []
        var values: [UInt32] = []
        var radices: [UInt32] = []
        var groups: [Letters.Group] = []
        var form = form(.letters, attempt, capacity: token.count)
        for position in token {
            let unit = units[position]
            guard let (group, index) = Letters.indexed(unit.scalar) else {
                return hashLetters(units, token, attempt, &result)
            }
            form.append(unit.isProtected ? 0 : group.rawValue)
            guard !unit.isProtected else { continue }
            positions.append(position)
            values.append(index)
            radices.append(group.count)
            groups.append(group)
        }
        MixedRadixPermutation.apply(&values, radices: radices, key: permutationKey, form: form)
        var fallback: [UInt32?]?
        for (offset, position) in positions.enumerated() {
            let unit = units[position]
            let letter = groups[offset].letter(values[offset], upperCase: Letters.isUpperCase(unit.scalar))
            if let reference = unit.reference,
                PseudoText.digitCount(letter, radix: reference.isHex ? 16 : 10) > reference.digits
            {
                if fallback == nil {
                    var hashed = result
                    hashLetters(units, token, attempt, &hashed)
                    fallback = hashed
                }
                result[position] = fallback?[position] ?? nil
                continue
            }
            result[position] = letter
        }
    }

    /// The word, folded to lower case, is the value; the letters keep their class of UTF-8 length and their case.
    private func hashLetters(_ units: [PseudoUnit], _ token: Range<Int>, _ attempt: Int, _ result: inout [UInt32?]) {
        var folded: [UInt8] = []
        for position in token { folded.append(contentsOf: Letters.folded(units[position].scalar)) }
        var letters = stream(.letters, folded, attempt: attempt)
        for position in token {
            let value = letters.nextValue()
            let unit = units[position]
            guard !unit.isProtected else { continue }
            result[position] = Letters.pick(
                length: PseudoText.utf8Length(unit.scalar), upperCase: Letters.isUpperCase(unit.scalar),
                reference: unit.reference, value: value)
        }
    }

    /// Zero stays zero, anything else becomes 1…9, one to one: the digits that are not zeros are permuted as one
    /// value of radix 9 (`MixedRadixPermutation`), the places of the zeros are its form. One function for a digit
    /// string wherever it stands.
    private func replaceDigits(_ units: [PseudoUnit], _ token: Range<Int>, _ attempt: Int, _ result: inout [UInt32?]) {
        var positions: [Int] = []
        var values: [UInt32] = []
        var form = form(.digits, attempt, capacity: token.count)
        for position in token {
            let unit = units[position]
            let fixed = unit.isProtected || unit.scalar == 0x30
            form.append(fixed ? 0 : 1)
            guard !fixed else { continue }
            positions.append(position)
            values.append(unit.scalar - 0x31)
        }
        guard !positions.isEmpty else { return }
        MixedRadixPermutation.apply(
            &values, radices: [UInt32](repeating: 9, count: values.count), key: permutationKey, form: form)
        for (offset, position) in positions.enumerated() { result[position] = 0x31 + values[offset] }
    }

    /// `%D0%98` becomes `%HH%HH` of ASCII letters; `%20`, `%2F` and other separators stay.
    private func replacePercent(_ units: [PseudoUnit], _ token: Range<Int>, _ attempt: Int, _ result: inout [UInt32?]) {
        var escapes = stream(.percent, token.map { UInt8(truncatingIfNeeded: units[$0].scalar) }, attempt: attempt)
        for position in token {
            let value = escapes.nextValue()
            let byte = units[position].scalar
            let isSeparator = byte >= 0x20 && byte <= 0x7E && PseudoText.kind(of: byte) == .other
            guard !isSeparator, !units[position].isProtected else { continue }
            let index = value % 52
            result[position] = index < 26 ? 0x41 + index : 0x61 + index - 26
        }
    }

    // MARK: Location

    private static let knownSchemes: Set<String> = [
        "http", "https", "ftp", "ftps", "sftp", "file", "mailto", "tel", "sms", "urn", "sip", "sips", "callto",
        "news", "nntp", "ldap", "ldaps", "smb", "ssh", "webcal", "onenote", "ms-excel", "ms-word",
    ]

    /// Marks the scheme, the letter of the drive and the extension of the last segment.
    private static func protectLocation(_ units: inout [PseudoUnit]) {
        func scalar(_ index: Int) -> UInt32? { units.indices.contains(index) ? units[index].scalar : nil }
        func isSeparator(_ value: UInt32?) -> Bool { value == 0x2F || value == 0x5C }
        func isASCIIAlphanumeric(_ value: UInt32) -> Bool {
            (value >= 0x30 && value <= 0x39) || ((value | 0x20) >= 0x61 && (value | 0x20) <= 0x7A)
        }

        // scheme: `https:`, `mailto:`; any word before `://`
        var end = 0
        while end < units.count, units[end].reference == nil, units[end].range.count == 1,
            isASCIIAlphanumeric(units[end].scalar) || [0x2B, 0x2D, 0x2E].contains(units[end].scalar)
        {
            end += 1
        }
        if end >= 2, scalar(end) == 0x3A, units[end].kind == .other {
            let name = String(decoding: units[0..<end].map { UInt8(truncatingIfNeeded: $0.scalar) }, as: UTF8.self)
            if knownSchemes.contains(name.lowercased()) || (scalar(end + 1) == 0x2F && scalar(end + 2) == 0x2F) {
                for position in 0...end { units[position].isProtected = true }
            }
        }

        // the letter of the drive: `C:\` and `/C:/`
        for position in units.indices where units[position].kind == .letter && units[position].scalar < 0x80 {
            let before = position == 0 || isSeparator(scalar(position - 1))
            let alone = position + 1 < units.count && units[position + 1].kind != .letter
            if before, alone, scalar(position + 1) == 0x3A, isSeparator(scalar(position + 2)) {
                units[position].isProtected = true
            }
        }

        // the extension: `.xlsx` of the last segment before `?` and `#`
        let pathEnd = units.firstIndex { $0.scalar == 0x3F || $0.scalar == 0x23 } ?? units.count
        let segmentStart = (units[..<pathEnd].lastIndex { isSeparator($0.scalar) }).map { $0 + 1 } ?? 0
        if let dot = units[segmentStart..<pathEnd].lastIndex(where: { $0.scalar == 0x2E }) {
            let extensionRange = dot + 1..<pathEnd
            if (1...8).contains(extensionRange.count),
                units[extensionRange].allSatisfy({ isASCIIAlphanumeric($0.scalar) })
            {
                for position in extensionRange { units[position].isProtected = true }
            }
        }
    }
}

/// HMAC-SHA-256 (RFC 2104) over `SHA256` and its buffer interface: the same bytes as `HMAC<SHA256>`, without its
/// generic `update(data:)`, which walks the regions of the data through unspecialized generic code on every call
/// (21.12.2026: most of the time of a run of digits). Holds the key only as the two padded hash states.
struct KeyedHash: Sendable {
    private var inner: SHA256
    private let outer: SHA256

    init(key: SymmetricKey) {
        // a key longer than a block is hashed first (RFC 2104, 2)
        var block = [UInt8](repeating: 0, count: 64)
        key.withUnsafeBytes { raw in
            if raw.count > block.count {
                let digest = SHA256.hash(data: raw)
                digest.withUnsafeBytes { hashed in
                    for index in hashed.indices { block[index] = hashed[index] }
                }
            } else {
                for index in raw.indices { block[index] = raw[index] }
            }
        }
        var inner = SHA256()
        var outer = SHA256()
        let innerPad = block.map { $0 ^ 0x36 }
        let outerPad = block.map { $0 ^ 0x5C }
        innerPad.withUnsafeBytes { inner.update(bufferPointer: $0) }
        outerPad.withUnsafeBytes { outer.update(bufferPointer: $0) }
        self.inner = inner
        self.outer = outer
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        inner.update(bufferPointer: bytes)
    }

    func finalize() -> SIMD32<UInt8> {
        var outer = outer
        inner.finalize().withUnsafeBytes { outer.update(bufferPointer: $0) }
        return outer.finalize().withUnsafeBytes { $0.loadUnaligned(as: SIMD32<UInt8>.self) }
    }
}
