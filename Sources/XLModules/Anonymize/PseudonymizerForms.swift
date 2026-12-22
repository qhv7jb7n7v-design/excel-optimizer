/// Values with a form of their own: ISO dates and GUIDs (design 2.6, 3.1).
extension Pseudonymizer {
    // MARK: Dates

    /// `2024-05-17`, `2024-05-17T10:20:30`, `…T10:20:30.123Z`, `…+03:00`: a valid date of the same form, in
    /// 1900…2099, day 1…28; a time of day that is not midnight becomes another valid time. The same date gives
    /// the same date whatever the time. Nil if the value is not of this form (digits would give month 47).
    func isoDate(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count >= 10, Self.isDigits(bytes, 0..<4), bytes[4] == 0x2D, Self.isDigits(bytes, 5..<7),
            bytes[7] == 0x2D, Self.isDigits(bytes, 8..<10)
        else { return nil }
        var timeEnd = 10
        if bytes.count > 10 {
            guard bytes[10] == UInt8(ascii: "T"), bytes.count >= 19, Self.isDigits(bytes, 11..<13), bytes[13] == 0x3A,
                Self.isDigits(bytes, 14..<16), bytes[16] == 0x3A, Self.isDigits(bytes, 17..<19)
            else { return nil }
            timeEnd = 19
            if timeEnd < bytes.count, bytes[timeEnd] == 0x2E {
                timeEnd += 1
                let start = timeEnd
                while timeEnd < bytes.count, Self.isDigits(bytes, timeEnd..<timeEnd + 1) { timeEnd += 1 }
                guard timeEnd > start else { return nil }
            }
            guard Self.isZone(bytes[timeEnd...]) else { return nil }
        }

        var calendar = stream(.date, Array(bytes[0..<10]))
        let year = 1900 + Int(calendar.nextValue()) % 200
        let month = 1 + Int(calendar.nextValue()) % 12
        let day = 1 + Int(calendar.nextValue()) % 28
        var result = Array("\(Self.padded(year, 4))-\(Self.padded(month, 2))-\(Self.padded(day, 2))".utf8)
        guard bytes.count > 10 else { return result }

        result.append(UInt8(ascii: "T"))
        let time = Array(bytes[11..<19])
        let fraction = Array(bytes[19..<timeEnd])
        if time == Array("00:00:00".utf8) && !fraction.dropFirst().contains(where: { $0 != 0x30 }) {
            result.append(contentsOf: bytes[11..<timeEnd])  // midnight stays midnight
        } else {
            var clock = stream(.time, Array(bytes[11..<timeEnd]))
            let hours = Int(clock.nextValue()) % 24
            let minutes = Int(clock.nextValue()) % 60
            let seconds = Int(clock.nextValue()) % 60
            result.append(
                contentsOf: Array("\(Self.padded(hours, 2)):\(Self.padded(minutes, 2)):\(Self.padded(seconds, 2))".utf8)
            )
            result.append(contentsOf: fraction.isEmpty ? [] : [0x2E] + text(Array(fraction.dropFirst())))
        }
        result.append(contentsOf: bytes[timeEnd...])
        return result
    }

    /// Nothing, `Z`, or `+hh:mm` / `-hh:mm`.
    private static func isZone(_ rest: ArraySlice<UInt8>) -> Bool {
        let zone = Array(rest)
        if zone.isEmpty || zone == [UInt8(ascii: "Z")] { return true }
        return zone.count == 6 && (zone[0] == 0x2B || zone[0] == 0x2D) && isDigits(zone, 1..<3) && zone[3] == 0x3A
            && isDigits(zone, 4..<6)
    }

    private static func isDigits(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        range.upperBound <= bytes.count && bytes[range].allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    private static func padded(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    // MARK: GUIDs

    /// `8-4-4-4-12` hex digits, with braces or without.
    static func isGUID(_ bytes: [UInt8]) -> Bool {
        var body = bytes[...]
        if body.first == UInt8(ascii: "{") {
            guard body.last == UInt8(ascii: "}") else { return false }
            body = body.dropFirst().dropLast()
        }
        let groups = [8, 4, 4, 4, 12]
        guard body.count == 36 else { return false }
        var index = body.startIndex
        for (position, size) in groups.enumerated() {
            for _ in 0..<size {
                guard PseudoText.hexValue(body[index]) != nil else { return false }
                index += 1
            }
            if position < groups.count - 1 {
                guard body[index] == 0x2D else { return false }
                index += 1
            }
        }
        return true
    }

    /// The hex digits of the value become other hex digits (braces and hyphens stay): the form is the same,
    /// and a GUID that is written twice in the book gives the same GUID twice, in any case of letters.
    func guid(_ bytes: [UInt8]) -> [UInt8] {
        let lowered = bytes.map { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F") ? $0 | 0x20 : $0 }
        let hasLower = bytes.contains { $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f") }
        let hasUpper = bytes.contains { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F") }
        let upperCase = hasUpper && !hasLower || (!hasLower && !hasUpper && bytes.first == UInt8(ascii: "{"))
        let digits = Array((upperCase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        // braces are not part of the value: with and without them it is the same GUID
        var digitStream = stream(.hex, lowered.filter { $0 != UInt8(ascii: "{") && $0 != UInt8(ascii: "}") })
        return bytes.map { byte in
            guard PseudoText.hexValue(byte) != nil else { return byte }
            return digits[Int(digitStream.nextByte()) & 15]
        }
    }
}

// MARK: Bounds of pivot caches

extension Pseudonymizer {
    /// A bound of the replaced items of a cache field, for `minValue` (`upper: false`) and `maxValue`, of the same
    /// length: `number` keeps the zeros and the place of the first digit that is not a zero, so a replaced item of
    /// `[min, max]` lies in `[10^p(min), 10^(p(max)+1))` for positive bounds (p: the place of that digit). `123.45`
    /// is bounded below by `100.00` and above by `100000`; negative bounds take the other bound of their magnitude.
    /// An integer bound without room for one more digit (`999` above `123`) holds for integer items only. Nil for
    /// anything that is not a plain decimal number (an exponent): then it is replaced as a number, as before.
    static func bound(_ bytes: [UInt8], upper: Bool) -> [UInt8]? {
        var body = bytes[...]
        var sign: [UInt8] = []
        if let first = body.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") {
            sign = [first]
            body = body.dropFirst()
        }
        let negative = sign == [UInt8(ascii: "-")]
        let point = body.firstIndex(of: UInt8(ascii: "."))
        let integer = Array(body[..<(point ?? body.endIndex)])
        let fraction = point.map { Array(body[body.index(after: $0)...]) } ?? []
        let isDigit: (UInt8) -> Bool = { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        guard !integer.isEmpty || !fraction.isEmpty, integer.allSatisfy(isDigit), fraction.allSatisfy(isDigit)
        else { return nil }
        let digits = integer + fraction
        // zero bounds everything of its sign and stays
        guard let lead = digits.firstIndex(where: { $0 != UInt8(ascii: "0") }) else { return bytes }
        let zero = UInt8(ascii: "0")
        let one = UInt8(ascii: "1")
        func written(_ digits: [UInt8]) -> [UInt8] {
            sign + digits[..<integer.count] + (point == nil ? [] : [UInt8(ascii: ".")] + digits[integer.count...])
        }
        // the magnitude: below, the first digit becomes 1 and the rest 0; above, a 1 one place higher
        if upper != negative {
            if lead > 0 {
                var bound = [UInt8](repeating: zero, count: digits.count)
                bound[lead - 1] = one
                return written(bound)
            }
            if point != nil, !fraction.isEmpty {
                return sign + [one] + [UInt8](repeating: zero, count: digits.count)
            }
            return sign + [UInt8](repeating: UInt8(ascii: "9"), count: integer.count) + (point == nil ? [] : [0x2E])
        }
        var bound = [UInt8](repeating: zero, count: digits.count)
        bound[lead] = one
        return written(bound)
    }

    /// A bound of the replaced dates of a cache field, for `minDate` and `maxDate`: `isoDate` gives years 1900…2099,
    /// so the earliest and the latest moment of that range, in the form of the value. Nil if it is not a date.
    static func dateBound(_ bytes: [UInt8], upper: Bool) -> [UInt8]? {
        guard bytes.count >= 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return nil }
        let template = Array((upper ? "2099-12-31T23:59:59" : "1900-01-01T00:00:00").utf8)
        var result = bytes
        for index in 0..<min(bytes.count, 19) where bytes[index] >= 0x30 && bytes[index] <= 0x39 {
            guard template[index] >= 0x30 && template[index] <= 0x39 else { return nil }
            result[index] = template[index]
        }
        // a fraction of a second: 9s above, zeros below; the zone stays
        var index = 19
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            while index < bytes.count, bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                result[index] = upper ? 0x39 : 0x30
                index += 1
            }
        }
        return result
    }
}
